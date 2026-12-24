#Requires -Version 7.6
# Docker-Hub-Spiegel der CI ohne Netz und ohne Docker: Zerlegen der Referenzen, abgeleitete Liste (Fixture-Baum und echter Baum),
# Spiegel-Tags ohne Kollision (zwei Abbilder auf demselben Spiegel-Tag ueberschrieben sich), ci_hub_lint gruen am echten Baum und
# rot je Regel an einem Fixture-Baum, selbst gebautes Test-Abbild (Name; -Mirror/-Check gegen Attrappen). Ob der Spiegel online den gepinnten Digest traegt, prueft scripts/ci_images.ps1 -Check im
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
$i = ConvertTo-HubImage "n8nio/n8n:2.50.19@$D"
Check 'Tag und Digest' ($i.Repo -eq 'n8nio/n8n' -and $i.Tag -eq '2.50.19' -and $i.Digest -eq $D -and $i.Name -eq 'n8nio/n8n') "$($i.Ref)"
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
    Write-Fx 'provisioning/compose/compose.yml' ("name: x`nx-images:`n  busybox: &img_busybox busybox:1.37@$D`n  n8n: &img_n8n n8nio/n8n:2.50.19@$E`n" +
        "  master: &img_master `${LA_MASTER_IMAGE:-ghcr.io/o/r/master@$D}`nservices:`n  a:`n    image: *img_busybox`n    other: nginx:1`n")
    Write-Fx 'provisioning/compose/master.Dockerfile' "FROM node:24-bookworm-slim@$D AS node`nFROM docker:cli@$E AS cli`nFROM debian:12-slim@$D`nCOPY --from=node /x /x`nFROM node AS again`n"
    Write-Fx 'tests/wizard/Dockerfile' "FROM scratch`n"
    Write-Fx 'scripts/dev/x_test.ps1' "`$Image = 'debian:12'   # Kommentar`n`$other = 'redis:7'`n  `$image = `"golang:1`"`n"   # lint-ignore: Fixture-Pfad
    Write-Fx 'scripts/dev/uses_docker.ps1' "& docker run --rm x   # docker-lokal: Fixture`n"   # lint-ignore: Fixture-Pfad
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
        run: ci_net_retry "Neighbour" docker run -d alpine:3.20
      - name: Zyklus zuerst ueber a
        run: pwsh ./scripts/dev/cyc_a.ps1
      - name: Docker Hub mirror state on failure
        if: failure()
        run: bash scripts/ci/hub_mirror.sh status || true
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
$want = @("busybox:1.37@$D", "n8nio/n8n:2.50.19@$E", "node:24-bookworm-slim@$D", "docker:cli@$E", "debian:12-slim@$D", 'debian:12',
          "registry:2@$D", 'alpine:3.20', 'busybox:1.37')
foreach ($w in $want) { Check "enthaelt $w" ($refs -contains $w) ($refs -join ' ') }
foreach ($n in @('nginx:1', 'redis:7', 'golang:1', 'node:latest', 'scratch:latest')) { Check "ohne $n" ($refs -notcontains $n) ($refs -join ' ') }
Check 'ohne eigenes master-Abbild' (-not ($refs | Where-Object { $_ -match 'master' })) ($refs -join ' ')

