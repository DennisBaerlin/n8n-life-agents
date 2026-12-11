#Requires -Version 7.6
# release_text.ps1 -- ersetzt den Text eines veroeffentlichten Releases bei GitHub ueber Claudes App-Kennung (scripts/lib/github_app_cli.ps1),
# etwa wenn ein persoenlicher Hinweis darin steht (Skill /privacy-incident, Weg nach Owner-Entscheid). Vorher dieselbe Pruefung wie der
# Hook dev_cycle_guard fuer oeffentliche Texte: scripts/privacy_lint.ps1 -TextFile; mit Fund wird nichts gesendet. Die Nachricht der Marke
# und docs/releases/<tag>.md aendert das nicht (Datei bzw. Marke, eigene Zeilen im Skill). Kein Rueckfall auf den Owner-Zugang; das
# Token steht in keiner Ausgabe.
# Usage:
#   .\scripts\dev\release_text.ps1 -Tag v0.58.0 -File <neutraler-text.md>
#   -Rest { param($Method, $Uri, $Token, $Body) ... }, -AppDir, -TokenScript, -LintScript nur fuer den Test (scripts/dev/release_text_test.ps1).
# Exit 0 = ersetzt, 1 = GitHub lehnt ab oder kennt das Release nicht (Meldung nennt den HTTP-Status), 2 = Eingabe unbrauchbar, Fund der
# Datenschutz-Pruefung oder kein Zugang.
param(
    [Parameter(Mandatory)][string]$Tag,
    [Parameter(Mandatory)][string]$File,
    [scriptblock]$Rest,
    [string]$AppDir, [string]$TokenScript, [string]$LintScript
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\github_app_cli.ps1')
. (Join-Path $PSScriptRoot '..\lib\release_tag.ps1')

function Stop-Input([string]$Why) { Write-Host "  [FAIL] $Why" -ForegroundColor Red; exit 2 }

try { $null = Get-ReleaseTagKind $Tag } catch { Stop-Input $_.Exception.Message }
if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { Stop-Input "Datei '$File' fehlt." }
$text = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $File).ProviderPath, [System.Text.UTF8Encoding]::new($false))
if (-not $text.Trim()) { Stop-Input "Datei '$File' ist leer." }

if (-not $LintScript) { $LintScript = Join-Path $PSScriptRoot '..\privacy_lint.ps1' }
& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $LintScript -TextFile $File
if ($LASTEXITCODE -ne 0) { Stop-Input 'privacy_lint meldet Funde (oben): Text neutral fassen, dann erneut.' }

$token = ''
try {
    $slug = Get-GitHubRepoSlug $PSScriptRoot
    $token = Get-CliGitHubAppToken $slug $AppDir $TokenScript
} catch { Stop-Input "kein Zugang: $(Hide-GitHubAppToken $_.Exception.Message $token)" }
if (-not $Rest) { $Rest = $script:GitHubAppCliRest }

$base = "https://api.github.com/repos/$slug/releases"
try {
    # Nur veroeffentlichte Releases (ein Entwurf hat noch keinen oeffentlichen Text, den Job sign veroeffentlicht ihn).
    $rel = & $Rest 'GET' "$base/tags/$Tag" $token $null
    $null = & $Rest 'PATCH' "$base/$([long]$rel.id)" $token (@{ body = $text } | ConvertTo-Json -Compress)
} catch {
    $code = Get-CliHttpStatus $_
    Write-Host "  [FAIL] GitHub ersetzt den Text von $Tag nicht$(if ($code) { " (HTTP $code)" })." -ForegroundColor Red
    exit 1
}
Write-Host "  [OK] Text von $Tag ersetzt: https://github.com/$slug/releases/tag/$Tag (aeltere Fassungen koennen in Caches bleiben)." -ForegroundColor Green
exit 0
