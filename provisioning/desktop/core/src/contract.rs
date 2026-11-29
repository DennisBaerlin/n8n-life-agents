//! Die schmale Schnittstelle zwischen Start-App und dem Rest des Systems, an einer Stelle.
//!
//! Namen des Docker-Verbunds und seines Kerns (`provisioning/compose/stack.sh`, Vertrag im Kopf von
//! `provisioning/lib/stack_core.sh`), Befehle des Fragebogens (`ctl.js`). Ändert sich dort etwas, ändert sich nur diese
//! Datei. Die Compose-Datei trägt die App eingebaut (Release-Pin des master); Werte, Volumes und Container legt der Kern an.

/// Compose-Projektname (`LA_PROJECT`, Standard). Jedes Objekt trägt ihn im Namen.
pub const PROJECT: &str = "lifeagents";
/// Label an allen Diensten, Netzen und Volumes; Wert = Projektname. Ein Treffer mit unserem Namen, aber ohne
/// dieses Label, heißt Abbruch (Plan, Einwand 29).
pub const LABEL: &str = "io.lifeagents.install";
/// Dienste, die `stack up` startet. Ihre Abbilder lädt die App vorher selbst (Journal, Fehlerart beim Laden); die
/// übrigen lädt der `master` später selbst.
pub const FIRST_SERVICES: [&str; 4] = ["anchor", "postgres", "master", "edge"];
/// Container-Name des `master` (für `docker exec`), Muster `<projekt>-<dienst>`.
pub const MASTER_CONTAINER: &str = "lifeagents-master";
/// Kern (`stack <verb> --json`, `provisioning/lib/stack_core.sh`) als Kurzlauf-Container aus dem Abbild des `master`.
/// Der Name ist Vertrag: Der Kern findet darüber sein eigenes Abbild (`rt_self_image`/`rt_core_container` in runtime.sh),
/// und ein zweiter Kern scheitert an ihm, bevor er etwas ändert. Name und Socket gleicht `contract_lint` 33 mit
/// runtime.sh und `setup.sh boot-start` ab.
pub const CORE_CONTAINER: &str = "lifeagents-core";
/// Docker-Zugang im Kern-Container.
pub const DOCKER_SOCKET_MOUNT: &str = "type=bind,src=/var/run/docker.sock,dst=/var/run/docker.sock";
/// Name der Compose-Datei im Ressourcen-Ordner der App.
pub const COMPOSE_FILE: &str = "compose.yml";
/// Test-Bauten ohne Release-Pin: master-Abbild aus der Umgebung der App (nie aus einer Datei), Schreibweise wie der Pin.
pub const MASTER_IMAGE_VAR: &str = "LA_MASTER_IMAGE";
/// Heimnetz-Adresse des Rechners (Paperless vorausfüllen),
pub const HOST_IP_VAR: &str = "LA_HOST_IP";
/// MyFRITZ-Name der FritzBox (`<kennung>.myfritz.net`, `suggest.rs`),
pub const MYFRITZ_VAR: &str = "LA_MYFRITZ_ZONE";
/// Gerätename, den die FritzBox selbst für diesen Rechner meldet (PTR beim Router, geprüft; `suggest::fritz_box_name`),
pub const HOST_NAME_FRITZ_VAR: &str = "LA_HOST_NAME_FRITZ";
/// bis zu 4 Kandidaten für den Gerätenamen in der FritzBox, durch Komma getrennt, wahrscheinlichster zuerst (der
/// geprüfte Name aus `HOST_NAME_FRITZ_VAR` steht vorn, die Namen aus dem Rechnernamen sind der Rückfall),
pub const HOST_NAMES_VAR: &str = "LA_HOST_NAME_CANDIDATES";
/// vollständiger Name des angemeldeten Nutzers und Sprache des Systems (zwei Buchstaben).
pub const USER_FULLNAME_VAR: &str = "LA_USER_FULLNAME";
pub const USER_LANG_VAR: &str = "LA_USER_LANG";
/// Ordner-Vorschläge für „Wohin sichern?“: `<art>|<pfad>;…` mit art `icloud|onedrive|dropbox|documents` (`suggest.rs`).
pub const BACKUP_CANDIDATES_VAR: &str = "LA_BACKUP_CANDIDATES";
/// Fragebogen im Änderungs-Modus (Menüpunkt „Sicherungsordner ändern …“): `node <WIZARD_SERVER> --backup-dir`, danach wie
/// bei der Einrichtung `StackWizardUrl`/`WizardStatus` (Phasen `backup_dir`, `backup_done`); er endet nach „Fertig“ selbst.
pub const WIZARD_SERVER: &str = "/opt/lifeagents/provisioning/wizard/server.js";
/// Port-Spanne des Kerns auf 127.0.0.1 (`SC_PORT_FIRST`/`SC_PORT_LAST` in stack_core.sh): Vorschau auf der Seite „Das wird
/// geändert“ und Prüfung der Fragebogen-Adresse.
pub const PORT_RANGE: (u16, u16) = (5880, 5899);

