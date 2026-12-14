#Requires -Version 7.6
# owner_vermerk.ps1 -- die Leitung haelt ein Owner-Wort als Vermerk fest (Mechanik und Ablage: scripts/lib/owner_vermerk.ps1).
# Nur nach einem Owner-Wort im Chat aufrufen; der Wortlaut wird woertlich uebernommen, ohne ihn gibt es keinen Vermerk.
#
# Usage:  .\scripts\dev\owner_vermerk.ps1 -Art abnahme -Ref feat/s5-x -Wortlaut 'ja, so mergen'
#         .\scripts\dev\owner_vermerk.ps1 -Art push -Ref main -Wortlaut 'main pushen'
#         .\scripts\dev\owner_vermerk.ps1 -Art merge-ungeprueft -Ref feat/s5-x -Wortlaut 'ja, ohne gruene Pruefung mergen'
#         .\scripts\dev\owner_vermerk.ps1 -Art decke -Ref 'scripts/build/size_budget.json#k0123456789ab' -Wortlaut 'ja, anheben'
#         .\scripts\dev\owner_vermerk.ps1 -Art sprintende -Ref docker -Wortlaut 'Docker ist aus, Sprint-Ende ohne diese Pruefung'
#         .\scripts\dev\owner_vermerk.ps1 -List
# abnahme/push/merge-ungeprueft: -Ref ist Branch, Tag oder Commit und wird zum vollen Commit-Hash aufgeloest (der Vermerk gilt nur fuer genau
# diesen Stand). decke: -Ref woertlich aus der Meldung von scripts/ratchet_guard.ps1. sprintende: -Ref ist die Quelle der Sprint-Ende-Pruefung
# (docker, app-dateien, github, live), die nicht lesbar ist; die Sperre scripts/lib/sprint_end.ps1 laesst sie dann als vom Owner entschuldigt durch. -MainRoot/-Datum/-Session nur fuer den Test.
# Exit-Code 0 = geschrieben bzw. gelistet; 1 = Fehlbedienung; 2 = fremde -Session ausserhalb des Tests.
param(
    [ValidateSet('abnahme', 'decke', 'push', 'merge-ungeprueft', 'sprintende')][string]$Art,
    [string]$Ref, [string]$Wortlaut, [switch]$List,
    [string]$MainRoot, [string]$Datum, [string]$Session
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\owner_vermerk.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
$why = if ($Session -and "$Session" -cne "$env:CLAUDE_CODE_HOST_SESSION_ID") { Get-TestOnlySwitchReason -Switch Session -MainRoot $MainRoot -ScriptRoot $PSScriptRoot -Instead 'Die eigene Kennung kommt aus der Umgebung (CLAUDE_CODE_HOST_SESSION_ID).' }
if ($why) { [Console]::Error.WriteLine($why); exit 2 }

if (-not $MainRoot) { $MainRoot = Get-OwnerMainRoot $PSScriptRoot }
$dir = Join-Path $MainRoot '.local\owner_vermerke'

if ($List) {
    if (-not (Test-Path -LiteralPath $dir)) { Write-Host 'Keine Owner-Vermerke.'; exit 0 }
    foreach ($f in (Get-ChildItem -LiteralPath $dir -Filter '*.md' | Sort-Object LastWriteTime)) {
        $lines = [System.IO.File]::ReadAllLines($f.FullName, $Utf8)
        Write-Host ("{0}  {1}" -f $f.Name, (($lines | Where-Object { $_ -match '^(Ref|Datum):' }) -join '  '))
    }
    exit 0
}

if (-not $Art -or -not $Ref) { Write-Host 'FEHLER: -Art und -Ref sind Pflicht (oder -List).' -ForegroundColor Red; exit 1 }
if (-not $Wortlaut -or -not $Wortlaut.Trim()) { Write-Host 'FEHLER: -Wortlaut fehlt. Ein Vermerk entsteht nur mit dem woertlichen Owner-Wort.' -ForegroundColor Red; exit 1 }
if ($Wortlaut -match '[\r\n]') { Write-Host 'FEHLER: -Wortlaut einzeilig angeben.' -ForegroundColor Red; exit 1 }

if ($Art -eq 'sprintende') {
    if ($Ref -notin @('docker', 'app-dateien', 'github', 'live')) { Write-Host "FEHLER: sprintende braucht -Ref docker, app-dateien, github oder live (die Quelle, die nicht lesbar ist)." -ForegroundColor Red; exit 1 }
} elseif ($Art -ne 'decke') {
    $hash = (& git -C $MainRoot rev-parse --verify --quiet "$Ref^{commit}" 2>$null)
    if (-not $hash) { Write-Host "FEHLER: '$Ref' ist kein Commit im Repo." -ForegroundColor Red; exit 1 }
    $Ref = ([string]$hash).Trim()
} elseif ($Ref -notmatch '^[^#]+#.+$') {
    Write-Host "FEHLER: decke braucht -Ref '<datei>#<eintrag>' aus der Meldung von ratchet_guard." -ForegroundColor Red; exit 1
}

if (-not $Datum) { $Datum = (Get-Date).ToString('yyyy-MM-dd HH:mm') }
if (-not $Session) { $Session = $env:CLAUDE_CODE_HOST_SESSION_ID }
$path = Get-OwnerVermerkPath $MainRoot $Art $Ref
[void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path))
$text = "# Owner-Vermerk`nArt: $Art`nRef: $Ref`nWortlaut: $Wortlaut`nDatum: $Datum`nSession: $Session`n"
[System.IO.File]::WriteAllText($path, $text, $Utf8)
Write-Host "Vermerk $Art fuer $Ref geschrieben: $path"
exit 0
