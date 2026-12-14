#Requires -Version 7.6
# preview_review_stamp.ps1 -- schreibt den Vorschau-Stempel (Charta 1, Skill /build-ui §4) fuer alle Vorschau-Dateien eines Ordners
# nach .local/preview_review_stamps/<id>.json im Haupt-Checkout. Die Sperre .claude/hooks/enforce_preview_review.ps1 laesst eine
# Vorschau nur mit ihm an den Owner (SendUserFile, Vorschau-Seite, Karte). Regeln: scripts/lib/preview_review.ps1.
# Der Stempel entsteht nur, wenn:
#   - der Ordner mindestens ein PNG enthaelt (Vorschau immer als Bild; HTML hoechstens zusaetzlich);
#   - bericht.md darin die Ausgabe des Pruef-Agenten ui-review traegt: Zeile "Geprueft:", je Meldung "-> behoben",
#     "-> begruendet: <Grund>" oder "-> Wahl: <Empfehlung>", oder "Keine Meldung.";
#   - bericht.md nicht aelter ist als jedes Bild (ein danach neu gerendertes Bild hat der Agent nicht gesehen).
# Ob der Agent wirklich lief, sieht das Skript nicht; das schreibt der Skill vor. Gestempelt werden die Pruefsummen aller Bilder
# und HTML-Dateien des Ordners (rekursiv, ohne frueher\); der Bericht liegt daneben als <id>.report.md (nur .local/, nie im Repo).
# Usage:  .\scripts\preview_review_stamp.ps1 -Dir .local\vorschau\<name>
# Exit 0 = Stempel gesetzt; 1 = kein Stempel (Grund in der Ausgabe).
param([Parameter(Mandatory)][string]$Dir)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$u8 = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $PSScriptRoot 'lib\owner_machine.ps1')
. (Join-Path $PSScriptRoot 'lib\preview_review.ps1')
$MainRoot = Get-MainCheckoutRoot $RepoRoot
function Stop-Stamp([string]$Why) { Write-Host "Kein Vorschau-Stempel: $Why" -ForegroundColor Red; exit 1 }

if (-not [System.IO.Path]::IsPathRooted($Dir)) { $Dir = Join-Path (Get-Location).Path $Dir }
if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { Stop-Stamp "Ordner $Dir fehlt." }
$Dir = (Resolve-Path -LiteralPath $Dir).Path
$files = @(Get-PreviewDirFiles $Dir)
$images = @($files | Where-Object { $_.Name -match (Get-PreviewImageExtRx) })
if (-not ($images | Where-Object { $_.Extension -ieq '.png' })) { Stop-Stamp "kein PNG in $Dir (Vorschau immer als einzelne PNG-Dateien, HTML hoechstens zusaetzlich)." }
$bericht = Join-Path $Dir 'bericht.md'
if (-not (Test-Path -LiteralPath $bericht)) { Stop-Stamp "bericht.md fehlt in $Dir (Ausgabe des Pruef-Agenten ui-review mit Erledigt-Vermerken)." }
$lines = @([System.IO.File]::ReadAllLines($bericht, $u8))
$problem = Get-PreviewReportProblem $lines
if ($problem) { Stop-Stamp "bericht.md $problem." }
$reportTime = (Get-Item -LiteralPath $bericht).LastWriteTimeUtc
$newer = @($images | Where-Object { $_.LastWriteTimeUtc -gt $reportTime })
if ($newer.Count -gt 0) { Stop-Stamp "bericht.md ist aelter als $($newer[0].Name): ui-review erneut auf den neuen Bildern laufen lassen." }

$entries = @($files | ForEach-Object { [ordered]@{ name = [System.IO.Path]::GetRelativePath($Dir, $_.FullName); sha256 = (Get-UiTextFileHash $_.FullName) } })
$sha = [System.Security.Cryptography.SHA256]::Create()
$id = -join ($sha.ComputeHash($u8.GetBytes((@($entries | ForEach-Object { $_.sha256 }) -join "`n") + "`n" + (Get-UiTextFileHash $bericht))) | Select-Object -First 16 | ForEach-Object { $_.ToString('x2') })
$stampDir = Get-PreviewStampDir $MainRoot
New-Item -ItemType Directory -Force $stampDir | Out-Null
Copy-Item -LiteralPath $bericht (Join-Path $stampDir "$id.report.md") -Force
$findings = @(Get-UiTextReportFindings $lines)
$body = [ordered]@{ dir = $Dir; reviewed_at = [datetime]::UtcNow.ToString('o'); files = $entries; report_sha256 = (Get-UiTextFileHash $bericht); findings = $findings.Count }
[System.IO.File]::WriteAllText((Join-Path $stampDir "$id.json"), ($body | ConvertTo-Json -Compress -Depth 5), $u8)
Write-Host "Vorschau-Stempel gesetzt fuer $Dir ($($files.Count) Dateien, davon $($images.Count) Bilder; $($findings.Count) Meldungen erledigt)." -ForegroundColor Green
exit 0
