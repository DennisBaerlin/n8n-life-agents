//! Verbund über den Kern (`stack <verb> --json`, Vertrag im Kopf von `provisioning/lib/stack_core.sh`), derselbe wie unter
//! Linux: Werte, Ports, Volumes, Container, Warten bis gesund, Sperre bei laufendem Update und Weitergabe an den Kern einer
//! anderen Fassung macht nur er. Die App lädt vorher die Abbilder für `stack up` selbst (Journal, Fehlerart beim Laden)
//! und löscht sie beim Entfernen nach ihrem Journal. Dazu die Schnittstelle zum Fragebogen (Paket 4).
//! Namen und Befehle kommen aus `contract`.

use std::collections::{BTreeMap, BTreeSet, HashMap};

use crate::contract::{
    MasterCmd, BACKUP_CANDIDATES_VAR, FIRST_SERVICES, HOST_IP_VAR, HOST_NAMES_VAR, HOST_NAME_FRITZ_VAR, MASTER_IMAGE_VAR, MYFRITZ_VAR,
    PORT_RANGE, USER_FULLNAME_VAR, USER_LANG_VAR,
};
use crate::docker::{CoreVerb, Docker, DockerCall};
use crate::host::{Arch, Host};
use crate::journal::{Journal, Step};

/// Inhalt der Hinweis-Datei für den Fragebogen: je gefundenem Wert eine Zeile `KEY=wert`, nur harmlose Zeichen
/// (die Quellen in `network.rs`/`suggest.rs` filtern schon; hier noch einmal gegen Zeilenumbrüche und Steuerzeichen).
pub fn hints_text(host: &dyn Host) -> String {
    let mut lines: Vec<(&str, String)> = Vec::new();
    let route = crate::network::default_route(host);
    if let Some(r) = &route {
        lines.push((HOST_IP_VAR, r.ip.clone()));
    }
    if let Some(zone) = crate::suggest::myfritz_zone(host) {
        lines.push((MYFRITZ_VAR, zone));
    }
    // Geprüfter Name aus der FritzBox zuerst, die Namen aus dem Rechnernamen bleiben der Rückfall.
    let mut names = crate::suggest::hostname_candidates(host);
    if let Some(fritz) = route.as_ref().and_then(|r| crate::suggest::fritz_box_name(host, r)) {
        names.retain(|n| *n != fritz);
        names.insert(0, fritz.clone());
        names.truncate(4);
        lines.push((HOST_NAME_FRITZ_VAR, fritz));
    }
    if !names.is_empty() {
        lines.push((HOST_NAMES_VAR, names.join(",")));
    }
    if let Some(name) = crate::suggest::user_fullname(host) {
        lines.push((USER_FULLNAME_VAR, name));
    }
    if let Some(lang) = crate::suggest::user_lang(host) {
        lines.push((USER_LANG_VAR, lang));
    }
    let backup: Vec<String> = crate::suggest::backup_candidates(host).into_iter().map(|(k, p)| format!("{k}|{p}")).collect();
    if !backup.is_empty() {
        lines.push((BACKUP_CANDIDATES_VAR, backup.join(";")));
    }
    lines.into_iter().map(|(k, v)| format!("{k}={}\n", v.chars().filter(|c| !c.is_control()).collect::<String>())).collect()
}

/// Zwei Ports auf 127.0.0.1, die der Kern gewählt hat: n8n (`edge`, den der Tunnel nach außen bringt) und der Wizard.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
pub struct Ports {
    pub edge: u16,
    pub wizard: u16,
}

// ------------------------------------------------------------------------------------------- Abbilder aus compose.yml

fn unquote(v: &str) -> String {
    v.trim().trim_matches(['"', '\'']).to_string()
}

/// Anker aus `x-images` (`busybox: &img_busybox busybox:…@sha256:…`), ohne YAML-Bibliothek.
fn anchors(text: &str) -> HashMap<String, String> {
    text.lines()
        .filter_map(|l| l.split_once(": &"))
        .filter_map(|(_, rest)| rest.split_once(char::is_whitespace))
        .map(|(name, value)| (name.to_string(), unquote(value)))
        .collect()
}

/// Wert einer `image:`-Zeile: Anker aufgelöst, beim master `${LA_MASTER_IMAGE:-<pin>}` die Vorgabe. Ohne Release-Pin
/// (`${…:?…}`) oder mit einer anderen Variablen `None`.
fn resolve(value: &str, anchors: &HashMap<String, String>) -> Option<String> {
    let v = unquote(value);
    let v = match v.strip_prefix('*') {
        Some(name) => anchors.get(name).cloned()?,
        None => v,
    };
    let v = match v.strip_prefix("${").and_then(|r| r.strip_suffix('}')) {
        Some(inner) => inner.split_once(":-").map(|(_, pin)| pin.to_string())?,
        None => v,
    };
    (!v.is_empty() && !v.contains("${")).then_some(v)
}

/// Alle Abbilder der Compose-Datei, je einmal. Test `images_of_the_real_compose_file` liest die echte Datei.
pub fn compose_images(compose_text: &str) -> Vec<String> {
    let a = anchors(compose_text);
    let mut out: Vec<String> =
        compose_text.lines().filter_map(|l| l.trim().strip_prefix("image:")).filter_map(|v| resolve(v, &a)).collect();
    out.sort();
    out.dedup();
    out
}

/// Abbild eines Dienstes aus dem Block `services:` (Dienste mit zwei Leerzeichen eingerückt, ihr `image:` darunter).
pub fn service_image(compose_text: &str, service: &str) -> Option<String> {
    let a = anchors(compose_text);
    let (mut in_services, mut current) = (false, None);
    for line in compose_text.lines() {
        let t = line.trim();
        if t.is_empty() || t.starts_with('#') {
            continue;
        }
        if !line.starts_with(' ') {
            in_services = t == "services:";
            current = None;
        } else if in_services && line.len() - line.trim_start().len() == 2 {
            current = t.strip_suffix(':');
        } else if in_services && current == Some(service) {
            if let Some(v) = t.strip_prefix("image:") {
                return resolve(v, &a);
            }
        }
    }
    None
}

/// Ein Wert, der ins argv von `docker run` geht: ein einzelnes Wort, nie eine Option.
fn word_ok(s: &str) -> bool {
    !s.is_empty() && !s.starts_with('-') && !s.chars().any(|c| c.is_whitespace() || c.is_control())
}

/// Abbild des Kerns für `up`: `LA_MASTER_IMAGE` aus der Umgebung der App (Test-Bauten ohne Release-Pin), sonst der
/// Release-Pin der eingebauten compose.yml. Ohne beides `None`: ein Branch-Bau ändert dann nichts.
pub fn release_image(host: &dyn Host, compose_text: &str) -> Option<String> {
    match host.env(MASTER_IMAGE_VAR) {
        Some(v) => word_ok(&v).then_some(v),
        None => service_image(compose_text, "master").filter(|i| word_ok(i)),
    }
}

/// Abbilder für `stack up`: alle der compose.yml (das Abbild des Kerns statt des Pins) und davon die der Dienste, die `up`
/// startet. Fehlende aus der ersten Liste stehen im Journal und fallen beim Entfernen weg, auch die, die der master erst
/// später lädt; geladen werden hier nur die der zweiten.
fn up_images(compose_text: &str, release: &str) -> (Vec<String>, Vec<String>) {
    let pin = service_image(compose_text, "master");
    let mut all: Vec<String> = compose_images(compose_text).into_iter().filter(|i| Some(i) != pin.as_ref()).collect();
    all.push(release.to_string());
    all.sort();
    all.dedup();
    let first = FIRST_SERVICES
        .iter()
        .filter_map(|s| if *s == "master" { Some(release.to_string()) } else { service_image(compose_text, s) })
        .collect();
    (all, first)
}

