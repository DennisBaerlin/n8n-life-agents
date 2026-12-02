//! Windows-Funktionen hinter den `win_*`-Methoden von `host::Host`, ohne PowerShell: Familien haben kein pwsh, und
//! eine PowerShell-Shell setzt die App nicht voraus. Die Logik dahinter (was geprüft, verglichen, gequotet wird) steht in
//! den Modulen und ihren Tests gegen `FakeHost`; hier steht nur der Aufruf.
//!
//! Das ist der einzige `unsafe`-Code der Bibliothek. Jeder Block nennt mit `SAFETY`, warum er hält; Quellen je Funktion
//! (Microsoft Learn) stehen am Aufruf. Zeiger aus Windows werden nur gelesen, solange ihr Puffer lebt, und jedes Handle
//! hat genau eine Freigabe.

use std::ffi::c_void;
use std::net::Ipv4Addr;
use std::time::Duration;

use windows::core::{w, HSTRING, PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, ERROR_BUFFER_OVERFLOW, ERROR_CANCELLED, HANDLE, HGLOBAL, HWND, NO_ERROR, WAIT_OBJECT_0};
use zeroize::Zeroizing;

use crate::host::{Elevated, WinSignature, WinSystem};

/// Zeichenkette als nullterminiertes UTF-16 für Windows.
fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(Some(0)).collect()
}

// ---------------------------------------------------------------------------------------------------------
// Benutzerkontensteuerung
// ---------------------------------------------------------------------------------------------------------

/// `program` mit dem Verb `runas` starten (UAC-Dialog), warten, Exit-Code zurück. Eigener Faden, weil ShellExecuteEx
/// COM im Single-Threaded Apartment erwartet und der aufrufende Faden (Tauri) schon anders eingerichtet sein kann.
pub fn run_elevated(program: &str, params: &str) -> Result<Elevated, String> {
    let (program, params) = (program.to_string(), params.to_string());
    std::thread::spawn(move || run_elevated_sta(&program, &params)).join().map_err(|_| "UAC-Faden abgebrochen".to_string())?
}

fn run_elevated_sta(program: &str, params: &str) -> Result<Elevated, String> {
    use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE};
    use windows::Win32::System::Threading::{GetExitCodeProcess, WaitForSingleObject, INFINITE};
    use windows::Win32::UI::Shell::{ShellExecuteExW, SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW};
    use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

    // „COM should be initialized before ShellExecuteEx is called“, mit genau diesen Schaltern
    // (https://learn.microsoft.com/en-us/windows/win32/api/shellapi/nf-shellapi-shellexecuteexw).
    // SAFETY: frischer Faden ohne COM; bei Erfolg folgt unten genau ein CoUninitialize auf demselben Faden.
    let com = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE) };
    let file = wide(program);
    let args = wide(params);
    // NOCLOSEPROCESS liefert hProcess (der Aufrufer schließt es), NOASYNC wartet den Start ab, FLAG_NO_UI unterdrückt nur
    // Fehler-Dialoge (wie .NET Process.Start), nicht den UAC-Dialog
    // (https://learn.microsoft.com/en-us/windows/win32/api/shellapi/ns-shellapi-shellexecuteinfow).
    let mut info = SHELLEXECUTEINFOW {
        cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
        lpVerb: w!("runas"),
        lpFile: PCWSTR(file.as_ptr()),
        lpParameters: PCWSTR(args.as_ptr()),
        nShow: SW_SHOWNORMAL.0,
        ..Default::default()
    };
    // SAFETY: `info` ist vollständig belegt und cbSize stimmt; `file`, `args` und das `w!`-Literal leben bis nach dem
    // Aufruf. Abbruch im Dialog: ERROR_CANCELLED (1223), unabhängig von der Sprache von Windows.
    let started = unsafe { ShellExecuteExW(&mut info) };
    let result = match started {
        Err(e) if e.code() == ERROR_CANCELLED.to_hresult() => Ok(Elevated::Cancelled),
        Err(e) => Err(format!("ShellExecuteExW: {e}")),
        Ok(()) if info.hProcess.is_invalid() => Err("ShellExecuteExW: kein Prozess".into()),
        Ok(()) => {
            let process = info.hProcess;
            let mut code = 0u32;
            // SAFETY: `process` ist das gültige Prozess-Handle aus ShellExecuteExW (NOCLOSEPROCESS), es wird nur hier
            // benutzt und danach genau einmal geschlossen
            // (https://learn.microsoft.com/en-us/windows/win32/api/synchapi/nf-synchapi-waitforsingleobject,
            // https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-getexitcodeprocess).
            let waited = unsafe {
                let r = if WaitForSingleObject(process, INFINITE) == WAIT_OBJECT_0 {
                    GetExitCodeProcess(process, &mut code).map_err(|e| format!("GetExitCodeProcess: {e}"))
                } else {
                    Err("WaitForSingleObject".to_string())
                };
                let _ = CloseHandle(process);
                r
            };
            waited.map(|()| Elevated::Exited(code))
        }
    };
    if com.is_ok() {
        // SAFETY: Gegenstück zum erfolgreichen CoInitializeEx oben, selber Faden.
        unsafe { CoUninitialize() };
    }
    result
}

