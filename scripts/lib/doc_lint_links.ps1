#Requires -Version 7.6
# Hilfe-Link-Ziele: jeder Link auf die Doku-Site trifft eine gebaute Seite und ihren Anker. Dot-sourcen.
# Get-DocLinkIssues <Root> -> Meldungen (leer = alles trifft). Test: scripts/dev/doc_lint_links_test.ps1.
# Quellen: {docs_url}/... in packages/*/locales, relative Links in docs/site/content, volle Adressen in README/CONTRIBUTING/
# AGENTS sowie in Shell-, JS- und Rust-Texten unter provisioning/ und packages/.
# Ziel und Anker kommen aus dem gebauten Ergebnis docs/site/public (kein Nachbau der Hugo-Slug-Regel; dass public/ zur
# Quelle passt, prueft build_site.ps1 -Verify).
# Die Basis-Adresse steht nur in packages/core/manifest.json (general.docs_base_url); ein Literal im Code ist ein Fund.
. (Join-Path $PSScriptRoot 'doc_lint_common.ps1')

# Pfad und Anker: ASCII plus lateinische Umlaute; \w naehme koreanische Folgezeichen mit.
$script:LinkChars = 'A-Za-z0-9À-ɏ_\-./%#'

function Get-HtmlIds([string]$Root, [string]$Rel, [hashtable]$Cache) {
    if (-not $Cache.ContainsKey($Rel)) {
        $ids = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($m in [regex]::Matches((Read-DocText $Root $Rel), '\s(?:id|name)=(?:"([^"]*)"|([^\s>"]+))')) {
            [void]$ids.Add([System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value + $m.Groups[2].Value))
        }
        $Cache[$Rel] = $ids
    }
    return , $Cache[$Rel]
}

# Ziel (relativ zu docs/site/public, mit optionalem #Anker) -> Meldung oder nichts.
function Test-SiteTarget([string]$Root, [string]$Target, [string]$Where, [hashtable]$Cache) {
    $parts = $Target.TrimEnd('.').Split('#', 2)
    $path = [uri]::UnescapeDataString($parts[0]).TrimStart('/')
    if ($path -eq '' -or $path.EndsWith('/')) { $path += 'index.html' }
    $rel = "docs/site/public/$path"   # lint-ignore: Ziel entsteht erst zur Laufzeit
    if (-not (Test-Path -LiteralPath (Join-Path $Root $rel) -PathType Leaf)) {
        return "${Where}: Link-Ziel '$Target' -- die Seite $rel gibt es nicht. Link anpassen oder Site neu bauen (build_site.ps1)."
    }
    if ($parts.Count -eq 2 -and $parts[1]) {
        $anchor = [uri]::UnescapeDataString($parts[1])
        if (-not (Get-HtmlIds $Root $rel $Cache).Contains($anchor)) {
            return "${Where}: Link-Ziel '$Target' -- $rel hat keinen Anker '#$anchor'. Link oder Ueberschrift ({#...}) angleichen und Site neu bauen."
        }
    }
}

function Get-DocLinkIssues([string]$Root) {
    $Root = (Resolve-Path $Root).Path.TrimEnd('\', '/')
    $issues = New-Object System.Collections.Generic.List[string]
    $cache = @{}
    $tree = Get-DocTree $Root

    $manifest = 'packages/core/manifest.json'
    $base = ''
    if (Test-Path (Join-Path $Root $manifest)) {
        $base = [string](Read-DocText $Root $manifest | ConvertFrom-Json).config.general.docs_base_url.value
    }
    if ($base -notmatch '^https://.+/docs$') {
        $issues.Add("${manifest}: general.docs_base_url fehlt oder endet nicht auf /docs -- die eine Adresse der Doku-Seiten dort eintragen.")
        $base = ''
    }
    $siteRoot = if ($base) { $base.Substring(0, $base.Length - 'docs'.Length) } else { '' }

    $chars = $script:LinkChars
    $found = 0
    foreach ($rel in $tree) {
        $isCatalog = $rel -match '^packages/[^/]+/locales/[^/]+\.json$'
        $isContent = $rel -match '^docs/site/content/.+\.md$'
        $isProse = $rel -match '^(README|CONTRIBUTING|AGENTS)\.md$' -or $isContent
        $isCode = $rel -match '^(provisioning|packages)/.+\.(sh|tpl|js|mjs|rs|html|ps1|json|sql)$' -and
                  $rel -notmatch '/(vendor|node_modules|workflows|gen)/|^packages/core/manifest\.json$'
        if (-not ($isCatalog -or $isProse -or $isCode)) { continue }
        $no = 0
        foreach ($line in (Read-DocLines $Root $rel)) {
            $no++
            $where = "${rel}:$no"
            if ($isCatalog) {
                foreach ($m in [regex]::Matches($line, "\{docs_url\}(/[$chars]*)?")) {
                    $found++
                    $t = Test-SiteTarget $Root ('docs/' + $m.Groups[1].Value.TrimStart('/')) $where $cache
                    if ($t) { $issues.Add($t) }
                }
            }
            if ($isProse -or $isCode) {
                # Volle Adresse: die konfigurierte Basis oder die Shell-Vorlage https://%s.github.io/%s/.
                $rx = 'https://%s\.github\.io/%s/'
                if ($siteRoot) { $rx = "(?:$([regex]::Escape($siteRoot))|$rx)" }
                foreach ($m in [regex]::Matches($line, "$rx([$chars]*)")) {
                    $found++
                    $t = Test-SiteTarget $Root $m.Groups[1].Value $where $cache
                    if ($t) { $issues.Add($t) }
                    if ($isCode -and $m.Groups[1].Value.StartsWith('docs/')) {
                        $issues.Add("${where}: Adresse der Doku-Seiten als Literal -- aus general.docs_base_url beziehen.")
                    }
                }
            }
            if ($isContent) {
                # Relative Links gelten ab dem Ordner der gebauten Seite.
                $dir = $rel.Substring('docs/site/content/'.Length) -replace '[^/]*$', ''
                $page = ($rel.Substring('docs/site/content/'.Length) -replace '_index\.md$', 'index.md') -replace '\.md$', '.html'
                foreach ($m in [regex]::Matches($line, '\]\(\s*<?([^)\s>]+)')) {
                    $href = $m.Groups[1].Value
                    if ($href -match '^[a-z]+:|^//|\{\{') { continue }
                    $found++
                    if ($href.StartsWith('#')) { $target = "$page$href" }
                    elseif ($href.StartsWith('/')) { $target = $href.TrimStart('/') }
                    else {
                        $p = $href.Split('#', 2)
                        $abs = [uri]::new([uri]"http://x/$dir", $p[0]).AbsolutePath.TrimStart('/')
                        $target = if ($p.Count -eq 2) { "$([uri]::UnescapeDataString($abs))#$($p[1])" } else { [uri]::UnescapeDataString($abs) }
                    }
                    if ($target -notmatch '(\.html|/)(#|$)' -and $target -notmatch '^(#|$)') { continue }   # Bilder, Dateien
                    $t = Test-SiteTarget $Root $target $where $cache
                    if ($t) { $issues.Add($t) }
                }
            }
        }
    }
    if ($found -eq 0) { $issues.Add('doc_lint Links: kein einziges Link-Ziel gefunden -- Extraktion tot.') }
    return $issues
}
