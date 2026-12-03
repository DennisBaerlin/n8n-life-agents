#Requires -Version 7.6
# E2E-Write-Tests (Schema-Fidelity mit echten Writes, kein Mock).
# Feuert die Faelle aus tests\agent\finance\e2e_cases.json gegen den Finance-Agenten. Im Unterschied
# zu n8n_test.ps1 (Routing-Tier: das echte Gate wird ueber Mock-Telegram declined -> kein Write)
# wird hier das echte Send-and-Wait-Gate ueber Mock-Telegram approved -> der Write laeuft echt
# durch agent.fn_* in die DB. So wird verifiziert, dass das Agent-Payload Schema, Trigger und CHECKs
# tatsaechlich passiert. Der 'test_e2e'-chat_id-Prefix schaltet nur den Advisor/Monitor-Sentinel-Domain-Switch.
#
# Ablauf je Case: CLEAN -> optional setup_sql (Voraussetzungen per <pkg>.fn_*) -> Harness-POST ->
#   agent.finance-Execution bis success pollen -> verify_sql (read-only) ausfuehren -> Skalar gegen 'expect' pruefen;
#   jeder Case muss status=success enden (C3 negativ, C4 positiv).
#
# Cleanup (zweistufig):
#   - Pre-/Per-Case: vor jedem Case agent.fn_clear_e2e_data() -> isoliert den Case und raeumt
#     Reste eines zuvor abgestuerzten Laufs (das eigentliche Sicherheitsnetz; finally faengt keinen
#     harten Abbruch wie Ctrl+C/Prozess-Kill).
#   - Post-Flight: im finally-Block nach allen Cases (Best-Effort fuer den Normal-/Fehlerfall).
#   Geloescht wird nur ueber die geguardete agent.fn_clear_e2e_data() (Sentinel '__E2E__', Pre-/
#   Post-Assertion in der Function) -> kein unqualifizierter DELETE-Pfad.
#
# Concurrency-Grenze: fester '__E2E__'-Marker -> nur fuer sequentielle Single-User-Laeufe.
#   Parallele Laeufe wuerden kollidieren (Saldo-/COUNT-Drift).
#   agent.fn_clear_e2e_data(p_runid) kann run-scoped aufraeumen (test_fn_clear_e2e_data.sql), ist aber
#   nicht in die Agent-Namen verdrahtet: ein Run-ID-Token im agent-generierten Entitaetsnamen perturbiert
#   die LLM-Namensgebung (Agent nimmt den Token als kompletten Namen, laesst den beschreibenden Teil weg
#   -> verify_sql matcht nicht mehr). Gegen "loescht echte Daten" sichern die Cleanup-Guards der fn
#   (GUARD 1: jede Loesch-ID traegt den Marker; GUARD 2: keine Sentinel-Zeile bleibt); ein DB-Constraint,
#   der '__E2E__' verboete, ist nicht moeglich, weil die E2E-Writes durch denselben Prod-fn-Pfad laufen
#   und den Marker legitim erzeugen muessen.
#
# Usage:
#   .\scripts\e2e_test.ps1                 # alle E2E-Faelle
#   .\scripts\e2e_test.ps1 -Id e2e03       # nur einen Fall
#   .\scripts\e2e_test.ps1 -Id e2e03,e2e05 # genau diese Faelle (Reihenfolge der Fall-Datei), ein Lauf = ein Judge-Bundle
#   .\scripts\e2e_test.ps1 -Timeout 90     # Polling-Timeout (Default 75 s; Multi-Write dauert laenger)
#   .\scripts\e2e_test.ps1 -Verbose        # Agent-runData + Cleanup-Counts anzeigen
#
# Exit-Code = Anzahl fehlgeschlagener Tests.
# Abbruch-Absicherung wie n8n_test (-MaxCostUsd, -ForceAbortId, finally-Aufraeumen; lib/paid_guard.ps1).
# Voraussetzungen: Docker-Test-Verbund hochgefahren (scripts\dev\bootstrap_test_stack.ps1 — bringt
#   agent.finance + Harness + agent.fn_clear_e2e_data mit) + scripts\dev\enable_mock_telegram.ps1 (das Gate wird
#   ueber Mock-Telegram approved; Mock-LLM darf nicht aktiv sein, der Lauf kostet echte LLM-Credits);
#   .env: TEST_HARNESS_SECRET. N8N-Verbindung + Container-DB-Zugriff (verify/cleanup) kommen aus dem
#   Substrat-State, nicht aus Prod-.env.
param(
    [string[]]$Id,
    [int]$Timeout = 75,
    # Anderen Agenten testen (gleicher Harness-Mechanismus), z. B. den Advisor:
    #   -TargetWorkflow agent.finance_advisor -WebhookPath advisor-test -CasesFile tests\agent\finance\advisor_e2e_cases.json
    [string]$TargetWorkflow = 'agent.finance',
    [string]$WebhookPath = 'finance-test',
    [string]$CasesFile = 'tests\agent\finance\e2e_cases.json',
    [double]$MaxCostUsd = 10.0,   # haelt den Lauf vor dem naechsten Fall an (lib/paid_guard.ps1); 0 = aus
    [string]$ForceAbortId,        # wirft am Anfang dieses Falls: zeigt den Abbruch-Pfad, ohne dass ein Fall LLM-Kosten verursacht
    [switch]$Verbose
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot  = git -C $PSScriptRoot rev-parse --show-toplevel

# Die echten Writes und die Verifikation/Cleanup treffen dieselbe ephemere Instanz-DB ('n8n'),
# Zugriff ueber docker exec psql im Postgres-Container (Invoke-TestN8nPsql).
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
$WebhookUrl = "$N8N_URL/webhook/$WebhookPath"

# Der Write laeuft durch das echte Send-and-Wait-Gate, das ueber das abgefangene Mock-Telegram approved
# wird (Wait-ExecResolvingGates -Approve $true; ein Multi-Write-Lauf hat mehrere Gates -> alle approven).
# Kein Routing-/Gate-Zweig haengt am chat_id-Prefix `test_e2e`: er schaltet nur den Advisor/Monitor-Sentinel-
# Domain-Switch (__e2e_finance__/__e2e_monitor__) -> die echte Plan-/Trigger-Kette wird nie beruehrt.
# Finance isoliert ueber den __E2E__-Namens-Sentinel.
$state = Get-TestN8nState
if (-not $state.mock_telegram) { throw "Mock-Telegram nicht aktiv (fuer die Gate-Approve-Mechanik noetig). Zuerst: .\scripts\dev\enable_mock_telegram.ps1" }
# Echte Claude-Antworten noetig (Gateway-Upstream = API, nicht Mock); Start-Marke fuer die Kostenuebersicht.
Assert-LlmGatewayUpstream -Container $Container -Expect real
$llmCursor = Get-LlmUsageCursor -Container $Container
. "$PSScriptRoot\lib\paid_guard.ps1"
. "$PSScriptRoot\lib\next_step_marker.ps1"
. "$PSScriptRoot\lib\choices_marker.ps1"
$llmPrices = Get-LlmPriceTable -RepoRoot $RepoRoot

# Cleanup nur ueber die geguardete Function (in der Container-DB). Wirft bei Guard-Verletzung.
function Invoke-Clean {
    $res = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-t', '-A', '-c', 'SELECT agent.fn_clear_e2e_data();')
    if ($res.Code -ne 0) { throw "Cleanup (fn_clear_e2e_data) fehlgeschlagen: $(($res.Output | Where-Object { $_ }) -join ' ')" }
    if ($Verbose) { Write-Host "      clean: $(($res.Output | Where-Object { $_ -is [string] -and $_ }) -join ' ')" -ForegroundColor DarkGray }
}
# Verify ist read-only (versehentliche Writes brechen ab). Der SET-Befehl gibt keine Zeile aus; der SELECT-Wert steht am Ende -> -Last 1.
function Invoke-Verify([string]$Sql) {
    $res = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-t', '-A', '-c', "SET default_transaction_read_only = on; $Sql")
    if ($res.Code -ne 0) { throw "verify_sql fehlgeschlagen: $(($res.Output | Where-Object { $_ }) -join ' ')" }
    $val = ($res.Output | Where-Object { $_ -is [string] -and $_ -ne '' } | Select-Object -Last 1)
    $n = 0
    if ([int]::TryParse(("$val").Trim(), [ref]$n)) { return $n }
    return $null
}

Write-Host "Suche Workflows ($TargetWorkflow + $TargetWorkflow.test_harness) ..."
$wfList   = Get-N8nWorkflows
$financeWf = $wfList.data | Where-Object { $_.name -eq $TargetWorkflow } | Select-Object -First 1
$harnessWf = $wfList.data | Where-Object { $_.name -eq "$TargetWorkflow.test_harness" } | Select-Object -First 1
if (-not $financeWf) { throw "Workflow '$TargetWorkflow' nicht gefunden." }
if (-not $harnessWf) { throw "Workflow '$TargetWorkflow.test_harness' nicht gefunden (build.ps1 -Only '*test_harness*' -> bootstrap_test_stack.ps1 -Reset)." }
$FinanceWfId = $financeWf.id
if (-not $harnessWf.active) { Write-Host "  [WARN] Harness INAKTIV -> Webhook nicht registriert (Harness bauen + pushen)." -ForegroundColor Yellow }

$AgentNodeName = $null
$wfDef = Invoke-N8nGet "workflows/$FinanceWfId"
foreach ($node in $wfDef.nodes) { if ($node.type -match 'langchain.agent') { $AgentNodeName = $node.name; break } }
if (-not $AgentNodeName) { throw "Kein AI-Agent-Node (langchain.agent) in '$TargetWorkflow' gefunden." }

$tcFile   = if ([System.IO.Path]::IsPathRooted($CasesFile)) { $CasesFile } else { Join-Path $RepoRoot $CasesFile }
. "$PSScriptRoot\build\lib\agent_cases.ps1"
$allCases = @(Get-SuiteCases $tcFile)   # samt Teil-Dateien <name>_<teil>.json, doppelte id wirft
$cases    = @(Select-SuiteCases -Cases $allCases -Id $Id)   # wirft vor dem ersten bezahlten Fall, wenn eine Id fehlt
. "$PSScriptRoot\lib\date_placeholder.ps1"
$cases    = @($cases | ForEach-Object { Resolve-DatePlaceholderDeep -Obj $_ })   # {{date:+30d@2}} in task/Erwartung aufloesen
if (-not $cases) { throw "Fall-Datei '$CasesFile' enthaelt keinen Fall." }
if ($ForceAbortId -and $ForceAbortId -notin @($cases.id)) { throw "-ForceAbortId $ForceAbortId ist nicht unter den ausgewaehlten Faellen." }

Write-Host ""
Write-Host "E2E-Write-Tests (Tier 5) -- $($cases.Count) Fall(e)  ECHTE Writes  (Webhook: $WebhookUrl)"
Write-Host ("-" * 64)
Write-Host "WARNUNG: schreibt echt in die Test-Instanz-DB ($Container:n8n, Sentinel '__E2E__', Cleanup pro Case + finally)." -ForegroundColor Yellow

# Test-Identitaets-Riegel: bricht vor dem ersten (teuren) LLM-Call ab, falls der Substrat-Owner nicht
# der fiktive Golden-Owner 'Erika' ist -> die e2e-Faelle erfassen Konten fuer 'Erika'; ein abweichender
# (evtl. echter) Owner laesst jeden Create-Fall scheitern und verbrennt die Suite.
Assert-GoldenHousehold -Container $Container

# Dieselbe Vorbereitung wie n8n_test/mock_route_test (Initialize-AgentTestState: Owner pairen + Fixture-Seed,
# idempotent). Einzelne Write-Faelle brauchen Referenzdaten der Fixtures (me01: EUR/CLP-Kurs in finance.fx_rates);
# ohne Seed haengt das Ergebnis davon ab, ob vorher ein anderer Treiber lief. Die Sentinel-Verifikation zaehlt nur __E2E__-Zeilen.
Initialize-AgentTestState -Container $Container -RepoRoot $RepoRoot

# Das Core-first-Gate am Paket-Agent-Eingang (finance/advisor) blockt jeden Write vor dem echten Schreiben,
# solange das Core-Onboarding (Haushalt) nicht 'completed' ist -> einmalig das Onboarding der Container-DB
# (Haushalt + jedes Paket, ueber die <pkg>.onboarding_state-Konvention) auf 'completed' ziehen.
# fn_clear_e2e_data bleibt reines Cleanup.
$obSeed = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c',
    'DO $$ DECLARE v text; BEGIN UPDATE agent.guide_onboarding_state SET status=''completed'' WHERE status<>''completed''; FOR v IN SELECT DISTINCT package FROM core.schema_version WHERE package<>''core'' LOOP IF to_regclass(format(''%I.onboarding_state'', v)) IS NOT NULL THEN EXECUTE format(''UPDATE %I.onboarding_state SET status=%L WHERE status<>%L'', v, ''completed'', ''completed''); END IF; END LOOP; END $$;')
