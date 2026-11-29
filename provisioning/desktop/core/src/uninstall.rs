//! Entfernen (Prüfliste Nr. 17): den Verbund baut der Kern ab (`stack uninstall`: Webhook, Container aller Profile,
//! abgeleitete Volumes, Daten-Volumes nur nach ausdrücklichem Ja); Images nur, wenn das Journal sagt, dass wir sie
//! geladen haben; Energiewerte, Anmeldestart und selbst installiertes Docker getrennt erfragt. Danach
//! Vorher-Nachher-Vergleich der fremden Objekte (Nr. 16).

use crate::autostart::Autostart;
use crate::contract::{is_our_name, LABEL};
use crate::docker::{Docker, DockerCall};
use crate::host::Host;
use crate::inventory::{self, Deviation};
use crate::journal::{self, Journal, State, Step, Undo};
use crate::power::PowerBackup;

/// Was es zu fragen gibt. Leere Felder = keine Frage.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct Plan {
    /// Unsere Datenspeicher (Volumes mit Label): nur nach ausdrücklichem Ja löschen.
    pub data_volumes: Vec<String>,
    pub power: Option<PowerBackup>,
    pub autostart: Option<Autostart>,
    /// Die App hat Docker Desktop installiert (Journal); nur dann die Frage, es zu entfernen.
    pub docker_installed_by_us: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Deserialize)]
pub struct Choices {
    pub delete_data: bool,
    pub restore_power: bool,
    pub remove_autostart: bool,
    pub remove_docker: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, serde::Serialize)]
pub struct Outcome {
    /// Schritte, die nicht geklappt haben (Codes), z. B. `webhook`, `stop`, `data:<volume>`, `power`.
    pub failed: Vec<String>,
    /// Vergleich fremder Objekte vor und nach dem Entfernen.
    pub deviations: Vec<Deviation>,
}

fn our_volumes(host: &dyn Host, d: &Docker) -> Vec<String> {
    let Ok(out) = d.call(host, DockerCall::OurVolumes) else { return vec![] };
    out.stdout
        .lines()
        .filter_map(|l| l.split_once('|'))
        .filter(|(name, labels)| is_our_name(name) && labels.split(',').any(|kv| kv.starts_with(&format!("{LABEL}="))))
        .map(|(n, _)| n.to_string())
        .collect()
}

/// Repository eines Image-Namens ohne Tag und Digest: `ghcr.io/x/master:1@sha256:…` → `ghcr.io/x/master`. Die
/// Image-Liste zeigt `repo:tag`, das Journal `repo:tag@digest`; verglichen wird nur das Repository.
pub fn repo_of(reference: &str) -> String {
    let no_digest = reference.split('@').next().unwrap_or(reference);
    let slash = no_digest.rfind('/').map(|i| i + 1).unwrap_or(0);
    match no_digest[slash..].find(':') {
        Some(c) => no_digest[..slash + c].to_string(),
        None => no_digest.to_string(),
    }
}

pub fn plan(host: &dyn Host, j: &Journal, d: Option<&Docker>) -> Plan {
    let live = |pred: fn(&Step) -> bool| j.entries.iter().rev().find(|e| e.state != State::Undone && pred(&e.step)).map(|e| e.step.clone());
    Plan {
        data_volumes: d.map(|d| our_volumes(host, d)).unwrap_or_default(),
        power: match live(|s| matches!(s, Step::PowerChanged { .. })) {
            Some(Step::PowerChanged { backup }) => Some(backup),
            _ => None,
        },
        autostart: match live(|s| matches!(s, Step::AutostartInstalled { .. })) {
            Some(Step::AutostartInstalled { entry }) => Some(entry),
            _ => None,
        },
        docker_installed_by_us: j.has_done(|s| *s == Step::DockerInstalled),
    }
}

