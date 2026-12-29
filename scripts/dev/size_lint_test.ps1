#Requires -Version 7.6
# Fehl- und Gutfaelle von scripts/size_lint.ps1 in einem Wegwerf-Baum (-Root): Datei ueber einer Grenze ohne Decke, gewachsene Datei,
# Decke ohne Anlass oder zu weit ueber dem Wert, Agent ohne Eintrag, Agent mit einem Werkzeug mehr, zu lange Sticky-Note muessen rot
# werden; die passenden Gegenstuecke gruen. Regeltext mit der echten Regel rule-text: gewachsene oder neue Regel-Datei rot mit Rat.
# Hoechstzahl der Dateien je Bereich: eine Datei mehr, eine weniger ohne -Update, fehlendes Feld und unbekannter Ordner sind rot.
# Dazu -Update nach dem Zusammenfuehren von Zweigen. Kein Docker; git nur fuer
# `git merge-file` auf losen Dateien (kein Repo).
# Usage: .\scripts\dev\size_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = Join-Path $PSScriptRoot '..\size_lint.ps1'
$fails = 0

. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
function Test-Case([string]$Name, [hashtable]$Files, [bool]$ExpectRed, [string]$ExpectText) { Test-LintCase -Lint $lint -Name $Name -Files $Files -ExpectRed $ExpectRed -ExpectText $ExpectText }

# Pfade zusammengesetzt: doc_lint liest ausgeschriebene Repo-Pfade als Verweise auf echte Dateien.
$B = 'scripts/build/size_budget.json'
$P = 'packages'
$Def = "$P/x/build/a.ps1"
$Rule = '{ "id": "defs", "include": "^packages/[^/]+/build/.*\\.ps1$", "exclude": "/gen_", "lines": 3, "bytes": 100, "line_chars": 20 }'
function New-Budget([string]$Files = '', [string]$Agents = '', [string]$Rules = $Rule, [string]$Stickies = '') {
    return '{ "headroom_pct": 10, "sticky_chars": 10, "rules": [' + $Rules + '], "files": [' + $Files + '], "agents": [' + $Agents + '], "stickies": [' + $Stickies + '] }'
}
# Ein Workflow ohne Agent mit einer Sticky-Note 'Doc' des angegebenen Textes.
function New-StickyWorkflow([string]$Text) {
    return '{ "name": "core.x", "nodes": [{ "name": "Doc", "type": "n8n-nodes-base.stickyNote", "parameters": { "content": "' + $Text + '" } }], "connections": {} }'
}
# Ein Workflow mit einem Agent-Knoten 'A' und je Eintrag in $Tools einem Werkzeug-Knoten (Name = Beschreibung) an dessen ai_tool-Eingang.
function New-Workflow([string[]]$Tools, [string]$AgentType = '@n8n/n8n-nodes-langchain.agent') {
    $nodes = @('{ "name": "A", "type": "' + $AgentType + '", "parameters": {} }')
    $conns = @()
    foreach ($t in $Tools) {
        $nodes += '{ "name": "' + $t + '", "type": "@n8n/n8n-nodes-langchain.toolWorkflow", "parameters": { "description": "' + $t + '" } }'
        $conns += '"' + $t + '": { "ai_tool": [[{ "node": "A", "type": "ai_tool", "index": 0 }]] }'
    }
    return '{ "name": "agent.x", "nodes": [' + ($nodes -join ', ') + '], "connections": { ' + ($conns -join ', ') + ' } }'
}
$Wf = "$P/x/workflows/id1-agent.x.json"
$Three = "a`nb`nc`n"
$Five  = "a`nb`nc`nd`ne`n"