Write-Host 'ci_hub_lint (Fixture):'
$lint = Join-Path $repo 'scripts\ci_hub_lint.ps1'
$shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
function Invoke-Lint {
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
$cases += @(
    @{ n = 'Job mit Spiegel-Schritt ohne Fehlerschritt hub_mirror.sh status'; f = { param($t) $t.Replace("      - name: Docker Hub mirror state on failure`n        if: failure()`n        run: bash scripts/ci/hub_mirror.sh status || true`n", '') }; says = 'hub_mirror.sh status' }
    @{ n = 'docker run mit Hub-Abbild ohne ci_net_retry'; f = { param($t) $t.Replace('ci_net_retry "Neighbour" docker run -d alpine:3.20', 'docker run -d alpine:3.20') }; says = 'ohne ci_net_retry' }
    @{ n = 'docker build mit Dockerfile ohne ci_net_retry'; f = { param($t) $t.Replace("  b:`n", "      - run: docker build -f provisioning/compose/master.Dockerfile -t x .`n  b:`n") }; says = 'docker build mit Dockerfile' }
)
foreach ($c in $cases) {
    [System.IO.File]::WriteAllText($wf, (& $c.f $base), $u8)
    $r = Invoke-Lint
    Check "rot: $($c.n)" ($r.Code -gt 0 -and $r.Out -match [regex]::Escape($c.says)) $r.Out.Trim()
}
# (H) Skripte des Jobs: Docker-Aufruf mit Baustein, mit Vermerk, mit Kommentar-Treffer gruen; ohne beides rot.
[System.IO.File]::WriteAllText($wf, $base, $u8)
$hCases = @(
    @{ n = 'Skript mit docker run ohne Baustein und ohne Vermerk (rot)'; t = "& docker run --rm x`n"; red = $true }
    @{ n = 'Skript mit Install-DockerImage (gruen)'; t = "Install-DockerImage x`n& docker run --rm x`n"; red = $false }
    @{ n = 'Skript mit Vermerk docker-lokal in der Zeile davor (gruen)'; t = "# docker-lokal: Abbild liegt lokal`n& docker run --rm x`n"; red = $false }
    @{ n = 'Skript mit Vermerk docker-geschuetzt in derselben Zeile (gruen)'; t = "& docker pull x   # docker-geschuetzt: eigene Schleife`n"; red = $false }
    @{ n = 'docker nur im Zeilenkommentar hinter dem Befehl (gruen)'; t = "Write-Host docker   # docker run steht nur hier`n"; red = $false }
    @{ n = 'docker build ohne Baustein (rot)'; t = "& docker build -t x .`n"; red = $true }
    @{ n = 'Argument-Feld @(''pull'') ohne Baustein (rot)'; t = "docker @('pull', 'x')`n"; red = $true }
)
foreach ($h in $hCases) {
    Write-Fx 'scripts/dev/uses_docker.ps1' $h.t   # lint-ignore: Fixture-Pfad
    $r = Invoke-Lint
    $ok = if ($h.red) { $r.Code -gt 0 -and $r.Out -match 'uses_docker\.ps1:1: docker pull/run/build' } else { $r.Code -eq 0 }
    Check $h.n $ok $r.Out.Trim()
}
Remove-Item -Recurse -Force $fx

# Selbst gebautes Test-Abbild (db_test -Date): Name aus dem Inhalt, gebaut nur wenn er im Spiegel fehlt. -Mirror/-Check laufen
# gegen Funktions-Attrappen von crane und docker (real-path-test: Workflow mirror-images.yml, danach die Jobs db-<tag>).
Write-Host 'Selbst gebautes Abbild:'
$pin = "postgres:17@$D"
function Get-Img([string]$Docker, [string]$Pin) {
    Write-Fx 'tests/util/faketime.Dockerfile' $Docker
    Write-Fx 'provisioning/compose/compose.yml' "x-images:`n  postgres: &img_postgres $Pin`n"
    Get-DbTestFaketimeImage -RepoRoot $fx
}
if (Test-Path $fx) { Remove-Item -Recurse -Force $fx }
$df = 'ARG BASE=postgres:17' + "`nFROM `${BASE}`n"
$a = Get-Img "${df}RUN y`n" $pin
Check 'Basis ist der postgres-Pin des Verbunds' ($a.Base -eq $pin) "$($a.Base)"
Check 'Tag aus dem Inhalt' ($a.Tag -match '^src-[0-9a-f]{12}$') "$($a.Tag)"
Check 'CRLF = LF' ((Get-Img "${df}RUN y`n".Replace("`n", "`r`n") $pin).Tag -eq $a.Tag) ''
Check 'geaenderte Datei = neuer Tag' ((Get-Img "${df}RUN z`n" $pin).Tag -ne $a.Tag) ''
Check 'neuer Basis-Pin = neuer Tag' ((Get-Img "${df}RUN y`n" "postgres:17@$E").Tag -ne $a.Tag) ''
$a = Get-Img "${df}RUN y`n" $pin

$script = Join-Path $repo 'scripts\ci_images.ps1'
$log = Join-Path $fx 'calls.log'
$stubs = Join-Path $fx 'stubs.ps1'
$dest = "ghcr.io/o/mirror/$($a.MirrorRepo):$($a.Tag)"
Write-Fx 'stubs.ps1' @'
param($Script, $Mode, $Root, $Log, $Present)
$global:have = @{}
foreach ($t in '17', ('17-pin-' + ('a' * 12))) { $global:have["ghcr.io/o/mirror/library/postgres:$t"] = 'sha256:' + ('a' * 64) }
if ($Present) { $global:have[$Present] = 'sha256:' + ('c' * 64) }
function global:crane { $global:LASTEXITCODE = 1; if ($args[0] -eq 'digest' -and $global:have.ContainsKey($args[1])) { $global:LASTEXITCODE = 0; $global:have[$args[1]] } }
function global:docker { Add-Content $Log ($args -join ' '); if ($args[0] -eq 'push') { $global:have[$args[1]] = 'sha256:' + ('c' * 64) }; $global:LASTEXITCODE = 0 }
$p = @{ Owner = 'o'; Root = $Root }; $p[$Mode] = $true
& $Script @p
exit $LASTEXITCODE
'@
function Invoke-Mirror([string]$Mode, [string]$Present = '') {
    if (Test-Path $log) { Remove-Item $log }
    $out = (& $shell -NoProfile -ExecutionPolicy Bypass -File $stubs $script $Mode $fx $log $Present 2>&1 | Out-String); $code = $LASTEXITCODE
    $calls = if (Test-Path $log) { [System.IO.File]::ReadAllText($log) } else { '' }
    return [pscustomobject]@{ Code = $code; Out = $out; Calls = $calls }
}
$r = Invoke-Mirror 'Mirror'
Check 'Mirror, Tag fehlt: baut mit der Basis aus dem Spiegel und pusht' ($r.Code -eq 0 -and $r.Calls -match [regex]::Escape("BASE=ghcr.io/o/mirror/library/postgres@$D") -and
    $r.Calls -match [regex]::Escape("push $dest")) "$($r.Out.Trim()) | $($r.Calls)"
$r = Invoke-Mirror 'Mirror' $dest
Check 'Mirror, Tag da: kein Bau' ($r.Code -eq 0 -and $r.Calls -eq '') "$($r.Out.Trim()) | $($r.Calls)"
$r = Invoke-Mirror 'Check'
Check 'Check, Tag fehlt: rot, ohne zu bauen' ($r.Code -eq 1 -and $r.Calls -eq '' -and $r.Out -match [regex]::Escape($dest)) "$($r.Code) $($r.Out.Trim())"
$r = Invoke-Mirror 'Check' $dest
Check 'Check, Tag da: gruen' ($r.Code -eq 0) $r.Out.Trim()
Remove-Item -Recurse -Force $fx

Write-Host 'Echter Baum:'
$real = try { Get-DbTestFaketimeImage -RepoRoot $repo } catch { $null }
Check 'Test-Abbild aufloesbar, Basis mit Digest' ($real -and $real.Base -match '^postgres:17@sha256:[0-9a-f]{64}$') "$($real.Base)"
$all =@(Get-CiForeignImages -Root $repo)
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
$out = (& $shell -NoProfile -ExecutionPolicy Bypass -File $lint 2>&1 | Out-String); $code = $LASTEXITCODE
Check 'ci_hub_lint am echten Baum gruen' ($code -eq 0) $out.Trim()

Write-Host 'Spiegel-Zustand (hub_mirror.sh status, Attrappen-Ordner, kein nginx):'
$st = Join-Path ([System.IO.Path]::GetTempPath()) ("hubmirror-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path (Join-Path $st 'hub-mirror') | Out-Null
[System.IO.File]::WriteAllText((Join-Path $st 'hub-mirror/error.log'), "2030/06/15 12:00:30 [error] 1#1: *7 upstream timed out while reading response header from upstream`n", $u8)
[System.IO.File]::WriteAllText((Join-Path $st 'hub-mirror/access.log'),
    "127.0.0.1 - - [15/Jun/2030:12:00:29 +0000] `"GET /v2/ HTTP/1.1`" 200 2 `"-`" `"docker`"`n127.0.0.1 - - [15/Jun/2030:12:00:31 +0000] `"GET /v2/n8nio/n8n/blobs/sha256:abc HTTP/1.1`" 502 150 `"-`" `"docker`"`n", $u8)
# Windows: Git-Bash (nie das bash.exe aus System32, das ist WSL); sonst das bash im PATH.
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
$bashExe = if ($IsWindows) { try { Get-GitBash } catch { $null } } else { [string](Get-Command bash -ErrorAction SilentlyContinue).Source }
if ($bashExe) {
    $env:RUNNER_TEMP = $st; $env:HUB_MIRROR_PORT = '59876'
    try { $so = (& $bashExe (Join-Path $repo 'scripts/ci/hub_mirror.sh') status 2>&1 | Out-String) } finally { Remove-Item Env:RUNNER_TEMP, Env:HUB_MIRROR_PORT -ErrorAction SilentlyContinue }
    Check 'status nennt: Umleiter antwortet nicht (HTTP 000 oder leer)' ($so -match 'HTTP (000)?\s*\(000 = keine Antwort\)') $so
    Check 'status nennt: nginx laeuft nicht' ($so -match 'nginx: laeuft nicht') $so
    Check 'status zeigt die Zeile des error.log' ($so -match 'upstream timed out') $so
    Check 'status zeigt die 502-Antwort aus dem access.log' ($so -match '502 150') $so
    Check 'status zeigt kein Token' ($so -notmatch 'Bearer|Authorization') $so
} else { Write-Host '  (bash fehlt: uebersprungen)' -ForegroundColor Yellow }
Remove-Item -Recurse -Force $st -ErrorAction SilentlyContinue

Write-Host 'net_retry.sh (Wiederholung bei Netzzeilen, Attrappen-Befehle):'
if ($bashExe) {
    $nr = Join-Path ([System.IO.Path]::GetTempPath()) ("netretry-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.sh')
    [System.IO.File]::WriteAllText($nr, @'
set -euo pipefail
export CI_NET_DELAY=0 CI_NET_TRIES=4
. scripts/ci/net_retry.sh
d="$(mktemp -d)"
# erst Netzfehler, dann Erfolg (Zaehler in einer Datei: der Befehl laeuft in einer Teilschale)
flaky() { echo x >> "$d/f"; if [ "$(wc -l < "$d/f")" -lt 3 ]; then echo 'Error response from daemon: Get "https://registry-1.docker.io/v2/": dial tcp 0.0.0.0:443: connect: connection refused' >&2; return 1; fi; echo geklappt; }
rc=0; out="$(ci_net_retry Test flaky 2>&1)" || rc=$?; echo "A rc=$rc calls=$(wc -l < "$d/f") ok=$(printf '%s' "$out" | grep -c geklappt) warn=$(printf '%s' "$out" | grep -c 'Netz-Wiederholung')"
# Netzfehler bei jedem Versuch: nach CI_NET_TRIES rot, mit Zustand des Spiegels
dead() { echo y >> "$d/d"; echo 'net/http: TLS handshake timeout' >&2; return 7; }
rc=0; out="$(ci_net_retry Test dead 2>&1)" || rc=$?; echo "B rc=$rc calls=$(wc -l < "$d/d") status=$(printf '%s' "$out" | grep -c 'hub_mirror status') err=$(printf '%s' "$out" | grep -c '::error')"
# echter Fehler: keine Wiederholung, kein Spiegel-Zustand
real() { echo z >> "$d/r"; echo 'ERROR: failed to solve: process "/bin/sh -c false" did not complete successfully' >&2; return 3; }
rc=0; out="$(ci_net_retry Test real 2>&1)" || rc=$?; echo "C rc=$rc calls=$(wc -l < "$d/r") status=$(printf '%s' "$out" | grep -c 'hub_mirror status')"
# Rohr als Befehl: die Eingabe entsteht je Versuch neu
piped() { echo p >> "$d/p"; printf 'daten\n' | { read -r l; if [ "$(wc -l < "$d/p")" -lt 2 ]; then echo "connection reset by peer" >&2; return 1; fi; echo "$l"; }; }
rc=0; out="$(ci_net_retry Test piped 2>&1)" || rc=$?; echo "D rc=$rc calls=$(wc -l < "$d/p") daten=$(printf '%s' "$out" | grep -c '^daten')"
'@, $u8)
    Push-Location $repo
    try { $no = (& $bashExe $nr 2>&1 | Out-String) } finally { Pop-Location; Remove-Item $nr -Force -ErrorAction SilentlyContinue }
    Check 'Netzfehler, dann Erfolg: Lauf wird gruen nach 3 Versuchen, Warnung je Fehlversuch' ($no -match 'A rc=0 calls=3 ok=1 warn=2') $no
    Check 'Netzfehler bei jedem Versuch: rot nach 4 Versuchen, Exit-Code bleibt, Spiegel-Zustand im Log' ($no -match 'B rc=7 calls=4 status=1 err=1') $no
    Check 'echter Fehler: genau ein Versuch, kein Spiegel-Zustand' ($no -match 'C rc=3 calls=1 status=0') $no
    Check 'Rohr als Befehl: Wiederholung baut die Eingabe neu' ($no -match 'D rc=0 calls=2 daten=1') $no
} else { Write-Host '  (bash fehlt: uebersprungen)' -ForegroundColor Yellow }

# push_image.sh: Hochladen getrennt vom Bau (v0.59.0 scheiterte dreimal an "unknown blob" beim Hochladen mit Docker). Attrappen
# crane und docker im PATH zaehlen ihre Aufrufe; Verhalten je Fall ueber FAKE_*-Variablen.
Write-Host 'push_image.sh (nur das Hochladen wiederholt sich, Attrappen crane/docker):'
if ($bashExe) {
    $pi = Join-Path ([System.IO.Path]::GetTempPath()) ("pushimage-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.sh')
    [System.IO.File]::WriteAllText($pi, @'
set -uo pipefail
export PUSH_DELAY=0 PUSH_TRIES=5
d="$(mktemp -d)"; mkdir -p "$d/bin"
F="sha256:$(printf 'f%.0s' $(seq 64))"; O="sha256:$(printf '0%.0s' $(seq 64))"; X="sha256:$(printf '1%.0s' $(seq 64))"
cat > "$d/bin/crane" <<'EOF'
#!/usr/bin/env bash
n() { echo x >> "$FAKE_D/$1"; wc -l < "$FAKE_D/$1" | tr -d ' '; }
if [ "$1" = digest ] && [ "${2:-}" = --tarball ]; then [ -z "${FAKE_TAR_FAIL:-}" ] || { echo 'open: no such file' >&2; exit 1; }; echo "$FAKE_FILE"; exit 0; fi
if [ "$1" = push ]; then c="$(n push)"; if [ "$c" -le "${FAKE_PUSH_FAILS:-0}" ]; then echo 'PUT https://ghcr.io/v2/x/manifests/y: MANIFEST_BLOB_UNKNOWN: blob unknown to registry' >&2; exit 1; fi; echo "$3@$FAKE_FILE"; exit 0; fi
if [ "$1" = digest ]; then c="$(n dig)"; if [ "$c" -le "${FAKE_OLD:-0}" ]; then echo "$FAKE_OLDD"; else echo "${FAKE_REG:-$FAKE_FILE}"; fi; exit 0; fi
if [ "$1" = manifest ]; then echo "$2" >> "$FAKE_D/manref"; c="$(n man)"; if [ "$c" -le "${FAKE_MAN_OLD:-0}" ]; then echo "{\"manifests\":[{\"digest\":\"$FAKE_OLDD\"}]}"; else echo "{\"manifests\":[{\"digest\":\"$FAKE_FILE\"},{\"digest\":\"$FAKE_X\"}]}"; fi; exit 0; fi
echo "crane-Attrappe: unbekannt $*" >&2; exit 2
EOF
cat > "$d/bin/docker" <<'EOF'
#!/usr/bin/env bash
if [ "$1 $2 $3" = "buildx imagetools create" ]; then echo x >> "$FAKE_D/idx"; c="$(wc -l < "$FAKE_D/idx" | tr -d ' ')"
  if [ "$c" -le "${FAKE_IDX_FAILS:-0}" ]; then echo 'ERROR: unknown blob' >&2; exit 1; fi; echo "erzeugt $5"; exit 0; fi
if [ "$1" = build ] || [ "$1" = buildx ]; then echo x >> "$FAKE_D/build"; fi
echo "docker-Attrappe: unbekannt $*" >&2; exit 2
EOF
chmod +x "$d/bin/crane" "$d/bin/docker"
export PATH="$d/bin:$PATH" FAKE_D="$d" FAKE_FILE="$F" FAKE_OLDD="$O" FAKE_X="$X"
run() { rm -f "$d"/push "$d"/dig "$d"/idx "$d"/build "$d"/man "$d"/manref; rc=0; out="$( "$@" 2>"$d/err" )" || rc=$?
  echo "$1 rc=$rc push=$( [ -f "$d/push" ] && wc -l < "$d/push" | tr -d ' ' || echo 0) dig=$( [ -f "$d/dig" ] && wc -l < "$d/dig" | tr -d ' ' || echo 0) idx=$( [ -f "$d/idx" ] && wc -l < "$d/idx" | tr -d ' ' || echo 0) build=$( [ -f "$d/build" ] && wc -l < "$d/build" | tr -d ' ' || echo 0) lines=$(printf '%s' "$out" | grep -c .) out=$out err=$(grep -c '::error' "$d/err") warn=$(grep -c '::warning' "$d/err") both=$(grep -c "$O.*$F\|$F.*$O\|$X.*$F\|$F.*$X" "$d/err")"; }
P=scripts/ci/push_image.sh
a() { FAKE_PUSH_FAILS=2 bash "$P" "$d/m.tar" ghcr.io/x/master:v1-amd64; }; run a
b() { FAKE_PUSH_FAILS=99 bash "$P" "$d/m.tar" ghcr.io/x/master:v1-amd64; }; run b
c() { FAKE_REG="$X" bash "$P" "$d/m.tar" ghcr.io/x/master:v1-amd64; }; run c
c2() { FAKE_OLD=2 bash "$P" "$d/m.tar" ghcr.io/x/master:v1-amd64; }; run c2
dd() { FAKE_TAR_FAIL=1 bash "$P" "$d/m.tar" ghcr.io/x/master:v1-amd64; }; run dd
g() { FAKE_IDX_FAILS=1 bash "$P" --index ghcr.io/x/master:v1 "ghcr.io/x/master@$F" "ghcr.io/x/master@$X"; }; run g
g2() { FAKE_MAN_OLD=1 bash "$P" --index ghcr.io/x/master:v1 "ghcr.io/x/master@$F" "ghcr.io/x/master@$X"; }; run g2; echo "g2 manref=$(head -n1 "$d/manref")"
h() { bash "$P" "$d/m.tar" localhost:5000/ci/master; }; run h
'@, $u8)
    Push-Location $repo
    try { $po = (& $bashExe $pi 2>&1 | Out-String) } finally { Pop-Location; Remove-Item $pi -Force -ErrorAction SilentlyContinue }
    $F = 'sha256:' + ('f' * 64)
    function PiLine([string]$K) { [string](($po -split "`n") | Where-Object { $_ -like "$K rc=*" } | Select-Object -First 1) }
    $l = PiLine 'a'; Check '(A) zwei Fehlschlaege, dann gut: 3 Versuche, kein Neubau, genau eine Zeile repo@Datei-Digest' ($l -match "^a rc=0 push=3 dig=1 idx=0 build=0 lines=1 out=ghcr\.io/x/master@$F err=0 warn=2") $po
    $l = PiLine 'b'; Check '(B) jeder Versuch scheitert: rot nach genau 5 Versuchen, mit ::error' ($l -match '^b rc=[1-9]\d* push=5 dig=0 idx=0 build=0 lines=0 out= err=1 warn=4') $po
    $l = PiLine 'c'; Check '(C) Register meldet immer anderen Digest: rot nach 5 Versuchen, beide Digests in der Meldung' ($l -match '^c rc=[1-9]\d* push=5 dig=5 idx=0 build=0 lines=0 out= err=1 warn=4 both=[1-9]') $po
    $l = PiLine 'c2'; Check '(C2) erst alter Digest, dann richtiger: gruen' ($l -match "^c2 rc=0 push=3 dig=3 idx=0 build=0 lines=1 out=ghcr\.io/x/master@$F err=0") $po
    $l = PiLine 'dd'; Check '(D) Digest der Datei scheitert: sofort rot, nichts hochgeladen' ($l -match '^dd rc=[1-9]\d* push=0 dig=0 idx=0 build=0 lines=0 out= err=1') $po
    $l = PiLine 'g'; Check '(G) --index: imagetools create scheitert einmal, dann eine Zeile mit dem Index-Digest' ($l -match "^g rc=0 push=0 dig=1 idx=2 build=0 lines=1 out=$F err=0 warn=1") $po
    $l = PiLine 'g2'; Check '(G2) --index: Register zeigt erst einen alten Index ohne die Quellen, dann den neuen: Wiederholung, gruen' ($l -match "^g2 rc=0 push=0 dig=2 idx=2 build=0 lines=1 out=$F err=0 warn=1") $po
    Check '(G2) der Index wird ueber seinen Digest gelesen, nicht ueber die Marke' ($po -match "g2 manref=ghcr\.io/x/master@$F") $po
    $l = PiLine 'h'; Check '(H) Referenz ohne Marke mit Port: Ausgabe behaelt den Port' ($l -match "^h rc=0 push=1 dig=1 idx=0 build=0 lines=1 out=localhost:5000/ci/master@$F err=0") $po

    # (E) Bau: "unknown blob" ist beim Holen und Bauen kein Netzfehler, ci_net_retry endet nach einem Versuch.
    $nb = Join-Path ([System.IO.Path]::GetTempPath()) ("netblob-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.sh')
    [System.IO.File]::WriteAllText($nb, @'
set -euo pipefail
export CI_NET_DELAY=0 CI_NET_TRIES=4
. scripts/ci/net_retry.sh
d="$(mktemp -d)"
blob() { echo z >> "$d/b"; echo 'ERROR: failed to build: unknown blob' >&2; return 1; }
rc=0; ci_net_retry Test blob >/dev/null 2>&1 || rc=$?; echo "E rc=$rc calls=$(wc -l < "$d/b")"
'@, $u8)
    Push-Location $repo
    try { $eo = (& $bashExe $nb 2>&1 | Out-String) } finally { Pop-Location; Remove-Item $nb -Force -ErrorAction SilentlyContinue }
    Check '(E) Bau mit "unknown blob": kein Netzfehler, genau ein Versuch' ($eo -match 'E rc=1 calls=1') $eo
} else { Write-Host '  (bash fehlt: uebersprungen)' -ForegroundColor Yellow }

# (F) version.yml nutzt den Weg. Sieht nur, dass der Text da ist: schuetzt vor Vergessen, nicht vor einem falschen Aufruf.
Write-Host 'version.yml: master-Abbild ueber push_image.sh:'
$vy = [System.IO.File]::ReadAllText((Join-Path $repo '.github/workflows/version.yml'), $u8)
Check '(F) kein push=true mehr beim Bau' ($vy -notmatch 'push=true') ''
Check '(F) push_image.sh steht nach ci_net_retry' ($vy -match '(?s)ci_net_retry "master-Abbild bauen.*?bash scripts/ci/push_image\.sh "\$RUNNER_TEMP/master-\$arch\.tar"') ''
Check '(F) Index ueber push_image.sh --index' ($vy -match 'bash scripts/ci/push_image\.sh --index ') ''
Check '(F) Cache-Schritt vor install_crane.sh, crane im PATH' ($vy -match '(?s)uses: actions/cache@[0-9a-f]{40}.*?crane\.tgz.*?install_crane\.sh "\$RUNNER_TEMP/crane".*?echo "\$RUNNER_TEMP/crane" >> "\$GITHUB_PATH"') ''

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