/// Verbund über den Kern abbauen. `true` = Container sind weg (auch wenn ein Daten-Volume stehen blieb); die Codes der
/// Teile, die nicht gingen, stehen danach in `failed`. Abbilder, die der Kern selbst entfernt hat, kommen nach `removed`.
fn core_down(
    host: &dyn Host,
    d: &Docker,
    release: Option<&str>,
    delete_data: bool,
    failed: &mut Vec<String>,
    removed: &mut Vec<String>,
) -> bool {
    let Ok(run) = crate::core_start::core_uninstall(host, d, release, delete_data) else {
        failed.push("stop".into());
        return false;
    };
    for (what, reason) in run.kept() {
        match reason.as_str() {
            "webhook_failed" => failed.push("webhook".into()),
            // Ein Abbild, das der Kern gerade selbst nutzt, löscht danach die App nach ihrem Journal.
            "image_in_use" => {}
            // Daten-Volumes bleiben nur mit `ok:false` (`data_kept`) stehen; mit `ok:true` ist es ein abgeleitetes Volume.
            _ if delete_data && !run.ok() => failed.push(format!("data:{what}")),
            _ => failed.push(format!("volume:{what}")),
        }
    }
    removed.extend(run.removed_images());
    match run.reason() {
        _ if run.ok() => true,
        // Container sind schon weg; nur Daten-Volumes blieben (fremdes Label oder belegt).
        Some("foreign_objects") => {
            failed.push("data:foreign".into());
            true
        }
        Some("data_kept") => {
            if !failed.iter().any(|f| f.starts_with("data:")) {
                failed.push("data:kept".into());
            }
            true
        }
        _ => {
            failed.push("stop".into());
            false
        }
    }
}