Write-Host 'size_lint_test'
Test-Case 'Regeldatei fehlt ist rot' @{ $Def = $Three } $true 'size_budget.json fehlt'
Test-Case 'Datei an der Grenze ist gruen' @{ $B = (New-Budget); $Def = $Three } $false ''
Test-Case 'Datei ueber der Grenze ohne Decke ist rot' @{ $B = (New-Budget); $Def = $Five } $true 'lines = 5 ueber der Grenze 3'
Test-Case 'Datei ueber der Grenze mit Decke ist gruen' @{ $B = (New-Budget ('{ "path": "' + $Def + '", "lines": 5 }')); $Def = $Five } $false ''
Test-Case 'gewachsene Datei ist rot' @{ $B = (New-Budget ('{ "path": "' + $Def + '", "lines": 4 }')); $Def = $Five } $true 'ueber der Decke 4'
Test-Case 'Decke fuer eine Datei unter der Grenze ist rot' @{ $B = (New-Budget ('{ "path": "' + $Def + '", "lines": 5 }')); $Def = $Three } $true 'unter der Grenze'
Test-Case 'Decke weit ueber dem Wert ist rot' @{ $B = (New-Budget ('{ "path": "' + $Def + '", "lines": 9 }')); $Def = $Five } $true 'senken'
Test-Case 'Decke fuer eine fehlende Datei ist rot' @{ $B = (New-Budget ('{ "path": "' + "$P/x/build/weg.ps1" + '", "lines": 5 }')); $Def = $Three } $true 'gibt es nicht'
Test-Case 'doppelter Eintrag ist rot' @{ $B = (New-Budget ('{ "path": "' + $Def + '", "lines": 5 }, { "path": "' + $Def + '", "lines": 5 }')); $Def = $Five } $true 'doppelt'
Test-Case 'Eintrag ohne Decke ist rot' @{ $B = (New-Budget ('{ "path": "' + $Def + '" }')); $Def = $Three } $true 'nennt keine Decke'
Test-Case 'Regel ohne Grenze ist rot' @{ $B = (New-Budget '' '' '{ "id": "leer", "include": "^x" }'); $Def = $Three } $true 'braucht id'
Test-Case 'zu lange Zeile ist rot' @{ $B = (New-Budget); $Def = ('x' * 21) + "`n" } $true 'line_chars = 21'
Test-Case 'zu viele Bytes sind rot (Umlaut zaehlt zwei)' @{ $B = (New-Budget); $Def = ((([string][char]0xE4) * 17 + "`n") * 3) } $true 'bytes = 105'
Test-Case 'CRLF zaehlt wie LF' @{ $B = (New-Budget); $Def = "a`r`nb`r`nc`r`n" } $false ''
Test-Case 'Datei ausserhalb der Regeln zaehlt nicht' @{ $B = (New-Budget); "$P/x/other/a.ps1" = $Five } $false ''
Test-Case 'exclude nimmt die Datei aus' @{ $B = (New-Budget); "$P/x/build/gen_a.ps1" = $Five } $false ''

$entry = '{ "agent": "agent.x / A", "tools": 2, "description_chars": 6, "longest_description": 4 }'
Test-Case 'Agent ohne Eintrag ist rot' @{ $B = (New-Budget); $Wf = (New-Workflow 't1', 'tool') } $true 'hat keinen Eintrag'
Test-Case 'Agent mit passendem Eintrag ist gruen' @{ $B = (New-Budget '' $entry); $Wf = (New-Workflow 't1', 'tool') } $false ''
Test-Case 'ein Werkzeug mehr ist rot' @{ $B = (New-Budget '' $entry); $Wf = (New-Workflow 't1', 'tool', 't') } $true 'tools = 3 ueber der Decke 2'
Test-Case 'ein Werkzeug weniger verlangt die niedrigere Decke' @{ $B = (New-Budget '' '{ "agent": "agent.x / A", "tools": 2, "description_chars": 4, "longest_description": 4 }'); $Wf = (New-Workflow 'tool') } $true 'auf hoechstens 1 senken'
Test-Case 'laengere Beschreibung ist rot' @{ $B = (New-Budget '' $entry); $Wf = (New-Workflow 't1', 'tool-lang') } $true 'longest_description = 9 ueber der Decke 4'
Test-Case 'Eintrag fuer einen Agenten, den es nicht gibt, ist rot' @{ $B = (New-Budget '' $entry); $Def = $Three } $true 'gibt es in den gebauten Workflows nicht'
# Ein Agent im Dienst kern (Manifest runtime) hat keinen Workflow; seine Decke bleibt hier, gemessen wird sie in coverage.test.ts.
$inKern = @{ "$P/x/manifest.json" = '{ "runtime": "kern" }'; "$P/x/kern/agents/x.ts" = "export default 1;`n" }
Test-Case 'Decke eines Agenten im Dienst ist gruen' (@{ $B = (New-Budget '' $entry) } + $inKern) $false ''
Test-Case 'Decke eines Agenten, den auch der Dienst nicht hat, ist rot' (@{ $B = (New-Budget '' $entry.Replace('agent.x /', 'agent.weg /')) } + $inKern) $true "'agent.weg / A' gibt es"
# Der Verteiler hat im Dienst keine Agenten-Datei, er entsteht aus den Manifesten.
$router = '{ "agent": "agent.orchestrator.main_route / A", "tools": 2, "description_chars": 6, "longest_description": 4 }'
Test-Case 'Decke des Verteilers im Dienst ist gruen' @{ $B = (New-Budget '' $router); 'provisioning/kern/src/ingress/router.ts' = "export {};`n" } $false ''
Test-Case 'Decke des Verteilers ohne Verteiler ist rot' @{ $B = (New-Budget '' $router); $Def = $Three } $true "'agent.orchestrator.main_route / A' gibt es"
Test-Case 'Zwilling eines Pakets in n8n zaehlt nicht als Agent' @{ $B = (New-Budget '' $entry); "$P/x/manifest.json" = '{}'; "$P/x/kern/agents/x.ts" = "export default 1;`n" } $true "'agent.x / A' gibt es"
Test-Case 'ein Knoten anderen Typs ist kein Agent' @{ $B = (New-Budget); $Wf = (New-Workflow @('t1') '@n8n/n8n-nodes-langchain.agentTool') } $false ''

