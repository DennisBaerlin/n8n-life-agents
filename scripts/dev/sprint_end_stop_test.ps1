#Requires -Version 7.6
# Test von scripts/dev/sprint_end_stop.ps1 (Stop-Hook der Leit-Session): Bei Sprint-Ende und offenem Schritt 6 oder 7 haelt er das
# Zug-Ende an, sonst nie; nur die Leitung wird angehalten, hoechstens einmal je Zug. Der echte Hook laeuft mit erfundenen Daten
# (Clixml) und erfundenen Hook-Eingaben. Kein Docker, kein Netz.
# Usage: .\scripts\dev\sprint_end_stop_test.ps1    Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
$hook = Join-Path $repo 'scripts\dev\sprint_end_stop.ps1'
$failed = 0
function Assert-That($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name" } else { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:failed++ }
}
function T([string]$s) { [datetime]::ParseExact($s, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) }
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('ses_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null

$oldStand = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint-Ende: 2026-12-05 10:00`nVorgänger: a, b`n"
$base = @{
    StandText = $oldStand; ArchStandText = ''; ArchiveTime = $null; MemoryFiles = @(); MemoryIndex = ''
    Tags = @([pscustomobject]@{ Name = 'v0.53.0'; Time = (T '2026-12-04 12:00') })
}
$faellig = $base.Clone(); $faellig.StandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n"
$kein = $base.Clone(); $kein.StandText = "Sprint: S8`nSprint-Start: 2026-12-05 11:00`n"
$post = $base.Clone()
$post.StandText = "Sprint: S8`nSprint-Start: 2026-12-05 11:00`nVorgänger: a, b`nÜbergabe: 2026-12-05 11:05`n"
$post.ArchStandText = $oldStand; $post.ArchiveTime = (T '2026-12-05 10:50')
$postMem = $post.Clone(); $postMem.MemoryFiles = @([pscustomobject]@{ Name = 'sprint-s7-end-handover.md'; Time = (T '2026-12-05 11:10') }); $postMem.MemoryIndex = 'sprint-s7-end-handover.md'

function Save-Data($data, [string]$name) {
    $xml = Join-Path $tmp "$name.xml"; $ps = Join-Path $tmp "$name.ps1"
    Export-Clixml -InputObject $data -LiteralPath $xml -Depth 6
    [System.IO.File]::WriteAllText($ps, "Import-Clixml -LiteralPath '$xml'")
    $ps
}
function Invoke-Stop([string]$Data, [string]$StopActive = 'false') {
    $out = '{"stop_hook_active":' + $StopActive + '}' | & pwsh -NoProfile -ExecutionPolicy Bypass -File $hook -Force -DataScript $Data -CheckCommand 'PRUEFE_HIER'
    [string]($out -join '')
}
Write-Host 'Stop-Hook der Leitung:'
$o = Invoke-Stop (Save-Data $base 'laeuft')
Assert-That 'Sprint-Ende laeuft, Schritt 6 offen: Zug-Ende angehalten, Schritt und Befehl genannt' ($o -match '"decision":"block"' -and $o -match 'Schritt 6' -and $o -match 'PRUEFE_HIER') "($o)"
$o = Invoke-Stop (Save-Data $faellig 'faellig')
Assert-That 'Tag da, Zeile Sprint-Ende fehlt (faellig): angehalten' ($o -match '"decision":"block"' -and $o -match 'Phase faellig')
$o = Invoke-Stop (Save-Data $kein 'kein')
Assert-That 'kein Sprint-Ende: nie angehalten' ($o -eq '')
$o = Invoke-Stop (Save-Data $post 'post')
Assert-That 'frischer Stand, Memory fehlt: angehalten wegen Schritt 7' ($o -match 'Schritt 7')
$o = Invoke-Stop (Save-Data $postMem 'postmem')
Assert-That 'Uebergabe fertig (Schritt 6 und 7 OK): nicht angehalten' ($o -eq '')
$oldLead = $post.Clone(); $oldLead.LeadSince = (T '2026-12-02 08:00')
$o = Invoke-Stop (Save-Data $oldLead 'altlead')
Assert-That 'alte Leitung im Uebergabe-Fenster (angemeldet vor Uebergabe:): angehalten' ($o -match 'Schritt 7') "($o)"
$newLead = $post.Clone(); $newLead.LeadSince = (T '2026-12-05 17:00')
$o = Invoke-Stop (Save-Data $newLead 'neulead')
Assert-That 'neue Leitung (angemeldet nach Uebergabe:): nicht angehalten' ($o -eq '') "($o)"

Write-Host 'Nur die Leitung (ohne -Force):'
$savedId = $env:CLAUDE_CODE_HOST_SESSION_ID
$env:CLAUDE_CODE_HOST_SESSION_ID = 'local_keine_leitung'
$out = '{"stop_hook_active":false}' | & pwsh -NoProfile -ExecutionPolicy Bypass -File $hook
Assert-That 'andere Session als die Leitung: still' ([string]($out -join '') -eq '')
$env:CLAUDE_CODE_HOST_SESSION_ID = $savedId
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($failed -eq 0) { Write-Host 'sprint_end_stop_test: alle Faelle gruen' -ForegroundColor Green } else { Write-Host "sprint_end_stop_test: $failed Fehler" -ForegroundColor Red }
exit $failed
