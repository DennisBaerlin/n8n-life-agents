#Requires -Version 7.6
# gate: manual (wartet auf das Einhaengen in doc_lint)
# Test von scripts/lib/doc_lint_links.ps1 (Hilfe-Link-Ziele): je Fall ein Wegwerf-Baum mit Manifest, Katalog, Site-Quelle und
# gebauter Seite. Rot: Anker oder Seite fehlt, Basis-Adresse fehlt oder steht als Literal im Code. Gruen: Link trifft, auch mit
# Umlaut-Anker, und eine umbenannte Ueberschrift samt Link und neu gebauter Site.
# Aufruf: .\scripts\dev\doc_lint_links_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\doc_lint_links.ps1')
. (Join-Path $PSScriptRoot 'lib\doc_lint_fixture.ps1')

$base = 'https://alice.github.io/demo/docs'
$manifest = "{ `"config`": { `"general`": { `"docs_base_url`": { `"value`": `"$base`" } } } }"
$page = "<html><h2 id=`"funktionen-dazunehmen`">x</h2><h2 id=`"so-läuft-es`">y</h2></html>"
$good = @{
    'packages/core/manifest.json'      = $manifest
    'packages/core/locales/de.json'    = '{ "core.a": "Steht hier: {docs_url}/installation.html#funktionen-dazunehmen." }'
    'docs/site/content/docs/installation.md' = "[Ablauf](#so-läuft-es), [Linux](linux.html), [App](start.html#so-l%C3%A4uft-es)`n"
    'docs/site/public/docs/installation.html' = $page
    'docs/site/public/docs/linux.html' = '<html></html>'
    'docs/site/public/docs/start.html' = $page   # lint-ignore: Fixture-Pfad
    'docs/site/public/index.html'      = '<html><div id="faq"></div></html>'
    'README.md'                        = "[Site](https://alice.github.io/demo/) und [FAQ](https://alice.github.io/demo/#faq)`n"
}
function Check([string]$Name, [int]$Want, [hashtable]$Change = @{}, [string]$Says = '') {
    $files = $good.Clone(); foreach ($k in $Change.Keys) { $files[$k] = $Change[$k] }
    Invoke-DocCase $Name $Want $files $Says { param($r) Get-DocLinkIssues $r }
}

Check 'alle Ziele treffen' 0
Check 'Anker im Katalog fehlt' 1 @{ 'packages/core/locales/de.json' = '{ "core.a": "{docs_url}/installation.html#weg-3" }' } '#weg-3'
Check 'Seite im Katalog fehlt' 1 @{ 'packages/core/locales/de.json' = '{ "core.a": "{docs_url}/gibtsnicht.html" }' } 'gibtsnicht.html'
Check 'koreanischer Text direkt nach dem Link' 0 @{ 'packages/core/locales/ko.json' = '{ "core.a": "{docs_url}/installation.html에" }' }
Check 'Site-Link auf fehlenden Anker' 1 @{ 'docs/site/content/docs/installation.md' = "[x](linux.html#nichts)`n" } '#nichts'
Check 'README-Link auf fehlende Seite' 1 @{ 'README.md' = "<https://alice.github.io/demo/docs/weg.html>`n" } 'weg.html'
Check 'Shell-Vorlage mit %s zeigt ins Leere' 2 @{ 'provisioning/lib/a.sh' = "printf 'https://%s.github.io/%s/docs/hilfe.html' a b`n" } 'hilfe.html'
Check 'Adress-Literal im Code' 1 @{ 'provisioning/lib/a.sh' = "URL=`"$base/linux.html`"`n" } 'general.docs_base_url'
Check 'Basis-Adresse fehlt im Manifest' 1 @{ 'packages/core/manifest.json' = '{ "config": {} }' } 'docs_base_url fehlt'
Check 'Ueberschrift umbenannt, Link und Site im selben Stand' 0 @{
    'packages/core/locales/de.json'           = '{ "core.a": "{docs_url}/installation.html#dazunehmen" }'
    'docs/site/content/docs/installation.md'  = "## Dazunehmen {#dazunehmen}`n"
    'docs/site/public/docs/installation.html' = '<h2 id="dazunehmen">x</h2>' }
Check 'Ueberschrift umbenannt, Link vergessen' 1 @{ 'docs/site/public/docs/installation.html' = '<h2 id="dazunehmen">x</h2><h2 id="so-läuft-es">y</h2>' } 'funktionen-dazunehmen'

Exit-DocCases
