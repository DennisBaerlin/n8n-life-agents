//! Die eine Naht zum Betriebssystem. Jede Prüfung und jede Änderung läuft über `Host`, nie direkt über
//! `std::process` oder `std::fs`. So ersetzt `FakeHost` in den Tests jeden Befehl durch eine Attrappe, und
//! die Tests laufen auf jedem Rechner, auch ohne Mac, Windows oder Docker.
//!
//! Pfade sind Zeichenketten mit dem Trenner des Ziel-Systems (`join`), damit ein Linux-Testlauf Mac- und
//! Windows-Pfade unverändert nachstellen kann.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Os {
    Mac,
    Windows,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Arch {
    Arm64,
    X64,
}

/// Ergebnis eines Befehls. `code` ist -1, wenn der Prozess ohne Exit-Code endete (Signal).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CmdOut {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
}

impl CmdOut {
    pub fn ok(stdout: &str) -> Self {
        CmdOut { code: 0, stdout: stdout.to_string(), stderr: String::new() }
    }
    pub fn fail(code: i32, stderr: &str) -> Self {
        CmdOut { code, stdout: String::new(), stderr: stderr.to_string() }
    }
    pub fn success(&self) -> bool {
        self.code == 0
    }
    /// Testhilfe: dieselbe Antwort mit Text auf stdout (ein Fehler-Exit kann trotzdem JSON melden).
    pub fn with_stdout(mut self, stdout: &str) -> Self {
        self.stdout = stdout.to_string();
        self
    }
}

/// Fehler von `read_capped`.
pub const TOO_BIG: &str = "too-big";
pub const UNREADABLE_FILE: &str = "unreadable";

/// Ende eines Programms, das mit Benutzerkontensteuerung lief (`win_run_elevated`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Elevated {
    /// Exit-Code des Programms.
    Exited(u32),
    /// Der Nutzer hat den UAC-Dialog abgebrochen (ERROR_CANCELLED, unabhängig von der Sprache von Windows).
    Cancelled,
}

/// Authenticode-Prüfung einer Datei (`win_signature`). `trust` ist die Antwort von `WinVerifyTrust` (0 = gültig,
/// Kette vertrauenswürdig, nichts gesperrt); `org` das Feld O= im Zertifikat des Unterzeichners, nur bei `trust == 0`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WinSignature {
    pub trust: i32,
    pub org: Option<String>,
}

/// Rohwerte der Rechner-Prüfung unter Windows (WMI, Namen wie die Felder dort); gerechnet wird in `system.rs`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WinSystem {
    /// `Win32_OperatingSystem.BuildNumber`, `.Caption`
    pub build: u32,
    pub caption: String,
    /// `Win32_ComputerSystem.TotalPhysicalMemory` in Bytes
    pub ram: u64,
    /// `Win32_LogicalDisk.FreeSpace` des System-Laufwerks in Bytes
    pub free: u64,
    /// `Win32_Processor.VirtualizationFirmwareEnabled`, `Win32_ComputerSystem.HypervisorPresent`
    pub virt: bool,
    pub hypervisor: bool,
    /// Ein `Win32_Battery` vorhanden; einer davon mit `BatteryStatus` 1 (entlädt)
    pub battery: bool,
    pub on_battery: bool,
    /// `Win32_Service.State` von LanmanServer, leer ohne den Dienst
    pub lanman: String,
}

