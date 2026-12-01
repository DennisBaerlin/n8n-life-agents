//! Sicherung aus Sicht der App (Plan „Backup-Notfall“ B-6, Owner-Entscheid F6: Notfallblatt nur in der App, nie im
//! Fragebogen): das Notfallblatt in „Downloads“ speichern, den Notfallschlüssel in die Zwischenablage kopieren und den
//! Fragebogen im Änderungs-Modus öffnen (Menüpunkt „Sicherungsordner ändern …“, Owner 2026-11-12: dieselbe Seite
//! „Wohin sichern?“, kein zweiter Weg).
//!
//! **Geheim:** Blatt und Notfallschlüssel tragen den Sicherungs-Schlüssel. Sie gehen nur in die neue Datei bzw. in die
//! Zwischenablage, nie ins Fenster, ins Journal, in den Fehlerbericht (`report.rs` kennt sie nicht) oder in eine
//! Fehlermeldung; Fehler sind feste Codes. Eine neue Datei in Downloads ist keine System-Änderung (nichts zum
//! Zurücknehmen), darum kein Journal-Eintrag.

use crate::contract::MasterCmd;
use crate::docker::{Docker, DockerCall};
use crate::host::{join, Host, Os};
use std::sync::Mutex;
use zeroize::{Zeroize, Zeroizing};

/// Fehler-Codes (`report::ERROR_CODES`-Stil): Docker/master antwortet nicht oder kein Schlüssel; Datei nicht schreibbar;
/// Zwischenablage nicht beschreibbar (gesperrt, keine Desktop-Sitzung).
pub const KIT_UNAVAILABLE: &str = "kit-unavailable";
pub const KIT_WRITE: &str = "kit-write";
pub const KIT_CLIPBOARD: &str = "kit-clipboard";

/// Nach so vielen Sekunden leert die App die Zwischenablage wieder, wenn dort noch der Notfallschlüssel steht.
pub const KEY_CLEAR_SECS: u64 = 60;

/// Form des Notfallschlüssels (`common.sh` `backup_key_token`): `labk1_` + 56 Zeichen Crockford-Base32, klein.
pub fn token_ok(s: &str) -> bool {
    s.len() == 62
        && s.starts_with("labk1_")
        && s[6..].bytes().all(|b| b.is_ascii_digit() || (b.is_ascii_lowercase() && !matches!(b, b'i' | b'l' | b'o' | b'u')))
}

// Windows: die drei Formate gegen Verlauf und Abgleich auf andere Geräte, je 10 Versuche im Abstand von 100 ms, weil ein
// anderes Programm die Zwischenablage kurz sperren kann (`win::clipboard_set_secret`). Ohne Desktop-Sitzung (Dienst,
// Fernzugriff ohne Fenster) scheitert jeder Zugriff → KIT_CLIPBOARD.
pub const WIN_PROTECT_FORMATS: [&str; 3] =
    ["ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard"];
pub const WIN_CLIP_TRIES: u32 = 10;
pub const WIN_CLIP_WAIT_MS: u64 = 100;

// Zwischenablage mit Schutz-Markierung. Der Wert geht nie in eine Befehlszeile (die Prozessliste ist für andere Programme
// lesbar): auf dem Mac über stdin an osascript, unter Windows direkt über die Windows-Funktionen (`host::Host`).
// macOS: prepareForNewContentsWithOptions(1) = NSPasteboardContentsCurrentHostOnly, nur dieser Mac, kein Abgleich per
// Handoff/Universal Clipboard (https://developer.apple.com/documentation/appkit/nspasteboard/contentsoptions/currenthostonly);
// dazu der Typ org.nspasteboard.ConcealedType (https://nspasteboard.org/), an den sich Verlaufs-Werkzeuge und
// Passwort-Manager halten (eine Absprache unter Programmen, keine Sperre des Systems).
const MAC_SET: &str = "ObjC.import('AppKit');\
var d=$.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;\
var s=$.NSString.alloc.initWithDataEncoding(d,$.NSUTF8StringEncoding).js.trim();\
var p=$.NSPasteboard.generalPasteboard;p.prepareForNewContentsWithOptions(1);\
if(!p.setStringForType($(s),'public.utf8-plain-text')||!p.setStringForType($('1'),'org.nspasteboard.ConcealedType')){throw 'clipboard';}";
const MAC_CLEAR: &str = "ObjC.import('AppKit');\
var d=$.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;\
var s=$.NSString.alloc.initWithDataEncoding(d,$.NSUTF8StringEncoding).js.trim();\
var p=$.NSPasteboard.generalPasteboard;var c=p.stringForType('public.utf8-plain-text');\
if(!c.isNil()&&c.js===s){p.clearContents;}";

