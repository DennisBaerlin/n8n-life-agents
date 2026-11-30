#Requires -Version 5.1
# ci_images.ps1 -- Fremd-Abbilder der CI auf ghcr.io spiegeln und den Spiegel pruefen. Die Liste leitet scripts/lib/ci_images.ps1
# aus dem Baum ab. Die Gate-Jobs laden nur noch ueber den Spiegel (scripts/ci/hub_mirror.sh), Docker Hub ist dort gesperrt;
# lokal und beim Nutzer-Installer aendert sich nichts.
#
# Aufruf:
#   .\scripts\ci_images.ps1 -List                  # abgeleitete Liste mit Fundstellen und Spiegel-Tags (offline)
#   ./scripts/ci_images.ps1 -Mirror -Owner <o>     # nur Workflow mirror-images.yml: kopiert, was fehlt oder veraltet ist
#   ./scripts/ci_images.ps1 -Check -Owner <o>      # jeder Tag im Spiegel da, gepinnte mit genau dem Digest des Pins
#   ./scripts/ci_images.ps1 -Preflight             # im Job nach hub_mirror.sh start: jedes gepinnte Abbild ueber den Spiegel da?
# -Mirror/-Check brauchen skopeo und bash (auf den ubuntu-Runnern vorhanden) und eine Anmeldung an ghcr.io (skopeo login).
# Kopie mit skopeo copy --all --preserve-digests: alle Plattformen, Index unveraendert, also gleicher Digest wie das Original
# (docker buildx imagetools create baut den Index neu und darf den Digest aendern). Ungepinnte Abbilder werden ueber den Digest
# kopiert, den Docker Hub fuer den Tag gerade nennt, und danach dagegen geprueft.
# -Preflight fragt den Spiegel ueber den lokalen Umleiter (-MirrorUrl) nach jedem Pin. Fehlt einer, laeuft meist gerade
# mirror-images.yml (Push mit neuem Pin startet ihn zugleich mit den Gates): warten bis -WaitSeconds, dann mit Namen abbrechen.
# Exit-Code = Anzahl Fehler.
param(
    [switch]$List,
    [switch]$Mirror,
    [switch]$Check,
    [switch]$Preflight,
    [string]$Owner = $env:GITHUB_REPOSITORY_OWNER,
    [string]$MirrorUrl = 'http://127.0.0.1:5555',
    [int]$WaitSeconds = 900,
    [string]$Root
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'lib/ci_images.ps1')
if (-not $Root) { $Root = (git -C $PSScriptRoot rev-parse --show-toplevel) }
if (@($List, $Mirror, $Check, $Preflight | Where-Object { $_ }).Count -ne 1) { throw 'Genau einer von -List, -Mirror, -Check, -Preflight.' }

$images = @(Get-CiForeignImages -Root $Root)
if ($List) {
    foreach ($i in $images) {
        Write-Host ('{0,-100} {1}' -f $i.Ref, ($i.Sources -join ', '))
        Write-Host ('    Spiegel-Tags: {0}' -f ((Get-CiMirrorTags -Image $i -All $images) -join ', ')) -ForegroundColor DarkGray
    }
    exit 0
}

