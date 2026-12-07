#Requires -Version 7.6
# wait_bound.ps1 -- die eine Erkennung "Wache" der Leit-Session, geteilt von .claude/hooks/enforce_wait_bound.ps1 (Sperre beim Start eines
# Hintergrund-Befehls) und scripts/lib/answer_guard.ps1 (Regel 3: was zaehlt als lebende Wache). Dot-sourcen. ASCII-only (Hook-Bibliothek).
# Warum: Eine Wache ohne Frist liess die Leitung lange schweigen. Als Wache mit Frist zaehlt nur, was seine Frist auf einer
# EIGENEN Uhr durchsetzt: scripts/dev/watch_bounded.ps1 (Starter) und scripts/check_ci_status.ps1 -Wait (laeuft als beaufsichtigtes
# Kind, beide scripts/lib/bounded_process.ps1). Ein Zahlenwert im Befehlstext (Schleife mal Sleep) zaehlt nie: die Dauer der Abfragen darin
# steht in keiner Rechnung. Test: scripts/dev/wait_bound_hook_test.ps1.
# Get-WaitCommandKind liefert Kind: 'bounded' (genau ein Aufruf eines der beiden Skripte, Frist <= 15 min im Skript erzwungen),
# 'session_watch' (genau scripts/dev/session_watch.ps1 -Follow, die benannte Ausnahme: laeuft absichtlich dauerhaft, weckt nur bei Ereignissen,
# ersetzt nie eine Wache), 'wait' (Wartemuster im Text, ohne Frist-Starter: abzulehnen), 'starter_work' (watch_bounded.ps1 mit einem
# -Command ohne Wartemuster: der Starter braeche Arbeit wie einen bezahlten Lauf nach hoechstens 15 min ab; keine Wache, abzulehnen)
# oder 'work' (alles andere, z. B. Bau, Suite, Push).
# Was nicht erkannt wird (ehrlich): zur Laufzeit zusammengesetzte Befehle ('gh ' + 'run watch' ohne iex), Wartezeit in einem Skript innerhalb
# des Repos oder ab der zweiten Verschachtelungsebene, Schleifen in anderen Programmen (python, node), was die Wache prueft (nur die Frist),
# Arbeit in einer Kette mit einem Wartebefehl im Starter ('Start-Sleep 5; & run.ps1' gilt als Wache; die Kette der Leitung mit
# check_ci_status und main_push_guard soll erlaubt bleiben).
$script:WaitMaxMinutes = 15
$script:WakeupMaxSeconds = 900
$script:WaitScanMaxBytes = 204800

# Wartemuster im Befehlstext, auch in Anfuehrungszeichen und Here-Strings (weit gefasst: lieber zu oft "Wache" als einmal zu wenig).
$script:WaitPatterns = [ordered]@{
    'gh run watch'                 = '(?i)\bgh\s+run\s+watch\b'
    'gh ... --watch'               = '(?i)\bgh\s[^\r\n;|]*--watch\b'
    'check_ci_status -Wait'        = '(?i)check_ci_status(?:\.ps1)?[^\r\n;|]*\s-Wait\b'
    'githubstatus'                 = '(?i)githubstatus'
    'Start-Sleep'                  = '(?i)\bStart-Sleep\b'
    'sleep'                        = '(?i)(?<![\w.\\/-])sleep(?![\w-])'
    'Windows-timeout'              = '(?i)\btimeout(?:\.exe)?\s+[/]t\b'
    'Wait-Process/-Job/-Event'     = '(?i)\bWait-(?:Process|Job|Event|Debugger)\b|\bReceive-Job\b[^\r\n;|]*-Wait\b'
    'Get-Content -Wait / tail -f'  = '(?i)\bGet-Content\b[^\r\n;|]*\s-Wait\b|\btail\s+-[a-z]*f\b'
    'Endlosschleife'               = '(?i)\bwhile\s*\(\s*(?:\$true|1|true)\s*\)|\bwhile\s+(?:true|:)\s*[;\r\n]|\bfor\s*\(\s*;\s*;\s*\)|\buntil\b'
    'nicht pruefbar (-EncodedCommand/iex)' = '(?i)(?:^|\s)-(?:EncodedCommand|enc|ec)\s+\S{16,}|\bInvoke-Expression\b|(?<![\w-])iex(?![\w-])'
}

