#Requires -Version 7.6
# cron_toggle_lint.ps1 -- Cron-Toggle-UX-Paritaet-Lint (hartes Gate).
# Erzwingt das Cron-Modell strukturell. Zwei Muster, unterschieden durch den Default-Wert des cron_enable-Flags im Manifest:
#   * Opt-in (value=false): startet AUS; Setup = aktivieren per Knopf (callback_data cron_on:<key>, am Publish-/
#     Onboarding-Angebot), Laufzeit = abschalten per Knopf (cron_off:<key>, an der Nudge-/Lern-Karte), Re-Aktivieren
#     per /reminders, also kein cron_on am Laufzeit-Nudge.
#   * Always-on (value=true): startet AN. Registrierte Haushalts-Erinnerungen (cron_labels.list) sind an ihrer Karte
#     abschaltbar und per /reminders schaltbar (c); Plumbing, Pflicht (cron_labels.mandatory) und Person-Notschalter
#     (cron_labels.person, je Person rem:on|off) tragen keinen cron_on/cron_off-Knopf (nur Konsole bzw. rem:).
# Zusaetzlich (g) Person-Reminder, (h) Default-Zeitplan im Erinnerungs-Fenster, (i) jeder Telegram-sendende Cron ist
# registriert, (j) jede registrierte Erinnerung hat ihre Menue-Bezeichnung, (k) Tagesbudget, (l) Einteilung jeder Nachricht und wo sie als offen steht (Details an den Bloecken);
# dazu: jeder cron_enable-Key einmal deklariert mit Default true|false, Pflicht-Erinnerungen (cron_labels.mandatory) haben
# einen cron_enable-Key, stehen in keiner anderen Ebene und tragen keinen Knopf.
# Geprueft wird die Toggle-Oberflaeche (die gebauten Inline-Keyboard-Buttons), nicht der Cron-Node. Quelle der Keys und
# Defaults = die Manifest-`.config.cron_enable`-Bloecke (wie contract_lint F9); Quelle der Buttons = die getrackten
# gebauten Workflow-JSONs (kein dist/) und cron_on:/cron_off:-Literale in Nicht-Kommentar-Zeilen von provisioning/lib/*.sh
# (Knoepfe, die der Host-Teil selbst sendet, z. B. die Kopie der Sicherung). Fuer Pakete im Dienst kern (Manifest "runtime": "kern")
# sind es Texte und Zeitplaene in packages/<pkg>/kern/**/*.ts, bei core dazu im Rahmen provisioning/kern/src. Fail-closed:
#   (a) jeder Opt-in-Key hat einen erreichbaren cron_off:<key> (der Abschaltknopf);
#   (b) jeder Opt-in-Key hat einen erreichbaren cron_on:<key> (die Setup-Aktivierung; alle Opt-in-Crons starten AUS);
#       Ausnahme drift_check und plan_review, solange das Core-Manifest callback_handlers.watch fuehrt (watch:on);
#   (c) Always-on: Haushalts-Erinnerung -> cron_off:<key> oder Fusszeile core.reminders.card_footer an der Karte;
#       sonst kein cron_on/cron_off-Knopf;
#   (d) kein Dangling: jede cron_on:/cron_off:-callback_data verweist auf einen deklarierten cron_enable-Key, und
#       keine cron-callback_data ist ein dynamischer/unparsbarer Ausdruck (entzoege sich dem statischen Gate);
#   (f) cron_labels<->cron_enable-Paritaet: jeder Opt-in-Key steht in einer Manifest-cron_labels.list
#       (= die Registry-Membership, die die fn als Togglability liest); jede list-Zeile (auch Always-on) hat einen
#       cron_enable-Key und ihre vier Katalog-Texte, kein Key steht in zwei Paketen.
# Aufruf: .\scripts\cron_toggle_lint.ps1 [-Verbose] [-ExtraWorkflowDir <Ordner>] [-ExtraHostDir <Ordner>] [-ExtraManifestDir <Ordner>] [-ExtraKernDir <Paket-Ordner>]   (-Extra*Dir nur fuer
#         scripts/dev/cron_toggle_lint_test.ps1)
# Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Substrat.
param([switch]$Verbose, [string]$ExtraWorkflowDir, [string]$ExtraHostDir, [string]$ExtraManifestDir, [string]$ExtraKernDir)   # -Extra*Dir: nur fuer den Fehlfall-Test scripts/dev/cron_toggle_lint_test.ps1
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

# --- (1) Deklarierte cron_enable-Keys + Default-Wert aus den Manifest-Bloecken (wie contract_lint F9) ---
$declared = @{}   # key -> @{ pkg; default ('false'|'true') }; Keys global eindeutig (core.config UNIQUE(category,key))
foreach ($mf in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json'))) {
    $mjson = [System.IO.File]::ReadAllText($mf.FullName, $u8) | ConvertFrom-Json
    if (-not $mjson.config -or -not ($mjson.config.PSObject.Properties.Name -contains 'cron_enable')) { continue }
    foreach ($k in $mjson.config.cron_enable.PSObject.Properties) {
        if ($k.Name -eq '_comment') { continue }
        if ($declared.ContainsKey($k.Name)) { Fail "cron_enable-Key '$($k.Name)' doppelt deklariert ($($declared[$k.Name].pkg) + $($mjson.name))"; continue }
        $val = [string]$k.Value.value
        if ($val -ne 'true' -and $val -ne 'false') { Fail "cron_enable-Key '$($k.Name)' ($($mjson.name)) hat einen Nicht-Boolean-Default '$val' (erwartet 'true'|'false')"; continue }
        $declared[$k.Name] = @{ pkg = [string]$mjson.name; default = $val }
    }
}
if ($declared.Count -eq 0) { Fail 'kein cron_enable-Key in irgendeinem Manifest gefunden (Lese-/Schema-Drift?)' }
$chatKeys    = @($declared.Keys | Where-Object { $declared[$_].default -eq 'false' })   # Opt-in -> Chat-Toggle
$consoleKeys = @($declared.Keys | Where-Object { $declared[$_].default -eq 'true' })    # always-on -> Konsole
# Die Erinnerungs-Registry (cron_labels) kennt drei Ebenen: list = Haushalts-Erinnerung (der Owner
# schaltet sie in /reminders oder per Knopf an der Karte, egal ob Default an oder aus), person = je Person (rem:),
# mandatory = Pflicht-Erinnerung (nur Anzeige). Always-on ohne Registry-Eintrag = Plumbing (nur Konsole, kein Knopf).
$regList = @{}; $regPerson = @{}; $regMand = @{}
foreach ($mf in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json'))) {
    $mj = [System.IO.File]::ReadAllText($mf.FullName, $u8) | ConvertFrom-Json
    if (-not $mj.cron_labels) { continue }
    foreach ($k in @($mj.cron_labels.list)) { if ($k) { $regList[[string]$k] = [string]$mj.name } }
    foreach ($k in @($mj.cron_labels.mandatory)) { if ($k) { $regMand[[string]$k] = [string]$mj.name } }
    if ($mj.cron_labels.person) { foreach ($p in $mj.cron_labels.person.PSObject.Properties) { if ($p.Name -ne '_comment') { $regPerson[$p.Name] = [string]$mj.name } } }
}