if ($Preflight) {
    $accept = 'application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, ' +
              'application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
    $pinned = @($images | Where-Object { $_.Digest })
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ($true) {
        $missing = @($pinned | Where-Object {
            try { Invoke-WebRequest -Method Head -UseBasicParsing -Headers @{ Accept = $accept } -TimeoutSec 20 `
                      -Uri "$MirrorUrl/v2/$($_.Repo)/manifests/$($_.Digest)" | Out-Null; $false } catch { $true } })
        if (-not $missing) { Write-Host "Spiegel: alle $($pinned.Count) gepinnten Abbilder da." -ForegroundColor Green; exit 0 }
        if ((Get-Date) -gt $deadline) { break }
        Write-Host "Spiegel: $($missing.Count) Pin(s) fehlen noch ($(@($missing | ForEach-Object { $_.Ref }) -join ', ')); warte auf mirror-images.yml ..."
        Start-Sleep -Seconds 30
    }
    foreach ($m in $missing) { Write-Host "::error::Abbild fehlt im Spiegel: $($m.Ref) ($($m.Sources -join ', ')). Weg: gh workflow run mirror-images.yml --ref <branch>" }
    exit $missing.Count
}

if (-not $Owner) { throw '-Owner fehlt (oder GITHUB_REPOSITORY_OWNER).' }
$prefix = Get-CiMirrorPrefix -Owner $Owner
$fails = 0
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) "ci-images-$PID"
New-Item -ItemType Directory -Force $tmp | Out-Null

# Digest des Manifests (bei Mehr-Plattform-Abbildern des Index) an einer Adresse; $null, wenn es sie nicht gibt. Die Rohbytes
# schreibt bash: eine PowerShell-Umleitung kodiert je nach Version um und aendert damit den Hash.
function Get-RemoteDigest([string]$Ref) {
    $raw = Join-Path $tmp 'raw.json'
    & bash -c 'skopeo inspect --raw --retry-times 3 "docker://$1" > "$2" 2>/dev/null' _ $Ref $raw
    if ($LASTEXITCODE -ne 0) { return $null }
    $d = & skopeo manifest-digest $raw
    if ($LASTEXITCODE -ne 0 -or -not $d) { throw "skopeo manifest-digest fuer $Ref fehlgeschlagen" }
    return "$d".Trim()
}

try {
    foreach ($i in $images) {
        $tags = Get-CiMirrorTags -Image $i -All $images
        $want = $i.Digest
        if ($Mirror -and -not $want) {
            $want = Get-RemoteDigest "docker.io/$($i.Repo):$($i.Tag)"
            if (-not $want) { Write-Host "  [FAIL] $($i.Ref): Docker Hub kennt den Tag nicht" -ForegroundColor Red; $fails++; continue }
        }
        $source = "docker.io/$($i.Repo)@$want"
        foreach ($t in $tags) {
            $dest = "$prefix/$($i.Repo):$t"
            $have = Get-RemoteDigest $dest
            if ($Check) {
                if (-not $have) { Write-Host "  [FAIL] $dest fehlt (Workflow mirror-images.yml starten)" -ForegroundColor Red; $fails++ }
                elseif ($want -and $have -ne $want) { Write-Host "  [FAIL] $dest hat $have, gepinnt ist $want" -ForegroundColor Red; $fails++ }
                else { Write-Host "  [ok] $dest $have" -ForegroundColor Green }
                continue
            }
            if ($have -eq $want) { Write-Host "  [aktuell] $dest" -ForegroundColor DarkGray; $source = "$prefix/$($i.Repo)@$want"; continue }
            Write-Host "  [kopiere] $source -> $dest" -ForegroundColor Cyan
            & skopeo copy --all --preserve-digests --retry-times 3 --quiet "docker://$source" "docker://$dest"
            if ($LASTEXITCODE -ne 0) { Write-Host "  [FAIL] Kopie nach $dest" -ForegroundColor Red; $fails++; continue }
            $have = Get-RemoteDigest $dest
            if ($have -ne $want) { Write-Host "  [FAIL] $dest hat nach der Kopie $have statt $want" -ForegroundColor Red; $fails++; continue }
            Write-Host "  [ok] $dest $have" -ForegroundColor Green
            # Weitere Tags desselben Digests aus dem Spiegel statt noch einmal von Docker Hub.
            $source = "$prefix/$($i.Repo)@$want"
        }
    }
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
Write-Host ''
if ($fails) { Write-Host "$fails Fehler." -ForegroundColor Red } else { Write-Host "Spiegel $prefix vollstaendig ($($images.Count) Abbilder)." -ForegroundColor Green }
exit $fails