$note = '{ "sticky": "core.x / Doc", "chars": 12 }'
Test-Case 'kurze Sticky-Note ist gruen' @{ $B = (New-Budget); $Wf = (New-StickyWorkflow 'kurz') } $false ''
Test-Case 'lange Sticky-Note ohne Decke ist rot' @{ $B = (New-Budget); $Wf = (New-StickyWorkflow 'zwoelfzeichen') } $true '13 Zeichen ueber der Grenze 10'
Test-Case 'lange Sticky-Note mit Decke ist gruen' @{ $B = (New-Budget -Stickies $note); $Wf = (New-StickyWorkflow 'elf zeichen!') } $false ''
Test-Case 'gewachsene Sticky-Note ist rot' @{ $B = (New-Budget -Stickies $note); $Wf = (New-StickyWorkflow 'dreizehn text') } $true 'ueber der Decke 12'
Test-Case 'Decke fuer eine kurze Sticky-Note ist rot' @{ $B = (New-Budget -Stickies $note); $Wf = (New-StickyWorkflow 'kurz') } $true 'unter der Grenze 10'
Test-Case 'Decke fuer eine Sticky-Note, die es nicht gibt, ist rot' @{ $B = (New-Budget -Stickies $note); $Def = $Three } $true 'gibt es in den gebauten Workflows nicht'

# -Update senkt nur: eine zu niedrige Decke bleibt stehen und der Lauf ist rot, eine zu hohe sinkt auf den Wert, eine gueltige bleibt,
# ein Eintrag ohne Datei entfaellt, ein fehlender Agent kommt dazu (size_lint verlangt ihn), eine Datei ohne Decke nicht.
$twenty = (('x' + "`n") * 20)
$shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$root = New-TestTree @{
    $B = (New-Budget ('{ "path": "' + $Def + '", "lines": 4 }, { "path": "' + "$P/x/build/b.ps1" + '", "lines": 21 }, { "path": "' + "$P/x/build/c.ps1" + '", "lines": 30 }, { "path": "' + "$P/x/build/weg.ps1" + '", "lines": 9 }'))
    $Def = $Five; "$P/x/build/b.ps1" = $twenty; "$P/x/build/c.ps1" = $twenty; "$P/x/build/neu.ps1" = $Five; $Wf = (New-Workflow 't1', 'tool')
} 'lt'
try {
    $out = (& $shell -NoProfile -ExecutionPolicy Bypass -File $lint -Root $root -Update | Out-String)
    $upd = $LASTEXITCODE
    $txt = [System.IO.File]::ReadAllText((Join-Path $root $B))
    if ($upd -ne 0 -and $out -match 'a\.ps1' -and $out -match 'Owner' -and $txt -match 'a\.ps1", "lines": 4 ' -and $txt -match 'b\.ps1", "lines": 21 ' -and
        $txt -match 'c\.ps1", "lines": 20 ' -and $txt -notmatch 'weg\.ps1' -and $txt -notmatch 'neu\.ps1' -and $txt -match '"tools": 2, "description_chars": 6') {
        Write-Host '  PASS -Update senkt nur und bleibt bei einem Wert ueber der Decke rot' -ForegroundColor Green
    } else { Write-Host "  FAIL -Update senkt nur (Exit $upd): $out $txt" -ForegroundColor Red; $fails++ }
} finally { Remove-Item -Recurse -Force $root }