pub trait Host {
    fn os(&self) -> Os;
    fn arch(&self) -> Arch;
    /// Heimatordner des angemeldeten Nutzers.
    fn home(&self) -> String;
    fn env(&self, key: &str) -> Option<String>;
    /// Datei, Ordner, Socket oder Named Pipe vorhanden.
    fn exists(&self, path: &str) -> bool;
    /// Programm ausführen und auf das Ende warten. `Err` = Programm fehlt oder ließ sich nicht starten.
    fn run(&self, program: &str, args: &[String]) -> Result<CmdOut, String>;
    /// Wie `run`, aber `input` geht über stdin (private Werte nie ins argv, das jeder Prozess lesen kann).
    fn run_stdin(&self, program: &str, args: &[String], input: &str) -> Result<CmdOut, String>;
    /// Wie `run`, aber jede stdout-Zeile geht schon an `on_line`, solange das Programm läuft (Fortschritt des Kerns);
    /// das Ergebnis enthält danach trotzdem die ganze Ausgabe.
    fn run_lines(&self, program: &str, args: &[String], on_line: &mut dyn FnMut(&str)) -> Result<CmdOut, String>;
    /// Programm starten, ohne zu warten (Docker Desktop öffnen).
    fn spawn(&self, program: &str, args: &[String]) -> Result<(), String>;
    fn read_file(&self, path: &str) -> Option<String>;
    /// Datei als Bytes, höchstens `max` Bytes (`Err(TOO_BIG)`), sonst `Err(UNREADABLE_FILE)` (fehlt, keine Rechte).
    fn read_capped(&self, path: &str, max: u64) -> Result<Vec<u8>, &'static str>;
    /// Schreibt atomar (temporäre Datei + Umbenennen) und legt fehlende Ordner an.
    fn write_file(&self, path: &str, content: &str) -> Result<(), String>;
    fn remove_file(&self, path: &str) -> Result<(), String>;
    /// Legt den Ordner an, in dem `path` liegen wird (Werkzeuge wie `curl --output` tun das nicht).
    fn create_parent_dir(&self, path: &str) -> Result<(), String>;
    /// Größe einer Datei in Bytes (Fortschritt beim Laden).
    fn file_size(&self, path: &str) -> Option<u64>;
    /// Ein TCP-Port auf 127.0.0.1 ist frei.
    fn port_free(&self, port: u16) -> bool;
    /// Sekunden seit 1970, für Journal-Einträge.
    fn now(&self) -> u64;
    /// Zufall aus dem Betriebssystem als Hex-Text (`bytes` Bytes), z. B. für das Datenbank-Passwort.
    fn random_hex(&self, bytes: usize) -> Result<String, String>;
    /// Namen der Einträge eines Ordners (ohne Pfad); fehlt der Ordner, leer.
    fn list_dir(&self, path: &str) -> Vec<String>;
    /// In den Papierkorb legen (Mac: Papierkorb des Finders, Windows: Papierkorb), nie endgültig löschen.
    fn trash(&self, path: &str) -> Result<(), String>;
    /// Zertifikat (DER) einer TLS-Gegenstelle, ohne es zu prüfen: nur um Namen daraus zu lesen (`suggest.rs`).
    /// Ein Verbindungsaufbau, kurze Wartezeit; keine Antwort oder kein TLS heißt `None`.
    fn peer_cert_der(&self, host: &str, port: u16, timeout: std::time::Duration) -> Option<Vec<u8>>;
    /// Rückwärts-Namensauflösung (PTR) von `ip` direkt bei `server` (dem Router), eine UDP-Anfrage (`dns.rs`).
    fn dns_ptr(&self, server: std::net::SocketAddr, ip: std::net::Ipv4Addr, timeout: std::time::Duration) -> Option<String>;

    // Windows-Funktionen direkt, ohne PowerShell (Familien haben kein pwsh). Echte Umsetzung in `win.rs`; auf anderen
    // Systemen `Err`/`None`.

    /// `program` mit Benutzerkontensteuerung starten und auf das Ende warten. `params` ist die fertige, gequotete
    /// Argument-Zeile (`admin::win_admin_params`).
    fn win_run_elevated(&self, program: &str, params: &str) -> Result<Elevated, String>;
    /// Text in die Zwischenablage, markiert gegen Zwischenablage-Verlauf und Abgleich mit anderen Geräten.
    fn win_clipboard_set_secret(&self, text: &str) -> Result<(), String>;
    /// Zwischenablage leeren, wenn dort noch genau `text` steht (sonst nichts ändern).
    fn win_clipboard_clear_if(&self, text: &str) -> Result<(), String>;
    /// Authenticode-Unterschrift einer Datei mit Sperrprüfung und Herausgeber.
    fn win_signature(&self, path: &str) -> Result<WinSignature, String>;
    /// Eigene IPv4-Adresse und Router des ersten aktiven Adapters mit Standard-Gateway.
    fn win_default_route(&self) -> Option<(std::net::Ipv4Addr, std::net::Ipv4Addr)>;
    /// Voller Name des angemeldeten lokalen Kontos.
    fn win_user_fullname(&self) -> Option<String>;
    /// Sprache der Windows-Oberfläche als Locale-Name, z. B. `de-DE`.
    fn win_ui_language(&self) -> Option<String>;
    /// Rohwerte für die Rechner-Prüfung (`None`: WMI nicht erreichbar).
    fn win_system(&self) -> Option<WinSystem>;
}

/// TLS nur zum Lesen des Zertifikats. Bewusst ohne Prüfung: Die FritzBox zeigt im Heimnetz ein selbst signiertes
/// Zertifikat; gelesen werden nur Namen daraus, gesendet wird nichts.
mod tls_peek {
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
    use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
    use rustls::{DigitallySignedStruct, SignatureScheme};

    #[derive(Debug)]
    struct ReadOnly(Arc<rustls::crypto::CryptoProvider>);

    impl ServerCertVerifier for ReadOnly {
        fn verify_server_cert(
            &self,
            _: &CertificateDer<'_>,
            _: &[CertificateDer<'_>],
            _: &ServerName<'_>,
            _: &[u8],
            _: UnixTime,
        ) -> Result<ServerCertVerified, rustls::Error> {
            Ok(ServerCertVerified::assertion())
        }
        fn verify_tls12_signature(
            &self,
            _: &[u8],
            _: &CertificateDer<'_>,
            _: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            Ok(HandshakeSignatureValid::assertion())
        }
        fn verify_tls13_signature(
            &self,
            _: &[u8],
            _: &CertificateDer<'_>,
            _: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            Ok(HandshakeSignatureValid::assertion())
        }
        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            self.0.signature_verification_algorithms.supported_schemes()
        }
    }

