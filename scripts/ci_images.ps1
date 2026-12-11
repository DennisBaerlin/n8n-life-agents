#Requires -Version 7.6
# ci_images.ps1 -- Fremd-Abbilder der CI auf ghcr.io spiegeln und den Spiegel pruefen. Die Liste leitet scripts/lib/ci_images.ps1
# aus dem Baum ab. Die Gate-Jobs laden nur noch ueber den Spiegel (scripts/ci/hub_mirror.sh), Docker Hub ist dort gesperrt;
# lokal und beim Nutzer-Installer aendert sich nichts.
#
# Aufruf:
#   .\scripts\ci_images.ps1 -List                  # abgeleitete Liste mit Fundstellen und Spiegel-Tags (offline)
#   ./scripts/ci_images.ps1 -Mirror -Owner <o>     # nur Workflow mirror-images.yml: kopiert, was fehlt oder veraltet ist
#   ./scripts/ci_images.ps1 -Check -Owner <o>      # jeder Tag im Spiegel da, gepinnte mit genau dem Digest des Pins
#   ./scripts/ci_images.ps1 -Preflight             # im Job nach hub_mirror.sh start: jedes gepinnte Abbild ueber den Spiegel da?
# -Mirror/-Check brauchen crane im PATH (scripts/ci/install_crane.sh) und eine Anmeldung an ghcr.io (crane auth login);
# -Mirror zusaetzlich Docker (selbst gebautes Abbild).
# Kopie mit crane copy: alle Plattformen, Manifeste byte-genau, also gleicher Digest wie das Original. Nicht skopeo (1.20 will
# manche OCI-Indizes umschreiben und scheitert an --preserve-digests) und nicht docker buildx imagetools create (baut den Index neu). Ungepinnte Abbilder werden ueber den Digest
# kopiert, den Docker Hub fuer den Tag gerade nennt, und danach dagegen geprueft.
# -Preflight fragt den Spiegel ueber den lokalen Umleiter (-MirrorUrl) nach jedem Pin. Fehlt einer, laeuft meist gerade
# mirror-images.yml (Push mit neuem Pin startet ihn zugleich mit den Gates): warten bis -WaitSeconds, dann mit Namen abbrechen.
# Selbst gebaut (kein Hub-Original, Get-DbTestFaketimeImage): -Mirror baut und pusht es nur, wenn sein Tag fehlt, -Check verlangt
# den Tag. -Preflight kennt es nicht: allein bootstrap_test_db.ps1 -FakeDate braucht es und wartet selbst darauf.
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
$built = @(if (Test-Path (Join-Path $Root 'tests/util/faketime.Dockerfile')) { Get-DbTestFaketimeImage -RepoRoot $Root })
if ($List) {
    foreach ($i in $images) {
        Write-Host ('{0,-100} {1}' -f $i.Ref, ($i.Sources -join ', '))
        Write-Host ('    Spiegel-Tags: {0}' -f ((Get-CiMirrorTags -Image $i -All $images) -join ', ')) -ForegroundColor DarkGray
    }
    foreach ($b in $built) { Write-Host ('{0,-100} selbst gebaut, Basis {1}' -f "$($b.MirrorRepo):$($b.Tag)", $b.Base) }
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
    foreach ($m in $missing) { Write-Host "::error::Abbild fehlt im Spiegel: $($m.Ref) ($($m.Sources -join ', ')). Weg: .\scripts\dev\workflow_run.ps1 -Workflow mirror-images -Ref <branch>" }
    exit $missing.Count
}

if (-not $Owner) { throw '-Owner fehlt (oder GITHUB_REPOSITORY_OWNER).' }
$prefix = Get-CiMirrorPrefix -Owner $Owner
$fails = 0

# Digest des Manifests (bei Mehr-Plattform-Abbildern des Index) an einer Adresse; $null, wenn es sie nicht gibt. crane digest
# fragt per HEAD (zaehlt bei Docker Hub nicht als Pull).
function Get-RemoteDigest([string]$Ref) {
    $d = & crane digest $Ref 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $d) { return $null }
    return "$d".Trim()
}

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
        & crane copy $source $dest
        if ($LASTEXITCODE -ne 0) { Write-Host "  [FAIL] Kopie nach $dest" -ForegroundColor Red; $fails++; continue }
        $have = Get-RemoteDigest $dest
        if ($have -ne $want) { Write-Host "  [FAIL] $dest hat nach der Kopie $have statt $want" -ForegroundColor Red; $fails++; continue }
        Write-Host "  [ok] $dest $have" -ForegroundColor Green
        # Weitere Tags desselben Digests aus dem Spiegel statt noch einmal von Docker Hub.
        $source = "$prefix/$($i.Repo)@$want"
    }
}
foreach ($b in $built) {
    $dest = "$prefix/$($b.MirrorRepo):$($b.Tag)"
    $have = Get-RemoteDigest $dest
    if ($have) { Write-Host "  [ok] $dest $have" -ForegroundColor Green; continue }
    if ($Check) { Write-Host "  [FAIL] $dest fehlt (Workflow mirror-images.yml starten)" -ForegroundColor Red; $fails++; continue }
    # Basis aus dem eben gefuellten Spiegel statt noch einmal von Docker Hub.
    $base = ConvertTo-HubImage $b.Base
    $from = "$prefix/$($base.Repo)@$($base.Digest)"
    Write-Host "  [baue] $dest (BASE=$from)" -ForegroundColor Cyan
    $ok = $false
    for ($try = 1; $try -le 3 -and -not $ok; $try++) {
        if ($try -gt 1) { Start-Sleep -Seconds (15 * $try) }
        # docker-geschuetzt: die Schleife um diesen Bau wiederholt ihn dreimal mit wachsender Pause
        & docker build -f $b.Dockerfile --build-arg "BASE=$from" -t $dest (Split-Path $b.Dockerfile)
        if ($LASTEXITCODE -ne 0) { continue }
        & docker push $dest   # Anmeldung: dieselbe Docker-Konfiguration, in die crane auth login schreibt
        $ok = ($LASTEXITCODE -eq 0)
    }
    if (-not $ok) { Write-Host "  [FAIL] Bau oder Push von $dest" -ForegroundColor Red; $fails++ }
}
Write-Host ''
if ($fails) { Write-Host "$fails Fehler." -ForegroundColor Red } else { Write-Host "Spiegel $prefix vollstaendig ($($images.Count) Abbilder)." -ForegroundColor Green }
exit $fails
