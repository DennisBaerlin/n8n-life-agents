#Requires -Version 7.6
# session_watch.ps1 -- Lagebild der Leitung: Lebt jede Unter-Session, und macht sie Fortschritt?
# Beobachtet unarchivierte Sessions, die ein Register .claude/sprint/s*.json als laufend fuehrt oder deren spawnedFrom die
# angemeldete Leitung ist (.claude/sprint/lead.json).
# Quellen in Rangfolge: Status-Zettel <Haupt-Checkout>/.claude/session-status/<cliSessionId>.json -> Herzschlag
# %TEMP%\run_watched\<cliSessionId|worktree>\<name>.beat.json/.exit.json -> Rueckfall (Prozessbaum, Transkript, tasks-Ausgabe).
# Zustaende und Fristen: scripts/lib/session_watch.ps1. Nur lesend; schreibt allein die eigene Rueckfall-Zustandsdatei
# unter %TEMP%. Ausgabe ohne Pfade, Befehlszeilen und Adressen; Titel nur mit -Titles.
# Hinweis "Modus X (Leitung Y)": Berechtigungs-Modus laut Status-Zettel weicht von dem im Zettel der Leitung ab.
#
# Usage:  .\scripts\dev\session_watch.ps1 [-Titles] [-Ci]                  einmal die Tabelle
#         pwsh -NoProfile -File scripts/dev/session_watch.ps1 -Follow     fuer das Monitor-Werkzeug: Tabelle, danach
#                                                                         eine Zeile je Zustandswechsel
#         Weitere Parameter (Quellen-Ordner, -ProcessFile) nur fuer den Test: scripts/dev/session_watch_test.ps1.
#         Braucht git; -Ci braucht den GitHub-Zugang aus dem Git-Credential-Store.
# Exit-Code = Anzahl Sessions in tot/blocked/rot/still; 255 = Skriptfehler.
param(
    [switch]$Follow, [switch]$Ci, [switch]$Titles,
    [int]$StillMinutes = 10, [int]$ExternalMinutes = 20, [int]$GraceMinutes = 3, [int]$RestMinutes = 60,
    [int]$IntervalSeconds = 20, [int]$MaxIterations = 0,
    [string]$AppRoot, [string]$SprintDir, [string]$StatusDir, [string]$RunRoot, [string]$TasksRoot,
    [string]$ProjectsRoot, [string]$ProcessFile, [string]$StateFile, [int]$TailBytes = 1MB
)

$ErrorActionPreference = 'Stop'
# Exit 255 trennt einen Skriptfehler von der Zahl auffaelliger Sessions.
trap { Write-Host "FEHLER  $(Get-SafeText "$_" 200)" -ForegroundColor Red; exit 255 }
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\session_watch.ps1')

if (-not ($SprintDir -and $StatusDir -and $StateFile)) {
    # Haupt-Checkout auch aus einem Worktree: --git-common-dir zeigt auf <Haupt-Checkout>\.git.
    $main = Split-Path -Parent ((git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir).Trim())
    if (-not $SprintDir) { $SprintDir = Join-Path $main '.claude\sprint' }
    if (-not $StatusDir) { $StatusDir = Join-Path $main '.claude\session-status' }
    if (-not $StateFile) {
        $sha = [Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($main.ToLowerInvariant()))
        $StateFile = Join-Path ([IO.Path]::GetTempPath()) ('session_watch_' + (($sha[0..3] | ForEach-Object { $_.ToString('x2') }) -join '') + '.json')
    }
}
if (-not $AppRoot) { $AppRoot = Join-Path $env:LOCALAPPDATA 'Claude-Data\claude_*\claude-code-sessions' }
if (-not $RunRoot) { $RunRoot = Join-Path ([IO.Path]::GetTempPath()) 'run_watched' }
if (-not $TasksRoot) { $TasksRoot = Join-Path ([IO.Path]::GetTempPath()) 'claude' }
if (-not $ProjectsRoot) { $ProjectsRoot = Join-Path $env:USERPROFILE '.claude\projects' }

