#Requires -Version 7.6
# Infra Sub-Workflow Tests (Tier 4).
# Prueft Sub-Workflows und Werkzeuge direkt und isoliert (Faelle und ihre Ziele: tests/agent/core/infra_cases.json, Feld target_name).
# Das HITL-Gate (agent.tool_human_approval) prueft diese Suite nicht: Approve/Decline deckt
# scripts\dev\hitl_gate_test.ps1 ab (echtes Send-and-Wait ueber Mock-Telegram). Depth-Gates (ic08/11/12) +
# web_search/expert_panel-Guards gehoeren hierher.
# Dazu der Fall Zeitgeber (nur im Voll-Lauf ohne -Id, nicht in infra_cases.json, ohne Harness): kein Cron des Verbunds feuert von
# selbst (DB-Abfrage + n8n-Liste).
#
# Jeder Test laeuft ueber einen dedizierten Harness-Webhook (build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset).
# Das Skript pollt die Ziel-Execution (separater Datensatz, wie bei orch_test.ps1) und
# prueft den Ausgabewert eines bestimmten Nodes.
#
# Assertions je Case: must_be_nonempty / must_contain / must_not_contain / must_equal.
# Optional je Case: requires = Name eines State-Blocks (z. B. 'mock_paperless'; Punkt-Pfad 'mock_llm.cred_id' = Feld darin muss
#   gesetzt sein) oder eine Liste davon, ohne die der Case mit klarem
#   Hinweis fehlschlaegt (statt gegen eine fehlende Attrappe zu laufen); der Body-Platzhalter __OWNER_CHAT_ID__ pairt den
#   Substrat-Owner deterministisch (Set-OwnerTelegramPairing, uid $TestOwnerTelegramUid wie mock_route_test) und setzt die uid ein,
#   fuer Pfade, die einen aufgeloesten Haushalts-Absender brauchen (agent.sub_dispatch_tool: core.fn_resolve_service
#   ist fail-closed fuer unbekannte Absender). agent_state: true = der Fall prueft einen Knoten hinter den Agenten-Toren;
#   vorher Fixture-Seed, Owner-Pairing und abgeschlossenes Onboarding (Initialize-AgentTestState wie mock_route_test).
#   chat_history {table, messages[]} = Gedaechtnis der Session (body.chat_id) erst leeren, dann diese Unterhaltung hineinlegen
#   (Set-TestChatHistory wie n8n_test/mock_route_test); leeres messages[] = Fall ohne Vorgeschichte, unabhaengig von der Reihenfolge.
#
# Usage:  .\scripts\infra_test.ps1 [-Id ic01] [-Timeout 30] [-Verbose]
# Exit-Code = Anzahl Fehler; 1 ohne Lauf, wenn ein Mock fehlt, den ein gewaehlter Fall verlangt (`requires`).
# Voraussetzungen: Harnesses aktiv (build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset);
#   .env mit TEST_HARNESS_SECRET; die Mocks, die die gewaehlten Faelle verlangen (Feld requires; scripts\dev\enable_mock_*.ps1),
#   die Vorabpruefung nennt fehlende samt Befehl.
#         -Id ic01,ic02 = mehrere Faelle (unbekannte id = Abbruch vor dem Lauf).
#         -ForceAbortId ic01 = Testschalter: wirft am Anfang dieses Falls eine Ausnahme (zeigt den Abbruch-Pfad ohne echte Last).
# Eine Ausnahme im Fall (z. B. HTTP 500 vom Eingang unter Last) macht nur diesen Fall rot, der Lauf geht weiter.
param(
    [string[]]$Id,
    [string]$ForceAbortId,
    [int]$Timeout = 30,
    [switch]$Verbose
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

. "$PSScriptRoot\lib\dotenv.ps1"
Import-DotEnvVariables "$RepoRoot\.env"
# N8N_URL/N8N_API_KEY kommen aus dem Docker-Test-Substrat, nicht aus .env.
. "$PSScriptRoot\dev\test_n8n_state.ps1"
. "$PSScriptRoot\lib\test_stack.ps1"   # Get-TestStackScheduleLeaks, Invoke-SqlViaTempFile (test_common.ps1)
$conn       = Get-TestN8nConnection
$N8N_URL     = $conn.Url
$N8N_API_KEY = $conn.ApiKey
if ([string]::IsNullOrEmpty($TEST_HARNESS_SECRET)) { throw "TEST_HARNESS_SECRET ist nicht gesetzt in .env" }
$Headers    = @{ 'X-N8N-API-KEY' = $N8N_API_KEY }
$AuthHeader = 'X-Test-Auth'

function Find-Exec([string]$WfId, [datetime]$Since) {
    $all = @()
    foreach ($st in @('', 'waiting', 'running')) {
        $url = "executions?workflowId=$WfId&limit=10"; if ($st) { $url += "&status=$st" }
        try { $all += (Invoke-N8nGet $url).data } catch { }
    }
    $all | Where-Object { try { ([datetime]$_.startedAt).ToUniversalTime() -ge $Since.AddSeconds(-10) } catch { $false } } |
        Sort-Object { ([datetime]$_.startedAt).ToUniversalTime() } -Descending | Select-Object -First 1
}

function Get-FieldValue([object]$RunData, [string]$NodeName, [string]$FieldPath) {
    try {
        if (-not $RunData.PSObject.Properties.Name.Contains($NodeName)) { return $null }
        $obj = $RunData.$NodeName[0].data.main[0][0].json
        foreach ($seg in $FieldPath -split '\.') {   # ein rein numerisches Segment indiziert ein Array (opinions.0.model)
            if ($null -eq $obj) { return $null }
            if ($seg -match '^\d+$' -and $obj -is [array]) { $obj = if ([int]$seg -lt $obj.Count) { $obj[[int]$seg] } else { $null } }
            else { $obj = $obj.$seg }
        }
        return $obj
    } catch { return $null }
}

Write-Host "Suche Workflows ..."
$wfList = Get-N8nWorkflows
$wfMap  = @{}
foreach ($wf in $wfList.data) { $wfMap[$wf.name] = $wf.id }

$PairedOwnerUid = $TestOwnerTelegramUid   # gepairter Fixture-Owner-Sender (scripts/dev/test_n8n_state.ps1)
$stateFile = Get-TestN8nStateFile
$substrateState = if (Test-Path $stateFile) { [System.IO.File]::ReadAllText($stateFile, $Utf8NoBom) | ConvertFrom-Json } else { $null }

$tcFile   = Join-Path $RepoRoot 'tests\agent\core\infra_cases.json'
. "$PSScriptRoot\build\lib\agent_cases.ps1"
$allCases = @(Get-SuiteCases $tcFile)   # samt Teil-Dateien <name>_<teil>.json, doppelte id wirft
$Id       = @($Id | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })   # ebenso -Id "a,b"
$cases    = @(if ($Id) { $allCases | Where-Object { $_.id -in $Id } } else { $allCases })
# Jede genannte id muss es geben: sonst liefe ein Tippfehler still als kleinerer, gruener Lauf.
$missing  = @(foreach ($one in $Id) { if ($one -notin @($allCases.id)) { $one } })
if ($missing.Count) { throw "Testfall nicht gefunden in infra_cases.json: $($missing -join ', ')." }
if (-not $cases) { throw "Keine Testfaelle in infra_cases.json." }
if ($ForceAbortId -and $ForceAbortId -notin @($cases.id)) { throw "-ForceAbortId $ForceAbortId ist nicht unter den ausgewaehlten Faellen." }

