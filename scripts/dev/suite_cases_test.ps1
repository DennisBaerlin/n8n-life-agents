#Requires -Version 7.6
# Fehl- und Gutfaelle von Get-SuiteCases und Get-AgentCaseFile (scripts/build/lib/agent_cases.ps1) in einem Wegwerf-Baum: eine Suite
# liest ihre Teil-Datei x_cases_<teil>.json mit (Gegenprobe: ohne Teil fehlt der Fall), eine id in zwei Dateien wirft, eine fremde
# Suite mit gleichem Anfang (x_e2e_cases.json) zaehlt nicht dazu, Objekte ohne id fallen weg, Get-AgentCaseFile findet die
# Teil-Datei fuer die Lints, Datums-Platzhalter einer Teil-Datei werden aufgeloest, und jeder Treiber mit Fall-Datei laedt ueber
# Get-SuiteCases (Liste $drivers unten; wer Platzhalter aufloest, muss es weiter tun). Dazu die Szenario-Dateien der KI-Attrappe
# (scripts/lib/mock_scenarios.ps1): Teil-Dateien, Reihenfolge, Dubletten; und die Push-Empfehlung in einem Wegwerf-Repo. Kein Docker.
# Usage: .\scripts\dev\suite_cases_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\build\lib\agent_cases.ps1')
. (Join-Path $PSScriptRoot '..\lib\mock_scenarios.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:fails++ }
}

