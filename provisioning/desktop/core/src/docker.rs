//! Positivliste aller Docker-Aufrufe der App. Kein anderes Modul baut Docker-Argumente selbst; jeder Aufruf
//! ist eine Variante von `DockerCall`, läuft mit festem Kontext (`--context`, Prüfliste Nr. 5) und, wenn er
//! etwas ändert, nur an unserem Projekt. Breite Befehle (Aufräumen über alles, „alle“-Schalter beim Löschen,
//! Listen nur aus IDs für Massen-Löschungen) gibt es hier nicht; der Test `no_broad_commands` hält das fest.
//! Container, Volumes und Werte legt nur der Kern an und entfernt nur er (`CoreRun`); die App lädt und löscht Abbilder.

use crate::contract::{MasterCmd, CORE_CONTAINER, DOCKER_SOCKET_MOUNT, LABEL, MASTER_CONTAINER, PROJECT};
use crate::host::{CmdOut, Host};

/// Gefundenes Docker: Pfad zum Befehl und der festgehaltene Kontext.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Docker {
    pub bin: String,
    pub context: String,
}

/// Verben des Kerns, die die App fährt (`stack <verb> --json`). Feste Liste: kein anderes Verb, keine freie Option.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CoreVerb {
    /// Erst-Start: Werte, Volumes, `anchor`/`postgres`/`master`/`edge`, wartet bis gesund. Zweitlauf ändert nichts.
    Up,
    /// Anmeldestart: nur vorhandene Container starten.
    Start,
    /// Abbau: Webhook lösen, Container aller Profile, abgeleitete Volumes; `delete_data` auch Daten-Volumes und vom Kern
    /// selbst geladene Abbilder.
    Uninstall { delete_data: bool },
}

impl CoreVerb {
    pub fn args(&self) -> Vec<&'static str> {
        match self {
            CoreVerb::Up => vec!["up"],
            CoreVerb::Start => vec!["start"],
            CoreVerb::Uninstall { delete_data: false } => vec!["uninstall"],
            CoreVerb::Uninstall { delete_data: true } => vec!["uninstall", "--delete-data"],
        }
    }
}