// ---------------------------------------------------------------------------------------------------------
// Zwischenablage
// ---------------------------------------------------------------------------------------------------------

/// Unsichtbares Nur-Nachrichten-Fenster als Besitzer der Zwischenablage: Mit NULL als Besitzer lässt EmptyClipboard den
/// Besitzer leer, „this causes SetClipboardData to fail“
/// (https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-openclipboard,
/// https://learn.microsoft.com/en-us/windows/win32/winmsg/window-features#message-only-windows). Wird im selben Faden
/// angelegt und zerstört; die Daten bleiben nach dem Zerstören in der Zwischenablage.
struct OwnerWindow(HWND);

impl OwnerWindow {
    fn new() -> Result<Self, String> {
        use windows::Win32::UI::WindowsAndMessaging::{CreateWindowExW, HWND_MESSAGE, WINDOW_EX_STYLE, WINDOW_STYLE};
        // SAFETY: Systemklasse „STATIC“, kein Fenstertext, keine Erzeugungsdaten; das Handle gehört diesem Wert und wird in
        // `drop` genau einmal zerstört.
        let hwnd = unsafe {
            CreateWindowExW(
                WINDOW_EX_STYLE(0),
                w!("STATIC"),
                PCWSTR::null(),
                WINDOW_STYLE(0),
                0,
                0,
                0,
                0,
                Some(HWND_MESSAGE),
                None,
                None,
                None,
            )
        }
        .map_err(|e| format!("CreateWindowExW: {e}"))?;
        Ok(OwnerWindow(hwnd))
    }
}

impl Drop for OwnerWindow {
    fn drop(&mut self) {
        // SAFETY: eigenes Fenster aus `new`, im selben Faden angelegt, noch nicht zerstört.
        let _ = unsafe { windows::Win32::UI::WindowsAndMessaging::DestroyWindow(self.0) };
    }
}

/// Geöffnete Zwischenablage; `drop` schließt sie wieder (auch nach einem Fehler dazwischen).
struct OpenClipboard;

impl OpenClipboard {
    /// Ein anderes Programm kann die Zwischenablage kurz halten: je `WIN_CLIP_TRIES` Versuche im Abstand von
    /// `WIN_CLIP_WAIT_MS`.
    fn open(owner: &OwnerWindow) -> Result<Self, String> {
        use crate::backup::{WIN_CLIP_TRIES, WIN_CLIP_WAIT_MS};
        let mut last = String::new();
        for i in 0..WIN_CLIP_TRIES {
            // SAFETY: `owner.0` ist ein lebendes Fenster dieses Fadens; bei Erfolg schließt `drop` die Zwischenablage.
            match unsafe { windows::Win32::System::DataExchange::OpenClipboard(Some(owner.0)) } {
                Ok(()) => return Ok(OpenClipboard),
                Err(e) => last = format!("OpenClipboard: {e}"),
            }
            if i + 1 < WIN_CLIP_TRIES {
                std::thread::sleep(Duration::from_millis(WIN_CLIP_WAIT_MS));
            }
        }
        Err(last)
    }
}

impl Drop for OpenClipboard {
    fn drop(&mut self) {
        // SAFETY: Die Zwischenablage wurde in `open` von diesem Faden geöffnet.
        let _ = unsafe { windows::Win32::System::DataExchange::CloseClipboard() };
    }
}

