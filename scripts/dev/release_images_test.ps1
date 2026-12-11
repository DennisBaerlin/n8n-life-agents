#Requires -Version 7.6
# release_images_test.ps1 -- Regressionstest fuer scripts/lib/release_images.ps1 (Pin-Zeile, Herkunft im Git, Blick ins Register).
# Teil A (immer, ohne Netz/Docker): Get-/Set-MasterPin, Get-/Set-SetupPin (setup.sh), Test-MasterRevision, New-MasterBuildContext,
#   Test-ReleaseTarball und Test-ReleaseSetup in einem Wegwerf-Repo, Test-ReleaseSums (SHA256SUMS) in einem Temp-Ordner; liest die
#   echte compose.yml und setup.sh.
# Teil B (nur mit -Registry): kleine Test-Images in ein lokales Register (registry:2 auf 127.0.0.1) und Get-MasterImageReport
#   dagegen: Multi-Arch mit Label = gruen; eine Plattform, ohne Label, falscher Digest = rot. Das Register startet der Aufrufer
#   (Docker nur mit eigenem Vorsatz), z. B.:
#     docker run -d --name release-test-registry -p 127.0.0.1:5099:5000 registry:2
#     .\scripts\dev\release_images_test.ps1 -Registry 127.0.0.1:5099
#     docker rm -fv release-test-registry
# Teil C (nur mit -MasterImage <register/pfad@sha256:…>, ein Multi-Arch-Index aus HEAD wie in version.yml gebaut: Bau-Kontext per
#   New-MasterBuildContext, je Plattform docker build mit Label revision, docker buildx imagetools create, in ein lokales Register):
#   die Pruefung des Jobs sign (Test-ReleaseCompose) gegen lose Pin-Commits — gruen, Installer geaendert, falscher Digest,
#   Asset abweichend, ohne Pin. Legt nur lose Git-Objekte an (kein Branch, kein Tag).
# Teil D (immer, ohne Docker): Release-Version im master-Abbild (RELEASE_TAG in master.Dockerfile, version.yml und
#   genericity.yml) und shm_size des master in compose.yml; liest diese Repo-Dateien.
# Exit-Code = Anzahl Fehler.
param([string]$Registry, [string]$MasterImage)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$u8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\release_images.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
$failed = 0; $passed = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:passed++; Write-Host "  [OK]   $Name" -ForegroundColor Green }
    else { $script:failed++; Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red }
}
function Throws([scriptblock]$Sb) { try { & $Sb | Out-Null; return $false } catch { return $true } }

$D = 'sha256:' + ('ab' * 32)
$base = "x-images:`n  busybox: &img_busybox busybox:1@$D`n  master: &img_master $MasterPinNeutral`nservices:`n  master:`n    image: *img_master`n"

