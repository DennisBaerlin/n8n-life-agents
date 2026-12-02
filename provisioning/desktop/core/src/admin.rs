//! Passwort-Abfrage über die System-Mechanik. Die App sieht das Passwort nie.
//!
//! Mac: `osascript … with administrator privileges` zeigt den System-Dialog. Windows: `ShellExecuteExW` mit dem Verb
//! `runas` zeigt die Benutzerkontensteuerung (`host::Host::win_run_elevated`). Ein Abbruch durch den Nutzer ist kein
//! Fehler, sondern `Cancelled`.

use crate::host::{CmdOut, Elevated, Host};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AdminError {
    /// Der Nutzer hat den Dialog abgebrochen.
    Cancelled,
    Failed(String),
}

/// Ein Argument für `sh` sicher in einfache Anführungszeichen setzen.
pub fn sh_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// Text als AppleScript-Zeichenkette (Backslash und Anführungszeichen maskiert).
pub fn applescript_string(s: &str) -> String {
    format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\""))
}

/// Argumente für `/usr/bin/osascript`, die `shell` als Administrator ausführen.
pub fn mac_admin_args(shell: &str) -> Vec<String> {
    vec!["-e".into(), format!("do shell script {} with administrator privileges", applescript_string(shell))]
}

pub fn run_mac_admin(host: &dyn Host, shell: &str) -> Result<CmdOut, AdminError> {
    let out = host.run("/usr/bin/osascript", &mac_admin_args(shell)).map_err(AdminError::Failed)?;
    if out.success() {
        Ok(out)
    } else if out.stderr.contains("-128") {
        Err(AdminError::Cancelled)
    } else {
        Err(AdminError::Failed(out.stderr.trim().to_string()))
    }
}

/// Ein Argument so quoten, dass `CommandLineToArgvW` (und die C-Laufzeit) genau `a` zurückliest: 2n Backslashes vor
/// einem Anführungszeichen werden n, 2n+1 Backslashes vor einem Anführungszeichen werden n plus ein wörtliches
/// Anführungszeichen, Backslashes ohne folgendes Anführungszeichen bleiben
/// (https://learn.microsoft.com/en-us/windows/win32/api/shellapi/nf-shellapi-commandlinetoargvw).
pub fn win_quote_arg(a: &str) -> String {
    if !a.is_empty() && !a.contains([' ', '\t', '\n', '\u{b}', '"']) {
        return a.to_string();
    }
    let mut out = String::from("\"");
    let mut slashes = 0;
    for c in a.chars() {
        match c {
            '\\' => slashes += 1,
            '"' => {
                out.push_str(&"\\".repeat(2 * slashes + 1));
                out.push('"');
                slashes = 0;
            }
            _ => {
                out.push_str(&"\\".repeat(slashes));
                out.push(c);
                slashes = 0;
            }
        }
    }
    // Vor dem schließenden Anführungszeichen verdoppeln, sonst maskierten sie es.
    out.push_str(&"\\".repeat(2 * slashes));
    out.push('"');
    out
}

/// Nur feste Schalter dürfen in eine Admin-Zeile: Buchstaben, Ziffern und `-=._`. Alles andere ist fremder Text und
/// bricht ab, bevor ein UAC-Dialog erscheint (zusätzlich zum Quoting).
fn win_arg_ok(a: &str) -> bool {
    !a.is_empty() && a.chars().all(|c| c.is_ascii_alphanumeric() || "-=._".contains(c))
}

/// Argument-Zeile (`lpParameters`) für den UAC-Start aus festen Schaltern.
pub fn win_admin_params(program_args: &[&str]) -> Result<String, AdminError> {
    if let Some(bad) = program_args.iter().find(|a| !win_arg_ok(a)) {
        return Err(AdminError::Failed(format!("Argument abgewiesen ({} Zeichen)", bad.chars().count())));
    }
    Ok(program_args.iter().map(|a| win_quote_arg(a)).collect::<Vec<_>>().join(" "))
}

