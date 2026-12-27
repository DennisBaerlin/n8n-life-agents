#Requires -Version 7.6
# ui_text_review_stamp.ps1 -- schreibt den Laien-Pruefstempel (Skill /clarify, preview.md) fuer einen Commit nach
# .local/ui_text_review_stamps/<commit>.json im Haupt-Checkout. Die Sperre vor jedem Push (scripts/privacy_outgoing.ps1 -Check)
# verlangt ihn fuer jeden ausgehenden Commit, der Nutzer-Texte aendert (Liste und Deckung: scripts/lib/ui_text_review.ps1).
# Der Stempel entsteht nur, wenn der Ordner der Pruefung belegt, dass sie alle Text-Aenderungen seit dem Ausgangsstand abdeckt:
#   - texte.md (scripts/dev/build_text_review.ps1) nennt in der Kopfzeile genau diesen Ausgang, diesen Commit und den Fingerabdruck
#     der Aenderungen, die das Skript selbst neu ausrechnet; kein Feld "<ausfuellen...>" ist offen.
#   - bericht.md enthaelt die Ausgabe des Pruef-Agenten mit der Zeile "Geprueft:" (Umlaut erlaubt), und jede Meldungszeile
#     (erkannt am festen Ende "Sicherheit: ...", Get-UiTextReportFindings) endet mit "-> behoben" oder "-> begruendet: <Grund>" (Pfeil auch als Unicode), oder es steht "Keine Meldung.";
#     bericht.md ist nicht aelter als texte.md.
#   - nachrichten.md zeigt jeden geaenderten Katalog-Text in einer fertigen Nachricht oder nennt den Grund, warum in keiner, und
#     bericht.md hat je Nachricht die Zeile des Lesers ohne Projektwissen (Get-UiTextMessagesProblem).
# Beruehren Commits Text-Dateien, ohne dass sich unterm Strich ein Text aendert, gibt es den Stempel ohne Bericht.
# Ob der Agent wirklich lief, sieht das Skript nicht; das schreibt der Skill vor. Der Stempel speichert nur Hashes und Zahlen, der
# Bericht liegt daneben als <commit>.report.md (beides nur in .local/, nie im Repo); die Sperre rechnet beides nach.
# Nebenbei loescht es Stempel fuer Commits, die origin/main schon enthaelt.
# Usage:  .\scripts\ui_text_review_stamp.ps1 -Dir .local\ui_review\<name>\nachher [-Ref HEAD] [-Base <vorfahre>]
# Exit 0 = Stempel gesetzt oder keine Text-Aenderung; 1 = kein Stempel (Grund in der Ausgabe).
param(
    [Parameter(Mandatory)][string]$Dir,
    [string]$Ref = 'HEAD',
    [string]$Base
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$u8 = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $PSScriptRoot 'lib\owner_machine.ps1')
. (Join-Path $PSScriptRoot 'lib\ui_text_review.ps1')
$MainRoot = Get-MainCheckoutRoot $RepoRoot
function Stop-Stamp([string]$Why) { Write-Host "Kein Laien-Pruefstempel: $Why" -ForegroundColor Red; exit 1 }

$head = [string](& git -C $RepoRoot rev-parse --verify -q "$Ref^{commit}")
if (-not $head) { Stop-Stamp "Stand '$Ref' nicht aufloesbar." }
# Ausnahme wie beim Datenschutz-Stempel: ungestagte Vorschau-Eintraege in .claude/launch.json.
$dirty = @(& git -C $RepoRoot status --porcelain | Where-Object { $_ -and $_ -cne ' M .claude/launch.json' })
if ($dirty.Count -gt 0) { Stop-Stamp "Der Arbeitsbaum ist nicht sauber ($($dirty[0]))." }
$baseSha = if ($Base) { [string](& git -C $RepoRoot rev-parse --verify -q "$Base^{commit}") } else { Get-UiTextReviewBase $RepoRoot $MainRoot $head }
if (-not $baseSha) { Stop-Stamp "Ausgang '$Base' nicht aufloesbar." }
# Ein fremder Ausgang (kein Vorfahre) liesse den Stempel Commits decken, deren Text die Pruefung nie gesehen hat.
if (-not (Test-UiTextAncestor $RepoRoot $baseSha $head)) { Stop-Stamp "Ausgang $($baseSha.Substring(0, 8)) ist kein Vorfahre von $($head.Substring(0, 8))." }
$textCommits = @(Get-UiTextCommits $RepoRoot @("$baseSha..$head"))
if ($baseSha -eq $head) { Stop-Stamp 'Ausgang = Stand (main enthaelt den Stand schon?): mit -Base <letzter veroeffentlichter Stand> aufrufen.' }

function Write-UiTextStamp($Body) {
    $stampDir = Get-UiTextStampDir $MainRoot
    New-Item -ItemType Directory -Force $stampDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $stampDir "$head.json"), ($Body | ConvertTo-Json -Compress), $u8)
    # Aufraeumen: Stempel fuer Commits, die origin/main schon enthaelt, braucht keine Sperre mehr; sonst liest jeder Push alle je
    # geschriebenen Stempel.
    foreach ($s in @(Read-UiTextStamps $MainRoot)) {
        if ($s.commit -ne $head -and (Test-UiTextAncestor $RepoRoot $s.commit 'origin/main')) {
            Remove-Item -LiteralPath (Join-Path $stampDir "$($s.commit).json"), (Join-Path $stampDir "$($s.commit).report.md") -ErrorAction SilentlyContinue
        }
    }
}