/// `bytes` als neues Objekt im Format `format` in die geöffnete Zwischenablage. Der Speicher muss aus
/// `GlobalAlloc(GMEM_MOVEABLE)` stammen und gehört nach Erfolg dem System; scheitert es, wird er genullt und freigegeben
/// (https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setclipboarddata).
fn put(_open: &OpenClipboard, format: u32, bytes: &[u8]) -> Result<(), String> {
    use windows::Win32::Foundation::GlobalFree;
    use windows::Win32::System::DataExchange::SetClipboardData;
    use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
    // SAFETY: neuer Block mit genau `bytes.len()` Bytes.
    let mem = unsafe { GlobalAlloc(GMEM_MOVEABLE, bytes.len()) }.map_err(|e| format!("GlobalAlloc: {e}"))?;
    let fill = |value: Option<&[u8]>| -> bool {
        // SAFETY: `mem` ist ein eigener, noch nicht übergebener Block mit `bytes.len()` Bytes; geschrieben wird nur
        // zwischen Lock und Unlock und nie über die Länge hinaus. GlobalUnlock meldet beim letzten Unlock FALSE mit
        // NO_ERROR, darum zählt sein Ergebnis nicht.
        unsafe {
            let p = GlobalLock(mem) as *mut u8;
            if p.is_null() {
                return false;
            }
            match value {
                Some(v) => std::ptr::copy_nonoverlapping(v.as_ptr(), p, v.len()),
                None => std::ptr::write_bytes(p, 0, bytes.len()),
            }
            let _ = GlobalUnlock(mem);
        }
        true
    };
    // SAFETY: Bei Erfolg geht `mem` an das System über; sonst gehört er weiter uns und wird genullt und freigegeben.
    let set = fill(Some(bytes)) && unsafe { SetClipboardData(format, Some(HANDLE(mem.0))) }.is_ok();
    if !set {
        fill(None);
        // SAFETY: Der Block wurde nicht übergeben, er gehört noch uns.
        let _ = unsafe { GlobalFree(Some(mem)) };
        return Err(format!("SetClipboardData {format}"));
    }
    Ok(())
}

/// Text in die Zwischenablage, dazu die drei Formate gegen Zwischenablage-Verlauf und Abgleich mit anderen Geräten
/// (`backup::WIN_PROTECT_FORMATS`, DWORD 0; https://learn.microsoft.com/en-us/windows/win32/dataxchg/clipboard-formats,
/// Namen über https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-registerclipboardformatw).
pub fn clipboard_set_secret(text: &str) -> Result<(), String> {
    use windows::Win32::System::DataExchange::{EmptyClipboard, RegisterClipboardFormatW};
    use windows::Win32::System::Ole::CF_UNICODETEXT;
    let mut formats = Vec::new();
    for name in crate::backup::WIN_PROTECT_FORMATS {
        // SAFETY: nullterminierter Name aus HSTRING, nur gelesen.
        let id = unsafe { RegisterClipboardFormatW(&HSTRING::from(name)) };
        if id == 0 {
            return Err(format!("RegisterClipboardFormatW {name}"));
        }
        formats.push(id);
    }
    let units = Zeroizing::new(wide(text));
    let bytes = Zeroizing::new(units.iter().flat_map(|u| u.to_le_bytes()).collect::<Vec<u8>>());
    let owner = OwnerWindow::new()?;
    let open = OpenClipboard::open(&owner)?;
    // SAFETY: Zwischenablage ist von diesem Faden mit eigenem Besitzer-Fenster geöffnet
    // (https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-emptyclipboard).
    unsafe { EmptyClipboard() }.map_err(|e| format!("EmptyClipboard: {e}"))?;
    // Markierungen vor dem Text, und bei jedem Fehler wieder leeren: Nie bleibt der Schlüssel ohne Markierung stehen
    // (sichtbar für Verlauf und Abgleich), auch nicht, wenn erst ein späteres Format scheitert.
    let filled = formats
        .iter()
        .try_for_each(|id| put(&open, *id, &0u32.to_le_bytes()))
        .and_then(|()| put(&open, u32::from(CF_UNICODETEXT.0), &bytes));
    if filled.is_err() {
        // SAFETY: wie oben, Zwischenablage noch offen.
        let _ = unsafe { EmptyClipboard() };
    }
    filled
}

/// Zwischenablage leeren, wenn dort noch genau `text` steht. Fremder Inhalt bleibt unberührt; die gelesene Kopie wird
/// genullt (https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-getclipboarddata).
pub fn clipboard_clear_if(text: &str) -> Result<(), String> {
    use windows::Win32::System::DataExchange::{EmptyClipboard, GetClipboardData};
    use windows::Win32::System::Memory::{GlobalLock, GlobalSize, GlobalUnlock};
    use windows::Win32::System::Ole::CF_UNICODETEXT;
    let owner = OwnerWindow::new()?;
    let _open = OpenClipboard::open(&owner)?;
    // SAFETY: Zwischenablage ist geöffnet; kein Text darin ist kein Fehler.
    let Ok(handle) = (unsafe { GetClipboardData(u32::from(CF_UNICODETEXT.0)) }) else {
        return Ok(());
    };
    let mem = HGLOBAL(handle.0);
    // SAFETY: Das Objekt gehört dem System und bleibt bis CloseClipboard gültig; gelesen werden höchstens GlobalSize Bytes
    // als u16 bis zur ersten Null, zwischen Lock und Unlock.
    let current = unsafe {
        let p = GlobalLock(mem) as *const u16;
        if p.is_null() {
            return Ok(());
        }
        let max = GlobalSize(mem) / 2;
        let all = std::slice::from_raw_parts(p, max);
        let copy = Zeroizing::new(all.iter().take_while(|u| **u != 0).copied().collect::<Vec<u16>>());
        let _ = GlobalUnlock(mem);
        copy
    };
    let ours = Zeroizing::new(text.encode_utf16().collect::<Vec<u16>>());
    if *current == *ours {
        // SAFETY: Zwischenablage ist von diesem Faden geöffnet.
        unsafe { EmptyClipboard() }.map_err(|e| format!("EmptyClipboard: {e}"))?;
    }
    Ok(())
}