# Die Skripte, die ihre Frist selbst durchsetzen (und darum nie als Wartecode eines Skripts gelesen werden: sie enthalten Sleep).
$script:WaitStarterNames = @('watch_bounded.ps1', 'check_ci_status.ps1', 'session_watch.ps1', 'bounded_process.ps1', 'ci_wait.ps1')

function Get-WaitQuoteParts {
    $q1 = "'(?:[^']|'')*'"            # einfach gequotet (Zeilenumbruch erlaubt)
    $q2 = '"[^"`$]*"'                 # doppelt gequotet ohne $ und Backtick: dort liefe der Text schon VOR dem Starter
    $bare = '[^\s;&|<>(){}`$''"]+'
    return @{ q1 = $q1; q2 = $q2; arg = "(?:$q1|$q2|$bare)"; pre = "(?:(?:Set-Location|cd|sl)\s+(?:$q1|$q2|[^\s;&|]+)\s*(?:;|&&)\s*)?" }
}

# Genau ein Aufruf von <tool>.ps1 (optional nach Set-Location/cd ...;), danach nur einfache Argumente: keine zweite Anweisung, keine
# Umleitung, kein $( ) im Befehlstext. Rueckgabe: Match (Gruppen tool, args) oder $null.
function Get-WaitSingleCall([string]$Cmd, [string]$Tools) {
    $p = Get-WaitQuoteParts
    $runner = '(?:&\s*|pwsh(?:\.exe)?\s+(?:-NoProfile\s+|-NonInteractive\s+|-ExecutionPolicy\s+\w+\s+)*-File\s+)?'
    $path = "(?:'[^']*?(?<t1>$Tools)\.ps1'|`"[^`"`$``]*?(?<t2>$Tools)\.ps1`"|[^\s;&|'`"<>(){}``$]*?(?<t3>$Tools)\.ps1)"
    $rx = "^\s*$($p.pre)$runner$path(?<args>(?:\s+$($p.arg))*)\s*$"
    $m = [regex]::Match($Cmd, $rx, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $m.Success) { return $null }
    $tool = foreach ($g in 't1', 't2', 't3') { if ($m.Groups[$g].Success) { $m.Groups[$g].Value; break } }
    return [pscustomobject]@{ Tool = ([string]$tool).ToLowerInvariant(); Args = $m.Groups['args'].Value }
}