# Zusammenfuehren von Zweigen: Begruendungen bleiben, Nachbar-Eintraege kollidieren nicht, Konfliktmarken loest -Update auf.
$u8 = New-Object System.Text.UTF8Encoding($false)
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL ${Name}: $Detail" -ForegroundColor Red; $script:fails++ }
}
function Invoke-Lint([string]$Root, [switch]$Update) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $lint, '-Root', $Root)
    if ($Update) { $a += '-Update' }
    $out = (& $shell @a | Out-String)
    return @{ Code = $LASTEXITCODE; Out = $out }
}
$fa = "$P/x/build/a.ps1"; $fb = "$P/x/build/b.ps1"
function New-Row([string]$Path, [int]$Lines, [string]$Reason) { return '    { "path": "' + $Path + '", "lines": ' + $Lines + ', "_reason": "' + $Reason + '" }' }
$agentReason = '{ "agent": "agent.x / A", "tools": 2, "description_chars": 6, "longest_description": 4, "_reason": "Agent-Grund" }'
$noteReason = '{ "sticky": "core.x / Doc", "chars": 13, "_reason": "Notiz-Grund" }'

$root = New-TestTree @{
    $B = (New-Budget ((New-Row $fa 5 'Grund A') + ', ' + (New-Row $fb 20 'Grund B')) $agentReason -Stickies $noteReason)
    $fa = $Five; $fb = $twenty; $Wf = (New-Workflow 't1', 'tool'); "$P/x/workflows/id2-core.x.json" = (New-StickyWorkflow 'dreizehn text')
} 'lr'
try {
    $null = Invoke-Lint $root -Update
    $base = [System.IO.File]::ReadAllText((Join-Path $root $B), $u8)
    Check '-Update behaelt _reason (Dateien, Agenten, Sticky-Notes)' (($base -match 'Grund A') -and ($base -match 'Grund B') -and ($base -match 'Agent-Grund') -and ($base -match 'Notiz-Grund')) $base

    $va = Join-Path $root 'ours.json'; $vb = Join-Path $root 'base.json'; $vc = Join-Path $root 'theirs.json'
    [System.IO.File]::WriteAllText($vb, $base, $u8)
    $mine = $base -replace '("lines": )5(?![0-9])', '${1}6'
    $other = $base -replace '("lines": )20(?![0-9])', '${1}21'
    [System.IO.File]::WriteAllText($va, $mine, $u8)
    [System.IO.File]::WriteAllText($vc, $other, $u8)
    $merged = (& git merge-file -p $va $vb $vc | Out-String)
    Check 'Nachbar-Eintraege aus zwei Zweigen: Merge ohne Konflikt' (($LASTEXITCODE -eq 0) -and ($mine -cne $base) -and ($other -cne $base)) $merged
} finally { Remove-Item -Recurse -Force $root }

