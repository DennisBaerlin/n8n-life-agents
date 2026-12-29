#Requires -Version 7.6
# Ausser Betrieb: agent.finance laeuft im Dienst kern, der Lauf bricht vor dem ersten Fall ab. Nachfolger von mt01, mt02, mt03, mt05 sind
# s39 bis s42 in tests\agent\cross\conversation_cases_import.json, von mt04 ri91. Entfaellt mit den uebrigen n8n-Suiten.
# Multi-Turn-Agent-Tests. Feuert tests\agent\cross\multiturn_cases.json:
# je Case mehrere Turns sequenziell ueber dieselbe (numerische) chat_id (kein Memory-Clear zwischen den
# Turns) -> prueft Kontext-Erhalt (Pronomen-Aufloesung) und den HITL-Korrektur-Loop (ablehnen ->
# korrigieren -> neu planen). Der letzte Turn wird gegen expected_tool (+ optional expected_tool_args)
# deterministisch geprueft.
# Absender = der gepairte Fixture-Owner (wie n8n_test/orch_test): eine fremde Zufalls-chat_id gehoert keiner Person,
# dann lehnen Haushalts-Schreibwege ab und der Agent fragt "wer schreibt?". Die Isolation zwischen den Cases haelt das
# Leeren des Chat-Gedaechtnisses je Case; die Fixture-Konten (Lindenbank Giro ...) kommen aus Initialize-AgentTestState.
#
# Jeder Turn feuert am Agent-Harness (finance-test); ruft ein Turn ein Write-Tool, wird das echte
# Send-and-Wait-Gate ueber das abgefangene Mock-Telegram declined (= die "ablehnen"-Haelfte des
# Korrektur-Loops). Execution-Korrelation: monotone Exec-id je Turn.
#
# Usage:  .\scripts\multiturn_test.ps1 [-Id mt01] [-Timeout 70] [-Verbose]
# Exit-Code = Anzahl Fehler. Kostet LLM-Credits (owner-gegatet).
# Abbruch-Absicherung wie n8n_test (-MaxCostUsd, -ForceAbortId, finally-Aufraeumen; lib/paid_guard.ps1).
# Voraussetzung: Docker-Test-Substrat + enable_mock_telegram.ps1 (fuers Gate) + .env TEST_HARNESS_SECRET.
param(
    [string]$Id,
    [int]$Timeout = 70,
    [double]$MaxCostUsd = 10.0,   # haelt den Lauf vor dem naechsten Case an (lib/paid_guard.ps1); 0 = aus
    [string]$ForceAbortId,        # wirft am Anfang dieses Cases: zeigt den Abbruch-Pfad, ohne dass ein Case LLM-Kosten verursacht
    [switch]$Verbose
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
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
$Headers    = @{ 'X-N8N-API-KEY' = $N8N_API_KEY }
$AuthHeader = 'X-Test-Auth'
$WebhookUrl = "$N8N_URL/webhook/finance-test"

$state = Get-TestN8nState
if (-not $state.mock_telegram) { throw "Mock-Telegram nicht aktiv (fuer die Gate-Aufloesung noetig). Zuerst: .\scripts\dev\enable_mock_telegram.ps1" }
# Echte Claude-Antworten noetig (Gateway-Upstream = API, nicht Mock); Start-Marke fuer die Kostenuebersicht.
Assert-LlmGatewayUpstream -Container $Container -Expect real
$llmCursor = Get-LlmUsageCursor -Container $Container
. "$PSScriptRoot\lib\paid_guard.ps1"
$llmPrices = Get-LlmPriceTable -RepoRoot $RepoRoot
# Fixtures + Owner-Pairing + abgeschlossenes Onboarding (dieselbe Vorbereitung wie n8n_test): ohne sie kennt der Agent weder die
# Konten der Faelle noch den Absender.
Initialize-AgentTestState -Container $Container -RepoRoot $RepoRoot

$wfList    = Get-N8nWorkflows
$financeWf = $wfList.data | Where-Object { $_.name -eq 'agent.finance' } | Select-Object -First 1
$harnessWf = $wfList.data | Where-Object { $_.name -eq 'agent.finance.test_harness' } | Select-Object -First 1
if (-not $financeWf) { throw "Workflow 'agent.finance' nicht gefunden." }
if (-not $harnessWf) { throw "agent.finance.test_harness nicht gefunden (build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset)." }
$FinanceWfId = $financeWf.id
$AgentNodeName = 'Finance Agent'
$wfDef = Invoke-N8nGet "workflows/$FinanceWfId"
foreach ($node in $wfDef.nodes) { if ($node.type -match 'langchain.agent') { $AgentNodeName = $node.name; break } }

$tcFile   = Join-Path $RepoRoot 'tests\agent\cross\multiturn_cases.json'
. "$PSScriptRoot\build\lib\agent_cases.ps1"
$allCases = @(Get-SuiteCases $tcFile)   # samt Teil-Dateien <name>_<teil>.json, doppelte id wirft
$cases    = @(if ($Id) { $allCases | Where-Object { $_.id -eq $Id } } else { $allCases })
. "$PSScriptRoot\lib\date_placeholder.ps1"
$cases    = @($cases | ForEach-Object { Resolve-DatePlaceholderDeep -Obj $_ })   # {{date:+30d@2}} in task/Erwartung aufloesen
if (-not $cases) { throw "Testfall '$Id' nicht gefunden." }
if ($ForceAbortId -and $ForceAbortId -notin @($cases.id)) { throw "-ForceAbortId $ForceAbortId ist nicht unter den ausgewaehlten Faellen." }

Write-Host ""
Write-Host "Multi-Turn-Agent-Tests -- $($cases.Count) Case(s)  (Webhook: $WebhookUrl)"
Write-Host ("-" * 64)
$passed = 0; $failed = 0

function Invoke-Turn([string]$Task, [long]$ChatId, [int]$TurnTimeout) {
    Clear-MockTelegramRequests -Container $Container
    # Wiederhol-Sperre: jede Runde = neue Nachricht; den Orchestrator-Abschluss, der die Zeile sonst loescht, gibt es hier nicht.
    Clear-HitlPending -Container $Container
    $base = Get-MaxExecId -WfId $FinanceWfId -BridgeUrl $N8N_URL -ApiKey $N8N_API_KEY
    $payload = @{ task = $Task; chat_id = "$ChatId"; call_depth = 0 } | ConvertTo-Json -Compress
    try {
        Invoke-RestMethod -Uri $WebhookUrl -Method Post -Headers @{ $AuthHeader = $TEST_HARNESS_SECRET } `
            -TimeoutSec 8 -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null
    } catch {
        if (-not (Test-RestTimeout $_)) { throw }
    }
    return Wait-ExecResolvingGates -WfId $FinanceWfId -AfterId $base -Approve $false -Container $Container -BridgeUrl $N8N_URL -ApiKey $N8N_API_KEY -TimeoutSec $TurnTimeout
}

$completed = $false
try {
foreach ($tc in $cases) {
    if (Test-RunCostExceeded -Container $Container -Cursor $llmCursor -Prices $llmPrices -MaxCostUsd $MaxCostUsd) { $failed++; break }
    try {   # Ausnahme in einem Case = roter Case, der Lauf geht weiter (catch am Schleifenende, Muster: test_n8n_state.ps1 *Fall-Abbruch*)
    Test-ForceAbort $tc.id $ForceAbortId
    Write-Host ""
    Write-Host "  [$($tc.id)] $($tc.name)  ($($tc.turns.Count) Turns)"
    $caseTimeout = if ($tc.PSObject.Properties['timeout_s'] -and $tc.timeout_s) { [int]$tc.timeout_s } else { $Timeout }
    [long]$chatId = $TestOwnerTelegramUid
    # Einmal je Case leeren: Turns innerhalb des Cases bauen bewusst aufeinander auf.
    Clear-ChatSessionMemory -Container $Container -SessionId "$chatId"
    # Voraussetzungen ueber Invoke-TestCaseSetup; vorher alte __E2E__-Reste weg
    $tdErr = Complete-TestCaseTeardown -Container $Container
    if ($tdErr) { Write-Host "    [FAIL] $tdErr" -ForegroundColor Red; $failed++ }
    Register-TestCaseTeardown $tc
    if ($tc.PSObject.Properties['setup_sql'] -and $tc.setup_sql) {
        [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', 'SELECT agent.fn_clear_e2e_data();'))
        try { Invoke-TestCaseSetup -Container $Container -Sql "$($tc.setup_sql)" -Precondition "$($tc.precondition_sql)" }
        catch { Write-Host "    [FAIL] $($_.Exception.Message)" -ForegroundColor Red; $failed++; continue }
    }
    $ex = $null
    for ($i = 0; $i -lt $tc.turns.Count; $i++) {
        Write-Host "    Turn $($i+1): '$($tc.turns[$i])'"
        $ex = Invoke-Turn $tc.turns[$i] $chatId $caseTimeout
        if (-not $ex) { Write-Host "    [FAIL] Turn $($i+1): keine Execution gefunden (Timeout)." -ForegroundColor Red; break }
        if (-not ($i -eq $tc.turns.Count - 1) -and $Verbose) { Write-Host "      (Zwischen-Turn output: $(Get-AgentOutput $ex.data.resultData.runData $AgentNodeName))" -ForegroundColor DarkGray }
    }
    if (-not $ex) { $failed++; continue }

    $runData    = $ex.data.resultData.runData
    $calledTool = Get-CalledTool $runData $AgentNodeName
    Write-Host "    Letzter Turn: status=$($ex.status)  tool=$calledTool"

    $pass = ($calledTool -eq $tc.expected_tool)
    if (-not $pass) { Write-Host "    FEHLER: tool='$calledTool', erwartet='$($tc.expected_tool)'" -ForegroundColor Red }
    if ($pass -and $tc.expected_tool_args) {
        $wtool = (Get-ToolCall $runData $AgentNodeName | Where-Object { $_.tool -like 'tool_*' } | Select-Object -First 1)
        $argErr = Test-ToolArg $wtool.inputObj $tc.expected_tool_args
        if ($argErr.Count -gt 0) { $pass = $false; Write-Host "    FEHLER (Memory/Korrektur nicht uebernommen):" -ForegroundColor Red; $argErr | ForEach-Object { Write-Host "      - $_" -ForegroundColor Red } }
        else { Write-Host "    Args OK (Kontext ueber Turns): $(($tc.expected_tool_args.PSObject.Properties.Name) -join ', ')" -ForegroundColor DarkGreen }
    }

    if ($pass) { $passed++; Write-Host "    [PASS]" -ForegroundColor Green }
    else {
        $failed++; Write-Host "    [FAIL] $($tc.name)" -ForegroundColor Red
        Write-Host "    output: $(Get-AgentOutput $runData $AgentNodeName)" -ForegroundColor Yellow
    }
    } catch {
        $failed++
        Write-CaseAbort -ErrorRecord $_ -CaseId $tc.id -Cleanup { Invoke-PaidRunCleanup -Container $Container -WorkflowId @($wfDef.id) }
    }
}

$completed = $true
} finally {
    # Auch bei Abbruch (Ctrl-C, Kostengrenze, Fehler): wartende Karten-Executions stoppen, Karten-Sperre loesen.
    Invoke-PaidRunCleanup -Container $Container -WorkflowId @($FinanceWfId)
    # Die __E2E__-Konten eines setup_sql-Cases (mt04) nicht fuer die naechste Suite stehen lassen.
    if (@($cases | Where-Object { $_.PSObject.Properties['setup_sql'] -and $_.setup_sql }).Count -gt 0) {
        try { [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', 'SELECT agent.fn_clear_e2e_data();')) } catch { }
    }
    $tdErr = Complete-TestCaseTeardown -Container $Container
    if ($tdErr) { Write-Host "    [FAIL] $tdErr" -ForegroundColor Red; $failed++ }
    if (-not $completed) { Write-LlmCostReport -Usage (Get-LlmUsage -Container $Container -AfterCursor $llmCursor) -Label 'multiturn_test (abgebrochen)' -RepoRoot $RepoRoot }
}

Write-AbortedCases
$failed += Assert-ForceAbortFired $ForceAbortId
Write-Host ""
Write-Host ("-" * 64)
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
Write-Host "$passed/$($cases.Count) Multi-Turn-Cases bestanden, $failed fehlgeschlagen." -ForegroundColor $color
Write-LlmCostReport -Usage (Get-LlmUsage -Container $Container -AfterCursor $llmCursor) -Label 'multiturn_test' -RepoRoot $RepoRoot
Write-Host ""
exit $failed
