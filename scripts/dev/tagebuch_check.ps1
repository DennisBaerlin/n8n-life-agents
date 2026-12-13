#Requires -Version 7.6
# tagebuch_check.ps1 -- Form-Pruefung des Tagebuchs (Form: scripts/lib/tagebuch.ps1), nur lesend. Gemeldet werden Datei, Zeile und
# Art, nie der Inhalt (das Tagebuch ist privat):
#   form              die Zeile hat nicht die Form
#   kette             die Zeile oder die davor wurde geaendert, geloescht oder eingeschoben
#   beleg-ohne-zeile  eine Beleg- oder Freigabe-Datei ohne passende Zeile (nie geschrieben, ersetzt oder von Hand geaendert);
#                     nachtragen mit scripts/dev/tagebuch_add.ps1 -Nachtragen
# Usage:  .\scripts\dev\tagebuch_check.ps1     -MainRoot nur fuer den Test.
# Exit-Code 0 = sauber, sonst Zahl der Funde (hoechstens 125); fehlt das Tagebuch, mindestens 1; nicht pruefbar = 1.
# Test: scripts/dev/tagebuch_test.ps1, scripts/dev/sprint_evidence_test.ps1.
param([string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\tagebuch.ps1')

try {
    $r = Test-Tagebuch (Get-SprintMainRoot $MainRoot)
} catch {
    Write-Output "[FAIL] tagebuch_check: nicht prüfbar: $($_.Exception.Message)"
    exit 1
}
foreach ($f in $r.Findings) { Write-Output $(if ($f.Line) { "$($f.Name):$($f.Line) $($f.Kind)" } else { "$($f.Kind) $($f.Name)" }) }
if (-not $r.Exists) { Write-Output "[FAIL] tagebuch_check: Tagebuch fehlt: $($r.File)" }
if ($r.Exists -and -not $r.Findings.Count) { Write-Output 'tagebuch_check: sauber'; exit 0 }
Write-Output "tagebuch_check: $($r.Findings.Count) Funde"
exit [Math]::Max([Math]::Min($r.Findings.Count, 125), 1)