# --- (2) Toggle-Buttons aus den gebauten Workflow-JSONs (Inline-Keyboard-callback_data) ---
# Nur getrackte workflows/-Verzeichnisse, kein rekursiver Glob (.local/backups/** haette alte JSONs).
# Nur echte Buttons (parameters.inlineKeyboard...callback_data), kein Roh-Text-Scan (Sticky-Notes nennen die
# callback_data dokumentarisch und waeren falsche Treffer).
$wfDirs = @()
foreach ($p in (Get-ChildItem -Path (Join-Path $RepoRoot 'packages') -Directory -ErrorAction SilentlyContinue)) {
    $w = Join-Path $p.FullName 'workflows'; if (Test-Path $w) { $wfDirs += $w }
}
$onKeys  = @{}   # key -> Workflow (cron_on-Emitter)
$offKeys = @{}   # key -> Workflow (cron_off-Emitter)
$cronRx  = [regex]'^cron_(on|off):([a-z][a-z0-9_]*)$'
foreach ($file in (Get-ChildItem $wfDirs -Filter '*.json')) {
    $wf = [System.IO.File]::ReadAllText($file.FullName, $u8) | ConvertFrom-Json
    $wfName = [string]$wf.name
    foreach ($n in $wf.nodes) {
        $ik = $n.parameters.inlineKeyboard
        if (-not $ik -or -not $ik.rows) { continue }
        foreach ($r in @($ik.rows)) {
            foreach ($b in @($r.row.buttons)) {
                $cd = [string]$b.additionalFields.callback_data
                if ([string]::IsNullOrEmpty($cd)) { continue }
                if ($cd -notlike 'cron_on:*' -and $cd -notlike 'cron_off:*') { continue }
                $m = $cronRx.Match($cd)
                if (-not $m.Success) {
                    Fail "${wfName} / Node '$($n.name)': cron-callback_data '$cd' ist kein sauberes Literal cron_on:<key>/cron_off:<key> (dynamisch/unparsbar -> entzieht sich dem Gate)"
                    continue
                }
                $verb = $m.Groups[1].Value; $key = $m.Groups[2].Value
                if ($verb -eq 'on')  { $onKeys[$key]  = $wfName }
                else                 { $offKeys[$key] = $wfName }
            }
        }
    }
}
# Knoepfe, die der Host-Teil selbst sendet (Kopie der Sicherung im Owner-Chat, provisioning/lib/backup_cli.sh): ein
# cron_on:/cron_off:-Literal ausserhalb einer Kommentarzeile zaehlt wie ein Knopf im Graph, gilt also fuer (a)-(d).
$hostDirs = @(Join-Path $RepoRoot 'provisioning\lib'); if ($ExtraHostDir) { $hostDirs += $ExtraHostDir }
$hostRx = [regex]'cron_(on|off):([a-z][a-z0-9_]*)'
foreach ($file in (Get-ChildItem $hostDirs -Filter '*.sh')) {
    foreach ($line in [System.IO.File]::ReadAllLines($file.FullName, $u8)) {
        if ($line -match '^\s*#') { continue }
        if ($line -match 'cron_(on|off):\$') { Fail "$($file.Name): cron-callback_data aus einer Variable ('$($line.Trim())') entzieht sich dem Gate -- als Literal schreiben"; continue }
        foreach ($m in $hostRx.Matches($line)) {
            if ($m.Groups[1].Value -eq 'on') { $onKeys[$m.Groups[2].Value] = "host:$($file.Name)" }
            else                             { $offKeys[$m.Groups[2].Value] = "host:$($file.Name)" }
        }
    }
}

# Knoepfe, die eine DB-fn fertig baut (Morgen-Nachricht): ein ausgeschriebener Text cron_on:/cron_off:/rem:off:<key> ausserhalb einer
# Kommentarzeile in packages/*/db/migrations/R__*.sql zaehlt wie ein Knopf im Graph, gilt also fuer (a)-(d) und (g).
$sqlRemOff = @{}
foreach ($file in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\db\migrations\R__*.sql'))) {
    $sql = [System.IO.File]::ReadAllText($file.FullName, $u8) -replace '(?m)^\s*--.*$', ''
    foreach ($m in [regex]::Matches($sql, "'(cron_on|cron_off|rem:off):([a-z][a-z0-9_]*)'")) {
        $k = $m.Groups[2].Value
        switch ($m.Groups[1].Value) { 'cron_on' { $onKeys[$k] = $file.Name } 'cron_off' { $offKeys[$k] = $file.Name } default { $sqlRemOff[$k] = $file.Name } }
    }
}

