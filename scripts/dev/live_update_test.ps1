#Requires -Version 7.6
# live_update_test.ps1 -- Gratis-Test der Bausteine des Live-Updates (scripts/lib/live_update.ps1, Einstieg scripts/live_update.ps1):
# Tag-Format vor jedem Befehl, losgeloester Update-Start im master, Lesen von `lifeagents version`, Warten mit eigener Uhr (Attrappe
# fuer Uhr und Schlaf, keine echte Wartezeit), Ablehnung im Einstieg vor jedem Zugriff. Kein Docker, kein Netz, kein Live-Zugriff.
# Usage:  .\scripts\dev\live_update_test.ps1
# Exit-Code = Anzahl Fehler.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\lib\live_update.ps1')
$failed = 0
function Assert-True([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Got" -ForegroundColor Red; $script:failed++ }
}

Write-Host 'Tag-Format'
Assert-True 'vX.Y.Z gilt' (Test-LiveUpdateTag 'v0.54.0')
Assert-True 'Vorab-Tag vX.Y.Z-rc.N gilt' (Test-LiveUpdateTag 'v0.55.0-rc.2')
foreach ($bad in @('0.54.0', 'v0.54', 'V0.54.0', 'v0.54.0; reboot', 'v0.54.0 --allow-downgrade', "v0.54.0`n", 'latest', '')) {
    Assert-True "abgelehnt: '$($bad -replace "`n", '\n')'" (-not (Test-LiveUpdateTag $bad))
}

Write-Host 'Befehle im master'
$log = Get-LiveUpdateLogPath ([datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc))
Assert-True 'Protokoll im Update-Ordner, Name passt zu update-*.log (Aufraeumen des Runners)' ($log -ceq '/var/lib/lifeagents/log/update-20260102T030405Z-leitung.log') $log
$want = "docker exec -d lifeagents-master bash -c 'umask 027; mkdir -p /var/lib/lifeagents/log && { echo live_update: Start v0.54.0; lifeagents update --version v0.54.0; echo live_update: Ende rc=`$?; } >$log 2>&1'"
$got = Get-LiveUpdateCommand 'lifeagents' 'v0.54.0' $log
Assert-True 'Update losgeloest (-d) mit genau dem Tag, Ausgabe samt Ende ins Protokoll' ($got -ceq $want) $got
function Test-Throws([scriptblock]$Block) { try { & $Block | Out-Null; return $false } catch { return $true } }
Assert-True 'Update-Befehl mit fremdem Text im Tag wirft (kein Einschleusen)' (Test-Throws { Get-LiveUpdateCommand 'lifeagents' 'v0.54.0; rm -rf /' $log })
Assert-True 'kein Update ohne festen Tag (latest)' (Test-Throws { Get-LiveUpdateCommand 'lifeagents' 'latest' $log })
foreach ($bad in @("$log; rm -rf /", '/tmp/update-20260102T030405Z-leitung.log', "$log`n", "/var/lib/lifeagents/log/x'.log", '')) {
    Assert-True "fremder Protokoll-Pfad wirft: '$($bad -replace "`n", '\n')'" ((Test-Throws { Get-LiveUpdateCommand 'lifeagents' 'v0.54.0' $bad }) -and (Test-Throws { Get-LiveUpdateLogCommand 'lifeagents' $bad }))
}
$got = Get-LiveUpdateLogCommand 'lifeagents' $log
Assert-True 'Protokoll lesend im master, fehlend oder leer wird benannt' ($got -ceq "docker exec lifeagents-master bash -c 'if [ -s $log ]; then tail -n 80 $log; else echo __KEIN_PROTOKOLL__; fi'") $got
Assert-True 'Version lesend im master' ((Get-LiveVersionCommand 'lifeagents') -ceq 'docker exec lifeagents-master lifeagents version')
Assert-True 'doctor im master' ((Get-LiveDoctorCommand 'lifeagents') -ceq 'docker exec lifeagents-master lifeagents doctor')
Assert-True 'Projektname steuert den Container (Test-Verbund)' ((Get-LiveVersionCommand 'abc') -like '*abc-master*')

Write-Host 'Release-Stand ohne Anmeldung (Attrappe)'
$relSeen = @{ Uri = '' }
function Get-Rel([int]$Status, [string]$Body = '{}') {
    Get-LiveReleaseState 'v0.54.0' -Slug 'example/repo' -Rest { param($Uri) $relSeen.Uri = $Uri; [pscustomobject]@{ StatusCode = $Status; Content = $Body; Headers = @{} } }.GetNewClosure()
}
$s = Get-Rel 200 '{"tag_name":"v0.54.0","draft":false}'
Assert-True 'veroeffentlicht: Zustand und Adresse mit dem Tag' ($s.State -ceq 'veroeffentlicht' -and $relSeen.Uri -ceq 'https://api.github.com/repos/example/repo/releases/tags/v0.54.0') "$($s.State) $($relSeen.Uri)"
$s = Get-Rel 404
Assert-True '404: noch nicht veroeffentlicht, Meldung sagt Entwurf und Job sign' ($s.State -ceq 'nicht-veroeffentlicht' -and $s.Text -like '*noch nicht veroeffentlicht*' -and $s.Text -like '*Entwurf*' -and $s.Text -like '*sign*' -and $s.Text -notlike '*nicht gefunden*') $s.Text
$s = Get-Rel 200 '{"tag_name":"v0.54.0","draft":true}'
Assert-True 'Entwurf sichtbar (Netz und doppelter Boden): wie 404' ($s.State -ceq 'nicht-veroeffentlicht') $s.State
foreach ($code in 403, 429, 500, 502) {
    $s = Get-Rel $code
    Assert-True "HTTP ${code}: nicht lesbar, Meldung nennt den Status, nie 'nicht gefunden'" ($s.State -ceq 'nicht-lesbar' -and $s.Text -like "*$code*" -and $s.Text -notlike '*nicht gefunden*' -and $s.Text -notlike '*nicht veroeffentlicht*') $s.Text
}
$s = Get-LiveReleaseState 'v0.54.0' -Slug 'example/repo' -Rest { param($Uri) throw 'Netz weg' }
Assert-True 'Netz weg: nicht lesbar, nicht "nicht veroeffentlicht"' ($s.State -ceq 'nicht-lesbar' -and $s.Text -notlike '*nicht veroeffentlicht*') $s.Text
Assert-True 'Tag mit fremdem Text wirft vor dem Abruf' (Test-Throws { Get-LiveReleaseState 'v0.54.0/../../x' -Slug 'example/repo' -Rest { param($Uri) throw 'kein Abruf' } })

Write-Host 'Ausgabe von lifeagents version'
Assert-True 'Tag mit Zeilenende' ((ConvertFrom-LiveVersionOutput @("v0.54.0  ", '')) -ceq 'v0.54.0')
Assert-True 'leere Zeilen davor' ((ConvertFrom-LiveVersionOutput @('', 'v0.54.0')) -ceq 'v0.54.0')
Assert-True 'keine Release-Version -> $null' ($null -eq (ConvertFrom-LiveVersionOutput @('keine installierte Release-Version (Entwicklungs-Stand oder deinstalliert)')))
Assert-True 'leer -> $null' ($null -eq (ConvertFrom-LiveVersionOutput @()))

Write-Host 'Warten mit eigener Uhr (Attrappe)'
# Uhr-Attrappe: jeder Schlaf schiebt die Zeit vor; die Probe liefert der Reihe nach die Werte aus $seq.
function New-Fake([object[]]$Seq) {
    $s = [pscustomobject]@{ Now = [datetime]'2026-01-01T10:00:00'; Seq = [System.Collections.Generic.Queue[object]]::new(); Last = $null; Calls = 0; Slept = 0; Seen = [System.Collections.Generic.List[object]]::new() }
    foreach ($x in $Seq) { $s.Seq.Enqueue($x) }
    $s
}
function Invoke-FakeWait($f, [string]$Tag, [int]$Max, [int]$Interval = 20) {
    Wait-LiveVersion -Tag $Tag -MaxSeconds $Max -IntervalSeconds $Interval `
        -Probe { $f.Calls++; if ($f.Seq.Count) { $f.Last = $f.Seq.Dequeue() }; if ($f.Last -eq 'THROW') { throw 'ssh weg' }; $f.Last }.GetNewClosure() `
        -Clock { $f.Now }.GetNewClosure() `
        -Sleep { param($s) $f.Now = $f.Now.AddSeconds($s); $f.Slept += $s }.GetNewClosure() `
        -OnChange { param($v) $f.Seen.Add($v) }.GetNewClosure()
}
$f = New-Fake @('v0.53.0', 'v0.53.0', $null, 'v0.54.0')
$w = Invoke-FakeWait $f 'v0.54.0' 600
Assert-True 'erreicht nach Abbild-Wechsel (nicht lesbar zaehlt nicht als Fehler)' ($w.Reached -and $w.Last -eq 'v0.54.0' -and $f.Calls -eq 4 -and $w.Seconds -eq 60) "Calls=$($f.Calls) s=$($w.Seconds)"
Assert-True 'Fortschritt nur bei Wechsel (alt, nicht lesbar, neu)' ($f.Seen.Count -eq 3 -and $f.Seen[0] -eq 'v0.53.0' -and $null -eq $f.Seen[1] -and $f.Seen[2] -eq 'v0.54.0') (($f.Seen | ForEach-Object { "$_" }) -join ',')
$f = New-Fake @('v0.54.0')
$w = Invoke-FakeWait $f 'v0.54.0' 600
Assert-True 'schon live: sofort fertig, kein Schlaf' ($w.Reached -and $f.Slept -eq 0)
$f = New-Fake @('v0.53.0')
$w = Invoke-FakeWait $f 'v0.54.0' 100
Assert-True 'Frist: endet ohne Erfolg, meldet den letzten Stand' ((-not $w.Reached) -and $w.Last -eq 'v0.53.0')
Assert-True 'Frist wird nie ueberschritten (eigene Uhr)' ($f.Slept -le 100 -and $w.Seconds -le 100) "geschlafen=$($f.Slept)"
$f = New-Fake @('THROW', 'THROW', 'v0.54.0')
$w = Invoke-FakeWait $f 'v0.54.0' 600
Assert-True 'Probe wirft (ssh weg): weiter warten, kein Abbruch' ($w.Reached -and $f.Calls -eq 3)
$f = New-Fake @('v0.54.0-rc.1')
$w = Invoke-FakeWait $f 'v0.54.0' 60
Assert-True 'Vorab-Stand ist nicht der Tag' (-not $w.Reached)

Write-Host 'Protokoll lesen'
function Get-LogState([string[]]$Lines, [int]$Rc = 0) { ConvertFrom-LiveUpdateLog $Rc $Lines }
Assert-True 'Ziel nicht lesbar' ((Get-LogState @() 1).State -ceq 'unlesbar')
Assert-True 'kein Protokoll' ((Get-LogState @('__KEIN_PROTOKOLL__')).State -ceq 'fehlt')
Assert-True 'Protokoll ohne Ende: laeuft' ((Get-LogState @('live_update: Start v0.54.0', '[*] Release laden')).State -ceq 'laeuft')
Assert-True 'Ende rc=0 (auch Uebergabe an den Helfer)' ((Get-LogState @('live_update: Start v0.54.0', 'live_update: Ende rc=0')).State -ceq 'ende')
$e = [string][char]27
$s = Get-LogState @('live_update: Start v0.54.0', "$e[31m[x]$e[0m Gerade laeuft schon ein Update.", '    Hinweis', 'live_update: Ende rc=1')
Assert-True 'Abbruch: letzte [x]-Zeile ohne Farbcodes' ($s.State -ceq 'fehler' -and $s.Detail -ceq 'Gerade laeuft schon ein Update.') "$($s.State): $($s.Detail)"
$s = Get-LogState @('live_update: Start v0.54.0', 'bash: lifeagents: command not found', 'live_update: Ende rc=127')
Assert-True 'Abbruch ohne [x]-Zeile: letzte Ausgabe' ($s.State -ceq 'fehler' -and $s.Detail -ceq 'bash: lifeagents: command not found') "$($s.State): $($s.Detail)"
$s = Get-LogState @("[x] $('a' * 400)", 'live_update: Ende rc=1')
Assert-True 'Fehlertext auf 300 Zeichen gekuerzt' ($s.Detail.Length -eq 300) "$($s.Detail.Length)"
$s = Get-LogState @('live_update: Start v0.54.0', 'live_update: Ende rc=1')
Assert-True 'Abbruch ohne jede Ausgabe: Exit-Code' ($s.State -ceq 'fehler' -and $s.Detail -ceq 'Exit 1') "$($s.State): $($s.Detail)"

Write-Host 'Anlauf pruefen (Attrappe)'
function Invoke-FakeStart($f, [int]$Max = 90) {
    Wait-LiveUpdateStart -MaxSeconds $Max -IntervalSeconds 10 `
        -Probe { $f.Calls++; if ($f.Seq.Count) { $f.Last = $f.Seq.Dequeue() }; if ($f.Last -eq 'THROW') { throw 'ssh weg' }; [pscustomobject]@{ State = $f.Last; Detail = "d-$($f.Last)" } }.GetNewClosure() `
        -Clock { $f.Now }.GetNewClosure() `
        -Sleep { param($s) $f.Now = $f.Now.AddSeconds($s); $f.Slept += $s }.GetNewClosure()
}
$f = New-Fake @('laeuft')
$w = Invoke-FakeStart $f
Assert-True 'Protokoll sofort da: gestartet ohne Schlaf' ($w.Result -ceq 'gestartet' -and $f.Slept -eq 0) $w.Result
$f = New-Fake @('fehlt', 'fehlt', 'laeuft')
$w = Invoke-FakeStart $f
Assert-True 'Protokoll kommt spaeter: gestartet' ($w.Result -ceq 'gestartet' -and $f.Calls -eq 3) $w.Result
$f = New-Fake @('fehlt')
$w = Invoke-FakeStart $f
Assert-True 'nie ein Protokoll: Fehlstart nach hoechstens der Frist' ($w.Result -ceq 'ohne-protokoll' -and $f.Slept -le 90 -and $f.Slept -ge 60) "$($w.Result) geschlafen=$($f.Slept)"
$f = New-Fake @('fehler')
$w = Invoke-FakeStart $f
Assert-True 'Protokoll meldet Abbruch: sofort, mit Grund' ($w.Result -ceq 'fehlgeschlagen' -and $w.Detail -ceq 'd-fehler' -and $f.Slept -eq 0) $w.Result
$f = New-Fake @('unlesbar')
$w = Invoke-FakeStart $f
Assert-True 'Ziel nicht lesbar: unklar, kein Fehlstart' ($w.Result -ceq 'unklar') $w.Result
$f = New-Fake @('THROW', 'ende')
$w = Invoke-FakeStart $f
Assert-True 'Probe wirft: weiter pruefen' ($w.Result -ceq 'gestartet' -and $f.Calls -eq 2) $w.Result

Write-Host 'Abbruch waehrend des Wartens (Attrappe)'
function Invoke-FakeFailWait($f, [scriptblock]$Failure) {
    Wait-LiveVersion -Tag 'v0.54.0' -MaxSeconds 600 -IntervalSeconds 20 -Failure $Failure `
        -Probe { $f.Calls++; if ($f.Seq.Count) { $f.Last = $f.Seq.Dequeue() }; $f.Last }.GetNewClosure() `
        -Clock { $f.Now }.GetNewClosure() `
        -Sleep { param($s) $f.Now = $f.Now.AddSeconds($s); $f.Slept += $s }.GetNewClosure()
}
$f = New-Fake @('v0.53.0')
$w = Invoke-FakeFailWait $f { if ($f.Slept -ge 40) { 'Platte voll' } }.GetNewClosure()
Assert-True 'Protokoll meldet Abbruch: Warten endet sofort mit Grund' ((-not $w.Reached) -and $w.Failure -ceq 'Platte voll' -and $f.Slept -eq 40) "geschlafen=$($f.Slept) $($w.Failure)"
$f = New-Fake @('v0.53.0', 'v0.54.0')
$w = Invoke-FakeFailWait $f { 'ein Paket fehlgeschlagen' }
Assert-True 'Abbruch gemeldet, Version aber schon neu: erreicht (doctor zeigt den Rest)' ($w.Reached -and -not $w.Failure) "$($w.Reached) $($w.Failure)"
$f = New-Fake @('v0.53.0', 'v0.53.0', 'v0.54.0')
$w = Invoke-FakeFailWait $f { throw 'ssh weg' }
Assert-True 'Protokoll nicht lesbar: weiter warten' ($w.Reached -and -not $w.Failure)

Write-Host 'Einstieg gegen eine docker-Attrappe (Wegwerf-Repo, kein Docker, kein Netz)'
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('live_update_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$savedGit = @(Get-ChildItem Env: | Where-Object { $_.Name -like 'GIT_*' } | ForEach-Object { @{ N = $_.Name; V = $_.Value } })
$savedPath = $env:PATH; $savedMode = $env:STUB_MODE
try {
    Clear-GitEnvironment
    $sandbox = Join-Path $tmp 'repo'; New-Item -ItemType Directory -Force $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    foreach ($r in 'scripts/live_update.ps1', 'scripts/lib/live_update.ps1', 'scripts/lib/live_read.ps1', 'scripts/lib/dotenv.ps1', 'scripts/lib/github_public.ps1', 'scripts/lib/github_app.ps1') {
        Write-SandboxFile $r ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..' $r)))
    }
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'Stand'); Invoke-SandboxGit @('tag', 'v0.0.1')
    $stub = Join-Path $tmp 'stub'; New-Item -ItemType Directory -Force (Join-Path $stub 'bin') | Out-Null
    function Write-Stub([string]$Name, [string]$Text) { [System.IO.File]::WriteAllText((Join-Path $stub "bin\$Name"), ($Text -replace "`r", '') + "`n", (New-Object System.Text.UTF8Encoding($false))) }
    # STUB_MODE: stumm = `exec -d` meldet Erfolg, im Container passiert nichts; die = Update bricht sofort ab;
    # spaet = es bricht erst nach dem Anlauf ab; ok = es setzt die neue Version.
    Write-Stub 'docker' @'
#!/usr/bin/env bash
S="$(cd "$(dirname "$0")/.." && pwd)"
if [ "$1" = inspect ]; then echo true; exit 0; fi
shift
detach=0
if [ "$1" = -d ]; then detach=1; shift; fi
shift
case "$1" in
  lifeagents)
    if [ "$2" = version ]; then cat "$S/VERSION"; elif [ "$2" = doctor ]; then echo 'doctor: Attrappe gruen'; fi ;;
  bash)
    if [ "$detach" = 1 ] && [ "$STUB_MODE" = stumm ]; then exit 0; fi
    script="${3//\/var\/lib\/lifeagents\/log/$S/log}"
    if [ "$detach" = 1 ] && [ "$STUB_MODE" = spaet ]; then bash -c "$script" </dev/null >/dev/null 2>&1 & exit 0; fi
    bash -c "$script" </dev/null
    if [ "$detach" = 1 ]; then exit 0; fi ;;
esac
'@
    Write-Stub 'lifeagents' @'
#!/usr/bin/env bash
S="$(cd "$(dirname "$0")/.." && pwd)"
case "$STUB_MODE" in
  die)   printf '\033[31m[x]\033[0m Attrappe: Sperre belegt.\n' >&2; exit 1 ;;
  spaet) sleep 8; printf '[x] Attrappe: Platte voll.\n' >&2; exit 1 ;;
  ok)    printf 'v0.0.1\n' > "$S/VERSION" ;;
esac
'@
    $posix = (Join-Path $stub 'bin') -replace '\\', '/'
    Invoke-NativeStdin (Get-LocalBash) @('-c', "chmod +x '$posix/docker' '$posix/lifeagents'") | Out-Null
    $env:PATH = (Join-Path $stub 'bin') + [System.IO.Path]::PathSeparator + $env:PATH
    function Invoke-Entry([string]$Mode) {
        [System.IO.File]::WriteAllText((Join-Path $stub 'VERSION'), "v0.0.0`n")
        Remove-Item -LiteralPath (Join-Path $stub 'log') -Recurse -Force -ErrorAction SilentlyContinue
        $env:STUB_MODE = $Mode
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $out = & pwsh -NoProfile -File (Join-Path $sandbox 'scripts/live_update.ps1') -Tag 'v0.0.1' -Local -Project 'attrappe' -MaxMinutes 1 -StartSeconds 10 2>&1 | Out-String
        [pscustomobject]@{ Rc = $LASTEXITCODE; Out = $out; Seconds = [int]$sw.Elapsed.TotalSeconds; Logs = @(Get-ChildItem -LiteralPath (Join-Path $stub 'log') -Filter 'update-*.log' -ErrorAction SilentlyContinue) }
    }
    $r = Invoke-Entry 'stumm'
    Assert-True 'Fehlstart ohne Protokoll: Exit 1 mit klarem Hinweis' ($r.Rc -eq 1 -and $r.Out -like '*FEHLSTART*' -and $r.Out -like '*v0.0.0*' -and $r.Out -notlike '*Frist um*') "rc=$($r.Rc) $($r.Out)"
    Assert-True 'Fehlstart: weit vor der Warte-Frist' ($r.Seconds -lt 45) "$($r.Seconds) s"
    $r = Invoke-Entry 'die'
    Assert-True 'sofortiger Abbruch: Exit 1 mit der Fehlerzeile' ($r.Rc -eq 1 -and $r.Out -like '*Update abgebrochen*Attrappe: Sperre belegt.*') "rc=$($r.Rc) $($r.Out)"
    $r = Invoke-Entry 'spaet'
    Assert-True 'Abbruch nach dem Anlauf: Exit 1 mit Grund, ohne die Frist abzusitzen' ($r.Rc -eq 1 -and $r.Out -like '*Update abgebrochen*Attrappe: Platte voll.*' -and $r.Seconds -lt 50) "rc=$($r.Rc) $($r.Seconds) s $($r.Out)"
    $r = Invoke-Entry 'ok'
    Assert-True 'Erfolg: Protokoll angelegt, Tag live, doctor' ($r.Rc -eq 0 -and $r.Logs.Count -eq 1 -and $r.Out -like '*v0.0.1 ist live*' -and $r.Out -like '*Attrappe gruen*') "rc=$($r.Rc) Protokolle=$($r.Logs.Count) $($r.Out)"
}
finally {
    $env:PATH = $savedPath; $env:STUB_MODE = $savedMode
    foreach ($g in $savedGit) { Set-Item "Env:$($g.N)" $g.V }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'Einstieg scripts/live_update.ps1 (lehnt vor jedem Zugriff ab)'
$script = Join-Path $PSScriptRoot '..\live_update.ps1'
$out = & pwsh -NoProfile -File $script -Tag 'v0.54.0; reboot' 2>&1 | Out-String
Assert-True 'falsches Tag-Format: Exit 1' ($LASTEXITCODE -eq 1 -and $out -like '*Format*') $out
$out = & pwsh -NoProfile -File $script -Tag 'v999.0.0' 2>&1 | Out-String
Assert-True 'Tag nicht im Repo: Exit 1, nichts gestartet' ($LASTEXITCODE -eq 1 -and $out -like '*gibt es im Repo nicht*') $out
$text = (@([System.IO.File]::ReadAllLines((Resolve-Path $script).Path)) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
Assert-True 'Zugangswerte erscheinen in keiner Ausgabe' ($text -notmatch '\$acc\.(Host|User|Key)' -and $text -notmatch '\$r\.Err')
Assert-True 'genau ein Update-Start, nur ueber Get-LiveUpdateCommand' (([regex]::Matches($text, 'Get-LiveUpdateCommand')).Count -eq 1 -and $text -notmatch 'lifeagents update')
Assert-True 'Release-Pruefung ohne gh (kein Owner-Zugang noetig)' ($text -notmatch '(^|[\s;(&|])gh\s' -and $text -match 'Get-LiveReleaseState')
Assert-True '-WaitOnly startet kein Update' ($text -match 'elseif \(-not \$WaitOnly\)')

if ($failed -eq 0) { Write-Host 'OK: alle Pruefungen bestanden.' -ForegroundColor Green } else { Write-Host "$failed Pruefung(en) FEHLGESCHLAGEN." -ForegroundColor Red }
exit $failed
