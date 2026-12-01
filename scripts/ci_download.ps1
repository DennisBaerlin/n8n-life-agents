#Requires -Version 7.6
# ci_download.ps1 -- Programm-Download der CI mit Wiederholung (Waechter: scripts/ci_download_lint.ps1).
# Liegt -OutFile schon (Zwischenspeicher), passiert nichts; der Pfad traegt darum die Version. Geladen wird nach
# <OutFile>.part, erst die vollstaendige Datei bekommt den Namen. Invoke-WebRequest -MaximumRetryCount reicht nicht: GitHub
# meldet abgelaufene Download-Links mit HTTP 618 ("jwt:expired"), und den wiederholt PowerShell nicht.
# Usage:  ./scripts/ci_download.ps1 -Url <url> -OutFile <pfad> [-Attempts 5] [-DelaySec 5]
# Exit-Code 0 = Datei liegt da; sonst wirft das Skript. Test: scripts/dev/ci_download_test.ps1.
param(
    [Parameter(Mandatory)][string]$Url,
    [Parameter(Mandatory)][string]$OutFile,
    [int]$Attempts = 5,
    [double]$DelaySec = 5
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # PS 5.1 bremst den Download sonst um ein Vielfaches
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'lib\ci_retry.ps1')

if (Test-Path -LiteralPath $OutFile) { Write-Host "ci_download: aus dem Zwischenspeicher: $OutFile"; exit 0 }
$full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
[void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $full))
$part = "$full.part"
Invoke-CiRetry -What $Url -Attempts $Attempts -DelaySec $DelaySec {
    Invoke-WebRequest -Uri $Url -OutFile $part -UseBasicParsing -TimeoutSec 300
} | Out-Null
Move-Item -LiteralPath $part -Destination $full -Force
Write-Host "ci_download: geladen: $OutFile"
exit 0
