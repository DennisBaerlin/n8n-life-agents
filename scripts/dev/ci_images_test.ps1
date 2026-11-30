#Requires -Version 5.1
# Docker-Hub-Spiegel der CI ohne Netz und ohne Docker: Zerlegen der Referenzen, abgeleitete Liste (Fixture-Baum und echter Baum),
# Spiegel-Tags ohne Kollision (zwei Abbilder auf demselben Spiegel-Tag ueberschrieben sich), ci_hub_lint gruen am echten Baum und
# rot je Regel an einem Fixture-Baum. Ob der Spiegel online den gepinnten Digest traegt, prueft scripts/ci_images.ps1 -Check im
# Workflow mirror-images.yml.
# Usage: .\scripts\dev\ci_images_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\ci_images.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
$u8 = New-Object System.Text.UTF8Encoding($false)
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel)
$D = 'sha256:' + ('a' * 64); $E = 'sha256:' + ('b' * 64)

Write-Host 'Referenzen zerlegen:'
$i = ConvertTo-HubImage 'busybox'
Check 'kurzer Name -> library/, Tag latest' ($i.Repo -eq 'library/busybox' -and $i.Tag -eq 'latest' -and $i.Ref -eq 'busybox:latest') "$($i.Repo) $($i.Tag)"
$i = ConvertTo-HubImage "n8nio/n8n:2.49.8@$D"
Check 'Tag und Digest' ($i.Repo -eq 'n8nio/n8n' -and $i.Tag -eq '2.49.8' -and $i.Digest -eq $D -and $i.Name -eq 'n8nio/n8n') "$($i.Ref)"
$i = ConvertTo-HubImage "docker.io/library/alpine:3.20"
Check 'docker.io/ wird zur kurzen Form' ($i.Ref -eq 'alpine:3.20' -and $i.Repo -eq 'library/alpine') "$($i.Ref)"
$i = ConvertTo-HubImage "busybox@$D"
Check 'nur Digest: kein Tag' ($i.Tag -eq '' -and $i.Ref -eq "busybox@$D") "$($i.Ref)"
Check 'fremdes Register und Variablen gehoeren nicht dazu' (-not (ConvertTo-HubImage 'ghcr.io/x/master:1') -and -not (ConvertTo-HubImage 'localhost:5000/ci/m:1') -and
    -not (ConvertTo-HubImage '127.0.0.1:5000/ci/m') -and -not (ConvertTo-HubImage '${LA_MASTER_IMAGE:-x}') -and -not (ConvertTo-HubImage '$img:ci')) ''

Write-Host 'Spiegel-Tags:'
$p1 = ConvertTo-HubImage "busybox:1.37@$D"; $u1 = ConvertTo-HubImage 'busybox:1.37'; $p2 = ConvertTo-HubImage "node:24-alpine@$E"
Check 'Pin allein: Pin-Tag und eigener Tag' (((Get-CiMirrorTags -Image $p2 -All @($p1, $u1, $p2)) -join ',') -eq '24-alpine-pin-bbbbbbbbbbbb,24-alpine') ''
Check 'Pin neben ungepinntem Tag: nur Pin-Tag' (((Get-CiMirrorTags -Image $p1 -All @($p1, $u1, $p2)) -join ',') -eq '1.37-pin-aaaaaaaaaaaa') ''
Check 'ungepinnt: eigener Tag' (((Get-CiMirrorTags -Image $u1 -All @($p1, $u1, $p2)) -join ',') -eq '1.37') ''
$p3 = ConvertTo-HubImage "node:24-alpine@$D"
Check 'zwei Pins mit demselben Tag: keiner bekommt ihn' (((Get-CiMirrorTags -Image $p2 -All @($p2, $p3)) -join ',') -eq '24-alpine-pin-bbbbbbbbbbbb') ''
Check 'Spiegel-Praefix klein' ((Get-CiMirrorPrefix -Owner 'SomeOne') -eq 'ghcr.io/someone/mirror') ''