fn mac_clip_args(script: &str) -> Vec<String> {
    vec!["-l".into(), "JavaScript".into(), "-e".into(), script.into()]
}

/// Notfallschlüssel in die Zwischenablage legen.
fn clip_set(host: &dyn Host, key: &str) -> bool {
    match host.os() {
        Os::Mac => host.run_stdin("/usr/bin/osascript", &mac_clip_args(MAC_SET), key).is_ok_and(|o| o.success()),
        Os::Windows => host.win_clipboard_set_secret(key).is_ok(),
    }
}

/// Zwischenablage leeren, wenn dort noch genau `key` steht (sonst bliebe etwas, das der Nutzer inzwischen kopiert hat,
/// nicht stehen).
fn clip_clear(host: &dyn Host, key: &str) {
    match host.os() {
        Os::Mac => {
            let _ = host.run_stdin("/usr/bin/osascript", &mac_clip_args(MAC_CLEAR), key);
        }
        Os::Windows => {
            let _ = host.win_clipboard_clear_if(key);
        }
    }
}

/// Notfallschlüssel aus dem `master` holen, in die Zwischenablage legen und sich merken. Ergebnis: die Nummer dieses
/// Kopierens für `clear_copied` nach `KEY_CLEAR_SECS`. Ohne gültigen Schlüssel (alter master ohne `--token`) bleibt die
/// Zwischenablage unberührt.
pub fn copy_key(host: &dyn Host, d: &Docker) -> Result<u64, &'static str> {
    let mut out = d.call(host, DockerCall::Master(MasterCmd::BackupToken)).map_err(|_| KIT_UNAVAILABLE)?;
    let key = Zeroizing::new(out.stdout.trim().to_string());
    out.stdout.zeroize();
    if !out.success() || !token_ok(&key) {
        return Err(KIT_UNAVAILABLE);
    }
    if clip_set(host, &key) {
        Ok(remember(key))
    } else {
        Err(KIT_CLIPBOARD)
    }
}
// Zuletzt kopierter Schlüssel mit Nummer: Nur das jüngste Kopieren darf leeren (sonst kürzte ein älterer Zeitgeber ein
// zweites Kopieren ab), und beim Beenden leert die App, was noch offen ist.
static COPIED: Mutex<(u64, Option<Zeroizing<String>>)> = Mutex::new((0, None));

fn remember(key: Zeroizing<String>) -> u64 {
    let mut c = COPIED.lock().unwrap_or_else(|e| e.into_inner());
    c.0 += 1;
    c.1 = Some(key);
    c.0
}

/// Zwischenablage leeren, wenn dort noch der gemerkte Schlüssel steht. `Some(n)`: nur, wenn `n` das jüngste Kopieren
/// ist (Zeitgeber); `None`: was noch offen ist (Beenden der App).
pub fn clear_copied(host: &dyn Host, n: Option<u64>) {
    let mut c = COPIED.lock().unwrap_or_else(|e| e.into_inner());
    if n.is_some_and(|n| n != c.0) {
        return;
    }
    if let Some(key) = c.1.take() {
        clip_clear(host, &key);
    }
}

/// Datum `JJJJ-MM-TT` aus Sekunden seit 1970 (UTC; reicht für den Dateinamen).
pub fn day(epoch: u64) -> String {
    let days = (epoch / 86_400) as i64;
    // Howard Hinnant, „civil_from_days“.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    format!("{:04}-{:02}-{:02}", if m <= 2 { y + 1 } else { y }, m, d)
}

/// Ordner „Downloads“ des Nutzers.
pub fn downloads(host: &dyn Host) -> String {
    join(host.os(), &[&host.home(), "Downloads"])
}