$root = Join-Path ([System.IO.Path]::GetTempPath()) ('suite_cases_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$dir = Join-Path $root 'tests\agent\x'
New-Item -ItemType Directory -Force $dir | Out-Null
function Put([string]$Name, [string]$Json) { [System.IO.File]::WriteAllText((Join-Path $dir $Name), $Json, $u8) }
$main = Join-Path $dir 'x_cases.json'
Write-Host 'suite_cases_test'
try {
    Put 'x_cases.json' '[{ "_comment": "kein Fall" }, { "id": "a1" }, { "id": "a2" }]'
    Put 'x_e2e_cases.json' '[{ "id": "e1" }]'
    $ids = @(Get-SuiteCases $main | ForEach-Object { $_.id })
    Check 'ohne Teil-Datei: nur die Haupt-Datei, ohne _comment, ohne fremde Suite' (($ids -join ',') -eq 'a1,a2') "got $($ids -join ',')"

    Put 'x_cases_loan.json' '[{ "id": "b1" }]'
    $ids = @(Get-SuiteCases $main | ForEach-Object { $_.id })
    Check 'Teil-Datei wird mitgelesen (Haupt-Datei zuerst)' (($ids -join ',') -eq 'a1,a2,b1') "got $($ids -join ',')"

    $rel = @(Get-AgentCaseFile $root | ForEach-Object { $_.Rel })
    # Pfad zusammengesetzt: doc_lint liest ausgeschriebene Repo-Pfade als Verweise auf echte Dateien.
    Check 'Get-AgentCaseFile findet die Teil-Datei' ($rel -contains (@('tests', 'agent', 'x', 'x_cases_loan.json') -join '/')) "got $($rel -join ',')"

    Put 'x_cases_dup.json' '[{ "id": "a2" }]'
    $msg = ''
    try { Get-SuiteCases $main | Out-Null } catch { $msg = $_.Exception.Message }
    Check 'doppelte id ueber zwei Dateien wirft' ($msg -like "*'a2' doppelt*") "got '$msg'"
    Remove-Item (Join-Path $dir 'x_cases_dup.json')

    # Datums-Platzhalter einer Teil-Datei loest derselbe Baustein auf wie in der Haupt-Datei (Treiber: Resolve-DatePlaceholderDeep)
    . (Join-Path $PSScriptRoot '..\lib\date_placeholder.ps1')
    Put 'x_cases_loan.json' '[{ "id": "b1", "task": "faellig {{date:+1m@1}}" }]'
    $b1 = @(Get-SuiteCases $main | Where-Object { $_.id -eq 'b1' } | ForEach-Object { Resolve-DatePlaceholderDeep -Obj $_ -Today ([datetime]'2026-11-15') })
    Check 'Platzhalter in der Teil-Datei aufgeloest' ($b1.Count -eq 1 -and $b1[0].task -eq 'faellig 2027-01-01') "got '$($b1.task)'"

    # Id-Liste: Reihenfolge der Fall-Datei, ein Komma-String zaehlt als Liste, unbekannte Ids werfen vor dem ersten Fall mit allen Namen
    $all = @(Get-SuiteCases $main)
    $sel = @(Select-SuiteCases -Cases $all -Id @('b1', 'a1') | ForEach-Object { $_.id })
    Check 'Id-Liste: Reihenfolge der Fall-Datei, nicht der Liste' (($sel -join ',') -eq 'a1,b1') "got $($sel -join ',')"
    $sel = @(Select-SuiteCases -Cases $all -Id 'a2,b1' | ForEach-Object { $_.id })
    Check 'Id-Liste: Komma-String wird geteilt' (($sel -join ',') -eq 'a2,b1') "got $($sel -join ',')"
    $sel = @(Select-SuiteCases -Cases $all -Id 'a1' | ForEach-Object { $_.id })
    Check 'Id-Liste: eine Id wie bisher' (($sel -join ',') -eq 'a1') "got $($sel -join ',')"
    $sel = @(Select-SuiteCases -Cases $all -Id @('a1', 'a1') | ForEach-Object { $_.id })
    Check 'Id-Liste: doppelte Id laeuft einmal' (($sel -join ',') -eq 'a1') "got $($sel -join ',')"
    $sel = @(Select-SuiteCases -Cases $all)
    Check 'ohne Id: alle Faelle' ($sel.Count -eq 3) "got $($sel.Count)"
    $msg = ''
    try { Select-SuiteCases -Cases $all -Id @('a1', 'zz9', 'yy8') | Out-Null } catch { $msg = $_.Exception.Message }
    Check 'unbekannte Ids werfen mit allen fehlenden Namen' ($msg -like '*zz9*' -and $msg -like '*yy8*' -and $msg -notlike '*a1*') "got '$msg'"

    # Szenarien der KI-Attrappe: scenarios.json und Teile scenarios_<teil>.json, dieselbe Reihenfolge wie tests/mock_llm/server.js
    $mockDir = Join-Path $root 'tests\mock_llm'
    New-Item -ItemType Directory -Force $mockDir | Out-Null
    function PutMock([string]$Name, [string]$Json) { [System.IO.File]::WriteAllText((Join-Path $mockDir $Name), $Json, $u8) }
    PutMock 'scenarios.json' '[{ "match": "Haupt" }]'
    PutMock 'scenarios_b.json' '[{ "match": "Teil b" }]'
    PutMock 'scenarios_a.json' '[{ "match": "Teil a" }]'
    PutMock 'scenariosfremd.json' '[{ "match": "fremd" }]'
    $mf = @(Get-MockScenarioFile $root)
    $got = @($mf | ForEach-Object { $_.Scenarios } | ForEach-Object { $_.match }) -join ','
    Check 'Attrappe: Haupt-Datei zuerst, Teile nach Namen, fremder Name zaehlt nicht' ($got -eq 'Haupt,Teil a,Teil b') "got $got"
    Check 'Attrappe: ohne Dublette kein Fund' (@(Get-MockScenarioDuplicate $mf).Count -eq 0)
    PutMock 'scenarios_dup.json' '[{ "match": "haupt" }]'
    $dup = @(Get-MockScenarioDuplicate @(Get-MockScenarioFile $root))
    Check 'Attrappe: match in zwei Dateien (gross/klein egal) ist ein Fund mit beiden Dateien' ($dup.Count -eq 1 -and $dup[0] -like '*scenarios.json*' -and $dup[0] -like '*scenarios_dup.json*') "got '$($dup -join ' | ')'"
} finally {
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
$ml = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\mock_lint.ps1'), $u8)
Check 'mock_lint liest die Szenarien ueber Get-MockScenarioFile und prueft Dubletten' ($ml.Contains('Get-MockScenarioFile') -and $ml.Contains('Get-MockScenarioDuplicate') -and $ml -notmatch "Read-Json 'tests.mock_llm")

# Die Treiber laden ihre Faelle ueber den Baustein (sonst fehlen Teil-Dateien dort still); n8n_test loest dazu die Platzhalter auf.
$u = New-Object System.Text.UTF8Encoding($false)
$drivers = @(@('n8n_test.ps1', $true), @('e2e_test.ps1', $true), @('multiturn_test.ps1', $true), @('conversation_test.ps1', $false))
foreach ($d in $drivers) {
    $txt = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\$($d[0])"), $u)
    Check "$($d[0]) laedt ueber Get-SuiteCases" ($txt.Contains('Get-SuiteCases'))
    if ($d[0] -in @('n8n_test.ps1', 'e2e_test.ps1')) { Check "$($d[0]) waehlt Faelle ueber Select-SuiteCases (-Id als Liste)" ($txt.Contains('Select-SuiteCases') -and $txt.Contains('[string[]]$Id')) }
    if ($d[1]) { Check "$($d[0]) loest Datums-Platzhalter auf" ($txt.Contains('Resolve-DatePlaceholderDeep')) }
}
# Teil-Datei -> Haupt-Datei ihrer Suite: die Push-Empfehlung ordnet eine geaenderte Teil-Datei derselben Suite zu wie die Haupt-Datei.
foreach ($pair in @(@('x_cases_loan.json', 'x_cases.json'), @('x_cases.json', 'x_cases.json'), @('x_e2e_cases.json', 'x_e2e_cases.json'),
        @('x_e2e_cases_adjust.json', 'x_e2e_cases.json'), @('real_ingress_cases_docs.json', 'real_ingress_cases.json'), @('judge_labels.json', 'judge_labels.json'))) {
    $got = Get-SuiteMainName $pair[0]
    Check "Haupt-Datei von $($pair[0]) ist $($pair[1])" ($got -eq $pair[1]) "got '$got'"
}
$adv = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\llm_suite_advice.ps1'), $u)
Check 'llm_suite_advice ordnet Teil-Dateien ueber Get-SuiteMainName zu' ($adv.Contains('Get-SuiteMainName') -and $adv.Contains('_cases(_[^/]+)?\.json$'))
# Was die Empfehlung zu geaenderten Fall-Dateien wirklich ausgibt, in einem Wegwerf-Repo; core vor und nach seinem Umzug in den Dienst.
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ('suite_advice_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    foreach ($f in 'scripts/llm_suite_advice.ps1', 'scripts/build/lib/agent_routing.ps1', 'scripts/build/lib/agent_cases.ps1') {
        Write-SandboxFile $f ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "../../$f"), $u))
    }
    Write-SandboxFile 'packages/finance/manifest.json' '{ "name": "finance", "runtime": "kern" }'
    foreach ($runtime in '', ', "runtime": "kern"') {
        Write-SandboxFile 'packages/core/manifest.json' "{ ""name"": ""core""$runtime }"
        Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'manifest')
        $files = 'core/cron_text_cases', 'finance/cron_text_cases', 'core/orch_cases_y', 'core/real_ingress_cases', 'cross/security_cases', 'finance/x_cases', 'finance/x_e2e_cases_y'
        foreach ($f in $files) { Write-SandboxFile ('tests/agent/' + $f + '.json') "[{ ""id"": ""a$($runtime.Length)"" }]" }
        Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'cases')
        $said = @(& (Join-Path $sandbox 'scripts/llm_suite_advice.ps1') 6>&1 | ForEach-Object { "$_" })
        $got = @($files | ForEach-Object { $f = $_; "$f=$(@($said | Where-Object { $_.Contains("tests/agent/$f.json") } | ForEach-Object { [regex]::Match($_, '^\s+- (.+?):').Groups[1].Value }) -join ' + ')" })
        $kern = 'provisioning/kern/test.ps1 -Only'
        $want = "core/cron_text_cases=$kern crons", "finance/cron_text_cases=$kern crons", "core/orch_cases_y=conversation_test.ps1 -Real -Id oc.. + $kern ingress_cases",
            "core/real_ingress_cases=$kern cases", "cross/security_cases=$kern cases", "finance/x_cases=$kern cases", "finance/x_e2e_cases_y=$kern e2e_runner"
        Check "llm_suite_advice nennt je Fall-Datei den Lauf, der sie liest (core $(if ($runtime) { 'im Dienst' } else { 'in n8n' }))" (($got -join "`n") -ceq ($want -join "`n")) "`n$($got -join "`n")"
    }
} finally {
    Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue
}
Write-Host ("suite_cases_test: {0} Fehler" -f $fails)
exit $fails