# --- Fixture-Baum ---------------------------------------------------------------------------------------------------------------
$fx = Join-Path ([System.IO.Path]::GetTempPath()) "ci-images-test-$PID"
function Write-Fx([string]$Rel, [string]$Text) {
    $p = Join-Path $fx $Rel; New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null
    [System.IO.File]::WriteAllText($p, $Text, $u8)
}
function New-Fixture {
    if (Test-Path $fx) { Remove-Item -Recurse -Force $fx }
    Write-Fx 'provisioning/compose/compose.yml' ("name: x`nx-images:`n  busybox: &img_busybox busybox:1.37@$D`n  n8n: &img_n8n n8nio/n8n:2.49.8@$E`n" +
        "  master: &img_master `${LA_MASTER_IMAGE:-ghcr.io/o/r/master@$D}`nservices:`n  a:`n    image: *img_busybox`n    other: nginx:1`n")
    Write-Fx 'provisioning/compose/master.Dockerfile' "FROM node:24-bookworm-slim@$D AS node`nFROM docker:cli@$E AS cli`nFROM debian:12-slim@$D`nCOPY --from=node /x /x`nFROM node AS again`n"
    Write-Fx 'tests/wizard/Dockerfile' "FROM scratch`n"
    Write-Fx 'scripts/dev/x_test.ps1' "`$Image = 'debian:12'   # Kommentar`n`$other = 'redis:7'`n  `$image = `"golang:1`"`n"   # lint-ignore: Fixture-Pfad
    Write-Fx 'scripts/dev/uses_docker.ps1' "& docker run --rm x`n"   # lint-ignore: Fixture-Pfad
    Write-Fx 'scripts/dev/calls_other.ps1' ". (Join-Path `$PSScriptRoot 'uses_docker.ps1')`n"   # lint-ignore: Fixture-Pfad
    Write-Fx 'scripts/dev/cyc_a.ps1' ". (Join-Path $PSScriptRoot 'cyc_b.ps1')`n. (Join-Path $PSScriptRoot 'uses_docker.ps1')`n"   # lint-ignore: Fixture-Pfad
    Write-Fx 'scripts/dev/cyc_b.ps1' ". (Join-Path $PSScriptRoot 'cyc_a.ps1')`n"   # lint-ignore: Fixture-Pfad
    Write-Fx 'scripts/dev/no_docker.ps1' "# docker run steht nur im Kommentar`nWrite-Host 'docker.io ist kein Befehl'`n"   # lint-ignore: Fixture-Pfad
    Write-Fx '.github/workflows/mirror-images.yml' "jobs:`n  m:`n    runs-on: ubuntu-24.04`n    steps:`n      - run: skopeo copy docker://docker.io/library/busybox:1 x`n"
    Write-Fx '.github/workflows/w.yml' (@'
name: w
permissions:
  contents: read
  packages: read
jobs:
  a:
    runs-on: ubuntu-24.04
    services:
      registry:
        image: ghcr.io/${{ github.repository_owner }}/mirror/library/registry:2@REGDIGEST
        credentials:
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}
    steps:
      - name: Checkout
        uses: actions/checkout@v9
      - name: Docker Hub mirror (ghcr.io)
        uses: ./.github/actions/hub-mirror
        with:
          images: 'alpine:3.20 busybox:1.37'
      - name: Neighbour
        run: docker run -d alpine:3.20
      - name: Zyklus zuerst ueber a
        run: pwsh ./scripts/dev/cyc_a.ps1
  b:
    runs-on: ubuntu-24.04
    steps:
      - name: Checkout
        uses: actions/checkout@v9
      - name: no docker here
        run: pwsh ./scripts/dev/no_docker.ps1
  c:
    runs-on: windows-latest
    steps:
      - run: docker run hello
  d:
    uses: ./.github/workflows/other.yml
'@).Replace('REGDIGEST', $D)
}

Write-Host 'Abgeleitete Liste (Fixture):'
New-Fixture
$refs = @(Get-CiForeignImages -Root $fx | ForEach-Object { $_.Ref })
$want = @("busybox:1.37@$D", "n8nio/n8n:2.49.8@$E", "node:24-bookworm-slim@$D", "docker:cli@$E", "debian:12-slim@$D", 'debian:12',
          "registry:2@$D", 'alpine:3.20', 'busybox:1.37')
foreach ($w in $want) { Check "enthaelt $w" ($refs -contains $w) ($refs -join ' ') }
foreach ($n in @('nginx:1', 'redis:7', 'golang:1', 'node:latest', 'scratch:latest')) { Check "ohne $n" ($refs -notcontains $n) ($refs -join ' ') }
Check 'ohne eigenes master-Abbild' (-not ($refs | Where-Object { $_ -match 'master' })) ($refs -join ' ')

