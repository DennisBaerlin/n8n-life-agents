#Requires -Version 7.6
# hook_replay.ps1 -- probt eine geaenderte Sperre (Hook) an den echten Aufrufen der letzten Tage, bevor sie gilt: Jeder passende
# Werkzeug-Aufruf (PreToolUse) bzw. jedes Zug-Ende (Stop) aus den lokalen Gespraechs-Protokollen laeuft durch die alte Fassung
# (-Base, Standard HEAD) und die neue (Arbeitsbaum oder -Head); gemeldet wird jeder Fall, den beide verschieden entscheiden
# (neu abgelehnt, neu durchgelassen, neu abgestuerzt, nicht mehr abgestuerzt, anderer Grund). Ob ein neuer Treffer ein Fehlalarm ist, entscheidet der Owner; das Skript
# aendert keine Sperre. Grund: Sperren mit ausgedachten Testfaellen zeigten Fehlalarme erst im Betrieb (Wache, Uebergabe, Sprint-Ende).
#
# Wie echt: Die Sperre bekommt dieselbe Hook-Eingabe wie damals; ihr Protokoll ist ein Ausschnitt der letzten -Lines Zeilen bis zum
# Aufruf, alle Zeitstempel darin auf "jetzt" verschoben (Sperren rechnen Fristen mit Get-Date; ohne Verschieben saehe jede Wache
# von damals abgelaufen aus). Lange Werkzeug-Ergebnisse werden im Ausschnitt gekuerzt. Den Ausschnitt gibt es nur, wenn die alte
# oder neue Fassung ihn lesen kann (Test-ReadsTranscript): sein Schreiben kostet ein Vielfaches der Sperre selbst. Sperren, die nach dem heutigen Zustand
# entscheiden (Fenster, Push-Sperre, Stempel), sehen fuer alt und neu denselben Zustand: der Vergleich zeigt nur die Logik-Aenderung.
# Die Session-Kennung ist die der Leitung (Anmeldung .claude/sprint/lead.json, scripts/lib/session_role.ps1; ohne sie eine
# erfundene, dann gilt keine Session als Leitung); nur-Leitungs-Sperren (Adapter LeadOnly) laufen nur ueber Protokolle einer
# Leitung (Titel [Leitung], sprint_lead.ps1 -Anmelden oder, in Protokollen vor der Umstellung, register_sub_session.ps1 -Lead darin).
#
# Abschottung: Eine Probe veraendert nichts und holt nichts von aussen. Alt und neu laufen je in einem Wegwerf-Klon (eigene
# git-Verwaltung: ein Worktree desselben Repos fuehrte die Sperren ueber git-common-dir zurueck in den echten Haupt-Ordner, dort
# liefen git fetch --prune und ssh zum Live-System) unter %LOCALAPPDATA%\lifeagents-hook-replay, mit gekappter origin-Adresse und
# Kopien der Zustands-Dateien aus $StateCopy. Gesperrt wird nur in den Arbeitsprozessen, und deren Umgebung schottet ab: Proxy auf
# einen toten Port, GIT_ALLOW_PROTOCOL=file, Attrappen fuer ssh/docker/gh vorne im PATH, keine GitHub-Token, Benutzer- und
# App-Ordner leer (kein App-Schluessel), eigenes TEMP (session_role.ps1 erlaubt Test-Schalter in TEMP; die Klone liegen ausserhalb).
# Grenze: Die leeren Benutzer-Ordner wirken nur ueber Umgebungs-Variablen; Code, der den Ordner ueber die Windows-Schnittstelle holt
# ([Environment]::GetFolderPath), sieht den echten. Den Weg nach aussen sperren davon unabhaengig Proxy, DOCKER_HOST und GIT_ALLOW_PROTOCOL.
# Was dadurch nicht nachgestellt wird, steht je Sperre in $NotReplayed, im Bericht und im Vermerk.
#
# Zeit: je Aufruf die Dauer der alten und der neuen Fassung (ohne das Schreiben des Ausschnitts), in Ausgabe und Bericht als Median
# und langsamstes Zehntel. Sie zeigt die Kosten der Pruef-Logik selbst; Grenzen der Zahl stehen an der Zeile $timeLine.
# Urteile: je Fassung, wie viele Aufrufe sie gesperrt hat und wie viele abgestuerzt sind (Ausnahme oder Exit ungleich 0 ausser
# einer Sperre). Im Betrieb sperrt ein Absturz nur hinter dem Verteiler; als eigener Prozess laeuft der Aufruf dann durch.
#
# Vermerk und Commit-Haken: Ein Lauf gegen den Arbeitsbaum schreibt .local/hook_replay/stamp.json im Haupt-Checkout (je Sperre die
# Pruefsummen ihrer Dateien: Hook-Skript und alles, was es per Dot-Sourcing laedt). -Check (pre-commit, nur Owner-Maschine) laesst
# einen Commit, der eine dieser Dateien aendert, nur mit frischem Vermerk (24 h) passend zum Datei-Stand durch, fuer jede betroffene
# Sperre. Neue Hook-Datei ohne Adapter: -Check sperrt, bis sie unten in $Adapters oder $NoReplay steht.
#
# Usage:  .\scripts\dev\hook_replay.ps1 -Hook .claude/hooks/enforce_wait_bound.ps1            # Arbeitsbaum gegen HEAD, 14 Tage
#         .\scripts\dev\hook_replay.ps1 -Hook scripts/dev/answer_guard.ps1 -Days 7 -Workers 8
#         .\scripts\dev\hook_replay.ps1 -Hook <h> -Base <ref> -Head <ref> -Until '2026-12-03 21:13'   # Nachweis an altem Stand, kein Vermerk
#         .\scripts\dev\hook_replay.ps1 -Check                                               # Commit-Haken (gestagte Dateien)
#         .\scripts\dev\hook_replay.ps1 -List                                                # Adapter und Ausnahmen
#         -ProjectsDir, -StampFile, -Staged, -CloneBase nur fuer den Test (scripts/dev/hook_replay_test.ps1).
# Bericht: .local/hook_replay/<hook>-<Zeit>.md im Haupt-Checkout (lokal, nie ins Repo: enthaelt Befehlstexte aus den Protokollen).
# Benutzer-Teile von Pfaden sind darin ersetzt; meldet privacy_lint trotzdem etwas, fehlen die Spalten alt, neu und Aufruf.
# Ein Bericht ohne die Zeile "Zustand: Kopie vom ..." kann Benutzernamen in Pfaden tragen: nie zitieren, in keine Anfrage und keinen Text.
# Exit-Code 0 = gelaufen (auch mit Unterschieden) bzw. -Check frei; 1 = Fehlbedienung, Fehler oder -Check gesperrt.
param(
    [string]$Hook, [string]$Base = 'HEAD', [string]$Head, [int]$Days = 14, [string]$Until, [int]$Lines = 600, [int]$Workers = 6,
    [switch]$Check, [switch]$List, [string]$ProjectsDir, [string]$StampFile, [string[]]$Staged, [string]$CloneBase,
    # Arbeitsprozess (vom Skript selbst gestartet)
    [string]$WorkerJob, [string]$WorkerOut
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = New-Object System.Text.UTF8Encoding($false)

# Adapter: wie die Sperre aufgerufen wird. Tools = Werkzeug-Namen (PreToolUse) oder 'Stop'; Call = Param (-HookInput/-Json, im
# Arbeitsprozess per &), Transcript (answer_guard -Transcript <ausschnitt> -Force) oder Stdin (eigener Prozess je Aufruf, langsam);
# Match = Vorfilter auf die Hook-Eingabe (nur Aufrufe, die die Sperre ueberhaupt prueft). Dispatch = Werkzeug-Namen, fuer die
# lib/guard_dispatch.ps1 die Sperre ruft (dort gilt die Sperr-Antwort zuerst, dann sperren Ausnahme und Exit ungleich 0); fuer
# alle anderen Aufrufe ist sie ein eigener Prozess wie in Claude Code (Exit 2 sperrt mit stderr als Grund, JSON zaehlt nur bei
# Exit 0, jeder andere Exit laesst durch). hook_replay_test prueft Dispatch gegen $ShellGuards des Verteilers.
$shell = '^(Bash|PowerShell)$'
$Adapters = [ordered]@{
    '.claude/hooks/enforce_wait_bound.ps1'    = @{ Tools = '^(Bash|PowerShell|Monitor|ScheduleWakeup)$'; Call = 'Param:HookInput'; LeadOnly = $true; Match = '"run_in_background":\s*true|"tool_name":\s*"(Monitor|ScheduleWakeup)"'; Dispatch = '^(Bash|PowerShell)$' }
    '.claude/hooks/enforce_no_push.ps1'       = @{ Tools = $shell; Call = 'Param:HookInput'; Dispatch = '^(Bash|PowerShell)$' }
    '.claude/hooks/enforce_owner_rules.ps1'   = @{ Tools = $shell; Call = 'Param:HookInput'; Dispatch = '^(Bash|PowerShell)$' }
    '.claude/hooks/dev_cycle_guard.ps1'       = @{ Tools = '^(Bash|PowerShell|Edit|Write|NotebookEdit)$'; Call = 'Param:HookInput'; Dispatch = '^(Bash|PowerShell|Edit|Write|NotebookEdit)$' }
    '.claude/hooks/enforce_owner_window.ps1'  = @{ Tools = $shell; Call = 'Param:HookInput'; Dispatch = '^(Bash|PowerShell)$' }
    '.claude/hooks/enforce_app_window.ps1'    = @{ Tools = '^(Bash|PowerShell|Edit|Write|NotebookEdit)$'; Call = 'Param:HookInput'; Dispatch = '^(Bash|PowerShell|Edit|Write|NotebookEdit)$' }
    'scripts/dev/lead_handover_guard.ps1'     = @{ Tools = '^mcp__ccd_session__start_session$'; Call = 'Param:Json' }
    'scripts/dev/notify_command_guard.ps1'    = @{ Tools = '^(AskUserQuestion|PushNotification)$'; Call = 'Param:Json' }
    '.claude/hooks/enforce_preview_review.ps1' = @{ Tools = '^(SendUserFile|AskUserQuestion|mcp__claude-artifacts__publish_files)$'; Call = 'Param:HookInput' }
    'scripts/dev/answer_guard.ps1'            = @{ Tools = 'Stop'; Call = 'Transcript'; LeadOnly = $true }
    '.claude/hooks/coordination_mode_guard.ps1'        = @{ Tools = '^(ListAgents|SendMessage)$'; Call = 'Stdin' }
    '.claude/hooks/enforce_lead_start_first.ps1'       = @{ Tools = '^(Agent|Task)$'; Call = 'Stdin' }
    '.claude/hooks/enforce_sub_session_questions.ps1'  = @{ Tools = '^(AskUserQuestion|mcp__ccd_turn__wrap_up)$'; Call = 'Stdin' }
    '.claude/hooks/dev_cycle_plan_gate.ps1'            = @{ Tools = '^ExitPlanMode$'; Call = 'Stdin' }
}
# Hook-Dateien ohne Probe, je mit Grund. Eine neue Datei hier eintragen ist eine sichtbare Aenderung im Diff.
$NoReplay = [ordered]@{
    '.claude/hooks/check_ci_status.ps1'      = 'meldet beim Session-Start nur die CI-Ampel, entscheidet nichts'
    '.claude/hooks/check_dev_env.ps1'        = 'meldet beim Session-Start nur die Umgebung, entscheidet nichts'
    '.claude/hooks/session_coordination.ps1' = 'meldet beim Session-Start nur die Lage, entscheidet nichts'
    '.claude/hooks/session_status.ps1'       = 'schreibt nur den Status fuer die Seitenleiste'
    '.claude/hooks/stop_own_substrate.ps1'   = 'raeumt am Session-Ende Container ab, entscheidet nichts'
    '.claude/hooks/sub_session_stamp_gate.ps1' = 'entscheidet nach dem heutigen git-Stand, nicht nach dem Protokoll (Test: sub_session_stamp_gate_test)'
    '.claude/hooks/guard_gate.sh'            = 'Tor vor den Waechtern, entscheidet nichts selbst (Test: guard_gate_test.ps1)'
    '.claude/hooks/lib/guard_dispatch.ps1'   = 'Verteiler, entscheidet nichts selbst (Test: guard_gate_test.ps1)'
    'scripts/dev/release_ready.ps1'          = 'blendet der Leitung nur den Release-Stand ein, entscheidet nichts'
}
# Was die Probe je Sperre nicht nachstellt (feste Zeile in Bericht und Vermerk): Urteile, die an GitHub, Live-Stand, Docker,
# App-Sitzungen oder einer anderen Rolle als der Leitung haengen, fallen ohne Zugang in alt und neu gleich aus. Diese Stellen
# pruefen die Tests der Sperre mit eingesetzten Daten.
$NotReplayed = [ordered]@{
    '.claude/hooks/enforce_wait_bound.ps1'    = 'Urteile fuer andere Rollen als die Leitung'
    '.claude/hooks/enforce_no_push.ps1'       = 'nichts'
    '.claude/hooks/enforce_owner_rules.ps1'   = 'PR-Daten und Laeufe von GitHub (R1, R13: in alt und neu nicht pruefbar); Urteile fuer andere Rollen als die Leitung (R12a, Proxmox-Operator); der Push-Ordner lead-push'
    '.claude/hooks/dev_cycle_guard.ps1'       = 'Laeufe, Tags und Remote-Stand von GitHub (main_push_guard, release_pin_guard, privacy_outgoing: in alt und neu gesperrt)'
    '.claude/hooks/enforce_owner_window.ps1'  = 'nichts'
    '.claude/hooks/enforce_app_window.ps1'    = 'nichts'
    'scripts/dev/lead_handover_guard.ps1'     = 'nichts'
    'scripts/dev/notify_command_guard.ps1'    = 'laufende GitHub-Laeufe (in alt und neu: keiner aktiv)'
    '.claude/hooks/enforce_preview_review.ps1' = 'nichts'
    'scripts/dev/answer_guard.ps1'            = 'laufende GitHub-Laeufe (in alt und neu: keiner aktiv)'
    '.claude/hooks/coordination_mode_guard.ps1'        = 'nichts'
    '.claude/hooks/enforce_lead_start_first.ps1'       = 'nichts'
    '.claude/hooks/enforce_sub_session_questions.ps1'  = 'das Urteil fuer Unter-Sessions (die Probe laeuft als Leitung, gesperrt wird nur die Rolle work)'
    '.claude/hooks/dev_cycle_plan_gate.ps1'            = 'nichts'
}
# Nicht getrackte Zustands-Dateien des Haupt-Ordners, die Sperren lesen; nur diese kommen als Kopie in die Klone (Ordner ganz,
# Muster genau wie der Leser: s*.json wie session_role.ps1 und sprint_start.ps1, Test haelt es gleich). Eine neue Datei kommt nur
# ueber diese Liste dazu. Nie kopiert: .env, Proxmox-Dateien, Schluessel
# (Assert unten und Fall in hook_replay_test).
$StateCopy = @(
    '.claude/sprint/lead.json', '.claude/sprint/s*.json', '.claude/sprint/belege', '.claude/lead_session.txt', '.claude/sub_sessions.txt'
    '.claude/plans/leitung-stand.md', '.claude/plans/leitung-journal.md', '.claude/owner_grant.txt', '.claude/app_grant.txt'
    '.local/owner_vermerke', '.local/ui_text_review_stamps', '.local/preview_review_stamps', '.local/privacy_review_stamps'
    '.local/privacy_denylist.txt', '.local/privacy_denylist.generated.txt', '.local/befund-eingang.md', '.local/answer_guard_merker_*.json'
)
foreach ($s in $StateCopy) { if ($s -match '(?i)(^|/)\.env|proxmox|\.pem$|\.key$|ssh') { throw "hook_replay: $s darf nie in einen Klon kopiert werden." } }

function Get-MainRoot([string]$From) { return Split-Path -Parent ((git -C $From rev-parse --path-format=absolute --git-common-dir).Trim()) }
function Get-RepoRoot([string]$From) { return (git -C $From rev-parse --show-toplevel).Trim() }

# Dateien einer Sperre: das Skript und rekursiv alles, was es per `. (Join-Path $<var> '...')` laedt, auch hinter `try {` oder `;`
# (Pfade relativ zum Repo): $PSScriptRoot relativ zum Ordner der Datei, jede andere Variable (enforce_owner_rules laedt ueber $repo)
# relativ zum Ordner der Datei und zum Repo; was es dort nicht gibt, faellt weg. -AllRefs folgt zusaetzlich jedem
# `Join-Path $<var> '...ps1'` (aufgerufene Skripte), relativ zum Ordner der Datei und zum Repo.
function Get-HookFiles([string]$Root, [string]$Rel, [switch]$AllRefs) {
    $rx = if ($AllRefs) { "Join-Path\s+\`$(\w+)\s+'([^']+\.ps1)'" } else { "(?m)(?:^|[;{])\s*\.\s*\(\s*Join-Path\s+\`$(\w+)\s+'([^']+\.ps1)'\s*\)" }
    $seen = [System.Collections.Generic.List[string]]::new(); $todo = [System.Collections.Generic.Queue[string]]::new(); $todo.Enqueue($Rel)
    while ($todo.Count) {
        $r = $todo.Dequeue(); if ($seen.Contains($r)) { continue }
        $abs = Join-Path $Root $r; if (-not (Test-Path -LiteralPath $abs -PathType Leaf)) { continue }
        $seen.Add($r)
        foreach ($m in [regex]::Matches([IO.File]::ReadAllText($abs), $rx)) {
            $dirs = @(Join-Path $Root (Split-Path $r -Parent)); if ($AllRefs -or $m.Groups[1].Value -ne 'PSScriptRoot') { $dirs += $Root }
            foreach ($dir in $dirs) {
                $p = [IO.Path]::GetFullPath((Join-Path $dir $m.Groups[2].Value))
                $todo.Enqueue([IO.Path]::GetRelativePath($Root, $p).Replace('\', '/'))
            }
        }
    }
    return @($seen)
}
# Ob eine Sperre das Protokoll lesen kann: sie oder eine Datei, die sie laedt oder aufruft, nennt es.
function Test-ReadsTranscript([string]$Root, [string]$Rel) {
    return [bool]@(Get-HookFiles $Root $Rel -AllRefs | Where-Object { [IO.File]::ReadAllText((Join-Path $Root $_)) -match 'transcript' }).Count
}
function Get-FileHash1([string]$Root, [string]$Rel) { return (git -C $Root hash-object -- (Join-Path $Root $Rel)).Trim() }

# ConvertFrom-Json liefert ISO-Zeiten als DateTime; [string] davon waere kulturabhaengig (pwsh_traps_test.ps1).
function ConvertTo-StampUtc($v) { if ($v -is [datetime]) { return $v.ToUniversalTime() }; return [datetime]::Parse([string]$v, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
function Read-Stamp([string]$File) {
    if (-not (Test-Path -LiteralPath $File)) { return @() }
    try { return @(([IO.File]::ReadAllText($File, $Utf8) | ConvertFrom-Json).entries) } catch { return @() }
}
# Zeit je Aufruf in ms -> Anzahl, Median (Get-GateMedian, scripts/lib/gate_timing.ps1), langsamstes Zehntel (90. Perzentil,
# naechster Rang) und Summe in Sekunden (Rangfolge der Ursachen: eine Sperre an jedem Befehl kostet mehr als eine seltene teure).
function Get-ReplayTime([double[]]$Ms) {
    $v = @($Ms | Sort-Object)
    if (-not $v.Count) { return [pscustomobject]@{ N = 0; Median = $null; P90 = $null; SumSec = 0 } }
    return [pscustomobject]@{ N = $v.Count; Median = (Get-GateMedian $v); P90 = $v[[int][math]::Ceiling(0.9 * $v.Count) - 1]; SumSec = ($v | Measure-Object -Sum).Sum / 1000 }
}

# ---------------------------------------------------------------- Arbeitsprozess
if ($WorkerJob) {
    $job = [IO.File]::ReadAllText($WorkerJob, $Utf8) | ConvertFrom-Json
    $env:CLAUDE_CODE_HOST_SESSION_ID = [string]$job.SessionId
    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) ('hook_replay_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force $tmpDir | Out-Null
    $prefix = Join-Path $tmpDir 'transcript.jsonl'
    $out = [IO.StreamWriter]::new($WorkerOut, $false, $Utf8)
    $keys = [IO.StreamWriter]::new($WorkerOut + '.keys', $false, $Utf8)
    $tsRx = [regex]'"timestamp"\s*:\s*"([0-9T:.\-]+Z)"'
    $untilUtc = if ($job.Until) { ConvertTo-StampUtc $job.Until } else { [datetime]::MaxValue }
    $sinceUtc = [datetime]::UtcNow.AddDays(-[int]$job.Days)
    $n = 0; $diff = 0

    function Limit-Line([string]$l) {
        if ($l.Length -le 20000) { return $l }
        try {
            $j = $l | ConvertFrom-Json -Depth 64
            foreach ($b in @($j.message.content)) {
                if ($b -and $b.type -eq 'tool_result') {
                    if ($b.content -is [string] -and $b.content.Length -gt 4000) { $b.content = $b.content.Substring(0, 4000) }
                    elseif ($b.content -is [array]) { foreach ($c in $b.content) { if ($c.text -is [string] -and $c.text.Length -gt 4000) { $c.text = $c.text.Substring(0, 4000) } } }
                }
            }
            if ($j.toolUseResult) { $j.PSObject.Properties.Remove('toolUseResult') }
            return ($j | ConvertTo-Json -Compress -Depth 64)
        } catch { return $l.Substring(0, 20000) }
    }
    function Write-Prefix([System.Collections.Generic.List[string]]$Buf, [datetime]$AtUtc) {
        if (-not $job.Excerpt) { return }
        $shift = [datetime]::UtcNow - $AtUtc
        $txt = foreach ($b in $Buf) {
            $tsRx.Replace($b, { param($m) '"timestamp":"' + ([datetime]::Parse($m.Groups[1].Value).ToUniversalTime() + $shift).ToString('yyyy-MM-ddTHH:mm:ss.fffZ') + '"' })
        }
        [IO.File]::WriteAllLines($prefix, [string[]]@($txt), $Utf8)
    }
    function Invoke-One([string]$Path, [string]$HookJson, [string]$Tool) {
        $buf = New-Object System.IO.StringWriter; $ebuf = New-Object System.IO.StringWriter; $std = [Console]::Out; $se = [Console]::Error
        $res = ''; $err = ''; $code = 0; $exited = $true; $errFile = Join-Path $tmpDir 'stderr.txt'; Remove-Item -LiteralPath $errFile -ErrorAction SilentlyContinue
        try {
            [Console]::SetOut($buf); [Console]::SetError($ebuf); $global:LASTEXITCODE = 0
            switch -Regex ([string]$job.Call) {
                # $? ist nur nach einem exit mit Code ungleich 0 falsch; ein liegengebliebener Code eines gescheiterten Programms
                # zaehlt hinter dem Verteiler (er liest $LASTEXITCODE), als eigener Prozess nicht (pwsh -File endet dann mit 0).
                '^Param:(\w+)$' { $a = @{ $Matches[1] = $HookJson }; $res = (& $Path @a 6>$null | Out-String); $exited = -not $? }
                '^Transcript$'  { $res = (& $Path -Transcript $prefix -Force 6>$null | Out-String); $exited = -not $? }
                default         { $res = ($HookJson | & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $Path 2>$errFile | Out-String) }
            }
            $code = $LASTEXITCODE
        } catch { $err = $_.Exception.Message } finally { [Console]::SetOut($std); [Console]::SetError($se) }
        $text = ($buf.ToString() + $res).Trim()
        $deny = $text -match '"permissionDecision"\s*:\s*"deny"'; $block = $text -match '"decision"\s*:\s*"block"'
        $reason = ''
        if ($deny -or $block) { try { $o = $text | ConvertFrom-Json; $reason = [string]($o.hookSpecificOutput.permissionDecisionReason ?? $o.reason) } catch { $reason = $text } }
        if ($job.Dispatch -and $Tool -match [string]$job.Dispatch) {
            # Hinter dem Verteiler (lib/guard_dispatch.ps1): erst die Sperr-Antwort, dann Ausnahme und Exit ungleich 0 (beide sperren).
            if ($deny) { return @{ D = 'deny'; R = $reason } }
            if ($err) { return @{ D = 'error'; R = $err } }
            if ($code) { return @{ D = 'error'; R = "Exit $code" } }
            if ($block) { return @{ D = 'block'; R = $reason } }
            return @{ D = 'allow'; R = '' }
        }
        # Eigener Prozess wie in Claude Code: eine Ausnahme endet dort mit Exit 1; Exit 2 sperrt mit stderr als Grund; JSON nur bei Exit 0.
        if ($err) { return @{ D = 'error'; R = $err } }
        if (-not $exited) { $code = 0 }
        if ($code -eq 2) {
            $stderr = $ebuf.ToString(); if (Test-Path -LiteralPath $errFile) { $stderr += [IO.File]::ReadAllText($errFile) }
            return @{ D = 'block'; R = $(if ($stderr.Trim()) { $stderr.Trim() } else { 'Exit 2' }) }
        }
        if ($code) { return @{ D = 'error'; R = "Exit $code" } }
        if ($deny) { return @{ D = 'deny'; R = $reason } }
        if ($block) { return @{ D = 'block'; R = $reason } }
        return @{ D = 'allow'; R = '' }
    }
    function Compare-Event([datetime]$AtUtc, [string]$File, [string]$Tool, [string]$HookJson, [string]$Excerpt, [string]$Key) {
        $script:n++
        # Reihenfolge je Aufruf abwechselnd: die zweite Fassung findet Datei- und git-Caches warm vor.
        $sw = [Diagnostics.Stopwatch]::new()
        if ($script:n % 2) {
            $sw.Restart(); $o = Invoke-One $job.OldHook $HookJson $Tool; $msOld = $sw.Elapsed.TotalMilliseconds
            $sw.Restart(); $w = Invoke-One $job.NewHook $HookJson $Tool; $msNew = $sw.Elapsed.TotalMilliseconds
        } else {
            $sw.Restart(); $w = Invoke-One $job.NewHook $HookJson $Tool; $msNew = $sw.Elapsed.TotalMilliseconds
            $sw.Restart(); $o = Invoke-One $job.OldHook $HookJson $Tool; $msOld = $sw.Elapsed.TotalMilliseconds
        }
        $keys.WriteLine([string]::Format([cultureinfo]::InvariantCulture, "{0}`t{1:0.0}`t{2:0.0}`t{3}`t{4}", $Key, $msOld, $msNew, $o.D, $w.D))
        # Grund nur grob vergleichen: die Sperr-Kennung vor dem ersten Doppelpunkt (Texte mit Zeiten/IDs sonst immer verschieden).
        $ok = { param($r) ([string]$r -split '[:(]')[0].Trim() }
        if ($o.D -ne $w.D -or (& $ok $o.R) -ne (& $ok $w.R)) {
            $script:diff++
            $out.WriteLine((@{ key = $Key; at = $AtUtc.ToString('o'); file = $File; tool = $Tool; excerpt = $Excerpt; old = $o; new = $w } | ConvertTo-Json -Compress -Depth 5))
        }
    }

    foreach ($f in @($job.Files)) {
        $buf = [System.Collections.Generic.List[string]]::new(); $lastTs = [datetime]::MinValue; $sinceUser = $false
        foreach ($l in [IO.File]::ReadLines([string]$f)) {
            if (-not $l) { continue }
            $m = $tsRx.Match($l); if ($m.Success) { $lastTs = [datetime]::Parse($m.Groups[1].Value).ToUniversalTime() }
            $isUser = $l.Contains('"type":"user"') -and -not $l.Contains('"tool_use_id"') -and -not $l.Contains('"isSidechain":true')
            if ($job.Tools -eq 'Stop' -and $isUser -and $sinceUser -and $lastTs -ge $sinceUtc -and $lastTs -le $untilUtc) {
                Write-Prefix $buf $lastTs
                Compare-Event $lastTs $f 'Stop' '' '' "Stop|$($lastTs.Ticks)"
                $sinceUser = $false
            }
            if ($job.Excerpt) { $buf.Add((Limit-Line $l)); while ($buf.Count -gt [int]$job.Lines) { $buf.RemoveAt(0) } }
            if ($l.Contains('"type":"assistant"')) { $sinceUser = $true }
            if ($job.Tools -eq 'Stop' -or -not $l.Contains('"tool_use"') -or $lastTs -lt $sinceUtc -or $lastTs -gt $untilUtc) { continue }
            try { $j = $l | ConvertFrom-Json -Depth 64 } catch { continue }
            if ($j.type -ne 'assistant' -or $j.isSidechain -eq $true) { continue }
            foreach ($b in @($j.message.content)) {
                if (-not $b -or $b.type -ne 'tool_use' -or [string]$b.name -notmatch [string]$job.Tools) { continue }
                $hookJson = @{ session_id = 'hook-replay'; transcript_path = $prefix; cwd = [string]$job.Cwd; hook_event_name = 'PreToolUse'; tool_name = [string]$b.name; tool_input = $b.input } | ConvertTo-Json -Compress -Depth 64
                if ($job.Match -and $hookJson -notmatch [string]$job.Match) { continue }
                Write-Prefix $buf $lastTs
                $ex = [string]($b.input.command ?? $b.input.prompt ?? $b.input.title ?? $b.input.question ?? '')
                if (-not $ex) { $ex = ($b.input | ConvertTo-Json -Compress -Depth 4) }
                Compare-Event $lastTs $f ([string]$b.name) $hookJson ($ex.Substring(0, [Math]::Min(160, $ex.Length)) -replace '\s+', ' ') "$($b.id)"
            }
        }
        if ($job.Tools -eq 'Stop' -and $sinceUser -and $lastTs -ge $sinceUtc -and $lastTs -le $untilUtc) { Write-Prefix $buf $lastTs; Compare-Event $lastTs $f 'Stop' '' '' "Stop|$($lastTs.Ticks)" }
    }
    $out.WriteLine((@{ summary = $true; events = $n; diffs = $diff } | ConvertTo-Json -Compress))
    $out.Close(); $keys.Close()
    Remove-Item -Recurse -Force $tmpDir -ErrorAction SilentlyContinue
    exit 0
}

# ---------------------------------------------------------------- Bedienung
$repo = Get-RepoRoot $PSScriptRoot
$main = Get-MainRoot $PSScriptRoot
if (-not $StampFile) { $StampFile = Join-Path $main '.local\hook_replay\stamp.json' }

if ($List) {
    Write-Output 'Sperren mit Probe:'; foreach ($k in $Adapters.Keys) { Write-Output "  $k  ($($Adapters[$k].Tools))" }
    Write-Output 'Ohne Probe:'; foreach ($k in $NoReplay.Keys) { Write-Output "  $k  -- $($NoReplay[$k])" }
    exit 0
}

if ($Check) {
    . (Join-Path $PSScriptRoot '..\lib\owner_machine.ps1')
    if (-not $Staged -and -not (Test-OwnerMachine $main)) { exit 0 }   # Mitwirkende und CI haben keine Protokolle
    $files = if ($Staged) { @($Staged -split ',' | Where-Object { $_ }) } else { @(git -C $repo diff --cached --name-only --diff-filter=ACMR) }
    $files = @($files | ForEach-Object { $_.Replace('\', '/') })
    $owners = [ordered]@{}   # Datei -> Sperren, die sie laden
    foreach ($k in $Adapters.Keys) { foreach ($hf in (Get-HookFiles $repo $k)) { if (-not $owners.Contains($hf)) { $owners[$hf] = @() }; $owners[$hf] += $k } }
    $entries = @(Read-Stamp $StampFile)
    $fresh = [datetime]::UtcNow.AddHours(-24)
    $bad = @()
    foreach ($f in $files) {
        if ($NoReplay.Contains($f)) { continue }
        $hooks = @(if ($owners.Contains($f)) { $owners[$f] })
        if (-not $hooks.Count) {
            if ($f -like '.claude/hooks/*') { $bad += "$f ist eine Hook-Datei ohne Probe: in scripts/dev/hook_replay.ps1 unter `$Adapters (mit Aufruf) oder `$NoReplay (mit Grund) eintragen." }
            continue
        }
        $h = Get-FileHash1 $repo $f
        foreach ($k in $hooks) {
            $ok = @($entries | Where-Object { $_.hook -eq $k -and (ConvertTo-StampUtc $_.at) -gt $fresh -and $_.files.$f -eq $h })
            if (-not $ok.Count) { $bad += "$f (Sperre $k): keine Probe zu diesem Stand. Vorher: .\scripts\dev\hook_replay.ps1 -Hook $k, Bericht lesen, neue Treffer der Leitung melden." }
        }
    }
    if ($bad.Count) { Write-Host 'SPERREN-PROBE FEHLT:' -ForegroundColor Red; $bad | Select-Object -Unique | ForEach-Object { Write-Host "  $_" }; exit 1 }
    exit 0
}

if (-not $Hook) { Write-Error 'Aufruf: -Hook <Pfad der Sperre> | -Check | -List (Beschreibung im Skript-Kopf).'; exit 1 }
$rel = $Hook.Replace('\', '/') -replace '^(\./)+', ''
if ([IO.Path]::IsPathRooted($Hook)) { $rel = [IO.Path]::GetRelativePath($repo, $Hook).Replace('\', '/') }
if ($NoReplay.Contains($rel)) { Write-Error "$rel ohne Probe: $($NoReplay[$rel])."; exit 1 }
if (-not $Adapters.Contains($rel)) { Write-Error "$rel hat keinen Adapter in scripts/dev/hook_replay.ps1 (`$Adapters)."; exit 1 }
$ad = $Adapters[$rel]
# Unter einem Commit-Haken setzt git GIT_INDEX_FILE: ein Checkout schrieb den alten Stand dann in den Index des Commits, und
# danach fehlten im Arbeitsbaum alle Dateien, die der alte Stand nicht kennt. -Check oben braucht diesen Index und laeuft davor.
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment

# Klone liegen unter <Basis>\<PID>-<8 Hex>: Reste eines abgebrochenen Laufs (Prozess beendet) raeumt der naechste Lauf weg,
# Klone eines laufenden Laufs (auch aus einer anderen Session) bleiben. Geloescht wird nur, was genau diesem Muster folgt; liegt
# in der Basis irgendetwas anderes, laeuft keine Probe (die Basis gehoert dann nicht ihr).
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
if ($CloneBase) {
    $why = Get-TestOnlySwitchReason -Switch CloneBase -MainRoot $main -OwnRepo -Instead 'Die Klone liegen unter %LOCALAPPDATA%\lifeagents-hook-replay.'
    if ($why) { Write-Host $why -ForegroundColor Red; exit 1 }
}
$cloneRoot = if ($CloneBase) { $CloneBase } else { Join-Path ($env:LOCALAPPDATA ?? [Environment]::GetFolderPath('LocalApplicationData')) 'lifeagents-hook-replay' }
$cloneName = '^(\d+)-[0-9a-f]{8}$'
New-Item -ItemType Directory -Force $cloneRoot | Out-Null
$foreign = @(Get-ChildItem -LiteralPath $cloneRoot -Force | Where-Object { -not ($_.PSIsContainer -and $_.Name -cmatch $cloneName) } | ForEach-Object Name)
if ($foreign.Count) { Write-Host "hook_replay: $cloneRoot enthaelt Fremdes ($($foreign -join ', ')); keine Probe, nichts geloescht." -ForegroundColor Red; exit 1 }
foreach ($d in @(Get-ChildItem -LiteralPath $cloneRoot -Directory -Force)) {
    if ($d.Name -cnotmatch $cloneName -or (Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue)) { continue }
    Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
}
$made = @()
# Wegwerf-Klon eines Stands mit Kopien der Zustands-Dateien. --shared liest die Objekte des Haupt-Ordners mit, ohne dort etwas
# anzulegen; Zweige, origin-Staende und Tags kommen per file-fetch, danach zeigt origin ins Leere. -Overlay legt den Arbeitsbaum
# von $repo ueber HEAD, ohne im echten Repo ein Objekt oder Ref zu schreiben.
function New-ProbeClone([string]$Ref, [switch]$Overlay) {
    $sha = (git -C $repo rev-parse --verify --quiet "$Ref^{commit}" 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $sha) { throw "Stand $Ref nicht gefunden" }
    $d = Join-Path $cloneRoot ('{0}-{1}' -f $PID, [guid]::NewGuid().ToString('N').Substring(0, 8))
    $script:made += $d
    git clone --quiet --shared --no-checkout -- $main $d 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Klon fuer $Ref nicht angelegt" }
    git -C $d update-ref --no-deref HEAD (git -C $d rev-parse HEAD) 2>&1 | Out-Null   # HEAD loesen: fetch darf dann jeden Zweig setzen
    git -C $d fetch --quiet --prune --update-head-ok --no-tags $main '+refs/heads/*:refs/heads/*' '+refs/remotes/origin/*:refs/remotes/origin/*' '+refs/tags/*:refs/tags/*' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Staende fuer den Klon von $Ref nicht uebernommen" }
    git -C $d remote set-url origin (Join-Path $d '.no-origin') 2>&1 | Out-Null
    git -C $d -c advice.detachedHead=false checkout --quiet --detach $sha.Trim() 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Stand $Ref im Klon nicht ausgecheckt" }
    if ($Overlay) {
        # Der Arbeitsbaum, wie er ist: alles, was sich von HEAD unterscheidet (vorgemerkt oder nicht, auch geloescht), plus ungetrackte,
        # nicht ignorierte Dateien. ls-files -m allein sieht vorgemerkte Aenderungen nicht (alt gegen neu waere dann HEAD gegen HEAD).
        $diff = @((git -C $repo -c core.quotepath=off diff -z --name-only --no-renames HEAD) -split "`0")
        if ($LASTEXITCODE -ne 0) { throw 'Unterschied des Arbeitsbaums zu HEAD nicht lesbar' }
        $new = @((git -C $repo -c core.quotepath=off ls-files -z -o --exclude-standard) -split "`0")
        if ($LASTEXITCODE -ne 0) { throw 'ungetrackte Dateien nicht lesbar' }
        $changed = @(@($diff) + @($new) | Where-Object { $_ } | Select-Object -Unique)
        foreach ($f in $changed) {
            $src = Join-Path $repo $f; $dst = Join-Path $d $f
            if (Test-Path -LiteralPath $src -PathType Leaf) { New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null; Copy-Item -LiteralPath $src $dst -Force }
            elseif (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force }
        }
    }
    foreach ($s in $StateCopy) {
        $src = Join-Path $main $s
        $items = if ($s.Contains('*')) { @(Get-ChildItem -Path (Split-Path $src) -Filter (Split-Path $src -Leaf) -File -ErrorAction SilentlyContinue) } else { @(Get-Item -LiteralPath $src -ErrorAction SilentlyContinue) }
        foreach ($it in $items) {
            $dst = Join-Path $d ([IO.Path]::GetRelativePath($main, $it.FullName))
            New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
            Copy-Item -LiteralPath $it.FullName $dst -Recurse -Force
        }
    }
    return $d
}
$work = Join-Path ([IO.Path]::GetTempPath()) ('hook_replay_job_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    $copyTime = (Get-Date).ToString('dd.MM.yyyy HH:mm')
    $oldRoot = New-ProbeClone $Base
    $newRoot = if ($Head) { New-ProbeClone $Head } else { New-ProbeClone 'HEAD' -Overlay }
    $oldHook = Join-Path $oldRoot $rel; $newHook = Join-Path $newRoot $rel
    if (-not (Test-Path -LiteralPath $newHook)) { throw "$rel fehlt in der neuen Fassung" }
    # Fingerabdruecke fuer den Vermerk vor der Probe, aus dem Klon: weder ein geaenderter Arbeitsbaum noch eine Sperre, die in ihren
    # Klon schreibt, laesst den Vermerk fuer einen Stand buergen, den keine Probe gesehen hat.
    $stampFiles = [ordered]@{}; foreach ($hf in (Get-HookFiles $newRoot $rel)) { $stampFiles[$hf] = Get-FileHash1 $newRoot $hf }
    New-Item -ItemType Directory -Force $work | Out-Null
    if (-not (Test-Path -LiteralPath $oldHook)) {
        Write-Host "$rel gibt es in $Base nicht: alt = nichts gesperrt."
        $oldHook = Join-Path $work 'allow.ps1'; [IO.File]::WriteAllText($oldHook, "param(`$HookInput, `$Json, `$Transcript, [switch]`$Force)`nexit 0`n", $Utf8)
    }

    . (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
    $sr = Get-SessionRole -MainRoot $main -SessionId ''
    $sid = if ($sr.Lead) { $sr.Lead } else { 'local_hook_replay' }

    if (-not $ProjectsDir) {
        $slug = ($main -replace '[:\\/_.]', '-')
        $ProjectsDir = Join-Path $HOME '.claude\projects'
        $dirs = @(Get-ChildItem -LiteralPath $ProjectsDir -Directory | Where-Object { $_.Name -eq $slug -or $_.Name.StartsWith($slug + '-') })
    } else { $dirs = @(Get-Item -LiteralPath $ProjectsDir) }
    $cut = (Get-Date).AddDays(-$Days)
    $tr = @($dirs | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Filter '*.jsonl' -File } | Where-Object { $_.LastWriteTime -ge $cut })
    if ($ad.LeadOnly) { $tr = @($tr | Where-Object { Select-String -LiteralPath $_.FullName -Pattern 'set_session_title.{0,400}\[Leitung\]|sprint_lead\.ps1 -Anmelden|register_sub_session\.ps1 -Lead' -Quiet }) }
    if (-not $tr.Count) { throw "keine Protokolle in $Days Tagen ($ProjectsDir)" }

    $excerpt = $ad.Call -eq 'Transcript' -or (Test-ReadsTranscript $oldRoot $rel) -or (Test-ReadsTranscript $newRoot $rel)

    # Gleich grosse Pakete nach Dateigroesse.
    $w = [Math]::Max(1, [Math]::Min($Workers, $tr.Count))
    $buckets = @(1..$w | ForEach-Object { @{ Size = 0L; Files = [System.Collections.Generic.List[string]]::new() } })
    foreach ($t in ($tr | Sort-Object Length -Descending)) { $b = $buckets | Sort-Object { $_.Size } | Select-Object -First 1; $b.Files.Add($t.FullName); $b.Size += $t.Length }
    New-Item -ItemType Directory -Force $work | Out-Null
    # Umgebung der Arbeitsprozesse (nur dort laufen Sperren): kein Weg nach aussen, kein Zugang, eigenes TEMP.
    $bin = Join-Path $work 'bin'; $emptyHome = Join-Path $work 'home'; $workerTemp = Join-Path $work 'tmp'
    foreach ($p in $bin, $emptyHome, $workerTemp) { New-Item -ItemType Directory -Force $p | Out-Null }
    foreach ($t in 'ssh', 'docker', 'gh') { [IO.File]::WriteAllText((Join-Path $bin "$t.cmd"), "@echo off`r`necho hook_replay: $t ist in der Probe gesperrt 1>&2`r`nexit /b 255`r`n", $Utf8) }
    $procs = @()
    for ($i = 0; $i -lt $w; $i++) {
        $jf = Join-Path $work "job$i.json"; $of = Join-Path $work "out$i.jsonl"
        $job = @{ Files = @($buckets[$i].Files); Tools = $ad.Tools; Call = $ad.Call; Match = $ad.Match; Dispatch = $ad.Dispatch; OldHook = $oldHook; NewHook = $newHook
                  SessionId = $sid; Cwd = $newRoot; Excerpt = $excerpt; Lines = $Lines; Days = $Days; Until = $Until }
        [IO.File]::WriteAllText($jf, ($job | ConvertTo-Json -Depth 5), $Utf8)
        $psi = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($a in '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-WorkerJob', $jf, '-WorkerOut', $of) { $psi.ArgumentList.Add($a) }
        $psi.UseShellExecute = $false; $psi.WorkingDirectory = $newRoot
        $e = $psi.Environment
        foreach ($k in 'HTTPS_PROXY', 'HTTP_PROXY', 'ALL_PROXY') { $e[$k] = 'http://127.0.0.1:9' }
        foreach ($k in 'NO_PROXY', 'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ACTIONS', 'GITHUB_REPOSITORY') { [void]$e.Remove($k) }
        $e['GIT_ALLOW_PROTOCOL'] = 'file'
        $e['DOCKER_HOST'] = 'tcp://127.0.0.1:9'   # auch docker mit vollem Pfad findet keinen Dienst
        $e['GIT_SSH_COMMAND'] = '"' + (Join-Path $bin 'ssh.cmd') + '"'   # git sucht ssh nicht ueber PATH
        foreach ($k in 'USERPROFILE', 'HOME', 'APPDATA', 'LOCALAPPDATA') { $e[$k] = $emptyHome }
        foreach ($k in 'TEMP', 'TMP') { $e[$k] = $workerTemp }
        $e['PATH'] = $bin + [IO.Path]::PathSeparator + $e['PATH']
        $procs += [Diagnostics.Process]::Start($psi)
    }
    Write-Host "Probe $rel ($Base gegen $(if ($Head) { $Head } else { 'Arbeitsbaum' })): $($tr.Count) Protokolle, $w Arbeitsprozesse$(if (-not $excerpt) { ', ohne Protokoll-Ausschnitt (Sperre liest keinen)' }) ..."
    $procs | Wait-Process
    # Abgezweigte Sessions tragen den Verlauf ihrer Quelle mit: derselbe Aufruf steht in mehreren Protokollen und zaehlt einmal.
    $rows = @(); $seen = [System.Collections.Generic.HashSet[string]]::new(); $rowSeen = [System.Collections.Generic.HashSet[string]]::new()
    $msOld = [System.Collections.Generic.List[double]]::new(); $msNew = [System.Collections.Generic.List[double]]::new()
    # Urteile je Fassung: "0 verschieden" sagt erst mit der Zahl der Sperren etwas (bei 0 gesperrt prueft die Probe nichts).
    $verdicts = @{ OldBlock = 0; OldError = 0; NewBlock = 0; NewError = 0 }
    for ($i = 0; $i -lt $w; $i++) {
        $of = Join-Path $work "out$i.jsonl"
        if (-not (Test-Path $of)) { throw "Arbeitsprozess $i ohne Ergebnis" }
        # Erst pruefen, ob der Arbeitsprozess zu Ende lief: sonst kann die letzte .keys-Zeile abgeschnitten sein.
        if (-not ([IO.File]::ReadAllText($of) -match '"summary"')) { throw "Arbeitsprozess $i nicht zu Ende gelaufen" }
        foreach ($k in [IO.File]::ReadLines("$of.keys")) {
            $p = $k.Split("`t")
            if ($seen.Add($p[0])) {
                $msOld.Add([double]::Parse($p[1], [cultureinfo]::InvariantCulture)); $msNew.Add([double]::Parse($p[2], [cultureinfo]::InvariantCulture))
                if ($p[3] -in 'deny', 'block') { $verdicts.OldBlock++ } elseif ($p[3] -eq 'error') { $verdicts.OldError++ }
                if ($p[4] -in 'deny', 'block') { $verdicts.NewBlock++ } elseif ($p[4] -eq 'error') { $verdicts.NewError++ }
            }
        }
        foreach ($l in [IO.File]::ReadAllLines($of, $Utf8)) { $o = $l | ConvertFrom-Json; if (-not $o.summary -and $rowSeen.Add([string]$o.key)) { $rows += $o } }
    }
    $events = $seen.Count
    . (Join-Path $PSScriptRoot '..\lib\gate_timing.ps1')
    $tOld = Get-ReplayTime $msOld; $tNew = Get-ReplayTime $msNew
    # Param/Transcript laufen warm im Arbeitsprozess (Skript schon geparst); im Betrieb kommen PowerShell-Start und erstes Parsen
    # dazu, die misst scripts/dev/hook_timing.ps1. Stdin startet je Aufruf eine PowerShell. gh/ssh/docker sind Attrappen, die sofort
    # scheitern; Protokoll-Leser sehen nur den Ausschnitt; das Tor guard_gate.sh, das im Betrieb harmlose Befehle vorher durchlaesst,
    # laeuft hier nicht: gezaehlt wird jeder passende Aufruf.
    $how = if ($ad.Call -eq 'Stdin') { 'mit PowerShell-Start je Aufruf' } else { 'warm, ohne PowerShell-Start' }
    $fmt = { param($t) if (-not $t.N) { 'keine' } else { [string]::Format([cultureinfo]::InvariantCulture, 'Median {0:0}, langsamstes Zehntel ab {1:0}, Summe {2:0} s', $t.Median, $t.P90, $t.SumSec) } }
    $timeLine = "Zeit je Aufruf (ms, $how, $events Aufrufe): alt $(& $fmt $tOld); neu $(& $fmt $tNew)"
    $verdictLine = "Urteile ($events Aufrufe): alt gesperrt $($verdicts.OldBlock), abgestuerzt $($verdicts.OldError); neu gesperrt $($verdicts.NewBlock), abgestuerzt $($verdicts.NewError)"
    $rows = @($rows | Sort-Object { [datetime]$_.at })
    $kind = { param($r)
        if ($r.old.D -ne 'error' -and $r.new.D -eq 'error') { 'neu abgestuerzt' } elseif ($r.old.D -eq 'error' -and $r.new.D -ne 'error') { 'nicht mehr abgestuerzt' }
        elseif ($r.old.D -eq 'allow' -and $r.new.D -ne 'allow') { 'neu abgelehnt' } elseif ($r.old.D -ne 'allow' -and $r.new.D -eq 'allow') { 'neu durchgelassen' } else { 'anderer Grund' } }

    $stamp = (Get-Date).ToString('yyyyMMdd-HHmm')
    $repDir = Join-Path $main '.local\hook_replay'; New-Item -ItemType Directory -Force $repDir | Out-Null
    $report = Join-Path $repDir ("{0}-{1}.md" -f ([IO.Path]::GetFileNameWithoutExtension($rel)), $stamp)
    $role = if ($sr.Lead) { 'Leitung' } else { 'keine Leitung bekannt (erfundene Kennung)' }
    $top = @("# Sperren-Probe $rel", '', "Alt: $Base, neu: $(if ($Head) { $Head } else { 'Arbeitsbaum' }). $($tr.Count) Protokolle, $Days Tage$(if ($Until) { " bis $Until" }), $events Aufrufe geprobt, $($rows.Count) verschieden.", '',
              "Zustand: Kopie vom $copyTime, Rolle: $role", "Nicht nachgestellt: $($NotReplayed[$rel] ?? 'nicht eingetragen')", $verdictLine, $timeLine, '')
    foreach ($g in ($rows | Group-Object { & $kind $_ })) { $top += "- $($g.Name): $($g.Count)" }
    # Benutzer-Teil von Pfaden ersetzen (privacy_lint: Windows-Benutzerpfad); '<' ist kein Buchstabe, der Pfad bleibt lesbar.
    $cell = { param($s) $t = ([string]$s -replace '\|', '/' -replace '\s+', ' ' -replace '(?i)(\b[a-z]:[\\/]+users[\\/]+|(?<![a-z0-9_./~-])/(mnt/)?[a-z][\\/]+users[\\/]+|/home/)[^\\/\s"''<]+', '${1}<name>'); $t.Substring(0, [Math]::Min(140, $t.Length)) }
    $full = @($top + '' + '| Zeit | Protokoll | Werkzeug | Art | alt | neu | Aufruf |' + '|---|---|---|---|---|---|---|')
    $short = @($top + '' + 'Datenschutz: Spalten alt, neu und Aufruf weggelassen (privacy_lint meldet einen Fund oder lief nicht).' + '' + '| Zeit | Protokoll | Werkzeug | Art |' + '|---|---|---|---|')
    foreach ($r in $rows) {
        $front = "| $(([datetime]$r.at).ToLocalTime().ToString('MM-dd HH:mm')) | $([IO.Path]::GetFileName($r.file).Substring(0, 8)) | $($r.tool) | $(& $kind $r) |"
        $full += "$front $($r.old.D) $(& $cell $r.old.R) | $($r.new.D) $(& $cell $r.new.R) | $(& $cell $r.excerpt) |"
        $short += $front
    }
    # Der Bericht entsteht erst im Arbeitsordner; in .local landet er nur in einer Fassung, die privacy_lint nicht beanstandet.
    $draft = Join-Path $work 'report.md'; [IO.File]::WriteAllLines($draft, [string[]]$full, $Utf8)
    $lint = Join-Path $repo 'scripts\privacy_lint.ps1'; $clean = $false
    if (Test-Path -LiteralPath $lint) { & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $lint -TextFile $draft *> $null; $clean = $LASTEXITCODE -eq 0 }
    [IO.File]::WriteAllLines($report, [string[]]$(if ($clean) { $full } else { $short }), $Utf8)
    Write-Host "$events Aufrufe geprobt, $($rows.Count) verschieden." -ForegroundColor $(if ($rows.Count) { 'Yellow' } else { 'Green' })
    foreach ($g in ($rows | Group-Object { & $kind $_ })) { Write-Host "  $($g.Name): $($g.Count)" }
    Write-Host $verdictLine
    Write-Host $timeLine
    Write-Host "Bericht: $report"

    if (-not $Head -and -not $Until) {
        $files = $stampFiles
        # Eine Datei fuer alle Worktrees: ersetzt wird nur der Eintrag derselben Sperre aus demselben Worktree, Abgelaufenes faellt weg.
        $old = [datetime]::UtcNow.AddHours(-24)
        $entries = @(Read-Stamp $StampFile | Where-Object { ($_.hook -ne $rel -or [string]$_.tree -ne $repo) -and (ConvertTo-StampUtc $_.at) -gt $old })
        $entries += [pscustomobject]@{ hook = $rel; tree = $repo; at = [datetime]::UtcNow.ToString('o'); base = $Base; events = $events; diffs = $rows.Count; report = $report; files = $files
                                       state = "Kopie vom $copyTime, Rolle: $role"; notReplayed = [string]$NotReplayed[$rel] }
        New-Item -ItemType Directory -Force (Split-Path $StampFile -Parent) | Out-Null
        [IO.File]::WriteAllText($StampFile, (@{ entries = $entries } | ConvertTo-Json -Depth 6), $Utf8)
        Write-Host "Vermerk fuer den Commit-Haken: $StampFile"
    }
    exit 0
} catch {
    Write-Host "hook_replay: $($_.Exception.Message)" -ForegroundColor Red; exit 1
} finally {
    foreach ($d in $made) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}
