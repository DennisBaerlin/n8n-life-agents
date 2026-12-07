#Requires -Version 7.6
# Gotcha-Marker: jeder Punkt an den Orten aus scripts/build/gotcha_sources.json endet mit
# [<Software> <Version> · <Quelle>], bei Software ohne Pin mit [<Software> · <Quelle>]. Dot-sourcen.
# Get-DocGotchaIssues <Root> -> Meldungen (leer = alles belegt). Test: scripts/dev/doc_lint_gotcha_test.ps1.
# Die Ortsliste erweitert den Pruefumfang, sie nimmt nichts aus; ein Eintrag ohne passenden Abschnitt ist rot.
#   { file, section } = alle Listenpunkte unter der Ueberschrift, die mit <section> beginnt, bis zur naechsten Ueberschrift
#   { file, lead }    = die Punkte, deren Fett-Lead mit <lead> beginnt
# Quelle = Link oder Repo-Pfad eines Nachstell-Tests, optional mit Fall-Nummer "(3)".
# Pins: pwsh und Hugo aus scripts/lib/devenv.ps1 (hier verglichen). n8n, PostgreSQL und Node.js vergleicht doc_lint 11b
# (version_pins.ps1); hier gilt nur die Schreibweise, die 11b erkennt.
. (Join-Path $PSScriptRoot 'doc_lint_common.ps1')

$script:GotchaMarker = '\[(?<sw>[A-Za-z][\w.+-]*(?: [A-Z][\w.+-]*)?)(?: (?<ver>\d+(?:\.\d+)*))? · (?<src>[^\]\[]+)\]'

# Listenpunkte einer Datei: { Line, Heading, Text } (Text = Punkt samt Folgezeilen, ohne HTML-Kommentare).
function Get-GotchaPoints([string[]]$Lines) {
    $heading = ''; $point = $null
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i]
        $isHead = $l -match '^#{1,6}\s+(.+)$'
        if ($isHead) { $next = $Matches[1] }
        if ($point -and ($isHead -or $l -match '^\S')) { $point; $point = $null }
        if ($isHead) { $heading = $next; continue }
        if ($l -match '^[-*] ') { $point = [pscustomobject]@{ Line = $i + 1; Heading = $heading; Text = $l.Substring(2) } }
        elseif ($point -and $l.Trim()) { $point.Text += ' ' + $l.Trim() }
    }
    if ($point) { $point }
}

function Get-DocGotchaIssues([string]$Root) {
    $Root = (Resolve-Path $Root).Path.TrimEnd('\', '/')
    $issues = New-Object System.Collections.Generic.List[string]
    $listRel = 'scripts/build/gotcha_sources.json'   # lint-ignore: Pfad im geprueften Baum
    $list = Read-DocText $Root $listRel | ConvertFrom-Json
    if (@($list.places).Count -eq 0) { $issues.Add("${listRel}: keine Orte -- Pruefumfang leer."); return $issues }

    $devenv = Read-DocText $Root 'scripts/lib/devenv.ps1'
    $pins = @{}
    foreach ($p in @(@('pwsh', 'pwsh_install'), @('Hugo', 'hugo'))) {
        $m = [regex]::Match($devenv, "(?m)^\s*$($p[1])\s*=\s*'([0-9][0-9.]*)'")
        if (-not $m.Success) { throw "scripts/lib/devenv.ps1: Pin $($p[1]) nicht lesbar -- Quelle umgeschrieben?" }
        $pins[$p[0]] = $m.Groups[1].Value
    }
    $by11b = @{ 'n8n' = '^\d+\.\d+\.\d+$'; 'PostgreSQL' = '^\d{2}$'; 'Node.js' = '^\d{2}$' }
    $unpinned = @($list.unpinned)
    $tail = "(?:$($script:GotchaMarker)\s*)+\.?\s*$"

    $seen = @{}
    foreach ($place in $list.places) {
        $rel = [string]$place.file
        $want = if ($place.lead) { "Fett-Lead '$($place.lead)'" } else { "Abschnitt '$($place.section)'" }
        $points = @()
        if (Test-Path -LiteralPath (Join-Path $Root $rel)) {
            $points = @(Get-GotchaPoints (Read-DocLines $Root $rel) | Where-Object {
                    if ($place.lead) { $_.Text.StartsWith("**$($place.lead)", [StringComparison]::Ordinal) }
                    else { $_.Heading.StartsWith([string]$place.section, [StringComparison]::Ordinal) }
                })
        }
        if ($points.Count -eq 0) { $issues.Add("${listRel}: $rel hat keinen Punkt zu $want -- Eintrag an die neue Stelle ziehen."); continue }

        foreach ($pt in $points) {
            $where = "${rel}:$($pt.Line)"
            if ($seen.ContainsKey($where)) { continue }
            $seen[$where] = $true
            $text = ($pt.Text -replace '<!--.*?-->', '').TrimEnd()
            $end = [regex]::Match($text, $tail)
            if (-not $end.Success) {
                $issues.Add("${where}: Punkt endet nicht mit [<Software> <Version> · <Quelle>] -- Quelle (Link oder Nachstell-Test) und Stand ergaenzen.")
                continue
            }
            foreach ($m in [regex]::Matches($end.Value, $script:GotchaMarker)) {
                $sw = $m.Groups['sw'].Value; $ver = $m.Groups['ver'].Value
                $src = $m.Groups['src'].Value.Trim() -replace '`', ''
                if ($by11b.ContainsKey($sw)) {
                    if ($ver -notmatch $by11b[$sw]) { $issues.Add("${where}: $sw braucht die Version in der Schreibweise des Pins (provisioning/provision.sh).") }
                } elseif ($pins.ContainsKey($sw)) {
                    if (-not $ver) { $issues.Add("${where}: $sw braucht die Version ($($pins[$sw])).") }
                    elseif ($ver -cne $pins[$sw]) { $issues.Add("${where}: $sw '$ver' != Pin '$($pins[$sw])' -- Punkt am neuen Stand pruefen, dann Marker nachziehen.") }
                } elseif ($unpinned -ccontains $sw) {
                    if ($ver) { $issues.Add("${where}: $sw ist Software ohne Pin -- Version aus dem Marker nehmen.") }
                } else {
                    $issues.Add("${where}: unbekannte Software '$sw' -- Schreibweise: n8n, PostgreSQL, Node.js, pwsh, Hugo oder eine aus 'unpinned' in $listRel.")
                }
                if ($src -notmatch '^https?://\S+$') {
                    $path = $src -replace '\s*\([\w ]+\)$', ''
                    if ($path -notmatch '/' -or -not (Test-Path -LiteralPath (Join-Path $Root $path) -PathType Leaf)) {
                        $issues.Add("${where}: Quelle '$src' ist kein Link, und die Datei gibt es nicht.")
                    }
                }
            }
        }
    }
    return $issues
}
