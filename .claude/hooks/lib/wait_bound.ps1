#Requires -Version 7.6
# wait_bound.ps1 -- die eine Erkennung "Wache" der Leit-Session, geteilt von .claude/hooks/enforce_wait_bound.ps1 (Sperre beim Start eines
# Hintergrund-Befehls) und scripts/lib/answer_guard.ps1 (Regel 3: was zaehlt als lebende Wache). Dot-sourcen. ASCII-only (Hook-Bibliothek).
# Warum: Eine Wache ohne Frist liess die Leitung lange schweigen. Als Wache mit Frist zaehlt nur, was seine Frist auf einer
# EIGENEN Uhr durchsetzt: scripts/dev/watch_bounded.ps1 (Starter) und scripts/check_ci_status.ps1 -Wait (laeuft als beaufsichtigtes
# Kind, beide scripts/lib/bounded_process.ps1). Ein Zahlenwert im Befehlstext (Schleife mal Sleep) zaehlt nie: die Dauer der Abfragen darin
# steht in keiner Rechnung. Test: scripts/dev/wait_bound_hook_test.ps1.
# Get-WaitCommandKind liefert Kind: 'bounded' (genau ein Aufruf eines der beiden Skripte, Frist <= 15 min im Skript erzwungen),
# 'session_watch' (genau scripts/dev/session_watch.ps1 -Follow, die benannte Ausnahme: laeuft absichtlich dauerhaft, weckt nur bei Ereignissen,
# ersetzt nie eine Wache), 'wait' (Wartemuster im Text, ohne Frist-Starter: abzulehnen) oder 'work' (alles andere, z. B. Bau, Suite, Push).
# Was nicht erkannt wird (ehrlich): zur Laufzeit zusammengesetzte Befehle ('gh ' + 'run watch' ohne iex), Wartezeit in einem Skript innerhalb
# des Repos oder ab der zweiten Verschachtelungsebene, Schleifen in anderen Programmen (python, node), was die Wache prueft (nur die Frist).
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

# Standard-Wecker der Leitung: nur schlafen, unter der Frist des Starters (endet auf eigener Uhr nach hoechstens 12 min). Geht immer, braucht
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
