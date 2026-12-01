#Requires -Version 7.6
# sprint_end_check.ps1 -- prueft die Sprint-Ende-Checkliste (/leitung §4, docs/reference/sessions.md *Sprint-Ende*) gegen Stand, Tagebuch,
# git, App-Session-Dateien, Docker und Memory und sagt je Schritt OK oder OFFEN mit dem Fund. Nur lesend; holt GitHub mit
# `git fetch --prune origin` (-NoFetch laesst es). Die Sperre .claude/hooks/sprint_end_guard.ps1 fragt dieselbe Pruefung, bevor die
# Leitung archiviert, das Uebergabe-Memory schreibt oder sich uebergibt. Logik: scripts/lib/sprint_end.ps1, Quellen: sprint_end_data.ps1.
#
# Usage:  .\scripts\dev\sprint_end_check.ps1                  alle Schritte 1-8 (die Leitung der Sitzung)
#         .\scripts\dev\sprint_end_check.ps1 -Upto 6          nur die Schritte 1 bis 6
#         .\scripts\dev\sprint_end_check.ps1 -Leitung local_<id> -Stand <datei> -Tagebuch <datei>
#                                                              einen alten Sprint pruefen (Stand und Tagebuch aus dem Archiv)
# Exit-Code 0 = alle geprueften Schritte OK, 1 = mindestens einer OFFEN. Test: scripts/dev/sprint_end_check_test.ps1.
param([int]$Upto = 8, [string]$Leitung, [string]$Stand, [string]$Tagebuch, [switch]$NoFetch)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_end_data.ps1')

$main = Get-OwnerMainRoot $PSScriptRoot
if (-not $main) { Write-Host 'Kein Repo gefunden.' -ForegroundColor Red; exit 1 }
$lead = $Leitung
if (-not $lead) {
    $leadFile = Join-Path $main '.claude\lead_session.txt'
    if (Test-Path -LiteralPath $leadFile) { $lead = @([System.IO.File]::ReadAllLines($leadFile) | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0] }
}
$data = Get-SprintEndData $main $lead $env:CLAUDE_CODE_HOST_SESSION_ID $Stand $Tagebuch (-not $NoFetch)
$report = Invoke-SprintEnd $data
Format-SprintEndReport $report | ForEach-Object { Write-Host $_ -ForegroundColor $(if ($_ -like 'OFFEN*') { 'Yellow' } elseif ($_ -like 'OK*') { 'Green' } else { 'Gray' }) }
$bad = @($report.Results | Where-Object { $_.Step -le $Upto -and -not $_.Ok })
exit ([int]($bad.Count -gt 0))
