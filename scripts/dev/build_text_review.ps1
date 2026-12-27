#Requires -Version 7.6
# build_text_review.ps1 -- Text-Vorschau fuer die Laien-Pruefung von Nutzer-Texten (Skill /clarify, preview.md): schreibt jede
# Aenderung an Nutzer-Texten seit dem Ausgangsstand nach .local/ui_review/<Name>/nachher/texte.md. Die Session fuellt je Nachricht
# "Wann kommt das" und "Wer sieht es" aus, dann liest der Pruef-Agent (.claude/agents/reviewer.md) den Ordner und seine Meldungen
# kommen mit Erledigt-Vermerk nach bericht.md. In nachrichten.md daneben setzt die Session die fertigen Nachrichten zusammen, wie sie im
# Chat stehen; derselbe Agent liest sie im Auftrag "Laie" ohne Projektwissen, seine Zeilen kommen auch nach bericht.md.
# Erst dann setzt scripts/ui_text_review_stamp.ps1 den Stempel.
# Ausgangsstand: der juengste gestempelte Vorfahre, sonst der Abzweig von main (Get-UiTextReviewBase in scripts/lib/ui_text_review.ps1).
# Die Kopfzeile traegt Ausgang, Stand und Fingerabdruck der Aenderungen; das Stempel-Skript vergleicht sie mit dem Commit.
# Usage:  .\scripts\dev\build_text_review.ps1 -Name kredit-laeuft-aus [-Ref HEAD] [-Base <ref>]
# Vorhandene bericht.md und nachrichten.md wandern nach .local/ui_review/<Name>/frueher/ (Meldung in Gelb), die Vorschau braucht einen neuen.
# Exit 0 = Vorschau geschrieben oder keine Text-Aenderung; 1 = Stand oder -Base nicht aufloesbar, kein Ausgangsstand (weder Stempel noch main).
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]+$')][string]$Name,
    [string]$Ref = 'HEAD',
    [string]$Base
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$u8 = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $PSScriptRoot '..\lib\owner_machine.ps1')
. (Join-Path $PSScriptRoot '..\lib\ui_text_review.ps1')
$MainRoot = Get-MainCheckoutRoot $RepoRoot

$head = [string](& git -C $RepoRoot rev-parse --verify -q "$Ref^{commit}")
if (-not $head) { Write-Host "Stand '$Ref' nicht aufloesbar." -ForegroundColor Red; exit 1 }
$baseSha = if ($Base) { [string](& git -C $RepoRoot rev-parse --verify -q "$Base^{commit}") } else { Get-UiTextReviewBase $RepoRoot $MainRoot $head }
if (-not $baseSha) { Write-Host "Ausgang '$Base' nicht aufloesbar." -ForegroundColor Red; exit 1 }

$changes = Get-UiTextChanges $RepoRoot $baseSha $head
if ($changes.keys.Count -eq 0 -and $changes.files.Count -eq 0) { Write-Host 'Keine Aenderung an Nutzer-Texten, keine Laien-Pruefung noetig.' -ForegroundColor Green; exit 0 }