# Dienst kern: Ein Text cron_on:/cron_off:/rem:on:/rem:off:<key> zaehlt wie ein Knopf im Graph. $kernCrons = Zeitplaene mit allem, was sie
# ueber relative import-Zeilen erreichen (Text), denn gesendet wird auch aus Hilfsdateien.
. (Join-Path $PSScriptRoot 'lib\config_reads.ps1')
$kernDirs = @(Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | ForEach-Object { $_.FullName }); if ($ExtraKernDir) { $kernDirs += $ExtraKernDir }
$kernCrons = @(); $seen = @{}
# Dienst-Datei, die ungefragt sendet -> Zahl der Stellen, dann ihre Nachrichten (Regel l). Einen Zeitplan nennt sein scheduleKey; telegram.ts ist der
# Sender selbst. Die Zahl haelt an, wenn eine Stelle dazukommt: Ihre Nachricht braucht einen Schluessel, eine dringende das Ja des Owners.
$kernSenders = @{
    'provisioning/kern/src/agent.ts' = @(1, 'pairing_answer'); 'provisioning/kern/src/main.ts' = @(1, 'error_alert'); 'provisioning/kern/src/park.ts' = @(1, 'approval_request')
    'provisioning/kern/src/ingress/pairing.ts' = @(2, 'pairing_request', 'unknown_sender'); 'provisioning/kern/src/ingress/pause.ts' = @(1, 'llm_pause')
    'provisioning/kern/src/ingress/callbacks/fixed.ts' = @(4, 'pairing_answer'); 'provisioning/kern/src/ingress/menus/language.ts' = @(1, 'pairing_answer')
    'provisioning/kern/src/ingress/menus/rollout.ts' = @(1, 'plan_rollout'); 'packages/core/kern/lib/llm_probe.ts' = @(1, 'llm_pause')
}
# Was nicht an den Chat des Ausloesers geht und kein unasked traegt -> Zahl der Stellen, Grund.
$kernLate = 'Antwort auf eine eigene Nachricht, die ein Neustart oder Abbruch aufhielt'
$kernPlain = @{
    'provisioning/kern/src/uncollected.ts' = @(1, $kernLate); 'provisioning/kern/src/main.ts' = @(1, $kernLate); 'provisioning/kern/src/park.ts' = @(1, $kernLate)
    'provisioning/kern/src/error_notify.ts' = @(2, 'main.ts gibt nur den Sender aus unaskedOnly'); 'packages/core/kern/tools/set_context_facts.ts' = @(1, 'agent.ts gibt jedem Werkzeug den Sender aus answersOnly')
}
$kernOwnChat = '(^|\.)(chatId|uid)$|^(String\()?p\.chat_id\)?$|\.claim\.member_chat_id$'
$kernSendRx = '\btg\.send[A-Z]\w*\(|\bctx\.(sendReady|duePrompt|rolloutNext)\('
foreach ($dir in $kernDirs) {
    foreach ($src in (Get-KernSources $dir)) {
        $isSender = $src.Rel -ceq 'provisioning/kern/src/telegram.ts'
        $unasked = if ($isSender) { 0 } else { [regex]::Matches($src.Text, '\bunasked: true\b|\b(unaskedOnly|answersOnly)\(').Count }
        if ($unasked -and -not $kernSenders.ContainsKey($src.Rel)) { Fail "$($src.Rel) sendet ungefragt, aber `$kernSenders nennt die Nachricht nicht -> Datei mit ihrem Schluessel aus messages eintragen" }
        elseif (-not $unasked -and $kernSenders.ContainsKey($src.Rel)) { Fail "$($src.Rel) sendet nichts ungefragt, steht aber in `$kernSenders -> Eintrag entfernen" }
        elseif ($unasked -and $kernSenders[$src.Rel][0] -ne $unasked) { Fail "$($src.Rel) sendet an $unasked Stellen ungefragt, `$kernSenders nennt $($kernSenders[$src.Rel][0]) -> je Nachricht ein Schluessel aus messages, dann die Zahl anpassen" }
        if ($unasked) { foreach ($k in @($kernSenders[$src.Rel] | Select-Object -Skip 1)) { $seen[$k] = $true } }
        # Zeitplaene bekommen nur den Sender aus unaskedOnly (cronContext in main.ts).
        if (-not $isSender -and $src.Rel -cnotlike '*/kern/crons/*') {
            $mask = Get-TsMask $src.Text
            $plain = @(foreach ($m in [regex]::Matches($mask, '\btg\.send[A-Z]\w*\(')) {
                $open = $m.Index + $m.Length - 1
                $to = Get-Span $src.Text (Get-ArgSpans $mask $open)[0]
                if ($to -cnotmatch $kernOwnChat -and $mask.Substring($open, (Find-Close $mask $open) - $open) -cnotmatch '\bunasked: true\b') { $to }
            })
            $may = if ($kernPlain.ContainsKey($src.Rel)) { $kernPlain[$src.Rel][0] } else { 0 }
            if ($plain.Count -ne $may) { Fail "$($src.Rel) sendet $($plain.Count)-mal ohne unasked an einen Chat, der nicht der des Ausloesers ist ($($plain -join ', ')); `$kernPlain nennt $may -> unasked: true und Schluessel in `$kernSenders, oder Grund in `$kernPlain" }
        }
        if ($src.Text -match '(cron_|rem:)(on|off):') {
            foreach ($l in (Get-TsLiterals $src.Text)) {
                if ($l.Text -notmatch '^(cron_|rem:)(on|off):') { continue }
                if ($l.Text -cmatch ':$' -and $src.Text.Substring(0, $l.Start) -match '\.startsWith\($') { continue }   # Vergleich, kein Knopf
                if ($l.Text -cnotmatch '^(cron_on|cron_off|rem:on|rem:off):([a-z][a-z0-9_]*)$') { Fail "$($src.Rel): Knopf '$($l.Text)' ist kein sauberes Literal (cron_on|cron_off|rem:on|rem:off):<key> (berechnet -> entzieht sich dem Gate)"; continue }
                $k = $Matches[2]
                switch ($Matches[1]) { 'cron_on' { $onKeys[$k] = $src.Rel } 'cron_off' { $offKeys[$k] = $src.Rel } 'rem:off' { $sqlRemOff[$k] = $src.Rel } }
                if ($Matches[1] -like 'rem:*' -and -not $regPerson.ContainsKey($k)) { Fail "$($src.Rel): rem-Knopf auf '$k', aber kein Manifest fuehrt den Key in cron_labels.person" }
            }
        }
        $sm = [regex]::Match($src.Text, "\bscheduleKey:\s*'([a-z0-9_]+)'")
        if (-not $sm.Success) { continue }
        $reach = [ordered]@{}; $todo = [System.Collections.Generic.Queue[string]]::new(); $todo.Enqueue($src.Path)
        while ($todo.Count) {
            $f = [System.IO.Path]::GetFullPath($todo.Dequeue())
            if ($reach.Contains($f) -or $f -notmatch '[\\/]packages[\\/]|[\\/]kern[\\/](crons|lib)[\\/]' -or -not (Test-Path $f)) { continue }
            $reach[$f] = Remove-TsComment ([System.IO.File]::ReadAllText($f, $u8))
            foreach ($m in [regex]::Matches($reach[$f], "\bfrom\s+'(\.[^']+)'")) { $todo.Enqueue((Join-Path (Split-Path $f) $m.Groups[1].Value)) }
        }
        # Sendende Hilfsdateien mit eigenem Eintrag in $kernSenders nennen ihre Nachricht selbst.
        $plain = @($reach.Keys | Where-Object { $reach[$_] -cmatch $kernSendRx -and -not $kernSenders.ContainsKey(($_.Replace('\', '/') -replace '^.*/(?=packages/[^/]+/kern/)', '')) })
        $kernCrons += @{ key = $sm.Groups[1].Value; rel = $src.Rel; own = $src.Text; all = (@($reach.Values) -join "`n"); sends = $plain.Count -gt 0 }
    }
}

# Eine Erinnerung, die in der Morgen-Nachricht steht (R__-Datei mit fn_morning_reserve und fn_reminder_allowed('<key>')), braucht keinen eigenen
# Knopf: die Nachricht traegt unten den Weg zum Abschalten (core.morning.footer). Fehlt die Zeile dort, gilt das fuer keine.
$morningKeys = @{}
$footerFns = @('R__fn_morning_message.sql', 'R__fn_morning_claim.sql' | ForEach-Object { [System.IO.File]::ReadAllText((Join-Path $RepoRoot "packages\core\db\migrations\$_"), $u8) -replace '(?m)^\s*--.*$', '' })
if (@($footerFns | Where-Object { -not $_.Contains("'core.morning.footer'") }).Count -gt 0) {
    Fail "Morgen-Nachricht ohne Abschalt-Zeile: core.morning.footer fehlt in core.fn_morning_message oder core.fn_morning_claim"
} else {
    foreach ($file in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\db\migrations\R__*.sql'))) {
        $sql = [System.IO.File]::ReadAllText($file.FullName, $u8) -replace '(?m)^\s*--.*$', ''
        if (-not $sql.Contains('fn_morning_reserve(')) { continue }
        foreach ($m in [regex]::Matches($sql, "fn_reminder_allowed\('([a-z][a-z0-9_]*)'")) { $morningKeys[$m.Groups[1].Value] = $file.Name }
    }
}

# --- (a) jeder Opt-in-Key hat einen cron_off-Knopf ---
foreach ($key in ($chatKeys | Sort-Object)) {
    if (-not $offKeys.ContainsKey($key) -and -not $morningKeys.ContainsKey($key)) {
        Fail "Opt-in-Cron '$key' ($($declared[$key].pkg), Default AUS) hat KEINEN erreichbaren cron_off:$key-Knopf im gebauten Graph (Cron ohne Abschaltknopf)"
    }
}
$watchHandler = $null -ne (([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\packages\core\manifest.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json).callback_handlers.watch)
# --- (b) jeder Opt-in-Key hat einen cron_on-Knopf (Setup-Aktivierung) ---
foreach ($key in ($chatKeys | Sort-Object)) {
    # watch:on aktiviert drift_check und plan_review; das Manifest fuehrt dafuer callback_handlers.watch.
    if ($key -in @('drift_check', 'plan_review') -and $watchHandler) { continue }
    if (-not $onKeys.ContainsKey($key)) {
        Fail "Opt-in-Cron '$key' ($($declared[$key].pkg), Default AUS) hat KEINEN erreichbaren cron_on:$key-Knopf im gebauten Graph (keine Setup-Aktivierung; Opt-in-Crons starten AUS, brauchen also einen Aktivieren-Knopf)"
    }
}
# --- (c) Always-on: als Haushalts-Erinnerung registriert (cron_labels.list) -> an der Karte abschaltbar (cron_off:<key>
# oder der Fusszeilen-Hinweis core.reminders.card_footer bei Bestaetigungs-Karten); sonst (Plumbing, Pflicht, Person-
# Notschalter) kein cron_on/cron_off-Knopf (nur Konsole bzw. rem:).
$footerWf = @{}
foreach ($file in (Get-ChildItem $wfDirs -Filter '*.json')) {
    if ([System.IO.File]::ReadAllText($file.FullName, $u8).Contains('core.reminders.card_footer')) {
        $footerWf[([System.IO.File]::ReadAllText($file.FullName, $u8) | ConvertFrom-Json).name] = $true
    }
}
foreach ($key in ($consoleKeys | Sort-Object)) {
    if ($regList.ContainsKey($key)) {
        $wfOfKey = @(Get-ChildItem $wfDirs -Filter '*.json' | Where-Object { [System.IO.File]::ReadAllText($_.FullName, $u8).Contains("__CFG_SCHEDULE_$($key.ToUpper())__") })
        $hasFooter = @($wfOfKey | Where-Object { $footerWf.ContainsKey(([System.IO.File]::ReadAllText($_.FullName, $u8) | ConvertFrom-Json).name) }).Count -gt 0 -or @($kernCrons | Where-Object { $_.key -eq $key -and $_.own.Contains('core.reminders.card_footer') }).Count -gt 0
        if (-not $offKeys.ContainsKey($key) -and -not $hasFooter -and -not $morningKeys.ContainsKey($key)) {
            Fail "Haushalts-Erinnerung '$key' ($($regList[$key])) laesst sich an ihrer Karte nicht abschalten: weder cron_off:$key-Knopf noch Fusszeile core.reminders.card_footer im Cron-Workflow (RFC-8058-Prinzip: Abmelden an der Nachricht selbst)"
        }
        continue
    }
    if ($onKeys.ContainsKey($key))  { Fail "Always-on-Cron '$key' ($($declared[$key].pkg), Default AN, keine Haushalts-Erinnerung) hat einen cron_on:$key-Knopf ($($onKeys[$key])) -- nur Konsole; soll er schaltbar sein, in cron_labels.list aufnehmen." }
    if ($offKeys.ContainsKey($key)) { Fail "Always-on-Cron '$key' ($($declared[$key].pkg), Default AN, keine Haushalts-Erinnerung) hat einen cron_off:$key-Knopf ($($offKeys[$key])) -- nur Konsole; soll er schaltbar sein, in cron_labels.list aufnehmen." }
}
# --- (d) kein Dangling: jede gefundene cron-callback_data verweist auf einen deklarierten Key ---
foreach ($key in (@($onKeys.Keys) + @($offKeys.Keys) | Sort-Object -Unique)) {
    if (-not $declared.ContainsKey($key)) {
        $where = if ($onKeys.ContainsKey($key)) { $onKeys[$key] } else { $offKeys[$key] }
        Fail "Dangling: cron-Toggle auf '$key' ($where), aber kein Manifest deklariert .config.cron_enable.$key (umbenannter/entfernter Key?)"
    }
}

# --- (f) cron_labels<->cron_enable-Paritaet: die core.cron_labels-Registry ist die
# Togglability-Quelle von core.fn_set_cron_enable (Mitgliedschaft = schaltbar). Jeder Opt-in-Key braucht einen
# Manifest-cron_labels-Block (sonst lehnt die fn den Chat-Toggle ab); ein Always-on-Key darf einen haben (Haushalts-
# Erinnerung, siehe (c)). Die zwei Texte je Key stehen im Textkatalog
# des Pakets (<pkg>.cron.<key>.on_message|off_message, die Zeile unter der Nachricht nach dem Tipp) und muessen in de.json
# existieren (locale_lint haelt die anderen Sprachen paritaetisch). Quelle = die Manifest-cron_labels.list.
$labelKeys = @{}   # key -> @{ pkg; complete }
foreach ($mf in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json'))) {
    $mjson = [System.IO.File]::ReadAllText($mf.FullName, $u8) | ConvertFrom-Json
    if (-not $mjson.cron_labels) { continue }
    $pkg = [string]$mjson.name
    $deF = Join-Path $mf.DirectoryName 'locales\de.json'
    $de  = if (Test-Path $deF) { [System.IO.File]::ReadAllText($deF, $u8) | ConvertFrom-Json } else { [pscustomobject]@{} }
    foreach ($key in @($mjson.cron_labels.list)) {
        $key = [string]$key
        if ([string]::IsNullOrEmpty($key)) { continue }
        $complete = $true
        foreach ($s in 'on_message', 'off_message') { if (-not $de."$pkg.cron.$key.$s") { $complete = $false } }
        if ($labelKeys.ContainsKey($key)) { Fail "cron_labels-Key '$key' doppelt deklariert ($($labelKeys[$key].pkg) + $pkg)"; continue }
        $labelKeys[$key] = @{ pkg = $pkg; complete = $complete }
    }
}
foreach ($key in ($chatKeys | Sort-Object)) {
    if (-not $labelKeys.ContainsKey($key)) {
        Fail "Opt-in-Cron '$key' ($($declared[$key].pkg)) steht in KEINER Manifest-cron_labels.list -- core.fn_set_cron_enable (Registry-Membership = Togglability) lehnt den Chat-Toggle ab"
    } elseif (-not $labelKeys[$key].complete) {
        Fail "Opt-in-Cron '$key' ($($labelKeys[$key].pkg)): Katalog-Texte unvollstaendig (<pkg>.cron.$key.on_message/off_message muessen in locales/de.json stehen)"
    }
}
foreach ($key in ($labelKeys.Keys | Sort-Object)) {
    if (-not $declared.ContainsKey($key)) {
        Fail "cron_labels-Eintrag '$key' ($($labelKeys[$key].pkg)) hat keinen .config.cron_enable.$key -- tote Label-Zeile (umbenannter/entfernter Cron?)"
    } elseif (-not $labelKeys[$key].complete) {
        Fail "Haushalts-Erinnerung '$key' ($($labelKeys[$key].pkg)): Katalog-Texte unvollstaendig (<pkg>.cron.$key.on_message/off_message muessen in locales/de.json stehen)"
    }
}
# Pflicht-Erinnerungen (mandatory): cron_enable existiert, gehoeren in keine andere Ebene, tragen keinen Knopf.
foreach ($key in ($regMand.Keys | Sort-Object)) {
    if (-not $declared.ContainsKey($key)) { Fail "Pflicht-Erinnerung '$key' ($($regMand[$key])) hat keinen .config.cron_enable.$key" }
    if ($regList.ContainsKey($key) -or $regPerson.ContainsKey($key)) { Fail "Pflicht-Erinnerung '$key' ($($regMand[$key])) steht zusaetzlich in cron_labels.list/.person -- genau eine Ebene" }
    if ($onKeys.ContainsKey($key) -or $offKeys.ContainsKey($key)) { Fail "Pflicht-Erinnerung '$key' ($($regMand[$key])) traegt einen cron_on/cron_off-Knopf -- Pflicht heisst nicht schaltbar" }
}

# --- (g) Person-Reminder (Manifest cron_labels.person): jede Person schaltet ihre Zustellung
# per rem:on|off:<key> (agent.reminder_prefs); der cron_enable.<key> ist nur der Konsolen-Notschalter fuer alle,
# er muss existieren und always-on sein (Default 'true'), sonst kaeme der Reminder nie an; die Texte
# <pkg>.cron.<key>.on_message|off_message muessen in locales/de.json stehen (core.fn_handle_reminder_cb zeigt sie als Zeile nach dem Tipp);
# kein Key darf zugleich in list (Haushalt) und person stehen; jeder Person-Key hat einen rem:off:<key>-Knopf.
# --- (h) Erinnerungs-Fenster: der Default-Zeitplan jedes Reminder-Crons (cron_labels.list
# + .person, sofern das Manifest einen config.schedule.<key> traegt) liegt in [general.reminders_from, reminders_until)
# des Core-Manifests (volle Stunden). Per Konsole ist die Zeit frei setzbar.
$remOffKeys = $sqlRemOff
foreach ($dir in $wfDirs) {
    foreach ($wf in (Get-ChildItem -Path $dir -Filter '*.json' -File)) {
        $raw = [System.IO.File]::ReadAllText($wf.FullName, $u8)
        foreach ($m in [regex]::Matches($raw, '"callback_data"\s*:\s*"rem:off:([a-z][a-z0-9_]*)"')) { $remOffKeys[$m.Groups[1].Value] = $wf.Name }
    }
}
$coreMf = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\manifest.json'), $u8) | ConvertFrom-Json
$winFrom  = [int]$coreMf.config.general.reminders_from.value
$winUntil = [int]$coreMf.config.general.reminders_until.value
foreach ($mf in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json'))) {
    $mjson = [System.IO.File]::ReadAllText($mf.FullName, $u8) | ConvertFrom-Json
    if (-not $mjson.cron_labels) { continue }
    $pkg = [string]$mjson.name
    $deF = Join-Path $mf.DirectoryName 'locales\de.json'
    $de  = if (Test-Path $deF) { [System.IO.File]::ReadAllText($deF, $u8) | ConvertFrom-Json } else { [pscustomobject]@{} }
    $personKeys = @()
    if ($mjson.cron_labels.person) { $personKeys = @($mjson.cron_labels.person.PSObject.Properties.Name | Where-Object { $_ -ne '_comment' }) }
    foreach ($key in $personKeys) {
        if (@($mjson.cron_labels.list) -contains $key) { Fail "Reminder '$key' ($pkg) steht in cron_labels.list UND .person -- genau eine Schalt-Ebene" }
        if (-not $declared.ContainsKey($key)) { Fail "Person-Reminder '$key' ($pkg) hat keinen .config.cron_enable.$key (Konsolen-Notschalter fehlt)" }
        elseif ($declared[$key].default -ne 'true') { Fail "Person-Reminder '$key' ($pkg): cron_enable-Default muss 'true' sein (Notschalter; jede Person schaltet selbst) -- sonst kommt er nie an" }
        foreach ($s in 'on_message', 'off_message') { if (-not $de."$pkg.cron.$key.$s") { Fail "Person-Reminder '$key' ($pkg): Katalog-Text $pkg.cron.$key.$s fehlt in locales/de.json" } }
        if (-not $remOffKeys.ContainsKey($key) -and -not $morningKeys.ContainsKey($key)) { Fail "Person-Reminder '$key' ($pkg): kein Abmelde-Knopf rem:off:$key in einem gebauten Workflow oder einer DB-fn (jede Karte muss sich abschalten lassen)" }
    }
    foreach ($key in (@($mjson.cron_labels.list) + $personKeys + @($mjson.cron_labels.mandatory))) {
        $key = [string]$key
        if (-not $key -or -not $mjson.config.schedule -or -not ($mjson.config.schedule.PSObject.Properties.Name -contains $key)) { continue }
        $expr = [string]$mjson.config.schedule.$key.value
        $hourField = ($expr -split '\s+')[1]
        foreach ($h in ($hourField -split '[,-]')) {
            if ($h -notmatch '^\d+$' -or [int]$h -lt $winFrom -or [int]$h -ge $winUntil) {
                Fail "Reminder '$key' ($pkg): Default-Zeitplan '$expr' liegt ausserhalb des Erinnerungs-Fensters $winFrom-$winUntil Uhr (general.reminders_from/until)"
            }
        }
    }
}

# --- (i) Jeder Cron, der Telegram-Nachrichten schickt, ist eine registrierte Erinnerung (cron_labels
# list/person/mandatory), erscheint also in /reminders und folgt dem Fenster. Ausnahmen: monitor_triggers, der
# Herzschlag der vom Nutzer selbst bestellten Waechter (geschaltet je Trigger ueber den Monitor-Agenten, Wert-Waechter
# melden bewusst sofort), und heartbeat_watch, der Betriebs-Waechter (nur an den Owner, nicht abschaltbar im Chat; das
# Fenster prueft core.fn_heartbeat_claim, der Zeitplan laeuft rund um die Uhr). Plumbing-Crons ohne Telegram-Send
# brauchen keinen Eintrag.
. (Join-Path $PSScriptRoot 'lib\lint_allowlist.ps1')   # Ausnahmelisten aus scripts/build/<lint>_allowlist.json
$exemptSchedule = Get-LintAllowNames 'cron_toggle_lint' 'exemptSchedule'
# (j) jede registrierte Erinnerung hat ihre Menue-Bezeichnung <pkg>.cron.<key>.label in locales/de.json (sonst
# zeigt das /reminders-Menue den rohen Key; locale_lint haelt die anderen Sprachen paritaetisch).
foreach ($pair in @($regList.GetEnumerator()) + @($regPerson.GetEnumerator()) + @($regMand.GetEnumerator())) {
    $deF = Join-Path $RepoRoot "packages\$($pair.Value)\locales\de.json"
    $de  = if (Test-Path $deF) { [System.IO.File]::ReadAllText($deF, $u8) | ConvertFrom-Json } else { [pscustomobject]@{} }
    if (-not $de."$($pair.Value).cron.$($pair.Key).label") { Fail "Erinnerung '$($pair.Key)' ($($pair.Value)): Menue-Bezeichnung $($pair.Value).cron.$($pair.Key).label fehlt in locales/de.json (/reminders)" }
}
foreach ($file in (Get-ChildItem $wfDirs -Filter '*.json')) {
    $raw = [System.IO.File]::ReadAllText($file.FullName, $u8)
    $sm = [regex]::Match($raw, '__CFG_SCHEDULE_([A-Z0-9_]+)__')
    if (-not $sm.Success) { continue }
    $wf = $raw | ConvertFrom-Json
    $sends = @($wf.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.telegram' -and [string]$_.parameters.resource -ne 'callback' -and [string]$_.parameters.operation -ne 'sendMessageDraft' })
    if ($sends.Count -eq 0) { continue }
    $key = $sm.Groups[1].Value.ToLower()
    if ($exemptSchedule -contains $key) { continue }
    if (-not ($regList.ContainsKey($key) -or $regPerson.ContainsKey($key) -or $regMand.ContainsKey($key))) {
        Fail "Cron '$($wf.name)' schickt Telegram-Nachrichten, aber '$key' ist keine registrierte Erinnerung (cron_labels.list/.person/.mandatory) -- er fehlte in /reminders und im Erinnerungs-Fenster"
    }
}

foreach ($c in $kernCrons) {
    $key = $c.key
    if ($c.own -cnotmatch $kernSendRx -or $exemptSchedule -contains $key -or $key -eq 'morning') { continue }   # morning = die Morgen-Nachricht selbst
    if (-not ($regList.ContainsKey($key) -or $regPerson.ContainsKey($key) -or $regMand.ContainsKey($key))) {
        Fail "$($c.rel) schickt Telegram-Nachrichten, aber '$key' ist keine registrierte Erinnerung (cron_labels.list/.person/.mandatory) -- er fehlte in /reminders und im Erinnerungs-Fenster"
    }
}

# --- (k) Tagesbudget: jeder Cron, der ungefragt sendet (direkt oder ueber einen Sub mit Telegram-Knoten), nennt seinen
# Budget-Weg (Text, der im gebauten Workflow stehen muss) oder eine begruendete Ausnahme; ein Doppel-Eintrag ist ein Widerspruch.
$budgetWays = @{
    morning = 'fn_morning_claim'
    monitor_triggers = 'fn_monitor_evaluate'
    remind_account_short = 'fn_account_short_due'; remind_tax_objection = 'fn_tax_objection_claim'
}
$budgetExempt = Get-LintAllowMap 'cron_toggle_lint' 'budgetExempt'
$allFiles = @(Get-ChildItem $wfDirs -Filter '*.json')
if ($ExtraWorkflowDir) { $allFiles += @(Get-ChildItem $ExtraWorkflowDir -Filter '*.json') }
$subSends = @{}
foreach ($file in $allFiles) {
    $wfId = ($file.Name -split '-')[0]
    if ([System.IO.File]::ReadAllText($file.FullName, $u8).Contains('"n8n-nodes-base.telegram"')) { $subSends[$wfId] = $true }
}
foreach ($file in $allFiles) {
    $raw = [System.IO.File]::ReadAllText($file.FullName, $u8)
    $sm = [regex]::Match($raw, '__CFG_SCHEDULE_([A-Z0-9_]+)__')
    if (-not $sm.Success) { continue }
    $sends = $raw.Contains('"n8n-nodes-base.telegram"')
    if (-not $sends) {
        foreach ($m in [regex]::Matches($raw, '"value"\s*:\s*"([A-Za-z0-9]{16})"')) { if ($subSends.ContainsKey($m.Groups[1].Value)) { $sends = $true; break } }
    }
    if (-not $sends) { continue }
    $key = $sm.Groups[1].Value.ToLower()
    if ($budgetExempt.ContainsKey($key)) { continue }
    if (-not $budgetWays.ContainsKey($key)) { Fail "Cron-Schluessel '$key' ($($file.Name)) sendet Telegram-Nachrichten, hat aber weder Budget-Weg noch begruendete Ausnahme (Tabellen in Regel k)"; continue }
    if (-not $raw.Contains($budgetWays[$key])) { Fail "Cron-Schluessel '$key' ($($file.Name)): Budget-Weg '$($budgetWays[$key])' fehlt im gebauten Workflow" }
}
foreach ($c in $kernCrons) {
    $key = $c.key
    if ($c.all -cnotmatch $kernSendRx -or $budgetExempt.ContainsKey($key)) { continue }
    if (-not $budgetWays.ContainsKey($key)) { Fail "Cron-Schluessel '$key' ($($c.rel)) sendet Telegram-Nachrichten, hat aber weder Budget-Weg noch begruendete Ausnahme (Tabellen in Regel k)" }
    elseif (-not $c.all.Contains($budgetWays[$key])) { Fail "Cron-Schluessel '$key' ($($c.rel)): Budget-Weg '$($budgetWays[$key])' fehlt im Code" }
}
foreach ($key in @($budgetWays.Keys)) { if ($budgetExempt.ContainsKey($key)) { Fail "Cron-Schluessel '$key' steht in Budget-Weg UND Ausnahme" } }

# --- (l) Einteilung jeder Nachricht (docs/reference/ui.md Regel 23): jeder Sende-Knoten traegt notes 'message:<key>' (setzen die
# Sende-Helfer, Resolve-MessageMark). reply = Antwort: nur an den Chat des Ausloesers und nie in einem Workflow, den ein Zeitplan-
# oder Fehler-Ausloeser erreicht, auch ueber mehrere Ebenen. Sonst ein Schluessel aus einem Manifest-Block messages, und der Knoten
# kann stumm senden. Standard kommt nur mit der Morgen-Nachricht: kein anderer Zeitplan- oder Fehler-Ausloeser erreicht einen solchen
# Knoten (eine Frage, prompt_kind, nur ein Zeitplan mit dringender Nachricht). Beim gemeinsamen Sender
# core.sub_send_messages bestimmt der Aufrufer die Klasse: dort greift nur (k). Dringend (now, today) ist nur, was in der geschuetzten Liste urgentMessages steht. Freie Zusaetze des
# Sprachmodells sieht diese Pruefung nicht. Dazu messages_open (Regel 24): jede Nachricht nennt, wo sie steht, solange sie auf den Nutzer
# wartet: open:<art> (der Schluessel kommt in <pkg>.fn_open_items vor), app:<bildschirm> (app_screens) oder none: <Grund>.
$msgClass = @{}; $kindsOf = @{}
$mfFiles = @(Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json')); if ($ExtraManifestDir) { $mfFiles += @(Get-ChildItem $ExtraManifestDir -Filter 'manifest.json') }
foreach ($mf in $mfFiles) {
    $mj = [System.IO.File]::ReadAllText($mf.FullName, $u8) | ConvertFrom-Json
    if ($mj.messages) { foreach ($p in $mj.messages.PSObject.Properties) {
        if ($p.Name -eq '_comment') { continue }
        if ($p.Name -in 'reply', 'prompt_kind' -or $msgClass.ContainsKey($p.Name)) { Fail "Nachricht '$($p.Name)' ($($mj.name)): Name reserviert oder doppelt eingeteilt"; continue }
        if ([string]$p.Value -notin 'now', 'today', 'standard', 'silent') { Fail "Nachricht '$($p.Name)' ($($mj.name)): Klasse '$($p.Value)' gibt es nicht (now, today, standard, silent)" }
        $msgClass[$p.Name] = [string]$p.Value
    } }
    $openOf = @{}; if ($mj.messages_open) { foreach ($p in $mj.messages_open.PSObject.Properties) { if ($p.Name -ne '_comment') { $openOf[$p.Name] = [string]$p.Value } } }
    $openSql = Join-Path $mf.DirectoryName 'db\migrations\R__fn_open_items.sql'
    $openSrc = if (Test-Path $openSql) { [System.IO.File]::ReadAllText($openSql, $u8) -replace '(?m)^\s*--.*$', '' } else { '' }
    $screens = @(if ($mj.app_screens) { $mj.app_screens.PSObject.Properties.Name })
    foreach ($k in @(if ($mj.messages) { $mj.messages.PSObject.Properties.Name | Where-Object { $_ -ne '_comment' } })) {
        if (-not $openOf.ContainsKey($k)) { Fail "Nachricht '$k' ($($mj.name)) sagt nicht, wo sie als offen steht (Manifest-Block messages_open: open:<art>, app:<bildschirm> oder none: <Grund>)"; continue }
        if ($openOf[$k] -match '^none:') { if ($openOf[$k] -notmatch '^none: \S.{9,}$') { Fail "messages_open '$k' ($($mj.name)): none braucht einen Grund" }; continue }
        foreach ($w in ($openOf[$k] -split ', ')) {
            if ($w -match '^open:([a-z_]+)$') { if ($openSrc -notmatch "'$($Matches[1])(:'|')") { Fail "messages_open '$k' ($($mj.name)): $($mj.name).fn_open_items liefert keine Eintraege '$($Matches[1])'" } }
            elseif ($w -match '^app:([a-z_]+)$') { if ($Matches[1] -notin $screens) { Fail "messages_open '$k' ($($mj.name)): Bildschirm '$($Matches[1])' gibt es nicht (app_screens)" } }
            else { Fail "messages_open '$k' ($($mj.name)): '$w' ist keine Angabe (open:<art>, app:<bildschirm> oder none: <Grund>)" }
        }
    }
    foreach ($k in $openOf.Keys) { if (-not $mj.messages.$k) { Fail "messages_open '$k' ($($mj.name)) ist keine Nachricht aus messages -> Eintrag entfernen" } }
    if ($mj.prompt_kinds) { foreach ($p in $mj.prompt_kinds.PSObject.Properties) { if ($p.Name -ne '_comment') { $kindsOf[$p.Name] = [string]$mj.name } } }
}
$urgentOk = Get-LintAllowMap 'cron_toggle_lint' 'urgentMessages'
foreach ($k in @($msgClass.Keys | Where-Object { $msgClass[$_] -in 'now', 'today' })) {
    if (-not $urgentOk.ContainsKey($k)) { Fail "Nachricht '$k' ist als dringend eingeteilt, steht aber nicht mit Grund in urgentMessages (scripts/build/cron_toggle_lint_allowlist.json; ein neuer Eintrag braucht das Ja des Owners)" }
}
foreach ($k in $urgentOk.Keys) { if ($msgClass[$k] -notin 'now', 'today') { Fail "urgentMessages: '$k' ist in keinem Manifest dringend eingeteilt -> Eintrag entfernen" } }
# Fragen klingeln im Fenster immer (prompt_kind steht erst zur Laufzeit fest) -> silent wirkte still nicht
foreach ($k in $kindsOf.Keys) { if ($msgClass[$k] -eq 'silent') { Fail "Frage-Art '$k': Klasse silent gibt es fuer offene Fragen nicht" } }
foreach ($k in $kindsOf.Keys) { if (-not $msgClass.ContainsKey($k)) { Fail "Frage-Art '$k' ($($kindsOf[$k]).prompt_kinds) ist nicht eingeteilt (Manifest-Block messages)" } }
foreach ($k in @($seen.Keys)) { if (-not $msgClass.ContainsKey($k)) { Fail "`$kernSenders: Nachricht '$k' ist in keinem Manifest-Block messages eingeteilt" } }

# Von allein laufende Workflows und alles, was sie aufrufen.
$calls = @{}; $queue = [System.Collections.Generic.Queue[string]]::new(); $selfRun = @{}; $wfs = @{}
foreach ($file in $allFiles) {
    $id = ($file.Name -split '-')[0]; $wf = [System.IO.File]::ReadAllText($file.FullName, $u8) | ConvertFrom-Json; $wfs[$id] = $wf
    $calls[$id] = @($wf.nodes | Where-Object { $_.type -like '*executeWorkflow' -or $_.type -like '*toolWorkflow' } | ForEach-Object { [string]$_.parameters.workflowId.value } | Where-Object { $_ })
    if (@($wf.nodes | Where-Object { $_.type -in 'n8n-nodes-base.scheduleTrigger', 'n8n-nodes-base.errorTrigger' }).Count) { $selfRun[$id] = [string]$wf.name; $queue.Enqueue($id) }
}
while ($queue.Count) { $id = $queue.Dequeue(); foreach ($c in @($calls[$id])) { if ($wfs.ContainsKey($c) -and -not $selfRun.ContainsKey($c)) { $selfRun[$c] = $selfRun[$id]; $queue.Enqueue($c) } } }
# Chat des Ausloesers: Eingang des Orchestrators oder die chat_id, die der Aufrufer mitgibt.
$ownChat = [regex]"Trigger normalize'\)|\`$\('Start'\)\.(first\(\)|item)\.json\.chat_id|\.member_chat_id"
foreach ($id in $wfs.Keys) {
    $wf = $wfs[$id]
    foreach ($n in $wf.nodes) {
        $url = [string]$n.parameters.url
        $isTg = $n.type -eq 'n8n-nodes-base.telegram' -and [string]$n.parameters.resource -notin 'file', 'callback' -and [string]$n.parameters.operation -notin 'sendMessageDraft', 'editMessageText'
        $isPhoto = $url -match '/__telegram/sendPhoto$'
        if (-not ($isTg -or $isPhoto)) { continue }
        $where = "$($wf.name) / '$($n.name)'"
        if ([string]$n.notes -notmatch '^message:([a-z_]+)$') { Fail "${where}: Nachricht ohne Einteilung (notes 'message:<key>' fehlt; Knoten nur ueber die Sende-Helfer bauen, -Message)"; continue }
        $key = $Matches[1]; $seen[$key] = $true
        if ($key -eq 'reply') {
            $target = if ($isPhoto) { [string]$n.parameters.jsonBody } else { [string]$n.parameters.chatId }
            if ($selfRun.ContainsKey($id)) { Fail "${where}: als Antwort (reply) markiert, laeuft aber auch von allein ($($selfRun[$id])) -> eigener Schluessel in messages" }
            elseif (-not $ownChat.IsMatch($target)) { Fail "${where}: als Antwort (reply) markiert, geht aber nicht an den Chat des Ausloesers ('$($target.Substring(0, [Math]::Min(80, $target.Length)))')" }
            continue
        }
        if ($key -ne 'prompt_kind' -and -not $msgClass.ContainsKey($key)) { Fail "${where}: Nachricht '$key' ist in keinem Manifest-Block messages eingeteilt"; continue }
        if ([string]$n.parameters.operation -eq 'sendAndWait') {
            # n8n kann diese Frage nicht stumm senden -> nur in Zeitplaenen, die (h) im Fenster haelt
            if (-not ($regList.ContainsKey($key) -or $regPerson.ContainsKey($key) -or $regMand.ContainsKey($key))) { Fail "${where}: wartende Frage '$key' kann nicht ohne Ton kommen und ist keine Erinnerung mit Zeitplan im Fenster" }
            continue
        }
        $canMute = if ($isPhoto) { ([string]$n.parameters.jsonBody).Contains('disable_notification') } else { $null -ne $n.parameters.additionalFields.disable_notification }
        if (-not $canMute) { Fail "${where}: Nachricht '$key' klingelt auch nachts (disable_notification fehlt)" }
    }
}
foreach ($root in $wfs.Keys) {
    $wf = $wfs[$root]
    if ($wf.name -eq 'core.cron_morning' -or -not @($wf.nodes | Where-Object { $_.type -in 'n8n-nodes-base.scheduleTrigger', 'n8n-nodes-base.errorTrigger' }).Count) { continue }
    $own = @($wf.nodes | ForEach-Object { if ([string]$_.notes -match '^message:([a-z_]+)$') { $Matches[1] } })
    $sm = [regex]::Match(($wf.nodes | ConvertTo-Json -Depth 30 -Compress), '__CFG_SCHEDULE_([A-Z0-9_]+)__'); if ($sm.Success) { $own += ($sm.Groups[1].Value.ToLower() -replace '^remind_', '') }   # Frage-Art = Zeitplan ohne remind_
    $asks = @($own | Where-Object { $msgClass[$_] -in 'now', 'today' }).Count -gt 0
    $reach = @{ $root = $true }; $queue.Enqueue($root)
    while ($queue.Count) { foreach ($c in @($calls[$queue.Dequeue()])) { if ($wfs.ContainsKey($c) -and -not $reach.ContainsKey($c)) { $reach[$c] = $true; $queue.Enqueue($c) } } }
    foreach ($id in $reach.Keys) { foreach ($n in $wfs[$id].nodes) {
        if ([string]$n.notes -notmatch '^message:([a-z_]+)$') { continue }
        $key = $Matches[1]
        if (($msgClass[$key] -eq 'standard' -and $wfs[$id].name -cne 'core.sub_send_messages') -or ($key -eq 'prompt_kind' -and -not $asks)) {
            Fail "$($wf.name) schickt von allein '$key' ($($wfs[$id].name) / '$($n.name)'), eine Nachricht, die warten kann -> in die Morgen-Nachricht (<pkg>.fn_morning_due)" }
    } }
}
# Dienst kern: der Rahmen nimmt jeder Nachricht eines Zeitplans nachts den Ton (provisioning/kern/src/telegram.ts, unaskedOnly); hier bleibt die
# Einteilung. Schluessel der Nachricht = scheduleKey, auch ohne remind_. Die Morgen-Nachricht selbst darf Standard sein.
foreach ($c in $kernCrons) {
    if (-not $c.sends) { continue }
    $key = @($c.key, ($c.key -replace '^remind_', '') | Where-Object { $msgClass.ContainsKey($_) })[0]
    if (-not $key) { Fail "$($c.rel): Nachricht '$($c.key)' ist in keinem Manifest-Block messages eingeteilt"; continue }
    $seen[$key] = $true
    if ($msgClass[$key] -eq 'standard' -and $c.key -ne 'morning') { Fail "$($c.rel) schickt von allein '$key', eine Nachricht, die warten kann -> in die Morgen-Nachricht (<pkg>.fn_morning_due)" }
}
# Host-Nachrichten senden an n8n vorbei: jede braucht disable_notification in ihrem Aufruf (Fortsetzungszeilen zaehlen mit).
$hostReply = @{ 'owner_connect.sh' = 'Begruessung = Antwort auf die eben gemachte Kopplung' }
$hostFiles = @(Get-ChildItem (Join-Path $RepoRoot 'provisioning') -Recurse -Filter '*.sh'); if ($ExtraHostDir) { $hostFiles += @(Get-ChildItem $ExtraHostDir -Filter '*.sh') }
foreach ($file in $hostFiles) {
    if ($hostReply.ContainsKey($file.Name)) { continue }
    $code = [System.IO.File]::ReadAllText($file.FullName, $u8) -replace '\\\r?\n', ' '
    foreach ($line in ($code -split '\r?\n')) {
        if ($line -match '^\s*#' -or $line -notmatch '\b(sendMessage|sendPhoto|sendDocument)\b') { continue }
        if ($line -notmatch 'disable_notification') { Fail "$($file.Name): Host-Nachricht klingelt auch nachts (disable_notification fehlt; owner_tg_silent in common.sh): $($line.Trim().Substring(0, [Math]::Min(80, $line.Trim().Length)))" }
    }
}
foreach ($k in $msgClass.Keys) { if (-not $seen.ContainsKey($k) -and -not $kindsOf.ContainsKey($k) -and -not $ExtraManifestDir) { Fail "Nachricht '$k' ist eingeteilt, aber kein Knoten sendet sie -> Eintrag entfernen" } }

if ($Verbose) {
    Write-Host "  opt-in (Chat)   = $(@($chatKeys    | Sort-Object) -join ', ')" -ForegroundColor DarkGray
    Write-Host "  always-on (Konsole) = $(@($consoleKeys | Sort-Object) -join ', ')" -ForegroundColor DarkGray
    Write-Host "  cron_on  = $(@($onKeys.Keys  | Sort-Object) -join ', ')" -ForegroundColor DarkGray
    Write-Host "  cron_off = $(@($offKeys.Keys | Sort-Object) -join ', ')" -ForegroundColor DarkGray
}
if ($fails -eq 0) { Write-Host "cron_toggle_lint: OK ($($chatKeys.Count) Opt-in-Cron(s) mit cron_on+cron_off, $($consoleKeys.Count) always-on-Cron(s) ohne Chat-Knopf)" -ForegroundColor Green }
else { Write-Host "cron_toggle_lint: $fails Fehler" -ForegroundColor Red }
exit $fails
