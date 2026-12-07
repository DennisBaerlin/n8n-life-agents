#Requires -Version 7.6
# gate: manual (wartet auf das Einhaengen in doc_lint)
# Test von scripts/lib/doc_lint_gotcha.ps1 (Quelle und Version je Gotcha): je Fall ein Wegwerf-Baum mit Ortsliste, Pins und
# einer Regel-Datei. Rot: Punkt ohne Marker, falsche oder fehlende Version, Version ohne Pin, unbekannte Software, tote Quelle,
# fehlender Abschnitt, Pin erhoeht ohne Marker. Gruen: Marker vollstaendig, auch nach Pin-Bump mit nachgezogenen Markern.
# n8n, PostgreSQL und Node.js: die Versions-Gleichheit prueft doc_lint 11b (version_pins.ps1), hier am n8n-Pin mitgetestet.
# Aufruf: .\scripts\dev\doc_lint_gotcha_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\doc_lint_gotcha.ps1')
. (Join-Path $PSScriptRoot '..\lib\version_pins.ps1')
. (Join-Path $PSScriptRoot 'lib\doc_lint_fixture.ps1')

$places = '{ "unpinned": ["Telegram", "git"], "places": [ { "file": "packages/CLAUDE.md", "section": "Build-Gotchas" }, ' +
          '{ "file": ".claude/rules/powershell.md", "lead": "Fallen unter pwsh" } ] }'
$pins = "`$pins = @{`n    hugo          = '0.168.0'`n    pwsh_install  = '7.6.10'`n}`n"
$gotchas = "# P`n`n### Build-Gotchas`n`nEinleitung ohne Marker.`n`n" +
    "- Erster Punkt ueber n8n. [n8n 2.45.7 · https://github.com/n8n-io/n8n/issues/1]`n" +
    "- Zweiter Punkt,`n  umbrochen ueber Telegram und Hugo. [Telegram · https://core.telegram.org/bots/api] [Hugo 0.168.0 · https://gohugo.io/].`n" +
    "`n## Danach`n`n- kein Gotcha`n"
$ps = "- **Fallen unter pwsh** (x): Text. [pwsh 7.6.10 · scripts/dev/traps_test.ps1 (3)]`n- **Anderes** ohne Marker`n"
$good = @{
    'scripts/build/gotcha_sources.json' = $places   # lint-ignore: Fixture-Pfad
    'scripts/lib/devenv.ps1'            = $pins
    'packages/CLAUDE.md'                = $gotchas
    '.claude/rules/powershell.md'       = $ps
    'scripts/dev/traps_test.ps1'        = "x`n"   # lint-ignore: Fixture-Pfad
    'provisioning/provision.sh'         = "PG_VERSION=`"`${PG_VERSION:-17}`"`nN8N_VERSION=`"`${N8N_VERSION:-2.45.7}`"`nNODE_MAJOR=`"`${NODE_MAJOR:-24}`"`n"
}
function Check([string]$Name, [int]$Want, [hashtable]$Change = @{}, [string]$Says = '', [scriptblock]$With = { param($r) Get-DocGotchaIssues $r }) {
    $files = $good.Clone(); foreach ($k in $Change.Keys) { $files[$k] = $Change[$k] }
    Invoke-DocCase $Name $Want $files $Says $With
}
function Point([string]$Line) { @{ 'packages/CLAUDE.md' = "### Build-Gotchas`n`n- $Line`n" } }

Check 'alle Punkte mit Marker' 0
Check 'Punkt ohne Marker' 1 (Point 'Falle ohne Beleg.') 'endet nicht mit'
Check 'Marker mitten im Punkt' 1 (Point 'Falle [Telegram · https://x.org/a] und mehr Text.') 'endet nicht mit'
Check 'pwsh: alte Version' 1 (Point 'Falle. [pwsh 7.4.1 · https://x.org/a]') "!= Pin '7.6.10'"
Check 'Pin-Software ohne Version' 1 (Point 'Falle. [n8n · https://x.org/a]') 'braucht die Version'
Check 'PostgreSQL mit Unterversion entgeht 11b' 1 (Point 'Falle. [PostgreSQL 17.2 · https://x.org/a]') 'braucht die Version'
Check 'Software ohne Pin traegt Version' 1 (Point 'Falle. [git 2.1 · https://x.org/a]') 'ohne Pin'
Check 'Schreibweise ausserhalb der Liste' 1 (Point 'Falle. [Postgres 17 · https://x.org/a]') 'unbekannte Software'
Check 'Quelle ist kein Link und keine Datei' 1 (Point 'Falle. [git · scripts/dev/weg_test.ps1]') 'gibt es nicht'
Check 'Abschnitt der Ortsliste fehlt' 1 @{ 'packages/CLAUDE.md' = "# P`n" } 'Build-Gotchas'
Check 'Fett-Lead der Ortsliste fehlt' 1 @{ '.claude/rules/powershell.md' = "- **Neu** x`n" } 'Fallen unter pwsh'
Check 'pwsh-Pin erhoeht, Marker nicht' 1 @{ 'scripts/lib/devenv.ps1' = ($pins -replace '7\.6\.10', '7.6.11') } "!= Pin '7.6.11'"
Check 'pwsh-Pin erhoeht, Marker nachgezogen' 0 @{ 'scripts/lib/devenv.ps1' = ($pins -replace '7\.6\.10', '7.6.11'); '.claude/rules/powershell.md' = ($ps -replace '7\.6\.10', '7.6.11') }
$bump = @{ 'provisioning/provision.sh' = ($good['provisioning/provision.sh'] -replace '2\.45\.7', '2.46.0') }
Check 'n8n-Pin erhoeht, Marker nicht (11b)' 1 $bump "'2.45.7' != Pin '2.46.0'" { param($r) Get-VersionPinIssues $r }
Check 'n8n-Pin erhoeht, Marker nachgezogen (11b)' 0 ($bump + @{ 'packages/CLAUDE.md' = ($gotchas -replace '2\.45\.7', '2.46.0') }) -With { param($r) @(Get-VersionPinIssues $r) + @(Get-DocGotchaIssues $r) }

Exit-DocCases