// ---------------------------------------------------------------------------------------------------------
// Authenticode
// ---------------------------------------------------------------------------------------------------------

/// Unterschrift einer Datei mit Sperrprüfung über die Kette (ohne die Wurzel: sie ist der Vertrauensanker im
/// Windows-Speicher und hat keine Stelle über sich, die sie sperren könnte). Bei `trust == 0` dazu das Feld O= im
/// Zertifikat des Unterzeichners. Ablauf wie
/// https://learn.microsoft.com/en-us/windows/win32/seccrypto/example-c-program--verifying-the-signature-of-a-pe-file,
/// Felder https://learn.microsoft.com/en-us/windows/win32/api/wintrust/ns-wintrust-wintrust_data.
pub fn signature(path: &str) -> Result<WinSignature, String> {
    use windows::Win32::Security::WinTrust::{
        WinVerifyTrust, WINTRUST_ACTION_GENERIC_VERIFY_V2, WINTRUST_DATA, WINTRUST_DATA_0, WINTRUST_FILE_INFO, WTD_CHOICE_FILE,
        WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT, WTD_REVOKE_WHOLECHAIN, WTD_STATEACTION_CLOSE, WTD_STATEACTION_VERIFY, WTD_UI_NONE,
    };
    let file = wide(path);
    let mut info = WINTRUST_FILE_INFO {
        cbStruct: std::mem::size_of::<WINTRUST_FILE_INFO>() as u32,
        pcwszFilePath: PCWSTR(file.as_ptr()),
        ..Default::default()
    };
    let mut data = WINTRUST_DATA {
        cbStruct: std::mem::size_of::<WINTRUST_DATA>() as u32,
        dwUIChoice: WTD_UI_NONE,
        fdwRevocationChecks: WTD_REVOKE_WHOLECHAIN,
        dwUnionChoice: WTD_CHOICE_FILE,
        Anonymous: WINTRUST_DATA_0 { pFile: &mut info },
        dwStateAction: WTD_STATEACTION_VERIFY,
        dwProvFlags: WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT,
        ..Default::default()
    };
    let mut action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    // SAFETY: `data` und `info` sind vollständig belegt, `file` lebt bis nach dem Schließen unten; ohne Fenster (UI_NONE).
    // https://learn.microsoft.com/en-us/windows/win32/api/wintrust/nf-wintrust-winverifytrust
    let trust = unsafe { WinVerifyTrust(HWND::default(), &mut action, &mut data as *mut WINTRUST_DATA as *mut c_void) };
    let org = if trust == 0 { signer_org(data.hWVTStateData) } else { None };
    // Jedes VERIFY verlangt ein CLOSE, sonst bleibt der Zustand belegt.
    data.dwStateAction = WTD_STATEACTION_CLOSE;
    // SAFETY: dieselben Strukturen, jetzt nur zum Freigeben von hWVTStateData.
    let _ = unsafe { WinVerifyTrust(HWND::default(), &mut action, &mut data as *mut WINTRUST_DATA as *mut c_void) };
    Ok(WinSignature { trust, org })
}