# Beide Zweige heben denselben Eintrag an, die Marken stehen in der Datei; der Eintrag davor ist der letzte seines Abschnitts.
function New-Conflicted([string[]]$Ours, [string[]]$Theirs) {
    return (@('{', '  "headroom_pct": 10,', '  "sticky_chars": 10,', '  "rules": [', ('    ' + $Rule), '  ],', '  "files": [',
        '<<<<<<< ours') + $Ours + @('||||||| base', (New-Row $fa 4 'Basis'), '=======') + $Theirs + @('>>>>>>> theirs', '  ],', '  "agents": [],', '  "stickies": []', '}')) -join "`n"
}
$root = New-TestTree @{ $B = (New-Conflicted @(New-Row $fa 6 'Grund eins') @(New-Row $fa 7 'Grund zwei')); $fa = $Five } 'lc'
try {
    $r = Invoke-Lint $root
    Check 'Konfliktmarken ohne -Update: rot mit Hinweis auf -Update' (($r.Code -ne 0) -and ($r.Out -match 'Konfliktmarken') -and ($r.Out -match '-Update')) $r.Out
    $null = Invoke-Lint $root -Update
    $txt = [System.IO.File]::ReadAllText((Join-Path $root $B), $u8)
    $r = Invoke-Lint $root
    Check '-Update loest den Konflikt: ein Eintrag, Decke = Messwert, beide Begruendungen' (($r.Code -eq 0) -and ([regex]::Matches($txt, 'a\.ps1').Count -eq 1) -and ($txt -match '"lines": 5,') -and ($txt -match 'Grund eins \+ Grund zwei') -and ($txt -notmatch '<<<<<<<|Basis')) $txt
} finally { Remove-Item -Recurse -Force $root }

# Beide Seiten unter dem gemeinsamen Stand: es gilt die niedrigere Decke, der Lauf bleibt rot (aufteilen oder verdichten).
$root = New-TestTree @{ $B = (New-Conflicted @(New-Row $fa 4 'eins') @(New-Row $fa 3 'zwei')); $fa = $Five } 'lh'
try {
    $r = Invoke-Lint $root -Update
    $txt = [System.IO.File]::ReadAllText((Join-Path $root $B), $u8)
    Check 'Konflikt, Wert ueber beiden Decken: niedrigere Decke bleibt, -Update rot' (($r.Code -ne 0) -and ($txt -match '"lines": 3,') -and ($txt -notmatch '<<<<<<<')) ($r.Out + $txt)
} finally { Remove-Item -Recurse -Force $root }

# Die Decke eines Agenten im Dienst laesst -Update samt Grund stehen: Messen kann sie nur coverage.test.ts.
$root = New-TestTree (@{ $B = (New-Budget '' $agentReason) } + $inKern) 'ld'
try {
    $r = Invoke-Lint $root -Update
    $txt = [System.IO.File]::ReadAllText((Join-Path $root $B), $u8)
    Check 'Agent im Dienst: -Update behaelt Decke und Grund' (($r.Code -eq 0) -and $txt.Contains($agentReason)) ($r.Out + $txt)
} finally { Remove-Item -Recurse -Force $root }

# Ein Agent mit einem Werkzeug mehr als seiner Decke: -Update hebt sie nicht an.
$root = New-TestTree @{ $B = (New-Budget '' $entry); $Wf = (New-Workflow 't1', 'tool', 't') } 'la'
try {
    $r = Invoke-Lint $root -Update
    $txt = [System.IO.File]::ReadAllText((Join-Path $root $B), $u8)
    Check 'Agent ueber der Decke: -Update hebt nicht an' (($r.Code -ne 0) -and ($txt -match '"tools": 2,')) ($r.Out + $txt)
} finally { Remove-Item -Recurse -Force $root }

$root = New-TestTree @{ $B = (New-Conflicted @(New-Row $fa 6 'Basis + Zusatz A') @(New-Row $fa 7 'Basis + Zusatz B')); $fa = $Five } 'lg'
try {
    $null = Invoke-Lint $root -Update
    $txt = [System.IO.File]::ReadAllText((Join-Path $root $B), $u8)
    Check 'gemeinsamer Teil zweier Begruendungen steht nur einmal' ($txt -match '"_reason": "Basis \+ Zusatz A \+ Zusatz B"') $txt
} finally { Remove-Item -Recurse -Force $root }

$root = New-TestTree @{ $B = (New-Budget); $Wf = "{`n<<<<<<< ours`n=======`n>>>>>>> theirs`n}`n" } 'lw'
try {
    $r = Invoke-Lint $root -Update
    Check 'Konfliktmarken in einem gebauten Workflow: Meldung nennt Datei und build.ps1' (($r.Code -ne 0) -and ($r.Out -match 'id1-agent\.x\.json') -and ($r.Out -match 'build\.ps1')) $r.Out
} finally { Remove-Item -Recurse -Force $root }

