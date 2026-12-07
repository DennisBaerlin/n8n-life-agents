#Requires -Version 7.6
# Traegt Sessions fuer die Leitungs-Hooks ein. Beide Dateien liegen gitignored im Haupt-Checkout. -Clear traegt aus und verlangt
# ausdruecklich, wen: -Clear -Id <local_...> nur diese eine Unter-Session, -Clear -All (Sprint-Ende, Schritt 5) das ganze Register.
# -Clear allein bricht ab (es leerte frueher still alles, auch bei -Id). Wird das Register leer, haengt -Clear der Leitungs-Datei
# no-starts an (Unteragenten bleiben frei); die Datei selbst bleibt, damit die Sperre der Uebergabe (sprint_end_guard.ps1)
# die Leitung weiter erkennt. Erst -Handover loescht sie, und nur wenn scripts/dev/sprint_end_check.ps1 alle Schritte 1-8 gruen meldet.
# -Id gilt nur mit -Clear oder allein (Eintragen); mit -Lead/-NoStarts/-Handover bricht das Skript ab, statt -Id zu ignorieren.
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
#         .\scripts\register_sub_session.ps1 -Clear -Id local_...
#         .\scripts\register_sub_session.ps1 -Clear -All
#         .\scripts\register_sub_session.ps1 -Handover
# Exit-Code 0 = ok; jeder Fehler bricht per throw bzw. ErrorActionPreference Stop mit Exit 1 ab.
param(
    [string]$Id,
    [switch]$Lead,
    [switch]$NoStarts,
    [switch]$Clear,
    [switch]$All,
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

# Jeder Schalter, der nicht zum gewaehlten Modus gehoert, bricht ab: ein still ignoriertes -Id leerte das ganze Register.
$modes = @(@($Lead, $NoStarts, $Clear, $Handover) | Where-Object { $_ }).Count
if ($modes -gt 1) { throw 'Nur ein Modus je Aufruf (-Lead, -NoStarts, -Clear, -Handover).' }
if ($All -and -not $Clear) { throw '-All gehoert nur zu -Clear.' }
if ($Id -and ($Lead -or $NoStarts -or $Handover)) { throw '-Id gehoert nur zu -Clear oder allein (Eintragen), nicht zu -Lead, -NoStarts oder -Handover.' }

# Die Schreibzeit der Leitungs-Datei sagt, seit wann die Leitung angemeldet ist (Test-SprintEndNewLead, scripts/lib/sprint_end.ps1):
# Ein Nachtrag oder die erneute Anmeldung derselben Session behaelt sie, sonst gaelte die alte Leitung nach "Uebergabe:" als die neue.
function Write-LeadFile([string[]]$Lines) {
    $since = $null
    if ((Test-Path -LiteralPath $leadFile) -and @([System.IO.File]::ReadAllLines($leadFile, $Utf8NoBom))[0] -eq $Lines[0]) { $since = [System.IO.File]::GetLastWriteTimeUtc($leadFile) }
    [System.IO.File]::WriteAllLines($leadFile, $Lines, $Utf8NoBom)
    if ($since) { [System.IO.File]::SetLastWriteTimeUtc($leadFile, $since) }
}

if ($Clear) {
    if ($All -and $Id) { throw '-Clear: entweder -Id <local_...> (eine Session) oder -All (alle), nicht beides.' }
    if (-not $All -and -not $Id) { throw '-Clear verlangt -Id <local_...> (nur diese Unter-Session) oder -All (das ganze Register, Sprint-Ende).' }
    if ($Id) {
        if ($Id -notmatch '^local_[0-9a-f-]+$') { throw "Unerwartete Session-Kennung '$Id' (erwartet local_...)." }
        $known = @(); if (Test-Path $file) { $known = @([System.IO.File]::ReadAllLines($file, $Utf8NoBom)) }
        if ($known -notcontains $Id) { Write-Host "Unter-Session nicht eingetragen: $Id (Register unveraendert)." -ForegroundColor Yellow; exit 0 }
        $rest = @($known | Where-Object { $_ -ne $Id })
        if ($rest.Count -gt 0) {
            [System.IO.File]::WriteAllLines($file, [string[]]$rest, $Utf8NoBom)
            Write-Host "Unter-Session ausgetragen: $Id ($($rest.Count) weitere bleiben eingetragen)." -ForegroundColor Green
            exit 0
        }
    }
    if (Test-Path $file) { Remove-Item $file -Force }
    if (Test-Path $leadFile) {
        # no-starts: Ohne Unter-Session im Register sperrte enforce_lead_start_first.ps1 sonst die Unteragenten der Leitung (z. B. die Datenschutz-Pruefung).
        $lines = @([System.IO.File]::ReadAllLines($leadFile, $Utf8NoBom))
        if ($lines -notcontains 'no-starts') { Write-LeadFile ($lines + 'no-starts') }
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
    Write-LeadFile @($self)
    Write-Host "Leitung eingetragen: $self" -ForegroundColor Green
    exit 0
}
if ($NoStarts) {
    if (-not (Test-Path $leadFile)) { throw 'Keine Leitung eingetragen (erst -Lead).' }
    $lines = @([System.IO.File]::ReadAllLines($leadFile, $Utf8NoBom))
    if ($lines -notcontains 'no-starts') { Write-LeadFile ($lines + 'no-starts') }
    Write-Host 'Leitung ohne Unter-Sessions: Unteragenten frei.' -ForegroundColor Green
    exit 0
}
if ($Id -notmatch '^local_[0-9a-f-]+$') { throw "Unerwartete Session-Kennung '$Id' (erwartet local_...)." }

$known = @()
if (Test-Path $file) { $known = @([System.IO.File]::ReadAllLines($file, $Utf8NoBom)) }
if ($known -notcontains $Id) { [System.IO.File]::WriteAllLines($file, [string[]]($known + $Id), $Utf8NoBom) }
Write-Host "Unter-Session eingetragen: $Id" -ForegroundColor Green