/// Feld O= des ersten Unterzeichners
/// (https://learn.microsoft.com/en-us/windows/win32/api/wintrust/nf-wintrust-wthelperprovdatafromstatedata,
/// https://learn.microsoft.com/en-us/windows/win32/api/wintrust/nf-wintrust-wthelpergetprovsignerfromchain,
/// https://learn.microsoft.com/en-us/windows/win32/api/wincrypt/nf-wincrypt-certgetnamestringw).
fn signer_org(state: HANDLE) -> Option<String> {
    use windows::Win32::Security::Cryptography::{szOID_ORGANIZATION_NAME, CertGetNameStringW, CERT_NAME_ATTR_TYPE};
    use windows::Win32::Security::WinTrust::{WTHelperGetProvSignerFromChain, WTHelperProvDataFromStateData};
    // SAFETY: `state` stammt aus einem erfolgreichen VERIFY und ist bis zum CLOSE gültig; jeder Zeiger wird vor dem Lesen
    // auf NULL geprüft, die Kette nur bis `csCertChain` gelesen. Die OID ist eine ANSI-Zeichenkette (`PCSTR`), wie
    // CERT_NAME_ATTR_TYPE sie erwartet; der Puffer hat die Länge, die der erste Aufruf meldet (mit Null am Ende).
    unsafe {
        let prov = WTHelperProvDataFromStateData(state);
        if prov.is_null() {
            return None;
        }
        let signer = WTHelperGetProvSignerFromChain(prov, 0, false, 0);
        if signer.is_null() || (*signer).csCertChain == 0 || (*signer).pasCertChain.is_null() {
            return None;
        }
        let cert = (*(*signer).pasCertChain).pCert;
        if cert.is_null() {
            return None;
        }
        let oid = Some(szOID_ORGANIZATION_NAME.0 as *const c_void);
        let len = CertGetNameStringW(cert, CERT_NAME_ATTR_TYPE, 0, oid, None) as usize;
        if len <= 1 {
            return None;
        }
        let mut buf = vec![0u16; len];
        let got = CertGetNameStringW(cert, CERT_NAME_ATTR_TYPE, 0, oid, Some(&mut buf)) as usize;
        String::from_utf16(&buf[..got.saturating_sub(1)]).ok()
    }
}

// ---------------------------------------------------------------------------------------------------------
// Netz, Nutzer, Sprache
// ---------------------------------------------------------------------------------------------------------

/// IPv4 aus einer Socket-Adresse von Windows (nur AF_INET).
///
/// SAFETY (Aufrufer): `sa.lpSockaddr` ist NULL oder zeigt auf `iSockaddrLength` gültige Bytes.
unsafe fn ipv4_of(sa: &windows::Win32::Networking::WinSock::SOCKET_ADDRESS) -> Option<Ipv4Addr> {
    use windows::Win32::Networking::WinSock::{AF_INET, SOCKADDR_IN};
    if sa.lpSockaddr.is_null() || (sa.iSockaddrLength as usize) < std::mem::size_of::<SOCKADDR_IN>() {
        return None;
    }
    // SAFETY: laut Aufrufer gültig; Länge oben geprüft, Familie vor dem Umdeuten auf SOCKADDR_IN.
    unsafe {
        if (*sa.lpSockaddr).sa_family != AF_INET {
            return None;
        }
        let sin = &*(sa.lpSockaddr as *const SOCKADDR_IN);
        // S_addr steht in Netz-Reihenfolge im Speicher: die Bytes so, wie sie liegen.
        Some(Ipv4Addr::from(sin.sin_addr.S_un.S_addr.to_ne_bytes()))
    }
}

/// Erster aktiver Adapter mit IPv4-Standard-Gateway: eigene Adresse und Router.
/// 15-KB-Puffer, bei ERROR_BUFFER_OVERFLOW mit der gemeldeten Größe erneut, höchstens dreimal (die Liste kann zwischen den
/// Aufrufen wachsen)
/// (https://learn.microsoft.com/en-us/windows/win32/api/iphlpapi/nf-iphlpapi-getadaptersaddresses).
pub fn default_route() -> Option<(Ipv4Addr, Ipv4Addr)> {
    use windows::Win32::NetworkManagement::IpHelper::{
        GetAdaptersAddresses, GAA_FLAG_INCLUDE_GATEWAYS, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER, GAA_FLAG_SKIP_MULTICAST,
        IP_ADAPTER_ADDRESSES_LH,
    };
    use windows::Win32::NetworkManagement::Ndis::IfOperStatusUp;
    use windows::Win32::Networking::WinSock::AF_INET;
    let flags = GAA_FLAG_INCLUDE_GATEWAYS | GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    let mut size: u32 = 15 * 1024;
    // u64 statt u8: Die Strukturen brauchen 8-Byte-Ausrichtung.
    let mut buf: Vec<u64> = Vec::new();
    for _ in 0..3 {
        buf = vec![0u64; (size as usize).div_ceil(8)];
        // SAFETY: Puffer mit `size` Bytes, ausgerichtet; Windows schreibt höchstens so viel und meldet sonst die nötige Größe.
        let r = unsafe {
            GetAdaptersAddresses(u32::from(AF_INET.0), flags, None, Some(buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH), &mut size)
        };
        if r == ERROR_BUFFER_OVERFLOW.0 {
            continue;
        }
        if r != NO_ERROR.0 {
            return None;
        }
        // SAFETY: Bei NO_ERROR liegt in `buf` eine verkettete Liste, deren Zeiger alle in `buf` zeigen; `buf` lebt bis zum
        // Ende der Schleife, jeder Zeiger wird vor dem Lesen auf NULL geprüft.
        unsafe {
            let mut a = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;
            while !a.is_null() {
                if (*a).OperStatus == IfOperStatusUp {
                    let mut g = (*a).FirstGatewayAddress;
                    let mut router = None;
                    while router.is_none() && !g.is_null() {
                        router = ipv4_of(&(*g).Address);
                        g = (*g).Next;
                    }
                    let mut u = (*a).FirstUnicastAddress;
                    let mut ip = None;
                    while ip.is_none() && !u.is_null() {
                        ip = ipv4_of(&(*u).Address);
                        u = (*u).Next;
                    }
                    if let (Some(ip), Some(router)) = (ip, router) {
                        return Some((ip, router));
                    }
                }
                a = (*a).Next;
            }
        }
        return None;
    }
    drop(buf);
    None
}