Write-Host 'A: Pin-Zeile' -ForegroundColor Cyan
Check 'neutral erkannt' ((Get-MasterPin $base).Form -eq 'neutral')
$pinned = Set-MasterPin $base -Ref 'ghcr.io/o/r/master' -Digest $D
Check 'Pin gesetzt' ((Get-MasterPin $pinned).Ref -eq 'ghcr.io/o/r/master' -and (Get-MasterPin $pinned).Digest -eq $D)
Check 'Pin-Zeile exakt' ($pinned -match [regex]::Escape("  master: &img_master `${LA_MASTER_IMAGE:-ghcr.io/o/r/master@$D}"))
Check 'zurueck auf neutral = Ausgangstext' ((Set-MasterPin $pinned) -ceq $base)
Check 'nur die Pin-Zeile geaendert' ((($pinned -split "`n") | Where-Object { ($base -split "`n") -notcontains $_ }).Count -eq 1)
Check 'CRLF bleibt erhalten' ((Set-MasterPin ($base -replace "`n", "`r`n") -Ref 'ghcr.io/o/r/master' -Digest $D) -match "@$D\}`r`n")
Check 'lokales Register mit Port' ((Get-MasterPin (Set-MasterPin $base -Ref '127.0.0.1:5099/di5/master' -Digest $D)).Ref -eq '127.0.0.1:5099/di5/master')
Check 'Tag statt Digest = Abbruch' (Throws { Get-MasterPin ($base.Replace($MasterPinNeutral, '${LA_MASTER_IMAGE:-ghcr.io/o/r/master:v1}')) })
Check 'Grossbuchstaben = Abbruch' (Throws { Set-MasterPin $base -Ref 'ghcr.io/O/r/master' -Digest $D })
Check 'kurzer Digest = Abbruch' (Throws { Set-MasterPin $base -Ref 'ghcr.io/o/r/master' -Digest 'sha256:abc' })
Check 'fehlende Zeile = Abbruch' (Throws { Get-MasterPin ($base -replace '  master: &img_master [^\n]*\n', '') })
Check 'doppelte Zeile = Abbruch' (Throws { Get-MasterPin ($base + "  master: &img_master $MasterPinNeutral`n") })
Check 'freie Vorgabe = Abbruch' (Throws { Get-MasterPin ($base.Replace($MasterPinNeutral, '${LA_MASTER_IMAGE:-x}')) })
$real = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\..\$MasterComposeRel"), $u8)
Check 'echte compose.yml lesbar' (-not (Throws { Get-MasterPin $real }))