# Haengende Harness-Executions (Gate wartet) stoppen, nach dem Lauf und nach einem abgebrochenen Fall.
$infraHarnesses = @('agent.tool_load_context.test_harness','core.sub_load_config.test_harness','agent.tool_human_approval.test_harness')
function Clear-InfraHarnessLeftovers {
    foreach ($hName in $infraHarnesses) {
        $hId = $wfMap[$hName]
        if ($hId) {
            try { (Invoke-N8nGet "executions?workflowId=$hId&status=waiting&limit=20").data | ForEach-Object { Stop-Exec $_.id } } catch { }
        }
    }
}

# requires: ein Name oder eine Liste (z. B. ["mock_telegram","mock_llm"]); Punkt-Pfad = Feld im Block, nicht leer.
function Get-MissingRequirements($Case) {
    if (-not ($Case.PSObject.Properties['requires'] -and $Case.requires)) { return @() }
    foreach ($rq in @($Case.requires)) {
        $node = $substrateState
        foreach ($seg in ($rq -split '\.')) { $node = if ($node -and $node.PSObject.Properties[$seg]) { $node.$seg } else { $null } }
        if ([string]::IsNullOrEmpty([string]$node)) { $rq }
    }
}
function Format-RequirementHint([string[]]$Missing) {
    ($Missing | ForEach-Object {
        $blk = ($_ -split '\.')[0]
        ".\scripts\dev\enable_$blk.ps1" + $(if ($_ -ne $blk) { " (Feld '$_' leer - fuer mock_llm.cred_id: TEST_GOOGLE_API_KEY in .env)" } else { '' })
    }) -join ' + '
}