# Liest nur das Dateiende (Transkripte und Ausgaben werden hunderte MB gross); die angeschnittene erste Zeile faellt weg.
function Get-TailLines([string]$path, [long]$bytes) {
    $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
        $start = [Math]::Max(0, $fs.Length - $bytes); $fs.Position = $start
        $buf = New-Object byte[] ($fs.Length - $start); [void]$fs.Read($buf, 0, $buf.Length)
    } finally { $fs.Dispose() }
    $lines = [Text.Encoding]::UTF8.GetString($buf) -split "`n"
    if ($start -gt 0) { $lines = $lines | Select-Object -Skip 1 }
    $lines
}

# Ein halb geschriebener oder kaputter Zettel ist keine Aussage, kein Abbruch.
function Read-JsonFile([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { [IO.File]::ReadAllText($path) | ConvertFrom-Json } catch { $null }
}

# Anmeldung und Register wie scripts/lib/session_role.ps1; ein kaputtes Register zaehlt hier nur nicht mit.
function Get-RunningIds([string]$dir) {
    $files = @(Get-ChildItem -LiteralPath $dir -File -Filter 's*.json' -ErrorAction SilentlyContinue)
    @(foreach ($f in $files) { (Read-JsonFile $f.FullName).pakete | Where-Object { $_ -and "$($_.state)" -ceq 'laeuft' -and $_.session } | ForEach-Object { [string]$_.session } })
}

# App-Session-Dateien: internes Format ohne Zusage, daher nur die genannten Felder; sie enthalten auch Privates.
function Get-ObservedSessions {
    $lead = [string](Read-JsonFile (Join-Path $SprintDir 'lead.json')).id
    $subs = @{}
    foreach ($id in (Get-RunningIds $SprintDir)) { $subs[$id] = $true }
    $since = (Get-Date).AddHours(-48)
    $files = @(Get-ChildItem -Path (Join-Path $AppRoot '*\*\local_*.json') -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $since } | Sort-Object LastWriteTime -Descending)
    $script:unreadable = 0
    $script:leadCli = ''
    $seen = @{}
    foreach ($f in $files) {
        $o = Read-JsonFile $f.FullName
        if (-not $o -or -not $o.sessionId) { $script:unreadable++; continue }
        $id = [string]$o.sessionId
        # Die Leitung wird nicht beobachtet; ihr Zettel liefert nur den Vergleichs-Modus.
        if ($id -eq $lead -and -not $script:leadCli) { $script:leadCli = [string]$o.cliSessionId }
        if ($seen.ContainsKey($id) -or $id -eq $lead) { continue }
        $seen[$id] = $true
        if ($o.isArchived) { continue }
        if (-not ($subs.ContainsKey($id) -or ($lead -and $o.spawnedFrom.sessionId -eq $lead))) { continue }
        if ($o.worktreePath -and -not (Test-Path -LiteralPath $o.worktreePath)) { continue }
        $name = [string]$o.worktreeName
        if (-not $name) { $name = $id.Substring(0, [Math]::Min(14, $id.Length)) }
        @{
            id = $id; cli = [string]$o.cliSessionId; worktree = (Get-SafeText $name 40); path = [string]$o.worktreePath
            branch = [string]$o.branch; title = (Get-SafeText ([string]$o.title) 50)
            createdAt = (ConvertTo-WatchTime $o.createdAt); edgeAt = (ConvertTo-WatchTime $o.lastTurnEdgeAt)
        }
    }
}