/// Steuerung des Wizards im `master` (Paket 4): `docker exec lifeagents-master node <CTL> <befehl>`, je eine
/// JSON-Zeile auf stdout. Die `lifeagents`-CLI gibt es im `master` erst nach der Installation.
pub const WIZARD_CTL: &str = "/opt/lifeagents/provisioning/wizard/ctl.js";

pub enum MasterCmd {
    /// Kern im `master` (`stack wizard-url --hints-stdin --json`, wie setup.sh): legt die Hinweise von stdin als flüchtige
    /// Datei für den Fragebogen ab (`/run/lifeagents-wizard/hints.env`, 0600; bewusst keine Umgebungsvariablen, die stünden
    /// dauerhaft in `docker inspect`) und gibt den Einmal-Link `{"url":"http://127.0.0.1:<port>/start?t=…"}` (10 Minuten
    /// gültig, ein neuer Aufruf macht den alten ungültig). Nur über `DockerCall::MasterIn`.
    StackWizardUrl,
    /// `{"phase":"questions|installing|failed|pairing|connected|handoff","step":"…"}`. Bei `handoff` übernimmt die
    /// App (Dauerbetrieb, Fertig).
    WizardStatus,
    /// Nach der letzten App-Seite: Der Wizard löscht seinen Fortschritt und endet.
    PowerDone,
    /// Notfallblatt (Sicherungs-Schlüssel) auf stdout. Geheim: die Ausgabe geht nur in die Datei in Downloads, nie in
    /// Fehlerbericht, Journal oder Log (`backup.rs`).
    BackupKit,
    /// Nur der aktive Notfallschlüssel (Token) auf stdout, für „Notfallschlüssel kopieren“. Geheim wie `BackupKit`: geht
    /// nur in die Zwischenablage (`backup.rs` `copy_key`).
    BackupToken,
    /// Wiederherstellen (`restore.rs`, Codes im Kopf von `_bkp_rdie` in backup_cli.sh), je eine JSON-Zeile:
    /// Sicherungen im Sicherungsordner.
    BackupList,
    /// Probelauf: öffnen und prüfen, nichts schreiben. `name` = Dateiname (`restore::name_ok`); `file` = die Sicherung
    /// kommt über stdin (`--in-stdin`), sonst aus dem Ordner; `key` = das Notfallblatt kommt über stdin.
    RestorePlan { name: String, file: bool, key: bool },
    /// Nach der Bestätigung im Hintergrund wiederherstellen (`--yes --detach`); Argumente wie `RestorePlan`.
    Restore { name: String, file: bool, key: bool },
    /// Stand des Hintergrund-Laufs.
    RestoreStatus,
}

impl MasterCmd {
    pub fn args(&self) -> Vec<String> {
        let restore = |name: &str, mode: &[&str], file: bool, key: bool| {
            let mut v: Vec<String> = ["lifeagents", "backup", "restore", name].iter().map(|s| s.to_string()).collect();
            v.extend(mode.iter().map(|s| s.to_string()));
            if file {
                v.push("--in-stdin".into());
            } else if key {
                v.push("--key-stdin".into());
            }
            v
        };
        let v: Vec<&str> = match self {
            MasterCmd::StackWizardUrl => vec!["stack", "wizard-url", "--hints-stdin", "--json"],
            MasterCmd::WizardStatus => vec!["node", WIZARD_CTL, "status"],
            MasterCmd::PowerDone => vec!["node", WIZARD_CTL, "power-done"],
            MasterCmd::BackupKit => vec!["lifeagents", "backup", "key", "--file", "-"],
            MasterCmd::BackupToken => vec!["lifeagents", "backup", "key", "--token"],
            MasterCmd::BackupList => vec!["lifeagents", "backup", "list", "--json"],
            MasterCmd::RestoreStatus => vec!["lifeagents", "backup", "restore-status", "--json"],
            MasterCmd::RestorePlan { name, file, key } => return restore(name, &["--plan", "--json"], *file, *key),
            MasterCmd::Restore { name, file, key } => return restore(name, &["--yes", "--detach", "--json"], *file, *key),
        };
        v.into_iter().map(String::from).collect()
    }
}

/// Objekt-Namen unseres Verbunds (Container `lifeagents-*`, Volumes/Netze `lifeagents_*`).
pub fn is_our_name(name: &str) -> bool {
    let n = name.trim_start_matches('/');
    n.starts_with(&format!("{PROJECT}-")) || n.starts_with(&format!("{PROJECT}_"))
}
