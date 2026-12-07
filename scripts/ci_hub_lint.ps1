#Requires -Version 7.6
# ci_hub_lint.ps1 -- In der CI laedt nichts mehr direkt von Docker Hub (hartes Gate). Docker Hub begrenzt Pulls je Runner-Adresse;
# die Jobs ziehen ueber den Spiegel auf ghcr.io (scripts/ci/hub_mirror.sh, gefuellt von .github/workflows/mirror-images.yml,
# der einzigen Ausnahme). Geprueft in .github/workflows/*.yml und .github/actions/**:
#   (A) Jeder Linux-Job, der Docker benutzt (im eigenen Text oder ueber ein aufgerufenes Repo-Skript, transitiv), hat den Schritt
#       `uses: ./.github/actions/hub-mirror` vor dem ersten Schritt mit Docker, und der Job darf Pakete lesen
#       (permissions packages: read/write am Job oder, ohne Job-Block, am Workflow).
#   (B) Dienst-/Job-Container (`image:`) kommen von ghcr.io und tragen `credentials:` (GitHub startet sie vor dem Spiegel-Schritt).
#   (C) `uses: docker://` nur mit ghcr.io.
#   (D) Kein Docker-Hub-Host im Text (docker.io, registry-1.docker.io, hub.docker.com) und keine Client-Werkzeuge
#       (skopeo, crane, regctl, oras, docker manifest, docker buildx imagetools) mit einer Hub-Referenz: die gehen am Spiegel vorbei.
#   (E) `block-hub: 'false'` nur in linux-setup-debian.yml (die VM laedt dort wie ein Nutzer).
#   (F) Jeder Linux-Job mit dem Schritt hub-mirror hat einen Schritt `if: failure()` mit `hub_mirror.sh status`: bei einem Aussetzer
#       des Spiegels meldet Docker nur den Rueckfall auf den gesperrten Hub, der Grund steht nur dort.
#   (G) Ein Schritt `docker run|pull|create` mit einem Hub-Abbild als Name (alpine:3.20, registry:2@sha256:...) und jeder `docker build`
#       mit einem Dockerfile laeuft ueber `ci_net_retry` (scripts/ci/net_retry.sh): ein kurzer Aussetzer kippt den Job sonst.
#   (H) Ein Skript, das ein Linux-Job mit hub-mirror (transitiv) ruft, ruft `docker pull|run|create|build|buildx` nur mit einem
#       Wiederholungs-Baustein im Skript (Install-DockerImage, Invoke-DockerNetRetry, ci_net_retry, Invoke-TestStackNetRetry, _rt_retry)
#       oder mit dem Vermerk `# docker-lokal: <Grund>` (Abbild liegt schon lokal, kein Laden) bzw. `# docker-geschuetzt: <Grund>` (eigene
#       Wiederholung) in derselben oder der Zeile davor. Der Installer (provisioning/) ist ausgenommen: _rt_retry, contract_lint 32/33.
# Aufruf: .\scripts\ci_hub_lint.ps1 [-Root <Baum>]   (-Root nur fuer scripts/dev/ci_images_test.ps1)
# Exit-Code = Anzahl Fehler. Kein Netz, kein Docker.
param([string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

$MirrorWorkflow = 'mirror-images.yml'
. (Join-Path $PSScriptRoot 'lib\lint_allowlist.ps1')   # Ausnahmelisten aus scripts/build/<lint>_allowlist.json
. (Join-Path $PSScriptRoot 'lib\ci_workflow.ps1')
$OpenHubAllowed = Get-LintAllowNames 'ci_hub_lint' 'OpenHubAllowed'
$GuardUse = './.github/actions/hub-mirror'
# docker als Befehl, nicht docker.io, docker://, docker-ce, docker:cli.
$DockerRx = '\bdocker\b(?![.:/-])'
# Ein Abbild mit Namen (nicht Variable, nicht ghcr.io/127.0.0.1/ci-...): name[/pfad]:tag, optional @sha256; der Name mit mindestens einem Buchstaben.
$HubImageRx = '(?<![\w$./=-])(?!ghcr\.io|127\.0\.0\.1|localhost|ci-|ci/)(?=[a-z0-9._/-]*[a-z])[a-z0-9][a-z0-9._-]*(?:/[a-z0-9][a-z0-9._-]*)*:[A-Za-z0-9][\w.-]*(?:@sha256:[0-9a-f]{64})?'

function Get-CodeLines([string]$Text) {
    return @(($Text -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' -and $_ -notmatch '^\s*(-\s+)?name:' })
}

# Repo-Skripte nach Dateiname (transitive Suche ueber Erwaehnungen; Ueberschaetzen ist harmlos, der Schritt kostet Sekunden).
$scriptIndex = @{}
foreach ($d in @('scripts', 'tests', 'provisioning')) {
    $p = Join-Path $Root $d
    if (-not (Test-Path $p)) { continue }
    foreach ($f in (Get-ChildItem $p -Recurse -File -Include '*.ps1', '*.sh' | Where-Object { $_.FullName -notmatch '[\\/]node_modules[\\/]' })) {
        if (-not $scriptIndex.ContainsKey($f.Name)) { $scriptIndex[$f.Name] = New-Object System.Collections.Generic.List[string] }
        $scriptIndex[$f.Name].Add($f.FullName)
    }
}
$dockerCache = @{}
function Test-ScriptUsesDocker([string]$Path, [hashtable]$Seen) {
    if ($dockerCache.ContainsKey($Path)) { return $dockerCache[$Path] }
    if ($Seen.ContainsKey($Path)) { return $false }
    # Ein "nein" unterhalb des Einstiegs kann an einem Zyklus abgeschnitten sein: im Cache nur "ja" und das "nein" des Einstiegs.
    $top = ($Seen.Count -eq 0)
    $Seen[$Path] = $true
    $code = (Get-CodeLines ([System.IO.File]::ReadAllText($Path, $u8))) -join "`n"
    $uses = $code -cmatch $DockerRx
    if (-not $uses) {
        foreach ($m in [regex]::Matches($code, '[\w-]+\.(?:ps1|sh)\b')) {
            if (-not $scriptIndex.ContainsKey($m.Value)) { continue }
            foreach ($t in $scriptIndex[$m.Value]) { if (Test-ScriptUsesDocker $t $Seen) { $uses = $true; break } }
            if ($uses) { break }
        }
    }
    if ($uses -or $top) { $dockerCache[$Path] = $uses }
    return $uses
}
function Test-TextUsesDocker([string]$Text) {
    $code = (Get-CodeLines $Text) -join "`n"
    if ($code -cmatch $DockerRx) { return $true }
    foreach ($m in [regex]::Matches($code, '(?:scripts|tests|provisioning)/[\w./-]+\.(?:ps1|sh)\b')) {
        $full = Join-Path $Root $m.Value
        if ((Test-Path $full) -and (Test-ScriptUsesDocker (Resolve-Path $full).Path @{})) { return $true }
    }
    return $false
}

function Test-GrantsPackages([string[]]$Block) {
    for ($i = 0; $i -lt $Block.Count; $i++) {
        if ($Block[$i] -notmatch '^(\s*)permissions:\s*(\S.*)?$') { continue }
        $inline = $Matches[2]
        if ($inline -match 'write-all|read-all') { return $true }
        if ($inline) { return $false }
        foreach ($l in (Get-YamlBlock $Block $i)) { if ($l -match '^\s+packages:\s*(read|write)\b') { return $true } }
        return $false
    }
    return $null   # kein Block
}

$ghDir = Join-Path $Root '.github'
$ymls = @()
if (Test-Path $ghDir) { $ymls = @(Get-ChildItem $ghDir -Recurse -File -Include '*.yml', '*.yaml') }
foreach ($f in $ymls) {
    $rel = $f.FullName.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/')
    if ($f.Name -eq $MirrorWorkflow) { continue }
    $lines = [System.IO.File]::ReadAllLines($f.FullName, $u8)

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]; $at = "${rel}:$($i + 1)"
        if ($l -match '^\s*#') { continue }
        # (B)
        if ($l -match '^(\s*)image:\s*([''"]?)(.+?)\2\s*(#.*)?$') {
            $img = $Matches[3]
            if ($img -notmatch '^ghcr\.io/') { Fail "${at}: Container-Abbild $img nicht von ghcr.io (GitHub startet es vor dem Spiegel-Schritt: lieber per Schritt docker run danach)" }
            $svc = $i - 1
            while ($svc -ge 0 -and ($lines[$svc] -replace '^(\s*).*$', '$1').Length -ge ($l -replace '^(\s*).*$', '$1').Length) { $svc-- }
            if ($svc -ge 0 -and -not ((Get-YamlBlock $lines $svc) -match '^\s+credentials:')) { Fail "${at}: Container-Abbild ohne credentials: (privates Paket, GitHub laedt vor dem ersten Schritt)" }
        }
        # (C)
        if ($l -match 'uses:\s*[''"]?docker://(\S+)' -and $Matches[1] -notmatch '^ghcr\.io/') { Fail "${at}: uses: docker:// laedt von Docker Hub" }
        # (D)
        if ($l -match '(?<![\w.-])(registry-1\.docker\.io|index\.docker\.io|hub\.docker\.com|docker\.io/)') { Fail "${at}: Docker-Hub-Adresse $($Matches[1]) (am Spiegel vorbei)" }
        if ($l -match '\b(skopeo|crane|regctl|oras)\s|\bdocker\s+(manifest|buildx\s+imagetools)\b') {
            foreach ($tok in ($l -split '\s+')) {
                $t = $tok.Trim('"', "'")
                if ($t -match '^[a-z0-9]+(?:[._-][a-z0-9]+)*(?:/[a-z0-9]+(?:[._-][a-z0-9]+)*)*:[\w][\w.-]*(?:@sha256:[0-9a-f]{64})?$' -and $t -notmatch '^(ghcr\.io|localhost|127\.0\.0\.1)') {
                    Fail "${at}: Client-Werkzeug mit Hub-Referenz $t (geht am Spiegel vorbei)"
                }
            }
        }
        # (E)
        if ($l -match '^\s+block-hub:\s*[''"]?false' -and $OpenHubAllowed -notcontains $f.Name) { Fail "${at}: block-hub false nur in $($OpenHubAllowed -join ', ')" }
    }

    # (A) Jobs der Workflows
    if ($rel -notlike '.github/workflows/*') { continue }
    $wfGrants = $null
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^permissions:') { $wfGrants = Test-GrantsPackages @(Get-YamlBlock $lines $i) }
    }
    foreach ($j in @(Get-WorkflowJobBlocks $lines)) {
        $job = $j.Name; $block = $j.Block; $steps = $j.Steps
        $text = $block -join "`n"
        $runsOn = ($block | Where-Object { $_ -match '^\s+runs-on:' } | Select-Object -First 1)
        if (-not $runsOn) { continue }   # wiederverwendeter Workflow (uses:), dort selbst geprueft
        $linux = $runsOn -match 'ubuntu' -or ($runsOn -match '\$\{\{' -and $text -match 'ubuntu')
        if (-not $linux) { continue }
        if ($steps.Count -eq 0) {
            if (Test-TextUsesDocker $text) { Fail "${rel}: Job ${job}: benutzt Docker, aber seine Schritte sind nicht lesbar (steps: mit Listen-Eintraegen erwartet)" }
            continue
        }
        $firstDocker = -1; $guardAt = -1
        for ($s = 0; $s -lt $steps.Count; $s++) {
            if ($guardAt -lt 0 -and $steps[$s] -match "uses:\s*$([regex]::Escape($GuardUse))\s*(#.*)?(\n|$)") { $guardAt = $s; continue }
            if ($firstDocker -lt 0 -and (Test-TextUsesDocker $steps[$s])) { $firstDocker = $s }
        }
        $at = "${rel}: Job $job"
        if ($firstDocker -ge 0 -and $guardAt -lt 0) { Fail "${at}: benutzt Docker (Schritt $($firstDocker + 1)) ohne den Schritt uses: $GuardUse"; continue }
        if ($firstDocker -ge 0 -and $guardAt -gt $firstDocker) { Fail "${at}: $GuardUse erst nach dem ersten Docker-Schritt ($($firstDocker + 1))" }
        if ($guardAt -ge 0) {
            # (F)
            $hasStatus = $false
            foreach ($st in $steps) { if ($st -match 'if:\s*(failure\(\)|always\(\))' -and $st -match 'hub_mirror\.sh"?\s+status') { $hasStatus = $true } }
            if (-not $hasStatus) { Fail "${at}: kein Schritt if: failure() mit hub_mirror.sh status (Zustand des Spiegels bei einem Aussetzer)" }
            # (G)
            foreach ($st in $steps) {
                foreach ($cl in (Get-CodeLines $st)) {
                    if ($cl -match 'ci_net_retry') { continue }
                    if ($cl -cmatch '\bdocker\s+(run|pull|create)\b' -and $cl -cmatch $HubImageRx) { Fail "${at}: docker mit dem Hub-Abbild $($Matches[0]) ohne ci_net_retry (scripts/ci/net_retry.sh)" }
                    # Ein Bau steht oft in einer Funktion, die der Schritt per ci_net_retry ruft: der Schritt traegt das Wort.
                    if ($cl -cmatch '\bdocker\s+build\b' -and $cl -match 'Dockerfile' -and $st -notmatch 'ci_net_retry') { Fail "${at}: docker build mit Dockerfile ohne ci_net_retry (scripts/ci/net_retry.sh)" }
                }
            }
            $jobGrants = Test-GrantsPackages $block
            $ok = if ($null -ne $jobGrants) { $jobGrants } else { $wfGrants -eq $true }
            if (-not $ok) { Fail "${at}: $GuardUse braucht permissions packages: read (Job, oder Workflow ohne Job-Block)" }
        }
    }
}

# (H) Skripte, die ein Linux-Job mit hub-mirror transitiv ruft: Docker-Aufrufe mit Baustein oder Vermerk.
$guardedRoots = @()
foreach ($f in $ymls) {
    if ($f.FullName -notmatch '[\\/]workflows[\\/]' -or $f.Name -eq $MirrorWorkflow) { continue }
    $ls = [System.IO.File]::ReadAllLines($f.FullName, $u8)
    foreach ($j in @(Get-WorkflowJobBlocks $ls)) {
        $jt = $j.Block -join "`n"
        if ($jt -notmatch [regex]::Escape($GuardUse)) { continue }
        foreach ($m in [regex]::Matches(((Get-CodeLines $jt) -join "`n"), '(?:scripts|tests|provisioning)/[\w./-]+\.(?:ps1|sh)\b')) {
            $full = Join-Path $Root $m.Value
            if (Test-Path $full) { $guardedRoots += (Resolve-Path $full).Path }
        }
    }
}
$reach = @{}
$queue = New-Object System.Collections.Generic.Queue[string]
foreach ($r in ($guardedRoots | Select-Object -Unique)) { $reach[$r] = $true; $queue.Enqueue($r) }
while ($queue.Count) {
    $cur = $queue.Dequeue()
    $code = (Get-CodeLines ([System.IO.File]::ReadAllText($cur, $u8))) -join "`n"
    foreach ($m in [regex]::Matches($code, '[\w-]+\.(?:ps1|sh)\b')) {
        if (-not $scriptIndex.ContainsKey($m.Value)) { continue }
        foreach ($t in $scriptIndex[$m.Value]) { if (-not $reach.ContainsKey($t)) { $reach[$t] = $true; $queue.Enqueue($t) } }
    }
}
$FetchRx = '(?<![\w.-])docker\s+(pull|run|create|build|buildx)\b|@\(\s*''(pull|run|create|build|buildx)''\s*[,)]'
$GuardWordRx = 'Install-DockerImage|Invoke-DockerNetRetry|Invoke-TestStackNetRetry|ci_net_retry|_rt_retry'
foreach ($path in $reach.Keys) {
    $rel = $path.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/')
    # Der Installer (provisioning/) hat seinen eigenen Wiederholungs-Baustein (_rt_retry) und die Regeln von contract_lint 32/33.
    if ($rel -like 'provisioning/*') { continue }
    $all = [System.IO.File]::ReadAllText($path, $u8)
    if ($all -cmatch $GuardWordRx) { continue }
    $rows = $all -split "`r?`n"
    for ($i = 0; $i -lt $rows.Count; $i++) {
        # Ein Treffer nur im Code, nicht im Zeilenkommentar hinter dem Befehl.
        $codePart = ($rows[$i] -split '\s#\s', 2)[0]
        if ($rows[$i] -match '^\s*#' -or $codePart -cnotmatch $FetchRx) { continue }
        $mark = ($rows[$i] -match '#\s*docker-(lokal|geschuetzt):\s*\S') -or ($i -gt 0 -and $rows[$i - 1] -match '^\s*#\s*docker-(lokal|geschuetzt):\s*\S')
        if (-not $mark) { Fail "${rel}:$($i + 1): docker pull/run/build ohne Wiederholungs-Baustein (Install-DockerImage, Invoke-DockerNetRetry, ci_net_retry) und ohne Vermerk '# docker-lokal: <Grund>' bzw. '# docker-geschuetzt: <Grund>'" }
    }
}

if ($fails) { Write-Host "ci_hub_lint: $fails Fehler." -ForegroundColor Red } else { Write-Host 'ci_hub_lint: ok' -ForegroundColor Green }
exit ([Math]::Min($fails, 255))