function Get-ProcessSnapshot {
    if ($ProcessFile) {
        $raw = Read-JsonFile $ProcessFile
        return @($raw | Where-Object { $_ } | ForEach-Object {
            [pscustomobject]@{ ProcessId = [int]$_.ProcessId; ParentProcessId = [int]$_.ParentProcessId; Name = $_.Name
                ExecutablePath = $_.ExecutablePath; CommandLine = $_.CommandLine; Started = (ConvertTo-WatchTime $_.CreationDate); Cpu = [double]$_.Cpu } })
    }
    @(Get-CimInstance Win32_Process | Where-Object { $_.CreationDate } | ForEach-Object {
        [pscustomobject]@{ ProcessId = [int]$_.ProcessId; ParentProcessId = [int]$_.ParentProcessId; Name = $_.Name
            ExecutablePath = $_.ExecutablePath; CommandLine = $_.CommandLine; Started = $_.CreationDate.ToUniversalTime()
            Cpu = ($_.UserModeTime + $_.KernelModeTime) / 1e7 } })
}

function Get-Note($s) {
    if (-not $s.cli) { return $null }
    $o = Read-JsonFile (Join-Path $StatusDir "$($s.cli).json")
    if (-not $o -or -not $o.state) { return $null }
    @{ state = [string]$o.state; since = (ConvertTo-WatchTime $o.since); lastBeat = (ConvertTo-WatchTime $o.last_beat)
        mode = $(if ([string]$o.mode -match '^[A-Za-z]{1,24}$') { [string]$o.mode } else { '' })
        bg = @($o.bg | Where-Object { $_.name } | ForEach-Object { Get-SafeText ([string]$_.name) 40 }) }
}

# Die Huelle legt unter der Session-Kennung ab, ohne Zettel unter dem Worktree-Namen.
function Get-Runs($s) {
    foreach ($key in @($s.cli, $s.worktree)) {
        if (-not $key) { continue }
        $dir = Join-Path $RunRoot $key
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.beat.json' -File -ErrorAction SilentlyContinue)) {
            $b = Read-JsonFile $f.FullName
            if (-not $b) { continue }
            $name = $f.Name.Substring(0, $f.Name.Length - '.beat.json'.Length)
            $e = Read-JsonFile (Join-Path $dir "$name.exit.json")
            $code = $null; $ended = $null
            if ($e -and $null -ne $e.exit_code) { $code = [int]$e.exit_code; $ended = ConvertTo-WatchTime $e.finished }
            @{ name = (Get-SafeText $name 30); step = (Get-SafeText ([string]$b.last_line_kurz) 40); started = (ConvertTo-WatchTime $b.started)
                lastOutput = (ConvertTo-WatchTime $b.last_output); expectUntil = (ConvertTo-WatchTime $b.expect_until)
                alive = (ConvertTo-WatchTime $b.alive); exitCode = $code; ended = $ended }
        }
    }
}

# Rueckfall fuer Laeufe ohne Huelle: Nur die Schlusszeile ist verlaesslich, Schreibzeit und letzter Eintrag taeuschen.
function Get-TaskExit($s) {
    if (-not $s.cli) { return $null }
    $f = @($script:taskDirs[$s.cli] | Where-Object { $_ } | ForEach-Object {
        Get-ChildItem -LiteralPath (Join-Path $_ 'tasks') -Filter '*.output' -File -ErrorAction SilentlyContinue }) |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $f) { return $null }
    $last = @(Get-TailLines $f.FullName 4096 | Where-Object { $_.Trim() }) | Select-Object -Last 1
    if ($last -match '^\[exited with code (-?\d+)\]\s*$') { return [int]$Matches[1] }
    $null
}

function Get-Transcript($s) {
    if (-not $s.cli) { return $null }
    $f = @($script:projectDirs | ForEach-Object { $path = [IO.Path]::Combine($_, "$($s.cli).jsonl"); if ([IO.File]::Exists($path)) { Get-Item -LiteralPath $path } }) |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $f) { return $null }
    @{ at = $f.LastWriteTime.ToUniversalTime(); pending = (Get-PendingToolUse @(Get-TailLines $f.FullName $TailBytes)) }
}

function Get-Commit([string]$path) {
    if (-not $path -or -not (Test-Path -LiteralPath (Join-Path $path '.git'))) { return '-' }
    $h = git -C $path rev-parse --short HEAD 2>$null
    if ($h) { "$h".Trim() } else { '-' }
}