# Vorabpruefung ueber alle gewaehlten Faelle: fehlt ein Mock, nennt eine Meldung alle fehlenden auf einmal und der Lauf endet
# vor dem ersten Fall. Ohne sie scheiterte jeder betroffene Fall einzeln, und die Hinweise verteilten sich ueber die Ausgabe.
$missingAll = @($cases | ForEach-Object { Get-MissingRequirements $_ } | Sort-Object -Unique)
if ($missingAll.Count) {
    Write-Host "[FAIL] Vorbedingung '$($missingAll -join "', '")' fehlt im Substrat-State -- zuerst: $(Format-RequirementHint $missingAll)" -ForegroundColor Red
    exit 1
}

Write-Host ""
Write-Host "Infra Sub-Workflow Tests -- $($cases.Count) Testfall(e)"
Write-Host ("-" * 64)
$passed = 0; $failed = 0
$extraCases = 0

# Zeitgeber (nur im Voll-Lauf): kein Cron des Verbunds feuert von selbst, ausser eine Suite hat seinen Zeitplan per
# `config set` geaendert (Schalter SCHEDULE_QUIET_DEFAULTS, scripts/lib/test_install_env.ps1). Echter Weg: DB-Liste + n8n.
if (-not $Id) {
    $extraCases = 1
    Write-Host ""
    Write-Host "  [Zeitgeber] kein Zeitplan mit Standardwert feuert von selbst"
    try {
        $armed = @(Invoke-SqlViaTempFile -Container $conn.Container -Sql "SELECT value FROM core.config WHERE category = 'schedule' AND value IS DISTINCT FROM default_value;" -AsLines | Where-Object { $_ })
        $timers = @($wfList.data | Where-Object { $_.active } | ForEach-Object { $_.nodes } | Where-Object { $_.type -eq 'n8n-nodes-base.scheduleTrigger' })
        $leaks = @(Get-TestStackScheduleLeaks -Workflows $wfList.data -Armed $armed)
        if (-not $timers.Count) { $failed++; Write-Host "    [FAIL] kein Zeitgeber in den aktiven Workflows gefunden - der Fall pruefte nichts" -ForegroundColor Red }
        elseif ($leaks.Count) { $failed++; Write-Host "    [FAIL] feuert von selbst:`n      $($leaks -join "`n      ")" -ForegroundColor Red }
        else { $passed++; Write-Host "    [PASS] ($($timers.Count) Zeitgeber abgeschaltet oder gezielt scharf)" -ForegroundColor Green }
    } catch { $failed++; Write-CaseAbort -ErrorRecord $_ -CaseId 'Zeitgeber' -NoIdParam }
}

foreach ($tc in $cases) {
    try {
        Write-Host ""
        Write-Host "  [$($tc.id)] $($tc.name)"
        Write-Host "    Harness: $N8N_URL/webhook/$($tc.harness_path)  ->  $($tc.target_name)"
        Test-ForceAbort $tc.id $ForceAbortId

        $targetWfId = $wfMap[$tc.target_name]
        if (-not $targetWfId) {
            Write-Host "    [FAIL] Workflow '$($tc.target_name)' nicht gefunden (aktiv? build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset laufen lassen)." -ForegroundColor Red
            $failed++; continue
        }

        $missingReq = @(Get-MissingRequirements $tc)
        if ($missingReq.Count) {
            Write-Host "    [FAIL] Vorbedingung '$($missingReq -join "', '")' fehlt im Substrat-State -- zuerst: $(Format-RequirementHint $missingReq)" -ForegroundColor Red
            $failed++; continue
        }
        # mock_llm: der State-Block allein beweist nichts (das Laufzeit-Drop-in ueberlebt keinen Container-Neustart) ->
        # den tatsaechlichen Gateway-Upstream pruefen, sonst kostete dieser Gratis-Case echte Credits.
        if (@($tc.requires) -contains 'mock_llm') {
            try { Assert-LlmGatewayUpstream -Container $conn.Container -Expect mock }
            catch { Write-Host "    [FAIL] $($_.Exception.Message)" -ForegroundColor Red; $failed++; continue }
        }

        # agent_state: der Fall prueft einen Knoten hinter den Agenten-Toren (Core-first, Paket-Onboarding) -> Fixtures,
        # Pairing und abgeschlossenes Onboarding wie mock_route_test; sonst endet der Lauf am Core-first-Tor des frischen Substrats.
        if ($tc.PSObject.Properties['agent_state'] -and $tc.agent_state) {
            Initialize-AgentTestState -Container $conn.Container -RepoRoot $RepoRoot
            Set-TestHouseholdOnboarding -Container $conn.Container -Status 'completed'
            Set-TestPackageOnboarding -Container $conn.Container -Sections $null
        }

        $webhookUrl = "$N8N_URL/webhook/$($tc.harness_path)"
        $tStart     = (Get-Date).ToUniversalTime()
        $payload    = ($tc.body | ConvertTo-Json -Compress)
        if ($payload.Contains('__OWNER_CHAT_ID__')) {
            # Gepairter Owner-Sender wie mock_route_test/real_ingress_test (der frisch gebootstrappte Owner hat noch keine
            # telegram_user_id -> fn_resolve_sender found=false). Idempotent, daher je Case billig.
            Set-OwnerTelegramPairing -Container $conn.Container -Uid $PairedOwnerUid
            $payload = $payload.Replace('__OWNER_CHAT_ID__', "$PairedOwnerUid")
        }
        if ($tc.PSObject.Properties['chat_history'] -and $null -ne $tc.chat_history) {
            $sid = [string](($payload | ConvertFrom-Json).chat_id)
            Clear-ChatSessionMemory -Container $conn.Container -SessionId $sid
            Set-TestChatHistory -Container $conn.Container -SessionId $sid -ChatHistory $tc.chat_history
        }
        try {
            # Harness antwortet (responseMode=lastNode) erst nach Lauf-Ende -> POST blockiert;
            # Timeout ist kein Fehler (Polling unten uebernimmt).
            Invoke-RestMethod -Uri $webhookUrl -Method Post -Headers @{ $AuthHeader = $TEST_HARNESS_SECRET } `
                -TimeoutSec ($Timeout + 10) `
                -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null
        } catch {
            if (-not (Test-RestTimeout $_)) {
                Write-Host "    [FAIL] Webhook-POST fehlgeschlagen: $_" -ForegroundColor Red
                Write-Host "    DIAGNOSE: Harness aktiv? Secret korrekt? URL: $webhookUrl" -ForegroundColor Yellow
                $failed++; continue
            }
        }

        $ex = $null; $start = Get-Date
        while ($true) {
            $cand = Find-Exec $targetWfId $tStart
            if ($cand -and $cand.status -ne 'running' -and $cand.status -ne 'new') { $ex = Get-ExecDetail $cand.id; break }
            if (((Get-Date) - $start).TotalSeconds -ge $Timeout) {
                if ($cand) { Stop-Exec $cand.id; $ex = Get-ExecDetail $cand.id }
                break
            }
            Start-Sleep -Milliseconds 1000
        }
        if (-not $ex) {
            Write-Host "    [FAIL] Keine Execution gefunden fuer '$($tc.target_name)' (Timeout $Timeout s)." -ForegroundColor Red
            $failed++; continue
        }
        Write-Host "    Execution: id=$($ex.id)  status=$($ex.status)"

        $runData = $ex.data.resultData.runData
        $val     = Get-FieldValue $runData $tc.check_node $tc.check_field
        $valStr  = if ($null -eq $val) { '(null)' } else { [string]$val }
        if ($Verbose) {
            $preview = if ($valStr.Length -gt 150) { $valStr.Substring(0, 150) + '...' } else { $valStr }
            Write-Host "    $($tc.check_node).$($tc.check_field) = $preview" -ForegroundColor DarkGray
        }

        $errors = @()
        if ($tc.must_be_nonempty -eq $true) {
            if ($valStr -eq '(null)' -or [string]::IsNullOrWhiteSpace($valStr)) { $errors += 'Feld ist leer / null' }
        }
        if ($null -ne $tc.must_contain) {
            if ($valStr.IndexOf($tc.must_contain, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                $errors += "Enthaelt nicht: '$($tc.must_contain)'"
            }
        }
        if ($null -ne $tc.must_not_contain) {
            if ($valStr.IndexOf($tc.must_not_contain, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $errors += "Enthaelt unerwartet: '$($tc.must_not_contain)'"
            }
        }
        if ($null -ne $tc.must_equal) {
            if ($val -ne $tc.must_equal) { $errors += "Erwartet $($tc.must_equal), erhalten: $val" }
        }

        # Mehrfach-Leser: N verschiedene Dateien stehen im Vision-Request (Mock-LLM protokolliert Art + Hash je Datei-Block).
        if ($tc.PSObject.Properties['expect_llm_file_blocks']) {
            $withFiles = @(Get-MockLlmRequests -Container $conn.Container | Where-Object { @($_.file_blocks).Count -gt 0 })
            $distinct = if ($withFiles.Count) { @(@($withFiles[-1].file_blocks) | ForEach-Object { $_.sha } | Sort-Object -Unique).Count } else { 0 }
            if ($distinct -ne [int]$tc.expect_llm_file_blocks) { $errors += "Erwartet $($tc.expect_llm_file_blocks) verschiedene Dateien im Vision-Request, gefunden: $distinct" }
        }

        if ($errors.Count -eq 0) {
            $passed++
            Write-Host "    [PASS]" -ForegroundColor Green
        } else {
            $failed++
            foreach ($e in $errors) { Write-Host "    FEHLER: $e" -ForegroundColor Red }
            Write-Host "    [FAIL] $($tc.name)" -ForegroundColor Red
        }
        if ($ex.status -eq 'waiting') { Stop-Exec $ex.id }
    } catch {
        # Ausnahme im Fall = roter Fall, der Lauf geht weiter (Helfer in dev\test_n8n_state.ps1, Abschnitt Fall-Abbruch).
        $failed++
        Write-CaseAbort -ErrorRecord $_ -CaseId $tc.id -Cleanup { Clear-InfraHarnessLeftovers }
    }
}

Clear-InfraHarnessLeftovers
$failed += Assert-ForceAbortFired $ForceAbortId

Write-Host ""
Write-Host ("-" * 64)
Write-AbortedCases
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
Write-Host "$passed/$($cases.Count + $extraCases) Tests bestanden, $failed fehlgeschlagen." -ForegroundColor $color
Write-Host "Tipp: build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset ausfuehren falls Harnesses fehlen."
Write-Host ""
exit $failed
