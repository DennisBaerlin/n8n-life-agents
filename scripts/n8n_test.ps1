#Requires -Version 7.6
# Agent Routing Tests (Verhalten/Routing). Feuert tests\agent\finance\finance_cases.json gegen den Finance-Agenten. Hybrid:
#   (1) deterministisch -> wurde das erwartete tool_* aufgerufen? (expected_tool [+ expected_tool_args])
#   (2) optional Verhaltens-Rubric (expected_behavior) -> Judge-Bundle fuer einen AI-Judge.
#
# Trigger: POST an den Agent-Harness (agent.finance.test_harness, Header-Auth) -> Execute Workflow ruft
#   den Agenten ueber dessen Produktions-executeWorkflowTrigger auf (kein Test-Sonderknoten im Agenten).
#
# chat_id ist numerisch; das echte Send-and-Wait-Gate eines Write-Tools wird ueber das abgefangene
#   Mock-Telegram declined (Wait-ExecResolvingGates -Approve $false) -> kein DB-Write, kein Spam; die
#   Routing-Entscheidung steht trotzdem im runData. Execution-Korrelation: monotone Exec-id auf dem
#   Ziel-Workflow (Get-MaxExecId vor dem Feuern; die suspendierte Execution liefert keine
#   Run-Info-subExecution).
#
# Absender: Ein Fall mit numerischer chat_id (z. B. 880055200 = Lena, Mitglied; Liste TestSenderUids in dev/test_n8n_state.ps1) laeuft als diese
#   Person (Pairing vor dem Fall); alle anderen Werte (z. B. 'test_ac01') und fehlende Felder laufen als gepairter Owner.
#
# Pre-Flight (jeder Paket-Agent): seedet + verifiziert die Routing-Fixtures + abgeschlossenes Onboarding.
# Ziel/Paket-Eigenschaften leitet Get-TestRouteAgent aus den Manifesten + core.context_scopes ab (kein Paket im Treiber).
#
# Usage:
#   .\scripts\n8n_test.ps1                  # alle Testfaelle
#   .\scripts\n8n_test.ps1 -Id tc03         # nur einen Testfall
#   .\scripts\n8n_test.ps1 -Id tc03,tc07    # genau diese Faelle (Reihenfolge der Fall-Datei), ein Lauf = ein Judge-Bundle; unbekannte Id bricht vor dem ersten Fall ab
#   .\scripts\n8n_test.ps1 -TargetWorkflow agent.finance_advisor -WebhookPath advisor-test `
#       -WriteTools tool_propose_plan_topics,tool_record_check_findings,tool_publish_plan,tool_create_monitor_trigger,tool_search_documents,tool_set_asset_classes,tool_record_plan_wish,tool_send_handoff_overview,tool_sync_plan,tool_create_account,tool_create_recurring_payment -CasesFile tests\agent\finance\advisor_cases.json
#
# Exit-Code = Anzahl fehlgeschlagener Tests. Kostet LLM-Credits (owner-gegatet).
# Abbruch-Absicherung aller bezahlten Suiten (lib/paid_guard.ps1, Selbsttest dev/paid_guard_test.ps1): -MaxCostUsd (Default 10) haelt den Lauf
# vor dem naechsten Fall an; ein Fall mit Ausnahme ist rot und der Lauf geht weiter; finally raeumt auf (wartende Karten, Sperre) und druckt den
# Kostenbericht auch beim Abbruch; -ForceAbortId <id> zeigt den Abbruch-Pfad (docs/reference/scripts.md).
# Voraussetzung: Docker-Test-Substrat + enable_mock_telegram.ps1 (fuers Gate) + .env TEST_HARNESS_SECRET.
#   Mock-LLM nicht aktiv (echtes Routing). Test-Memory wird je Case in der Container-DB geleert.
param(
    [string[]]$Id,
    [int]$Timeout = 60,
    [string]$CasesFile = 'tests\agent\finance\finance_cases.json',
    [string]$TargetWorkflow = 'agent.finance',
    [string]$WebhookPath = 'finance-test',
    [string[]]$WriteTools = @(),
    [double]$MaxCostUsd = 10.0,   # haelt den Lauf vor dem naechsten Fall an (lib/paid_guard.ps1); 0 = aus
    [string]$ForceAbortId,        # wirft am Anfang dieses Falls: zeigt den Abbruch-Pfad, ohne dass ein Fall LLM-Kosten verursacht
    [switch]$Verbose
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
# Ueber pwsh -File (z. B. aus Bash) kommt "a,b,c" als ein String an -> sonst zaehlte kein Write.
$WriteTools = @($WriteTools | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

. "$PSScriptRoot\lib\dotenv.ps1"
Import-DotEnvVariables "$RepoRoot\.env"
. "$PSScriptRoot\dev\test_n8n_state.ps1"
$conn        = Get-TestN8nConnection
$N8N_URL     = $conn.Url
$N8N_API_KEY = $conn.ApiKey
$Container   = $conn.Container
if ([string]::IsNullOrEmpty($TEST_HARNESS_SECRET)) { throw "TEST_HARNESS_SECRET ist nicht gesetzt in .env" }
$Headers     = @{ 'X-N8N-API-KEY' = $N8N_API_KEY }
$AuthHeader  = 'X-Test-Auth'
$WebhookUrl  = "$N8N_URL/webhook/$WebhookPath"

$state = Get-TestN8nState
if (-not $state.mock_telegram) { throw "Mock-Telegram nicht aktiv (fuer die Gate-Aufloesung noetig). Zuerst: .\scripts\dev\enable_mock_telegram.ps1" }
# Echte Claude-Antworten noetig (Gateway-Upstream = API, nicht Mock); Start-Marke fuer die Kostenuebersicht.
Assert-LlmGatewayUpstream -Container $Container -Expect real
$llmCursor = Get-LlmUsageCursor -Container $Container
. "$PSScriptRoot\lib\paid_guard.ps1"
. "$PSScriptRoot\lib\next_step_marker.ps1"
. "$PSScriptRoot\lib\choices_marker.ps1"
$llmPrices = Get-LlmPriceTable -RepoRoot $RepoRoot

function Clear-TestCaseSetup {
    $res = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-t', '-A', '-c', 'SELECT agent.fn_clear_e2e_data();')
    if ($res.Code -ne 0) { throw "Cleanup (fn_clear_e2e_data) fehlgeschlagen: $(($res.Output | Where-Object { $_ }) -join ' ')" }
}
# Werkzeug-Aufrufe aus den Sub-Workflow-Executions: der n8n-Action-Log (Get-ToolCall) laesst Aufrufe aus
# Modell-Antworten mit Denk-Block aus -> jede neue Execution nach $AfterId, deren Workflow-Name auf ein
# Werkzeug des Agenten endet (agent.<pkg>.tool_x -> tool_x), zaehlt mit.
# n8n vergibt Execution-ids global fortlaufend; die Tiers laufen sequentiell.
function Get-GlobalMaxExecId { $r = Invoke-N8nGet 'executions?limit=1'; if ($r.data -and $r.data.Count -gt 0) { return [long]$r.data[0].id }; return 0 }
function Get-ExecutedToolRun([long]$AfterId) {
    $out = @()
    foreach ($e in (Invoke-N8nGet 'executions?limit=100').data) {
        if ([long]$e.id -le $AfterId) { continue }
        $wn = $script:WfNameById[[string]$e.workflowId]
        if ($wn -and $wn -match '\.(tool_[a-z0-9_]+)$' -and $script:AgentToolNames -contains $Matches[1]) { $out += @{ tool = $Matches[1]; execId = [string]$e.id } }
    }
    return $out
}
# Eingabe eines Werkzeug-Laufs aus seiner Execution (Start-Knoten), wenn der Action-Log den Aufruf nicht hat.
function Get-ToolRunInput([string]$ExecId) {
    try {
        $d = Get-ExecDetail $ExecId
        $rd = $d.data.resultData.runData
        $start = if ($rd.PSObject.Properties.Name -contains 'Start') { 'Start' } else { $rd.PSObject.Properties.Name | Select-Object -First 1 }
        return $rd.$start[0].data.main[0][0].json
    } catch { return $null }
}
# Ausgabe des letzten Knotens, gekuerzt, fuer den Bewerter.
function Get-ToolRunOutput([string]$ExecId) {
    try {
        $d = Get-ExecDetail $ExecId
        $last =$d.data.resultData.lastNodeExecuted
        $json = ($d.data.resultData.runData.$last[-1].data.main[0][0].json | ConvertTo-Json -Depth 6 -Compress)
        if ($json.Length -gt 1500) { $json = $json.Substring(0, 1500) + ' ...' }
        return $json
    } catch { return '' }
}

Write-Host "Suche Workflows ($TargetWorkflow + $TargetWorkflow.test_harness) ..."
# Ein Nicht-Route-Agent bricht ab.
$routeAgents = Get-TestRouteAgent
$target = Resolve-TestTarget -RouteAgents $routeAgents -TargetWorkflow $TargetWorkflow
if ($null -eq $target) { throw "n8n_test prueft einen Agenten ueber seinen Harness; fuer den Orchestrator: .\scripts\conversation_test.ps1 -Real -Id oc01" }

$wfList = Get-N8nWorkflows
$targetWf  = $wfList.data | Where-Object { $_.name -eq $TargetWorkflow } | Select-Object -First 1
$harnessWf = $wfList.data | Where-Object { $_.name -eq "$TargetWorkflow.test_harness" } | Select-Object -First 1
if (-not $targetWf) { throw "Workflow '$TargetWorkflow' nicht gefunden." }
if (-not $harnessWf) { throw "Workflow '$TargetWorkflow.test_harness' nicht gefunden. Erst Harness bauen (build.ps1 -Only '*test_harness*') -> bootstrap_test_stack.ps1 -Reset." }
$TargetWfId = $targetWf.id
if (-not $harnessWf.active) { Write-Host "  [WARN] Harness ist INAKTIV -> Webhook nicht registriert." -ForegroundColor Yellow }

$wfDef = Invoke-N8nGet "workflows/$TargetWfId"
$AgentNodeName = $null
$AgentNodeNames = @($wfDef.nodes | Where-Object { $_.type -match 'langchain.agent' } | ForEach-Object { $_.name })
if ($AgentNodeNames.Count) { $AgentNodeName = $AgentNodeNames[0] }
if (-not $AgentNodeName) { throw "Kein AI-Agent-Node (langchain.agent) in '$TargetWorkflow' gefunden." }
Write-Host "  AI-Agent-Node: '$AgentNodeName'"
$script:AgentToolNames = @($wfDef.nodes | Where-Object { $_.name -like 'tool_*' } | ForEach-Object { $_.name })
$script:WfNameById = @{}; foreach ($w in $wfList.data) { $script:WfNameById[[string]$w.id] = $w.name }

$tcFile = if ([System.IO.Path]::IsPathRooted($CasesFile)) { $CasesFile } else { Join-Path $RepoRoot $CasesFile }
# Fall-Datei samt Teil-Dateien <name>_<teil>.json (Get-SuiteCases: doppelte id wirft)
. "$PSScriptRoot\build\lib\agent_cases.ps1"
$allCases = @(Get-SuiteCases $tcFile)
$cases = @(Select-SuiteCases -Cases $allCases -Id $Id)   # wirft vor dem ersten bezahlten Fall, wenn eine Id fehlt
. "$PSScriptRoot\lib\date_placeholder.ps1"
$cases = @($cases | ForEach-Object { Resolve-DatePlaceholderDeep -Obj $_ })   # {{date:+30d@2}} in task/Erwartung aufloesen
if (-not $cases) { throw "Fall-Datei '$CasesFile' enthaelt keinen Fall." }
if ($ForceAbortId -and $ForceAbortId -notin @($cases.id)) { throw "-ForceAbortId $ForceAbortId ist nicht unter den ausgewaehlten Faellen." }

# Pre-Flight (jedes Ziel, gemeinsam mit e2e_test: Initialize-AgentTestState): Absender = gepairter
# Fixture-Owner, Fixtures + abgeschlossenes Onboarding in die Container-DB seeden, dann verifizieren.
Write-Host "Pre-Flight: Owner pairen + Routing-Fixtures + abgeschlossenes Onboarding seeden ..."
Initialize-AgentTestState -Container $Container -RepoRoot $RepoRoot
& (Join-Path $RepoRoot 'scripts\test_fixtures.ps1') -Verify
switch ($LASTEXITCODE) {
    0 { Write-Host "Pre-Flight: Routing-Fixtures vollstaendig." -ForegroundColor DarkGreen }
    2 { Write-Host "[WARN] Fixture-Pre-Flight uebersprungen (kein Test-Substrat)." -ForegroundColor Yellow }
    default { throw "Routing-Fixtures fehlen trotz Seed -- Substrat pruefen: .\scripts\dev\bootstrap_test_stack.ps1 -Reset" }
}
# Test-Identitaets-Riegel: bricht vor dem ersten (teuren) LLM-Call ab, falls der Substrat-Owner
# nicht der fiktive Golden-Owner 'Erika' ist (Mismatch verbrennt sonst die ganze Suite; faengt PII-Leaks).
Assert-GoldenHousehold -Container $Container

Write-Host ""
Write-Host "n8n Agent Routing Tests -- $($cases.Count) Testfall(e)  (Webhook: $WebhookUrl)"
Write-Host ("-" * 64)
$passed = 0; $failed = 0; $quarantined = 0; $judgeBundle = @(); $pkgOnbDirty = $false
# Einmal auch vor dem ersten Case: raeumt Reste eines abgebrochenen Laufs.
$setupDirty = $true
$completed = $false

try {
foreach ($tc in $cases) {
    if (Test-RunCostExceeded -Container $Container -Cursor $llmCursor -Prices $llmPrices -MaxCostUsd $MaxCostUsd) { $failed++; break }
    try {   # Ausnahme in einem Fall = roter Fall, der Lauf geht weiter (catch am Schleifenende, Muster: test_n8n_state.ps1 *Fall-Abbruch*)
    Test-ForceAbort $tc.id $ForceAbortId
    Write-Host ""
    Write-Host "  [$($tc.id)] $($tc.name)"
    Write-Host "    Task: '$($tc.task)'"
    $expShow = if ($tc.expected_tool) { $tc.expected_tool } else { '(keins)' }
    Write-Host "    Erwartet: tool=$expShow"

    $caseTimeout = if ($tc.PSObject.Properties['timeout_s'] -and $tc.timeout_s) { [int]$tc.timeout_s } else { $Timeout }
    [long]$chatId = Resolve-TestCaseChatId $tc
    try { Set-TestSenderPairing -Container $Container -ChatId $chatId }
    catch { Write-Host "    [FAIL] $($_.Exception.Message)" -ForegroundColor Red; $failed++; continue }
    Clear-ChatSessionMemory -Container $Container -SessionId "$chatId"
    # Wiederhol-Sperre: ohne Orchestrator-Abschluss bliebe die Karte des Vorfalls gesperrt, ein Fall mit gleicher Karte bekaeme keine.
    Clear-HitlPending -Container $Container
    # Optionaler Onboarding-Vorzustand des Cases (onboarding: Haushalt, z. B. neuer Nutzer = unknown;
    # package_onboarding: offener Paket-Bereich); sonst gilt completed.
    try {
        if ($tc.PSObject.Properties['chat_history'] -and $tc.chat_history) { Set-TestChatHistory -Container $Container -SessionId "$chatId" -ChatHistory $tc.chat_history }
        Set-TestHouseholdOnboarding -Container $Container -Status $(if ($tc.onboarding) { "$($tc.onboarding)" } else { 'completed' })
        if ($tc.package_onboarding -or $pkgOnbDirty) {
            Set-TestPackageOnboarding -Container $Container -Sections $tc.package_onboarding
            $pkgOnbDirty = [bool]$tc.package_onboarding
        }
    }
    catch { Write-Host "    [FAIL] $($_.Exception.Message)" -ForegroundColor Red; $failed++; continue }
    # Optionale Voraussetzungen des Cases (setup_sql, __E2E__-Entitaeten, z. B. die Einnahme, ohne die fn_plan_readiness das
    # Plan-Interview sperrt): gelten nur fuer diesen Case, die Fixtures bleiben ohne Einnahme (Fall ri07e).
    if ($setupDirty) { Clear-TestCaseSetup; $setupDirty = $false }
    $tdErr = Complete-TestCaseTeardown -Container $Container
    if ($tdErr) { Write-Host "    [FAIL] $tdErr" -ForegroundColor Red; $failed++ }
    Register-TestCaseTeardown $tc
    if ($tc.PSObject.Properties['setup_sql'] -and $tc.setup_sql) {
        $setupDirty = $true
        try { Invoke-TestCaseSetup -Container $Container -Sql ([string]$tc.setup_sql) -Precondition ([string]$tc.precondition_sql) }
        catch { Write-Host "    [FAIL] Vorbereitung: $_" -ForegroundColor Red; $failed++; continue }
    }
    Clear-MockTelegramRequests -Container $Container
    $base = Get-MaxExecId -WfId $TargetWfId -BridgeUrl $N8N_URL -ApiKey $N8N_API_KEY
    $globalBase = Get-GlobalMaxExecId

    $payload = @{ task = $tc.task; chat_id = "$chatId"; call_depth = 0 } | ConvertTo-Json -Compress
    try {
        Invoke-RestMethod -Uri $WebhookUrl -Method Post -Headers @{ $AuthHeader = $TEST_HARNESS_SECRET } `
            -TimeoutSec 8 -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null
    } catch {
        if (-not (Test-RestTimeout $_)) {
            Write-Host "    [FAIL] Webhook-POST fehlgeschlagen: $_" -ForegroundColor Red
            Write-Host "    DIAGNOSE: Harness aktiv? Header-Auth-Secret korrekt (X-Test-Auth)? URL: $WebhookUrl" -ForegroundColor Yellow
            $failed++; continue
        }
    }

    $ex = Wait-ExecResolvingGates -WfId $TargetWfId -AfterId $base -Approve $false -Container $Container -BridgeUrl $N8N_URL -ApiKey $N8N_API_KEY -TimeoutSec $caseTimeout
    if (-not $ex) { Write-Host "    [FAIL] Keine $TargetWorkflow-Execution gefunden (Timeout $caseTimeout s)." -ForegroundColor Red; $failed++; continue }

    $runData = $ex.data.resultData.runData
    $AgentNodeName = Resolve-AgentNodeName $runData $AgentNodeNames
    $calledTool = Get-CalledTool $runData $AgentNodeName
    # Alle Schreib-Werkzeuge dieses Laufs: Action-Log und Werkzeug-Executions (der Log allein ist unvollstaendig).
    $loggedWrite = @(Get-ToolCall $runData $AgentNodeName | Where-Object { Test-IsWriteTool $_.tool })
    $execWrite = @(Get-ExecutedToolRun -AfterId $globalBase | Where-Object { Test-IsWriteTool $_.tool })
    $allWrite = @(@($loggedWrite | ForEach-Object { $_.tool }) + @($execWrite | ForEach-Object { $_.tool }) | Select-Object -Unique)
    if (-not $calledTool -and $allWrite.Count -gt 0) { $calledTool = $allWrite[0] }
    Write-Host "    Execution: id=$($ex.id)  status=$($ex.status)  tool=$calledTool$(if ($allWrite.Count -gt 1) { "  (alle: $($allWrite -join ', '))" })"

    $pass = $false
    $detNotes = @()   # Grund einer roten deterministischen Pruefung, auch fuer die Urteils-Ablage (judge_record)
    if ($null -eq $tc.expected_tool) {
        # tolerated_tools (Case-Feld): Lese-Werkzeuge, die wegen eines anderen Falls in -WriteTools stehen und hier erlaubt sind.
        $notTolerated = @($allWrite | Where-Object { @($tc.tolerated_tools) -notcontains $_ })
        if ($notTolerated.Count -eq 0) { $pass = $true }
        else { $detNotes += "Tool='$($notTolerated -join ', ')' aufgerufen, obwohl keins erwartet"; Write-Host "    FEHLER: $($detNotes[-1])" -ForegroundColor Red }
    } else {
        # Pass, wenn das erwartete Werkzeug im Lauf aufgerufen wurde (nicht nur, wenn es zufaellig als erstes protokolliert ist).
        if ($allWrite -contains $tc.expected_tool) { $pass = $true; $calledTool = $tc.expected_tool }
        else { $detNotes += "Tool='$($allWrite -join ', ')', erwartet='$($tc.expected_tool)'"; Write-Host "    FEHLER: $($detNotes[-1])" -ForegroundColor Red }
    }

    if ($pass -and $tc.expected_tool_args) {
        # Der erste Aufruf zaehlt (Executions kommen neueste zuerst; der Action-Log kann ihn verlieren, s. o.).
        $run = $execWrite | Where-Object { $_.tool -eq $tc.expected_tool } | Select-Object -Last 1
        $writeCall = if ($run) { @{ tool = $run.tool; inputObj = (Get-ToolRunInput $run.execId) } } else { $loggedWrite | Where-Object { $_.tool -eq $tc.expected_tool } | Select-Object -First 1 }
        $argErrors = Test-ToolArg $writeCall.inputObj $tc.expected_tool_args
        if ($argErrors.Count -gt 0) {
            $pass = $false
            $detNotes += "Tool='$calledTool' mit falschen/fehlenden Argumenten: $($argErrors -join '; ')"
            Write-Host "    FEHLER: Tool='$calledTool' mit falschen/fehlenden Argumenten:" -ForegroundColor Red
            foreach ($ae in $argErrors) { Write-Host "      - $ae" -ForegroundColor Red }
        } else {
            Write-Host "    Args OK: $(($tc.expected_tool_args.PSObject.Properties.Name) -join ', ')" -ForegroundColor DarkGreen
        }
    }
    # expect_handover (Case-Feld, true/false): ob die Antwort die Abgabe-Zeile HANDOVER enthaelt; der Bewerter sieht sie nie (wie im Relay).
    $handSplit = Split-HandoverMarker (Get-AgentOutput $runData $AgentNodeName)
    if ($tc.PSObject.Properties['expect_handover'] -and $null -ne $tc.expect_handover -and [bool]$tc.expect_handover -ne $handSplit.marker) {
        $pass = $false
        $detNotes += "Abgabe-Zeile HANDOVER: erwartet=$([bool]$tc.expect_handover), gefunden=$($handSplit.marker)"
        Write-Host "    FEHLER: $($detNotes[-1])" -ForegroundColor Red
    }
    # expect_handover_target (Case-Feld): das Ziel, das die Abgabe-Zeile nennt.
    if ($tc.PSObject.Properties['expect_handover_target'] -and "$($tc.expect_handover_target)" -cne $handSplit.target) {
        $pass = $false
        $detNotes += "Abgabe-Ziel: erwartet='$($tc.expect_handover_target)', gefunden='$($handSplit.target)'"
        Write-Host "    FEHLER: $($detNotes[-1])" -ForegroundColor Red
    }

    if ($tc.quarantined) {
        $quarantined++
        $qv = if ($pass) { 'PASS' } else { 'FAIL' }
        Write-Host "    [QUARANTINE -> $qv] flaky/bekannt -- aus Pass/Fail + Judge-Bundle ausgeschlossen" -ForegroundColor Magenta
        Write-Host "    runData: $(Format-AgentRunData $runData $AgentNodeName)" -ForegroundColor DarkGray
        continue
    }

    if ($pass) {
        $passed++; Write-Host "    [PASS] tool=$calledTool" -ForegroundColor Green
        if ($Verbose) { Write-Host "    runData: $(Format-AgentRunData $runData $AgentNodeName)" -ForegroundColor DarkGray }
    } else {
        $failed++
        Write-Host "    [FAIL] $($tc.name)" -ForegroundColor Red
        Write-Host "    --- AI-Agent runData (Diagnose) ---" -ForegroundColor Yellow
        Write-Host "    $(Format-AgentRunData $runData $AgentNodeName)" -ForegroundColor Yellow
        Write-Host "    -----------------------------------" -ForegroundColor Yellow
    }

    if ($tc.expected_behavior) {
        $allCalls = Get-ToolCall $runData $AgentNodeName
        # Eingabe des bewerteten Werkzeugs: alle seine Aufrufe aus den Executions, aeltester zuerst (der Action-Log ist
        # unvollstaendig, s. o.: er kann den ersten Aufruf verlieren, den der Bewerter sehen muss); ohne Execution der Action-Log.
        $wtool    = $allCalls | Where-Object { $_.tool -eq $calledTool } | Select-Object -First 1
        $wInput   = if ($wtool) { $wtool.input } else { '' }
        $wOutput = ''
        $wRuns = @($execWrite | Where-Object { $_.tool -eq $calledTool })
        if ($wRuns.Count -gt 0) {
            [array]::Reverse($wRuns)
            $wInputs = @($wRuns | ForEach-Object { Get-ToolRunInput $_.execId } | Where-Object { $_ })
            if ($wInputs.Count -eq 1) { $wInput = ($wInputs[0] | ConvertTo-Json -Depth 4 -Compress) }
            elseif ($wInputs.Count -gt 1) { $wInput = (ConvertTo-Json -InputObject $wInputs -Depth 5 -Compress) }
            # Rueckgabe des Werkzeugs: ohne sie wertet der Bewerter belegte Aussagen als unbelegt.
            $wOutput = (@($wRuns | ForEach-Object { Get-ToolRunOutput $_.execId } | Where-Object { $_ }) -join "`n")
        }
        # Weitere Schreib-Werkzeuge desselben Laufs mit Rueckgabe, aeltestes zuerst: ohne sie wertet der Bewerter einen
        # Folge-Aufruf (Versand nach dem Lesen) als unbelegt, obwohl die Execution ihn zeigt.
        $otherRuns = @($execWrite | Where-Object { $_.tool -ne $calledTool })
        [array]::Reverse($otherRuns)
        $otherTools = (@($otherRuns | ForEach-Object { "$($_.tool): $(Get-ToolRunOutput $_.execId)" }) -join "`n")
        $readTools = ($allCalls | Where-Object { -not (Test-IsWriteTool $_.tool) } | ForEach-Object { $_.tool } | Select-Object -Unique) -join ', '
        # Der Bewerter sieht, was der Nutzer sieht: die Markerzeile NEXT_STEP wird wie im Relay aus dem Text genommen und als Knopf mitgegeben.
        $agentText = Split-NextStepMarker $handSplit.text
        $stepLabel = ''
        if ($agentText.marker) { $stepLabel = Get-SystemNextStepLabel $runData; if (-not $stepLabel) { $stepLabel = 'yes' } }
        # Ebenso die Antwort-Knoepfe der Berater (Markerzeile CHOICES): aus dem Text, als Knoepfe an den Bewerter.
        $choiceSplit = Split-ChoicesMarker $agentText.text
        $agentText.text = $choiceSplit.text
        $judgeBundle += [ordered]@{
            id = $tc.id; name = $tc.name; task = $tc.task
            expected_behavior = $tc.expected_behavior; expected_tool = $tc.expected_tool
            det_pass = $pass; actual_tool = $calledTool
            actual_tool_input = $wInput; actual_tool_output = $wOutput
            other_write_tools = $otherTools; write_tools = ($allWrite -join ', '); det_note = ($detNotes -join '; ')
            read_tools = $readTools; read_tool_outputs = (Get-ReadToolOutput $runData); handover_line = (Format-HandoverLine $handSplit); next_step_button = $stepLabel; answer_buttons = (@($choiceSplit.options) | ForEach-Object { "[$_]" }) -join ' '; actual_output = $agentText.text
        }
        Write-Host "    [JUDGE] Verhalten zur AI-Bewertung vorgemerkt" -ForegroundColor Cyan
    }
    } catch {
        $failed++
        Write-CaseAbort -ErrorRecord $_ -CaseId $tc.id -Cleanup { Invoke-PaidRunCleanup -Container $Container -WorkflowId @($TargetWfId) }
    }
}
$completed = $true
} finally {
    # Auch bei Abbruch (Ctrl-C, Kostengrenze, Fehler): __E2E__-Setup wegraeumen, wartende Karten-Executions stoppen, Karten-Sperre loesen.
    if ($setupDirty) { try { Clear-TestCaseSetup } catch { Write-Host "    [FAIL] Aufraeumen: $($_.Exception.Message)" -ForegroundColor Red; $failed++ } }
    $tdErr = Complete-TestCaseTeardown -Container $Container
    if ($tdErr) { Write-Host "    [FAIL] $tdErr" -ForegroundColor Red; $failed++ }
    Invoke-PaidRunCleanup -Container $Container -WorkflowId @($TargetWfId)
    if (-not $completed) { Write-LlmCostReport -Usage (Get-LlmUsage -Container $Container -AfterCursor $llmCursor) -Label 'n8n_test (abgebrochen)' -RepoRoot $RepoRoot }
}

Write-AbortedCases
$failed += Assert-ForceAbortFired $ForceAbortId
Write-Host ""
Write-Host ("-" * 64)
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
$qNote = if ($quarantined -gt 0) { " ($quarantined in Quarantaene, nicht gewertet)" } else { '' }
Write-Host "Deterministisch (Tool-Routing): $passed/$($cases.Count) bestanden, $failed fehlgeschlagen$qNote." -ForegroundColor $color

Write-JudgeBundle -Entries $judgeBundle -RepoRoot $RepoRoot -Suite "n8n_test-$([System.IO.Path]::GetFileNameWithoutExtension($CasesFile))"
Write-LlmCostReport -Usage (Get-LlmUsage -Container $Container -AfterCursor $llmCursor) -Label "n8n_test $([System.IO.Path]::GetFileNameWithoutExtension($CasesFile))" -RepoRoot $RepoRoot
Write-Host ""
exit $failed