# Ein Abruf fuer alle Branches; je Workflow zaehlt der juengste Lauf.
function Get-CiByBranch {
    . (Join-Path $PSScriptRoot '..\lib\github_runs.ps1')
    $result = @{}; $done = @{}
    foreach ($r in @(Get-WorkflowRuns 'per_page=100' | Sort-Object created_at -Descending)) {
        $k = "$($r.head_branch)|$($r.name)"
        if ($done.ContainsKey($k)) { continue }
        $done[$k] = $true
        if (-not $result.ContainsKey($r.head_branch)) { $result[$r.head_branch] = @{ red = ''; text = 'ok' } }
        if (@('failure', 'timed_out', 'startup_failure') -contains $r.conclusion) {
            $result[$r.head_branch] = @{ red = "CI $(Get-SafeText $r.name 30)"; text = "$(Get-SafeText $r.name 30) rot" }
        } elseif ($r.status -ne 'completed' -and -not $result[$r.head_branch].red) { $result[$r.head_branch].text = 'läuft' }
    }
    $result
}

function Read-History {
    $h = @{}
    $o = Read-JsonFile $StateFile
    if ($o -and $o.sessions) {
        foreach ($p in $o.sessions.PSObject.Properties) {
            $pids = @{}
            if ($p.Value.pids) { foreach ($q in $p.Value.pids.PSObject.Properties) { $pids[$q.Name] = [double]$q.Value } }
            $h[$p.Name] = @{ activity = (ConvertTo-WatchTime $p.Value.activity); pids = $pids }
        }
    }
    $h
}

# Eine Platzhalter-Suche je Session ueber alle Ordner kostet Sekunden; darum einmal je Durchlauf indizieren.
function Update-DirectoryIndex {
    $script:taskDirs = @{}
    if ([IO.Directory]::Exists($TasksRoot)) {
        foreach ($d in [IO.Directory]::GetDirectories($TasksRoot)) {
            try { foreach ($sub in [IO.Directory]::GetDirectories($d)) { $k = [IO.Path]::GetFileName($sub); $script:taskDirs[$k] = @($script:taskDirs[$k]) + $sub } } catch { continue }
        }
    }
    $script:projectDirs = @()
    if ([IO.Directory]::Exists($ProjectsRoot)) { $script:projectDirs = [IO.Directory]::GetDirectories($ProjectsRoot) }
}