/// Reihenfolge: Verbund abbauen (Kern) → unsere Images → (Energie) → (Anmeldestart) → (Docker) → Vergleich. Fehler
/// einzelner Schritte halten nicht an; sie stehen im Ergebnis. `release` = Release-Abbild der App, für den Kern nur,
/// wenn kein `master` mehr steht.
pub fn run(host: &dyn Host, j: &mut Journal, d: Option<&Docker>, release: Option<&str>, p: &Plan, c: Choices) -> Outcome {
    let mut o = Outcome::default();
    let mut our_repos: Vec<String> = j
        .entries
        .iter()
        .filter_map(|e| match &e.step {
            Step::ImagesPulled { refs } => Some(refs.iter().map(|r| repo_of(r)).collect::<Vec<_>>()),
            _ => None,
        })
        .flatten()
        .collect();
    let before = d.and_then(|d| inventory::take(host, d).ok());
    let mut removed = Vec::new();
    let stopped = match d {
        Some(d) => core_down(host, d, release, c.delete_data, &mut o.failed, &mut removed),
        None => {
            o.failed.push("stop".into());
            false
        }
    };
    our_repos.extend(removed.iter().map(|r| repo_of(r)));
    // Journal-Einträge mit Umkehrung: der Verbund ist schon abgebaut (oben), unsere Images ohne Rückfrage, der Rest je Wahl.
    for (seq, undo) in j.rollback_plan() {
        let result = match &undo {
            Undo::CoreUninstall if stopped => Ok(()),
            Undo::CoreUninstall | Undo::AskRemoveDocker => continue,
            Undo::RestorePower { .. } if !c.restore_power => continue,
            Undo::RemoveAutostart { .. } if !c.remove_autostart => continue,
            _ => journal::apply_undo(host, d, release, &undo),
        };
        let code = match &undo {
            Undo::RemoveImages { .. } => "images",
            Undo::RestorePower { .. } => "power",
            Undo::RemoveAutostart { .. } => "autostart",
            _ => "other",
        };
        match result {
            Ok(()) => {
                let _ = j.mark_undone(host, seq);
            }
            Err(_) => o.failed.push(code.into()),
        }
    }
    if let (Some(d), Some(b)) = (d, before) {
        if let Ok(after) = inventory::take(host, d) {
            // Energiewerte haben wir eben selbst zurückgestellt, das ist keine fremde Änderung.
            let ignore: Vec<String> = b.power.keys().cloned().collect();
            o.deviations = inventory::compare(&b, &after, if c.restore_power { &ignore } else { &[] })
                .into_iter()
                // Unsere eigenen Images (Journal, vom Kern entfernt) fehlen danach gewollt.
                .filter(|dev| !matches!(dev, Deviation::ImageGoneOrMoved { image } if our_repos.contains(&repo_of(image))))
                .collect();
        }
    }
    if c.remove_docker && p.docker_installed_by_us {
        match crate::docker_desktop::uninstall(host) {
            Ok(()) => {
                for e in j.entries.clone().iter().filter(|e| e.step == Step::DockerInstalled && e.state == State::Done) {
                    let _ = j.mark_undone(host, e.seq);
                }
            }
            Err(_) => o.failed.push("docker".into()),
        }
    }
    o
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::docker::CoreVerb;
    use crate::host::{CmdOut, FakeHost};
    use crate::inventory::Snapshot;
    use std::collections::BTreeMap;

    const MASTER: &str = "ghcr.io/example/lifeagents-master@sha256:bbbb";

    fn d() -> Docker {
        Docker { bin: "docker".into(), context: "desktop-linux".into() }
    }
    fn cmd(call: DockerCall) -> String {
        format!("docker {}", d().args(&call).join(" "))
    }
    fn down(delete_data: bool) -> String {
        cmd(DockerCall::CoreRun { verb: CoreVerb::Uninstall { delete_data }, image: MASTER })
    }
    fn down_result(volumes: &str, kept: &str) -> CmdOut {
        CmdOut::ok(&format!(
            "{{\"v\":1,\"type\":\"progress\",\"verb\":\"uninstall\",\"step\":\"done\"}}\n{{\"v\":1,\"type\":\"result\",\"verb\":\"uninstall\",\"ok\":true,\"removed\":{{\"containers\":4,\"volumes\":[{volumes}],\"images\":[]}},\"kept\":[{kept}]}}\n"
        ))
    }

    fn setup(h: &FakeHost, docker_by_us: bool) -> Journal {
        let mut j = Journal::default();
        let mut steps = vec![];
        if docker_by_us {
            steps.push(Step::DockerInstalled);
        }
        steps.extend([
            Step::ImagesPulled { refs: vec![MASTER.into()] },
            Step::CoreStarted,
            Step::PowerChanged { backup: PowerBackup::Mac { ac: BTreeMap::from([("sleep".into(), "1".into())]) } },
            Step::AutostartInstalled {
                entry: Autostart::MacLaunchAgent { path: "/Users/erika/Library/LaunchAgents/io.lifeagents.desktop.autostart.plist".into() },
            },
            Step::SetupComplete,
        ]);
        for s in steps {
            let seq = j.begin(h, s).unwrap();
            j.done(h, seq, None).unwrap();
        }
        j
    }

    fn host() -> FakeHost {
        let h = FakeHost::mac()
            .on(
                &cmd(DockerCall::OurVolumes),
                CmdOut::ok("lifeagents_pgdata|io.lifeagents.install=1\nlifeagents_n8n_home|io.lifeagents.install=1\n"),
            )
            .on(&cmd(DockerCall::MasterImage), CmdOut::ok(&format!("{MASTER}\n")))
            .on(&down(false), down_result("", ""))
            .on(&down(true), down_result("\"lifeagents_pgdata\",\"lifeagents_n8n_home\"", ""))
            .on(&cmd(DockerCall::ImageRemove(MASTER)), CmdOut::ok(""))
            .on("/usr/bin/pmset -g custom", CmdOut::ok("AC Power:\n sleep                1\n"))
            .on("/usr/bin/osascript -e do shell script \"/usr/bin/pmset -c sleep 1\" with administrator privileges", CmdOut::ok(""))
            .with_path("/Users/erika/Library/LaunchAgents/io.lifeagents.desktop.autostart.plist");
        // Bestandsaufnahme: ein Nachbar, vorher wie nachher gleich.
        h.set(&cmd(DockerCall::ContainerIds), CmdOut::ok("c1\n"));
        h.set(
            &cmd(DockerCall::ContainerInspect(&["c1".to_string()])),
            CmdOut::ok("/paperless-webserver-1|c1|sha256:21|2026-11-04T22:29:06Z|0|running|paperless\n"),
        );
        h.set(&cmd(DockerCall::VolumeList), CmdOut::ok("paperless_data|\n"));
        h.set(&cmd(DockerCall::NetworkList), CmdOut::ok("bridge|n1\n"));
        h.set(&cmd(DockerCall::ImageList), CmdOut::ok("redis:7|sha256:d7\n"));
        h
    }

    #[test]
    fn default_choices_keep_data_power_autostart_and_docker() {
        let h = host();
        let mut j = setup(&h, true);
        let p = plan(&h, &j, Some(&d()));
        assert_eq!(p.data_volumes, vec!["lifeagents_pgdata", "lifeagents_n8n_home"]);
        assert!(p.docker_installed_by_us && p.power.is_some() && p.autostart.is_some());
        let o = run(&h, &mut j, Some(&d()), None, &p, Choices::default());
        assert!(o.failed.is_empty(), "{:?}", o.failed);
        assert!(o.deviations.is_empty(), "{:?}", o.deviations);
        assert!(h.called(&down(false)), "Daten nur nach Ja");
        assert!(!h.called(&down(true)));
        assert!(h.called(&cmd(DockerCall::ImageRemove(MASTER))));
        assert!(h.calls_starting("/usr/bin/osascript").is_empty(), "Energie nur nach Ja");
        assert!(h.exists("/Users/erika/Library/LaunchAgents/io.lifeagents.desktop.autostart.plist"));
        // Erst baut der Kern ab, dann löscht die App die Abbilder (der Kern läuft aus einem davon).
        let calls = h.calls.borrow().clone();
        let pos = |s: String| calls.iter().position(|c| *c == s).unwrap();
        assert!(pos(down(false)) < pos(cmd(DockerCall::ImageRemove(MASTER))));
    }

    #[test]
    fn everything_chosen() {
        let h = host();
        let mut j = setup(&h, false);
        let p = plan(&h, &j, Some(&d()));
        assert!(!p.docker_installed_by_us, "fremdes Docker: keine Frage");
        let c = Choices { delete_data: true, restore_power: true, remove_autostart: true, remove_docker: true };
        let o = run(&h, &mut j, Some(&d()), None, &p, c);
        assert!(o.failed.is_empty(), "{:?}", o.failed);
        assert!(h.called(&down(true)));
        assert!(!h.exists("/Users/erika/Library/LaunchAgents/io.lifeagents.desktop.autostart.plist"));
        assert!(h.calls_starting("/usr/bin/osascript").iter().all(|c| !c.contains("Docker.app")), "Docker gehörte uns nicht");
        assert_eq!(j.status(), journal::Status::RolledBack);
    }

    /// Was der Kern nicht entfernen konnte, steht als Code im Ergebnis; ein belegtes Abbild löscht danach die App.
    #[test]
    fn what_the_core_kept_is_reported() {
        let h = host();
        h.set(
            &down(true),
            CmdOut::fail(1, "").with_stdout(
                "{\"v\":1,\"type\":\"result\",\"verb\":\"uninstall\",\"ok\":false,\"reason\":\"data_kept\",\"detail\":\"x\",\"removed\":{\"containers\":4,\"volumes\":[],\"images\":[]},\"kept\":[{\"what\":\"telegram-webhook\",\"reason\":\"webhook_failed\"},{\"what\":\"lifeagents_pgdata\",\"reason\":\"volume_busy\"},{\"what\":\"ghcr.io/example/lifeagents-master@sha256:bbbb\",\"reason\":\"image_in_use\"}]}\n",
            ),
        );
        let mut j = setup(&h, false);
        let p = plan(&h, &j, Some(&d()));
        let o = run(&h, &mut j, Some(&d()), None, &p, Choices { delete_data: true, ..Choices::default() });
        assert_eq!(o.failed, vec!["webhook", "data:lifeagents_pgdata"]);
        assert!(h.called(&cmd(DockerCall::ImageRemove(MASTER))));
        assert!(!j.entries.iter().any(|e| e.step == Step::CoreStarted && e.state != State::Undone), "Container sind weg");
    }

    /// Ohne Ergebnis (Docker antwortet nicht, Kern belegt) bleibt der Verbund im Journal stehen; erneut aufrufbar.
    #[test]
    fn failed_core_keeps_the_entry() {
        let h = host();
        h.set(&down(false), CmdOut::fail(125, "Conflict. The container name \"/lifeagents-core\" is already in use"));
        let mut j = setup(&h, false);
        let p = plan(&h, &j, Some(&d()));
        let o = run(&h, &mut j, Some(&d()), None, &p, Choices::default());
        assert!(o.failed.contains(&"stop".to_string()), "{:?}", o.failed);
        assert!(j.entries.iter().any(|e| e.step == Step::CoreStarted && e.state == State::Done));
    }

    #[test]
    fn our_removed_images_are_no_deviation_but_a_neighbours_are() {
        let h = host();
        let mut j = setup(&h, false);
        let p = plan(&h, &j, Some(&d()));
        h.cmds.borrow_mut().insert(
            cmd(DockerCall::ImageList),
            vec![
                CmdOut::ok("redis:7|sha256:d7\nghcr.io/example/lifeagents-master:<none>|sha256:bb\n"),
                CmdOut::ok("ghcr.io/example/lifeagents-master:<none>|sha256:bb\n"),
            ],
        );
        let o = run(&h, &mut j, Some(&d()), None, &p, Choices::default());
        // Das eigene Image bleibt in dieser Attrappe sogar stehen; gemeldet wird nur das fremde redis.
        assert_eq!(o.deviations, vec![Deviation::ImageGoneOrMoved { image: "redis:7".into() }]);
        h.cmds.borrow_mut().insert(
            cmd(DockerCall::ImageList),
            vec![CmdOut::ok("redis:7|sha256:d7\nghcr.io/example/lifeagents-master:<none>|sha256:bb\n"), CmdOut::ok("redis:7|sha256:d7\n")],
        );
        let mut j = setup(&h, false);
        let o = run(&h, &mut j, Some(&d()), None, &p, Choices::default());
        assert!(o.deviations.is_empty(), "{:?}", o.deviations);
    }

    #[test]
    fn repo_names() {
        assert_eq!(repo_of("ghcr.io/example/lifeagents-master@sha256:bbbb"), "ghcr.io/example/lifeagents-master");
        assert_eq!(repo_of("busybox:1.37@sha256:aaaa"), "busybox");
        assert_eq!(repo_of("localhost:5000/x/y:2"), "localhost:5000/x/y");
        assert_eq!(repo_of("redis:7"), "redis");
    }

    #[test]
    fn neighbour_change_is_reported() {
        let h = host();
        let mut j = setup(&h, false);
        let p = plan(&h, &j, Some(&d()));
        // Nachbar startet zwischen Vorher und Nachher neu (simuliert über eine Antwortfolge).
        h.cmds.borrow_mut().insert(
            cmd(DockerCall::ContainerInspect(&["c1".to_string()])),
            vec![
                CmdOut::ok("/paperless-webserver-1|c1|sha256:21|2026-11-04T22:29:06Z|0|running|paperless\n"),
                CmdOut::ok("/paperless-webserver-1|c1|sha256:21|2026-11-06T09:00:00Z|1|running|paperless\n"),
            ],
        );
        let o = run(&h, &mut j, Some(&d()), None, &p, Choices::default());
        assert!(!o.deviations.is_empty());
        let _ = Snapshot::default();
    }
}
