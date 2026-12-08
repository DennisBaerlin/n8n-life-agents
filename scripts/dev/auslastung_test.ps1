#Requires -Version 7.6
# auslastung_test.ps1 -- Zeile "Auslastung" (scripts/lib/auslastung.ps1, scripts/dev/auslastung.ps1) an erfundenen Laeufen, Jobs,
# Docker-Zeilen und Speicherwerten: Zaehlung, Formel, Rundung, nie negativ, GitHub-Ausfall, Exit 0. Kein Netz, kein Docker.
# Usage: .\scripts\dev\auslastung_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\auslastung.ps1')

$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok, $Detail = '') {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red }
}
$u8 = [System.Text.UTF8Encoding]::new($false)
$now = [datetime]::Parse('2026-03-02T12:00:00Z', [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
function Run([string]$At) { [pscustomobject]@{ created_at = $At } }
function New-TestJob([string]$Status) { [pscustomobject]@{ status = $Status } }

Write-Host '(1) GitHub-Teil'
$s = Get-AuslastungGitHubSummary -WaitingCount 2 -WaitingRuns @((Run '2026-03-02T11:23:00Z'), (Run '2026-03-02T11:50:00Z')) -RunningCount 1 `
    -Jobs @((New-TestJob 'in_progress'), (New-TestJob 'in_progress'), (New-TestJob 'queued'), (New-TestJob 'completed')) -NowUtc $now -Slots 40
$t = Format-AuslastungGitHub $s
Assert 'Zeile mit Warten, Alter, Laufen, Plaetzen, Teil-Aufgaben' ($t -eq 'GitHub (dieses Repo): 2 Läufe warten (ältester seit 37 Min), 1 läuft, 2 von 40 Plätzen belegt, 1 Teil-Aufgabe wartet auf Platz') $t
$s = Get-AuslastungGitHubSummary -WaitingCount 0 -WaitingRuns @() -RunningCount 3 -Jobs @() -NowUtc $now -Slots 40
$t = Format-AuslastungGitHub $s
Assert 'nichts wartet: ohne Alter, Mehrzahl laufen' ($t -eq 'GitHub (dieses Repo): 0 Läufe warten, 3 laufen, 0 von 40 Plätzen belegt, 0 Teil-Aufgaben warten auf Platz') $t
$s = Get-AuslastungGitHubSummary -WaitingCount 1 -WaitingRuns @([pscustomobject]@{ created_at = $now.AddMinutes(-5) }) -RunningCount 0 -Jobs @() -NowUtc $now -Slots 20
Assert 'Zeit als DateTime (ConvertFrom-Json), Einzahl, eigene Platzzahl' ((Format-AuslastungGitHub $s) -eq 'GitHub (dieses Repo): 1 Lauf wartet (ältester seit 5 Min), 0 laufen, 0 von 20 Plätzen belegt, 0 Teil-Aufgaben warten auf Platz') (Format-AuslastungGitHub $s)

Write-Host '(2) lokaler Teil'
$l = Get-AuslastungLocal -FreeGb 13.3 -PerSessionMb 276 -PerStackGb 1.5 -ReserveGb 2.5
Assert 'lesend = abgerundet (frei - Reserve) / je Session' ($l.Reading -eq 40) "$($l.Reading)"
Assert 'bauend = abgerundet (frei - Reserve) / (Session + Verbund)' ($l.Building -eq 6) "$($l.Building)"
$t = Format-AuslastungLocal $l 13.3 2.5
Assert 'Zeile mit Komma und beiden Zahlen' ($t -eq 'lokal: 13,3 GB frei, Platz für etwa 40 lesende oder 6 bauende Sessions') $t
$l = Get-AuslastungLocal -FreeGb 1.2 -PerSessionMb 300 -PerStackGb 1.5 -ReserveGb 2.5
Assert 'unter der Reserve: nie negativ' ($l.Reading -eq 0 -and $l.Building -eq 0)
$t = Format-AuslastungLocal $l 1.2 2.5
Assert 'unter der Reserve: Warnung bleibt' ($t.Contains('WARNUNG: unter 2,5 GB') -and $t.Contains('keine weitere bauende Session')) $t
$l = Get-AuslastungLocal -FreeGb 5 -PerSessionMb 0 -PerStackGb 0 -ReserveGb 2.5
Assert 'Messwert 0: kein Teilen durch null' ($l.Reading -ge 0 -and $l.Building -ge 0)

Write-Host '(3) Messwerte aus Prozessen und Docker'
Assert 'je Session: Schnitt' ((Get-AuslastungSessionMb @(200MB, 400MB) 300) -eq 300)
Assert 'keine Session: Vorgabe' ((Get-AuslastungSessionMb @() 300) -eq 300)
$ps = @('lifeagents-a-n8n|io.lifeagents.install=lifeagents-a,x=y', 'lifeagents-a-pg|io.lifeagents.install=lifeagents-a', 'lifeagents-b-n8n|io.lifeagents.install=lifeagents-b', 'fremd|x=y')
$stats = @('lifeagents-a-n8n;1.5GiB / 31.2GiB', 'lifeagents-a-pg;512MiB / 31.2GiB', 'lifeagents-b-n8n;1000MiB / 31.2GiB', 'fremd;9GiB / 31.2GiB')
$g = Get-AuslastungStackGb $stats $ps 1.5
Assert 'je Verbund: Summe je Projekt, gemittelt, fremde Container nicht' ([math]::Abs($g - ((2.0 + 1000 / 1024) / 2)) -lt 0.01) "$g"
Assert 'kein Verbund: Vorgabe' ((Get-AuslastungStackGb @() @() 1.5) -eq 1.5)
Assert 'kB-Angabe gelesen' ([math]::Abs((ConvertFrom-DockerMem '512kB') - (512 / 1024 / 1024)) -lt 0.0001)

Write-Host '(4) Skript: GitHub fehlt, lokal bleibt, Exit 0'
$script = Join-Path $PSScriptRoot 'auslastung.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('auslastung_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
try {
    $exe = (Get-Process -Id $PID).Path
    $o = & $exe -NoProfile -File $script -GitHubFile (Join-Path $env:TEMP 'gibts-nicht.json') -FreeGb 10 -SessionMb 250 -StackGb 1.5 2>&1 | Out-String
    $code = $LASTEXITCODE
    Assert 'GitHub nicht abrufbar: Grund und lokaler Teil' ($o.Contains('GitHub: nicht abrufbar (') -and $o.Contains('lokal: 10,0 GB frei, Platz für etwa 30 lesende oder 4 bauende Sessions')) $o
    Assert 'Exit 0 auch bei Ausfall' ($code -eq 0) "$code"
    [IO.File]::WriteAllText($tmp, (@{ WaitingCount = 1; WaitingRuns = @(@{ created_at = '2026-03-02T11:00:00Z' }); RunningCount = 2; Jobs = @(@{ status = 'in_progress' }) } | ConvertTo-Json -Depth 4), $u8)
    $o = & $exe -NoProfile -File $script -GitHubFile $tmp -FreeGb 10 -SessionMb 250 -StackGb 1.5 -NowUtc '2026-03-02T12:00:00Z' 2>&1 | Out-String
    Assert 'ganze Zeile aus Datei' ($o.Trim() -eq 'GitHub (dieses Repo): 1 Lauf wartet (ältester seit 60 Min), 2 laufen, 1 von 40 Plätzen belegt, 0 Teil-Aufgaben warten auf Platz · lokal: 10,0 GB frei, Platz für etwa 30 lesende oder 4 bauende Sessions') $o
} finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }

Write-Host "auslastung_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
