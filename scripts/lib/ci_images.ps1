#Requires -Version 5.1
# Fremd-Abbilder (Docker Hub) der CI und ihr Spiegel auf ghcr.io/<owner>/mirror/<Hub-Pfad>. Die Liste wird aus dem Baum
# abgeleitet, nie abgeschrieben: x-images in provisioning/compose/compose.yml, FROM-Zeilen der Dockerfiles unter provisioning/
# und tests/, Abbild-Konstanten der Skripte (`$Image = '<ref>'` am Zeilenanfang), in den Workflows gepinnte Referenzen
# (<ref>@sha256:..., auch Spiegel-Referenzen) und `images:` des Spiegel-Schritts (.github/actions/hub-mirror). Wer ein Abbild an
# anderer Stelle einfuehrt, merkt es am gesperrten Docker Hub im CI-Lauf (scripts/ci/hub_mirror.sh).
# Dazu das eine selbst gebaute Abbild im Spiegel (Get-DbTestFaketimeImage).
# Benutzer: scripts/ci_images.ps1 (Spiegeln, Pruefen, Vorab-Pruefung im Job), scripts/bootstrap_test_db.ps1 -FakeDate;
# Test: scripts/dev/ci_images_test.ps1.

# Test-Abbild mit libfaketime (tests/util/faketime.Dockerfile). Basis = postgres-Pin des Verbunds, Tag = Hash aus Dockerfile und
# Pin: ein neuer Stand bekommt einen neuen Namen, ein vorhandener Name wird nie neu gebaut (darum Tag statt Digest-Pin, der je
# Aenderung einen zweiten Commit braeuchte). MirrorRepo = Pfad unter ghcr.io/<owner>/mirror/.
function Get-DbTestFaketimeImage {
    param([Parameter(Mandatory)][string]$RepoRoot)
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $dockerfile = Join-Path $RepoRoot 'tests/util/faketime.Dockerfile'
    $compose = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning/compose/compose.yml'), $u8)
    if ($compose -notmatch '(?m)^\s+postgres:\s*&img_postgres\s+"?([^\s"#]+)') { throw 'compose.yml: Pin &img_postgres nicht gefunden.' }
    $base = $Matches[1]
    $text = [System.IO.File]::ReadAllText($dockerfile, $u8).Replace("`r`n", "`n")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hex = [System.BitConverter]::ToString($sha.ComputeHash($u8.GetBytes("$text`n$base"))).Replace('-', '').ToLowerInvariant()
    $tag = "src-$($hex.Substring(0, 12))"
    return [pscustomobject]@{ Base = $base; Tag = $tag; Dockerfile = $dockerfile
        LocalRef = "lifeagents-dbtest-faketime:$tag"; MirrorRepo = 'self/dbtest-faketime' }
}

# Hub-Referenz zerlegen; $null fuer fremde Register (ghcr.io, localhost:5000) und Referenzen mit Variablen.
# Name = kurze Schreibweise (busybox, n8nio/n8n), Repo = Pfad im Register (library/busybox), Tag leer bei reinem Digest.
function ConvertTo-HubImage {
    param([Parameter(Mandatory)][string]$Ref)
    $r = $Ref.Trim().Trim('"', "'")
    if (-not $r -or $r -match '[\$\{\}\s]') { return $null }
    $digest = ''
    if ($r -match '^(.+)@(sha256:[0-9a-f]{64})$') { $r = $Matches[1]; $digest = $Matches[2] }
    $tag = ''
    $slash = $r.LastIndexOf('/'); $colon = $r.LastIndexOf(':')
    if ($colon -gt $slash) { $tag = $r.Substring($colon + 1); $r = $r.Substring(0, $colon) }
    if (-not $tag -and -not $digest) { $tag = 'latest' }
    $parts = @($r.Split('/'))
    if ($parts.Count -gt 1 -and ($parts[0] -match '[.:]' -or $parts[0] -eq 'localhost')) {
        if ($parts[0] -ne 'docker.io') { return $null }
        $parts = @($parts[1..($parts.Count - 1)])
    }
    if ($parts | Where-Object { $_ -notmatch '^[a-z0-9]+([._-][a-z0-9]+)*$' }) { return $null }
    $repo = if ($parts.Count -eq 1) { "library/$($parts[0])" } else { $parts -join '/' }
    $name = $repo -replace '^library/', ''
    $full = $name + $(if ($tag) { ":$tag" } else { '' }) + $(if ($digest) { "@$digest" } else { '' })
    return [pscustomobject]@{ Ref = $full; Name = $name; Repo = $repo; Tag = $tag; Digest = $digest }
}

function Get-RepoRelPath([string]$Root, [string]$Path) {
    return $Path.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/')
}