/// Notfallblatt aus dem `master` holen und als neue Datei `<base>-<datum>.txt` in Downloads speichern (gibt es sie,
/// `-2`, `-3` …; nie überschreiben). Ergebnis: voller Pfad der Datei.
pub fn save_kit(host: &dyn Host, d: &Docker, base: &str) -> Result<String, &'static str> {
    let out = d.call(host, DockerCall::Master(MasterCmd::BackupKit)).map_err(|_| KIT_UNAVAILABLE)?;
    // Plausibel nur mit einem Schlüssel: Token-Zeile oder Zeile „1:“ (Blatt mit vier Zeilen); sonst (alter master ohne
    // `backup key`) nichts schreiben.
    if !out.success() || !out.stdout.lines().any(|l| token_ok(l.trim()) || l.trim_start().starts_with("1:")) {
        return Err(KIT_UNAVAILABLE);
    }
    let dir = downloads(host);
    let stem = format!("{base}-{}", day(host.now()));
    let mut path = join(host.os(), &[&dir, &format!("{stem}.txt")]);
    let mut n = 2;
    while host.exists(&path) {
        if n > 99 {
            return Err(KIT_WRITE);
        }
        path = join(host.os(), &[&dir, &format!("{stem}-{n}.txt")]);
        n += 1;
    }
    // Windows-Editor früherer Fassungen zeigt reine LF-Zeilen als eine Zeile.
    let text = if host.os() == Os::Windows { out.stdout.replace('\n', "\r\n") } else { out.stdout.clone() };
    host.write_file(&path, &text).map_err(|_| KIT_WRITE)?;
    Ok(path)
}

/// Merker „Notfallblatt gespeichert und abgehakt“ (neben dem Journal): bis dahin zeigt die Startseite den Schritt weiter.
fn kit_flag(host: &dyn Host) -> String {
    join(host.os(), &[&crate::journal::dir(host), "kit_saved"])
}
pub fn kit_confirmed(host: &dyn Host) -> bool {
    host.exists(&kit_flag(host))
}
pub fn confirm_kit(host: &dyn Host) -> Result<(), String> {
    host.write_file(&kit_flag(host), "1\n")
}
/// Nach einer Wiederherstellung mit dem Blatt eines anderen Rechners gilt dessen Schlüssel: das gerade gespeicherte Blatt
/// der Neuinstallation taugt nicht mehr für neue Sicherungen, also den Schritt wieder anbieten.
pub fn reset_kit(host: &dyn Host) -> Result<(), String> {
    let f = kit_flag(host);
    if host.exists(&f) {
        host.remove_file(&f)?;
    }
    Ok(())
}