/// Voller Name des angemeldeten lokalen Kontos: Anmeldename, dann `USER_INFO_10`
/// (https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-getusernamew,
/// https://learn.microsoft.com/en-us/windows/win32/api/lmaccess/nf-lmaccess-netusergetinfo,
/// https://learn.microsoft.com/en-us/windows/win32/api/lmapibuf/nf-lmapibuf-netapibufferfree).
pub fn user_fullname() -> Option<String> {
    use windows::Win32::NetworkManagement::NetManagement::{NERR_Success, NetApiBufferFree, NetUserGetInfo, UNLEN, USER_INFO_10};
    use windows::Win32::System::WindowsProgramming::GetUserNameW;
    let mut name = [0u16; UNLEN as usize + 1];
    let mut len = name.len() as u32;
    // SAFETY: Puffer mit UNLEN+1 Zeichen, `len` nennt seine Größe; Windows schreibt nullterminiert hinein.
    unsafe { GetUserNameW(Some(PWSTR(name.as_mut_ptr())), &mut len) }.ok()?;
    let mut buf: *mut u8 = std::ptr::null_mut();
    // SAFETY: NULL-Server = dieser Rechner, `name` ist nullterminiert; den Puffer legt Windows an, er wird unten genau
    // einmal mit NetApiBufferFree freigegeben, und `usri10_full_name` wird vorher kopiert.
    unsafe {
        let r = NetUserGetInfo(PCWSTR::null(), PCWSTR(name.as_ptr()), 10, &mut buf);
        let full = if r == NERR_Success && !buf.is_null() {
            let info = &*(buf as *const USER_INFO_10);
            if info.usri10_full_name.is_null() {
                None
            } else {
                info.usri10_full_name.to_string().ok()
            }
        } else {
            None
        };
        if !buf.is_null() {
            NetApiBufferFree(Some(buf as *const c_void));
        }
        full.filter(|s| !s.is_empty())
    }
}

/// Sprache der Windows-Oberfläche als Locale-Name wie `de-DE`
/// (https://learn.microsoft.com/en-us/windows/win32/api/winnls/nf-winnls-getuserdefaultuilanguage,
/// https://learn.microsoft.com/en-us/windows/win32/api/winnls/nf-winnls-lcidtolocalename).
pub fn ui_language() -> Option<String> {
    use windows::Win32::Globalization::{GetUserDefaultUILanguage, LCIDToLocaleName};
    use windows::Win32::System::SystemServices::LOCALE_NAME_MAX_LENGTH;
    let mut buf = [0u16; LOCALE_NAME_MAX_LENGTH as usize];
    // SAFETY: Puffer mit LOCALE_NAME_MAX_LENGTH Zeichen; Rückgabe = geschriebene Zeichen samt Null, 0 bei Fehler. Ein
    // LANGID ist mit SORT_DEFAULT (0) zugleich der LCID.
    let n = unsafe { LCIDToLocaleName(u32::from(GetUserDefaultUILanguage()), Some(&mut buf), 0) };
    if n <= 1 {
        return None;
    }
    String::from_utf16(&buf[..n as usize - 1]).ok()
}

// ---------------------------------------------------------------------------------------------------------
// Rechner-Prüfung über WMI (Crate `wmi`, ohne eigenen unsafe-Code)
// ---------------------------------------------------------------------------------------------------------

#[derive(serde::Deserialize)]
#[serde(rename_all = "PascalCase")]
struct OsRow {
    build_number: Option<String>,
    caption: Option<String>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "PascalCase")]
struct ComputerRow {
    total_physical_memory: Option<u64>,
    hypervisor_present: Option<bool>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "PascalCase")]
