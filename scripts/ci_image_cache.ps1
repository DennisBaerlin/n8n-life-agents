#Requires -Version 5.1
# ci_image_cache.ps1 -- Fremd-Abbilder des Docker-Verbunds (die Digest-Pins in provisioning/compose/compose.yml, ohne master) fuer
# einen GitHub-Runner: liegt <ordner>/images.tar vor (actions/cache), wird es geladen, sonst einmal aus dem Netz gezogen und dort
# abgelegt. Grund: Docker Hub laesst ohne Anmeldung nur wenige Downloads je Stunde und Adresse zu ("toomanyrequests"), und jeder
# Job des aufgeteilten Laufs zoege n8n, postgres, caddy, ... sonst selbst. Nach dem Laden muss jedes Abbild unter seinem Digest
# auffindbar sein, sonst zoege Compose doch wieder aus dem Netz. Der klassische Abbild-Speicher des Runners (overlay2) vergisst
# beim Laden die Digests (gemessen: Laden + Nachziehen 72-89 s je Job); darum schaltet das Skript in GitHub Actions Docker vorher
# auf den containerd-Speicher um (Neustart des Docker-Dienstes: Container eines `services:`-Blocks waeren danach weg, der Job
# startet sie selbst). Cache-Schluessel darum mit "containerd" (ein Tar aus dem alten Speicher traegt keine Digests).
# Usage (CI):  pwsh -File scripts/ci_image_cache.ps1 -Dir "$RUNNER_TEMP/images" [-Extra registry:2@sha256:...]   # laden oder ziehen
#              pwsh -File scripts/ci_image_cache.ps1 -List                          # nur die Pins (eine Zeile je Abbild)
# Exit 0 = alle Abbilder lokal unter ihrem Digest; sonst throw.
param([string]$Dir, [string[]]$Extra = @(), [switch]$List)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$root = git -C $PSScriptRoot rev-parse --show-toplevel
$compose = [System.IO.File]::ReadAllText((Join-Path $root 'provisioning/compose/compose.yml'))
$refs = @([regex]::Matches($compose, '(?m)^\s+\w+:\s*&img_\w+\s+([a-z0-9./_-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64})\s*$') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
if (-not $refs) { throw 'ci_image_cache: keine Digest-Pins in compose.yml gefunden.' }
$refs = @($refs + @($Extra | ForEach-Object { $_ -split ',' } | Where-Object { $_ }) | Select-Object -Unique)
if ($List) { $refs; exit 0 }
if (-not $Dir) { throw 'ci_image_cache: -Dir <ordner> fehlt.' }

if ($env:GITHUB_ACTIONS -eq 'true' -and "$(& docker info -f '{{.Driver}}')".Trim() -ne 'overlayfs') {
    $cfgFile = '/etc/docker/daemon.json'
    $cfg = if (Test-Path $cfgFile) { [System.IO.File]::ReadAllText($cfgFile) | ConvertFrom-Json -AsHashtable } else { @{} }
    if (-not $cfg) { $cfg = @{} }
    if (-not $cfg.ContainsKey('features')) { $cfg['features'] = @{} }
    $cfg['features']['containerd-snapshotter'] = $true
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) 'daemon.json'
    [System.IO.File]::WriteAllText($tmp, ($cfg | ConvertTo-Json -Depth 6))
    & sudo cp $tmp $cfgFile; & sudo systemctl restart docker
    for ($i = 0; $i -lt 60 -and "$(& docker info -f '{{.Driver}}' 2>$null)".Trim() -ne 'overlayfs'; $i++) { Start-Sleep -Seconds 1 }
    if ("$(& docker info -f '{{.Driver}}')".Trim() -ne 'overlayfs') { throw 'ci_image_cache: Docker laeuft nach dem Neustart nicht mit dem containerd-Speicher.' }
    Write-Host 'ci_image_cache: Docker auf den containerd-Speicher umgestellt.'
}

function Test-Local([string]$Ref) { & docker image inspect $Ref *> $null; return $LASTEXITCODE -eq 0 }
$tar = Join-Path $Dir 'images.tar'
if (Test-Path $tar) {
    & docker load -i $tar | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'docker load scheiterte.' }
} else {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    foreach ($r in $refs) {
        # Docker Hub lehnt bei vielen gleichzeitigen Jobs ab; warten und wiederholen statt rot (Abstand waechst).
        for ($try = 1; $try -le 5; $try++) {
            & docker pull -q $r | Out-Host
            if ($LASTEXITCODE -eq 0) { break }
            if ($try -eq 5) { throw "docker pull $r scheiterte fuenfmal." }
            Start-Sleep -Seconds (20 * $try)
        }
    }
    & docker save -o $tar @refs
    if ($LASTEXITCODE -ne 0) { throw 'docker save scheiterte.' }
}
# Der klassische Abbild-Speicher (overlay2) vergisst beim Laden die Digests, nur der containerd-Speicher behaelt sie. Dann die
# Abbilder nachziehen (die Schichten sind schon da, es fehlt nur der Verweis) und sichtbar warnen: der Cache spart dann nichts.
$missing = @($refs | Where-Object { -not (Test-Local $_) })
if ($missing) {
    Write-Host "::warning title=Abbild-Cache::Digest nach dem Laden unbekannt (Abbild-Speicher ohne containerd?), ziehe nach: $($missing -join ', ')"
    foreach ($r in $missing) {
        for ($try = 1; $try -le 5; $try++) {
            & docker pull -q $r | Out-Host
            if ($LASTEXITCODE -eq 0) { break }
            if ($try -eq 5) { throw "docker pull $r scheiterte fuenfmal." }
            Start-Sleep -Seconds (20 * $try)
        }
    }
}
Write-Host "ci_image_cache: $($refs.Count) Abbilder lokal unter ihrem Digest."