/// Welche Images fehlen vor dem Start? Genau die stehen im Journal und genau die darf das Entfernen löschen.
/// „Fehlt“ nur bei Dockers eigener Antwort „No such image“; jeder andere Fehler bricht ab, denn ein falsch als
/// „fehlt“ notiertes Image eines Nachbarn würde beim Entfernen gelöscht.
pub fn missing_images(host: &dyn Host, d: &Docker, images: &[String]) -> Result<Vec<String>, String> {
    let mut out = Vec::new();
    for i in images {
        let o = d.call(host, DockerCall::ImageInspect(i))?;
        if o.success() {
            continue;
        }
        if o.stderr.to_ascii_lowercase().contains("no such image") {
            out.push(i.clone());
        } else {
            return Err(format!("Image-Abfrage scheiterte ({})", o.code));
        }
    }
    Ok(out)
}

/// Fester App-Code eines gescheiterten Ladens aus Dockers Fehlertext. Nur diese Codes verlassen die Funktion, nie der
/// Text selbst (er enthält Pfade und Namen; `report.rs` nimmt nur feste Codes). Die Muster sind Dockers eigene Meldungen.
fn pull_code(stderr: &str) -> &'static str {
    let s = stderr.to_ascii_lowercase();
    let has = |needles: &[&str]| needles.iter().any(|n| s.contains(n));
    // Nur „Programm nicht gefunden“: Dieselbe Meldung „error getting credentials“ kommt auch bei gesperrtem Schlüsselbund.
    if has(&["error getting credentials", "docker-credential-"]) && has(&["executable file not found", "not found in $path"]) {
        "docker-credentials"
    } else if has(&["no space left on device"]) {
        "docker-disk"
    } else if has(&["cannot connect to the docker daemon", "error during connect", "dockerdesktoplinuxengine"]) {
        "docker-start-timeout"
    } else if has(&["no such host", "tls handshake timeout", "i/o timeout", "network is unreachable", "dial tcp"]) {
        "docker-network"
    } else {
        "start-failed"
    }
}

// ----------------------------------------------------------------------------------------------------- Fortschritt

/// Fortschritt der Einrichtung für die Anzeige (Ereignis `core-progress`): Abbilder laden (`total_mb` 0 = Größe
/// unbekannt), Teile starten (`stack up`), alles bereit.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(tag = "stage", rename_all = "lowercase")]
pub enum Progress {
    Download { done_mb: u64, total_mb: u64 },
    Start,
    Ready,
}

const MIB: u64 = 1024 * 1024;

/// Schichten (Digest, Bytes) eines Abbilds für diese Plattform aus `docker manifest inspect --verbose`: ein Objekt (ein
/// Manifest) oder eine Liste je Plattform; das Manifest steht unter `SchemaV2Manifest` (Docker) oder `OCIManifest` (OCI).
fn layers_of(manifest: &serde_json::Value, arch: &str) -> Option<Vec<(String, u64)>> {
    let entry = match manifest {
        serde_json::Value::Array(list) => list.iter().find(|e| {
            let p = &e["Descriptor"]["platform"];
            p["os"] == "linux" && p["architecture"] == arch
        })?,
        one => one,
    };
    let m = entry.get("SchemaV2Manifest").or_else(|| entry.get("OCIManifest"))?;
    m.get("layers")?.as_array()?.iter().map(|l| Some((l.get("digest")?.as_str()?.to_string(), l.get("size")?.as_u64()?))).collect()
}

fn image_layers(host: &dyn Host, d: &Docker, image: &str, arch: &str) -> Option<Vec<(String, u64)>> {
    let out = d.call(host, DockerCall::ManifestInspect(image)).ok()?;
    if !out.success() {
        return None;
    }
    layers_of(&serde_json::from_str(&out.stdout).ok()?, arch)
}

/// Kurz-Kennung einer fertigen Schicht aus einer Zeile von `docker pull` ohne Terminal (`<12 Hex-Zeichen>: Download complete`).
fn pulled_layer(line: &str) -> Option<&str> {
    let (id, status) = line.split_once(": ")?;
    let done = matches!(status.trim(), "Download complete" | "Pull complete" | "Already exists");
    (done && id.len() == 12 && id.bytes().all(|b| b.is_ascii_hexdigit())).then_some(id)
}

/// Geladene Bytes über alle Abbilder; jede Schicht zählt einmal, auch wenn zwei Abbilder sie teilen.
struct Download {
    /// Schichten je Abbild in Lade-Reihenfolge; `None` = eine Größe war nicht zu erfahren (Anzeige ohne MB).
    images: Option<Vec<Vec<(String, u64)>>>,
    done: BTreeSet<String>,
    last: Option<Progress>,
}

impl Download {
    fn sizes(&self) -> BTreeMap<&str, u64> {
        self.images.iter().flatten().flatten().map(|(d, s)| (d.as_str(), *s)).collect()
    }
    fn progress(&self) -> Progress {
        if self.images.is_none() {
            return Progress::Download { done_mb: 0, total_mb: 0 };
        }
        let sizes = self.sizes();
        let total: u64 = sizes.values().sum();
        let done: u64 = sizes.iter().filter(|&(d, _)| self.done.contains(*d)).map(|(_, s)| s).sum();
        let total_mb = total.div_ceil(MIB).max(1);
        Progress::Download { done_mb: if done >= total { total_mb } else { done / MIB }, total_mb }
    }
    /// Eine Schicht laut Ausgabe fertig (Kurz-Kennung = die ersten 12 Hex-Zeichen des Digests).
    fn layer_done(&mut self, short: &str) {
        let hit: Vec<String> = self
            .sizes()
            .keys()
            .filter(|d| d.strip_prefix("sha256:").is_some_and(|h| h.starts_with(short)))
            .map(|d| d.to_string())
            .collect();
        self.done.extend(hit);
    }
    /// Abbild fertig geladen: alle seine Schichten zählen, auch wenn die Ausgabe sie anders nannte (containerd-Speicher).
    fn image_done(&mut self, k: usize) {
        let layers: Vec<String> =
            self.images.as_ref().and_then(|i| i.get(k)).map(|l| l.iter().map(|(d, _)| d.clone()).collect()).unwrap_or_default();
        self.done.extend(layers);
    }
    /// Meldet den Stand, wenn er sich geändert hat.
    fn emit(&mut self, on: &mut dyn FnMut(Progress)) {
        let p = self.progress();
        if self.last != Some(p) {
            self.last = Some(p);
            on(p);
        }
    }
}

// ------------------------------------------------------------------------------------------------------------ Kern

/// Gründe des Kerns (`SC_REASONS`) → fester App-Code (`report::ERROR_CODES`, Text der Oberfläche). Nur bestehende Codes:
/// neue Texte bekäme die Oberfläche erst mit eigener Freigabe. Test `every_core_reason_has_an_app_code` liest die Liste
/// aus stack_core.sh.
pub const REASON_CODES: [(&str, &str); 22] = [
    ("docker_unreachable", "docker-start-timeout"),
    ("docker_windows_mode", "docker-unsupported"),
    ("docker_too_old", "docker-capability"),
    ("docker_capability", "docker-capability"),
    ("docker_socket", "docker-capability"),
    ("disk_low", "docker-disk"),
    ("foreign_objects", "foreign-objects"),
    ("values_lost", "start-failed"),
    ("port_none_free", "no-free-port"),
    ("busy", "start-failed"),
    ("legacy_installation", "start-failed"),
    ("newer_installation", "start-failed"),
    ("older_installation", "start-failed"),
    ("pull_failed", "docker-network"),
    ("start_failed", "start-failed"),
    ("db_unhealthy", "start-failed"),
    ("not_installed", "start-failed"),
    ("master_not_running", "start-failed"),
    ("install_failed", "start-failed"),
    ("in_master", "start-failed"),
    ("data_kept", "start-failed"),
    ("internal", "start-failed"),
];