    pub fn peer_cert(host: &str, port: u16, timeout: Duration) -> Option<Vec<u8>> {
        use std::net::{TcpStream, ToSocketAddrs};
        let addr = (host, port).to_socket_addrs().ok()?.next()?;
        let mut tcp = TcpStream::connect_timeout(&addr, timeout).ok()?;
        tcp.set_read_timeout(Some(timeout)).ok()?;
        tcp.set_write_timeout(Some(timeout)).ok()?;
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let cfg = rustls::ClientConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()
            .ok()?
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(ReadOnly(provider)))
            .with_no_client_auth();
        let name = ServerName::try_from(host.to_string()).ok()?;
        let mut conn = rustls::ClientConnection::new(Arc::new(cfg), name).ok()?;
        let start = Instant::now();
        while conn.is_handshaking() {
            if start.elapsed() > timeout * 2 {
                return None;
            }
            conn.complete_io(&mut tcp).ok()?;
        }
        conn.peer_certificates()?.first().map(|c| c.as_ref().to_vec())
    }
}

pub fn sep(os: Os) -> char {
    match os {
        Os::Mac => '/',
        Os::Windows => '\\',
    }
}

/// Pfad-Teile mit dem Trenner des Ziel-Systems verbinden.
pub fn join(os: Os, parts: &[&str]) -> String {
    let s = sep(os);
    let mut out = String::new();
    for (i, p) in parts.iter().enumerate() {
        if i == 0 {
            out.push_str(p.trim_end_matches(['/', '\\']));
        } else {
            out.push(s);
            out.push_str(p.trim_matches(['/', '\\']));
        }
    }
    out
}

pub fn args(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| s.to_string()).collect()
}

// ---------------------------------------------------------------------------------------------------------
// Echtes System
// ---------------------------------------------------------------------------------------------------------

pub struct RealHost;