Write-Host 'A: Pin in setup.sh (Get-/Set-SetupPin)' -ForegroundColor Cyan
$sNeutral = "#!/usr/bin/env bash`nset -e`nMASTER_IMAGE_PIN=''`nR=1`n"
$sPin = "ghcr.io/o/r/master@$D"
Check 'Platzhalter neutral' ((Get-SetupPin $sNeutral) -ceq '')
$sSet = Set-SetupPin $sNeutral $sPin
Check 'Pin gesetzt' ((Get-SetupPin $sSet) -ceq $sPin)
Check 'nur die Pin-Zeile geaendert' ((($sSet -split "`n") | Where-Object { ($sNeutral -split "`n") -notcontains $_ }).Count -eq 1)
Check 'zurueck auf neutral = Ausgangstext' ((Set-SetupPin $sSet '') -ceq $sNeutral)
Check 'CRLF bleibt erhalten' ((Set-SetupPin ($sNeutral -replace "`n", "`r`n") $sPin) -match "@$D'`r`n")
Check 'Tag statt Digest = Abbruch' (Throws { Set-SetupPin $sNeutral 'ghcr.io/o/r/master:v1' })
Check 'Grossbuchstaben = Abbruch' (Throws { Set-SetupPin $sNeutral "ghcr.io/O/r/master@$D" })
Check 'fehlende Zeile = Abbruch' (Throws { Get-SetupPin "#!/bin/bash`n" })
Check 'doppelte Zeile = Abbruch' (Throws { Get-SetupPin ($sNeutral + "MASTER_IMAGE_PIN=''`n") })
Check 'echte setup.sh traegt den Platzhalter' ((Get-SetupPin ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\..\$SetupRel"), $u8))) -ceq '')
Check 'setup.sh steht in der Liste der Release-Dateien' ($ReleaseSumAssets -contains 'setup.sh')
Write-Host 'A: Herkunft (Test-MasterRevision) im Wegwerf-Repo' -ForegroundColor Cyan
Clear-GitEnvironment
$repo = Join-Path ([System.IO.Path]::GetTempPath()) ('rit_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
New-Item -ItemType Directory -Force $repo | Out-Null
function TGit { $o = & git -C $repo -c user.name=Test -c user.email=test@example.com -c core.autocrlf=false @args 2>$null; if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ')" }; $o }
function Put([string]$Rel, [string]$Text) { $p = Join-Path $repo $Rel; New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null; [System.IO.File]::WriteAllText($p, $Text, $u8) }
try {
    Initialize-GitSandbox $repo
    Put $MasterComposeRel $base; Put 'provisioning/a.sh' "echo a`n"; Put 'packages/p/x.md' "x`n"; Put '.gitattributes' "* text eol=lf`n"; Put 'docs/d.md' "d`n"   # lint-ignore: Pfade im Wegwerf-Repo
    TGit add -A | Out-Null; TGit commit -q -m base | Out-Null
    $r0 = (TGit rev-parse HEAD).Trim()
    Put $MasterComposeRel $pinned; TGit commit -q -am pin | Out-Null; TGit tag t-ok | Out-Null
    Check 'nur Pin seit dem Bau = gruen' ((Test-MasterRevision $repo $r0 't-ok').Count -eq 0) ((Test-MasterRevision $repo $r0 't-ok') -join '; ')
    Put 'docs/d.md' "d2`n"; TGit commit -q -am docs | Out-Null; TGit tag t-docs | Out-Null   # lint-ignore: Pfade im Wegwerf-Repo
    Check 'Doku ausserhalb des Release-Baums = gruen' ((Test-MasterRevision $repo $r0 't-docs').Count -eq 0)
    Put 'provisioning/a.sh' "echo b`n"; TGit commit -q -am code | Out-Null; TGit tag t-code | Out-Null
    Check 'Installer-Datei geaendert = rot' ((Test-MasterRevision $repo $r0 't-code').Count -eq 1)
    TGit checkout -q -b side $r0 | Out-Null
    Put $MasterComposeRel ($pinned + "# mehr`n"); TGit commit -q -am more | Out-Null; TGit tag t-more | Out-Null
    Check 'compose.yml mehr als die Pin-Zeile = rot' ((Test-MasterRevision $repo $r0 't-more').Count -eq 1)
    Check 'Revision kein Vorfahr = rot' ((Test-MasterRevision $repo (TGit rev-parse t-code).Trim() 't-more').Count -eq 1)
    Check 'Revision unbekannt = rot' ((Test-MasterRevision $repo ('0' * 40) 't-ok').Count -eq 1)
    # Bau-Kontext (New-MasterBuildContext, version.yml): Release-Baum mit neutraler Pin-Zeile, Arbeitsbaum unberuehrt
    $ctx = Join-Path $repo 'ctx.tar'
    $ctxTree = New-MasterBuildContext $repo 't-ok' $ctx
    $ctxCompose = (& git -C $repo show "${ctxTree}:$MasterComposeRel") -join "`n"
    Check 'Bau-Kontext: Pin-Zeile neutral' ((Get-MasterPin $ctxCompose).Form -eq 'neutral')
    Check 'Bau-Kontext: sonst gleicher Baum wie der Stand' (@(& git -C $repo diff --name-only 't-ok' $ctxTree).Count -eq 1)
    $ctxList = @(& (Get-TarExe) -tf $ctx)
    Check 'Bau-Kontext: nur der Release-Baum' (($ctxList -contains 'provisioning/a.sh') -and -not ($ctxList | Where-Object { $_ -like 'docs/*' }))
    Check 'Bau-Kontext: Arbeitsbaum und Index unberuehrt' (-not (TGit status --porcelain -- $MasterComposeRel))
    # Tar-Strom (Test-ReleaseTarball, Job sign): Archiv des Tags = gruen, Archiv eines anderen Stands unter demselben Namen = rot
    $td = Join-Path $repo 'tarcheck'; New-Item -ItemType Directory -Force $td | Out-Null
    TGit archive --format=tar.gz '--prefix=n8n-life-agents-t-ok/' -o (Join-Path $td 'ok.tar.gz') 't-ok' @ReleasePathspec | Out-Null
    Check 'Tarball = git archive des Tags: gruen' ((Test-ReleaseTarball $repo 't-ok' $td 'ok.tar.gz').Count -eq 0) ((Test-ReleaseTarball $repo 't-ok' $td 'ok.tar.gz') -join '; ')
    $td2 = Join-Path $repo 'tarcheck2'; New-Item -ItemType Directory -Force $td2 | Out-Null
    TGit archive --format=tar.gz '--prefix=n8n-life-agents-t-ok/' -o (Join-Path $td2 'bad.tar.gz') 't-code' @ReleasePathspec | Out-Null
    Check 'Tarball eines anderen Stands: rot, nennt die Datei' (((Test-ReleaseTarball $repo 't-ok' $td2 'bad.tar.gz') -join ' ') -match 'provisioning/a\.sh')
    # Asset setup.sh (Test-ReleaseSetup): Tag-Datei mit dem Pin der compose.yml desselben Tags
    TGit checkout -q -b setupside t-ok | Out-Null
    Put $SetupRel $sNeutral; TGit add -A | Out-Null; TGit commit -q -m setup | Out-Null; TGit tag t-setup | Out-Null
    $assetFile = Join-Path $repo 'asset-setup.sh'
    [System.IO.File]::WriteAllText($assetFile, (Set-SetupPin $sNeutral "ghcr.io/o/r/master@$D"), $u8)
    Check 'setup.sh mit dem Pin der compose.yml = gruen' ((Test-ReleaseSetup $repo 't-setup' $assetFile).Count -eq 0) ((Test-ReleaseSetup $repo 't-setup' $assetFile) -join '; ')
    [System.IO.File]::WriteAllText($assetFile, $sNeutral, $u8)
    Check 'setup.sh ohne Pin = rot' ((Test-ReleaseSetup $repo 't-setup' $assetFile).Count -eq 1)
    [System.IO.File]::WriteAllText($assetFile, (Set-SetupPin $sNeutral ('ghcr.io/o/r/master@sha256:' + ('1' * 64))), $u8)
    Check 'setup.sh mit fremdem Pin = rot' ((Test-ReleaseSetup $repo 't-setup' $assetFile).Count -eq 1)
    [System.IO.File]::WriteAllText($assetFile, ((Set-SetupPin $sNeutral "ghcr.io/o/r/master@$D") + "echo boese`n"), $u8)
    Check 'setup.sh mit zusaetzlicher Zeile = rot' ((Test-ReleaseSetup $repo 't-setup' $assetFile).Count -eq 1)
    Check 'Tag ohne setup.sh = rot' ((Test-ReleaseSetup $repo 't-ok' $assetFile).Count -eq 1)
} finally { Remove-Item -LiteralPath $repo -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host 'A: SHA256SUMS (Test-ReleaseSums)' -ForegroundColor Cyan
$sd = Join-Path ([System.IO.Path]::GetTempPath()) ('ris_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
New-Item -ItemType Directory -Force $sd | Out-Null
try {
    $tb = 'n8n-life-agents-v9.9.9.tar.gz'
    foreach ($n in @($tb) + $ReleaseSumAssets) { [System.IO.File]::WriteAllText((Join-Path $sd $n), "inhalt $n`n", $u8) }
    $lines = foreach ($n in @($tb) + $ReleaseSumAssets) { "$((Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $sd $n)).Hash.ToLowerInvariant())  $n" }
    [System.IO.File]::WriteAllText((Join-Path $sd 'SHA256SUMS'), ($lines -join "`n") + "`n", $u8)
    Check 'passende Liste = gruen' ((Test-ReleaseSums $sd $tb).Count -eq 0)
    # Fester Wert aus sha256sum: Get-FileHash liefert Grossbuchstaben, die Liste muss klein bleiben.
    [System.IO.File]::WriteAllBytes((Join-Path $sd $tb), [byte[]](0x61, 0x62, 0x63))
    $abc = @("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  $tb") + @($lines | Select-Object -Skip 1)
    [System.IO.File]::WriteAllText((Join-Path $sd 'SHA256SUMS'), ($abc -join "`n") + "`n", $u8)
    Check 'sha256sum-Zeile (Hex klein) = gruen' ((Test-ReleaseSums $sd $tb).Count -eq 0)
    [System.IO.File]::WriteAllText((Join-Path $sd 'SHA256SUMS'), (($abc | ForEach-Object { $_.Substring(0, 64).ToUpperInvariant() + $_.Substring(64) }) -join "`n") + "`n", $u8)
    Check 'dieselbe Zeile in Grossbuchstaben = rot' ((Test-ReleaseSums $sd $tb).Count -eq 1)
    [System.IO.File]::WriteAllText((Join-Path $sd $tb), "inhalt $tb`n", $u8)
    [System.IO.File]::WriteAllText((Join-Path $sd 'SHA256SUMS'), (($lines | Select-Object -First 2) -join "`n") + "`n", $u8)
    Check 'DMG/EXE fehlen in der Liste = rot' ((Test-ReleaseSums $sd $tb).Count -eq 1)
    [System.IO.File]::WriteAllText((Join-Path $sd 'SHA256SUMS'), ($lines -join "`n") + "`n", $u8)
    [System.IO.File]::WriteAllText((Join-Path $sd 'compose.yml'), "anders`n", $u8)
    Check 'geaenderte compose.yml = rot' ((Test-ReleaseSums $sd $tb).Count -eq 1)
    Remove-Item (Join-Path $sd 'lifeagents.dmg')
    Check 'fehlendes Asset = rot' ((Test-ReleaseSums $sd $tb).Count -ge 1)
} finally { Remove-Item -LiteralPath $sd -Recurse -Force -ErrorAction SilentlyContinue }

if ($MasterImage) {
    # Ganze Kette gegen ein echtes, schon gebautes master-Image (aus HEAD, siehe Kopf Teil C):
    # Pin-Commit als loses Objekt (commit-tree, kein Branch, keine Hooks), dann Test-ReleaseCompose wie der Job sign.
    Write-Host "C: Kette mit $MasterImage" -ForegroundColor Cyan
    $root = (& git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
    $mRef, $mDig = $MasterImage -split '@', 2
    $cw = Join-Path ([System.IO.Path]::GetTempPath()) ('ric_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    New-Item -ItemType Directory -Force $cw | Out-Null
    function New-LooseCommit([hashtable]$Files) {
        $env:GIT_INDEX_FILE = Join-Path $cw 'index'
        try {
            & git -C $root read-tree HEAD
            foreach ($k in $Files.Keys) {
                $f = Join-Path $cw 'blob'; [System.IO.File]::WriteAllText($f, $Files[$k], $u8)
                $b = (& git -C $root hash-object -w --no-filters $f).Trim()
                & git -C $root update-index --add --cacheinfo "100644,$b,$k"
            }
            $t = (& git -C $root write-tree).Trim()
        } finally { Remove-Item env:GIT_INDEX_FILE }
        return (& git -C $root -c user.name=Test -c user.email=test@example.com commit-tree $t -p HEAD -m 'di5 chain test').Trim()
    }
    try {
        $headCompose = (& git -C $root show "HEAD:$MasterComposeRel") -join "`n"
        $pinnedTxt = (Set-MasterPin $headCompose -Ref $mRef -Digest $mDig) + "`n"
        $asset = Join-Path $cw 'compose.yml'; [System.IO.File]::WriteAllText($asset, $pinnedTxt, $u8)
        $ok = New-LooseCommit @{ $MasterComposeRel = $pinnedTxt }
        $r = Test-ReleaseCompose $root $ok $asset
        Check 'Pin-Commit nach dem Bau = gruen' ($r.Problems.Count -eq 0) ($r.Problems -join '; ')
        $bad = New-LooseCommit @{ $MasterComposeRel = $pinnedTxt; 'provisioning/di5_chain_extra.sh' = "echo x`n" }   # lint-ignore: Wegwerf-Objekt
        $r = Test-ReleaseCompose $root $bad $asset
        Check 'Installer seit dem Bau geaendert = rot' ($r.Problems.Count -eq 1 -and ($r.Problems -join ' ') -match 'neu bauen') ($r.Problems -join '; ')
        $wrong = (Set-MasterPin $headCompose -Ref $mRef -Digest ('sha256:' + ('1' * 64))) + "`n"
        $wc = New-LooseCommit @{ $MasterComposeRel = $wrong }
        [System.IO.File]::WriteAllText($asset, $wrong, $u8)
        $r = Test-ReleaseCompose $root $wc $asset
        Check 'Digest nicht im Register = rot' ($r.Problems.Count -ge 1) ($r.Problems -join '; ')
        $r = Test-ReleaseCompose $root $ok $asset
        Check 'Asset != Datei des Tags = rot' ($r.Problems.Count -eq 1 -and ($r.Problems -join ' ') -match 'weicht') ($r.Problems -join '; ')
        [System.IO.File]::WriteAllText($asset, $headCompose + "`n", $u8)
        $r = Test-ReleaseCompose $root 'HEAD' $asset
        Check 'ohne Release-Pin = rot' (($r.Problems -join ' ') -match 'keinen Release-Pin') ($r.Problems -join '; ')
    } finally { Remove-Item -LiteralPath $cw -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($Registry) {
    Write-Host "B: Register $Registry" -ForegroundColor Cyan
    $bb = ([regex]::Match($real, '(?m)^\s+busybox:\s*&img_busybox\s+(\S+)')).Groups[1].Value
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rib_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    New-Item -ItemType Directory -Force $work | Out-Null
    function Build-Test([string]$Name, [string]$Platforms, [string[]]$Labels) {
        [System.IO.File]::WriteAllText((Join-Path $work 'Dockerfile'), "FROM $bb`nRUN echo $Name > /n`n", $u8)
        $meta = Join-Path $work "$Name.json"
        $a = @('buildx', 'build', '-q', '--platform', $Platforms, '--provenance=false', '--sbom=false', '--metadata-file', $meta,
            '--output', 'type=image,push=true', '-t', "$Registry/di5test/${Name}:t")
        foreach ($l in $Labels) { $a += @('--label', $l) }
        & docker @a $work *> $null
        if ($LASTEXITCODE -ne 0) { throw "Test-Image $Name nicht baubar." }
        return ([System.IO.File]::ReadAllText($meta, $u8) | ConvertFrom-Json).'containerimage.digest'
    }
    try {
        $rev = 'org.opencontainers.image.revision=' + ('c' * 40)
        $ok = Build-Test 'multi' 'linux/amd64,linux/arm64' @($rev, 'org.opencontainers.image.version=v9.9.9')
        $rep = Get-MasterImageReport "$Registry/di5test/multi" $ok
        Check 'Multi-Arch mit Label = gruen' ($rep.Ok -and $rep.Revision -eq ('c' * 40) -and $rep.Version -eq 'v9.9.9') ($rep.Problems -join '; ')
        $one = Build-Test 'single' 'linux/amd64' @($rev)
        $rep = Get-MasterImageReport "$Registry/di5test/single" $one
        Check 'nur eine Plattform (kein Index) = rot' ((-not $rep.Ok) -and ($rep.Problems -join ' ') -match 'Multi-Arch') ($rep.Problems -join '; ')
        $arm = Build-Test 'armonly' 'linux/arm64,linux/arm/v7' @($rev)
        $rep = Get-MasterImageReport "$Registry/di5test/armonly" $arm
        Check 'Index ohne amd64 = rot' ((-not $rep.Ok) -and ($rep.Problems -join ' ') -match 'amd64') ($rep.Problems -join '; ')
        $nol = Build-Test 'nolabel' 'linux/amd64,linux/arm64' @()
        $rep = Get-MasterImageReport "$Registry/di5test/nolabel" $nol
        Check 'ohne Revision-Label = rot' ((-not $rep.Ok) -and ($rep.Problems -join ' ') -match 'revision') ($rep.Problems -join '; ')
        $rep = Get-MasterImageReport "$Registry/di5test/multi" ('sha256:' + ('0' * 64))
        Check 'Digest nicht im Register = rot' (-not $rep.Ok) ($rep.Problems -join '; ')
        $rep = Get-MasterImageReport "$Registry/di5test/fehlt" $ok
        Check 'Pfad nicht im Register = rot' (-not $rep.Ok)
    } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host 'D: Release-Version im master-Image (ohne sie bleibt VERSION = dev, der Release-Check schickt nie eine Karte)' -ForegroundColor Cyan
$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$dockerfile = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'provisioning\compose\master.Dockerfile'), $u8)
$versionYml = [System.IO.File]::ReadAllText((Join-Path $repoRoot '.github\workflows\version.yml'), $u8)
$genericity = [System.IO.File]::ReadAllText((Join-Path $repoRoot '.github\workflows\genericity.yml'), $u8)
Check 'Dockerfile: ARG RELEASE_TAG=dev, dann ENV RELEASE_TAG=$RELEASE_TAG' ($dockerfile -match '(?ms)^ARG RELEASE_TAG=dev\s*$.*^ENV RELEASE_TAG=\$RELEASE_TAG\s*$')
Check 'version.yml gibt RELEASE_TAG=$VERSION als Build-Argument mit, fuer beide Plattformen' ($versionYml -match '--build-arg "RELEASE_TAG=\$VERSION"' -and $versionYml -match 'for arch in amd64 arm64')
Check 'CI: kein von Hand eingespritztes RELEASE_TAG beim Installieren' ($genericity -notmatch 'docker exec -e RELEASE_TAG=')
$ciBuilds = [regex]::Matches($genericity, 'docker build -q -f provisioning/compose/master\.Dockerfile[^\r\n]*')
Check 'CI: alle drei master-Bauten (Installations-, Update- und Linux-Einrichter-Lauf) tragen das Build-Argument' ($ciBuilds.Count -eq 3 -and @($ciBuilds | Where-Object { $_.Value -match '--build-arg RELEASE_TAG=v\d+\.\d+\.\d+' }).Count -eq 3) "($($ciBuilds.Count) Bauten)"
Check 'CI: der Verbund startet nur ueber den Kern (docker run … stack), nie ueber stack.sh auf dem Rechner' ($genericity -notmatch 'bash provisioning/compose/stack\.sh' -and $genericity -match 'docker run --rm -i "\$\{CORE_A\[@\]\}"' -and $genericity -match '(?m)^\s+core_run up1 up\s*$' -and $genericity -match '(?m)^\s+core_run take up\s*$')
Check 'CI: Installations-Lauf prueft die VERSION nach der Installation' ($genericity -match '(?s)name: Assert the stack.*?lifeagents version.*?= v9\.0\.0.*?name: Second run')
$masterBlock = [regex]::Match($real, '(?ms)^  master:\r?\n(.*?)(?=^  \S|^\S)').Groups[1].Value
$shm = [regex]::Match($masterBlock, '(?m)^    shm_size:\s*(\d+)m\s*$')
Check 'compose.yml: master hat shm_size 256m..512m (die Sicherung legt Dump + Tarball in /dev/shm, Docker-Standard 64m)' ($shm.Success -and [int]$shm.Groups[1].Value -ge 256 -and [int]$shm.Groups[1].Value -le 512)

$releaseYml = [System.IO.File]::ReadAllText((Join-Path $repoRoot '.github\workflows\release.yml'), $u8)
$desktopYml = [System.IO.File]::ReadAllText((Join-Path $repoRoot '.github\workflows\desktop-build.yml'), $u8)
Check 'CI: kein .sha256-Sidecar neben den App-Dateien (die eine Pruefsumme ist die unterschriebene SHA256SUMS)' (($releaseYml + $desktopYml) -notmatch '\.sha256\b')

Write-Host ("{0} ok, {1} Fehler" -f $passed, $failed) -ForegroundColor $(if ($failed) { 'Red' } else { 'Green' })
exit $failed
