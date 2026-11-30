#Requires -Version 5.1
# Fehl- und Gutfaelle von scripts/skill_ref_lint.ps1 in einem Wegwerf-Baum (-Root): ein Verweis auf einen Skill ohne
# Ordner (in CLAUDE.md, Regel, Skill oder Hook), ein abweichender Name im Skill-Kopf, ein Ordner ohne SKILL.md, eine
# unbenutzte Ausnahme und ein fehlerhafter Agenten-Kopf (Modell, Werkzeuge, Aufrufer) werden rot; Pfade, URLs und Schraegstrich-Aufzaehlungen bleiben gruen. Dazu der echte Baum.
# Kein Docker, kein Netz.
# Usage: .\scripts\dev\skill_ref_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
. (Join-Path $PSScriptRoot '..\lib\ps51_env.ps1')
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = Join-Path $PSScriptRoot '..\skill_ref_lint.ps1'
$fails = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')

$S = '.claude/skills/feature/SKILL.md'
$head = "---`nname: feature`ndescription: x`n---`n"
function Test-Case([string]$Name, [hashtable]$Files, [bool]$ExpectRed, [string]$ExpectText = '', [string]$Allow = 'clear') {
    if (-not $Files.ContainsKey($S)) { $Files[$S] = $head }
    if (-not $Files.ContainsKey('CLAUDE.md')) { $Files['CLAUDE.md'] = 'Ablauf `/feature`, danach /clear.' }
    Test-LintCase -Lint $lint -Name $Name -Files $Files -ExpectRed $ExpectRed -ExpectText $ExpectText -LintArgs @('-Allow', $Allow)
}

Test-Case 'bekannte Verweise sind gruen' @{} $false
Test-Case 'unbekannter Skill in CLAUDE.md' @{ 'CLAUDE.md' = 'Nutze `/fature` und /clear.' } $true 'CLAUDE.md:1: /fature'
Test-Case 'unbekannter Skill in einer Unterordner-CLAUDE.md' @{ 'pkg/CLAUDE.md' = '(Skill /weg)' } $true '/weg'
Test-Case 'unbekannter Skill in einer Regel' @{ '.claude/rules/a.md' = "x`nsiehe **/weg**." } $true '.claude/rules/a.md:2: /weg'
Test-Case 'unbekannter Skill in einem Skill' @{ $S = $head + '`/weg Aufgabe`' } $true '/weg'
foreach ($f in 'AGENTS.md', 'docs/reference/sessions.md', 'docs/reference/ui.md', '.claude/agents/a.md') {
    Test-Case "unbekannter Skill in $f" @{ $f = '`/weg`' } $true "${f}:1: /weg"   # lint-ignore: erfundene Dateien
}
Test-Case 'unbekannter Skill in einer Hook-Meldung' @{ '.claude/hooks/g.ps1' = '$r = ''siehe Skill /weg.''' } $true '/weg'
Test-Case 'Pfade, URLs und Aufzaehlungen sind gruen' @{
    '.claude/rules/a.md' = 'scripts/build `.claude/hooks` /etc/lifeagents https://example.com/seite $dir/x ./lauf und/oder "a"/auto <x>/ziel packages/*/build /opt/app.env **/*.md'   # lint-ignore: erfundene Pfade
} $false
Test-Case 'Name im Kopf weicht ab' @{ $S = "---`nname: features`n---`n" } $true "name 'features'"
Test-Case 'Kopf ohne Name' @{ $S = "---`ndescription: x`n---`nname: feature" } $true 'kein name'
Test-Case 'Skill-Ordner ohne SKILL.md' @{ '.claude/skills/leer/notiz.md' = 'x' } $true 'ohne SKILL.md'
Test-Case 'unbenutzte Ausnahme' @{} $true "Ausnahme 'doctor'" 'clear,doctor'
Test-Case 'Ausnahme, die es als Skill gibt' @{} $true "Ausnahme 'feature'" 'clear,feature'

