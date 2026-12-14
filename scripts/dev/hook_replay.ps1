#Requires -Version 7.6
# hook_replay.ps1 -- probt eine geaenderte Sperre (Hook) an den echten Aufrufen der letzten Tage, bevor sie gilt: Jeder passende
# Werkzeug-Aufruf (PreToolUse) bzw. jedes Zug-Ende (Stop) aus den lokalen Gespraechs-Protokollen laeuft durch die alte Fassung
# (-Base, Standard HEAD) und die neue (Arbeitsbaum oder -Head); gemeldet wird jeder Fall, den beide verschieden entscheiden
# (neu abgelehnt, neu durchgelassen, anderer Grund). Ob ein neuer Treffer ein Fehlalarm ist, entscheidet der Owner; das Skript
# aendert keine Sperre. Grund: Sperren mit ausgedachten Testfaellen zeigten Fehlalarme erst im Betrieb (Wache, Uebergabe, Sprint-Ende).
#
# Wie echt: Die Sperre bekommt dieselbe Hook-Eingabe wie damals; ihr Protokoll ist ein Ausschnitt der letzten -Lines Zeilen bis zum
# Aufruf, alle Zeitstempel darin auf "jetzt" verschoben (Sperren rechnen Fristen mit Get-Date; ohne Verschieben saehe jede Wache
# von damals abgelaufen aus). Lange Werkzeug-Ergebnisse werden im Ausschnitt gekuerzt. Den Ausschnitt gibt es nur, wenn die alte
# oder neue Fassung ihn lesen kann (Test-ReadsTranscript): sein Schreiben kostet ein Vielfaches der Sperre selbst. Sperren, die nach dem heutigen Zustand
# entscheiden (Fenster, Push-Sperre, Stempel), sehen fuer alt und neu denselben Zustand: der Vergleich zeigt nur die Logik-Aenderung.
# Die Session-Kennung ist die der Leitung (scripts/lib/session_role.ps1, im Uebergang aus Anmeldung oder alter Leitungs-Datei;
# ohne beide eine erfundene, dann gilt keine Session als Leitung); nur-Leitungs-Sperren (Adapter LeadOnly) laufen nur
# ueber Protokolle einer Leitung (Titel [Leitung] oder register_sub_session.ps1 -Lead darin).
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
#         -ProjectsDir, -StampFile, -Staged nur fuer den Test (scripts/dev/hook_replay_test.ps1).
# Bericht: .local/hook_replay/<hook>-<Zeit>.md im Haupt-Checkout (lokal, nie ins Repo: enthaelt Befehlstexte aus den Protokollen).
# Exit-Code 0 = gelaufen (auch mit Unterschieden) bzw. -Check frei; 1 = Fehlbedienung, Fehler oder -Check gesperrt.
param(
    [string]$Hook, [string]$Base = 'HEAD', [string]$Head, [int]$Days = 14, [string]$Until, [int]$Lines = 600, [int]$Workers = 6,
    [switch]$Check, [switch]$List, [string]$ProjectsDir, [string]$StampFile, [string[]]$Staged,
    # Arbeitsprozess (vom Skript selbst gestartet)
    [string]$WorkerJob, [string]$WorkerOut
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = New-Object System.Text.UTF8Encoding($false)

# Adapter: wie die Sperre aufgerufen wird. Tools = Werkzeug-Namen (PreToolUse) oder 'Stop'; Call = Param (-HookInput/-Json, im
# Arbeitsprozess per &), Transcript (answer_guard -Transcript <ausschnitt> -Force) oder Stdin (eigener Prozess je Aufruf, langsam);
# Match = Vorfilter auf die Hook-Eingabe (nur Aufrufe, die die Sperre ueberhaupt prueft).
$shell = '^(Bash|PowerShell)$'
$Adapters = [ordered]@{
    '.claude/hooks/enforce_wait_bound.ps1'    = @{ Tools = '^(Bash|PowerShell|Monitor|ScheduleWakeup)$'; Call = 'Param:HookInput'; LeadOnly = $true; Match = '"run_in_background":\s*true|"tool_name":\s*"(Monitor|ScheduleWakeup)"' }
    '.claude/hooks/enforce_no_push.ps1'       = @{ Tools = $shell; Call = 'Param:HookInput' }
    '.claude/hooks/enforce_owner_rules.ps1'   = @{ Tools = $shell; Call = 'Param:HookInput' }
    '.claude/hooks/dev_cycle_guard.ps1'       = @{ Tools = '^(Bash|PowerShell|Edit|Write|NotebookEdit)$'; Call = 'Param:HookInput' }
    '.claude/hooks/enforce_owner_window.ps1'  = @{ Tools = $shell; Call = 'Param:HookInput' }
    '.claude/hooks/enforce_app_window.ps1'    = @{ Tools = '^(Bash|PowerShell|Edit|Write|NotebookEdit)$'; Call = 'Param:HookInput' }
    '.claude/hooks/sprint_end_guard.ps1'      = @{ Tools = '^(Bash|PowerShell|Edit|Write|NotebookEdit|mcp__ccd_session_mgmt__set_session_title|mcp__ccd_session_mgmt__clear_session|mcp__ccd_session_mgmt__archive_session|mcp__ccd_sidebar__set_pinned)$'; Call = 'Param:HookInput'; LeadOnly = $true }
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
    'scripts/dev/sprint_end_stop.ps1'        ='entscheidet nach dem heutigen Stand, Tagebuch und Archiv, nicht nach dem Protokoll (Test: sprint_end_stop_test.ps1)'
}

function Get-MainRoot([string]$From) { return Split-Path -Parent ((git -C $From rev-parse --path-format=absolute --git-common-dir).Trim()) }
function Get-RepoRoot([string]$From) { return (git -C $From rev-parse --show-toplevel).Trim() }

# Dateien einer Sperre: das Skript und rekursiv alles, was es per `. (Join-Path $PSScriptRoot '...')` laedt, auch hinter `try {` oder `;`
# (Pfade relativ zum Repo). -AllRefs folgt zusaetzlich jedem `Join-Path $<var> '...ps1'` (aufgerufene Skripte, Laden ueber $repo),
# relativ zum Ordner der Datei und zum Repo.
function Get-HookFiles([string]$Root, [string]$Rel, [switch]$AllRefs) {
    $rx = if ($AllRefs) { "Join-Path\s+\`$\w+\s+'([^']+\.ps1)'" } else { "(?m)(?:^|[;{])\s*\.\s*\(\s*Join-Path\s+\`$PSScriptRoot\s+'([^']+\.ps1)'\s*\)" }
    $seen = [System.Collections.Generic.List[string]]::new(); $todo = [System.Collections.Generic.Queue[string]]::new(); $todo.Enqueue($Rel)
    while ($todo.Count) {
        $r = $todo.Dequeue(); if ($seen.Contains($r)) { continue }
        $abs = Join-Path $Root $r; if (-not (Test-Path -LiteralPath $abs -PathType Leaf)) { continue }
        $seen.Add($r)
        $dirs = @(Join-Path $Root (Split-Path $r -Parent)); if ($AllRefs) { $dirs += $Root }
        foreach ($m in [regex]::Matches([IO.File]::ReadAllText($abs), $rx)) {
            foreach ($dir in $dirs) {
                $p = [IO.Path]::GetFullPath((Join-Path $dir $m.Groups[1].Value))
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
    function Invoke-One([string]$Path, [string]$HookJson) {
        $buf = New-Object System.IO.StringWriter; $std = [Console]::Out; $res = ''; $err = ''
        try {
            switch -Regex ([string]$job.Call) {
                '^Param:(\w+)$' { $a = @{ $Matches[1] = $HookJson }; [Console]::SetOut($buf); $res = (& $Path @a 6>$null | Out-String) }
                '^Transcript$'  { [Console]::SetOut($buf); $res = (& $Path -Transcript $prefix -Force 6>$null | Out-String) }
                default         { $res = ($HookJson | & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $Path 2>$null | Out-String) }
            }
        } catch { $err = $_.Exception.Message } finally { [Console]::SetOut($std) }
        $text = ($buf.ToString() + $res).Trim()
        if ($err) { return @{ D = 'error'; R = $err } }
        $reason = ''
        try { $o = $text | ConvertFrom-Json; $reason = [string]($o.hookSpecificOutput.permissionDecisionReason ?? $o.reason) } catch { $reason = $text }
        if ($text -match '"permissionDecision"\s*:\s*"deny"') { return @{ D = 'deny'; R = $reason } }
        if ($text -match '"decision"\s*:\s*"block"') { return @{ D = 'block'; R = $reason } }
        return @{ D = 'allow'; R = '' }
    }
    function Compare-Event([datetime]$AtUtc, [string]$File, [string]$Tool, [string]$HookJson, [string]$Excerpt, [string]$Key) {
        $script:n++; $keys.WriteLine($Key)
        $o = Invoke-One $job.OldHook $HookJson
        $w = Invoke-One $job.NewHook $HookJson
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
# Unter einem Commit-Haken setzt git GIT_INDEX_FILE: `git worktree add` schrieb den alten Stand dann in den Index des Commits, und
# danach fehlten im Arbeitsbaum alle Dateien, die der alte Stand nicht kennt. -Check oben braucht diesen Index und laeuft davor.
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment

# Alte (und ggf. neue) Fassung als losgeloester Worktree desselben Repos: die Sperren finden Leitungs-Datei und Bibliotheken wie im Betrieb.
$made = @()
function New-RefTree([string]$Ref) {
    $d = Join-Path ([IO.Path]::GetTempPath()) ('hook_replay_wt_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    git -C $repo worktree add --detach --quiet $d $Ref 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "worktree fuer $Ref nicht angelegt" }
    $script:made += $d; return $d
}
$work = Join-Path ([IO.Path]::GetTempPath()) ('hook_replay_job_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    $oldRoot = New-RefTree $Base
    $newRoot = if ($Head) { New-RefTree $Head } else { $repo }
    $oldHook = Join-Path $oldRoot $rel; $newHook = Join-Path $newRoot $rel
    if (-not (Test-Path -LiteralPath $newHook)) { throw "$rel fehlt in der neuen Fassung" }
    New-Item -ItemType Directory -Force $work | Out-Null
    if (-not (Test-Path -LiteralPath $oldHook)) {
        Write-Host "$rel gibt es in $Base nicht: alt = nichts gesperrt."
        $oldHook = Join-Path $work 'allow.ps1'; [IO.File]::WriteAllText($oldHook, "param(`$HookInput, `$Json, `$Transcript, [switch]`$Force)`nexit 0`n", $Utf8)
    }

    . (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
    $sr = Get-SessionRole -MainRoot $main -SessionId ''
    $sid = if ($sr.Lead) { $sr.Lead } elseif ($sr.LeadIds.Count) { $sr.LeadIds[0] } else { 'local_hook_replay' }

    if (-not $ProjectsDir) {
        $slug = ($main -replace '[:\\/_.]', '-')
        $ProjectsDir = Join-Path $HOME '.claude\projects'
        $dirs = @(Get-ChildItem -LiteralPath $ProjectsDir -Directory | Where-Object { $_.Name -eq $slug -or $_.Name.StartsWith($slug + '-') })
    } else { $dirs = @(Get-Item -LiteralPath $ProjectsDir) }
    $cut = (Get-Date).AddDays(-$Days)
    $tr = @($dirs | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Filter '*.jsonl' -File } | Where-Object { $_.LastWriteTime -ge $cut })
    if ($ad.LeadOnly) { $tr = @($tr | Where-Object { Select-String -LiteralPath $_.FullName -Pattern 'set_session_title.{0,400}\[Leitung\]|register_sub_session\.ps1 -Lead' -Quiet }) }
    if (-not $tr.Count) { throw "keine Protokolle in $Days Tagen ($ProjectsDir)" }

    $excerpt = $ad.Call -eq 'Transcript' -or (Test-ReadsTranscript $oldRoot $rel) -or (Test-ReadsTranscript $newRoot $rel)

    # Gleich grosse Pakete nach Dateigroesse.
    $w = [Math]::Max(1, [Math]::Min($Workers, $tr.Count))
    $buckets = @(1..$w | ForEach-Object { @{ Size = 0L; Files = [System.Collections.Generic.List[string]]::new() } })
    foreach ($t in ($tr | Sort-Object Length -Descending)) { $b = $buckets | Sort-Object { $_.Size } | Select-Object -First 1; $b.Files.Add($t.FullName); $b.Size += $t.Length }
    New-Item -ItemType Directory -Force $work | Out-Null
    $procs = @()
    for ($i = 0; $i -lt $w; $i++) {
        $jf = Join-Path $work "job$i.json"; $of = Join-Path $work "out$i.jsonl"
        $job = @{ Files = @($buckets[$i].Files); Tools = $ad.Tools; Call = $ad.Call; Match = $ad.Match; OldHook = $oldHook; NewHook = $newHook
                  SessionId = $sid; Cwd = $newRoot; Excerpt = $excerpt; Lines = $Lines; Days = $Days; Until = $Until }
        [IO.File]::WriteAllText($jf, ($job | ConvertTo-Json -Depth 5), $Utf8)
        $procs += Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-WorkerJob', $jf, '-WorkerOut', $of) -NoNewWindow -PassThru
    }
    Write-Host "Probe $rel ($Base gegen $(if ($Head) { $Head } else { 'Arbeitsbaum' })): $($tr.Count) Protokolle, $w Arbeitsprozesse$(if (-not $excerpt) { ', ohne Protokoll-Ausschnitt (Sperre liest keinen)' }) ..."
    $procs | Wait-Process
    # Abgezweigte Sessions tragen den Verlauf ihrer Quelle mit: derselbe Aufruf steht in mehreren Protokollen und zaehlt einmal.
    $rows = @(); $seen = [System.Collections.Generic.HashSet[string]]::new(); $rowSeen = [System.Collections.Generic.HashSet[string]]::new()
    for ($i = 0; $i -lt $w; $i++) {
        $of = Join-Path $work "out$i.jsonl"
        if (-not (Test-Path $of)) { throw "Arbeitsprozess $i ohne Ergebnis" }
        foreach ($k in [IO.File]::ReadLines("$of.keys")) { [void]$seen.Add($k) }
        foreach ($l in [IO.File]::ReadAllLines($of, $Utf8)) { $o = $l | ConvertFrom-Json; if (-not $o.summary -and $rowSeen.Add([string]$o.key)) { $rows += $o } }
        if (-not ([IO.File]::ReadAllText($of) -match '"summary"')) { throw "Arbeitsprozess $i nicht zu Ende gelaufen" }
    }
    $events = $seen.Count
    $rows = @($rows | Sort-Object { [datetime]$_.at })
    $kind = { param($r) if ($r.old.D -eq 'allow' -and $r.new.D -ne 'allow') { 'neu abgelehnt' } elseif ($r.old.D -ne 'allow' -and $r.new.D -eq 'allow') { 'neu durchgelassen' } else { 'anderer Grund' } }

    $stamp = (Get-Date).ToString('yyyyMMdd-HHmm')
    $repDir = Join-Path $main '.local\hook_replay'; New-Item -ItemType Directory -Force $repDir | Out-Null
    $report = Join-Path $repDir ("{0}-{1}.md" -f ([IO.Path]::GetFileNameWithoutExtension($rel)), $stamp)
    $md = @("# Sperren-Probe $rel", '', "Alt: $Base, neu: $(if ($Head) { $Head } else { 'Arbeitsbaum' }). $($tr.Count) Protokolle, $Days Tage$(if ($Until) { " bis $Until" }), $events Aufrufe geprobt, $($rows.Count) verschieden.", '')
    foreach ($g in ($rows | Group-Object { & $kind $_ })) { $md += "- $($g.Name): $($g.Count)" }
    $md += ''; $md += '| Zeit | Protokoll | Werkzeug | Art | alt | neu | Aufruf |'; $md += '|---|---|---|---|---|---|---|'
    foreach ($r in $rows) {
        $cell = { param($s) $t = ([string]$s -replace '\|', '/' -replace '\s+', ' '); $t.Substring(0, [Math]::Min(140, $t.Length)) }
        $md += "| $(([datetime]$r.at).ToLocalTime().ToString('MM-dd HH:mm')) | $([IO.Path]::GetFileName($r.file).Substring(0, 8)) | $($r.tool) | $(& $kind $r) | $($r.old.D) $(& $cell $r.old.R) | $($r.new.D) $(& $cell $r.new.R) | $(& $cell $r.excerpt) |"
    }
    [IO.File]::WriteAllLines($report, [string[]]$md, $Utf8)
    Write-Host "$events Aufrufe geprobt, $($rows.Count) verschieden." -ForegroundColor $(if ($rows.Count) { 'Yellow' } else { 'Green' })
    foreach ($g in ($rows | Group-Object { & $kind $_ })) { Write-Host "  $($g.Name): $($g.Count)" }
    Write-Host "Bericht: $report"

    if (-not $Head -and -not $Until) {
        $files = [ordered]@{}; foreach ($hf in (Get-HookFiles $repo $rel)) { $files[$hf] = Get-FileHash1 $repo $hf }
        # Eine Datei fuer alle Worktrees: ersetzt wird nur der Eintrag derselben Sperre aus demselben Worktree, Abgelaufenes faellt weg.
        $old = [datetime]::UtcNow.AddHours(-24)
        $entries = @(Read-Stamp $StampFile | Where-Object { ($_.hook -ne $rel -or [string]$_.tree -ne $repo) -and (ConvertTo-StampUtc $_.at) -gt $old })
        $entries += [pscustomobject]@{ hook = $rel; tree = $repo; at = [datetime]::UtcNow.ToString('o'); base = $Base; events = $events; diffs = $rows.Count; report = $report; files = $files }
        New-Item -ItemType Directory -Force (Split-Path $StampFile -Parent) | Out-Null
        [IO.File]::WriteAllText($StampFile, (@{ entries = $entries } | ConvertTo-Json -Depth 6), $Utf8)
        Write-Host "Vermerk fuer den Commit-Haken: $StampFile"
    }
    exit 0
} catch {
    Write-Host "hook_replay: $($_.Exception.Message)" -ForegroundColor Red; exit 1
} finally {
    foreach ($d in $made) { git -C $repo worktree remove --force $d 2>&1 | Out-Null }
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}