# Alle Fremd-Abbilder des Baums, je Referenz einmal; Sources = Fundstellen (Datei:Zeile).
function Get-CiForeignImages {
    param([Parameter(Mandatory)][string]$Root)
    $Root = (Resolve-Path $Root).Path
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $found = [ordered]@{}
    $add = {
        param([string]$Ref, [string]$Source)
        $img = ConvertTo-HubImage $Ref
        if (-not $img) { return }
        if (-not $found.Contains($img.Ref)) {
            $found[$img.Ref] = [pscustomobject]@{ Ref = $img.Ref; Name = $img.Name; Repo = $img.Repo; Tag = $img.Tag; Digest = $img.Digest
                                                  Sources = (New-Object System.Collections.Generic.List[string]) }
        }
        $found[$img.Ref].Sources.Add($Source)
    }
    $scan = {
        param([System.IO.FileInfo]$File, [string]$Pattern, [int]$Group)
        $lines = [System.IO.File]::ReadAllLines($File.FullName, $u8)
        $rel = Get-RepoRelPath $Root $File.FullName
        for ($i = 0; $i -lt $lines.Count; $i++) {
            foreach ($m in [regex]::Matches($lines[$i], $Pattern)) { & $add $m.Groups[$Group].Value "${rel}:$($i + 1)" }
        }
    }

    # compose.yml: nur der Block x-images (dort stehen alle Abbilder des Verbunds, die Dienste nennen nur Anker).
    $compose = Join-Path $Root 'provisioning/compose/compose.yml'
    if (Test-Path $compose) {
        $lines = [System.IO.File]::ReadAllLines($compose, $u8); $in = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^x-images:\s*$') { $in = $true; continue }
            if ($in -and $lines[$i] -match '^\S') { break }
            if ($in -and $lines[$i] -match '^\s+[\w-]+:\s*&\w+\s+("?)([^\s"#]+)\1') {
                & $add $Matches[2] "provisioning/compose/compose.yml:$($i + 1)"
            }
        }
    }

    # Dockerfiles: FROM ohne Stufen-Namen und scratch.
    foreach ($dir in @('provisioning', 'tests')) {
        $base = Join-Path $Root $dir
        if (-not (Test-Path $base)) { continue }
        $files = Get-ChildItem $base -Recurse -File | Where-Object {
            ($_.Name -eq 'Dockerfile' -or $_.Name -like '*.Dockerfile') -and $_.FullName -notmatch '[\\/]node_modules[\\/]' }
        foreach ($f in $files) {
            $lines = [System.IO.File]::ReadAllLines($f.FullName, $u8); $stages = @('scratch')
            $rel = Get-RepoRelPath $Root $f.FullName
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -notmatch '^\s*FROM\s+(?:--platform=\S+\s+)?(\S+)(?:\s+AS\s+(\S+))?') { continue }
                $ref = $Matches[1]; $stage = $Matches[2]
                if ($stages -notcontains $ref.ToLower()) { & $add $ref "${rel}:$($i + 1)" }
                if ($stage) { $stages += $stage.ToLower() }
            }
        }
    }

    # Skript-Konstanten.
    $scripts = Join-Path $Root 'scripts'
    if (Test-Path $scripts) {
        foreach ($f in (Get-ChildItem $scripts -Recurse -File -Filter '*.ps1')) {
            & $scan $f '^\s*\$[Ii]mage\s*=\s*''([^'']+)''\s*(?:#.*)?$' 1
        }
    }

    # Workflows: gepinnte Referenzen (docker run <ref>@sha256:...), Spiegel-Referenzen und images: des Spiegel-Schritts.
    $wf = Join-Path $Root '.github/workflows'
    if (Test-Path $wf) {
        foreach ($f in (Get-ChildItem $wf -File -Filter '*.yml')) {
            & $scan $f 'ghcr\.io/(?:\$\{\{[^}]*\}\}|[^/\s]+)/mirror/([^\s"''#]+)' 1
            & $scan $f '(?<![\w./:-])([a-z0-9][\w.-]*(?:/[\w.-]+)*:[\w.-]+@sha256:[0-9a-f]{64})' 1
            $lines = [System.IO.File]::ReadAllLines($f.FullName, $u8)
            $rel = Get-RepoRelPath $Root $f.FullName
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -notmatch '^\s+images:\s*([''"]?)([^''"#]+)\1\s*(?:#.*)?$') { continue }
                foreach ($ref in ($Matches[2] -split '\s+' | Where-Object { $_ })) { & $add $ref "${rel}:$($i + 1)" }
            }
        }
    }
    return @($found.Values)
}

# Tags im Spiegel. Gepinnte Abbilder: <tag>-pin-<12 Hex> (der Digest bleibt so immer getaggt) und <tag> selbst, solange kein
# ungepinntes Abbild denselben Namen:Tag fuehrt und nur ein Pin ihn will; ungepinnte: ihr Tag. Pull per Digest braucht keinen Tag,
# Pull per Tag (der Spiegel steht an Docker Hubs Stelle) den gleichnamigen.
function Get-CiMirrorTags {
    param([Parameter(Mandatory)]$Image, [Parameter(Mandatory)][object[]]$All)
    if (-not $Image.Digest) { return @($Image.Tag) }
    $base = if ($Image.Tag) { $Image.Tag } else { 'digest' }
    $tags = @("$base-pin-$($Image.Digest.Substring(7, 12))")
    if ($Image.Tag) {
        $same = @($All | Where-Object { $_.Name -eq $Image.Name -and $_.Tag -eq $Image.Tag })
        if (-not ($same | Where-Object { -not $_.Digest }) -and @($same | Where-Object { $_.Digest }).Count -eq 1) { $tags += $Image.Tag }
    }
    return $tags
}

# ghcr.io/<owner>/mirror; Docker verlangt Kleinbuchstaben.
function Get-CiMirrorPrefix {
    param([Parameter(Mandatory)][string]$Owner)
    return "ghcr.io/$($Owner.ToLowerInvariant())/mirror"
}