function Format-UiText($Text) {
    if ($null -eq $Text) { return '    (nicht vorhanden)' }
    (($Text -split "`n") | ForEach-Object { "    $_" }) -join "`n"
}
$l = New-Object System.Collections.Generic.List[string]
$l.Add("<!-- ui-text-review base=$baseSha head=$head changes=$(Get-UiTextChangesHash $changes) -->")
$l.Add('# Text-Vorschau fuer die Laien-Pruefung')
$l.Add('')
$l.Add('Je Nachricht: wann sie kommt, wer sie sieht, Text vorher und nachher. Platzhalter in geschweiften Klammern setzt der Bot mit echten Werten ein.')
foreach ($k in $changes.keys) {
    $l.Add(''); $l.Add("## $($k.key)"); $l.Add('')
    $l.Add('- Wann kommt das: <ausfuellen: Ausloeser, ungefragt ja/nein>')
    $l.Add('- Wer sieht es: <ausfuellen: Rolle>')
    $l.Add(''); $l.Add('Vorher:'); $l.Add(''); $l.Add((Format-UiText $k.before))
    $l.Add(''); $l.Add('Nachher:'); $l.Add(''); $l.Add((Format-UiText $k.after))
}
# Oberflaechen-Dateien (Mini-App, Wizard, Desktop) haben keinen Schluessel-Katalog: Der Pruef-Agent liest ihre Text-Aenderung als Diff.
$surface = @($changes.files | Where-Object { Test-UiTextSurfaceFile $_ })
foreach ($f in $surface) {
    $l.Add(''); $l.Add("## Datei: $f"); $l.Add('')
    $l.Add('- Wann kommt das: <ausfuellen: Ausloeser = Bildschirm oder Schritt, wo der Text steht>')
    $l.Add('- Wer sieht es: <ausfuellen: Rolle>')
    $l.Add(''); $l.Add('Aenderung (- vorher, + nachher):'); $l.Add(''); $l.Add('```diff')
    foreach ($d in @(& git -C $RepoRoot -c core.quotepath=off diff --no-color -U2 $baseSha $head -- $f | Where-Object { $_ -notmatch '^(diff --git|index |--- |\+\+\+ |new file mode|deleted file mode)' })) { $l.Add([string]$d) }
    $l.Add('```')
}
$rest = @($changes.files | Where-Object { $surface -notcontains $_ })
if ($rest.Count -gt 0) {
    $l.Add(''); $l.Add('## Weitere geaenderte Dateien (Uebersetzungen, Karten-Vorlagen)'); $l.Add('')
    foreach ($f in $rest) { $l.Add("- $f") }
}
$dir = Join-Path $RepoRoot ".local\ui_review\$Name\nachher"
New-Item -ItemType Directory -Force $dir | Out-Null
$out = Join-Path $dir 'texte.md'
# Ein alter Bericht gehoert zu einer alten Vorschau; in nachher\ stehen gelassen koennte er den Stempel fuer ungelesenen Text tragen.
# Er wandert sichtbar nach <Name>\frueher\ (ausserhalb des Ordners, den Pruef-Agent und Stempel lesen), weil seine Vermerke fuer
# den naechsten Bericht noch gebraucht werden; still loeschen verlor sie.
foreach ($part in 'bericht', 'nachrichten') {
    $file = Join-Path $dir "$part.md"
    if (-not (Test-Path -LiteralPath $file)) { continue }
    $old = Join-Path $RepoRoot ".local\ui_review\$Name\frueher"
    New-Item -ItemType Directory -Force $old | Out-Null
    $moved = Join-Path $old "$part-$((Get-Item -LiteralPath $file).LastWriteTime.ToString('yyyyMMdd-HHmmss-fff')).md"
    Move-Item -LiteralPath $file $moved
    if ($part -eq 'bericht') { Write-Host "Alter Bericht gehoert zur alten Vorschau, verschoben nach $moved. Pruef-Agent erneut laufen lassen; Vermerke von dort uebernehmen, wo sie noch passen." -ForegroundColor Yellow }
}
$live = @($changes.keys | Where-Object { $null -ne $_.after } | ForEach-Object { $_.key })
if ($live.Count -gt 0) {
    $m = @($l[0], '# Fertige Nachrichten', '', 'So kommen sie im Chat an. Knöpfe stehen in eckigen Klammern, ein Bild als Zeile Bild: <Datei>.', '',
        'Noch zuzuordnen (Zeile loeschen, wenn verteilt):', "<!-- offen: $($live -join ', ') -->", '',
        '## Nachricht 1', '<!-- texte: <ausfuellen: Schluessel dieser Nachricht, mit Komma> -->', 'Vorher: <ausfuellen: was die Person davor getan hat, oder dass die Nachricht ungefragt kommt>', '',
        '    <ausfuellen: die ganze Nachricht mit Beispielwerten; je Nachricht ein Abschnitt mit genau den Texten, die sie enthaelt>', '',
        '## Ohne Nachricht', '')
    [System.IO.File]::WriteAllText((Join-Path $dir 'nachrichten.md'), ($m -join "`n") + "`n", $u8)
    Write-Host "Fertige Nachrichten: nachrichten.md daneben ausfuellen; Texte ohne eigene Nachricht unten als '- <schluessel>: <grund>'." -ForegroundColor Green
}
[System.IO.File]::WriteAllText($out, ($l -join "`n") + "`n", $u8)
Write-Host "Text-Vorschau: $out ($($changes.keys.Count) Schluessel, $($changes.files.Count) weitere Dateien). Jetzt 'Wann kommt das' und 'Wer sieht es' ausfuellen." -ForegroundColor Green
exit 0