/// Fragebogen im Änderungs-Modus starten und seine Einmal-Adresse holen: Server im Hintergrund starten, dann bis zu `tries`
/// Mal nach der Adresse fragen (er braucht ein, zwei Sekunden); jede Anfrage legt die einmal gesammelten Hinweise
/// (Ordner-Vorschläge) in den `master` (`core_start::wizard_url_with`).
pub fn open_backup_dir(host: &dyn Host, d: &Docker, tries: u32) -> Result<String, String> {
    let out = d.call(host, DockerCall::MasterBackupDir)?;
    if !out.success() {
        return Err(format!("Fragebogen nicht gestartet ({})", out.code));
    }
    let hints = crate::core_start::hints_text(host);
    let mut last = String::new();
    for i in 0..tries.max(1) {
        match crate::core_start::wizard_url_with(host, d, &hints) {
            Ok(u) => return Ok(u),
            Err(e) => last = e,
        }
        if i + 1 < tries {
            std::thread::sleep(std::time::Duration::from_millis(500));
        }
    }
    Err(last)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{CmdOut, FakeHost};

    fn d() -> Docker {
        Docker { bin: "docker".into(), context: "desktop-linux".into() }
    }
    fn cmd(call: DockerCall) -> String {
        format!("docker {}", d().args(&call).join(" "))
    }
    // Erfundenes Notfallblatt (Schlüssel-Zeilen in Papierform, kein echter Wert).
    const KIT: &str = "Life Agents – Notfallblatt\n  1:  0123-4567-89ab-cdef  73\n  2:  0123-4567-89ab-cdef  d3\n";

    #[test]
    fn date_of_the_file_name() {
        assert_eq!(day(0), "1970-01-01");
        assert_eq!(day(1_794_441_600), "2026-11-12");
        assert_eq!(day(951_782_400), "2000-02-29");
    }

    #[test]
    fn kit_goes_to_a_new_file_in_downloads_never_overwritten() {
        let h = FakeHost::mac().on(&cmd(DockerCall::Master(MasterCmd::BackupKit)), CmdOut::ok(KIT));
        let p1 = save_kit(&h, &d(), "Life-Agents-Notfallblatt").unwrap();
        assert!(p1.starts_with("/Users/erika/Downloads/Life-Agents-Notfallblatt-") && p1.ends_with(".txt"));
        h.paths.borrow_mut().insert(p1.clone());
        let p2 = save_kit(&h, &d(), "Life-Agents-Notfallblatt").unwrap();
        assert!(p2.ends_with("-2.txt"), "{p2}");
        assert_eq!(h.files.borrow().get(&p2).map(String::as_str), Some(KIT));
    }

    // Das Blatt mit dem Notfallschlüssel als Token (erfundene Schlüssel, Ausgabe von `lifeagents backup key --file -`) muss die
    // Prüfung oben bestehen: ein Update tauscht den `master`, nicht die App (Schritte „1:“ auf dem Blatt, common.sh backup_kit_text).
    #[test]
    fn token_sheet_passes_the_check_of_this_app() {
        let sheet = include_str!("../../../../tests/backup/fixtures/notfallblatt-token.txt");
        let h = FakeHost::mac().on(&cmd(DockerCall::Master(MasterCmd::BackupKit)), CmdOut::ok(sheet));
        let p = save_kit(&h, &d(), "Life-Agents-Notfallblatt").unwrap();
        assert_eq!(h.files.borrow().get(&p).map(String::as_str), Some(sheet));
    }

    #[test]
    fn a_sheet_with_only_token_lines_is_saved_too() {
        let sheet = "Life Agents – Notfallblatt\nNotfallschlüssel\n  labk1_04hmasw9nf6yy0938nkrkaydxw0j6hb7h6nwvvr14d2pf2dbsqqz3kfy\n";
        let h = FakeHost::mac().on(&cmd(DockerCall::Master(MasterCmd::BackupKit)), CmdOut::ok(sheet));
        assert!(save_kit(&h, &d(), "x").is_ok());
    }

    // Notfallschlüssel in die Zwischenablage (erfundener Schlüssel). Der Wert geht nie in eine Befehlszeile.
    const TOKEN: &str = "labk1_04hmasw9nf6yy0938nkrkaydxw0j6hb7h6nwvvr14d2pf2dbsqqz3kfy";
    fn mac_line(script: &str) -> String {
        format!("/usr/bin/osascript {}", mac_clip_args(script).join(" "))
    }

    #[test]
    fn token_form() {
        assert!(token_ok(TOKEN));
        assert!(!token_ok(&TOKEN.to_uppercase()));
        assert!(!token_ok(&TOKEN[..61]));
        assert!(!token_ok(&format!("{}u", &TOKEN[..61])));
        assert!(!token_ok("Usage: lifeagents backup …"));
    }

    // Die Merk-Stelle des kopierten Schlüssels ist global: Tests, die kopieren oder leeren, laufen nacheinander.
    static CLIP_TESTS: Mutex<()> = Mutex::new(());
    fn clip_lock() -> std::sync::MutexGuard<'static, ()> {
        CLIP_TESTS.lock().unwrap_or_else(|e| e.into_inner())
    }
    fn copying(h: FakeHost) -> FakeHost {
        h.on(&cmd(DockerCall::Master(MasterCmd::BackupToken)), CmdOut::ok(&format!("{TOKEN}\n")))
            .on(&mac_line(MAC_SET), CmdOut::ok(""))
            .on(&mac_line(MAC_CLEAR), CmdOut::ok(""))
    }

    #[test]
    fn copy_on_the_mac_stays_on_this_mac_and_is_concealed() {
        let _l = clip_lock();
        let set = mac_line(MAC_SET);
        for f in ["/usr/bin/osascript ", "prepareForNewContentsWithOptions(1)", "org.nspasteboard.ConcealedType"] {
            assert!(set.contains(f), "{f} fehlt: {set}");
        }
        let h = copying(FakeHost::mac());
        copy_key(&h, &d()).unwrap();
        assert_eq!(h.stdin_log.borrow().last().cloned(), Some((set, TOKEN.to_string())));
        assert!(h.calls.borrow().iter().all(|c| !c.contains(&TOKEN[6..])), "Schlüssel in einer Befehlszeile");
        clear_copied(&h, None);
    }

    /// Formate laut https://learn.microsoft.com/en-us/windows/win32/dataxchg/clipboard-formats („Cloud Clipboard and
    /// Clipboard History Formats“); `win::clipboard_set_secret` setzt alle drei.
    #[test]
    fn copy_on_windows_keeps_the_key_out_of_history_and_cloud() {
        let _l = clip_lock();
        assert_eq!(
            WIN_PROTECT_FORMATS,
            ["ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard"]
        );
        assert_eq!((WIN_CLIP_TRIES, WIN_CLIP_WAIT_MS), (10, 100));
        let h = copying(FakeHost::windows());
        copy_key(&h, &d()).unwrap();
        assert_eq!(h.clipboard.borrow().as_deref(), Some(TOKEN));
        assert!(h.calls.borrow().iter().all(|c| !c.contains(&TOKEN[6..])), "Schlüssel in einer Befehlszeile");
        assert!(h.stdin_log.borrow().is_empty(), "kein Hilfsprogramm");
        clear_copied(&h, None);
        assert_eq!(*h.clipboard.borrow(), None);
    }

    /// Hat der Nutzer inzwischen etwas anderes kopiert, bleibt es stehen.
    #[test]
    fn windows_clears_only_its_own_key() {
        let _l = clip_lock();
        let h = copying(FakeHost::windows());
        copy_key(&h, &d()).unwrap();
        *h.clipboard.borrow_mut() = Some("Einkaufsliste".into());
        clear_copied(&h, None);
        assert_eq!(h.clipboard.borrow().as_deref(), Some("Einkaufsliste"));
    }

    #[test]
    fn no_token_from_the_master_touches_no_clipboard() {
        let _l = clip_lock();
        for out in [CmdOut::ok("Usage: lifeagents backup …\n"), CmdOut::fail(1, ""), CmdOut::ok("")] {
            let h = FakeHost::mac().on(&cmd(DockerCall::Master(MasterCmd::BackupToken)), out.clone());
            assert_eq!(copy_key(&h, &d()).err(), Some(KIT_UNAVAILABLE));
            assert!(h.stdin_log.borrow().is_empty());
            let w = FakeHost::windows().on(&cmd(DockerCall::Master(MasterCmd::BackupToken)), out);
            assert_eq!(copy_key(&w, &d()).err(), Some(KIT_UNAVAILABLE));
            assert_eq!(*w.clipboard.borrow(), None);
        }
        let h = FakeHost::mac()
            .on(&cmd(DockerCall::Master(MasterCmd::BackupToken)), CmdOut::ok(TOKEN))
            .on(&mac_line(MAC_SET), CmdOut::fail(1, "x"));
        assert_eq!(copy_key(&h, &d()).err(), Some(KIT_CLIPBOARD), "Zwischenablage nicht beschreibbar");
        let mut w = FakeHost::windows().on(&cmd(DockerCall::Master(MasterCmd::BackupToken)), CmdOut::ok(TOKEN));
        w.clipboard_locked = true;
        assert_eq!(copy_key(&w, &d()).err(), Some(KIT_CLIPBOARD), "Zwischenablage gesperrt");
    }

    // Nur das jüngste Kopieren leert nach Ablauf; beim Beenden wird geleert, was offen ist; danach nichts mehr. Der Wert
    // zum Vergleichen geht nur über stdin.
    #[test]
    fn only_the_latest_copy_clears_and_quitting_clears_what_is_left() {
        let _l = clip_lock();
        assert_eq!(KEY_CLEAR_SECS, 60);
        let h = copying(FakeHost::mac());
        let clear = mac_line(MAC_CLEAR);
        let cleared = |h: &FakeHost| h.stdin_log.borrow().iter().filter(|x| x.0 == clear).count();
        let first = copy_key(&h, &d()).unwrap();
        let second = copy_key(&h, &d()).unwrap();
        clear_copied(&h, Some(first));
        assert_eq!(cleared(&h), 0, "älterer Zeitgeber kürzt das zweite Kopieren ab");
        clear_copied(&h, Some(second));
        assert_eq!(cleared(&h), 1);
        assert_eq!(h.stdin_log.borrow().last().cloned(), Some((clear.clone(), TOKEN.to_string())));
        clear_copied(&h, None);
        assert_eq!(cleared(&h), 1, "nichts mehr offen");
        copy_key(&h, &d()).unwrap();
        clear_copied(&h, None);
        assert_eq!(cleared(&h), 2, "Beenden leert, was offen ist");
        assert!(!clear.contains(&TOKEN[6..]));
    }

    #[test]
    fn windows_lines_and_folder() {
        let h = FakeHost::windows().on(&cmd(DockerCall::Master(MasterCmd::BackupKit)), CmdOut::ok(KIT));
        let p = save_kit(&h, &d(), "Life-Agents-Emergency-Sheet").unwrap();
        assert!(p.starts_with("D:\\Profiles\\erika\\Downloads\\"), "{p}");
        assert!(h.files.borrow().get(&p).unwrap().contains("\r\n"));
    }

    #[test]
    fn no_key_or_docker_off_writes_nothing_and_never_echoes_the_output() {
        let h = FakeHost::mac().on(&cmd(DockerCall::Master(MasterCmd::BackupKit)), CmdOut::fail(1, KIT));
        assert_eq!(save_kit(&h, &d(), "x"), Err(KIT_UNAVAILABLE));
        let h2 = FakeHost::mac().on(&cmd(DockerCall::Master(MasterCmd::BackupKit)), CmdOut::ok("Usage: lifeagents backup …\n"));
        assert_eq!(save_kit(&h2, &d(), "x"), Err(KIT_UNAVAILABLE), "alter master ohne backup key");
        assert!(h.files.borrow().is_empty() && h2.files.borrow().is_empty());
    }

    #[test]
    fn change_folder_starts_the_wizard_mode_and_returns_only_our_address() {
        let h = FakeHost::mac().on(&cmd(DockerCall::MasterBackupDir), CmdOut::ok("")).on_seq(
            &cmd(DockerCall::MasterIn(MasterCmd::StackWizardUrl)),
            vec![
                CmdOut::fail(1, "").with_stdout("{\"v\":1,\"type\":\"result\",\"verb\":\"wizard-url\",\"ok\":false,\"reason\":\"internal\",\"detail\":\"x\"}\n"),
                CmdOut::ok("{\"v\":1,\"type\":\"result\",\"verb\":\"wizard-url\",\"ok\":true,\"url\":\"http://127.0.0.1:5881/start?t=0123abcd\"}\n"),
            ],
        );
        let u = open_backup_dir(&h, &d(), 3).unwrap();
        assert_eq!(u, "http://127.0.0.1:5881/start?t=0123abcd");
        assert!(h.called(&cmd(DockerCall::MasterBackupDir)));
        // Die Ordner-Vorschläge gehen mit jeder Anfrage über stdin an den Fragebogen.
        assert_eq!(h.stdin_log.borrow().len(), 2);
        assert!(cmd(DockerCall::MasterBackupDir).ends_with("node /opt/lifeagents/provisioning/wizard/server.js --backup-dir"));
    }

    #[test]
    fn kit_flag_lives_next_to_the_journal() {
        let h = FakeHost::mac();
        assert!(!kit_confirmed(&h));
        confirm_kit(&h).unwrap();
        let f = h.files.borrow().keys().next().cloned().unwrap();
        h.paths.borrow_mut().insert(f);
        assert!(kit_confirmed(&h));
    }
}
