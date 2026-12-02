#Requires -Version 7.6
# Traegt Sessions fuer die Leitungs-Hooks ein. Beide Dateien liegen gitignored im Haupt-Checkout. -Clear (Sprint-Ende, Schritt 5) loescht nur
# das Unter-Session-Register und haengt der Leitungs-Datei no-starts an (Unteragenten bleiben frei); die Datei selbst bleibt, damit die Sperre der Uebergabe (sprint_end_guard.ps1)
# die Leitung weiter erkennt. Erst -Handover loescht sie, und nur wenn scripts/dev/sprint_end_check.ps1 alle Schritte 1-8 gruen meldet.
# Die Eintraege wirken ab dem naechsten Tool-Aufruf der betroffenen Session; wo die Hooks liegen muessen:
# docs/reference/sessions.md, "Sessions ansprechen".
#   -Id      Unter-Session (direkt nach start_session): fragt den Owner danach nicht mehr direkt, ihre Fragen laufen ueber die
#            Leitung (Hook .claude/hooks/enforce_sub_session_questions.ps1). Der erste Eintrag gibt der Leitung Unteragenten frei.
#   -Lead    die aufrufende Session ist Leitung (Kennung aus CLAUDE_CODE_HOST_SESSION_ID): Bis zur ersten Unter-Session sperrt
#            .claude/hooks/enforce_lead_start_first.ps1 ihre Unteragenten, weil deren Meldung jeden start_session blockiert.
#   -NoStarts  Sprint ohne Unter-Sessions: gibt der Leitung Unteragenten frei.
#   -Handover  die Leitung gibt ab: loescht die Leitungs-Datei (letzter Schritt der Sprint-Ende-Checkliste).
#
# Usage:  .\scripts\register_sub_session.ps1 -Lead
#         .\scripts\register_sub_session.ps1 -Id local_...
#         .\scripts\register_sub_session.ps1 -NoStarts
#         .\scripts\register_sub_session.ps1 -Clear
#         .\scripts\register_sub_session.ps1 -Handover
# Exit-Code 0 = ok; jeder Fehler bricht per throw bzw. ErrorActionPreference Stop mit Exit 1 ab.
param(
    [string]$Id,
    [switch]$Lead,
    [switch]$NoStarts,
    [switch]$Clear,
    [switch]$Handover,
    [string]$MainRoot   # nur fuer den Test (scripts/dev/sprint_end_guard_test.ps1): Ordner statt des Haupt-Checkouts
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
if (-not $MainRoot) { $MainRoot = Split-Path (git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir) -Parent }
$dir = Join-Path $MainRoot '.claude'
$file = Join-Path $dir 'sub_sessions.txt'
$leadFile = Join-Path $dir 'lead_session.txt'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

if ($Clear) {
    if (Test-Path $file) { Remove-Item $file -Force }
    if (Test-Path $leadFile) {
        # no-starts: Ohne Unter-Session im Register sperrte enforce_lead_start_first.ps1 sonst die Unteragenten der Leitung (z. B. die Datenschutz-Pruefung).
        $lines = @([System.IO.File]::ReadAllLines($leadFile, $Utf8NoBom))
        if ($lines -notcontains 'no-starts') { [System.IO.File]::WriteAllLines($leadFile, [string[]]($lines + 'no-starts'), $Utf8NoBom) }
    }
    Write-Host 'Unter-Sessions ausgetragen; die Leitung bleibt eingetragen (-Handover am Ende der Checkliste, ein neuer Sprint beginnt mit -Lead).' -ForegroundColor Green
    exit 0
}
if ($Handover) {
    if (-not (Test-Path $leadFile)) { Write-Host 'Keine Leitung eingetragen.' -ForegroundColor Yellow; exit 0 }
    & (Join-Path $PSScriptRoot 'dev\sprint_end_check.ps1') -Upto 8
    if ($LASTEXITCODE -ne 0) { throw 'Die Sprint-Ende-Pruefung ist nicht gruen: keine Uebergabe (Befund oben).' }
    Remove-Item $leadFile -Force
    foreach ($f in $file) { if (Test-Path $f) { Remove-Item $f -Force } }
    Write-Host 'Leitung ausgetragen: Uebergabe.' -ForegroundColor Green
    exit 0
}
if ($Lead) {
    $self = $env:CLAUDE_CODE_HOST_SESSION_ID
    if ($self -notmatch '^local_[0-9a-f-]+$') { throw "Keine Session-Kennung in CLAUDE_CODE_HOST_SESSION_ID ('$self'); nur aus einer Claude-Session aufrufen." }
    [System.IO.File]::WriteAllLines($leadFile, [string[]]@($self), $Utf8NoBom)
    Write-Host "Leitung eingetragen: $self" -ForegroundColor Green
    exit 0
}
if ($NoStarts) {
    if (-not (Test-Path $leadFile)) { throw 'Keine Leitung eingetragen (erst -Lead).' }
    $lines = @([System.IO.File]::ReadAllLines($leadFile, $Utf8NoBom))
    if ($lines -notcontains 'no-starts') { [System.IO.File]::WriteAllLines($leadFile, [string[]]($lines + 'no-starts'), $Utf8NoBom) }
    Write-Host 'Leitung ohne Unter-Sessions: Unteragenten frei.' -ForegroundColor Green
    exit 0
}
if ($Id -notmatch '^local_[0-9a-f-]+$') { throw "Unerwartete Session-Kennung '$Id' (erwartet local_...)." }

$known = @()
if (Test-Path $file) { $known = @([System.IO.File]::ReadAllLines($file, $Utf8NoBom)) }
if ($known -notcontains $Id) { [System.IO.File]::WriteAllLines($file, [string[]]($known + $Id), $Utf8NoBom) }
Write-Host "Unter-Session eingetragen: $Id" -ForegroundColor Green