struct DiskRow {
    free_space: Option<u64>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "PascalCase")]
struct CpuRow {
    virtualization_firmware_enabled: Option<bool>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "PascalCase")]
struct BatteryRow {
    battery_status: Option<u16>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "PascalCase")]
struct ServiceRow {
    state: Option<String>,
}

/// WMI-Klassen und Felder
/// (https://learn.microsoft.com/en-us/windows/win32/cimwin32prov/win32-operatingsystem, …/win32-computersystem,
/// …/win32-logicaldisk, …/win32-processor, …/win32-battery, …/win32-service). Eigener Faden: Die WMI-Verbindung braucht
/// COM im Mehrfaden-Apartment und ist an ihren Faden gebunden.
pub fn system() -> Option<WinSystem> {
    let drive = std::env::var("SystemDrive").unwrap_or_else(|_| "C:".into());
    std::thread::spawn(move || system_query(&drive)).join().ok().flatten()
}

fn system_query(drive: &str) -> Option<WinSystem> {
    let con = wmi::WMIConnection::new().ok()?;
    let os: Vec<OsRow> = con.raw_query("SELECT BuildNumber, Caption FROM Win32_OperatingSystem").ok()?;
    let os = os.into_iter().next()?;
    let cs: Vec<ComputerRow> = con.raw_query("SELECT TotalPhysicalMemory, HypervisorPresent FROM Win32_ComputerSystem").unwrap_or_default();
    let cs = cs.into_iter().next();
    // Nur ein Laufwerksbuchstabe mit Doppelpunkt kommt in die Abfrage.
    let b = drive.as_bytes();
    let free = if b.len() == 2 && b[0].is_ascii_alphabetic() && b[1] == b':' {
        let rows: Vec<DiskRow> =
            con.raw_query(format!("SELECT FreeSpace FROM Win32_LogicalDisk WHERE DeviceID = '{drive}'")).unwrap_or_default();
        rows.into_iter().next().and_then(|d| d.free_space).unwrap_or(0)
    } else {
        0
    };
    let cpu: Vec<CpuRow> = con.raw_query("SELECT VirtualizationFirmwareEnabled FROM Win32_Processor").unwrap_or_default();
    let batteries: Vec<BatteryRow> = con.raw_query("SELECT BatteryStatus FROM Win32_Battery").unwrap_or_default();
    let service: Vec<ServiceRow> = con.raw_query("SELECT State FROM Win32_Service WHERE Name = 'LanmanServer'").unwrap_or_default();
    Some(WinSystem {
        build: os.build_number.and_then(|b| b.trim().parse().ok()).unwrap_or(0),
        caption: os.caption.unwrap_or_default(),
        ram: cs.as_ref().and_then(|c| c.total_physical_memory).unwrap_or(0),
        free,
        virt: cpu.first().and_then(|c| c.virtualization_firmware_enabled).unwrap_or(false),
        hypervisor: cs.and_then(|c| c.hypervisor_present).unwrap_or(false),
        battery: !batteries.is_empty(),
        // BatteryStatus 1: „The battery is discharging.“
        on_battery: batteries.iter().any(|b| b.battery_status == Some(1)),
        lanman: service.into_iter().next().and_then(|s| s.state).unwrap_or_default(),
    })
}