/// Programm (absoluter Pfad, `lpFile` ohne Quoting) mit Benutzerkontensteuerung starten und auf das Ende warten.
pub fn run_win_admin(host: &dyn Host, program: &str, program_args: &[&str]) -> Result<(), AdminError> {
    let absolute = program.get(1..3) == Some(":\\") || program.starts_with("\\\\");
    if !absolute || program.chars().any(|c| c.is_control() || c == '"') {
        return Err(AdminError::Failed("Programmpfad abgewiesen".into()));
    }
    let params = win_admin_params(program_args)?;
    match host.win_run_elevated(program, &params).map_err(AdminError::Failed)? {
        Elevated::Cancelled => Err(AdminError::Cancelled),
        Elevated::Exited(0) => Ok(()),
        Elevated::Exited(code) => Err(AdminError::Failed(format!("exit {code}"))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::FakeHost;

    #[test]
    fn quoting_survives_hostile_text() {
        assert_eq!(sh_quote("a'b"), "'a'\\''b'");
        assert_eq!(sh_quote("$(rm x)"), "'$(rm x)'");
        assert_eq!(applescript_string("say \"hi\" \\ ok"), "\"say \\\"hi\\\" \\\\ ok\"");
        let line = sh_quote("zeile1\nzeile2");
        assert!(line.starts_with('\'') && line.ends_with('\''));
    }

    /// Regeln von CommandLineToArgvW; den Rundlauf über das echte Windows prüft `win::tests`.
    #[test]
    fn windows_quoting_follows_commandlinetoargvw() {
        assert_eq!(win_quote_arg("--quiet"), "--quiet");
        assert_eq!(win_quote_arg(""), "\"\"");
        assert_eq!(win_quote_arg("a b"), "\"a b\"");
        assert_eq!(win_quote_arg("a\"b"), "\"a\\\"b\"");
        assert_eq!(win_quote_arg("a\\\"b"), "\"a\\\\\\\"b\"");
        assert_eq!(win_quote_arg("D:\\x y\\"), "\"D:\\x y\\\\\"");
        assert_eq!(win_quote_arg("D:\\x\\y"), "D:\\x\\y", "Backslashes ohne Anführungszeichen bleiben");
    }

    #[test]
    fn mac_cancel_is_not_an_error() {
        let shell = "/usr/bin/true";
        let h = FakeHost::mac().on(
            &format!("/usr/bin/osascript {}", mac_admin_args(shell).join(" ")),
            CmdOut::fail(1, "0:41: execution error: User canceled. (-128)"),
        );
        assert_eq!(run_mac_admin(&h, shell), Err(AdminError::Cancelled));
    }

    /// Abbruch im UAC-Dialog ist kein Fehler. Erkannt wird er in `win::run_elevated` am Code ERROR_CANCELLED; den echten
    /// Dialog löst kein Test aus (Handliste).
    #[test]
    fn windows_cancel_is_not_an_error() {
        let exe = "D:\\x.exe";
        let h = FakeHost::windows().on_elevated(exe, "", Elevated::Cancelled);
        assert_eq!(run_win_admin(&h, exe, &[]), Err(AdminError::Cancelled));
        let h = FakeHost::windows().on_elevated(exe, "", Elevated::Exited(1));
        assert_eq!(run_win_admin(&h, exe, &[]), Err(AdminError::Failed("exit 1".into())));
        let h = FakeHost::windows().on_elevated(exe, "", Elevated::Exited(0));
        assert_eq!(run_win_admin(&h, exe, &[]), Ok(()));
    }

    #[test]
    fn windows_admin_runs_the_program_itself_with_fixed_switches() {
        let exe = "D:\\Downloads\\Docker Desktop Installer.exe";
        let h = FakeHost::windows().on_elevated(exe, "install --quiet", Elevated::Exited(0));
        assert_eq!(run_win_admin(&h, exe, &["install", "--quiet"]), Ok(()));
        assert_eq!(h.calls.borrow().as_slice(), [format!("runas {exe} install --quiet")], "kein Umweg über eine Shell");
    }

    /// Rot-Test: Fremder Text im Argument (Anführungszeichen, Shell-Zeichen, Zeilenumbruch, Leerzeichen) kommt nie in
    /// einen UAC-Start; es erscheint kein Dialog.
    #[test]
    fn foreign_text_in_an_argument_never_reaches_uac() {
        let exe = "D:\\x.exe";
        for bad in ["--quiet\" & calc.exe", "--quiet & calc.exe", "a\nb", "a b", "", "$(x)", "--user=%USERNAME%", "ü"] {
            let h = FakeHost::windows();
            assert!(matches!(run_win_admin(&h, exe, &["install", bad]), Err(AdminError::Failed(_))), "{bad:?}");
            assert!(h.calls.borrow().is_empty(), "{bad:?} erreichte die Benutzerkontensteuerung");
        }
        for bad_exe in ["x.exe", "D:\\a\"b.exe", "D:\\a\nb.exe", "..\\x.exe"] {
            let h = FakeHost::windows();
            assert!(run_win_admin(&h, bad_exe, &["install"]).is_err(), "{bad_exe:?}");
            assert!(h.calls.borrow().is_empty());
        }
    }
}