pub enum DockerCall<'a> {
    // --- nur lesen ---
    Version,
    Info,
    Stats,
    ContainerIds,
    ContainerInspect(&'a [String]),
    VolumeList,
    NetworkList,
    ImageList,
    /// Ist ein Image schon da? (Vor dem Start: was wir laden, steht danach im Journal.)
    ImageInspect(&'a str),
    /// Objekte mit unserem Namen (Prüfliste Nr. 7): Name und unser Label.
    OurContainers,
    OurVolumes,
    /// Abbild-Name des `master` (`.Config.Image`, nicht die ID: der Kern vergleicht Namen, `sc_delegate`).
    MasterImage,
    /// Läuft gerade ein Kern (`contract::CORE_CONTAINER`)? Fehlt der Container, scheitert der Aufruf.
    CoreRunning,
    /// Schichten und Größen eines Abbilds beim Register (Fortschritt beim Laden in MB), ohne es zu laden.
    ManifestInspect(&'a str),
    // --- ändern: Verbund nur über den Kern, sonst einzelne Abbilder ---
    /// Abbild laden, nur nach Eintrag im Journal (`ImagesPulled`).
    ImagePull(&'a str),
    /// Image löschen, nur wenn das Journal sagt, dass wir es geladen haben.
    ImageRemove(&'a str),
    /// Kern als Kurzlauf-Container im Abbild `image`, dieselbe Form wie `setup.sh boot-start` (contract_lint 33): eigener
    /// Name (der Kern findet darüber sein Abbild, ein zweiter Kern scheitert an ihm), unser Label, Docker-Zugang.
    CoreRun {
        verb: CoreVerb,
        image: &'a str,
    },
    /// Befehl im `master` (Schnittstelle zu Paket 4).
    Master(MasterCmd),
    /// Wie `Master`, mit stdin (`--interactive`): Hinweise für den Fragebogen, das Notfallblatt bzw. die gewählte Sicherung
    /// (`restore.rs`), nie im argv.
    MasterIn(MasterCmd),
    /// Fragebogen im Änderungs-Modus im Hintergrund starten (`contract::WIZARD_SERVER --backup-dir`).
    MasterBackupDir,
}

/// Alle Zustände einzeln als Filter: listet auch gestoppte Container, ohne den „alle“-Schalter, den der
/// Lint gegen breite Befehle verbietet (mehrere `status`-Filter sind ODER-verknüpft).
const ALL_STATES: [&str; 7] = ["created", "restarting", "running", "removing", "paused", "exited", "dead"];

fn push_all_states(a: &mut Vec<String>) {
    for s in ALL_STATES {
        a.push("--filter".into());
        a.push(format!("status={s}"));
    }
}

const FMT_CONTAINER: &str = "{{.Name}}|{{.Id}}|{{.Image}}|{{.State.StartedAt}}|{{.RestartCount}}|{{.State.Status}}|{{index .Config.Labels \"com.docker.compose.project\"}}";

impl Docker {
    pub fn args(&self, call: &DockerCall) -> Vec<String> {
        let mut a: Vec<String> = vec!["--context".into(), self.context.clone()];
        fn p(a: &mut Vec<String>, xs: &[&str]) {
            a.extend(xs.iter().map(|s| s.to_string()));
        }
        match call {
            DockerCall::Version => p(&mut a, &["version", "--format", "{{json .}}"]),
            DockerCall::Info => p(&mut a, &["info", "--format", "{{json .}}"]),
            DockerCall::Stats => p(&mut a, &["stats", "--no-stream", "--format", "{{.Name}}|{{.MemUsage}}"]),
            DockerCall::ContainerIds => {
                p(&mut a, &["container", "ls"]);
                push_all_states(&mut a);
                a.extend(["--no-trunc", "--format", "{{.ID}}"].map(String::from));
            }
            DockerCall::ContainerInspect(ids) => {
                p(&mut a, &["container", "inspect", "--format", FMT_CONTAINER]);
                a.extend(ids.iter().cloned());
            }
            DockerCall::VolumeList => p(&mut a, &["volume", "ls", "--format", "{{.Name}}|{{.Labels}}"]),
            DockerCall::NetworkList => p(&mut a, &["network", "ls", "--no-trunc", "--format", "{{.Name}}|{{.ID}}"]),
            DockerCall::ImageList => p(&mut a, &["image", "ls", "--no-trunc", "--format", "{{.Repository}}:{{.Tag}}|{{.ID}}"]),
            DockerCall::ImageInspect(reference) => {
                p(&mut a, &["image", "inspect", "--format", "{{.Id}}"]);
                a.push(reference.to_string());
            }
            DockerCall::OurContainers => {
                p(&mut a, &["container", "ls"]);
                push_all_states(&mut a);
                a.push("--filter".into());
                a.push(format!("name=^{PROJECT}-"));
                a.extend(["--format", "{{.Names}}|{{.Labels}}"].map(String::from));
            }
            DockerCall::OurVolumes => {
                p(&mut a, &["volume", "ls", "--filter"]);
                a.push(format!("name=^{PROJECT}_"));
                p(&mut a, &["--format", "{{.Name}}|{{.Labels}}"]);
            }
            DockerCall::MasterImage => p(&mut a, &["container", "inspect", "--format", "{{.Config.Image}}", MASTER_CONTAINER]),
            DockerCall::CoreRunning => p(&mut a, &["container", "inspect", "--format", "{{.State.Running}}", CORE_CONTAINER]),
            DockerCall::ManifestInspect(reference) => {
                p(&mut a, &["manifest", "inspect", "--verbose"]);
                a.push(reference.to_string());
            }
            DockerCall::ImagePull(reference) => {
                p(&mut a, &["image", "pull"]);
                a.push(reference.to_string());
            }
            DockerCall::ImageRemove(reference) => {
                p(&mut a, &["image", "rm"]);
                a.push(reference.to_string());
            }
            DockerCall::CoreRun { verb, image } => {
                p(&mut a, &["run", "--rm", "--name", CORE_CONTAINER, "--label"]);
                a.push(format!("{LABEL}={PROJECT}"));
                p(&mut a, &["--env", "LA_CORE=1", "--mount", DOCKER_SOCKET_MOUNT, image, "stack"]);
                p(&mut a, &verb.args());
                a.push("--json".into());
            }
            DockerCall::Master(cmd) => {
                p(&mut a, &["exec", MASTER_CONTAINER]);
                a.extend(cmd.args());
            }
            DockerCall::MasterIn(cmd) => {
                p(&mut a, &["exec", "--interactive", MASTER_CONTAINER]);
                a.extend(cmd.args());
            }
            DockerCall::MasterBackupDir => {
                p(&mut a, &["exec", "--detach", MASTER_CONTAINER, "node", crate::contract::WIZARD_SERVER, "--backup-dir"]);
            }
        }
        a
    }

    pub fn call(&self, host: &dyn Host, call: DockerCall) -> Result<CmdOut, String> {
        host.run(&self.bin, &self.args(&call))
    }

    /// Wie `call`, Eingabe über stdin (private Werte nie im argv).
    pub fn call_stdin(&self, host: &dyn Host, call: DockerCall, input: &str) -> Result<CmdOut, String> {
        host.run_stdin(&self.bin, &self.args(&call), input)
    }

    /// Wie `call`, jede stdout-Zeile geht schon während des Laufs an `on_line` (Fortschritt des Kerns).
    pub fn call_lines(&self, host: &dyn Host, call: DockerCall, on_line: &mut dyn FnMut(&str)) -> Result<CmdOut, String> {
        host.run_lines(&self.bin, &self.args(&call), on_line)
    }
}

/// Vor dem Festhalten des Kontexts (Nr. 5): Name des aktiven Kontexts. Nur lesen.
pub fn context_show(host: &dyn Host, bin: &str) -> Option<String> {
    let out = host.run(bin, &["context".to_string(), "show".to_string()]).ok()?;
    let name = out.stdout.trim().to_string();
    (out.success() && !name.is_empty()).then_some(name)
}

/// Ziel-Adresse eines Kontexts (`unix://…`, `npipe://…`, `ssh://…`). Nur lesen.
pub fn context_endpoint(host: &dyn Host, bin: &str, name: &str) -> Option<String> {
    let a: Vec<String> = ["context", "inspect", name, "--format", "{{.Endpoints.docker.Host}}"].iter().map(|s| s.to_string()).collect();
    let out = host.run(bin, &a).ok()?;
    let ep = out.stdout.trim().to_string();
    (out.success() && !ep.is_empty()).then_some(ep)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn all_calls() -> Vec<DockerCall<'static>> {
        static IDS: [String; 0] = [];
        vec![
            DockerCall::Version,
            DockerCall::Info,
            DockerCall::Stats,
            DockerCall::ContainerIds,
            DockerCall::ContainerInspect(&IDS),
            DockerCall::VolumeList,
            DockerCall::NetworkList,
            DockerCall::ImageList,
            DockerCall::ImageInspect("busybox@sha256:00"),
            DockerCall::OurContainers,
            DockerCall::OurVolumes,
            DockerCall::MasterImage,
            DockerCall::CoreRunning,
            DockerCall::ManifestInspect("busybox@sha256:00"),
            DockerCall::ImagePull("busybox@sha256:00"),
            DockerCall::ImageRemove("busybox@sha256:00"),
            DockerCall::CoreRun { verb: CoreVerb::Up, image: "ghcr.io/example/master@sha256:00" },
            DockerCall::CoreRun { verb: CoreVerb::Start, image: "ghcr.io/example/master@sha256:00" },
            DockerCall::CoreRun { verb: CoreVerb::Uninstall { delete_data: false }, image: "ghcr.io/example/master@sha256:00" },
            DockerCall::CoreRun { verb: CoreVerb::Uninstall { delete_data: true }, image: "ghcr.io/example/master@sha256:00" },
            DockerCall::MasterIn(MasterCmd::StackWizardUrl),
            DockerCall::Master(MasterCmd::WizardStatus),
            DockerCall::Master(MasterCmd::PowerDone),
            DockerCall::Master(MasterCmd::BackupKit),
            DockerCall::Master(MasterCmd::BackupToken),
            DockerCall::MasterBackupDir,
            DockerCall::Master(MasterCmd::BackupList),
            DockerCall::Master(MasterCmd::RestoreStatus),
            DockerCall::Master(MasterCmd::RestorePlan { name: "x.nla.enc".into(), file: false, key: false }),
            DockerCall::MasterIn(MasterCmd::RestorePlan { name: "x.nla.enc".into(), file: true, key: true }),
            DockerCall::MasterIn(MasterCmd::Restore { name: "x.nla.enc".into(), file: false, key: true }),
        ]
    }

    // Wie `setup.sh boot-start` (contract_lint 33 hält beide Formen gleich): eigener Name, damit der Kern sein Abbild
    // findet (rt_self_image), unser Label, Docker-Zugang; das Verb aus der festen Liste, immer mit `--json`.
    #[test]
    fn core_run_is_the_boot_start_call() {
        let d = Docker { bin: "docker".into(), context: "default".into() };
        let base = "--context default run --rm --name lifeagents-core --label io.lifeagents.install=lifeagents --env LA_CORE=1 \
             --mount type=bind,src=/var/run/docker.sock,dst=/var/run/docker.sock r.example/master@sha256:00 stack";
        for (verb, tail) in [
            (CoreVerb::Up, "up --json"),
            (CoreVerb::Start, "start --json"),
            (CoreVerb::Uninstall { delete_data: false }, "uninstall --json"),
            (CoreVerb::Uninstall { delete_data: true }, "uninstall --delete-data --json"),
        ] {
            assert_eq!(d.args(&DockerCall::CoreRun { verb, image: "r.example/master@sha256:00" }).join(" "), format!("{base} {tail}"));
        }
        assert_eq!(
            d.args(&DockerCall::MasterImage).join(" "),
            "--context default container inspect --format {{.Config.Image}} lifeagents-master"
        );
        assert_eq!(
            d.args(&DockerCall::MasterIn(MasterCmd::StackWizardUrl)).join(" "),
            "--context default exec --interactive lifeagents-master stack wizard-url --hints-stdin --json"
        );
    }

    #[test]
    fn every_call_pins_the_context() {
        let d = Docker { bin: "docker".into(), context: "desktop-linux".into() };
        for c in all_calls() {
            let a = d.args(&c);
            assert_eq!(&a[..2], &["--context".to_string(), "desktop-linux".to_string()]);
        }
    }

    #[test]
    fn no_broad_commands() {
        // Zusammengesetzt, damit ein Text-Lint über das Repo diese Liste nicht selbst als Fund meldet.
        let banned: Vec<String> = vec![
            ["pr", "une"].concat(),
            ["--", "volumes"].concat(),
            ["-", "v"].concat(),
            ["--", "force"].concat(),
            ["-", "f"].concat(),
            ["-", "q"].concat(),
            ["--", "quiet"].concat(),
            ["-", "a"].concat(),
            ["--", "all"].concat(),
            ["--", "remove-orphans"].concat(),
            ["--", "rmi"].concat(),
            ["kil", "l"].concat(),
            ["restart"].concat(),
            ["com", "pose"].concat(),
        ];
        let d = Docker { bin: "docker".into(), context: "default".into() };
        for c in all_calls() {
            for arg in d.args(&c) {
                assert!(!banned.contains(&arg), "verbotenes Argument {arg} in {:?}", d.args(&c));
            }
        }
    }

    /// Ändern dürfen nur der Kern (eigenes Projekt), das Laden und Löschen einzelner Abbilder und Befehle im eigenen
    /// `master`; kein Aufruf legt Volumes oder Container an der Kern vorbei an.
    #[test]
    fn only_the_core_creates_or_removes_containers_and_volumes() {
        let d = Docker { bin: "docker".into(), context: "default".into() };
        for c in all_calls() {
            let a = d.args(&c);
            let verb = a[2..].iter().take(2).cloned().collect::<Vec<_>>().join(" ");
            assert!(!["volume create", "volume rm", "container rm", "network rm"].contains(&verb.as_str()), "{a:?}");
            if a[2] == "run" {
                assert!(a.contains(&"lifeagents-core".to_string()) && a.contains(&"stack".to_string()), "run nur für den Kern: {a:?}");
            }
        }
    }
}