// ---------------------------------------------------------------------------------------------------------
// Tests gegen das echte Windows (nur dort übersetzt; die Zwischenablage nur mit `CI`)
// ---------------------------------------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    /// Rundlauf über das echte CommandLineToArgvW: Was `admin::win_quote_arg` quotet, liest Windows unverändert zurück.
    #[test]
    fn quoting_round_trips_through_commandlinetoargvw() {
        use windows::Win32::Foundation::{LocalFree, HLOCAL};
        use windows::Win32::UI::Shell::CommandLineToArgvW;
        let samples = ["install", "--quiet", "a b", "a\"b", "a\\\"b", "D:\\x y\\", "D:\\x\\y", "", "\\\\", "\"", "x\\\\\"y z"];
        // Das erste Element liest Windows nach eigenen Regeln als Programmnamen; darum ein fester Name davor.
        let line =
            std::iter::once("prog".to_string()).chain(samples.iter().map(|s| crate::admin::win_quote_arg(s))).collect::<Vec<_>>().join(" ");
        let w = wide(&line);
        let mut n = 0i32;
        // SAFETY: nullterminierte Zeile; das Ergebnis ist ein Block aus LocalAlloc, gelesen werden genau `n` Einträge, dann
        // genau einmal LocalFree.
        let got: Vec<String> = unsafe {
            let argv = CommandLineToArgvW(PCWSTR(w.as_ptr()), &mut n);
            assert!(!argv.is_null());
            let v = (0..n as usize).map(|i| (*argv.add(i)).to_string().unwrap()).collect();
            let _ = LocalFree(Some(HLOCAL(argv as *mut c_void)));
            v
        };
        assert_eq!(&got[1..], samples.map(String::from).as_slice(), "{line}");
    }

    /// Das unsignierte Test-Programm selbst ist nicht gültig unterschrieben.
    #[test]
    fn unsigned_file_is_not_trusted() {
        let me = std::env::current_exe().unwrap();
        let s = signature(me.to_str().unwrap()).unwrap();
        assert_ne!(s.trust, 0, "{s:?}");
        assert_eq!(s.org, None);
    }

    /// Rot-Test am echten Windows: pwsh.exe ist gültig von Microsoft unterschrieben, aber nicht von Docker; die Prüfung
    /// des Docker-Installers muss daran scheitern.
    #[test]
    fn valid_signature_from_another_publisher_is_rejected_on_real_windows() {
        let pf = std::env::var("ProgramFiles").unwrap();
        let pwsh = format!("{pf}\\PowerShell\\7\\pwsh.exe");
        assert!(std::path::Path::new(&pwsh).exists(), "{pwsh} fehlt (Runner und Entwickler-Rechner haben pwsh 7)");
        let s = signature(&pwsh).unwrap();
        assert_eq!((s.trust, s.org.as_deref()), (0, Some("Microsoft Corporation")));
        let r = crate::docker_desktop::verify_windows(&crate::host::RealHost, &pwsh);
        assert_eq!(r, Err(crate::docker_desktop::FetchError::Signature("anderer Herausgeber".into())));
    }

    /// Echte Zwischenablage: setzen, fremden Inhalt stehen lassen, eigenen leeren. Erfundener Wert. Nur in CI: auf einem
    /// Entwickler-Rechner überschriebe der Test, was dort gerade kopiert ist.
    #[test]
    fn clipboard_sets_and_clears_only_its_own_text() {
        use windows::Win32::System::DataExchange::{IsClipboardFormatAvailable, RegisterClipboardFormatW};
        if std::env::var_os("CI").is_none() {
            eprintln!("übersprungen ohne CI: echte Zwischenablage");
            return;
        }
        let key = "erfundener Wert zum Kopieren";
        clipboard_set_secret(key).unwrap();
        for name in crate::backup::WIN_PROTECT_FORMATS {
            // SAFETY: nur Abfragen; nullterminierter Name.
            let present = unsafe { IsClipboardFormatAvailable(RegisterClipboardFormatW(&HSTRING::from(name))) }.is_ok();
            assert!(present, "{name} fehlt");
        }
        clipboard_clear_if("etwas anderes").unwrap();
        assert_eq!(read_text().as_deref(), Some(key), "fremder Vergleichswert leert nicht");
        clipboard_clear_if(key).unwrap();
        assert_eq!(read_text(), None);
    }

    fn read_text() -> Option<String> {
        use windows::Win32::System::DataExchange::GetClipboardData;
        use windows::Win32::System::Memory::{GlobalLock, GlobalSize, GlobalUnlock};
        use windows::Win32::System::Ole::CF_UNICODETEXT;
        let owner = OwnerWindow::new().unwrap();
        let _open = OpenClipboard::open(&owner).unwrap();
        // SAFETY: geöffnete Zwischenablage, Lesen wie in `clipboard_clear_if`.
        unsafe {
            let h = GetClipboardData(u32::from(CF_UNICODETEXT.0)).ok()?;
            let p = GlobalLock(HGLOBAL(h.0)) as *const u16;
            let units: Vec<u16> =
                std::slice::from_raw_parts(p, GlobalSize(HGLOBAL(h.0)) / 2).iter().take_while(|u| **u != 0).copied().collect();
            let _ = GlobalUnlock(HGLOBAL(h.0));
            String::from_utf16(&units).ok()
        }
    }

    /// Lesende Abfragen liefern auf jedem Windows etwas Plausibles; Werte bleiben privat (nur Form geprüft).
    #[test]
    fn reads_the_real_system() {
        let s = system().expect("WMI antwortet");
        assert!(s.build >= 10_000 && s.ram > 0 && !s.caption.is_empty(), "build {} ram {}", s.build, s.ram);
        let lang = ui_language().expect("Sprache");
        assert!(lang.len() >= 2 && lang.chars().take(2).all(|c| c.is_ascii_lowercase()), "Form der Sprache");
        assert!(default_route().is_some(), "aktiver Adapter mit IPv4-Router");
        let _ = user_fullname();
    }
}