impl Host for RealHost {
    fn os(&self) -> Os {
        if cfg!(target_os = "windows") {
            Os::Windows
        } else {
            Os::Mac
        }
    }
    fn arch(&self) -> Arch {
        if cfg!(target_arch = "aarch64") {
            Arch::Arm64
        } else {
            Arch::X64
        }
    }
    fn home(&self) -> String {
        let key = if cfg!(target_os = "windows") { "USERPROFILE" } else { "HOME" };
        std::env::var(key).unwrap_or_default()
    }
    fn env(&self, key: &str) -> Option<String> {
        std::env::var(key).ok().filter(|v| !v.is_empty())
    }
    fn exists(&self, path: &str) -> bool {
        std::path::Path::new(path).exists()
    }
    fn run(&self, program: &str, args: &[String]) -> Result<CmdOut, String> {
        let mut cmd = std::process::Command::new(program);
        cmd.args(args);
        prepare_child(&mut cmd);
        let out = cmd.output().map_err(|e| format!("{program}: {e}"))?;
        Ok(CmdOut { code: out.status.code().unwrap_or(-1), stdout: decode(&out.stdout), stderr: decode(&out.stderr) })
    }
    fn run_stdin(&self, program: &str, args: &[String], input: &str) -> Result<CmdOut, String> {
        use std::io::Write;
        use std::process::Stdio;
        let mut cmd = std::process::Command::new(program);
        cmd.args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        prepare_child(&mut cmd);
        let mut child = cmd.spawn().map_err(|e| format!("{program}: {e}"))?;
        if let Some(mut stdin) = child.stdin.take() {
            // Endet das Gegenüber vor dem Lesen (z. B. „belegt“), zählt seine Antwort, nicht die geschlossene Leitung.
            if let Err(e) = stdin.write_all(input.as_bytes()) {
                if e.kind() != std::io::ErrorKind::BrokenPipe {
                    return Err(e.to_string());
                }
            }
        }
        let out = child.wait_with_output().map_err(|e| e.to_string())?;
        Ok(CmdOut { code: out.status.code().unwrap_or(-1), stdout: decode(&out.stdout), stderr: decode(&out.stderr) })
    }
    fn run_lines(&self, program: &str, args: &[String], on_line: &mut dyn FnMut(&str)) -> Result<CmdOut, String> {
        use std::io::{BufRead, Read};
        use std::process::Stdio;
        let mut cmd = std::process::Command::new(program);
        cmd.args(args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        prepare_child(&mut cmd);
        let mut child = cmd.spawn().map_err(|e| format!("{program}: {e}"))?;
        // stderr in eigenem Faden: liefe sein Puffer voll, während hier stdout gelesen wird, warteten beide Seiten ewig.
        let err_reader = child.stderr.take().map(|mut pipe| {
            std::thread::spawn(move || {
                let mut buf = Vec::new();
                let _ = pipe.read_to_end(&mut buf);
                buf
            })
        });
        let mut stdout = String::new();
        if let Some(pipe) = child.stdout.take() {
            for line in std::io::BufReader::new(pipe).split(b'\n') {
                let Ok(bytes) = line else { break };
                let text = String::from_utf8_lossy(&bytes).trim_end_matches('\r').to_string();
                on_line(&text);
                stdout.push_str(&text);
                stdout.push('\n');
            }
        }
        let status = child.wait().map_err(|e| e.to_string())?;
        let stderr = err_reader.and_then(|t| t.join().ok()).map(|b| decode(&b)).unwrap_or_default();
        Ok(CmdOut { code: status.code().unwrap_or(-1), stdout, stderr })
    }
    fn spawn(&self, program: &str, args: &[String]) -> Result<(), String> {
        let mut cmd = std::process::Command::new(program);
        cmd.args(args).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
        prepare_child(&mut cmd);
        cmd.spawn().map(|_| ()).map_err(|e| format!("{program}: {e}"))
    }
    fn read_file(&self, path: &str) -> Option<String> {
        std::fs::read_to_string(path).ok()
    }
    fn read_capped(&self, path: &str, max: u64) -> Result<Vec<u8>, &'static str> {
        let len = std::fs::metadata(path).map_err(|_| UNREADABLE_FILE)?.len();
        if len > max {
            return Err(TOO_BIG);
        }
        std::fs::read(path).map_err(|_| UNREADABLE_FILE)
    }
    fn write_file(&self, path: &str, content: &str) -> Result<(), String> {
        let p = std::path::Path::new(path);
        if let Some(dir) = p.parent() {
            std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        let tmp = format!("{path}.tmp");
        // Rest eines abgebrochenen Laufs; ein dort liegender Verweis wird nur selbst entfernt, nicht sein Ziel.
        let _ = std::fs::remove_file(&tmp);
        // Neu anlegen (nie einer vorhandenen Datei folgen) und von Anfang an nur für diesen Nutzer lesbar: Env-Datei
        // (Datenbank-Passwort) und Notfallblatt wären sonst bis zum Setzen der Rechte für andere lesbar. Windows: das
        // Profil-Verzeichnis ist ohnehin nur für den Nutzer freigegeben.
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let done =
            opts.open(&tmp).and_then(|mut f| std::io::Write::write_all(&mut f, content.as_bytes())).and_then(|()| std::fs::rename(&tmp, p));
        if done.is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        done.map_err(|e| e.to_string())
    }
    fn remove_file(&self, path: &str) -> Result<(), String> {
        match std::fs::remove_file(path) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(e.to_string()),
        }
    }
    fn create_parent_dir(&self, path: &str) -> Result<(), String> {
        match std::path::Path::new(path).parent() {
            Some(dir) => std::fs::create_dir_all(dir).map_err(|e| e.to_string()),
            None => Ok(()),
        }
    }
    fn file_size(&self, path: &str) -> Option<u64> {
        std::fs::metadata(path).ok().map(|m| m.len())
    }
    fn port_free(&self, port: u16) -> bool {
        std::net::TcpListener::bind(("127.0.0.1", port)).is_ok()
    }
    fn now(&self) -> u64 {
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
    }
    fn random_hex(&self, bytes: usize) -> Result<String, String> {
        let mut buf = vec![0u8; bytes];
        getrandom::fill(&mut buf).map_err(|e| e.to_string())?;
        Ok(buf.iter().map(|b| format!("{b:02x}")).collect())
    }
    fn list_dir(&self, path: &str) -> Vec<String> {
        std::fs::read_dir(path)
            .map(|it| it.filter_map(|e| e.ok()).filter_map(|e| e.file_name().into_string().ok()).collect())
            .unwrap_or_default()
    }
    fn trash(&self, path: &str) -> Result<(), String> {
        // Mac: über NSFileManager statt Finder-Steuerung, sonst fragt macOS zusätzlich „… möchte Finder steuern“.
        #[cfg(target_os = "macos")]
        let result = {
            use trash::macos::{DeleteMethod, TrashContextExtMacos};
            let mut ctx = trash::TrashContext::default();
            ctx.set_delete_method(DeleteMethod::NsFileManager);
            ctx.delete(path)
        };
        #[cfg(not(target_os = "macos"))]
        let result = trash::delete(path);
        result.map_err(|e| e.to_string())
    }
    fn peer_cert_der(&self, host: &str, port: u16, timeout: std::time::Duration) -> Option<Vec<u8>> {
        tls_peek::peer_cert(host, port, timeout)
    }
    fn dns_ptr(&self, server: std::net::SocketAddr, ip: std::net::Ipv4Addr, timeout: std::time::Duration) -> Option<String> {
        crate::dns::ptr_lookup(server, ip, timeout)
    }
    fn win_run_elevated(&self, program: &str, params: &str) -> Result<Elevated, String> {
        #[cfg(windows)]
        return crate::win::run_elevated(program, params);
        #[cfg(not(windows))]
        return Err(format!("{program} {params}: {NOT_WINDOWS}"));
    }
    fn win_clipboard_set_secret(&self, text: &str) -> Result<(), String> {
        #[cfg(windows)]
        return crate::win::clipboard_set_secret(text);
        #[cfg(not(windows))]
        return {
            let _ = text;
            Err(NOT_WINDOWS.into())
        };
    }
    fn win_clipboard_clear_if(&self, text: &str) -> Result<(), String> {
        #[cfg(windows)]
        return crate::win::clipboard_clear_if(text);
        #[cfg(not(windows))]
        return {
            let _ = text;
            Err(NOT_WINDOWS.into())
        };
    }
    fn win_signature(&self, path: &str) -> Result<WinSignature, String> {
        #[cfg(windows)]
        return crate::win::signature(path);
        #[cfg(not(windows))]
        return Err(format!("{path}: {NOT_WINDOWS}"));
    }
    fn win_default_route(&self) -> Option<(std::net::Ipv4Addr, std::net::Ipv4Addr)> {
        #[cfg(windows)]
        return crate::win::default_route();
        #[cfg(not(windows))]
        return None;
    }
    fn win_user_fullname(&self) -> Option<String> {
        #[cfg(windows)]
        return crate::win::user_fullname();
        #[cfg(not(windows))]
        return None;
    }
    fn win_ui_language(&self) -> Option<String> {
        #[cfg(windows)]
        return crate::win::ui_language();
        #[cfg(not(windows))]
        return None;
    }
    fn win_system(&self) -> Option<WinSystem> {
        #[cfg(windows)]
        return crate::win::system();
        #[cfg(not(windows))]
        return None;
    }
}

