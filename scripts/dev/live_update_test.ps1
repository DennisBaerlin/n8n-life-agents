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
Assert-True 'Update losgeloest (-d) mit genau dem Tag' ((Get-LiveUpdateCommand 'lifeagents' 'v0.54.0') -ceq 'docker exec -d lifeagents-master lifeagents update --version v0.54.0')
$threw = $false; try { Get-LiveUpdateCommand 'lifeagents' 'v0.54.0; rm -rf /' | Out-Null } catch { $threw = $true }
Assert-True 'Update-Befehl mit fremdem Text im Tag wirft (kein Einschleusen)' $threw
$threw = $false; try { Get-LiveUpdateCommand 'lifeagents' 'latest' | Out-Null } catch { $threw = $true }
Assert-True 'kein Update ohne festen Tag (latest)' $threw
Assert-True 'Version lesend im master' ((Get-LiveVersionCommand 'lifeagents') -ceq 'docker exec lifeagents-master lifeagents version')
Assert-True 'doctor im master' ((Get-LiveDoctorCommand 'lifeagents') -ceq 'docker exec lifeagents-master lifeagents doctor')
Assert-True 'Projektname steuert den Container (Test-Verbund)' ((Get-LiveVersionCommand 'abc') -like '*abc-master*')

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

Write-Host 'Einstieg scripts/live_update.ps1 (lehnt vor jedem Zugriff ab)'
$script = Join-Path $PSScriptRoot '..\live_update.ps1'
$out = & pwsh -NoProfile -File $script -Tag 'v0.54.0; reboot' 2>&1 | Out-String
Assert-True 'falsches Tag-Format: Exit 1' ($LASTEXITCODE -eq 1 -and $out -like '*Format*') $out
$out = & pwsh -NoProfile -File $script -Tag 'v999.0.0' 2>&1 | Out-String
Assert-True 'Tag nicht im Repo: Exit 1, nichts gestartet' ($LASTEXITCODE -eq 1 -and $out -like '*gibt es im Repo nicht*') $out
$text = (@([System.IO.File]::ReadAllLines((Resolve-Path $script).Path)) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
Assert-True 'Zugangswerte erscheinen in keiner Ausgabe' ($text -notmatch '\$acc\.(Host|User|Key)' -and $text -notmatch '\$r\.Err')
Assert-True 'genau ein Update-Start, nur ueber Get-LiveUpdateCommand' (([regex]::Matches($text, 'Get-LiveUpdateCommand')).Count -eq 1 -and $text -notmatch 'lifeagents update')
Assert-True '-WaitOnly startet kein Update' ($text -match 'elseif \(-not \$WaitOnly\)')

if ($failed -eq 0) { Write-Host 'OK: alle Pruefungen bestanden.' -ForegroundColor Green } else { Write-Host "$failed Pruefung(en) FEHLGESCHLAGEN." -ForegroundColor Red }
exit $failed
