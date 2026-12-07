#Requires -Version 7.6
# Gemeinsamer Datei-Zugriff der doc_lint-Bibliotheken (doc_lint_links/_gotcha/_facts). Dot-sourcen.
# Get-DocTree <Root>   -> repo-relative Pfade ('/'). In einem Repo nur, was git kennt (auch frisch gestagt); ein
#                         Wegwerf-Baum ohne .git wird ganz gelesen. Liefert git nichts, wirft die Funktion (nie "leer = gruen").
# Get-DocCorpus <Root> -> der Doku-Korpus: CLAUDE.md-Dateien, Regeln, Skills, Agenten, docs/*.md ohne erzeugte Kataloge,
#                         docs/reference, Site-Quellen, README/CONTRIBUTING/AGENTS/SECURITY.
# Read-DocText / Read-DocLines <Root> <rel> -> UTF-8.

$script:DocU8 = New-Object System.Text.UTF8Encoding($false)
$script:DocTreeCache = @{}

function Get-DocTree([string]$Root) {
    $Root = (Resolve-Path $Root).Path.TrimEnd('\', '/')
    if ($script:DocTreeCache.ContainsKey($Root)) { return $script:DocTreeCache[$Root] }
    if (Test-Path (Join-Path $Root '.git')) {
        $files = @(git -C $Root -c core.quotepath=false ls-files)
        if ($LASTEXITCODE -ne 0 -or $files.Count -eq 0) { throw "doc_lint: git ls-files liefert nichts fuer $Root." }
        $files = @($files | Where-Object { [System.IO.File]::Exists([System.IO.Path]::Combine($Root, $_)) })
    } else {
        $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force |
            ForEach-Object { $_.FullName.Substring($Root.Length + 1).Replace('\', '/') })
    }
    $script:DocTreeCache[$Root] = $files
    return $files
}

function Read-DocText([string]$Root, [string]$Rel) { [System.IO.File]::ReadAllText((Join-Path $Root $Rel), $script:DocU8) }
function Read-DocLines([string]$Root, [string]$Rel) { [System.IO.File]::ReadAllLines((Join-Path $Root $Rel), $script:DocU8) }

$script:DocCorpusRx = '^(?:(?:(?!\.claude/|\.local/)[^/]+/)*CLAUDE\.md|\.claude/(?:rules|agents)/.+\.md|\.claude/skills/[^/]+/SKILL\.md|' +
    'docs/(?!fn_catalog\.md$|config_catalog\.md$)[^/]+\.md|docs/reference/[^/]+\.md|docs/site/content/.+\.md|' +
    '(?:README|CONTRIBUTING|AGENTS|SECURITY)\.md)$'

function Get-DocCorpus([string]$Root) {
    $c = @(Get-DocTree $Root | Where-Object { $_ -cmatch $script:DocCorpusRx -and $_ -notmatch '(^|/)node_modules/' })
    if ($c.Count -eq 0) { throw "doc_lint: Doku-Korpus ist leer ($Root)." }
    return $c
}