Write-Host 'ci_hub_lint (Fixture):'
$lint = Join-Path $repo 'scripts\ci_hub_lint.ps1'
$shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
function Invoke-Lint {
    $ErrorActionPreference = 'Continue'
    $out = (& $shell -NoProfile -ExecutionPolicy Bypass -File $lint -Root $fx 2>&1 | Out-String)
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}
$r = Invoke-Lint
Check 'Grundfall gruen (Windows-Job, wiederverwendeter Workflow, Skript ohne Docker, Spiegel-Workflow ausgenommen)' ($r.Code -eq 0) $r.Out.Trim()
$wf = Join-Path $fx '.github/workflows/w.yml'
$base = [System.IO.File]::ReadAllText($wf, $u8)
$cases = @(
    @{ n = 'Docker ohne Spiegel-Schritt'; f = { param($t) $t.Replace("      - name: Docker Hub mirror (ghcr.io)`n        uses: ./.github/actions/hub-mirror`n        with:`n          images: 'alpine:3.20 busybox:1.37'`n", '') }; says = 'ohne den Schritt' }
    @{ n = 'Spiegel-Schritt nach dem ersten Docker-Schritt'; f = { param($t) $t.Replace("      - name: Checkout`n        uses: actions/checkout@v9`n      - name: Docker Hub mirror", "      - name: Checkout`n        uses: actions/checkout@v9`n      - run: docker pull x`n      - name: Docker Hub mirror") }; says = 'erst nach dem ersten' }
    @{ n = 'Docker ueber ein Skript, transitiv'; f = { param($t) $t.Replace('pwsh ./scripts/dev/no_docker.ps1', 'pwsh ./scripts/dev/calls_other.ps1') }; says = 'Job b: benutzt Docker' }
    @{ n = 'Docker ueber einen Skript-Zyklus, anderer Einstieg'; f = { param($t) $t.Replace('pwsh ./scripts/dev/no_docker.ps1', 'pwsh ./scripts/dev/cyc_b.ps1') }; says = 'Job b: benutzt Docker' }
    @{ n = 'Job-Kopf mit Kommentar'; f = { param($t) $t.Replace("  b:`n", "  b: # Kommentar`n").Replace('pwsh ./scripts/dev/no_docker.ps1', 'docker info') }; says = 'Job b: benutzt Docker' }
    @{ n = 'Workflow ohne packages: read'; f = { param($t) $t.Replace("  packages: read`n", '') }; says = 'packages: read' }
    @{ n = 'Dienst-Container von Docker Hub'; f = { param($t) $t.Replace('ghcr.io/${{ github.repository_owner }}/mirror/library/registry', 'registry') }; says = 'nicht von ghcr.io' }
    @{ n = 'Dienst-Container ohne credentials'; f = { param($t) $t -replace '(?s)        credentials:\n.*?GITHUB_TOKEN \}\}\n', '' }; says = 'ohne credentials' }
    @{ n = 'uses: docker:// von Docker Hub'; f = { param($t) $t + "  e:`n    runs-on: windows-latest`n    steps:`n      - uses: docker://alpine:3.20`n" }; says = 'docker://' }
    @{ n = 'Client-Werkzeug mit Hub-Referenz'; f = { param($t) $t + "  e:`n    runs-on: windows-latest`n    steps:`n      - run: crane digest alpine:3.20`n" }; says = 'Client-Werkzeug' }
    @{ n = 'Docker-Hub-Adresse'; f = { param($t) $t + "  e:`n    runs-on: windows-latest`n    steps:`n      - run: curl https://registry-1.docker.io/v2/`n" }; says = 'Docker-Hub-Adresse' }
    @{ n = 'block-hub false ausserhalb linux-setup-debian'; f = { param($t) $t.Replace("          images: 'alpine:3.20 busybox:1.37'", "          block-hub: 'false'") }; says = 'block-hub false' }
)
foreach ($c in $cases) {
    [System.IO.File]::WriteAllText($wf, (& $c.f $base), $u8)
    $r = Invoke-Lint
    Check "rot: $($c.n)" ($r.Code -gt 0 -and $r.Out -match [regex]::Escape($c.says)) $r.Out.Trim()
}
Remove-Item -Recurse -Force $fx

Write-Host 'Echter Baum:'
$all = @(Get-CiForeignImages -Root $repo)
$compose = [System.IO.File]::ReadAllText((Join-Path $repo 'provisioning/compose/compose.yml'), $u8)
$xi = @([regex]::Matches($compose, '(?m)^  \w+: &img_\w+ ([a-z][^\s$]+@sha256:[0-9a-f]{64})\s*$') | ForEach-Object { $_.Groups[1].Value })
Check 'compose.yml hat Hub-Abbilder' ($xi.Count -ge 5) "$($xi.Count)"
foreach ($x in $xi) { Check "Liste enthaelt $x" ((@($all | ForEach-Object { $_.Ref })) -contains (ConvertTo-HubImage $x).Ref) '' }
foreach ($n in @('registry', 'alpine', 'docker')) {
    Check "Liste enthaelt $n (Dienst-Container, images: des Spiegel-Schritts, master.Dockerfile)" (@($all | Where-Object { $_.Name -eq $n }).Count -ge 1) ''
}
$tagged = @{}
foreach ($img in $all) { foreach ($t in (Get-CiMirrorTags -Image $img -All $all)) { $k = "$($img.Repo):$t"; if (-not $tagged.ContainsKey($k)) { $tagged[$k] = @() }; $tagged[$k] += $img.Ref } }
$clash = @($tagged.Keys | Where-Object { @($tagged[$_]).Count -gt 1 })
Check 'kein Spiegel-Tag gehoert zwei Abbildern' ($clash.Count -eq 0) (($clash | ForEach-Object { "$_ <- $($tagged[$_] -join ' + ')" }) -join '; ')
$ErrorActionPreference = 'Continue'
$out = (& $shell -NoProfile -ExecutionPolicy Bypass -File $lint 2>&1 | Out-String); $code = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
Check 'ci_hub_lint am echten Baum gruen' ($code -eq 0) $out.Trim()

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
