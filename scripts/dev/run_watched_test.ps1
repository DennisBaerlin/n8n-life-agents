#Requires -Version 5.1
# run_watched_test.ps1 -- prueft scripts/dev/run_watched.ps1 mit erfundenen Befehlen in einem Wegwerf-Temp-Ordner:
# gestreamtes Log und Herzschlag vor dem Befehlsende, Ausgangs-Datei und durchgereichter Exit-Code, alive-Schlag ohne
# Ausgabe, keine Pfade in last_line_kurz, Ordner je Session. Laeuft mit der Shell, die den Test startet (5.1 oder 7).
# Usage: .\scripts\dev\run_watched_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\native_process.ps1')

$watch = Join-Path $PSScriptRoot 'run_watched.ps1'
if (-not (Test-Path $watch)) { Write-Host '[FAIL] scripts/dev/run_watched.ps1 fehlt'; exit 1 }
$shell = (Get-Process -Id $PID).Path
$script:failed = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "[PASS] $Name" } else { Write-Host "[FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('rwatch_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$work = Join-Path $root 'wt-beta'
$tmp = Join-Path $root 'tmp'
New-Item -ItemType Directory -Force $work, $tmp | Out-Null
New-Item -ItemType Directory -Force (Join-Path $work '.git') | Out-Null
$saved = @{ TEMP = $env:TEMP; TMP = $env:TMP; TMPDIR = $env:TMPDIR; CLAUDE_CODE_SESSION_ID = $env:CLAUDE_CODE_SESSION_ID }
try {
    $env:TEMP = $tmp; $env:TMP = $tmp; $env:TMPDIR = $tmp
    $env:CLAUDE_CODE_SESSION_ID = 'sess-1'
    $base = Join-Path $tmp 'run_watched'
    # Die Huelle nimmt den Worktree aus dem Arbeitsordner des Aufrufers.
    Push-Location $work

    function Write-Child([string]$Name, [string]$Body) {
        $f = Join-Path $work "$Name.ps1"
        [IO.File]::WriteAllText($f, $Body)
        return $f
    }
    function Get-WatchArgs([string[]]$Rest) { return @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watch) + $Rest }
    function Invoke-Watch([string[]]$Rest) {
        # 5.1 macht aus stderr eines Kindes unter 'Stop' einen Abbruch.
        $ErrorActionPreference = 'Continue'
        $out = & $shell @(Get-WatchArgs $Rest) 2>$null
        return [pscustomobject]@{ Code = $LASTEXITCODE; Output = @($out) }
    }
    function Start-Watch([string[]]$Rest) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $shell
        $psi.Arguments = ConvertTo-NativeArgLine (Get-WatchArgs $Rest)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.WorkingDirectory = $work
        return [System.Diagnostics.Process]::Start($psi)
    }
    # Grosszuegig: unter Last braucht allein der Start zweier Shells lange; die Dauer zaehlt nur im Fehlerfall.
    function Wait-For([scriptblock]$Condition, [int]$Seconds = 90) {
        $until = (Get-Date).AddSeconds($Seconds)
        while ((Get-Date) -lt $until) { if (& $Condition) { return $true }; Start-Sleep -Milliseconds 200 }
        return $false
    }
    function Read-Shared([string]$Path) {
        if (-not (Test-Path $Path)) { return '' }
        try {
            $fs = New-Object System.IO.FileStream($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch { return '' }
    }

    # Drei Zeilen, Exit 3: der Befehl wartet nach der ersten Zeile auf eine Freigabe-Datei.
    $go = Join-Path $work 'go.flag'
    # Zwischen stderr und stdout gibt es keine Reihenfolge: "drei" erst, wenn "zwei" im Log steht.
    $goLast = Join-Path $work 'go-last.flag'
    $three = Write-Child 'three' "Write-Output 'eins'`nwhile (-not (Test-Path '$go')) { Start-Sleep -Milliseconds 100 }`n[Console]::Error.WriteLine('zwei')`nwhile (-not (Test-Path '$goLast')) { Start-Sleep -Milliseconds 100 }`nWrite-Output 'drei'`nexit 3"
    $p = Start-Watch @('-Name', 'three', '-ExpectMinutes', '5', '--', $three)
    $d = Join-Path $base 'sess-1'
    $streamed = Wait-For { (Read-Shared (Join-Path $d 'three.log')) -match 'eins' -and (Read-Shared (Join-Path $d 'three.beat.json')) -match '"last_line_kurz":\s*"eins"' }
    Check 'log_und_herzschlag_vor_befehlsende' ($streamed -and -not $p.HasExited)
    Check 'keine_exit_datei_waehrend_lauf' (-not (Test-Path (Join-Path $d 'three.exit.json')))
    [IO.File]::WriteAllText($go, '')
    $null = Wait-For { (Read-Shared (Join-Path $d 'three.log')) -match 'zwei' }
    [IO.File]::WriteAllText($goLast, '')
    $stdout = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    Check 'exit_code_durchgereicht' ($p.ExitCode -eq 3) "rc=$($p.ExitCode)"
    Check 'stdout_enthaelt_alle_zeilen' ($stdout -match 'eins' -and $stdout -match 'zwei' -and $stdout -match 'drei') $stdout
    $log = Read-Shared (Join-Path $d 'three.log')
    Check 'log_enthaelt_alle_zeilen' ($log -match 'eins' -and $log -match 'zwei' -and $log -match 'drei') $log
    $exitText = Read-Shared (Join-Path $d 'three.exit.json')
    $e = $exitText | ConvertFrom-Json
    Check 'exit_datei' ($e.exit_code -eq 3 -and $e.duration_s -ge 0 -and $exitText -match '"finished":\s*"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"') $exitText
    $beatText = Read-Shared (Join-Path $d 'three.beat.json')
    $fields = @(($beatText | ConvertFrom-Json).PSObject.Properties.Name | Sort-Object) -join ','
    Check 'beat_felder_wie_vertrag' ($fields -eq 'alive,expect_until,last_line_kurz,last_output,started,worktree') $fields
    Check 'beat_letzter_stand' ($beatText -match '"last_line_kurz":\s*"drei"' -and $beatText -match '"worktree":\s*"wt-beta"' -and $beatText -match '"expect_until":\s*"\d{4}') "beat=$beatText log=$($log -replace '\s+', ' ')"

    # Neuer Lauf gleichen Namens: alte Ausgangs-Datei weg, Log neu.
    Remove-Item $go
    $p = Start-Watch @('-Name', 'three', '--', $three)
    # Bis der neue Lauf das Log geleert hat, steht noch das alte da.
    $started = Wait-For { $l = Read-Shared (Join-Path $d 'three.log'); $l -match 'eins' -and $l -notmatch 'drei' }
    Check 'neuer_lauf_loescht_alte_exit_datei' ($started -and -not (Test-Path (Join-Path $d 'three.exit.json')))
    Check 'neuer_lauf_neues_log' ((Read-Shared (Join-Path $d 'three.log')) -notmatch 'drei')
    # Solange der Lauf schreibt, kann ein Einzel-Lesen mitten ins Ersetzen fallen: warten statt einmal lesen.
    Check 'ohne_expect_null' (Wait-For { (Read-Shared (Join-Path $d 'three.beat.json')) -match '"expect_until":\s*null' })
    [IO.File]::WriteAllText($go, '')
    $null = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()

    # Stiller Befehl: alive-Schlag ohne Ausgabe.
    $go2 = Join-Path $work 'go2.flag'
    $quiet = Write-Child 'quiet' "while (-not (Test-Path '$go2')) { Start-Sleep -Milliseconds 100 }"
    $p = Start-Watch @('-Name', 'quiet', '-AliveSeconds', '1', '--', $quiet)
    $qb = Join-Path $d 'quiet.beat.json'
    $null = Wait-For { (Read-Shared $qb) -match 'alive' }
    $first = (Read-Shared $qb) -replace '(?s).*"alive":\s*"([^"]+)".*', '$1'
    $moved = Wait-For { $now = (Read-Shared $qb) -replace '(?s).*"alive":\s*"([^"]+)".*', '$1'; $now -and $now -ne $first } 15
    Check 'stiller_befehl_alive_schlag' ($moved -and -not $p.HasExited)
    Check 'stiller_befehl_last_output_null' (Wait-For { (Read-Shared $qb) -match '"last_output":\s*null' })
    [IO.File]::WriteAllText($go2, '')
    $null = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    Check 'stiller_befehl_exit_0' ($p.ExitCode -eq 0)

    # Ein Leser ohne Loesch-Freigabe (Virenscanner, fremdes Werkzeug) blockiert das Ersetzen: der Stand kommt nach.
    $go4 = Join-Path $work 'go4.flag'
    $go5 = Join-Path $work 'go5.flag'
    $two = Write-Child 'two' "Write-Output 'erste'`nwhile (-not (Test-Path '$go4')) { Start-Sleep -Milliseconds 100 }`nWrite-Output 'zweite'`nwhile (-not (Test-Path '$go5')) { Start-Sleep -Milliseconds 100 }"
    $p = Start-Watch @('-Name', 'locked', '--', $two)
    $lb = Join-Path $d 'locked.beat.json'
    $ready = Wait-For { (Read-Shared $lb) -match '"last_line_kurz":\s*"erste"' }
    $lock = New-Object System.IO.FileStream($lb, 'Open', 'Read', 'Read')
    try {
        [IO.File]::WriteAllText($go4, '')
        $null = Wait-For { (Read-Shared (Join-Path $d 'locked.log')) -match 'zweite' }
        # Laenger als die 5-s-Drossel, damit ein Schreibversuch sicher in die Sperre faellt.
        Start-Sleep -Seconds 8
        $blocked = (Read-Shared $lb) -match '"last_line_kurz":\s*"erste"'
    } finally { $lock.Dispose() }
    $caughtUp = Wait-For { (Read-Shared $lb) -match '"last_line_kurz":\s*"zweite"' } 20
    Check 'gesperrter_herzschlag_wird_nachgeholt' ($ready -and $blocked -and $caughtUp -and -not $p.HasExited) "ready=$ready blocked=$blocked beat=$(Read-Shared $lb)"
    [IO.File]::WriteAllText($go5, '')
    $null = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()

    # last_line_kurz: ohne Pfade, URL, Adresse; hoechstens 60 Zeichen. Das Log behaelt die Zeile.
    $fakeHome = 'C:' + '\Us' + 'ers'
    $leak = Write-Child 'leak' "Write-Output 'hook_lint $fakeHome\Max Muster\repo\x.ps1 /home/max/y https://u:pw@example.com/a max@example.com $env:USERNAME ..........................................................................Passed'"
    $r = Invoke-Watch @('-Name', 'leak', '--', $leak)
    $short = (Read-Shared (Join-Path $d 'leak.beat.json') | ConvertFrom-Json).last_line_kurz
    $userHit = $env:USERNAME -and $short -match [regex]::Escape($env:USERNAME)
    Check 'kurzzeile_ohne_pfade' ($short -match 'hook_lint' -and $short -notmatch 'Users|home|example|\\|/' -and -not $userHit) $short
    Check 'kurzzeile_hoechstens_60' ($short.Length -le 60) $short

    # Argumente kommen unveraendert an, auch ohne '--'; ein natives Programm laeuft.
    $echo = Write-Child 'echoargs' 'foreach ($a in $args) { Write-Output "<$a>" }'
    $r = Invoke-Watch @('-Name', 'args', $echo, 'zwei woerter', 'a=b')
    Check 'argumente_unveraendert' (($r.Output -join '|') -match '<zwei woerter>\|<a=b>') ($r.Output -join '|')
    $r = Invoke-Watch @('-Name', 'native', '--', 'git', '--version')
    Check 'natives_programm' ($r.Code -eq 0 -and ($r.Output -join ' ') -match 'git version') ($r.Output -join ' ')

    # Unbekannter Befehl, fehlender Befehl, kaputter Name.
    $r = Invoke-Watch @('-Name', 'missing', '--', 'gibt-es-nicht-xyz')
    $e = Read-Shared (Join-Path $d 'missing.exit.json') | ConvertFrom-Json
    Check 'unbekannter_befehl_127' ($r.Code -eq 127 -and $e.exit_code -eq 127) "rc=$($r.Code)"
    $r = Invoke-Watch @('-Name', 'leer')
    Check 'ohne_befehl_255' ($r.Code -eq 255) "rc=$($r.Code)"
    $r = Invoke-Watch @('-Name', '..\evil', '--', 'git', '--version')
    Check 'name_mit_pfad_255' ($r.Code -eq 255 -and -not (Test-Path (Join-Path $tmp 'evil.log'))) "rc=$($r.Code)"

    # Ordner je Session: ohne Kennung der neueste Zettel des Worktrees, sonst der Worktree-Name.
    $env:CLAUDE_CODE_SESSION_ID = ''
    $null = Invoke-Watch @('-Name', 'n1', '--', 'git', '--version')
    Check 'ohne_zettel_worktree_name' (Test-Path (Join-Path $base 'wt-beta\n1.exit.json'))
    $status = Join-Path $work '.claude\session-status'
    New-Item -ItemType Directory -Force $status | Out-Null
    [IO.File]::WriteAllText((Join-Path $status 'old-id.json'), '{"worktree":"wt-beta"}')
    [IO.File]::WriteAllText((Join-Path $status 'new-id.json'), '{"worktree":"wt-beta"}')
    [IO.File]::WriteAllText((Join-Path $status 'other-id.json'), '{"worktree":"wt-other"}')
    (Get-Item (Join-Path $status 'old-id.json')).LastWriteTime = (Get-Date).AddMinutes(-10)
    (Get-Item (Join-Path $status 'new-id.json')).LastWriteTime = (Get-Date).AddMinutes(-1)
    $null = Invoke-Watch @('-Name', 'n2', '--', 'git', '--version')
    Check 'neuester_zettel_des_worktrees' (Test-Path (Join-Path $base 'new-id\n2.exit.json'))

    # Aufruf aus einer laufenden Shell (so tippt ihn eine Session): '--' wird dabei von PowerShell geschluckt.
    $env:CLAUDE_CODE_SESSION_ID = 'sess-1'
    $r = & $shell -NoProfile -ExecutionPolicy Bypass -Command "& '$watch' -Name inproc -- '$echo' -Schalter wert; exit `$LASTEXITCODE"
    Check 'aufruf_aus_shell' ($LASTEXITCODE -eq 0 -and (@($r) -join '|') -match '<-Schalter>\|<wert>') (@($r) -join '|')
} finally {
    if ((Get-Location).Path -eq $work) { Pop-Location }
    foreach ($k in $saved.Keys) {
        if ($null -eq $saved[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } else { Set-Item "Env:$k" $saved[$k] }
    }
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "run_watched_test: $($script:failed) Fehler" -ForegroundColor Red }
else { Write-Host 'run_watched_test: OK' -ForegroundColor Green }
exit $script:failed