/// Fehler eines Schritts: fester App-Code und, wenn der Kern abgelehnt hat, sein Grund für den Fehlerbericht.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CoreError {
    pub code: &'static str,
    pub reason: Option<&'static str>,
}

impl CoreError {
    pub fn of(code: &'static str) -> Self {
        CoreError { code, reason: None }
    }
}

/// Ergebnis eines Kern-Laufs.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct CoreRun {
    /// Exit des Kern-Containers: 0 ok, 1 abgelehnt; alles andere (Docker 125–127, Signal) heißt ohne Ergebnis.
    pub code: i32,
    /// Die Ergebnis-Zeile (`"type":"result"`, `"v":1`), falls eine kam.
    pub result: Option<serde_json::Value>,
}

fn port(v: &serde_json::Value) -> Option<u16> {
    v.as_u64().and_then(|n| u16::try_from(n).ok())
}

impl CoreRun {
    fn field(&self, k: &str) -> Option<&serde_json::Value> {
        self.result.as_ref()?.get(k)
    }
    pub fn ok(&self) -> bool {
        self.code == 0 && self.field("ok").and_then(|v| v.as_bool()) == Some(true)
    }
    pub fn reason(&self) -> Option<&str> {
        self.field("reason")?.as_str()
    }
    pub fn ports(&self) -> Option<Ports> {
        let p = self.field("ports")?;
        Some(Ports { edge: port(p.get("edge")?)?, wizard: port(p.get("wizard")?)? })
    }
    /// `kept` des Abbaus: (was, Grund) je Eintrag, z. B. (`lifeagents_pgdata`, `volume_busy`), (`telegram-webhook`, `webhook_failed`).
    pub fn kept(&self) -> Vec<(String, String)> {
        let Some(list) = self.field("kept").and_then(|k| k.as_array()) else { return vec![] };
        list.iter().filter_map(|e| Some((e.get("what")?.as_str()?.to_string(), e.get("reason")?.as_str()?.to_string()))).collect()
    }
    /// Abbilder, die der Abbau selbst entfernt hat (nur mit `--delete-data`).
    pub fn removed_images(&self) -> Vec<String> {
        let Some(list) = self.field("removed").and_then(|r| r.get("images")).and_then(|i| i.as_array()) else { return vec![] };
        list.iter().filter_map(|i| i.as_str().map(String::from)).collect()
    }
}

/// Fester App-Code eines abgelehnten Kern-Laufs; ohne bekannten Grund (keine Ergebnis-Zeile, anderer Vertrag) `start-failed`.
pub fn core_error(run: &CoreRun) -> CoreError {
    match run.reason().and_then(|r| REASON_CODES.iter().find(|(k, _)| *k == r)) {
        Some(&(k, c)) => CoreError { code: c, reason: Some(k) },
        None => CoreError::of("start-failed"),
    }
}