if ($obSeed.Code -ne 0) { throw "Onboarding-Seed (Core-first-Gate) fehlgeschlagen: $(($obSeed.Output | Where-Object { $_ }) -join ' ')" }

$passed = 0; $failed = 0; $judgeBundle = @()
Clear-JudgeBundle -RepoRoot $RepoRoot
$completed = $false

try {
    foreach ($tc in $cases) {
        if (Test-RunCostExceeded -Container $Container -Cursor $llmCursor -Prices $llmPrices -MaxCostUsd $MaxCostUsd) { $failed++; break }
        try {   # Ausnahme in einem Fall = roter Fall, der Lauf geht weiter (catch am Schleifenende, Muster: test_n8n_state.ps1 *Fall-Abbruch*)
        Test-ForceAbort $tc.id $ForceAbortId
        Write-Host ""
        Write-Host "  [$($tc.id)] $($tc.name)"
        Write-Host "    Task: '$($tc.task)'"

        Invoke-Clean
        $tdErr = Complete-TestCaseTeardown -Container $Container
        if ($tdErr) { Write-Host "    [FAIL] $tdErr" -ForegroundColor Red; $failed++ }
        Register-TestCaseTeardown $tc
        if ($tc.PSObject.Properties['setup_sql'] -and $tc.setup_sql) {
            try { Invoke-TestCaseSetup -Container $Container -Sql ([string]$tc.setup_sql) -Precondition ([string]$tc.precondition_sql) }
            catch { Write-Host "    [FAIL] Vorbereitung: $_" -ForegroundColor Red; $failed++; continue }
        }

        # timeout_s je Case fuer langsame Multi-Write-/Advisor-Cases.
        $caseTimeout = if ($tc.PSObject.Properties['timeout_s'] -and $tc.timeout_s) { [int]$tc.timeout_s } else { $Timeout }
        # Die test_e2e…-chat_id ist je Case fest -> ohne Leeren saehe der Agent die Turns frueherer Laeufe.
        Clear-ChatSessionMemory -Container $Container -SessionId ([string]$tc.chat_id)
        Clear-MockTelegramRequests -Container $Container
        $base = Get-MaxExecId -WfId $FinanceWfId -BridgeUrl $N8N_URL -ApiKey $N8N_API_KEY
        $payload = @{ task = $tc.task; chat_id = $tc.chat_id; call_depth = 0 } | ConvertTo-Json -Compress
        try {
            Invoke-RestMethod -Uri $WebhookUrl -Method Post -Headers @{ $AuthHeader = $TEST_HARNESS_SECRET } `
                -TimeoutSec 8 `
                -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null
        } catch {
            if (-not (Test-RestTimeout $_)) {
                Write-Host "    [FAIL] Webhook-POST fehlgeschlagen: $_" -ForegroundColor Red
                $failed++; continue
            }
        }

        # adjust {text, changes}: die erste Karte mit "Anpassen" beantworten, dann text als Folge-Nachricht im selben Chat; die zweite Karte wird
        # bestaetigt, und ihre Zeilen duerfen sich nur in den Feldern changes (Katalog-Keys) von der ersten unterscheiden (Compare-AdjustedCard).
        # Die Suite liest die Text-Fassung (Initialize-AgentTestState schaltet Bilder aus); der Wortlaut des Modells zaehlt nicht.
        $cards = { @(Get-MockTelegramRequests -Container $Container | Where-Object { $_.method -eq 'sendMessage' -and ($_.body.reply_markup | ConvertTo-Json -Depth 8 -Compress) -match 'hitl:' } | ForEach-Object { ConvertFrom-TgEscaped ([string]$_.body.text) }) }
        $adjustProblem = ''
        foreach ($choice in @($(if ($tc.adjust) { 'e' }), '')) {
            if ($null -eq $choice) { continue }
            # Execution zum Terminalstatus treiben, jedes Gate approven (bzw. bei adjust zuerst die eine Karte anpassen).
            $ex = Wait-ExecResolvingGates -WfId $FinanceWfId -AfterId $base -Approve $true -Choice $choice -Container $Container -BridgeUrl $N8N_URL -ApiKey $N8N_API_KEY -TimeoutSec $caseTimeout
            if ($choice -ne 'e') { break }
            $first = @(& $cards) | Select-Object -Last 1
            if (-not $first -or -not $ex) { $adjustProblem = 'erste Karte oder ihr Lauf fehlt'; break }
            Clear-MockTelegramRequests -Container $Container   # sonst tippte der zweite Durchgang die geschlossene erste Karte noch einmal an
            $base = [int]$ex.id   # der Folge-Lauf liegt dahinter
            $payload = @{ task = [string]$tc.adjust.text; chat_id = $tc.chat_id; call_depth = 0 } | ConvertTo-Json -Compress
            try { Invoke-RestMethod -Uri $WebhookUrl -Method Post -Headers @{ $AuthHeader = $TEST_HARNESS_SECRET } -TimeoutSec 8 -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null }
            catch { if (-not (Test-RestTimeout $_)) { $adjustProblem = "Folge-Nachricht nicht gesendet: $_"; break } }
        }
        if ($tc.adjust -and -not $adjustProblem) {
            $second = @(& $cards | Where-Object { $_ -ne $first }) | Select-Object -Last 1
            $adjustProblem = Compare-AdjustedCard $first $second @($tc.adjust.changes | ForEach-Object { Get-CatalogText ([string]$_) 'de' })
        }
        if (-not $ex) { Write-Host "    [FAIL] Keine agent.finance-Execution gefunden (Timeout $caseTimeout s)." -ForegroundColor Red; $failed++; continue }
        $cardDecision = Get-ResolvedCardDecision   # sofort lesen: der naechste Wait-Aufruf ueberschreibt ihn
        Write-Host "    Execution: id=$($ex.id)  status=$($ex.status)"
        if ($ex.status -eq 'waiting') { Stop-Exec $ex.id }   # sollte nach Approve nicht passieren

        $actual = Invoke-Verify $tc.verify_sql
        $exp    = [int]$tc.expect
        $kind   = if ($tc.is_negative) { 'NEG' } else { 'POS' }
        Write-Host "    Verify ($kind): erwartet=$exp  erhalten=$actual"

        # Strenger Verify: deklariert der Case sentinel_accounts, muss die Gesamtzahl angelegter '__E2E__'-Konten
        # exakt stimmen. Faengt unter-spezifizierte Skalar-Verifies (z. B. OR-count == 2 spurious erfuellt)
        # und vom Agenten angelegte Streu-/Extra-Konten, die verify_sql nicht sieht.
        $strictOk = $true
        if ($null -ne $tc.sentinel_accounts) {
            $sentCnt = Invoke-Verify "SELECT count(*) FROM finance.accounts WHERE name LIKE '\_\_E2E\_\_%';"
            $sentExp = [int]$tc.sentinel_accounts
            if ($sentCnt -ne $sentExp) {
                $strictOk = $false
                Write-Host "    STRICT FAIL: Sentinel-Konten erwartet=$sentExp erhalten=$sentCnt (Streu-/Extra-Konto?)" -ForegroundColor Red
            } else {
                Write-Host "    Strict: Sentinel-Konten=$sentCnt (==erwartet)" -ForegroundColor DarkGreen
            }
        }

        if ($adjustProblem) { $strictOk = $false; Write-Host "    ANPASSEN FAIL: $adjustProblem" -ForegroundColor Red }
        # C3: Negativ-Case muss graceful ablehnen ({ok:false} als Daten) -> Execution endet 'success'.
        # status=error/canceled bedeutet, die fn hat ge-RAISEt (oder ein Crash) statt strukturiert
        # abzulehnen -> ein "silent crash" waere sonst von einem echten Guard ununterscheidbar.
        if ($tc.is_negative -and $ex.status -ne 'success') {
            $strictOk = $false
            Write-Host "    C3 FAIL: Negativ-Case endete status=$($ex.status) (erwartet 'success' = graceful {ok:false}); moeglicher silent crash statt sauberem Guard." -ForegroundColor Red
        }
        # C4: auch ein positiver Case muss 'success' enden. status=error trotz korrekter Daten heisst: der
        # Nutzer bekaeme eine Fehlermeldung statt einer Antwort (z. B. maxIterations nach allen Writes).
        if (-not $tc.is_negative -and $ex.status -ne 'success') {
            $strictOk = $false
            Write-Host "    C4 FAIL: Lauf endete status=$($ex.status) - der Nutzer bekaeme eine Fehlermeldung statt einer Antwort." -ForegroundColor Red
        }

        if ($actual -eq $exp -and $strictOk) {
            $passed++; Write-Host "    [PASS]" -ForegroundColor Green
            if ($Verbose) { Write-Host "    runData: $(Format-AgentRunData $ex.data.resultData.runData $AgentNodeName)" -ForegroundColor DarkGray }
        } else {
            $failed++
            Write-Host "    [FAIL] $($tc.name)" -ForegroundColor Red
            Write-Host "    --- AI-Agent runData (Diagnose) ---" -ForegroundColor Yellow
            Write-Host "    $(Format-AgentRunData $ex.data.resultData.runData $AgentNodeName)" -ForegroundColor Yellow
            Write-Host "    -----------------------------------" -ForegroundColor Yellow
        }        # Optional expected_behavior: die Antwort NACH der zugestimmten Karte geht an den Bewerter (judge_eval.ps1). Nur hier
        # sieht ein Bewerter, was der Nutzer nach einem echten Write liest; die Routing-Stufe lehnt jede Karte ab.
        if ($tc.PSObject.Properties['expected_behavior'] -and $tc.expected_behavior) {
            $rd = $ex.data.resultData.runData
            $calls = @(Get-ToolCall $rd $AgentNodeName)
            $wCalls = @($calls | Where-Object { Test-IsWriteTool $_.tool })
            # Wie im Relay: Markerzeilen NEXT_STEP, CHOICES und HANDOVER aus dem Text, die Antwort-Knoepfe gehen als eigenes Feld an den Bewerter.
            $e2eChoices = Split-ChoicesMarker (Split-NextStepMarker (Split-HandoverMarker (Get-AgentOutput $rd $AgentNodeName)).text).text
            $judgeBundle += [ordered]@{
                id = $tc.id; name = $tc.name; task = $tc.task
                expected_behavior = $tc.expected_behavior; expected_tool = $tc.expected_tool
                det_pass = ($actual -eq $exp -and $strictOk); card_decision = $cardDecision
                actual_tool = $(if ($wCalls.Count) { $wCalls[0].tool } else { $null })
                actual_tool_input = (@($wCalls | ForEach-Object { $_.input }) -join "`n")
                actual_tool_output = (Get-ReadToolOutput $rd -Write -PerCall 12000 -Total 24000)
                read_tools = (@($calls | Where-Object { -not (Test-IsWriteTool $_.tool) } | ForEach-Object { $_.tool } | Select-Object -Unique) -join ', ')
                read_tool_outputs = (Get-ReadToolOutput $rd)
                actual_output = $e2eChoices.text
                answer_buttons = (@($e2eChoices.options) | ForEach-Object { "[$_]" }) -join ' '
            }
            Write-Host "    [JUDGE] Antwort nach der Karte zur AI-Bewertung vorgemerkt" -ForegroundColor Cyan
        }

        } catch {
            $failed++
            Write-CaseAbort -ErrorRecord $_ -CaseId $tc.id -Cleanup { Invoke-PaidRunCleanup -Container $Container -WorkflowId @($wfDef.id); Invoke-Clean }
        }
    }
    $completed = $true
}
finally {
    # Post-Flight-Cleanup (Best-Effort; Pre-/Per-Case-Clean ist das eigentliche Netz gegen harte Abbrueche)
    Write-Host ""
    Write-Host "Post-Flight-Cleanup ..."
    try { Invoke-Clean } catch { Write-Host "  [WARN] Post-Flight-Cleanup: $_" -ForegroundColor Yellow }
    $tdErr = Complete-TestCaseTeardown -Container $Container
    if ($tdErr) { Write-Host "  [FAIL] $tdErr" -ForegroundColor Red; $failed++ }

    $hWfId = try { ((Get-N8nWorkflows).data | Where-Object { $_.name -eq "$TargetWorkflow.test_harness" } | Select-Object -First 1).id } catch { $null }
    Invoke-PaidRunCleanup -Container $Container -WorkflowId @($wfDef.id, $hWfId)
    if (-not $completed) { Write-LlmCostReport -Usage (Get-LlmUsage -Container $Container -AfterCursor $llmCursor) -Label 'e2e_test (abgebrochen)' -RepoRoot $RepoRoot }
}

Write-AbortedCases
$failed += Assert-ForceAbortFired $ForceAbortId
Write-Host ""
Write-Host ("-" * 64)
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
Write-Host "$passed/$($cases.Count) E2E-Tests bestanden, $failed fehlgeschlagen." -ForegroundColor $color
if ($judgeBundle.Count -gt 0) { Write-JudgeBundle -Entries $judgeBundle -RepoRoot $RepoRoot -Suite "e2e_test-$([System.IO.Path]::GetFileNameWithoutExtension($CasesFile))" }
Write-LlmCostReport -Usage (Get-LlmUsage -Container $Container -AfterCursor $llmCursor) -Label 'e2e_test' -RepoRoot $RepoRoot
Write-Host ""

exit $failed