function Get-Rows($history, $ciRuns) {
    $now = (Get-Date).ToUniversalTime()
    $limits = @{ still = $StillMinutes; external = $ExternalMinutes; grace = $GraceMinutes; rest = $RestMinutes }
    Update-DirectoryIndex
    $sessions = @(Get-ObservedSessions)
    $procs = @(Get-ProcessSnapshot)
    $cli = Resolve-CliProcesses $sessions $procs
    $leadNote = Get-Note @{ cli = $script:leadCli }
    $leadMode = if ($leadNote) { $leadNote.mode } else { '' }
    $next = @{}
    $rows = foreach ($s in $sessions) {
        $note = Get-Note $s
        $runs = @(Get-Runs $s)
        $match = $cli[$s.id]
        $work = $null; $activity = $null
        if ($match -and $match.proc) { $work = Get-ProcessWork $match.proc $procs }
        if ($work) {
            $activity = Update-ProcessActivity $history[$s.id] $work.pids $now
            $next[$s.id] = @{ activity = $activity.activity.ToString('o'); pids = $work.pids }
        }
        # Transkript nur ohne Zettel: Mit Zettel ist es kein Lebenszeichen, und es ist die teuerste Quelle.
        $transcript = $null
        if (-not $note) { $transcript = Get-Transcript $s }
        $taskExit = $null
        if (-not $runs.Count) { $taskExit = Get-TaskExit $s }
        $ciInfo = $null
        if ($ciRuns -and $s.branch) { $ciInfo = $ciRuns[$s.branch] }

        $in = @{
            note = $note; runs = $runs; work = $work; activity = $activity; createdAt = $s.createdAt; edgeAt = $s.edgeAt
            cliPossible = ($match -and $match.possible); pending = ''; transcriptAt = $null; ciRed = ''
        }
        if ($transcript) { $in.pending = $transcript.pending; $in.transcriptAt = $transcript.at }
        if ($ciInfo) { $in.ciRed = $ciInfo.red }
        $state = Get-SessionState $in $limits $now

        $hint = @()
        if (-not $s.cli) { $hint += 'Quelle unlesbar (cliSessionId)' }
        elseif (-not $note) { $hint += 'Hooks fehlen' }
        if ($match -and -not $match.proc -and $match.possible) { $hint += 'Prozess ohne Zuordnung' }
        # Laut Werkzeug-Beschreibung haelt eine Session in anderem Modus Nachrichten anderer Sessions zur Freigabe zurueck.
        if ($note -and $note.mode -and $leadMode -and $note.mode -ne $leadMode) { $hint += "Modus $($note.mode) (Leitung $leadMode)" }

        $lastRun = '-'
        $ended = $runs | Where-Object { $null -ne $_.exitCode } | Sort-Object { $_.ended } -Descending | Select-Object -First 1
        if ($ended) { $lastRun = "$($ended.name) Exit $($ended.exitCode)" }
        elseif ($null -ne $taskExit) { $lastRun = "Task Exit $taskExit" }

        $sinceText = '?'
        if ($null -ne $state.minutes) { $sinceText = "$($state.minutes) min" }
        $ciText = '-'
        if ($ciInfo) { $ciText = $ciInfo.text }
        @{ id = $s.id; worktree = $s.worktree; state = $state.state; label = $state.label; key = $state.key; since = $sinceText
            step = $state.step; run = $lastRun; commit = (Get-Commit $s.path); ci = $ciText; hint = ($hint -join ', '); title = $s.title }
    }
    ConvertTo-Json -InputObject @{ sessions = $next } -Depth 5 | ForEach-Object { [IO.File]::WriteAllText($StateFile, $_, (New-Object Text.UTF8Encoding($false))) }
    $order = @{ 'tot' = 0; 'blocked' = 1; 'rot' = 2; 'still' = 3; 'wartet-extern' = 4; 'arbeitet' = 5; 'fertig' = 6; 'ohne Zettel' = 7; 'ruht' = 8 }
    @($rows | Sort-Object { $order[$_.state] }, { $_.worktree })
}

function Write-Table($rows) {
    Format-WatchTable $rows -Ci:$Ci -Titles:$Titles
    if (-not @($rows).Count) { 'Keine beobachtete Unter-Session.' }
    if ($script:unreadable) { "Quelle unlesbar: $($script:unreadable) App-Datei(en)." }
}

$ciRuns = $null
if ($Ci) { $ciRuns = Get-CiByBranch }
$rows = @(Get-Rows (Read-History) $ciRuns)
Write-Table $rows

if (-not $Follow) {
    exit @($rows | Where-Object { @('tot', 'blocked', 'rot', 'still') -contains $_.state }).Count
}

$iteration = 1
$ciAt = Get-Date
$lastError = ''
while (-not $MaxIterations -or $iteration -lt $MaxIterations) {
    [Console]::Out.Flush()
    Start-Sleep -Seconds $IntervalSeconds
    $iteration++
    try {
        if ($Ci -and ((Get-Date) - $ciAt).TotalSeconds -ge 60) { $ciRuns = Get-CiByBranch; $ciAt = Get-Date }
        $current = @(Get-Rows (Read-History) $ciRuns)
        Compare-WatchRows $rows $current (Get-Date).ToUniversalTime()
        $rows = $current
        $lastError = ''
    } catch {
        # Ein Aussetzer einer Quelle beendet die Beobachtung nicht; dieselbe Meldung kommt nur einmal.
        $message = Get-SafeText "$_" 200
        if ($message -ne $lastError) { "FEHLER  $message"; $lastError = $message }
    }
}
exit 0