/// Schritt einer Fortschritts-Zeile, nur feste Namen aus Kleinbuchstaben und Unterstrich (`lock`, `values`, `start`, …).
fn step_name(s: &str) -> Option<&str> {
    (!s.is_empty() && s.len() <= 32 && s.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')).then_some(s)
}

/// Ein Kern-Lauf. `on_step` bekommt jeden Fortschritts-Schritt, sobald er kommt. Nur Zeilen mit `"v":1` zählen: ein
/// anderer Vertrag (`"v":2`) heißt „ohne Ergebnis“. `Err` = docker ließ sich nicht starten.
pub fn run_core(host: &dyn Host, d: &Docker, verb: CoreVerb, image: &str, on_step: &mut dyn FnMut(&str)) -> Result<CoreRun, String> {
    let mut result = None;
    let out = d.call_lines(host, DockerCall::CoreRun { verb, image }, &mut |line: &str| {
        let Ok(v) = serde_json::from_str::<serde_json::Value>(line) else { return };
        if v.get("v").and_then(|x| x.as_u64()) != Some(1) {
            return;
        }
        let kind = v.get("type").and_then(|t| t.as_str()).map(str::to_owned);
        match kind.as_deref() {
            Some("progress") => {
                if let Some(s) = v.get("step").and_then(|s| s.as_str()).and_then(step_name) {
                    on_step(s);
                }
            }
            Some("result") => result = Some(v),
            _ => {}
        }
    })?;
    Ok(CoreRun { code: out.code, result })
}

/// Abbild des vorhandenen `master` (`.Config.Image`); `Ok(None)` = kein master-Container. Der Wert landet im argv von
/// `docker run`: ein unklarer Wert ist ein Fehler, nie ein Rückfall.
pub fn installed_image(host: &dyn Host, d: &Docker) -> Result<Option<String>, String> {
    let out = d.call(host, DockerCall::MasterImage)?;
    if !out.success() {
        return if out.stderr.to_ascii_lowercase().contains("no such container") {
            Ok(None)
        } else {
            Err(format!("master-Abbild nicht lesbar ({})", out.code))
        };
    }
    let image = out.stdout.trim().to_string();
    if word_ok(&image) {
        Ok(Some(image))
    } else {
        Err("master-Abbild unklar".into())
    }
}

/// Abbild für Abbau und Rückweg: das des vorhandenen master (so geht der Abbau auch ohne Netz und nach einem Update im Chat,
/// das den master tauscht), ohne master das Release-Abbild. Der Anmeldestart braucht einen master (`start_after_login`).
pub fn core_image(host: &dyn Host, d: &Docker, release: Option<&str>) -> Result<String, String> {
    match installed_image(host, d)? {
        Some(i) => Ok(i),
        None => release.map(str::to_string).ok_or_else(|| "kein Abbild für den Kern".to_string()),
    }
}

/// Läuft gerade ein Kern (z. B. ein `stack up`, dessen App beendet wurde)? `None` = unklar.
pub fn core_running(host: &dyn Host, d: &Docker) -> Option<bool> {
    let out = d.call(host, DockerCall::CoreRunning).ok()?;
    if out.success() {
        return Some(out.stdout.trim() == "true");
    }
    out.stderr.to_ascii_lowercase().contains("no such").then_some(false)
}

/// Erste Zustimmung (Nr. 8 bestätigt): fehlende Abbilder ins Journal und die für `up` selbst laden, dann `stack up` des
/// Kerns aus dem Release-Abbild. Bei einem Fehler bleiben die Einträge begonnen: der Rückweg (`journal::rollback`) nimmt
/// sie zurück. `on` bekommt den Fortschritt für die Anzeige.
pub fn core_up(host: &dyn Host, j: &mut Journal, d: &Docker, compose_text: &str, on: &mut dyn FnMut(Progress)) -> Result<Ports, CoreError> {
    let journal = |_: String| CoreError::of("journal-unreadable");
    let release = release_image(host, compose_text).ok_or(CoreError::of("start-failed"))?;
    let (all, first) = up_images(compose_text, &release);
    let missing = missing_images(host, d, &all).map_err(|_| CoreError::of("start-failed"))?;
    let seq_img =
        if missing.is_empty() { None } else { Some(j.begin(host, Step::ImagesPulled { refs: missing.clone() }).map_err(journal)?) };
    let to_pull: Vec<String> = first.into_iter().filter(|i| missing.contains(i)).collect();
    let arch = match host.arch() {
        Arch::Arm64 => "arm64",
        Arch::X64 => "amd64",
    };
    let mut dl = Download { images: to_pull.iter().map(|i| image_layers(host, d, i, arch)).collect(), done: BTreeSet::new(), last: None };
    dl.emit(on);
    for (k, image) in to_pull.iter().enumerate() {
        let out = d
            .call_lines(host, DockerCall::ImagePull(image), &mut |line: &str| {
                if let Some(id) = pulled_layer(line) {
                    dl.layer_done(id);
                    dl.emit(&mut *on);
                }
            })
            .map_err(|_| CoreError::of("docker-start-timeout"))?;
        if !out.success() {
            return Err(CoreError::of(pull_code(&out.stderr)));
        }
        dl.image_done(k);
        dl.emit(on);
    }
    let seq = j.begin(host, Step::CoreStarted).map_err(journal)?;
    on(Progress::Start);
    let run = run_core(host, d, CoreVerb::Up, &release, &mut |_: &str| {}).map_err(|_| CoreError::of("docker-start-timeout"))?;
    if !run.ok() {
        return Err(core_error(&run));
    }
    let ports = run.ports().ok_or(CoreError::of("start-failed"))?;
    if let Some(s) = seq_img {
        j.done(host, s, None).map_err(journal)?;
    }
    j.done(host, seq, None).map_err(journal)?;
    on(Progress::Ready);
    Ok(ports)
}

/// Anmeldestart nach der Einrichtung, legt nichts neu an (Plan, Prüfung Nr. 6): `stack start` des Kerns aus dem Abbild des
/// vorhandenen master (nur er kennt die Stilllegung: n8n bleibt dann aus). Ohne master oder mit unklarem Abbild startet
/// nichts; der Aufrufer versucht es bis zu seiner Frist erneut. Nur der Exit zählt (Kern-Vertrag: 0 = ok).
pub fn start_after_login(host: &dyn Host, d: &Docker) -> Result<(), String> {
    let image = installed_image(host, d)?.ok_or("kein master-Container")?;
    let run = run_core(host, d, CoreVerb::Start, &image, &mut |_: &str| {})?;
    if run.code == 0 {
        Ok(())
    } else {
        Err(format!("stack start -> {}", run.code))
    }
}

/// `stack uninstall` (Webhook, Container aller Profile, abgeleitete Volumes; mit `delete_data` auch Daten-Volumes und vom
/// Kern selbst geladene Abbilder). Abbild nach `core_image`.
pub fn core_uninstall(host: &dyn Host, d: &Docker, release: Option<&str>, delete_data: bool) -> Result<CoreRun, String> {
    let image = core_image(host, d, release)?;
    run_core(host, d, CoreVerb::Uninstall { delete_data }, &image, &mut |_: &str| {})
}

// ---------------------------------------------------------------------------------------------------- Fragebogen

fn master_json(host: &dyn Host, d: &Docker, cmd: MasterCmd) -> Result<serde_json::Value, String> {
    let out = d.call(host, DockerCall::Master(cmd))?;
    if !out.success() {
        return Err(format!("master antwortet nicht ({})", out.code));
    }
    let line = out.stdout.lines().rev().find(|l| l.trim_start().starts_with('{')).ok_or("keine JSON-Zeile")?;
    serde_json::from_str(line).map_err(|e| e.to_string())
}

/// Ergebnis-Zeile eines Kern-Aufrufs im master (`"type":"result"`, `"v":1`).
fn result_line(stdout: &str) -> Option<serde_json::Value> {
    stdout
        .lines()
        .rev()
        .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
        .find(|v| v.get("v").and_then(|x| x.as_u64()) == Some(1) && v.get("type").and_then(|t| t.as_str()) == Some("result"))
}

/// Nur `http://127.0.0.1:<port>/…` mit einem Port der Kern-Spanne: Der Container der App kann so keine fremde Seite
/// unterschieben.
fn local_wizard_url(url: &str) -> bool {
    let Some((port, _)) = url.strip_prefix("http://127.0.0.1:").and_then(|r| r.split_once('/')) else { return false };
    port.parse::<u16>().is_ok_and(|p| (PORT_RANGE.0..=PORT_RANGE.1).contains(&p)) && !url.contains(char::is_whitespace)
}

/// Frische Einmal-Adresse des Fragebogens über `stack wizard-url --hints-stdin` im master; die Hinweise (`hints_text`) gehen
/// dabei über stdin, nie ins argv (für jeden Prozess lesbar). Ohne Funde eine leere Datei, damit keine alten Werte stehen
/// bleiben.
pub fn wizard_url(host: &dyn Host, d: &Docker) -> Result<String, String> {
    wizard_url_with(host, d, &hints_text(host))
}

/// Wie `wizard_url` mit schon gesammelten Hinweisen (das Sammeln fragt FritzBox und Namensdienst, dauert Sekunden; wer
/// mehrmals fragt, sammelt einmal).
pub fn wizard_url_with(host: &dyn Host, d: &Docker, hints: &str) -> Result<String, String> {
    let out = d.call_stdin(host, DockerCall::MasterIn(MasterCmd::StackWizardUrl), hints)?;
    let v = result_line(&out.stdout).ok_or("keine Ergebnis-Zeile")?;
    if v.get("ok").and_then(|o| o.as_bool()) != Some(true) {
        return Err("kein Link".into());
    }
    let url = v.get("url").and_then(|u| u.as_str()).ok_or("ohne url")?.to_string();
    if local_wizard_url(&url) {
        Ok(url)
    } else {
        Err("Wizard-Adresse nicht auf diesem Rechner".into())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum WizardPhase {
    /// Fragen, Installation, Verbinden laufen im Wizard (auch „failed“: Der Wizard zeigt seinen Fehler selbst).
    Running,
    /// `handoff`: Der Wizard ist fertig, die App fragt selbst nach dem Dauerbetrieb (System-Passwort).
    Handoff,
    /// `master` antwortet nicht oder kennt den Befehl nicht: Platzhalter-Seite.
    Unavailable,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct WizardStatus {
    pub phase: WizardPhase,
    /// Benutzername des Bots für „Telegram öffnen“ (`https://t.me/<bot>`), leer bis bekannt.
    pub bot: String,
    /// Im Fragebogen gewählte Sprache (`lang::SUPPORTED`), sonst `None`.
    pub lang: Option<&'static str>,
}

impl WizardStatus {
    pub fn unavailable() -> Self {
        WizardStatus { phase: WizardPhase::Unavailable, bot: String::new(), lang: None }
    }
}

pub fn wizard_status(host: &dyn Host, d: &Docker) -> WizardStatus {
    let Ok(v) = master_json(host, d, MasterCmd::WizardStatus) else {
        return WizardStatus::unavailable();
    };
    let lang = v.get("lang").and_then(|l| l.as_str()).and_then(crate::lang::parse);
    let phase = match v.get("phase").and_then(|p| p.as_str()) {
        // backup_dir | backup_done: Änderungs-Modus (Menüpunkt „Sicherungsordner ändern …“), läuft, bis er sich selbst beendet.
        Some("questions" | "installing" | "failed" | "pairing" | "connected" | "backup_dir" | "backup_done") => WizardPhase::Running,
        Some("handoff") => WizardPhase::Handoff,
        _ => WizardPhase::Unavailable,
    };
    let bot = v.get("bot").and_then(|b| b.as_str()).unwrap_or("").to_string();
    // Telegram-Benutzernamen: 5–32 Zeichen, Buchstaben, Ziffern, Unterstrich.
    let bot = if bot.len() <= 32 && bot.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') { bot } else { String::new() };
    WizardStatus { phase, bot, lang }
}

/// Nach der letzten App-Seite: Der Wizard löscht seinen Fortschritt und endet.
pub fn power_done(host: &dyn Host, d: &Docker) -> Result<(), String> {
    let out = d.call(host, DockerCall::Master(MasterCmd::PowerDone))?;
    if out.success() {
        Ok(())
    } else {
        Err(format!("master antwortet nicht ({})", out.code))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{CmdOut, FakeHost};
    use crate::journal::{self, Status};

    /// `<name>.fritz.box` zur Laufzeit zusammengesetzt: privacy_lint weist jeden solchen Namen als Literal ab.
    fn fb(name: &str) -> String {
        format!("{name}.fritz.box")
    }

    fn d() -> Docker {
        Docker { bin: "docker".into(), context: "desktop-linux".into() }
    }
    fn cmd(call: DockerCall) -> String {
        format!("docker {}", d().args(&call).join(" "))
    }

    const MASTER_IMG: &str = "ghcr.io/example/master@sha256:cccc";
    // Wie provisioning/compose/compose.yml: Images nur über Anker aus x-images, master mit Release-Pin.
    const COMPOSE: &str = "name: lifeagents\nx-images:\n  busybox: &img_busybox busybox:1.37@sha256:aaaa\n  postgres: &img_postgres \"postgres:17@sha256:bbbb\"\n  caddy: &img_caddy caddy:2@sha256:dddd\n  n8n: &img_n8n n8n:2@sha256:eeee\n  master: &img_master ${LA_MASTER_IMAGE:-ghcr.io/example/master@sha256:cccc}\n# Kommentar am Zeilenanfang\nservices:\n  anchor:\n    image: *img_busybox\n  postgres:\n    image: *img_postgres\n# noch ein Kommentar\n  n8n:\n    image: *img_n8n\n  master:\n    environment:\n      X: 1\n    image: *img_master\n  edge:\n    image: *img_caddy\nvolumes:\n  pgdata:\n";
    /// Branch-Stand ohne Release-Pin (neutrale Form).
    const NEUTRAL: &str = "name: lifeagents\nx-images:\n  busybox: &img_busybox busybox:1.37@sha256:aaaa\n  postgres: &img_postgres \"postgres:17@sha256:bbbb\"\nservices:\n  anchor:\n    image: *img_busybox\n  master:\n    image: ${LA_MASTER_IMAGE:?LA_MASTER_IMAGE fehlt}\n  postgres:\n    image: *img_postgres\n";

    const UP_OK: &str = "{\"v\":1,\"type\":\"progress\",\"verb\":\"up\",\"step\":\"lock\"}\n{\"v\":1,\"type\":\"progress\",\"verb\":\"up\",\"step\":\"start\"}\n{\"v\":1,\"type\":\"result\",\"verb\":\"up\",\"ok\":true,\"changed\":true,\"pulled\":[],\"ports\":{\"edge\":5880,\"wizard\":5881},\"version\":\"v0.51.0\"}\n";

    fn up_cmd(image: &str) -> String {
        cmd(DockerCall::CoreRun { verb: CoreVerb::Up, image })
    }

    /// Docker antwortet wie bei einem frischen Rechner: busybox schon da, die übrigen Abbilder fehlen, Laden und Kern ok.
    fn fresh() -> FakeHost {
        let h = FakeHost::mac();
        h.set(&cmd(DockerCall::ImageInspect("busybox:1.37@sha256:aaaa")), CmdOut::ok("sha256:aaaa\n"));
        for i in ["postgres:17@sha256:bbbb", "caddy:2@sha256:dddd", "n8n:2@sha256:eeee", MASTER_IMG] {
            h.set(&cmd(DockerCall::ImageInspect(i)), CmdOut::fail(1, &format!("Error: No such image: {i}")));
            h.set(&cmd(DockerCall::ImagePull(i)), CmdOut::ok(""));
        }
        h.set(&up_cmd(MASTER_IMG), CmdOut::ok(UP_OK));
        h
    }

    fn up(h: &FakeHost, j: &mut Journal) -> Result<Ports, CoreError> {
        core_up(h, j, &d(), COMPOSE, &mut |_: Progress| {})
    }

    #[test]
    fn images_from_compose_skip_variables() {
        assert_eq!(compose_images(NEUTRAL), vec!["busybox:1.37@sha256:aaaa", "postgres:17@sha256:bbbb"]);
    }

    #[test]
    fn images_follow_anchors_and_the_release_pin() {
        let text = "x-images:\n  master: &img_master ${LA_MASTER_IMAGE:-ghcr.io/example/master@sha256:cccc}\nservices:\n  master:\n    image: *img_master\n  edge:\n    image: 'caddy:2@sha256:dddd'\n  other:\n    image: ${OTHER_IMAGE}\n";
        assert_eq!(compose_images(text), vec!["caddy:2@sha256:dddd", "ghcr.io/example/master@sha256:cccc"]);
    }

    #[test]
    fn image_of_each_service() {
        assert_eq!(service_image(COMPOSE, "anchor").as_deref(), Some("busybox:1.37@sha256:aaaa"));
        assert_eq!(service_image(COMPOSE, "edge").as_deref(), Some("caddy:2@sha256:dddd"));
        assert_eq!(service_image(COMPOSE, "master").as_deref(), Some(MASTER_IMG), "Kommentare und tiefere Schlüssel stören nicht");
        assert_eq!(service_image(COMPOSE, "pgdata"), None, "Volumes sind keine Dienste");
        assert_eq!(service_image(NEUTRAL, "master"), None, "ohne Release-Pin kein Abbild");
    }

    #[test]
    fn images_of_the_real_compose_file() {
        let text = include_str!("../../../compose/compose.yml");
        let images = compose_images(text);
        assert!(images.iter().all(|i| i.contains("@sha256:") && !i.contains('*') && !i.contains("${")), "{images:?}");
        let pinned = text.lines().filter(|l| l.contains(": &img_") && l.contains("@sha256:")).count();
        assert_eq!(images.len(), pinned, "jedes Image aus x-images genau einmal: {images:?}");
        for s in FIRST_SERVICES {
            let i = service_image(text, s).unwrap_or_else(|| panic!("kein Abbild für {s}"));
            assert!(images.contains(&i), "{s}: {i}");
        }
    }

    #[test]
    fn first_start_pulls_the_missing_images_then_runs_the_core() {
        let h = fresh();
        let mut j = Journal::default();
        let mut steps = Vec::new();
        let ports = core_up(&h, &mut j, &d(), COMPOSE, &mut |p: Progress| steps.push(p)).unwrap();
        assert_eq!(ports, Ports { edge: 5880, wizard: 5881 });
        let entries: Vec<Step> = j.entries.iter().map(|e| e.step.clone()).collect();
        // Alle fehlenden stehen im Journal, auch n8n (lädt erst der master); geladen werden nur die für `up`.
        assert_eq!(
            entries,
            vec![
                Step::ImagesPulled {
                    refs: vec![
                        "caddy:2@sha256:dddd".into(),
                        MASTER_IMG.into(),
                        "n8n:2@sha256:eeee".into(),
                        "postgres:17@sha256:bbbb".into()
                    ]
                },
                Step::CoreStarted
            ]
        );
        assert!(j.entries.iter().all(|e| e.state == journal::State::Done));
        let pulled = h.calls_starting("docker --context desktop-linux image pull");
        assert_eq!(pulled.len(), 3, "{pulled:?}");
        assert!(!pulled.iter().any(|c| c.contains("n8n") || c.contains("busybox")));
        let calls = h.calls.borrow().clone();
        let pos = |s: String| calls.iter().position(|c| *c == s).unwrap();
        assert!(pos(cmd(DockerCall::ImagePull(MASTER_IMG))) < pos(up_cmd(MASTER_IMG)), "der Kern läuft aus dem schon geladenen Abbild");
        // Ohne Größen vom Register: Laden ohne MB, dann Starten und Fertig.
        assert_eq!(steps, vec![Progress::Download { done_mb: 0, total_mb: 0 }, Progress::Start, Progress::Ready]);
        // Kein Wert der Installation verlässt die App: weder Passwort noch Ports im argv des Kerns.
        assert!(!up_cmd(MASTER_IMG).contains("LA_PG_SUPERPW") && !up_cmd(MASTER_IMG).contains("588"));
    }

    /// Erfundene Schicht: Digest aus einem wiederholten Hex-Zeichen, Größe in MiB.
    fn layer(c: char, mib: u64) -> String {
        format!("{{\"digest\":\"sha256:{}\",\"size\":{}}}", c.to_string().repeat(64), mib * MIB)
    }

    /// MB aus den Größen beim Register; je fertiger Schicht ein Schritt, jede Schicht zählt einmal. Eine Ausgabe ohne
    /// erkennbare Schichten (containerd-Speicher) zählt das ganze Abbild, sobald es geladen ist.
    #[test]
    fn download_progress_counts_each_layer_once() {
        let h = fresh();
        h.set(
            &cmd(DockerCall::ManifestInspect("postgres:17@sha256:bbbb")),
            CmdOut::ok(&format!("{{\"Ref\":\"x\",\"SchemaV2Manifest\":{{\"layers\":[{},{}]}}}}", layer('a', 2), layer('b', 3))),
        );
        // Mehrere Plattformen: nur die des Rechners (FakeHost::mac ist arm64) zählt.
        h.set(
            &cmd(DockerCall::ManifestInspect(MASTER_IMG)),
            CmdOut::ok(&format!(
                "[{{\"Descriptor\":{{\"platform\":{{\"architecture\":\"amd64\",\"os\":\"linux\"}}}},\"OCIManifest\":{{\"layers\":[{}]}}}},{{\"Descriptor\":{{\"platform\":{{\"architecture\":\"arm64\",\"os\":\"linux\"}}}},\"OCIManifest\":{{\"layers\":[{}]}}}}]",
                layer('e', 9),
                layer('d', 4)
            )),
        );
        h.set(
            &cmd(DockerCall::ManifestInspect("caddy:2@sha256:dddd")),
            CmdOut::ok(&format!("{{\"SchemaV2Manifest\":{{\"layers\":[{}]}}}}", layer('c', 1))),
        );
        h.set(
            &cmd(DockerCall::ImagePull("postgres:17@sha256:bbbb")),
            CmdOut::ok("17: Pulling from library/postgres\naaaaaaaaaaaa: Pulling fs layer\naaaaaaaaaaaa: Download complete\nbbbbbbbbbbbb: Download complete\naaaaaaaaaaaa: Pull complete\n"),
        );
        h.set(&cmd(DockerCall::ImagePull(MASTER_IMG)), CmdOut::ok("sha256: Pulling from example/master\nirgendwas: done\n"));
        h.set(&cmd(DockerCall::ImagePull("caddy:2@sha256:dddd")), CmdOut::ok("cccccccccccc: Already exists\n"));
        let mut seen = Vec::new();
        core_up(&h, &mut Journal::default(), &d(), COMPOSE, &mut |p: Progress| seen.push(p)).unwrap();
        let dl = |done_mb| Progress::Download { done_mb, total_mb: 10 };
        assert_eq!(seen, vec![dl(0), dl(2), dl(5), dl(9), dl(10), Progress::Start, Progress::Ready]);
        assert_eq!(serde_json::to_string(&dl(2)).unwrap(), "{\"stage\":\"download\",\"done_mb\":2,\"total_mb\":10}");
        assert_eq!(serde_json::to_string(&Progress::Start).unwrap(), "{\"stage\":\"start\"}");
    }

    #[test]
    fn pull_lines_name_only_finished_layers() {
        assert_eq!(pulled_layer("0123456789ab: Download complete"), Some("0123456789ab"));
        assert_eq!(pulled_layer("0123456789ab: Already exists"), Some("0123456789ab"));
        for no in ["0123456789ab: Pulling fs layer", "Digest: sha256:0123", "Status: Downloaded newer image", "0123456789az: Pull complete"]
        {
            assert_eq!(pulled_layer(no), None, "{no}");
        }
    }

    #[test]
    fn test_build_takes_the_master_image_from_the_environment() {
        let test_img = "ghcr.io/example/master@sha256:ffff";
        let h = fresh().with_env("LA_MASTER_IMAGE", test_img);
        h.set(&cmd(DockerCall::ImageInspect(test_img)), CmdOut::fail(1, "Error: No such image"));
        h.set(&cmd(DockerCall::ImagePull(test_img)), CmdOut::ok(""));
        h.set(&up_cmd(test_img), CmdOut::ok(UP_OK));
        up(&h, &mut Journal::default()).unwrap();
        assert!(h.called(&up_cmd(test_img)));
        assert!(!h.called(&cmd(DockerCall::ImagePull(MASTER_IMG))), "der Pin wird dann nicht geladen");
    }

    #[test]
    fn without_release_pin_nothing_changes() {
        let h = fresh();
        let mut j = Journal::default();
        assert_eq!(core_up(&h, &mut j, &d(), NEUTRAL, &mut |_: Progress| {}).unwrap_err(), CoreError::of("start-failed"));
        assert!(j.entries.is_empty());
        assert!(h.calls.borrow().is_empty(), "{:?}", h.calls.borrow());
        let h = fresh().with_env("LA_MASTER_IMAGE", "--privileged");
        assert!(release_image(&h, COMPOSE).is_none(), "nie eine Option ins argv");
    }

    #[test]
    fn unclear_image_query_never_counts_as_missing() {
        let h = fresh();
        h.set(&cmd(DockerCall::ImageInspect("busybox:1.37@sha256:aaaa")), CmdOut::fail(1, "Cannot connect to the Docker daemon"));
        let mut j = Journal::default();
        assert!(up(&h, &mut j).is_err());
        assert!(j.entries.is_empty(), "nichts notiert, nichts geladen");
        assert!(h.calls_starting("docker --context desktop-linux image pull").is_empty());
    }

    /// Eine Meldung von Docker mit erfundenen Pfaden; der Fehler-Code nennt nur die Ursache, nie den Text.
    #[test]
    fn failed_pull_names_its_cause_and_stays_begun_for_the_way_back() {
        let cases = [
            (
                "error getting credentials - err: exec: \"docker-credential-desktop\": executable file not found in $PATH, out: ``",
                "docker-credentials",
            ),
            (
                "Error response from daemon: Get \"https://registry-1.docker.io/v2/\": dial tcp: lookup registry-1.docker.io: no such host",
                "docker-network",
            ),
            ("write /var/lib/docker/tmp/x: no space left on device", "docker-disk"),
            (
                "Cannot connect to the Docker daemon at unix:///Users/erika/.docker/run/docker.sock. Is the docker daemon running?",
                "docker-start-timeout",
            ),
            // Schlüsselbund gesperrt: dieselbe Einleitung, aber kein fehlendes Programm.
            ("error getting credentials - err: exit status 1, out: `User interaction is not allowed.`", "start-failed"),
            ("manifest unknown", "start-failed"),
        ];
        for (stderr, want) in cases {
            let h = fresh();
            h.set(&cmd(DockerCall::ImagePull("postgres:17@sha256:bbbb")), CmdOut::fail(1, stderr));
            let mut j = Journal::default();
            let e = up(&h, &mut j).unwrap_err();
            assert_eq!(e, CoreError::of(want), "{stderr}");
            assert!(crate::report::ERROR_CODES.contains(&e.code));
            assert!(
                matches!(j.status(), Status::Interrupted { step: Step::ImagesPulled { .. } }),
                "geladene Abbilder fallen beim Rückweg weg"
            );
            assert!(!h.called(&up_cmd(MASTER_IMG)), "ohne Abbilder kein Kern");
        }
    }

    #[test]
    fn rejected_up_maps_the_reason_and_stays_begun() {
        let h = fresh();
        h.set(
            &up_cmd(MASTER_IMG),
            CmdOut::fail(1, "").with_stdout(
                "{\"v\":1,\"type\":\"result\",\"verb\":\"up\",\"ok\":false,\"reason\":\"port_none_free\",\"detail\":\"Zwischen 5880 und 5899 /Users/erika\"}\n",
            ),
        );
        let mut j = Journal::default();
        assert_eq!(up(&h, &mut j).unwrap_err(), CoreError { code: "no-free-port", reason: Some("port_none_free") });
        assert!(matches!(j.status(), Status::Interrupted { step: Step::CoreStarted }));
    }

    /// Ohne Ergebnis-Zeile (Name belegt: Docker-Exit 125, Signal) oder mit anderem Vertrag zählt der Lauf als gescheitert.
    #[test]
    fn up_without_a_valid_result_failed() {
        for (code, stdout) in [
            (125, ""),
            (137, "{\"v\":1,\"type\":\"progress\",\"verb\":\"up\",\"step\":\"start\"}\n"),
            (0, "{\"v\":2,\"type\":\"result\",\"verb\":\"up\",\"ok\":true,\"ports\":{\"edge\":5880,\"wizard\":5881}}\n"),
            (0, "{\"v\":1,\"type\":\"result\",\"verb\":\"up\",\"ok\":true}\n"),
        ] {
            let h = fresh();
            h.set(
                &up_cmd(MASTER_IMG),
                CmdOut { code, stdout: stdout.into(), stderr: "docker: Error response from daemon: Conflict".into() },
            );
            let e = up(&h, &mut Journal::default()).unwrap_err();
            assert_eq!(e, CoreError::of("start-failed"), "{code} {stdout}");
        }
    }

    #[test]
    fn every_core_reason_has_an_app_code() {
        let core = include_str!("../../../lib/stack_core.sh");
        let line = core.lines().find_map(|l| l.strip_prefix("SC_REASONS=\"")).expect("SC_REASONS in stack_core.sh");
        let reasons: Vec<&str> = line.trim_end_matches('"').split_whitespace().collect();
        let known: Vec<&str> = REASON_CODES.iter().map(|(r, _)| *r).collect();
        assert_eq!(known, reasons, "REASON_CODES und SC_REASONS (stack_core.sh) in derselben Reihenfolge halten");
        for (r, c) in REASON_CODES {
            assert!(crate::report::ERROR_CODES.contains(&c), "{r} -> {c}: Code fehlt in ERROR_CODES");
        }
    }

    #[test]
    fn port_range_is_the_one_of_the_core() {
        let core = include_str!("../../../lib/stack_core.sh");
        let val = |k: &str| core.lines().find_map(|l| l.strip_prefix(k)).and_then(|v| v.trim().parse::<u16>().ok()).expect(k);
        assert_eq!(PORT_RANGE, (val("SC_PORT_FIRST="), val("SC_PORT_LAST=")), "contract::PORT_RANGE = Spanne des Kerns");
    }

    #[test]
    fn steps_come_only_with_known_characters() {
        assert_eq!(step_name("values"), Some("values"));
        let long = "a".repeat(33);
        for bad in ["", "Start", "start now", "../x", long.as_str()] {
            assert_eq!(step_name(bad), None, "{bad}");
        }
    }

    /// Rechner mit Netz, FritzBox (MyFRITZ), Gerätenamen, Nutzername und Sprache (alles erfunden).
    fn home_mac() -> FakeHost {
        let h = FakeHost::mac()
            .on("/sbin/route -n get default", CmdOut::ok("  interface: en0\n"))
            .on("/usr/sbin/ipconfig getifaddr en0", CmdOut::ok("192.168.178.20\n"))
            .on("/usr/sbin/scutil --get LocalHostName", CmdOut::ok("Erikas-Mac-mini\n"))
            .on("/usr/sbin/scutil --get ComputerName", CmdOut::ok("Erikas Mac mini\n"))
            .on("/usr/bin/id -F", CmdOut::ok("Erika Beispiel\n"))
            .on("/usr/bin/defaults read -g AppleLanguages", CmdOut::ok("(\n    \"de-DE\"\n)\n"));
        *h.peer_cert.borrow_mut() = Some(
            rcgen::generate_simple_self_signed(vec!["fritz.box".into(), "deine-domain.myfritz.net".into()]).unwrap().cert.der().to_vec(),
        );
        h
    }

    fn url_ok(url: &str) -> CmdOut {
        CmdOut::ok(&format!("{{\"v\":1,\"type\":\"progress\",\"verb\":\"wizard-url\",\"step\":\"done\"}}\n{{\"v\":1,\"type\":\"result\",\"verb\":\"wizard-url\",\"ok\":true,\"url\":\"{url}\"}}\n"))
    }

    #[test]
    fn hints_go_to_the_master_over_stdin_only() {
        let h = home_mac();
        h.set(&cmd(DockerCall::MasterIn(MasterCmd::StackWizardUrl)), url_ok("http://127.0.0.1:5881/start?t=0123abcd"));
        assert_eq!(wizard_url(&h, &d()).unwrap(), "http://127.0.0.1:5881/start?t=0123abcd");
        let log = h.stdin_log.borrow().clone();
        assert_eq!(log.len(), 1);
        let (line, input) = &log[0];
        assert!(line.ends_with("exec --interactive lifeagents-master stack wizard-url --hints-stdin --json"), "{line}");
        assert_eq!(
            input,
            "LA_HOST_IP=192.168.178.20\nLA_MYFRITZ_ZONE=deine-domain.myfritz.net\nLA_HOST_NAME_CANDIDATES=erikas-mac-mini,erikasmacmini\nLA_USER_FULLNAME=Erika Beispiel\nLA_USER_LANG=de\n"
        );
        // Kein privater Wert im argv (für jeden Prozess lesbar).
        for v in ["192.168", "myfritz", "Erika", "erikas"] {
            assert!(!line.contains(v), "{v} im argv: {line}");
        }
    }

    #[test]
    fn name_from_the_fritz_box_comes_first() {
        // In der FritzBox umbenannt: Der geprüfte Name passt zu keinem Kandidaten aus dem Rechnernamen.
        let h = home_mac().on("/sbin/route -n get default", CmdOut::ok("    gateway: 192.168.178.10\n  interface: en0\n"));
        *h.ptr.borrow_mut() = Some(fb("Erika-Buero"));
        let text = hints_text(&h);
        assert!(text.contains("LA_HOST_NAME_FRITZ=erika-buero\n"), "{text}");
        assert!(text.contains("LA_HOST_NAME_CANDIDATES=erika-buero,erikas-mac-mini,erikasmacmini\n"), "{text}");
        // Nicht umbenannt: kein doppelter Kandidat.
        *h.ptr.borrow_mut() = Some(fb("erikas-mac-mini"));
        assert!(hints_text(&h).contains("LA_HOST_NAME_CANDIDATES=erikas-mac-mini,erikasmacmini\n"));
        // Kein FritzBox-Router: keine Zeile, Kandidaten wie bisher.
        *h.ptr.borrow_mut() = None;
        let text = hints_text(&h);
        assert!(!text.contains("LA_HOST_NAME_FRITZ"), "{text}");
        assert!(text.contains("LA_HOST_NAME_CANDIDATES=erikas-mac-mini,erikasmacmini\n"));
    }

    #[test]
    fn without_findings_the_hints_file_is_emptied() {
        let h = FakeHost::mac();
        h.set(&cmd(DockerCall::MasterIn(MasterCmd::StackWizardUrl)), url_ok("http://127.0.0.1:5881/start?t=1"));
        wizard_url(&h, &d()).unwrap();
        assert_eq!(h.stdin_log.borrow()[0].1, "", "leere Datei überschreibt alte Werte");
    }

    #[test]
    fn wizard_url_must_be_local_and_in_the_core_range() {
        let h = FakeHost::mac();
        for (url, ok) in [
            ("http://127.0.0.1:5899/start?t=0123abcd", true),
            ("http://127.0.0.1:8000/", false),
            ("http://127.0.0.1:5881", false),
            ("https://example.com/phish", false),
            ("http://127.0.0.1:5881/x y", false),
        ] {
            h.set(&cmd(DockerCall::MasterIn(MasterCmd::StackWizardUrl)), url_ok(url));
            assert_eq!(wizard_url(&h, &d()).is_ok(), ok, "{url}");
        }
        h.set(
            &cmd(DockerCall::MasterIn(MasterCmd::StackWizardUrl)),
            CmdOut::fail(1, "").with_stdout(
                "{\"v\":1,\"type\":\"result\",\"verb\":\"wizard-url\",\"ok\":false,\"reason\":\"master_not_running\",\"detail\":\"x\"}\n",
            ),
        );
        assert!(wizard_url(&h, &d()).is_err());
    }

    #[test]
    fn wizard_phases_of_package_4() {
        let h = FakeHost::mac();
        assert_eq!(wizard_status(&h, &d()).phase, WizardPhase::Unavailable);
        for (raw, want) in [
            ("questions", WizardPhase::Running),
            ("installing", WizardPhase::Running),
            ("failed", WizardPhase::Running),
            ("pairing", WizardPhase::Running),
            ("connected", WizardPhase::Running),
            ("handoff", WizardPhase::Handoff),
            ("unbekannt", WizardPhase::Unavailable),
        ] {
            h.set(&cmd(DockerCall::Master(MasterCmd::WizardStatus)), CmdOut::ok(&format!("{{\"phase\":\"{raw}\",\"step\":\"x\"}}\n")));
            assert_eq!(wizard_status(&h, &d()).phase, want, "{raw}");
        }
        h.set(&cmd(DockerCall::Master(MasterCmd::WizardStatus)), CmdOut::ok("{\"phase\":\"handoff\",\"bot\":\"x/../evil\"}\n"));
        assert_eq!(wizard_status(&h, &d()).bot, "");
        h.set(&cmd(DockerCall::Master(MasterCmd::WizardStatus)), CmdOut::ok("{\"phase\":\"handoff\",\"bot\":\"erika_helfer_bot\"}\n"));
        assert_eq!(wizard_status(&h, &d()).bot, "erika_helfer_bot");
    }

    #[test]
    fn wizard_reports_the_chosen_language() {
        let h = FakeHost::mac();
        h.set(&cmd(DockerCall::Master(MasterCmd::WizardStatus)), CmdOut::ok("{\"phase\":\"questions\",\"lang\":\"ko\"}\n"));
        assert_eq!(wizard_status(&h, &d()).lang, Some("ko"));
        h.set(&cmd(DockerCall::Master(MasterCmd::WizardStatus)), CmdOut::ok("{\"phase\":\"questions\",\"lang\":\"../x\"}\n"));
        assert_eq!(wizard_status(&h, &d()).lang, None, "nur bekannte Sprachen");
        h.set(&cmd(DockerCall::Master(MasterCmd::WizardStatus)), CmdOut::ok("{\"phase\":\"questions\"}\n"));
        assert_eq!(wizard_status(&h, &d()).lang, None);
    }

    fn core_start_cmd() -> String {
        cmd(DockerCall::CoreRun { verb: CoreVerb::Start, image: MASTER_IMG })
    }

    // Der Kern (sc_start) lässt n8n auf einer stillgelegten Installation aus; die App startet nie selbst Container.
    #[test]
    fn login_start_runs_the_core_of_the_master_image() {
        let h = FakeHost::mac().on(&cmd(DockerCall::MasterImage), CmdOut::ok(&format!("{MASTER_IMG}\n")));
        h.set(&core_start_cmd(), CmdOut::ok("{\"v\":1,\"type\":\"result\",\"verb\":\"start\",\"ok\":true,\"started\":[\"anchor\"]}\n"));
        start_after_login(&h, &d()).unwrap();
        assert!(h.called(&core_start_cmd()));
        h.set(&core_start_cmd(), CmdOut::fail(1, "stack start: busy"));
        assert!(start_after_login(&h, &d()).is_err());
    }

    #[test]
    fn login_start_trusts_only_the_exit_code() {
        for out in ["", "{\"v\":2,\"type\":\"result\",\"ok\":false}\n"] {
            let h = FakeHost::mac().on(&cmd(DockerCall::MasterImage), CmdOut::ok(&format!("{MASTER_IMG}\n")));
            h.set(&core_start_cmd(), CmdOut::ok(out));
            assert!(start_after_login(&h, &d()).is_ok(), "{out}");
        }
    }

    // Ohne master-Container oder mit seltsamem Abbild-Namen startet nichts.
    #[test]
    fn login_start_starts_nothing_when_the_master_is_unclear() {
        for image in [
            CmdOut::fail(1, "Error: No such container: lifeagents-master"),
            CmdOut::fail(1, "Cannot connect to the Docker daemon"),
            CmdOut::ok("\n"),
            CmdOut::ok("--privileged\n"),
            CmdOut::ok("a b\n"),
        ] {
            let h = FakeHost::mac().on(&cmd(DockerCall::MasterImage), image);
            assert!(start_after_login(&h, &d()).is_err());
            assert!(h.calls_starting("docker --context desktop-linux run").is_empty(), "{:?}", h.calls.borrow());
        }
    }

    #[test]
    fn uninstall_runs_in_the_master_image_and_falls_back_to_the_release() {
        let down = |image: &str| cmd(DockerCall::CoreRun { verb: CoreVerb::Uninstall { delete_data: true }, image });
        let done = "{\"v\":1,\"type\":\"result\",\"verb\":\"uninstall\",\"ok\":true,\"removed\":{\"containers\":4,\"volumes\":[\"lifeagents_pgdata\"],\"images\":[\"n8n:2@sha256:eeee\"]},\"kept\":[{\"what\":\"ghcr.io/example/master@sha256:cccc\",\"reason\":\"image_in_use\"}]}\n";
        // Nach einem Update im Chat trägt der master ein anderes Abbild als die App: dessen Kern baut ab, auch ohne Netz.
        let updated = "ghcr.io/example/master@sha256:9999";
        let h = FakeHost::mac().on(&cmd(DockerCall::MasterImage), CmdOut::ok(&format!("{updated}\n"))).on(&down(updated), CmdOut::ok(done));
        let run = core_uninstall(&h, &d(), Some(MASTER_IMG), true).unwrap();
        assert!(run.ok());
        assert_eq!(run.removed_images(), vec!["n8n:2@sha256:eeee"]);
        assert_eq!(run.kept(), vec![(MASTER_IMG.to_string(), "image_in_use".to_string())]);
        let h = FakeHost::mac()
            .on(&cmd(DockerCall::MasterImage), CmdOut::fail(1, "Error: No such container: lifeagents-master"))
            .on(&down(MASTER_IMG), CmdOut::ok(done));
        assert!(core_uninstall(&h, &d(), Some(MASTER_IMG), true).unwrap().ok());
        assert!(core_uninstall(&h, &d(), None, true).is_err(), "ohne master und ohne Release kein Abbau");
    }

    #[test]
    fn a_running_core_is_seen() {
        for (out, want) in [
            (CmdOut::ok("true\n"), Some(true)),
            (CmdOut::ok("false\n"), Some(false)),
            (CmdOut::fail(1, "Error: No such container: lifeagents-core"), Some(false)),
            (CmdOut::fail(1, "Cannot connect to the Docker daemon"), None),
        ] {
            let h = FakeHost::mac().on(&cmd(DockerCall::CoreRunning), out);
            assert_eq!(core_running(&h, &d()), want);
        }
    }
}