# Agenten-Koepfe (.claude/agents/*.md). Der Aufrufer in CLAUDE.md haelt den Fall frei vom Waisen-Befund.
$A = '.claude/agents/pruefer.md'   # lint-ignore: erfundene Datei
$ruft = 'Ablauf `/feature`, danach /clear. Agent `pruefer`.'
function Test-Agent([string]$Name, [string]$Front, [bool]$ExpectRed, [string]$ExpectText = '', [string]$Caller = $ruft) {
    Test-Case $Name @{ $A = "---`n$Front`n---`nText"; 'CLAUDE.md' = $Caller } $ExpectRed $ExpectText
}
$ok = "name: pruefer`ndescription: x`nmodel: sonnet`ntools: Read, Grep, Glob"
Test-Agent 'Agent mit Modell und Lese-Werkzeugen ist gruen' $ok $false
Test-Agent 'Agent mit disallowedTools ist gruen' "name: pruefer`ndescription: x`nmodel: opus`ndisallowedTools: Edit, Write, NotebookEdit" $false
Test-Agent 'Agent ohne model' ($ok -replace "`nmodel: sonnet", '') $true 'kein model'
Test-Agent 'Agent mit model inherit' ($ok -replace 'model: sonnet', 'model: inherit') $true 'kein model'
Test-Agent 'Agent-Name weicht vom Dateinamen ab' ($ok -replace 'name: pruefer', 'name: other') $true "name 'other'"
Test-Agent 'Agent ohne description' ($ok -replace "`ndescription: x", '') $true 'description'
Test-Agent 'Agent mit zu langer description' ($ok -replace 'description: x', ('description: ' + ('a' * 301))) $true 'description'
Test-Agent 'Agent mit Schreib-Werkzeug' "$ok, Write" $true 'Schreib-Werkzeug'
Test-Agent 'Agent ohne Werkzeug-Grenze' ($ok -replace "`ntools: Read, Grep, Glob", '') $true 'Schreib-Werkzeug'
Test-Agent 'Agent mit unvollstaendiger Sperre' "name: pruefer`ndescription: x`nmodel: sonnet`ndisallowedTools: Edit, Write" $true 'Schreib-Werkzeug'
Test-Agent 'Agent mit memory (laege im oeffentlichen Repo)' "$ok`nmemory: project" $true 'memory'
Test-Agent 'Agent, den kein Skill und keine CLAUDE.md nennt' $ok $true 'kein Aufrufer' 'Ablauf `/feature`, danach /clear.'
Test-Case 'Agent ueber 10 KB' @{ $A = "---`n$ok`n---`n" + ('a' * 10300); 'CLAUDE.md' = $ruft } $true '10 KB'

Test-Agent 'Agent mit YAML-Liste in Klammern' ($ok -replace 'tools: Read, Grep, Glob', 'tools: [Read, Write]') $true 'Werkzeug-Liste'
Test-Agent 'Agent mit allen Werkzeugen per Stern' ($ok -replace 'tools: Read, Grep, Glob', 'tools: *') $true 'Werkzeug-Liste'
Test-Agent 'Agent mit mehrzeiliger description' ($ok -replace 'description: x', "description: >`n  lang") $true 'description'
Test-Case 'Agent im Unterordner wird geprueft' @{ '.claude/agents/sub/pruefer.md' = "---`nname: pruefer`ndescription: x`n---`n"; 'CLAUDE.md' = $ruft } $true 'agents/sub/pruefer.md: kein model'   # lint-ignore: erfundene Datei

$real = (& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $lint) -join "`n"
if ($LASTEXITCODE -eq 0) { Write-Host '  PASS echter Baum ist gruen' -ForegroundColor Green }
else { Write-Host "  FAIL echter Baum: $real" -ForegroundColor Red; $fails++ }

if ($fails -eq 0) { Write-Host 'skill_ref_lint_test: OK' -ForegroundColor Green }
else { Write-Host "skill_ref_lint_test: $fails Fehler" -ForegroundColor Red }
exit $fails