#[cfg(not(windows))]
const NOT_WINDOWS: &str = "nur unter Windows";

/// Windows-Werkzeuge wie `wsl.exe -l` schreiben UTF-16; alles andere ist UTF-8.
pub fn decode(bytes: &[u8]) -> String {
    let looks_utf16 = bytes.len() >= 2
        && bytes.len().is_multiple_of(2)
        && bytes.iter().skip(1).step_by(2).filter(|b| **b == 0).count() * 2 > bytes.len() / 2;
    if looks_utf16 {
        let units: Vec<u16> = bytes.chunks(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect();
        return String::from_utf16_lossy(&units).trim_start_matches('\u{feff}').to_string();
    }
    String::from_utf8_lossy(bytes).to_string()
}

#[cfg(target_os = "windows")]
fn prepare_child(cmd: &mut std::process::Command) {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    cmd.creation_flags(CREATE_NO_WINDOW);
}
#[cfg(not(target_os = "windows"))]
fn prepare_child(cmd: &mut std::process::Command) {
    cmd.env("PATH", with_docker_dirs(&std::env::var("PATH").unwrap_or_default()));
}

/// macOS startet Apps mit dem kurzen `PATH` /usr/bin:/bin:/usr/sbin:/sbin. Docker sucht dort `docker-credential-desktop`
/// (`credsStore: desktop`), ohne die Docker-Ordner scheitert jeder Image-Pull mit „executable file not found in $PATH“.
#[cfg(any(test, not(target_os = "windows")))]
fn with_docker_dirs(current: &str) -> String {
    let mut path: Vec<&str> = current.split(':').filter(|p| !p.is_empty()).collect();
    for dir in
        ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/usr/local/bin", "/opt/homebrew/bin", "/Applications/Docker.app/Contents/Resources/bin"]
    {
        if !path.contains(&dir) {
            path.push(dir);
        }
    }
    path.join(":")
}

// ---------------------------------------------------------------------------------------------------------
// Attrappe für Tests
// ---------------------------------------------------------------------------------------------------------

/// Antwortet auf genau die Befehle, die ein Test vorgibt. Ein nicht vorgegebener Befehl gilt als
/// „Programm fehlt“, so fällt jeder unerwartete Aufruf im Test auf (`calls`).
pub struct FakeHost {
    pub os: Os,
    pub arch: Arch,
    pub home: String,
    pub envs: BTreeMap<String, String>,
    pub paths: RefCell<BTreeSet<String>>,
    pub files: RefCell<BTreeMap<String, String>>,
    /// Schlüssel: Programm und Argumente, mit Leerzeichen verbunden.
    pub cmds: RefCell<BTreeMap<String, Vec<CmdOut>>>,
    pub calls: RefCell<Vec<String>>,
    pub spawned: RefCell<Vec<String>>,
    pub trashed: RefCell<Vec<String>>,
    /// Pfade, deren Ordner `create_parent_dir` angelegt hat.
    pub parent_dirs: RefCell<Vec<String>>,
    /// (Befehlszeile, stdin) je `run_stdin`.
    pub stdin_log: RefCell<Vec<(String, String)>>,
    /// Zertifikat, das `peer_cert_der` liefert (None = keine Gegenstelle).
    pub peer_cert: RefCell<Option<Vec<u8>>>,
    /// Antwort auf `dns_ptr` (None = keine Antwort); `ptr_asked` hält „Server Adresse“ je Anfrage fest.
    pub ptr: RefCell<Option<String>>,
    pub ptr_asked: RefCell<Vec<String>>,
    pub busy_ports: BTreeSet<u16>,
    pub clock: u64,
    /// Antwort je UAC-Start, Schlüssel „Programm Argument-Zeile“; jeder Start steht als `runas <Schlüssel>` in `calls`.
    pub elevated: RefCell<BTreeMap<String, Elevated>>,
    /// Inhalt der Windows-Zwischenablage; `clipboard_locked`: jeder Zugriff scheitert (anderes Programm hält sie).
    pub clipboard: RefCell<Option<String>>,
    pub clipboard_locked: bool,
    /// Authenticode-Ergebnis je Datei.
    pub signatures: BTreeMap<String, WinSignature>,
    pub route: Option<(std::net::Ipv4Addr, std::net::Ipv4Addr)>,
    pub fullname: Option<String>,
    pub ui_language: Option<String>,
    pub win_sys: Option<WinSystem>,
}

impl FakeHost {
    pub fn mac() -> Self {
        Self::new(Os::Mac, Arch::Arm64, "/Users/erika")
    }
    pub fn windows() -> Self {
        // Erfunden und bewusst ohne „Users“-Ordner: privacy_lint weist jeden Windows-Benutzerpfad ab.
        Self::new(Os::Windows, Arch::X64, "D:\\Profiles\\erika")
    }
    pub fn new(os: Os, arch: Arch, home: &str) -> Self {
        FakeHost {
            os,
            arch,
            home: home.to_string(),
            envs: BTreeMap::new(),
            paths: RefCell::new(BTreeSet::new()),
            files: RefCell::new(BTreeMap::new()),
            cmds: RefCell::new(BTreeMap::new()),
            calls: RefCell::new(Vec::new()),
            spawned: RefCell::new(Vec::new()),
            trashed: RefCell::new(Vec::new()),
            parent_dirs: RefCell::new(Vec::new()),
            stdin_log: RefCell::new(Vec::new()),
            peer_cert: RefCell::new(None),
            ptr: RefCell::new(None),
            ptr_asked: RefCell::new(Vec::new()),
            busy_ports: BTreeSet::new(),
            clock: 1_800_000_000,
            elevated: RefCell::new(BTreeMap::new()),
            clipboard: RefCell::new(None),
            clipboard_locked: false,
            signatures: BTreeMap::new(),
            route: None,
            fullname: None,
            ui_language: None,
            win_sys: None,
        }
    }
    /// Antwort auf einen UAC-Start von `program` mit der Argument-Zeile `params`.
    pub fn on_elevated(self, program: &str, params: &str, out: Elevated) -> Self {
        self.elevated.borrow_mut().insert(format!("{program} {params}"), out);
        self
    }
    pub fn with_path(self, p: &str) -> Self {
        self.paths.borrow_mut().insert(p.to_string());
        self
    }
    pub fn with_env(mut self, k: &str, v: &str) -> Self {
        self.envs.insert(k.to_string(), v.to_string());
        self
    }
    /// Gleiche Antwort bei jedem Aufruf.
    pub fn on(self, cmdline: &str, out: CmdOut) -> Self {
        self.cmds.borrow_mut().insert(cmdline.to_string(), vec![out]);
        self
    }
    /// Antworten der Reihe nach; die letzte gilt für alle weiteren Aufrufe.
    pub fn on_seq(self, cmdline: &str, outs: Vec<CmdOut>) -> Self {
        self.cmds.borrow_mut().insert(cmdline.to_string(), outs);
        self
    }
    pub fn set(&self, cmdline: &str, out: CmdOut) {
        self.cmds.borrow_mut().insert(cmdline.to_string(), vec![out]);
    }
    pub fn called(&self, cmdline: &str) -> bool {
        self.calls.borrow().iter().any(|c| c == cmdline)
    }
    pub fn calls_starting(&self, prefix: &str) -> Vec<String> {
        self.calls.borrow().iter().filter(|c| c.starts_with(prefix)).cloned().collect()
    }
}

impl Host for FakeHost {
    fn os(&self) -> Os {
        self.os
    }
    fn arch(&self) -> Arch {
        self.arch
    }
    fn home(&self) -> String {
        self.home.clone()
    }
    fn env(&self, key: &str) -> Option<String> {
        self.envs.get(key).cloned()
    }
    fn exists(&self, path: &str) -> bool {
        self.paths.borrow().contains(path) || self.files.borrow().contains_key(path)
    }
    fn run(&self, program: &str, args: &[String]) -> Result<CmdOut, String> {
        let line = if args.is_empty() { program.to_string() } else { format!("{program} {}", args.join(" ")) };
        self.calls.borrow_mut().push(line.clone());
        let mut cmds = self.cmds.borrow_mut();
        match cmds.get_mut(&line) {
            Some(list) if list.len() > 1 => Ok(list.remove(0)),
            Some(list) if list.len() == 1 => Ok(list[0].clone()),
            _ => Err(format!("{program}: nicht vorhanden")),
        }
    }
    fn run_stdin(&self, program: &str, args: &[String], input: &str) -> Result<CmdOut, String> {
        let r = self.run(program, args);
        let line = self.calls.borrow().last().cloned().unwrap_or_default();
        self.stdin_log.borrow_mut().push((line, input.to_string()));
        r
    }
    fn run_lines(&self, program: &str, args: &[String], on_line: &mut dyn FnMut(&str)) -> Result<CmdOut, String> {
        let out = self.run(program, args)?;
        for l in out.stdout.lines() {
            on_line(l);
        }
        Ok(out)
    }
    fn spawn(&self, program: &str, args: &[String]) -> Result<(), String> {
        let line = if args.is_empty() { program.to_string() } else { format!("{program} {}", args.join(" ")) };
        self.spawned.borrow_mut().push(line);
        Ok(())
    }
    fn read_file(&self, path: &str) -> Option<String> {
        self.files.borrow().get(path).cloned()
    }
    fn read_capped(&self, path: &str, max: u64) -> Result<Vec<u8>, &'static str> {
        let f = self.files.borrow();
        let c = f.get(path).ok_or(UNREADABLE_FILE)?;
        if c.len() as u64 > max {
            return Err(TOO_BIG);
        }
        Ok(c.as_bytes().to_vec())
    }
    fn write_file(&self, path: &str, content: &str) -> Result<(), String> {
        self.files.borrow_mut().insert(path.to_string(), content.to_string());
        Ok(())
    }
    fn remove_file(&self, path: &str) -> Result<(), String> {
        self.files.borrow_mut().remove(path);
        self.paths.borrow_mut().remove(path);
        Ok(())
    }
    fn create_parent_dir(&self, path: &str) -> Result<(), String> {
        self.parent_dirs.borrow_mut().push(path.to_string());
        Ok(())
    }
    fn file_size(&self, path: &str) -> Option<u64> {
        self.files.borrow().get(path).map(|c| c.len() as u64)
    }
    fn port_free(&self, port: u16) -> bool {
        !self.busy_ports.contains(&port)
    }
    fn now(&self) -> u64 {
        self.clock
    }
    fn random_hex(&self, bytes: usize) -> Result<String, String> {
        Ok("ab".repeat(bytes))
    }
    /// Einträge = alle bekannten Pfade/Dateien direkt unter `path`.
    fn list_dir(&self, path: &str) -> Vec<String> {
        let prefix = format!("{}{}", path.trim_end_matches(['/', '\\']), sep(self.os));
        let mut out: Vec<String> = self
            .paths
            .borrow()
            .iter()
            .cloned()
            .chain(self.files.borrow().keys().cloned())
            .filter_map(|p| p.strip_prefix(&prefix).map(|rest| rest.split(['/', '\\']).next().unwrap_or("").to_string()))
            .filter(|n| !n.is_empty())
            .collect();
        out.sort();
        out.dedup();
        out
    }
    fn trash(&self, path: &str) -> Result<(), String> {
        self.trashed.borrow_mut().push(path.to_string());
        self.remove_file(path)
    }
    fn peer_cert_der(&self, _host: &str, _port: u16, _timeout: std::time::Duration) -> Option<Vec<u8>> {
        self.peer_cert.borrow().clone()
    }
    fn dns_ptr(&self, server: std::net::SocketAddr, ip: std::net::Ipv4Addr, _timeout: std::time::Duration) -> Option<String> {
        self.ptr_asked.borrow_mut().push(format!("{server} {ip}"));
        self.ptr.borrow().clone()
    }
    fn win_run_elevated(&self, program: &str, params: &str) -> Result<Elevated, String> {
        let key = format!("{program} {params}");
        self.calls.borrow_mut().push(format!("runas {key}"));
        self.elevated.borrow().get(&key).copied().ok_or_else(|| format!("{program}: nicht vorhanden"))
    }
    fn win_clipboard_set_secret(&self, text: &str) -> Result<(), String> {
        if self.clipboard_locked {
            return Err("gesperrt".into());
        }
        *self.clipboard.borrow_mut() = Some(text.to_string());
        Ok(())
    }
    fn win_clipboard_clear_if(&self, text: &str) -> Result<(), String> {
        if self.clipboard_locked {
            return Err("gesperrt".into());
        }
        let mut c = self.clipboard.borrow_mut();
        if c.as_deref() == Some(text) {
            *c = None;
        }
        Ok(())
    }
    fn win_signature(&self, path: &str) -> Result<WinSignature, String> {
        self.signatures.get(path).cloned().ok_or_else(|| format!("{path}: nicht lesbar"))
    }
    fn win_default_route(&self) -> Option<(std::net::Ipv4Addr, std::net::Ipv4Addr)> {
        self.route
    }
    fn win_user_fullname(&self) -> Option<String> {
        self.fullname.clone()
    }
    fn win_ui_language(&self) -> Option<String> {
        self.ui_language.clone()
    }
    fn win_system(&self) -> Option<WinSystem> {
        self.win_sys.clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn join_uses_target_separator() {
        assert_eq!(join(Os::Mac, &["/Users/erika/", "Library", "x.json"]), "/Users/erika/Library/x.json");
        assert_eq!(join(Os::Windows, &["D:\\Profiles\\erika", "AppData"]), "D:\\Profiles\\erika\\AppData");
    }

    #[test]
    fn decode_reads_utf16_from_wsl() {
        let bytes: Vec<u8> = "Ubuntu\r\n".encode_utf16().flat_map(|u| u.to_le_bytes()).collect();
        assert_eq!(decode(&bytes), "Ubuntu\r\n");
        assert_eq!(decode("Grüße".as_bytes()), "Grüße");
    }

    /// Live-Fund: Apps starten auf dem Mac mit kurzem `PATH`, Docker findet dann `docker-credential-desktop` nicht.
    #[test]
    fn child_path_adds_docker_dirs_and_keeps_the_existing_order() {
        let p = with_docker_dirs("/custom/bin:/usr/bin");
        let parts: Vec<&str> = p.split(':').collect();
        assert_eq!(&parts[..2], ["/custom/bin", "/usr/bin"]);
        assert!(parts.contains(&"/Applications/Docker.app/Contents/Resources/bin"));
        assert_eq!(parts.iter().filter(|d| **d == "/usr/bin").count(), 1);
        assert!(with_docker_dirs("").split(':').all(|d| !d.is_empty()));
    }

    /// Echter TLS-Server auf 127.0.0.1 mit einer Attrappe des FritzBox-Zertifikats (erfundene Kennung).
    #[test]
    fn reads_the_certificate_of_a_real_tls_server_without_verifying() {
        use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
        use std::sync::Arc;
        let ck = rcgen::generate_simple_self_signed(vec!["fritz.box".to_string(), "deine-domain.myfritz.net".to_string()]).unwrap();
        let cert = CertificateDer::from(ck.cert.der().to_vec());
        let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(ck.key_pair.serialize_der()));
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let cfg = Arc::new(
            rustls::ServerConfig::builder_with_provider(provider)
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(vec![cert], key)
                .unwrap(),
        );
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let mut c = rustls::ServerConnection::new(cfg).unwrap();
            while c.is_handshaking() {
                if c.complete_io(&mut s).is_err() {
                    break;
                }
            }
        });
        let der = RealHost.peer_cert_der("127.0.0.1", port, std::time::Duration::from_secs(5)).expect("Zertifikat gelesen");
        server.join().unwrap();
        assert_eq!(crate::suggest::myfritz_zone_from_der(&der).as_deref(), Some("deine-domain.myfritz.net"));
        // Niemand lauscht: schnell None, kein Fehler.
        let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        assert!(RealHost.peer_cert_der("127.0.0.1", closed, std::time::Duration::from_millis(500)).is_none());
    }

    /// Der Kern meldet seine Schritte als Zeilen, während er läuft; stderr darf dabei nicht verloren gehen.
    #[cfg(unix)]
    #[test]
    fn run_lines_hands_over_each_line_and_keeps_stderr() {
        let mut seen = Vec::new();
        let out = RealHost
            .run_lines("sh", &args(&["-c", "echo eins; echo fehler >&2; echo zwei; exit 3"]), &mut |l| seen.push(l.to_string()))
            .unwrap();
        assert_eq!(seen, vec!["eins", "zwei"]);
        assert_eq!((out.code, out.stdout.as_str(), out.stderr.as_str()), (3, "eins\nzwei\n", "fehler\n"));
    }

    /// Die Zwischendatei entsteht neu und sofort nur für den Nutzer lesbar: Ein dort abgelegter Verweis lenkt den Inhalt
    /// (Notfallblatt, Datenbank-Passwort) nicht in eine fremde Datei um.
    #[cfg(unix)]
    #[test]
    fn write_file_never_writes_through_a_planted_tmp_link() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("la_host_write_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let target = dir.join("blatt.txt");
        let other = dir.join("fremd.txt");
        std::fs::write(&other, "fremd").unwrap();
        std::os::unix::fs::symlink(&other, dir.join("blatt.txt.tmp")).unwrap();
        RealHost.write_file(target.to_str().unwrap(), "geheim").unwrap();
        let mode = std::fs::metadata(&target).unwrap().permissions().mode() & 0o777;
        let (written, untouched) = (std::fs::read_to_string(&target).unwrap(), std::fs::read_to_string(&other).unwrap());
        let is_link = std::fs::symlink_metadata(&target).unwrap().file_type().is_symlink();
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!((written.as_str(), untouched.as_str(), mode, is_link), ("geheim", "fremd", 0o600, false));
    }

    #[test]
    fn fake_unknown_command_counts_as_missing_program() {
        let h = FakeHost::mac();
        assert!(h.run("docker", &args(&["info"])).is_err());
        assert!(h.called("docker info"));
    }
}