$changes = Get-UiTextChanges $RepoRoot $baseSha $head
if ($changes.keys.Count -eq 0 -and $changes.files.Count -eq 0) {
    if ($textCommits.Count -eq 0) { Write-Host 'Kein Stempel noetig: keine Aenderung an Nutzer-Texten.' -ForegroundColor Green; exit 0 }
    # Commits beruehren Text-Dateien, unterm Strich bleibt aber jeder Text gleich (Aenderung und Ruecknahme, nur umsortiert):
    # nichts zu lesen, die Sperre braucht trotzdem einen Stempel.
    Write-UiTextStamp ([ordered]@{ commit = $head; base = $baseSha; reviewed_at = [datetime]::UtcNow.ToString('o'); keys = 0; files = 0; findings = 0; net_unchanged = $true })
    Write-Host "Laien-Pruefstempel gesetzt fuer $($head.Substring(0, 8)): Text-Dateien beruehrt, aber kein Text geaendert." -ForegroundColor Green
    exit 0
}

if (-not [System.IO.Path]::IsPathRooted($Dir)) { $Dir = Join-Path $RepoRoot $Dir }
$texte = Join-Path $Dir 'texte.md'; $bericht = Join-Path $Dir 'bericht.md'
if (-not (Test-Path -LiteralPath $texte)) { Stop-Stamp "texte.md fehlt in $Dir (scripts/dev/build_text_review.ps1)." }
if (-not (Test-Path -LiteralPath $bericht)) { Stop-Stamp "bericht.md fehlt in $Dir (Ausgabe des Pruef-Agenten mit Erledigt-Vermerken)." }
$t = [System.IO.File]::ReadAllText($texte, $u8)
$want = "<!-- ui-text-review base=$baseSha head=$head changes=$(Get-UiTextChangesHash $changes) -->"
if (-not $t.StartsWith($want, [System.StringComparison]::Ordinal)) {
    Stop-Stamp 'texte.md deckt nicht genau die Text-Aenderungen von Ausgang bis Commit ab (neu bauen, neu pruefen).'
}
if ($t -match '<ausfuellen') { Stop-Stamp "texte.md hat offene Felder 'Wann kommt das' / 'Wer sieht es'." }
# Ein Bericht, der aelter ist als die Vorschau (Neubau oder spaeter ausgefuellte Felder), hat sie so nicht gesehen.
if ((Get-Item -LiteralPath $bericht).LastWriteTimeUtc -lt (Get-Item -LiteralPath $texte).LastWriteTimeUtc) { Stop-Stamp 'bericht.md ist aelter als die Vorschau: Pruef-Agent erneut laufen lassen.' }

$lines = @([System.IO.File]::ReadAllLines($bericht, $u8))
$problem = Get-UiTextReportProblem $lines
if ($problem) { Stop-Stamp "bericht.md $problem." }
if (@($changes.keys | Where-Object { $null -ne $_.after }).Count -gt 0) {
    $messages = Join-Path $Dir 'nachrichten.md'
    if (-not (Test-Path -LiteralPath $messages)) { Stop-Stamp "nachrichten.md fehlt in $Dir (scripts/dev/build_text_review.ps1)." }
    $msgText = [System.IO.File]::ReadAllText($messages, $u8)
    if (-not $msgText.StartsWith($want, [System.StringComparison]::Ordinal)) { Stop-Stamp 'nachrichten.md gehoert zu einem anderen Stand (neu bauen, neu lesen lassen).' }
    if ((Get-Item -LiteralPath $bericht).LastWriteTimeUtc -lt (Get-Item -LiteralPath $messages).LastWriteTimeUtc) { Stop-Stamp 'bericht.md ist aelter als nachrichten.md: Leser erneut laufen lassen.' }
    $problem = Get-UiTextMessagesProblem $msgText $changes $lines
    if ($problem) { Stop-Stamp "$problem." }
}
$findings = @(Get-UiTextReportFindings $lines)

# Der Bericht liegt als <commit>.report.md neben dem Stempel: Die Sperre prueft ihn nach (Test-UiTextStampValid), auch wenn der
# Ordner der Vorschau laengst geloescht ist.
$stampDir = Get-UiTextStampDir $MainRoot
New-Item -ItemType Directory -Force $stampDir | Out-Null
Copy-Item -LiteralPath $bericht (Join-Path $stampDir "$head.report.md") -Force
Write-UiTextStamp ([ordered]@{ commit = $head; base = $baseSha; reviewed_at = [datetime]::UtcNow.ToString('o'); changes_sha256 = (Get-UiTextChangesHash $changes)
        report_sha256 = (Get-UiTextFileHash $bericht); keys = $changes.keys.Count; files = $changes.files.Count; findings = $findings.Count })
Write-Host "Laien-Pruefstempel gesetzt fuer $($head.Substring(0, 8)) (seit $($baseSha.Substring(0, 8)): $($changes.keys.Count) Schluessel, $($changes.files.Count) weitere Dateien, $($findings.Count) Meldungen)." -ForegroundColor Green
exit 0