$ruleConflict = (New-Conflicted @('    { "id": "neu", "include": "^x", "lines": 1 }') @('    { "id": "neu", "include": "^x", "lines": 2 }'))
$root = New-TestTree @{ $B = $ruleConflict; $fa = $Five } 'lk'
try {
    $r = Invoke-Lint $root -Update
    Check 'Konflikt ausserhalb der Bestands-Eintraege: -Update bricht ab und laesst die Datei' (($r.Code -ne 0) -and ([System.IO.File]::ReadAllText((Join-Path $root $B), $u8) -match '<<<<<<<')) $r.Out
} finally { Remove-Item -Recurse -Force $root }

$root = New-TestTree @{ $B = (New-Budget); $fa = "<<<<<<< ours`n=======`n>>>>>>> theirs`n" } 'lm'
try {
    $r = Invoke-Lint $root -Update
    Check '-Update bricht ab, solange eine gemessene Datei Konfliktmarken hat' (($r.Code -ne 0) -and ($r.Out -match 'Konfliktmarken')) $r.Out
} finally { Remove-Item -Recurse -Force $root }

# Regeltext mit der echten Regel rule-text aus scripts/build/size_budget.json: jede Regel-Datei hat eine Decke in Bytes, die nur
# sinkt; eine neue braucht einen Eintrag (Grenze 1 Byte). Fehlt die Regel, trifft die Ersatz-Regel nichts und die roten Faelle fallen.
$realRules = @(([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\build\size_budget.json'), $u8) | ConvertFrom-Json).rules | Where-Object { $_.id -ceq 'rule-text' })
$RuleText = if ($realRules.Count -eq 1) { $realRules[0] | ConvertTo-Json -Compress } else { '{ "id": "rule-text-fehlt", "include": "^$", "bytes": 1 }' }
$C = '.claude'; $D = 'docs'
$Sk = "$C/skills/a/SKILL.md"
$Ten = ('x' * 9) + "`n"
$Advice = 'in derselben Datei kuerzen'
function New-TextBudget([string]$Files = '') { return New-Budget $Files '' $RuleText }
Test-Case 'Regel-Datei an ihrer Decke ist gruen' @{ $B = (New-TextBudget ('{ "path": "' + $Sk + '", "bytes": 10 }')); $Sk = $Ten } $false ''
Test-Case 'Regel-Datei ein Byte ueber der Decke ist rot, die Meldung nennt den Rat' @{ $B = (New-TextBudget ('{ "path": "' + $Sk + '", "bytes": 10 }')); $Sk = "x$Ten" } $true $Advice
Test-Case 'neue Regel-Datei ohne Eintrag ist rot, die Meldung nennt den Rat' @{ $B = (New-TextBudget); "$C/rules/neu.md" = $Ten } $true $Advice
foreach ($f in @('CLAUDE.md', "$P/x/CLAUDE.md", "$C/rules/a/b.md", "$C/skills/a/b/SKILL.md", "$C/agents/x.md")) {
    Test-Case "erfasst ohne Eintrag: $f" @{ $B = (New-TextBudget); $f = $Ten } $true "Regel 'rule-text'"
}
Test-Case 'Nachschlage-Text und weitere Dateien im Skill-Ordner zaehlen nicht' @{ $B = (New-TextBudget); "$D/reference/x.md" = $Ten; "$C/skills/a/extra.md" = $Ten } $false ''

# -Update bei Regeltext: nach Kuerzen um mehr als 10 % sinkt die Decke auf den Wert; eine gewachsene Datei behaelt ihre Decke und der
# Lauf ist rot; eine neue Regel-Datei bekommt keinen Eintrag.
$root = New-TestTree @{
    $B = (New-TextBudget ('{ "path": "' + $Sk + '", "bytes": 100 }, { "path": "' + "$C/rules/r.md" + '", "bytes": 10 }'))
    $Sk = $Ten; "$C/rules/r.md" = ($Ten * 2); "$C/agents/neu.md" = $Ten
} 'lt'
try {
    $r = Invoke-Lint $root -Update
    $txt = [System.IO.File]::ReadAllText((Join-Path $root $B), $u8)
    Check '-Update bei Regeltext: senkt nach Kuerzen, hebt nie an, legt keine Decke an' (($r.Code -ne 0) -and ($txt -match 'SKILL\.md", "bytes": 10 ') -and
        ($txt -match 'r\.md", "bytes": 10 ') -and ($txt -notmatch 'neu\.md') -and ($r.Out -match 'r\.md: bytes = 20 ueber der Decke 10') -and ($r.Out -match 'neu\.md')) ($r.Out + $txt)
} finally { Remove-Item -Recurse -Force $root }

# Hoechstzahl der Dateien je Bereich. Der Wegwerf-Baum hat size_budget.json (scripts), eine Datei unter config, eine CLAUDE.md und eine
# Datei unter packages, die nicht zaehlt.
function New-CountBudget([hashtable]$Change = @{}, [string]$Without = '') {
    $caps = [ordered]@{ scripts = 1; claude = 0; config = 1; github = 0; docs = 0; root = 1 }
    foreach ($k in $Change.Keys) { $caps[$k] = $Change[$k] }
    $fields = @($caps.Keys | Where-Object { $_ -ne $Without } | ForEach-Object { "`"max_files_$_`": $($caps[$_])" })
    return '{ "headroom_pct": 10, ' + ($fields -join ', ') + ', "rules": [' + $Rule + '], "files": [], "agents": [], "stickies": [] }'
}
$Cfg = 'config/a.json'
function New-CountTree([string]$Budget, [hashtable]$More = @{}) {
    $f = @{ $B = $Budget; $Cfg = '{}'; 'CLAUDE.md' = $Ten; "$P/x/other/a.txt" = 'x' }
    foreach ($k in $More.Keys) { $f[$k] = $More[$k] }
    return $f
}
Test-Case 'Hoechstzahl erreicht ist gruen; packages, docs/site und docs/releases zaehlen nicht' (New-CountTree (New-CountBudget) @{ "$D/site/a.md" = 'x'; "$D/releases/v1.md" = 'x' }) $false ''
Test-Case 'eine Datei mehr ist rot, die Meldung nennt den Weg' (New-CountTree (New-CountBudget) @{ 'config/b.json' = '{}' }) $true 'config: 2 Datei(en), Hoechstzahl 1 -- den Text oder Code in eine vorhandene Datei'
Test-Case 'eine Datei weniger verlangt die niedrigere Hoechstzahl' (New-CountTree (New-CountBudget @{ config = 2 })) $true 'max_files_config: 2, es sind nur noch 1'
Test-Case 'eine neue Datei neben der Wurzel ist rot' (New-CountTree (New-CountBudget) @{ 'NOTIZ.md' = 'x' }) $true 'root: 2 Datei(en)'
Test-Case 'eine neue Nachschlage-Datei ist rot' (New-CountTree (New-CountBudget) @{ "$D/reference/neu.md" = 'x' }) $true 'docs: 1 Datei(en)'
Test-Case 'fehlende Hoechstzahl ist rot' (New-CountTree (New-CountBudget @{} 'claude')) $true 'max_files_claude fehlt'
Test-Case 'neuer Ordner oberster Ebene ist rot' (New-CountTree (New-CountBudget) @{ 'notes/a.md' = 'x' }) $true "Ordner 'notes'"
$root = New-TestTree (New-CountTree (New-CountBudget @{ config = 3; root = 0 })) 'lt'
try {
    $r = Invoke-Lint $root -Update
    $txt = [System.IO.File]::ReadAllText((Join-Path $root $B), $u8)
    Check '-Update senkt die Hoechstzahl, hebt sie nie an' (($r.Code -ne 0) -and ($txt -match '"max_files_config": 1,') -and ($txt -match '"max_files_root": 0,') -and ($r.Out -match 'root: 1 Datei')) ($r.Out + $txt)
} finally { Remove-Item -Recurse -Force $root }

if ($fails -eq 0) { Write-Host 'size_lint_test: alle Faelle bestanden.' -ForegroundColor Green } else { Write-Host "size_lint_test: $fails Fehler." -ForegroundColor Red }
exit $fails