# Frist-Zahlen im Argumenttext (-MaxMinutes/-TimeoutMin): jede muss eine Zahl bis 15 sein.
function Test-WaitMaxMinutesArgs([string]$ArgText) {
    foreach ($m in [regex]::Matches($ArgText, "(?i)(?<![\w-])-(?:MaxMinutes|TimeoutMin)(?::|\s+)\s*['`"]?([^\s'`"]*)")) {
        $v = 0.0
        if (-not [double]::TryParse(($m.Groups[1].Value -replace ',', '.'), [System.Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$v)) { return "Frist '$($m.Groups[1].Value)' ist keine Zahl" }
        if ($v -gt $script:WaitMaxMinutes -or $v -le 0) { return "Frist $v min liegt ausserhalb 0 bis $($script:WaitMaxMinutes) min" }
    }
    return ''
}

# Wartemuster im Text; $Label nennt die Quelle (Befehl oder Skriptdatei).
function Get-WaitPatternHits([string]$Text, [string]$Label = 'Befehl') {
    foreach ($k in $script:WaitPatterns.Keys) { if ($Text -match $script:WaitPatterns[$k]) { "$Label enthaelt '$k'" } }
}

# Skripte, die der Befehl aufruft und die AUSSERHALB der Repo-Baeume liegen (Scratchpad, Temp): ihr Inhalt wird einmal mitgelesen. Repo-Skripte
# sind geprueft und enthalten oft ein Sleep, ohne eine Wache zu sein.
function Get-WaitScriptHits([string]$Cmd, [string]$BaseDir, [string[]]$RepoRoots) {
    $seen = @{}
    foreach ($m in [regex]::Matches($Cmd, "(?i)[^\s'`"`;|&<>()=,]+\.(?:ps1|sh|bat|cmd)\b")) {
        $tok = $m.Value
        if ($script:WaitStarterNames -contains ([System.IO.Path]::GetFileName($tok))) { continue }
        $full = $null
        try {
            if ([System.IO.Path]::IsPathRooted($tok)) { $full = $tok } elseif ($BaseDir) { $full = Join-Path $BaseDir $tok }
            if (-not $full -or -not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            $full = (Resolve-Path -LiteralPath $full).Path
        } catch { continue }
        if ($seen.ContainsKey($full)) { continue }; $seen[$full] = 1
        $inRepo = $false
        foreach ($r in @($RepoRoots | Where-Object { $_ })) { $rr = $r.TrimEnd('\', '/'); if ($full.StartsWith($rr + '\', [StringComparison]::OrdinalIgnoreCase) -or $full.StartsWith($rr + '/', [StringComparison]::OrdinalIgnoreCase)) { $inRepo = $true; break } }
        if ($inRepo) { continue }
        if ((Get-Item -LiteralPath $full).Length -gt $script:WaitScanMaxBytes) { "Skript $([System.IO.Path]::GetFileName($full)) ist zu gross zum Pruefen (ueber 200 KB)"; continue }
        $text = [System.IO.File]::ReadAllText($full)
        Get-WaitPatternHits $text "Skript $([System.IO.Path]::GetFileName($full))"
    }
}

# Text des -Command (auch Kurzform -Com...) von watch_bounded.ps1 (einfach gequotet mit verdoppeltem ', doppelt gequotet oder ein Wort);
# $null, wenn keins da ist (auch positional: dann gilt er als Arbeit, die Meldung verlangt -Command). '' liest sich nach PowerShell-Art,
# auch im Bash-Werkzeug.
function Get-WaitStarterCommand([string]$ArgText) {
    $p = Get-WaitQuoteParts
    $m = [regex]::Match($ArgText, "(?i)(?<![\w-])-C(?:o(?:m(?:m(?:a(?:n(?:d)?)?)?)?)?)?(?::|\s+)\s*(?<v>$($p.arg))")
    if (-not $m.Success) { return $null }
    $v = $m.Groups['v'].Value
    if ($v.Length -ge 2 -and $v[0] -eq "'" -and $v[-1] -eq "'") { return $v.Substring(1, $v.Length - 2).Replace("''", "'") }
    if ($v.Length -ge 2 -and $v[0] -eq '"' -and $v[-1] -eq '"') { return $v.Substring(1, $v.Length - 2) }
    return $v
}

# Hauptfunktion. $BaseDir = Arbeitsordner des Aufrufs (fuer relative Skriptpfade), $RepoRoots = Repo-Baeume (Skripte dort werden nicht gelesen),
# -NoScan = Skriptdateien nicht lesen (nur fuer die Frage 'bounded?' in answer_guard).
function Get-WaitCommandKind([string]$Cmd, [string]$BaseDir = '', [string[]]$RepoRoots = @(), [switch]$NoScan) {
    $res = { param($k, $why) [pscustomobject]@{ Kind = $k; Reason = $why } }
    if (-not $Cmd -or -not $Cmd.Trim()) { return (& $res 'work' '') }
    $sw = Get-WaitSingleCall $Cmd 'session_watch'
    if ($sw -and $sw.Args -match '(?i)(?<![\w-])-Follow(?![\w-])') { return (& $res 'session_watch' 'session_watch.ps1 -Follow (benannte Ausnahme)') }
    $b = Get-WaitSingleCall $Cmd 'watch_bounded|check_ci_status'
    if ($b) {
        $isWait = ($b.Tool -eq 'watch_bounded') -or ($b.Args -match '(?i)(?<![\w-])-Wait(?![\w-])')
        if ($isWait) {
            $bad = Test-WaitMaxMinutesArgs $b.Args
            if ($bad) { return (& $res 'wait' "$($b.Tool).ps1: $bad") }
            if ($b.Tool -eq 'watch_bounded') {
                $inner = Get-WaitStarterCommand $b.Args
                if ($null -eq $inner) { return (& $res 'starter_work' 'watch_bounded.ps1 ohne lesbares -Command') }
                if (-not @(Get-WaitPatternHits $inner 'Befehl').Count) { return (& $res 'starter_work' "watch_bounded.ps1 -Command ohne Warten: $inner") }
            }
            return (& $res 'bounded' "$($b.Tool).ps1 (Frist auf eigener Uhr)")
        }
    }
    $hits = @(Get-WaitPatternHits $Cmd 'Befehl') + $(if ($NoScan) { @() } else { @(Get-WaitScriptHits $Cmd $BaseDir $RepoRoots) })
    if ($hits.Count) { return (& $res 'wait' ($hits -join '; ')) }
    return (& $res 'work' '')
}

# ScheduleWakeup zaehlt nur bis 900 s (15 min) als begrenzte Wache.
function Test-WakeupBounded($DelaySeconds) {
    $v = 0.0
    if (-not [double]::TryParse([string]$DelaySeconds, [System.Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$v)) { return $false }
    return ($v -gt 0 -and $v -le $script:WakeupMaxSeconds)
}

# Standard-Wecker der Leitung: nur schlafen, unter der Frist des Starters (endet auf eigener Uhr nach hoechstens 12 min). Geht, solange keine andere Wache lebt; braucht
# weder Workflow noch Hash und gilt in answer_guard Regel 3 als begrenzte Wache.
function Get-WaitAlarmCommand([string]$Root) {
    return "& '$(Join-Path $Root 'scripts\dev\watch_bounded.ps1')' -MaxMinutes 12 -Command 'Start-Sleep 700'"
}

# Der erlaubte Aufruf zum Einsetzen in die Meldung: der Befehl als Argument von watch_bounded.ps1 (einfache Anfuehrungszeichen verdoppelt).
function Get-WaitFixCommand([string]$Cmd, [string]$Root) {
    $wb = Join-Path $Root 'scripts\dev\watch_bounded.ps1'
    $body = if ($Cmd -and $Cmd.Length -le 1200) { $Cmd.Replace("'", "''") } else { '<dein Wartebefehl>' }
    return "& '$wb' -MaxMinutes 12 -Command '$body'"
}

# Ende einer Hintergrund-Aufgabe laut ihrer Ausgabedatei: Die App schreibt das Protokoll verspaetet (Sekunden bis Minuten), die Meldung
# "completed" fehlt dann noch, und die Sperre hielte eine beendete Wache fuer lebend. Die Ausgabedatei endet dagegen sofort mit
# "[exited with code N]" bzw. "[killed]". Gezaehlt nur: Datei <Aufgaben-ID>.output, letzte Zeile genau so, geschrieben zwischen Start und
# $NowUtc. Jeder Zweifel (Datei fehlt, nicht lesbar, anderes Ende): die Aufgabe gilt weiter als lebend.
function Test-WaitTaskOutputEnded($Task, [datetime]$NowUtc) {
    if (-not $Task.OutPath -or -not $Task.OutId -or -not $Task.Started) { return $false }
    try {
        $f = [System.IO.FileInfo]::new([string]$Task.OutPath)
        if ($f.Name -ne "$($Task.OutId).output" -or -not $f.Exists) { return $false }
        if ($f.LastWriteTimeUtc -lt $Task.Started.AddSeconds(-5) -or $f.LastWriteTimeUtc -gt $NowUtc.AddSeconds(5)) { return $false }
        $s = [System.IO.FileStream]::new($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
        try { [void]$s.Seek([Math]::Max(0L, $s.Length - 256), [System.IO.SeekOrigin]::Begin); $tail = [System.IO.StreamReader]::new($s).ReadToEnd() } finally { $s.Dispose() }
        return ($tail.TrimEnd() -cmatch '(?:^|\n)\[(?:exited with code -?\d+|killed)\]$')
    } catch { return $false }
}

# Lebende Hintergrund-Aufgaben dieser Session ueber das ganze Protokoll (die Leitung kann sie in einem frueheren Zug gestartet haben).
# Gestartet: tool_use mit input.run_in_background = true, Monitor oder ScheduleWakeup; ein Agent auch ohne Flag, wenn sein Ergebnis
# "Async agent launched" meldet (die App startet Unteragenten asynchron und weckt den Zug per Notification), sonst gilt er als erledigt. Erledigt: <task-notification> mit derselben
# <tool-use-id> (oder <task-id>) und Status completed/failed/killed, TaskStop mit der task_id aus dem Start-Ergebnis, oder das Ende in
# der Ausgabedatei (Test-WaitTaskOutputEnded).
# ScheduleWakeup meldet nichts zurueck und gilt darum nur bis Zeitpunkt + delaySeconds (+2 Min); ohne lesbaren Zeitpunkt bleibt er lebend.
# Rueckgabe: @( @{ Id; Name; TaskIds; Command (Bash/PowerShell); Delay (ScheduleWakeup, Sekunden); Started, Until (UTC oder $null) } ).
# Eine begrenzte Wache (Kind 'bounded') gilt hoechstens 17 min nach dem Start, auch wenn ihre Notification fehlt: ihre eigene Uhr beendet
# sie nach hoechstens 15 min. Dieselbe Rechnung entscheidet in answer_guard Regel 3 und in der Sperre "eine Wache zur Zeit": was hier
# lebt, zaehlt dort als Wache, darum kann keine Leitung zugleich am Zug-Ende angehalten und am Start einer Wache gehindert werden.
function Get-LiveBackgroundTasks([string[]]$Lines, [datetime]$Now = (Get-Date)) {
    $tasks = [ordered]@{}; $stopped = @()
    $ids = @()
    $rx = 'run_in_background|"name":\s*"(Monitor|ScheduleWakeup|TaskStop|Agent)"|task-notification'
    foreach ($l in $Lines) {
        if (-not $l) { continue }
        $hit = $l -match $rx
        if (-not $hit -and $ids.Count -and $l.Contains('tool_result')) {
            foreach ($id in $ids) { if ($l.Contains($id)) { $hit = $true; break } }
        }
        if (-not $hit) { continue }
        try { $j = $l | ConvertFrom-Json } catch { continue }
        if ($j.isSidechain -eq $true) { continue }
        $c = $j.message.content
        if ($j.type -eq 'assistant') {
            foreach ($b in @($c)) {
                if ($b.type -ne 'tool_use') { continue }
                $inp = $b.input
                $bg = $inp -and $inp.PSObject.Properties['run_in_background'] -and ([string]$inp.run_in_background -eq 'True')
                if ($b.name -eq 'TaskStop') {
                    if ($inp -and $inp.PSObject.Properties['task_id']) { $stopped += [string]$inp.task_id }
                } elseif ($bg -or $b.name -eq 'Monitor' -or $b.name -eq 'ScheduleWakeup' -or $b.name -eq 'Agent') {
                    $until = $null
                    $ts = $null
                    if ($j.timestamp) {
                        try { $ts = if ($j.timestamp -is [datetime]) { $j.timestamp } else { [datetime]::Parse([string]$j.timestamp, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind) } } catch { $ts = $null }
                    }
                    $cmdText = if ($inp -and $inp.PSObject.Properties['command']) { [string]$inp.command } else { '' }
                    $delay = if ($inp -and $inp.PSObject.Properties['delaySeconds']) { $inp.delaySeconds } else { $null }
                    if ($b.name -eq 'ScheduleWakeup' -and $null -ne $delay -and $ts) {
                        try { $until = $ts.ToUniversalTime().AddSeconds([double]$delay + 120) } catch { }
                    } elseif ($cmdText -and $ts -and (Get-WaitCommandKind -Cmd $cmdText -NoScan).Kind -eq 'bounded') {
                        $until = $ts.ToUniversalTime().AddMinutes($script:WaitMaxMinutes + 2)
                    }
                    $started = if ($ts) { $ts.ToUniversalTime() } else { $null }
                    $due = if ($b.name -eq 'ScheduleWakeup' -and $until) { $until.AddSeconds(-120) } else { $until }
                    $tasks[[string]$b.id] = @{ Id = [string]$b.id; Name = [string]$b.name; TaskIds = @(); Done = $false; Started = $started; Until = $until; Due = $due; HasResult = $false; AsyncCheck = ($b.name -eq 'Agent' -and -not $bg); Command = $cmdText; Delay = $delay; OutPath = ''; OutId = '' }
                    $ids += [string]$b.id
                }
            }
            continue
        }
        # Notifications stehen je nach Eintragsart als Nutzer-Text, als queue-operation (content) oder als queued_command-Anhang (prompt).
        $cand = @()
        if ($j.type -eq 'user') {
            if ($c -is [string]) { $cand += $c } else { $cand += (@($c) | Where-Object { $_.type -eq 'text' } | ForEach-Object { [string]$_.text }) }
        }
        if ($j.content -is [string]) { $cand += $j.content }
        if ($j.attachment -and $j.attachment.PSObject.Properties['prompt']) { $cand += [string]$j.attachment.prompt }
        foreach ($text in $cand) {
            if (-not $text -or -not $text.TrimStart().StartsWith('<task-notification>', [StringComparison]::Ordinal)) { continue }
            foreach ($blk in [regex]::Matches($text, '(?s)<task-notification>(.*?)</task-notification>')) {
                $body = $blk.Groups[1].Value
                $st = if ($body -match '<status>\s*(\w+)\s*</status>') { $Matches[1].ToLowerInvariant() } else { '' }
                if ($st -notin 'completed', 'failed', 'killed') { continue }
                $tu = if ($body -match '<tool-use-id>\s*([\w-]+)\s*</tool-use-id>') { $Matches[1] } else { '' }
                $ti = if ($body -match '<task-id>\s*([\w-]+)\s*</task-id>') { $Matches[1] } else { '' }
                foreach ($t in $tasks.Values) {
                    if (($tu -and $t.Id -eq $tu) -or ($ti -and $t.TaskIds -contains $ti)) { $t.Done = $true }
                }
            }
        }
        if ($j.type -eq 'user') {
            foreach ($b in @($c)) {
                if ($c -is [string] -or $b.type -ne 'tool_result' -or -not $tasks.Contains([string]$b.tool_use_id)) { continue }
                $tasks[[string]$b.tool_use_id].HasResult = $true
                # Fehler-Ergebnis (Hook-Deny, Abbruch vor dem Start): nie gestartet, also keine lebende Wache; sonst sperrte jeder
                # abgelehnte Start den naechsten bis zur Frist, und es liefe gar keine Wache.
                if ([string]$b.is_error -eq 'True') { $tasks[[string]$b.tool_use_id].Done = $true; continue }
                $res =if ($b.content -is [string]) { $b.content } else { (@($b.content) | ForEach-Object { [string]$_.text }) -join "`n" }
                if ($tasks[[string]$b.tool_use_id].AsyncCheck -and $res -notmatch 'Async agent launched') { $tasks[[string]$b.tool_use_id].Done = $true }
                foreach ($m in [regex]::Matches($res, '(?:\bID|agentId|task_?[iI]d):\s*([A-Za-z0-9_-]+)')) { $tasks[[string]$b.tool_use_id].TaskIds += $m.Groups[1].Value }
                $r = $j.toolUseResult
                if ($r -and $r -isnot [string]) {
                    foreach ($p in 'backgroundTaskId', 'agentId', 'taskId') { if ($r.PSObject.Properties[$p]) { $tasks[[string]$b.tool_use_id].TaskIds += [string]$r.$p } }
                    if ($r.PSObject.Properties['backgroundTaskId'] -and $r.PSObject.Properties['backgroundOutputPath']) {
                        $tasks[[string]$b.tool_use_id].OutId = [string]$r.backgroundTaskId
                        $tasks[[string]$b.tool_use_id].OutPath = [string]$r.backgroundOutputPath
                    }
                }
            }
        }
    }
    $nowUtc = $Now.ToUniversalTime()
    return @($tasks.Values | Where-Object {
            -not $_.Done -and -not (@($_.TaskIds | Where-Object { $stopped -contains $_ }).Count) -and (-not $_.Until -or $_.Until -gt $nowUtc) -and
            -not (Test-WaitTaskOutputEnded $_ $nowUtc)
        })
}

# Eine lebende Aufgabe, die als begrenzte Wache zaehlt: ScheduleWakeup bis 900 s, oder ein Befehl, den die Erkennung als 'bounded' liest
# (genau ein Aufruf von check_ci_status.ps1 -Wait oder watch_bounded.ps1 mit Frist bis 15 min). Arbeit, Agenten, Monitor, gh run watch,
# eigene Schleifen und session_watch -Follow sind keine Wache.
function Test-BoundedWatch($Task) {
    if ($Task.Name -eq 'ScheduleWakeup') { return ($null -ne $Task.Delay -and (Test-WakeupBounded $Task.Delay)) }
    if ($Task.Name -in @('Bash', 'PowerShell') -and $Task.Command) { return ((Get-WaitCommandKind -Cmd ([string]$Task.Command) -NoScan).Kind -eq 'bounded') }
    return $false
}

# Begrenzte Wachen, die einen neuen Start einer Wache sperren (Sperre "eine Wache zur Zeit" in enforce_wait_bound.ps1). Strenger als
# answer_guard Regel 3 nur in Richtung "frei", damit die Leitung nie zugleich am Zug-Ende angehalten und am Start gehindert wird:
# - zaehlt nur, was schon ein Ergebnis hat (gestartet ist): der pruefende Aufruf selbst und Geschwister in derselben Nachricht stehen
#   ohne Ergebnis schon im Protokoll;
# - ScheduleWakeup nur bis zu seinem Zeitpunkt (ohne die 2 Minuten Nachlauf von Regel 3) und nur gegen einen neuen ScheduleWakeup:
#   er laesst sich nicht stoppen, darf also eine echte Wache nicht blockieren.
# Nicht lesbar oder fehlend: leere Liste (Start frei). $NewIsWakeup: der neue Aufruf ist ein ScheduleWakeup.
function Get-LiveBoundedWatches([string]$TranscriptPath, [switch]$NewIsWakeup, [datetime]$Now = (Get-Date)) {
    if (-not $TranscriptPath -or -not (Test-Path -LiteralPath $TranscriptPath -PathType Leaf)) { return @() }
    $lines = [System.IO.File]::ReadAllLines($TranscriptPath)
    $nowUtc = $Now.ToUniversalTime()
    return @(Get-LiveBackgroundTasks $lines $Now | Where-Object {
            (Test-BoundedWatch $_) -and $_.HasResult -and
            ($_.Name -ne 'ScheduleWakeup' -or ($NewIsWakeup -and $_.Due -and $_.Due -gt $nowUtc))
        })
}
