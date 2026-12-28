#Requires -Version 7.6
# real_ingress_test.ps1 — deterministischer, gratis Real-Ingress-Test.
# Anders als die uebrigen Tier-Harnesses (orch/finance/... feuern an einem Test-Webhook vorbei am
# echten Eingang) feuert dieser Treiber ein Telegram-foermiges Update mit numerischer chat_id an den
# echten Telegram-Trigger-Webhook des Orchestrators (Produktivpfad) und prueft die Execution.
#
# Damit sind diese Vertraege ueber den echten Eingang bewiesen:
#   (1) chat_id number->string: produktiv kommt eine Zahl; das String()-Wrapping im Orchestrator
#       ist verankert; ri01 verifiziert, dass die
#       Sub-Agent-Execution (agent.finance) chat_id als JSON-String erhaelt (PowerShell-Typ-Check).
#   (2) HITL-Format-Vertrag: ri02 treibt ueber den echten Eingang ein finance-Write-Tool bis ins
#       echte Send-and-Wait-Gate, faengt die Nachricht im Mock-Telegram ab und loest sie ueber die
#       signierte Resume-URL auf (= Format-/Signatur-Vertrag).
#   (3) Sender-Gate: ri03 (ungepairter Sender) muss still in den Knock-Pfad laufen (Knoten 'Knock throttle', Owner-Notiz, kein Ack),
#       nicht zum Agenten.
#   (4) Eingangs-Geheimnis je Instanz: vor allen Faellen muss die Repo-Route des Triggers 404 und das aus dem Repo ableitbare
#       Secret auf der Live-Route 403 liefern, sonst Abbruch.
#
# Gratis + deterministisch: kombiniert mit enable_mock_llm (Claude-Stub) + enable_mock_telegram
# spricht der ganze Real-Ingress-Pfad mit Mocks (kein echtes Modell, kein echtes Telegram) -> eigener
# Tier wie mock_route_test, nicht vom PreToolUse-deny-Hook erfasst.
#
# Routing-Asserts sind deterministisch aus dem Execution-Log (kein LLM-Judge fuers Routing).
#
# Service-Nachricht (node_ran): message_extra = Felder statt Text (pinned_message), from_is_bot = Absender ist ein Bot.
# Mehrere Zuege (node_ran): before = fruehere Nachrichten, die vorher ohne Gedaechtnis-Leeren durch den echten Eingang gehen;
# expect_task_contains = Teiltexte, die in der JSON-Ausgabe von expected_node (Sub-Zweig) stehen muessen.
# Fall-Felder fuer den naechsten Schritt (node_ran): expect_next_button = genau eine Tastatur an chat_id mit dem callback des
# aktuellen Schritts (core.fn_get_next_step, Reihenfolge Get-NextStepOrder); forbid_keyboard = keine Tastatur an chat_id;
# cards = on|off (Bild-Maler), expect_photos (Bild-Karten): scripts/dev/lib/card_case_checks.ps1. as_child = die Fixture-Person lisa (child) traegt nur fuer diesen Fall die Telegram-id 880055201; fail_tg (Felder: Set-MockTelegramFail)
# = Mock-Telegram lehnt diese Methode fuer die Dauer des Falls ab (markup = nur Aufrufe mit Knopf); expected_not_ran (Sub-Zweig) = Knoten, die in der Sub-Execution nicht laufen duerfen. Die Vorschlags-Merker werden zu Beginn jedes Laufs geleert.
# Felder bei offener Karte (kind hitl): probe_card_open = zweite Nachricht in denselben Chat; expect_probe_text = Katalog-Schluessel (core, de)
# der Antwort darauf; probe_entry_open = die Person hat waehrend des Falls einen frisch beanspruchten vereinbarten Eintrag. Ebenfalls bei kind hitl: card_picture (Karte als Bild statt Text-Fassung), gate_decision adjust (Knopf Anpassen), pre_sql vor dem Update, check_sql nach dem Lauf (muss genau t liefern), post_sql danach (auch bei Rot); scheitert check_sql, druckt der Treiber diag_sql und die Knoten-Ausgaben des juengsten Laufs von diag_wf (Workflow-Name).
#
# Voraussetzung: laufendes Substrat + enable_mock_llm.ps1 + enable_mock_telegram.ps1 liefen. Faelle: tests/agent/core/real_ingress_cases.json.
# Seiteneffekte in der Substrat-DB: Fixture-Seed (tests/fixtures/util_seed_test_fixtures.sql), Telegram-id und Sprache der family-Personen,
# Fall-Vorbereitungen (core.config cron_enable, agent.access_blocks, KI-Pause-Tabellen); leert Karten-Sperre, Thinking-Lease und Vorschlags-Merker.
# Usage:  .\scripts\dev\real_ingress_test.ps1 [-Id ri01,ri02] [-Shard 2/3] [-Timeout 90] [-Verbose]   (-Shard: Select-TestShard, test_common.ps1)
#         -ForceAbortId ri01 = wirft am Anfang dieses Falls eine Ausnahme (zeigt den Abbruch-Pfad, ohne auf echte Last zu warten).
# Exit-Code = Anzahl Fehler.
param(
    [string[]]$Id,
    [string]$Shard,
    [int]$Timeout = 90,
    [string]$ForceAbortId,
    [switch]$Verbose
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

# Kein .env-Load (anders als hitl_gate_test/mock_route_test): der echte Telegram-Ingress nimmt keine
# .env-Werte (kein TEST_HARNESS_SECRET) — die Webhook-URL + der Secret-Token werden zur Laufzeit aus dem
# Orchestrator-Workflow abgeleitet; Verbindung kommt aus dem Substrat-State.
. "$PSScriptRoot\test_n8n_state.ps1"
. "$PSScriptRoot\lib\card_case_checks.ps1"   # Set-TestCardRenderer, Test-CasePhotos (Bild-Karten-Faelle)
. "$PSScriptRoot\lib\run_outcome_checks.ps1"   # node_ran: expected_status, expected_error, expected_node_runs (Selbst-Assert beim Laden)
$conn      = Get-TestN8nConnection
$N8nUrl    = $conn.Url
$ApiKey    = $conn.ApiKey
$Container = $conn.Container
$Headers   = @{ 'X-N8N-API-KEY' = $ApiKey }

# --- Beide Mocks muessen aktiv sein (State-Bloecke) --------------------------------------------------
$state = Get-TestN8nState
if (-not $state.mock_llm) {
    throw "Mock-LLM nicht aktiv (kein mock_llm-Block im State). Zuerst: .\scripts\dev\enable_mock_llm.ps1"
}
if (-not $state.mock_telegram) {
    throw "Mock-Telegram nicht aktiv (kein mock_telegram-Block im State). Zuerst: .\scripts\dev\enable_mock_telegram.ps1"
}
# Tatsaechlichen Gateway-Upstream pruefen (das Laufzeit-Drop-in ueberlebt keinen Container-Neustart) — sonst Credits.
Assert-LlmGatewayUpstream -Container $Container -Expect mock

# Takt der Wait-*Exec*-Schleifen: reiner HTTP-Abruf (ms) -> kurz; Polls ueber docker exec (~0,2 s) bleiben langsamer.
$ApiPollMs = 300
# Auf die neue Execution (id > $AfterId) warten und dann auf einen Terminalstatus (success/error).
# Nur fuer Faelle mit genau einer neuen Execution des Workflows: die Listen-API blendet laufende Executions aus
# (n8n executions.public.controller: excludeRunning, solange kein status=running gefiltert wird) -> "kleinste
# sichtbare id" waere sonst eine spaetere, schon fertige (z. B. die Probe statt des Hauptlaufs).
# Mehrere neue Executions -> die eigene per id bestimmen und Wait-ExecTerminal nutzen.
function Wait-NewExecTerminal([string]$WfId, [int]$AfterId, [int]$TimeoutSec) {
    $start = Get-Date; $cand = $null
    while ($true) {
        try {
            $list = (Invoke-N8nGet "executions?workflowId=$WfId&limit=20").data
            $cand = $list | Where-Object { [int]$_.id -gt $AfterId } | Sort-Object { [int]$_.id } | Select-Object -First 1
        } catch { $cand = $null }
        if ($cand -and $cand.status -ne 'running' -and $cand.status -ne 'new' -and $cand.status -ne 'waiting') {
            return Get-ExecDetail $cand.id
        }
        if (((Get-Date) - $start).TotalSeconds -ge $TimeoutSec) {
            if ($cand) { return Get-ExecDetail $cand.id } else { return $null }
        }
        Start-Sleep -Milliseconds $ApiPollMs
    }
}
# Auf eine bekannte Execution warten (Einzel-GET sieht auch laufende); liefert das Detail (bei Timeout den letzten Stand).
function Wait-ExecTerminal([string]$ExecId, [int]$TimeoutSec) {
    $start = Get-Date
    while ($true) {
        $e = $null; try { $e = Invoke-N8nGet "executions/$ExecId" } catch { }
        $done = $e -and $e.status -notin @('running', 'new', 'waiting', 'unknown')
        if ($done -or ((Get-Date) - $start).TotalSeconds -ge $TimeoutSec) { return $(try { Get-ExecDetail $ExecId } catch { $null }) }
        Start-Sleep -Milliseconds $ApiPollMs
    }
}
# Wurzel-Execution einer Sub-Execution: der parentExecution-Kette nach oben folgen (Gate -> Tool -> Agent -> Vermittler
# -> Orchestrator). Liefert @{ Id; WorkflowId } der obersten Execution.
function Get-ExecRoot([string]$ExecId) {
    $id = $ExecId; $wf = $null
    for ($hop = 0; $hop -lt 10; $hop++) {
        $d = Get-ExecDetail $id
        $wf = $d.workflowId
        $parent = $null; try { $parent = $d.data.parentExecution.executionId } catch { }
        if (-not $parent) { break }
        $id = "$parent"
    }
    return @{ Id = [int]$id; WorkflowId = $wf }
}
# Tool-/Knoten-Namen, die im Orchestrator-runData ausgefuehrt wurden (Top-Level-Knoten).
function Get-RunNodes([object]$Exec) {
    $rd = $null; try { $rd = $Exec.data.resultData.runData } catch { }
    if (-not $rd) { return @() }
    return @($rd.PSObject.Properties.Name)
}

# Ausgabe (main-json aller Items, alle Runs) eines Knotens als ein JSON-String — fuer expected_output_contains.
function Get-NodeOutputText([object]$Exec, [string]$Node) {
    $runs = $null; try { $runs = $Exec.data.resultData.runData.$Node } catch { }
    if (-not $runs) { return '' }
    $items = @(foreach ($r in @($runs)) { foreach ($out in @($r.data.main)) { foreach ($it in @($out)) { if ($it) { $it.json } } } })
    return ($items | ConvertTo-Json -Depth 20 -Compress)
}

# --- Echten Telegram-Trigger-Webhook des Orchestrators aufloesen (robust gegen Rebuild) -------------
$wfList = Get-N8nWorkflows
$orchWf = $wfList.data | Where-Object { $_.name -eq 'agent.orchestrator.main_route' } | Select-Object -First 1
if (-not $orchWf) { throw "Workflow 'agent.orchestrator.main_route' nicht gefunden (Substrat deployt?)." }
$OrchWfId = $orchWf.id
$dispatchWfId = ($wfList.data | Where-Object { $_.name -eq 'agent.sub_dispatch_agent' } | Select-Object -First 1).id
# Reste der Karte-offen-Sperre (gestoppte Laeufe frueherer Suiten) wuerden jeden Fall in 'Reply card open'
# laufen lassen -> vorab leeren (und am Ende erneut).
Clear-HitlPending -Container $Container
Clear-ThinkingLease -Container $Container; Set-TestCardPicture -Container $Container -Value false
$orchDetail = Invoke-N8nGet "workflows/$OrchWfId"
$tgTrigger = $orchDetail.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.telegramTrigger' } | Select-Object -First 1
if (-not $tgTrigger -or -not $tgTrigger.webhookId) { throw "Telegram-Trigger-Node (mit webhookId) im Orchestrator nicht gefunden." }
# n8n registriert die Produktiv-URL als {webhookId}/webhook (verifiziert ueber webhook_entity).
$IngressUrl = "$N8nUrl/webhook/$($tgTrigger.webhookId)/webhook"
# Der Telegram-Trigger validiert den Header X-Telegram-Bot-Api-Secret-Token gegen `{workflowId}_{nodeId}`
# (n8n GenericFunctions.getSecretToken, non-[A-Za-z0-9_-] gestrippt) — den Wert setzt n8n beim Aktivieren
# als setWebhook(secret_token). Ohne Header: 403 "Provided secret is not valid". So bleibt der Pfad echt.
$IngressSecret = ("{0}_{1}" -f $OrchWfId, $tgTrigger.id) -replace '[^a-zA-Z0-9_\-]+', ''
if ($Verbose) { Write-Host "  Ingress: $IngressUrl" -ForegroundColor DarkGray }

# --- Eingangs-Geheimnis je Instanz -------------------------------------------------------
# Der Deploy ersetzt id + webhookId des Triggers aus INGRESS_ID_KEY (deploy_workflows.sh). Die Repo-Werte sind
# oeffentlich -> sie duerfen live nicht gelten: alte Route = 404 (nicht registriert), echte Route mit dem aus dem Repo
# ableitbaren Secret = 403. Ein Treffer hier = Update-Faelschung von aussen moeglich -> harter Abbruch.
$repoOrchFile = Get-ChildItem (Join-Path $RepoRoot 'packages\core\workflows') -Filter '*-agent.orchestrator.main_route.json' | Select-Object -First 1
$repoTrig = ([System.IO.File]::ReadAllText($repoOrchFile.FullName, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json).nodes |
    Where-Object { $_.type -eq 'n8n-nodes-base.telegramTrigger' } | Select-Object -First 1
if ($repoTrig.id -eq $tgTrigger.id -or $repoTrig.webhookId -eq $tgTrigger.webhookId) {
    throw "Eingangs-ids live = Repo-Werte (oeffentlich ableitbar) — deploy_workflows hat sie nicht je Instanz ersetzt."
}
function Get-IngressStatus([string]$Url, [string]$Secret) {
    try {
        $r = Invoke-WebRequest -Uri $Url -Method Post -UseBasicParsing -ContentType 'application/json' `
            -Headers @{ 'X-Telegram-Bot-Api-Secret-Token' = $Secret } -Body '{"update_id":1}' -TimeoutSec 15
        return [int]$r.StatusCode
    } catch { if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode } ; return -1 }
}
$repoSecret = ("{0}_{1}" -f $OrchWfId, $repoTrig.id) -replace '[^a-zA-Z0-9_\-]+', ''
$stOldRoute = Get-IngressStatus "$N8nUrl/webhook/$($repoTrig.webhookId)/webhook" $repoSecret
$stOldSecret = Get-IngressStatus $IngressUrl $repoSecret
if ($stOldRoute -ne 404 -or $stOldSecret -ne 403) {
    throw "Eingangs-Geheimnis: Repo-Route liefert $stOldRoute (erwartet 404), Repo-Secret auf der Live-Route $stOldSecret (erwartet 403)."
}
Write-Host "  Eingangs-Geheimnis je Instanz: Repo-Route 404, Repo-Secret 403 [PASS]" -ForegroundColor Green

# Finance-Sub-Workflow + dessen Trigger-Node-Name (fuer den chat_id-Typ-Check in ri01).
$finWf = $wfList.data | Where-Object { $_.name -eq 'agent.finance' } | Select-Object -First 1
if (-not $finWf) { throw "Workflow 'agent.finance' nicht gefunden." }
$FinWfId = $finWf.id
$finDetail = Invoke-N8nGet "workflows/$FinWfId"
$finTrigger = $finDetail.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.executeWorkflowTrigger' } | Select-Object -First 1
$FinTriggerName = if ($finTrigger) { $finTrigger.name } else { 'Start agent.finance' }

# --- Routing-Fixtures in die Container-DB seeden (idempotent) ---------------------------------------
# Der HITL-Case (ri02) treibt ein finance-Write-Tool, das eine bestehende Entitaet (Lindenbank Giro) aufloesen
# muss, um ins Gate zu gelangen — ohne Fixtures faellt der Tool-Call mit {ok:false} vor dem Gate. Dasselbe
# Seed nutzt n8n_test (Tier 2). Haengt Lena an + legt Lindenbank Giro & Co. an; beruehrt die Owner-Person nicht.
$seed = Invoke-TestN8nPsqlFile -Container $Container -HostFile "$RepoRoot\tests\fixtures\util_seed_test_fixtures.sql"
if ($seed.Code -ne 0) { throw "Fixture-Seed (Container-DB) fehlgeschlagen: $($seed.Output -join "`n")" }

# --- Owner + 2. Person Lena deterministisch pairen: telegram_user_id in die family-Facts ----
# Ohne gepairten Sender laeuft der numerische Pfad in den Knock/Pairing-Zweig (fn_resolve_sender
# liefert found=false). Idempotent; der Validierungs-Trigger akzeptiert numerisch+unique — das Fixture-Seed
# vergibt keine telegram_user_id (haengt Lena ohne tg-id an), daher kein Unique-Konflikt.
# Lena (person_id=lena, partner) bekommt eine eigene tg-id (880055200) -> der per-Person-Isolations-Case
# (ri16) feuert als Lena, sein Gegenstueck (ri16b) als Owner: An der chat_id im Auftrag haengt, wessen Einrichtung
# der Agent sieht.
$PairedUid     = $TestOwnerTelegramUid
$PairedUidLena = 880055200
# Textkatalog: feste Sprachen je Person (Owner = de, Lena = en) -> die Text-Asserts (expect_texts) pruefen,
# dass jeder Empfaenger seine Sprache bekommt. Bot-Persona: beide starten neutral (Key entfernt; Faelle setzen sie selbst).
$pairSql = @"
UPDATE agent.core_contexts
SET metadata = jsonb_set(metadata, '{facts,persons}',
  (SELECT jsonb_agg(
     CASE WHEN p->>'person_id' = 'owner' THEN (p - 'persona') || jsonb_build_object('telegram_user_id', ${PairedUid}::bigint, 'language', 'de')
          WHEN p->>'person_id' = 'lena'  THEN (p - 'persona') || jsonb_build_object('telegram_user_id', ${PairedUidLena}::bigint, 'language', 'en')
          ELSE p END)
   FROM jsonb_array_elements(metadata->'facts'->'persons') p))
WHERE name = 'family';
"@
$pair = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $pairSql)
if ($pair.Code -ne 0) { throw "Owner/Lena-Pairing (Container-DB) fehlgeschlagen: $($pair.Output -join "`n")" }
# Route-Agenten aus den Manifesten — die Routing-Pruefungen unten nutzen Get-RoutedAgent (Node-Namensformat an einer Adresse).
$routeAgents = Get-TestRouteAgent

# --- Naechster Schritt (Vorschlag mit Knopf, core.fn_get_next_step) ---------------------------------------------------
# Die Vorschlags-Grenzen (1x/Tag, 3x je Schritt) sind Merker in core.notification_state: zu Beginn jedes Laufs leeren,
# sonst haengt ein Fall vom Vorlauf desselben Tages ab. Erwarteten Knopf rechnet der Treiber mit derselben Reihenfolge
# wie der Build (Get-NextStepOrder). Kind-Absender: die Fixture-Person lisa (role child) bekommt ihre Telegram-id nur fuer
# die Dauer eines Falls mit "as_child": true (gc06 und die Einladungsfaelle brauchen sie ungepairt, das Substrat ist geteilt).
if (-not (Get-Command Get-NextStepOrder -ErrorAction SilentlyContinue)) { . "$RepoRoot\scripts\build\lib\agent_routing.ps1" }
$NextStepOrder = Get-NextStepOrder $RepoRoot
$ChildUid = 880055201
Clear-TestNextStepOffers -Container $Container
function Set-TestChildPairing([bool]$On) {
    $val = if ($On) { "(p - 'persona') || jsonb_build_object('telegram_user_id', ${ChildUid}::bigint, 'language', 'de')" } else { "p - 'telegram_user_id'" }
    $sql = "UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', (SELECT jsonb_agg(CASE WHEN p->>'person_id' = 'lisa' THEN $val ELSE p END) FROM jsonb_array_elements(metadata->'facts'->'persons') p)) WHERE name = 'family';"
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $sql)
    return ($r.Code -eq 0)
}
# Erwarteter Vorschlags-Knopf fuer chat: {data, button} aus der DB (gleiche Funktion wie der Orchestrator am Sendepunkt).
function Get-ExpectedNextButton([string]$Chat) {
    # Listen als ARRAY[...] statt JSON-Text: das SQL im -c-Argument kommt ohne doppelte Anfuehrungszeichen aus.
    $o = (@($NextStepOrder.Order) | ForEach-Object { "'$_'" }) -join ','; $po = (@($NextStepOrder.PlanOrder) | ForEach-Object { "'$_'" }) -join ','
    $sql = "SELECT core.fn_get_next_step(jsonb_build_object('chat_id', '$Chat', 'order', to_jsonb(ARRAY[$o]::text[]), 'plan_order', to_jsonb(ARRAY[$po]::text[])))->>'data';"
    return "$((Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', $sql)).Output | Select-Object -First 1)".Trim()
}
# Fehlerweg: Mock-Telegram lehnt Aufrufe einer Methode ab, fail_tg {method, markup (nur mit Knopf), skip (erste N gehen durch), code (Standard 400), times (nur erste N)}.
function Set-MockTelegramFail($Spec, [bool]$On) {
    $mp = if ($state.mock_telegram.port) { $state.mock_telegram.port } else { 8089 }
    $q = "method=$($Spec.method)" + $(if ($Spec.markup) { '&markup=1' } else { '' }) + $(if ($Spec.skip) { "&skip=$([int]$Spec.skip)" } else { '' }) + $(if ($Spec.code) { "&code=$([int]$Spec.code)" } else { '' }) + $(if ($Spec.times) { "&times=$([int]$Spec.times)" } else { '' }) + $(if (-not $On) { '&off=1' } else { '' })
    & docker exec $Container sh -c "curl -s 'http://127.0.0.1:$mp/__fail?$q'" 2>$null | Out-Null
}

# --- Cases laden ------------------------------------------------------------------------------------
# real_ingress_cases.json samt Teil-Dateien real_ingress_cases_<teil>.json (Get-SuiteCases: nur Faelle mit id, doppelte id wirft)
. "$PSScriptRoot\..\build\lib\agent_cases.ps1"
$allCases = @(Get-SuiteCases (Join-Path $RepoRoot 'tests\agent\core\real_ingress_cases.json'))
$cases = @(if ($Id) { $allCases | Where-Object { $_.id -in $Id } } else { $allCases })
$cases = @(Select-TestShard -Items $cases -Shard $Shard -StickToPrevious { param($c) [bool]$c.shard_with_previous })
# Jede genannte id muss es geben: sonst liefe ein Tippfehler still als kleinerer, gruener Lauf.
$missing = @(foreach ($one in @($Id)) { if ($one -and $one -notin @($allCases.id)) { $one } })
if ($missing.Count) { throw "Testfall nicht gefunden in real_ingress_cases*.json: $($missing -join ', ')." }; Assert-RunOutcomeFields $allCases
if (-not $cases) { throw "Keine Testfaelle in real_ingress_cases*.json." }
if ($ForceAbortId -and $ForceAbortId -notin @($cases.id)) { throw "-ForceAbortId $ForceAbortId ist nicht unter den ausgewaehlten Faellen." }

# Telegram-Update-Form bauen + an den echten Webhook POSTen. Liefert die Fire-Zeit (UTC).
function Send-TelegramUpdate([long]$ChatId, [long]$FromUid, [string]$Text, [string]$VoiceFileId = '', [string]$LanguageCode = '', $Extra = $null, [bool]$FromBot = $false) {
    $from = @{ id = $FromUid; is_bot = $FromBot; first_name = 'IngressTest' }
    if ($LanguageCode) { $from['language_code'] = $LanguageCode }   # Telegram-App-Sprache (Pairing-Vorschlag)
    $msg = @{
        message_id = [int](Get-Random -Minimum 1000 -Maximum 99999)
        date       = [long][System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        from       = $from
        chat       = @{ id = $ChatId; type = $(if ($ChatId -lt 0) { 'group' } else { 'private' }) }   # Telegram: negative chat_id = Gruppe
    }
    # Sprachnachricht (voice_file_id) -> message.voice; message_extra -> diese Felder statt message.text (Service-Nachricht); sonst text.
    if ($VoiceFileId) { $msg['voice'] = @{ file_id = $VoiceFileId; file_unique_id = 'ingress'; duration = 2; mime_type = 'audio/ogg' } } elseif ($Extra) { foreach ($p in $Extra.PSObject.Properties) { $msg[$p.Name] = $p.Value } }
    else { $msg['text'] = $Text }
    $update = @{
        update_id = New-TestUpdateId
        message   = $msg
    }
    $body = $update | ConvertTo-Json -Depth 12 -Compress
    $fire = (Get-Date).ToUniversalTime()
    try {
        Invoke-RestMethod -Uri $IngressUrl -Method Post -TimeoutSec 8 `
            -Headers @{ 'X-Telegram-Bot-Api-Secret-Token' = $IngressSecret } `
            -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
    } catch {
        # Telegram-Trigger antwortet i. d. R. sofort; ein Client-Timeout ist kein Fehler (Execution
        # laeuft serverseitig weiter, wie bei den uebrigen Harnesses).
        if (-not (Test-RestTimeout $_)) {
            throw
        }
    }
    return $fire
}
# callback_query-Update bauen + an den echten Webhook POSTen (Block/Unblock-Buttons). Anders als
# Send-TelegramUpdate traegt es kein top-level message -> der Orchestrator-Pre-Router 'Update type' routet
# es in den deterministischen Callback-Handler. from.id muss der gepairte Owner sein (sonst verwirft der
# 'Callback owner?'-Gate).
function Send-TelegramCallback([long]$FromUid, [long]$OwnerChatId, [string]$Data, [string]$Caption = '') {   # -Caption: Foto mit Unterschrift statt Text
    $update = @{
        update_id = New-TestUpdateId
        callback_query = @{
            id   = "$([int](Get-Random -Minimum 100000 -Maximum 999999))"
            from = @{ id = $FromUid; is_bot = $false; first_name = 'OwnerTap' }
            message = @{
                message_id = [int](Get-Random -Minimum 1000 -Maximum 99999)
                date = [long][System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                chat = @{ id = $OwnerChatId; type = $(if ($OwnerChatId -lt 0) { 'group' } else { 'private' }) }   # Telegram: negative chat_id = Gruppe
                text = 'knock notice'; reply_markup = @{ inline_keyboard = @( ,@( @{ text = 'Tap'; callback_data = $Data } ) ) }
            }
            data = $Data
        }
    }
    if ($Caption) { $update.callback_query.message.Remove('text'); $update.callback_query.message['caption'] = $Caption }; $body = $update | ConvertTo-Json -Depth 8 -Compress
    try {
        Invoke-RestMethod -Uri $IngressUrl -Method Post -TimeoutSec 8 `
            -Headers @{ 'X-Telegram-Bot-Api-Secret-Token' = $IngressSecret } `
            -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
    } catch {
        if (-not (Test-RestTimeout $_)) { throw }
    }
}

# --- Burst-Helfer (Eingangs-Buendelung) -----------------------------------------------------------------------
# Updates eines burst-Falls bauen: je Eintrag type text|doc|photo (+ text/caption/file_id, forward=true ->
# forward_origin wie eine weitergeleitete Datei, from_uid = anderer Absender, same_as = Index eines Eintrags,
# dessen Update unveraendert erneut geschickt wird = Webhook-Retry). message_id/update_id aufsteigend in
# Listenreihenfolge, gleiches date (wie Telegram bei Weiterleiten mit Kommentar).
function Build-BurstUpdates($Tc, [long]$ChatId, [long]$FromUid) {
    $baseMsg = [int](Get-Random -Minimum 100000 -Maximum 900000)
    $baseUpd = New-TestUpdateId
    $date = [long][System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $chatType = if ($ChatId -lt 0) { 'group' } else { 'private' }
    $out = New-Object System.Collections.Generic.List[string]
    $i = 0
    foreach ($u in @($Tc.updates)) {
        if ($null -ne $u.same_as) { $out.Add($out[[int]$u.same_as]); $i++; continue }
        $uid = if ($u.from_uid) { [long]$u.from_uid } else { $FromUid }
        $msg = [ordered]@{
            message_id = $baseMsg + $i
            date       = $date
            from       = @{ id = $uid; is_bot = $false; first_name = 'BurstTest' }
            chat       = @{ id = $ChatId; type = $chatType }
        }
        switch ("$($u.type)") {
            'text'  { $msg['text'] = "$($u.text)" }
            'doc'   {
                $fname = if ($u.file_name) { "$($u.file_name)" } else { 'beleg.pdf' }
                $mime  = if ($u.mime_type) { "$($u.mime_type)" } else { 'application/pdf' }
                $msg['document'] = @{ file_id = "$($u.file_id)"; file_unique_id = "u$($u.file_id)"; file_name = $fname; mime_type = $mime }
            }
            'photo' { $msg['photo'] = @( @{ file_id = "$($u.file_id)_s"; file_unique_id = 's'; width = 90; height = 90 }, @{ file_id = "$($u.file_id)"; file_unique_id = 'l'; width = 1280; height = 1280 } ) }
            default { throw "burst: unbekannter Update-Typ '$($u.type)'" }
        }
        if ($u.caption) { $msg['caption'] = "$($u.caption)" }
        if ($u.forward) { $msg['forward_origin'] = @{ type = 'hidden_user'; sender_user_name = 'Bank'; date = $date - 3600 } }
        $out.Add((@{ update_id = $baseUpd + $i; message = $msg } | ConvertTo-Json -Depth 8 -Compress))
        $i++
    }
    return ,$out.ToArray()
}
# Alle Updates gleichzeitig an den echten Webhook (HttpClient.SendAsync, dann auf alle warten) — sequentielle
# Invoke-RestMethod-Aufrufe laegen > 0,4 s auseinander und testeten das Rennen nicht.
function Send-TelegramBurst([string[]]$Bodies) {
    Add-Type -AssemblyName System.Net.Http
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds(15)
    try {
        $tasks = foreach ($b in $Bodies) {
            $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $IngressUrl)
            $req.Headers.Add('X-Telegram-Bot-Api-Secret-Token', $IngressSecret)
            $req.Content = New-Object System.Net.Http.StringContent($b, [System.Text.Encoding]::UTF8, 'application/json')
            $client.SendAsync($req)
        }
        [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($tasks))
        foreach ($t in $tasks) { if (-not $t.Result.IsSuccessStatusCode) { throw "burst: Webhook antwortete $([int]$t.Result.StatusCode)" } }
    } finally { $client.Dispose() }
}
# Auf $Count neue Executions (id > $AfterId) warten, bis keine mehr laeuft; liefert die Details.
function Wait-NewExecsTerminal([string]$WfId, [int]$AfterId, [int]$Count, [int]$TimeoutSec) {
    $start = Get-Date
    while ($true) {
        $list = @()
        try { $list = @((Invoke-N8nGet "executions?workflowId=$WfId&limit=50").data | Where-Object { [int]$_.id -gt $AfterId }) } catch { }
        $busy = @($list | Where-Object { $_.status -in @('running', 'new', 'waiting') })
        if (($list.Count -ge $Count -and $busy.Count -eq 0) -or ((Get-Date) - $start).TotalSeconds -ge $TimeoutSec) {
            return @($list | Sort-Object { [int]$_.id } | ForEach-Object { Get-ExecDetail $_.id })
        }
        Start-Sleep -Milliseconds $ApiPollMs
    }
}
# fail-open-Probe: die direkten EXECUTE-Grants der claim-fn (ACL, nicht has_function_privilege: geerbte Rechte liessen
# sich so nicht entziehen) den Nicht-Superusern entziehen (der Claim-Knoten scheitert dann wie bei einem echten
# DB-Fehler) und danach exakt diesen Rollen zurueckgeben.
function Revoke-IngressClaim([string]$Container) {
    $q = "SELECT string_agg(r.rolname, ',') FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a JOIN pg_roles r ON r.oid = a.grantee WHERE p.oid = 'agent.fn_claim_ingress_burst(jsonb)'::regprocedure AND a.privilege_type = 'EXECUTE' AND NOT r.rolsuper;"
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', $q)
    $roles = @("$($r.Output -join '')".Trim() -split ',' | Where-Object { $_ })
    if (-not $roles) { throw 'burst: keine Rolle mit EXECUTE auf fn_claim_ingress_burst gefunden.' }
    foreach ($role in $roles) {
        $rv = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', "REVOKE EXECUTE ON FUNCTION agent.fn_claim_ingress_burst(jsonb) FROM `"$role`";")
        if ($rv.Code -ne 0) { throw "burst: REVOKE fehlgeschlagen: $($rv.Output -join ' ')" }
    }
    return $roles
}
function Grant-IngressClaim([string]$Container, [string[]]$Roles) {
    foreach ($role in @($Roles)) {
        Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', "GRANT EXECUTE ON FUNCTION agent.fn_claim_ingress_burst(jsonb) TO `"$role`";") | Out-Null
    }
}

# Chat-Memory der numerischen Session leeren -> geteilter Helfer Clear-ChatSessionMemory
# (test_n8n_state.ps1; findet die lazy entstehenden <agent>_chat_memory-Tabellen per pg_tables).

# --- Text-Asserts (Textkatalog): was hat die Telegram-Attrappe in diesem Fall gesendet? ----------------
# Case-Felder (alle optional): expect_texts = Teilstrings, die in einem gesendeten Text/Knopf/Toast vorkommen muessen;
# forbid_texts = duerfen in keinem vorkommen; text_chat = nur Sends an diese chat_id betrachten (Empfaenger-Sprache).
# Die Attrappe wird zu Beginn jedes Falls geleert; Texte = alle String-Blaetter der Request-Bodies (inkl. reply_markup,
# auch wenn n8n es als JSON-String schickt).
function Get-StringLeaves($Obj) {
    if ($null -eq $Obj) { return }
    if ($Obj -is [string]) {
        $Obj
        if ($Obj.TrimStart().StartsWith('{') -or $Obj.TrimStart().StartsWith('[')) { try { Get-StringLeaves ($Obj | ConvertFrom-Json) } catch { } }
        return
    }
    if ($Obj -is [System.Collections.IEnumerable]) { foreach ($x in $Obj) { Get-StringLeaves $x }; return }
    if ($Obj -is [psobject]) { foreach ($p in $Obj.PSObject.Properties) { Get-StringLeaves $p.Value } }
}
function Test-CaseTexts($Tc) {
    if (-not $Tc.expect_texts -and -not $Tc.forbid_texts -and -not $Tc.expect_keyboard -and $null -eq $Tc.expect_answer_callbacks -and
        -not $Tc.forbid_keyboard -and -not $Tc.expect_next_button -and $null -eq $Tc.expect_photos) { return $true }
    $reqs = @(Get-MockTelegramRequests -Container $Container); if (-not (Test-CasePhotos $Tc $reqs)) { return $false }
    # forbid_keyboard: keine Nachricht mit Inline-Tastatur an den Fall-Chat; expect_next_button: genau eine Tastatur, deren
    # einziger Knopf das callback_data des aktuellen naechsten Schritts traegt (Get-ExpectedNextButton, nach dem Lauf gelesen).
    $kbReqs = @(foreach ($r in $reqs) {
        $rm = $r.body.reply_markup
        if ($rm -is [string]) { try { $rm = $rm | ConvertFrom-Json } catch { $rm = $null } }
        if ($rm.inline_keyboard -and "$($r.body.chat_id)" -eq "$($Tc.chat_id)") { $rm }
    })
    if ($Tc.forbid_keyboard -and $kbReqs.Count -gt 0) { Write-Host "    unerwartete Tastatur an $($Tc.chat_id)" -ForegroundColor Red; return $false }
    if ($Tc.expect_next_button) {
        $want = Get-ExpectedNextButton "$($Tc.chat_id)"
        $got = @($kbReqs | ForEach-Object { @($_.inline_keyboard | ForEach-Object { @($_) }) } | ForEach-Object { "$($_.callback_data)" })
        if (-not $want -or $kbReqs.Count -ne 1 -or $got.Count -ne 1 -or $got[0] -ne $want) {
            Write-Host "    Vorschlags-Knopf: erwartet '$want', gesendet $($kbReqs.Count) Tastatur(en) mit '$($got -join ',')'" -ForegroundColor Red; return $false
        }
    }
    # expect_keyboard {chat, buttons}: genau eine Nachricht mit Inline-Tastatur an chat, in Summe buttons Knoepfe.
    # expect_answer_callbacks: so viele answerCallbackQuery im Fall (doppelt quittieren wirft Telegram als Fehler zurueck).
    $shapeOk = $true
    if ($Tc.expect_keyboard) {
        $kb = @(foreach ($r in $reqs) {
            $rm = $r.body.reply_markup
            if ($rm -is [string]) { try { $rm = $rm | ConvertFrom-Json } catch { $rm = $null } }
            if ($rm.inline_keyboard -and "$($r.body.chat_id)" -eq "$($Tc.expect_keyboard.chat)") { ($rm.inline_keyboard | ForEach-Object { @($_).Count } | Measure-Object -Sum).Sum }
        })
        if ($kb.Count -ne 1 -or $kb[0] -ne [int]$Tc.expect_keyboard.buttons) { $shapeOk = $false; Write-Host "    Tastatur an $($Tc.expect_keyboard.chat): $($kb -join ',') Knoepfe (erwartet genau eine mit $($Tc.expect_keyboard.buttons))" -ForegroundColor Red }
    }
    if ($null -ne $Tc.expect_answer_callbacks) {
        $ac = @($reqs | Where-Object { "$($_.method)" -eq 'answerCallbackQuery' }).Count
        if ($ac -ne [int]$Tc.expect_answer_callbacks) { $shapeOk = $false; Write-Host "    answerCallbackQuery: $ac (erwartet $($Tc.expect_answer_callbacks))" -ForegroundColor Red }
    }
    if (-not $Tc.expect_texts -and -not $Tc.forbid_texts) { return $shapeOk }
    if ($Tc.text_chat) { $reqs = @($reqs | Where-Object { "$($_.body.chat_id)" -eq "$($Tc.text_chat)" }) }
    $hay = (@(foreach ($r in $reqs) { Get-StringLeaves $r.body }) -join "`n")
    $ok = $shapeOk
    foreach ($t in @($Tc.expect_texts)) { if ($t -and -not $hay.Contains("$t")) { $ok = $false; Write-Host "    Text fehlt: '$t'" -ForegroundColor Red } }
    foreach ($t in @($Tc.forbid_texts)) { if ($t -and $hay.Contains("$t")) { $ok = $false; Write-Host "    Text darf nicht vorkommen: '$t'" -ForegroundColor Red } }
    # Rot: je abgefangene Bot-API-Anfrage Methode, Chat und Text (nur Testdaten des Verbunds; gekuerzt), damit der CI-Log die Ursache zeigt.
    if (-not $ok) { foreach ($r in $reqs) { $rt = (@(Get-StringLeaves $r.body) -join ' | '); Write-Host "    gesendet [$($r.method) -> $($r.body.chat_id)]: $($rt.Substring(0, [Math]::Min(300, $rt.Length)))" -ForegroundColor DarkGray } }
    return $ok
}

# Haengende Orchestrator-Gates aufraeumen (falls ein hitl-Case abbrach); gestoppte Laeufe hinterlassen Sperr-Zeilen.
function Clear-RunLeftovers {
    try { (Invoke-N8nGet "executions?workflowId=$OrchWfId&status=waiting&limit=20").data | ForEach-Object { Stop-Exec $_.id } } catch { }
    Clear-HitlPending -Container $Container
    Clear-ThinkingLease -Container $Container
}

Write-Host ""
Write-Host "Real-Ingress-Test (echter Telegram-Webhook des Orchestrators) -- $($cases.Count) Fall/Faelle"
Write-Host ("-" * 64)
$passed = 0; $failed = 0

# Zurueckgespielte Werkzeugaufrufe ohne Angaben (Mock-Feld replay_lost; n8n-Fix #41241 ab 2.45, Regressionswache): ueber den
# ganzen Lauf gesammelt -- auch vor jedem Leeren des Mock-Protokolls (Persona-Faelle) -- und am Ende als ein Fall gewertet.
$replayLost = @()
function Save-ReplayLost { $script:replayLost += @(Get-MockLlmRequests -Container $Container | ForEach-Object { @($_.replay_lost) } | Where-Object { $_ }) }
Clear-MockLlmRequests -Container $Container

$personaDirty = $null   # Person, deren Persona der vorige Fall gesetzt hat (ein fruehes continue ueberspringt den Reset)
try { Start-TestKernForCases $Container $RepoRoot $cases $routeAgents; foreach ($tc in $cases) {
    try {
        if ($personaDirty) { [void](Set-TestPersonaFact -Container $Container -PersonId $personaDirty -Code ''); $personaDirty = $null }
        if ($tc.persona_person) { $personaDirty = "$($tc.persona_person)" }
        Write-Host ""
        Write-Host "  [$($tc.id)] $($tc.name)"
        Test-ForceAbort $tc.id $ForceAbortId
        [long]$chatId = [long]$tc.chat_id
        [long]$fromUid = [long]$tc.from_uid
        Clear-ChatSessionMemory -Container $Container -SessionId "$chatId"
        Clear-MockTelegramRequests -Container $Container   # Text-Asserts sehen nur die Sends dieses Falls

        # ================= SEQUENCE: mehrere Nachrichten/Tipps nacheinander, je Schritt eine DB-Pruefung =================
        # steps[]: {doc, caption} = Dokument mit Bildunterschrift an den echten Eingang, {tap_sql} = Knopf-Tipp mit den
        # callback_data, die tap_sql liefert (z. B. aus dem Stapel), optional expect_toast (Teiltext der Quittung). Nach
        # jedem Schritt muss die Orchestrator-Execution success sein und check_sql (optional) genau 't' liefern.
        # pre_sql/post_sql wie bei node_ran.
        # ================= LLM_PAUSE: KI-Pause ueber den echten Eingang (aufgezeichnete Anthropic-Antwort der Attrappe) =================
        # fixture = Name in tests/mock_llm/anthropic_errors.json (Schalter /__upstream_error, gilt fuer alle Claude-Aufrufe bis off).
        # steps[] nacheinander: {send: 'owner'|'member', text} = Nachricht an den echten Eingang; {tap: 'owner'|'member', action}
        # = Knopf llm:<action>:<offener bzw. zuletzt geschlossener Vorfall>; {recover: true} = Attrappe wieder normal. Je Schritt:
        # Orchestrator-Lauf success (kein Stop and Error = kein Roh-Alarm), dann expect {owner|member: {texts[], forbid[],
        # buttons[] (callback_data-Praefixe genau in dieser Menge), none: true (keine Nachricht an diesen Chat)}} und optional
        # check_sql (muss 't' liefern). Nie ein Text 'Bad request' an irgendwen.
        if ($tc.kind -eq 'llm_pause') {
            $mp = if ($state.mock_llm.port) { $state.mock_llm.port } else { 8088 }
            $setLlmErr = {
                param([string]$Name)
                $q = if ($Name) { "name=$Name" } else { 'off=1' }
                & docker exec $Container sh -c "curl -s 'http://127.0.0.1:$mp/__upstream_error?$q'" 2>$null | Out-Null
            }
            [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', 'DELETE FROM agent.llm_held_messages; DELETE FROM core.llm_incidents;'))
            $who = @{ owner = [long]$tc.chat_id; member = [long]$PairedUidLena }
            $seqOk = $true; $n = 0
            try {
                & $setLlmErr "$($tc.fixture)"
                foreach ($st in @($tc.steps)) {
                    $n++
                    Clear-MockTelegramRequests -Container $Container
                    if ($st.recover) { & $setLlmErr ''; Write-Host "    Schritt ${n}: Attrappe wieder normal"; continue }
                    $orchBase = Get-MaxExecId $OrchWfId
                    if ($st.send) {
                        Clear-ChatSessionMemory -Container $Container -SessionId "$($who[$st.send])"
                        Send-TelegramUpdate $who[$st.send] $who[$st.send] "$($st.text)" | Out-Null
                    } else {
                        $iq = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', 'SELECT id FROM core.llm_incidents ORDER BY (closed_at IS NULL) DESC, id DESC LIMIT 1;')
                        $incId = "$($iq.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)"
                        Send-TelegramCallback $who[$st.tap] $who[$st.tap] "llm:$($st.action):$incId"
                    }
                    $tmo = if ($st.timeout_s) { [int]$st.timeout_s } else { $Timeout }
                    $orch = Wait-NewExecTerminal $OrchWfId $orchBase $tmo
                    $why = @()
                    if (-not $orch -or $orch.status -ne 'success') { $why += "Orchestrator-Lauf status=$($orch.status)" }
                    $reqs = @(Get-MockTelegramRequests -Container $Container | Where-Object { "$($_.method)" -in @('sendMessage', 'editMessageText') })
                    foreach ($role in @('owner', 'member')) {
                        $exp = $st.expect.$role
                        if (-not $exp) { continue }
                        $mine = @($reqs | Where-Object { "$($_.body.chat_id)" -eq "$($who[$role])" -and "$($_.method)" -eq 'sendMessage' })
                        if ($exp.none) { if ($mine.Count -gt 0) { $why += "$role bekam $($mine.Count) Nachricht(en), erwartet keine" }; continue }
                        $hay = (@(foreach ($r in $mine) { Get-StringLeaves $r.body }) -join "`n")
                        foreach ($t in @($exp.texts)) { if ($t -and -not $hay.Contains("$t")) { $why += "${role}: Text fehlt '$t'" } }
                        foreach ($t in @($exp.forbid)) { if ($t -and $hay.Contains("$t")) { $why += "${role}: Text darf nicht vorkommen '$t'" } }
                        if ($null -ne $exp.buttons) {
                            $cbs = @(foreach ($r in $mine) {
                                $rm = $r.body.reply_markup
                                if ($rm -is [string]) { try { $rm = $rm | ConvertFrom-Json } catch { $rm = $null } }
                                @($rm.inline_keyboard | ForEach-Object { @($_) }) | ForEach-Object { ("$($_.callback_data)" -replace ':[0-9]+$', '') }
                            })
                            if ((@($cbs | Sort-Object) -join ',') -ne (@($exp.buttons | Sort-Object) -join ',')) { $why += "${role}: Knoepfe '$($cbs -join ',')' statt '$(@($exp.buttons) -join ',')'" }
                        }
                    }
                    $allText = (@(foreach ($r in $reqs) { Get-StringLeaves $r.body }) -join "`n")
                    if ($allText.Contains('Bad request')) { $why += 'Roh-Fehlertext gesendet' }
                    if ($st.check_sql) {
                        $cs = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "$($st.check_sql)")
                        if ("$($cs.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)" -ne 't') { $why += "check_sql nicht erfuellt: $($st.check_sql)" }
                    }
                    $label = if ($st.send) { "$($st.send) schreibt" } else { "$($st.tap) tippt $($st.action)" }
                    Write-Host "    Schritt ${n}: $label -> $(if ($why.Count) { $why -join '; ' } else { 'ok' })"
                    if ($why.Count) { $seqOk = $false; if ($Verbose) { Write-Host "    gesendet: $($allText.Substring(0, [Math]::Min(800, $allText.Length)))" -ForegroundColor DarkGray }; break }
                }
            } finally { & $setLlmErr '' }
            [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', 'DELETE FROM agent.llm_held_messages; DELETE FROM core.llm_incidents;'))
            if ($seqOk) { $passed++; Write-Host "    [PASS]" -ForegroundColor Green }
            else { $failed++; Write-Host "    [FAIL] KI-Pause bricht bei Schritt $n ab" -ForegroundColor Red }
            continue
        }

        if ($tc.kind -eq 'sequence') {
            if ($tc.pre_sql) {
                $ps = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "$($tc.pre_sql)")
                if ($ps.Code -ne 0) { Write-Host "    [FAIL] pre_sql fehlgeschlagen: $($ps.Output -join "`n")" -ForegroundColor Red; $failed++; continue }
            }
            $seqOk = $true; $n = 0
            foreach ($st in @($tc.steps)) {
                $n++
                # Der Mock-LLM zaehlt fruehere Werkzeug-Runden im Gedaechtnis mit (ein zweites Dokument riefe dann kein Werkzeug)
                # -> je Schritt leeren; der Fall prueft die Datenbank, nicht das Gedaechtnis.
                Clear-ChatSessionMemory -Container $Container -SessionId "$chatId"
                Clear-MockTelegramRequests -Container $Container
                $orchBase = Get-MaxExecId $OrchWfId
                if ($st.doc) {
                    $bodies = Build-BurstUpdates ([pscustomobject]@{ updates = @([pscustomobject]@{ type = 'doc'; file_id = "$($st.doc)"; caption = "$($st.caption)" }) }) $chatId $fromUid
                    Send-TelegramBurst $bodies
                } else {
                    $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "$($st.tap_sql)")
                    $data = "$($q.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)"
                    if (-not $data) { Write-Host "    Schritt ${n}: tap_sql lieferte keine callback_data" -ForegroundColor Red; $seqOk = $false; break }
                    Send-TelegramCallback $fromUid $chatId $data
                }
                $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
                $stepOk = [bool]$orch -and $orch.status -eq 'success'
                if ($stepOk -and $st.expect_toast) {
                    $stepOk = [bool](@(Get-MockTelegramRequests -Container $Container) | Where-Object { $_.method -eq 'answerCallbackQuery' -and "$($_.body.text)".Contains("$($st.expect_toast)") })
                }
                if ($stepOk -and $st.check_sql) {
                    $cs = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "$($st.check_sql)")
                    $stepOk = ($cs.Code -eq 0) -and ("$($cs.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)" -eq 't')
                }
                Write-Host "    Schritt ${n}: $(if ($st.doc) { "Dokument $($st.doc)" } else { 'Tipp' }) status=$($orch.status) ok=$stepOk"
                if (-not $stepOk) { $seqOk = $false; break }
            }
            if ($tc.post_sql) { [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "$($tc.post_sql)")) }
            if ($seqOk) { $passed++; Write-Host "    [PASS]" -ForegroundColor Green }
            else { $failed++; Write-Host "    [FAIL] Ablauf bricht bei Schritt $n ab" -ForegroundColor Red }
            continue
        }

        # ================= ROUTE: chat_id number->string + Routing-Entscheidung =================
        if ($tc.kind -eq 'route') {
            $orchBase = Get-MaxExecId $OrchWfId
            $finBase  = Get-MaxExecId $FinWfId
            Send-TelegramUpdate $chatId $fromUid $tc.text | Out-Null
            $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
            if (-not $orch) { Write-Host "    [FAIL] Keine Orchestrator-Execution gefunden (Timeout)." -ForegroundColor Red; $failed++; continue }
            $nodes = Get-RunNodes $orch
            $routed = @(Get-RoutedAgent -Tools $nodes -RouteAgents $routeAgents) -contains [string]$tc.expected_route

            # Sub-Execution (agent.finance) finden + chat_id-INPUT-Typ pruefen (das ist der number->string-Beweis).
            $fin = Wait-NewExecTerminal $FinWfId $finBase $Timeout
            $chatIdVal = $null
            if ($fin) { try { $chatIdVal = $fin.data.resultData.runData.$FinTriggerName[0].data.main[0][0].json.chat_id } catch { } }
            $isString = ($null -ne $chatIdVal) -and ($chatIdVal -is [string])
            $valOk = $isString -and ([string]$chatIdVal -eq [string]$chatId)
            $typeName = if ($null -ne $chatIdVal) { $chatIdVal.GetType().Name } else { '<null>' }

            Write-Host "    Orchestrator: id=$($orch.id) status=$($orch.status) routed=$routed"
            Write-Host "    Sub-Agent chat_id: '$chatIdVal' (Typ $typeName)  erwartet String == '$chatId'"
            if ($orch.status -eq 'success' -and $routed -and $valOk) {
                $passed++; Write-Host "    [PASS]" -ForegroundColor Green
            } else {
                $failed++; Write-Host "    [FAIL] status/routing/chat_id-Typ stimmt nicht (status=$($orch.status), routed=$routed, isString=$isString, valOk=$valOk)" -ForegroundColor Red
            }
            continue
        }

        # ================= HITL: echtes Gate ueber abgefangene, signierte Resume-URL =================
        if ($tc.kind -eq 'hitl') {
            $orchBase = Get-MaxExecId $OrchWfId
            $dispBase = if ($dispatchWfId) { Get-MaxExecId $dispatchWfId } else { 0 }   # Vermittler-Lauf dieses Falls (ids sind global)
            # Wiederhol-Sperre: Gate- und Tool-Laeufe dieses Falls (eine andere Suite auf demselben Substrat liegt ueber orchBase).
            $gateWf = $null; $bookWf = $null; $gateFloor = 0; $bookFloor = 0
            if ($tc.expect_repeat_block) {
                $gateWf = ($wfList.data | Where-Object { $_.name -eq 'agent.tool_human_approval' } | Select-Object -First 1).id
                $bookWf = ($wfList.data | Where-Object { $_.name -eq 'agent.finance.tool_book_transaction' } | Select-Object -First 1).id
                $gateFloor = Get-MaxExecId $gateWf
                $bookFloor = Get-MaxExecId $bookWf
            }
            Clear-MockTelegramRequests -Container $Container; Set-TestCardPicture -Container $Container -Value $(if ($tc.card_picture) { 'true' } else { 'false' })
            # owner_lang: der Knopf-Auftrag enthaelt nur die Sprache als Variable; so trifft das Karten-Szenario nicht ri12 (ohne Karte).
            # Szenario-match (mock_lint C2): Start or continue the household onboarding. Reply in the language with ISO code en
            if ($tc.owner_lang) { Set-OwnerLanguage -Container $Container -Code "$($tc.owner_lang)" }
            $ps = if ($tc.pre_sql) { Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "$($tc.pre_sql)") }; if ($ps -and $ps.Code -ne 0) { Write-Host "    [FAIL] pre_sql fehlgeschlagen: $($ps.Output -join "`n")" -ForegroundColor Red; $failed++; continue }
            # probe_entry_open: die Person des Chats hat waehrend des Falls einen frisch beanspruchten vereinbarten Eintrag (Eintrage-Modus, agent.fn_stash_hitl_note entry); Domaene = die erste aktive mit Eintrags-Pruefung. Weggeraeumt am Anfang jedes Falls und nach der Probe.
            Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', 'DELETE FROM agent.handoff_tasks WHERE id = 990092;') | Out-Null
            if ($tc.probe_entry_open) {
                $pe = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "INSERT INTO agent.handoff_tasks (id, domain, package, person_id, section_key, kind, text, status, claimed_at) SELECT 990092, a.domain, a.package, core.fn_handoff_person('$chatId'), 'wealth_building', 'other', '__E2E__ $($tc.id) Probe in Arbeit', 'working', now() FROM core.advisors a JOIN core.package_registry r ON r.package = a.package WHERE r.status = 'active' AND a.handoff_check_fn IS NOT NULL ORDER BY a.domain LIMIT 1;")
                if ($pe.Code -ne 0) { Write-Host "    [FAIL] Eintrag in Arbeit nicht angelegt: $($pe.Output -join ' ')" -ForegroundColor Red; $failed++; continue }
            }
            if ("$($tc.update)" -eq 'callback') { Send-TelegramCallback $fromUid $chatId "$($tc.callback_data)" "$($tc.callback_caption)" }
            else { Send-TelegramUpdate $chatId $fromUid $tc.text | Out-Null }

            # Auf die abgefangene Gate-Nachricht mit inline_keyboard warten: Text-Fassung, mit card_picture das Foto.
            $msg = $null; $start = Get-Date
            while ($true) {
                $msg = Get-MockTelegramRequests -Container $Container |
                       Where-Object { $_.method -eq $(if ($tc.card_picture) { 'sendPhoto' } else { 'sendMessage' }) -and $_.body.reply_markup } | Select-Object -Last 1
                if ($msg -or ((Get-Date) - $start).TotalSeconds -ge $Timeout) { break }
                Start-Sleep -Milliseconds 800
            }
            if ($tc.owner_lang) { Set-OwnerLanguage -Container $Container -Code 'de' }   # vor jedem continue: Auftrag ist hier gebaut
            if (-not $msg) {
                Write-Host "    [FAIL] Keine abgefangene Gate-Nachricht mit Buttons (Routing bis ins Gate? Mocks aktiv?)." -ForegroundColor Red
                if ($tc.post_sql) { [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "$($tc.post_sql)")) }; $failed++; continue
            }

            # Signierte Resume-URL (decline) ziehen, Host->Bruecke, als GET feuern. Get-HitlResumeUrl wirft,
            # wenn das reply_markup-/approved-Format nicht stimmt -> ist der HITL-Format-/Signatur-Check.
            $approved = ($tc.gate_decision -eq 'approve')
            try {
                $resumeUrl = Get-HitlResumeUrl -Request $msg -Approved $approved -BridgeUrl $N8nUrl; if ($tc.gate_decision -eq 'adjust') { $resumeUrl = $resumeUrl -replace '%3Ad&', '%3Ae&' }
                if ($Verbose) { Write-Host "    Resume: $resumeUrl" -ForegroundColor DarkGray }
            } catch {
                Write-Host "    [FAIL] HITL-Resume-URL nicht ziehbar (Format/Signatur?): $_" -ForegroundColor Red
                $failed++; continue
            }
            # Korrelation: die Gate-Execution-id steckt im Resume-Pfad (/webhook-waiting/{execId}/{nodeId}). Sie
            # muss > orchBase sein -> beweist, dass die abgefangene Nachricht zu einer in diesem Fall erzeugten
            # (Gate-)Execution gehoert, nicht zu einem alten reply_markup-Send (Schutz gegen False-PASS).
            $gateExecId = Get-HitlExecId -Url $resumeUrl
            if ($gateExecId -le $orchBase) {
                Write-Host "    [FAIL] Gate-Execution-id ($gateExecId) nicht > orchBase ($orchBase) -> abgefangene Nachricht nicht diesem Fall zuordenbar." -ForegroundColor Red
                $failed++; continue
            }
            # Hauptlauf ueber die Eltern-Kette des Gates bestimmen, nicht als "kleinste neue id": die Probe unten ist eine
            # zweite neue Orchestrator-Execution, und die Listen-API blendet den nach dem Tipp laufenden Hauptlauf aus ->
            # sonst gilt unter Last die fertige Probe als Hauptlauf und die Sperre wird vor 'Finish card lock' geprueft.
            $root = try { Get-ExecRoot "$gateExecId" } catch { $null }
            if (-not $root -or $root.WorkflowId -ne $OrchWfId -or $root.Id -le $orchBase) {
                Write-Host "    [FAIL] Gate-Execution $gateExecId haengt an keinem neuen Orchestrator-Lauf (Wurzel: $($root.Id) in $($root.WorkflowId))." -ForegroundColor Red
                $failed++; continue
            }
            $mainId = $root.Id

            # Karte-offen-Sperre: solange die Karte offen ist, traegt agent.hitl_pending eine Zeile fuer den
            # Ursprungs-Chat; probe_card_open schickt dann eine zweite Nachricht in denselben Chat -> fester Hinweis
            # ('Reply card open'), kein Agent-Lauf (End-to-End ueber den Webhook).
            $extraOk = $true; $extraInfo = @()
            $pr = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', "SELECT chat_id FROM agent.hitl_pending WHERE execution_id = '$gateExecId' AND expires_at > now();")
            $pendChat = ($pr.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)
            if ("$pendChat" -ne "$chatId") { $extraOk = $false; $extraInfo += "Sperr-Zeile chat_id='$pendChat' statt $chatId" }
            if ($tc.probe_card_open) {
                $probeBase = [Math]::Max((Get-MaxExecId $OrchWfId), $mainId)   # Hauptlauf evtl. noch unsichtbar (laeuft)
                Send-TelegramUpdate $chatId $fromUid "$($tc.probe_card_open)" | Out-Null
                $probe = Wait-NewExecTerminal $OrchWfId $probeBase $Timeout
                $pNodes = if ($probe) { Get-RunNodes $probe } else { @() }
                if (-not ($pNodes -contains 'Reply card open') -or ($pNodes -contains 'Orchestrator agent')) {
                    $extraOk = $false; $extraInfo += "Probe bei offener Karte: Reply card open=$($pNodes -contains 'Reply card open'), Orchestrator agent=$($pNodes -contains 'Orchestrator agent')"
                }
                # expect_probe_text: Katalog-Schluessel (core, de) der Antwort auf die Probe, z. B. core.orch.card_note_saved (Notiz gemerkt)
                if ($tc.expect_probe_text) {
                    $want = Get-LocaleText 'core' 'de' "$($tc.expect_probe_text)"
                    $got = @(Get-MockTelegramRequests -Container $Container | Where-Object { $_.method -eq 'sendMessage' -and -not $_.body.reply_markup -and "$($_.body.chat_id)" -eq "$chatId" } | ForEach-Object { [string]$_.body.text })
                    if (-not ($got | Where-Object { $_.Contains($want) })) { $extraOk = $false; $extraInfo += "Antwort auf die Probe ohne '$($tc.expect_probe_text)': $($got -join ' | ')" }
                }
            }
            Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', 'DELETE FROM agent.handoff_tasks WHERE id = 990092;') | Out-Null

            try { Invoke-HitlResume -Url $resumeUrl | Out-Null }
            catch { Write-Host "    [FAIL] HITL-Resume-GET fehlgeschlagen: $_" -ForegroundColor Red; $failed++; continue }

            # Nach dem Resume muss der Hauptlauf (nicht irgendeine neue Execution, s. o.) sauber durchlaufen (success).
            $orch = Wait-ExecTerminal "$mainId" $Timeout

            # Woertlicher task: der Vermittler agent.sub_dispatch_agent muss die Nutzernachricht unveraendert
            # bekommen (kein LLM-formulierter task); danach keine Sperr-Zeile mehr fuer die Gate-Execution.
            if ($tc.expect_task_verbatim -and $dispatchWfId) {
                $dx = (Invoke-N8nGet "executions?workflowId=$dispatchWfId&limit=5").data | Where-Object { [int]$_.id -gt $dispBase } | Sort-Object { [int]$_.id } | Select-Object -First 1
                $task = $null; if ($dx) { try { $task = [string](Get-ExecDetail $dx.id).data.resultData.runData.'Start'[0].data.main[0][0].json.task } catch { } }
                if ($task -ne "$($tc.text)") { $extraOk = $false; $extraInfo += "task an den Vermittler='$task' statt woertlich '$($tc.text)'" }
            }
            $pr = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', "SELECT count(*) FROM agent.hitl_pending WHERE execution_id = '$gateExecId';")
            if ((($pr.Output -join '').Trim()) -ne '0') {
                # Diagnose: Zeilen-Zustand + wann Gate-Freigabe und Orchestrator-Loeschen liefen.
                $extraOk = $false
                $row = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', "SELECT opened_at, released_at, expires_at, clock_timestamp() FROM agent.hitl_pending WHERE execution_id = '$gateExecId';")
                $gateExec = try { Get-ExecDetail $gateExecId } catch { $null }
                $info = foreach ($pair in @(@($orch, 'Finish card lock'), @($gateExec, 'Close pending*'))) {
                    $ex = $pair[0]; $pat = $pair[1]
                    $names = if ($ex) { @(Get-RunNodes $ex | Where-Object { $_ -like $pat }) } else { @() }
                    if (-not $names) { "$pat (exec $($ex.id)): nicht gelaufen"; continue }
                    foreach ($nm in $names) {
                        $r0 = @($ex.data.resultData.runData.$nm)[0]
                        $t = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$r0.startTime).ToString('HH:mm:ss.fff')
                        $err = if ($r0.error) { " FEHLER=$($r0.error.message)" } else { '' }
                        "$nm (exec $($ex.id)) start=$t$err out=$(Get-NodeOutputText $ex $nm)"
                    }
                }
                $extraInfo += "Sperr-Zeile nach dem Tipp nicht geloescht [Zeile: $(($row.Output -join ' ').Trim()); $($info -join '; ')]"
            }

            # Wiederhol-Sperre: das Szenario ruft das Tool nach der Ablehnung noch einmal. Genau eine Karte, zweiter Gate-Lauf in
            # Return repeat, das Tool meldet es dem Modell, der Lauf antwortet. Danach ist die Zeile weg: die naechste Nachricht
            # bekommt wieder eine Karte (und ihr zweiter Tool-Aufruf ist wieder gesperrt).
            if ($tc.expect_repeat_block) {
                $cards = @(Get-MockTelegramRequests -Container $Container | Where-Object { $_.method -eq 'sendMessage' -and $_.body.reply_markup })
                if ($cards.Count -ne 1) { $extraOk = $false; $extraInfo += "$($cards.Count) Karten im Lauf statt genau einer" }
                $gates = @((Invoke-N8nGet "executions?workflowId=$gateWf&limit=10").data | Where-Object { [long]$_.id -gt $gateFloor })
                $blocked = @($gates | Where-Object { (Get-RunNodes (Get-ExecDetail $_.id)) -contains 'Return repeat' })
                if ($gates.Count -ne 2 -or $blocked.Count -ne 1) { $extraOk = $false; $extraInfo += "Gate-Laeufe=$($gates.Count), davon gesperrt=$($blocked.Count) (erwartet 2/1)" }
                $tools = @((Invoke-N8nGet "executions?workflowId=$bookWf&limit=10").data | Where-Object { [long]$_.id -gt $bookFloor } | Sort-Object { [long]$_.id })
                $lastMsg = ''
                if ($tools.Count) { try { $lastMsg = [string](Get-ExecDetail $tools[-1].id).data.resultData.runData.'Return cancelled'[0].data.main[0][0].json.message } catch { } }
                if ($lastMsg -notmatch 'no new card was sent') { $extraOk = $false; $extraInfo += "Tool-Rueckmeldung ans Modell ohne Sperr-Hinweis: '$lastMsg'" }
                $answers = @(Get-MockTelegramRequests -Container $Container | Where-Object { $_.method -eq 'sendMessage' -and -not $_.body.reply_markup })
                if (-not $answers.Count) { $extraOk = $false; $extraInfo += 'keine Antwort an den Nutzer' }
                # Naechste Nachricht: wieder eine Karte.
                Clear-ChatSessionMemory -Container $Container -SessionId "$chatId"
                Clear-MockTelegramRequests -Container $Container
                Send-TelegramUpdate $chatId $fromUid $tc.text | Out-Null
                $msg2 = $null; $start = Get-Date
                while (-not $msg2 -and ((Get-Date) - $start).TotalSeconds -lt $Timeout) {
                    $msg2 = Get-MockTelegramRequests -Container $Container | Where-Object { $_.method -eq 'sendMessage' -and $_.body.reply_markup } | Select-Object -Last 1
                    if (-not $msg2) { Start-Sleep -Milliseconds 800 }
                }
                if (-not $msg2) { $extraOk = $false; $extraInfo += 'naechste Nachricht bekam keine Karte' }
                else {
                    $u2 = Get-HitlResumeUrl -Request $msg2 -Approved $false -BridgeUrl $N8nUrl
                    $root2 = try { Get-ExecRoot "$(Get-HitlExecId -Url $u2)" } catch { $null }
                    try { Invoke-HitlResume -Url $u2 | Out-Null } catch { $extraOk = $false; $extraInfo += "Resume 2: $_" }
                    if ($root2) {
                        $orch2 = Wait-ExecTerminal "$($root2.Id)" $Timeout
                        if (-not $orch2 -or $orch2.status -ne 'success') { $extraOk = $false; $extraInfo += "zweiter Lauf status=$($orch2.status)" }
                    } else { $extraOk = $false; $extraInfo += 'zweiter Lauf nicht gefunden' }
                }
            }

            # expect_answer: nach dem Tipp bekommt der Nutzer genau eine Antwort, und die Karten-Sperre wird genau einmal geloest.
            if ($tc.expect_answer) {
                $answers = @(Get-MockTelegramRequests -Container $Container | Where-Object { $_.method -eq 'sendMessage' -and -not $_.body.reply_markup -and "$($_.body.text)".Contains("$($tc.expect_answer)") })
                if ($answers.Count -ne 1) { $extraOk = $false; $extraInfo += "$($answers.Count) Antworten mit '$($tc.expect_answer)' statt genau einer" }
                $finishRuns = @(if ($orch) { $orch.data.resultData.runData.'Finish card lock' })
                if ($finishRuns.Count -ne 1) { $extraOk = $false; $extraInfo += "Finish card lock $($finishRuns.Count)-mal gelaufen" }
            }

            $cs = if ($tc.check_sql) { Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "$($tc.check_sql)") }; $csVal = if ($cs) { "$($cs.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)" }; if ($cs -and ($cs.Code -ne 0 -or $csVal -ne 't')) { $extraOk = $false; $extraInfo += "check_sql lieferte '$csVal' (erwartet t)"; if ($tc.diag_sql) { $dg = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "$($tc.diag_sql)"); $extraInfo += "diag_sql: $(($dg.Output -join ' ').Trim())" }; $extraInfo += "Orchestrator-Knoten: $((Get-RunNodes $orch) -join ',')"; $dw = if ($tc.diag_wf) { ($wfList.data | Where-Object { $_.name -eq "$($tc.diag_wf)" } | Select-Object -First 1).id }; $dx = if ($dw) { (Invoke-N8nGet "executions?workflowId=$dw&limit=5").data | Where-Object { [int]$_.id -gt $orchBase } | Sort-Object { [int]$_.id } | Select-Object -Last 1 }; if ($dx) { $de = Get-ExecDetail $dx.id; $extraInfo += "$($tc.diag_wf) $($dx.id) status=$($de.status): $((Get-RunNodes $de | ForEach-Object { "$_=$(Get-NodeOutputText $de $_)" }) -join ' | ')" } elseif ($tc.diag_wf) { $extraInfo += "$($tc.diag_wf): kein Lauf" } }; if ($tc.post_sql) { [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "$($tc.post_sql)")) }
            Write-Host "    Gate abgefangen + aufgeloest (decision=$($tc.gate_decision)); Orchestrator status=$($orch.status)"
            if ($orch -and $orch.status -eq 'success' -and $extraOk) {
                $passed++; Write-Host "    [PASS]" -ForegroundColor Green
            } else {
                $failed++; Write-Host "    [FAIL] Orchestrator-Execution nach Resume nicht success / Karte-offen-Sperre (status=$($orch.status); $($extraInfo -join '; '))" -ForegroundColor Red
            }
            continue
        }

        # ================= KNOCK: ungepairter Sender -> kein Agent-Routing =================
        if ($tc.kind -eq 'knock') {
            $orchBase = Get-MaxExecId $OrchWfId
            Send-TelegramUpdate $chatId $fromUid $tc.text | Out-Null
            $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
            if (-not $orch) { Write-Host "    [FAIL] Keine Orchestrator-Execution gefunden (Timeout)." -ForegroundColor Red; $failed++; continue }
            $nodes = Get-RunNodes $orch
            # Fremder = stumm (kein Ack-Send); der Knock-Pfad
            # laeuft direkt Pairing router[1] -> Knock throttle (Anti-Spam) -> Owner-Notiz.
            $knockRan = $nodes -contains 'Knock throttle'
            $routedAny = @(Get-RoutedAgent -Tools $nodes -RouteAgents $routeAgents).Count -gt 0
            Write-Host "    Orchestrator: id=$($orch.id) status=$($orch.status) knock=$knockRan routedAny=$routedAny"
            if ($orch.status -eq 'success' -and $knockRan -and -not $routedAny) {
                $passed++; Write-Host "    [PASS]" -ForegroundColor Green
            } else {
                $failed++; Write-Host "    [FAIL] erwartet Knock-Throttle ohne Agent-Routing (status=$($orch.status), knock=$knockRan, routedAny=$routedAny)" -ForegroundColor Red
            }
            continue
        }

        # ================= CALLBACK: Owner-Tap -> deterministischer Callback-Handler =================
        #   block/unblock:<uid> -> agent.access_blocks; cron_on/cron_off:<key> -> core.config cron_enable.
        if ($tc.kind -eq 'callback') {
            $action = "$($tc.action)"

            # Waechter-Cron an/aus per Button. target = der Cron-Key (drift_check|plan_review).
            if ($action -like 'cron_*') {
                $key        = "$($tc.cron_key)"
                $expectNode = if ($action -eq 'cron_on') { 'Run cron on' } else { 'Run cron off' }
                # Self-contained: cron_on -> Key vorher AUS; cron_off -> vorher AN (damit der Toggle wirklich kippt).
                $preVal = if ($action -eq 'cron_on') { 'false' } else { 'true' }
                $prep = "INSERT INTO core.config (package, category, key, value) VALUES ('core','cron_enable','$key','$preVal') ON CONFLICT (category, key) DO UPDATE SET value = '$preVal';"
                $p = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $prep)
                if ($p.Code -ne 0) { Write-Host "    [FAIL] DB-Vorbereitung fehlgeschlagen: $($p.Output -join "`n")" -ForegroundColor Red; $failed++; continue }

                $orchBase = Get-MaxExecId $OrchWfId
                Send-TelegramCallback $PairedUid $PairedUid ('{0}:{1}' -f $action, $key)
                $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
                if (-not $orch) { Write-Host "    [FAIL] Keine Orchestrator-Execution gefunden (Timeout)." -ForegroundColor Red; $failed++; continue }
                $ranNode = (Get-RunNodes $orch) -contains $expectNode

                $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT value FROM core.config WHERE category='cron_enable' AND key='$key';")
                $val = ($q.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ -in @('true', 'false') } | Select-Object -First 1)
                $expectVal = if ($action -eq 'cron_on') { 'true' } else { 'false' }
                $dbOk = ($val -eq $expectVal)

                $txtOk = Test-CaseTexts $tc
                Write-Host "    Orchestrator: id=$($orch.id) status=$($orch.status) ranNode($expectNode)=$ranNode cron_enable.$key=$val texts=$txtOk"
                if ($orch.status -eq 'success' -and $ranNode -and $dbOk -and $txtOk) {
                    $passed++; Write-Host "    [PASS]" -ForegroundColor Green
                } else {
                    $failed++; Write-Host "    [FAIL] cron-callback-Wiring/DB stimmt nicht (status=$($orch.status), ranNode=$ranNode, val=$val, erwartet=$expectVal)" -ForegroundColor Red
                }
                continue
            }

            # job:<up|down>:<id> -> generischer extra-Dispatch (core.fn_dispatch_callback -> career.fn_handle_job_feedback);
            # belegt die extra-Dispatch-Naht der Callback-Registry end-to-end.
            if ($action -eq 'job_feedback') {
                # Self-contained: einen job_match (sentinel external_id) seeden, id holen, status auf 'new' zuruecksetzen.
                # job_matches.person_id ist NOT NULL + der UPSERT-Key ist (source, external_id, person_id).
                # Owner-Zeile seeden (agent.fn_owner_person_id = der Sender
                # des job:up-Callbacks -> fn_handle_job_feedback matcht den Eigentuemer-Check person_id=sender).
                $seed = "INSERT INTO career.job_matches (source, external_id, person_id, title, score) VALUES ('bundesagentur','RI_JOB_FEEDBACK', agent.fn_owner_person_id(), 'RI Data Analyst',3) ON CONFLICT (source, external_id, person_id) WHERE external_id IS NOT NULL DO UPDATE SET status='new', feedback_at=NULL RETURNING id;"
                $s = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', $seed)
                $jid = ($s.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)
                if ($s.Code -ne 0 -or -not $jid) { Write-Host "    [FAIL] DB-Vorbereitung (job_match) fehlgeschlagen: $($s.Output -join "`n")" -ForegroundColor Red; $failed++; continue }

                $orchBase = Get-MaxExecId $OrchWfId
                Send-TelegramCallback $PairedUid $PairedUid ('job:up:{0}' -f $jid)
                $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
                if (-not $orch) { Write-Host "    [FAIL] Keine Orchestrator-Execution gefunden (Timeout)." -ForegroundColor Red; $failed++; continue }
                $ranNode = (Get-RunNodes $orch) -contains 'Dispatch callback'

                $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT status FROM career.job_matches WHERE id=$jid;")
                $st = ($q.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ -in @('new', 'interested', 'dismissed') } | Select-Object -First 1)
                $dbOk = ($st -eq 'interested')

                Write-Host "    Orchestrator: id=$($orch.id) status=$($orch.status) ranNode(Dispatch callback)=$ranNode job_match.status=$st"
                if ($orch.status -eq 'success' -and $ranNode -and $dbOk) {
                    $passed++; Write-Host "    [PASS]" -ForegroundColor Green
                } else {
                    $failed++; Write-Host "    [FAIL] job-Callback-Dispatch/DB stimmt nicht (status=$($orch.status), ranNode=$ranNode, job_status=$st, erwartet=interested)" -ForegroundColor Red
                }
                continue
            }

            # Member-Callback-Permeabilitaet + Owner-Admin-Lock + Fremd-Discard: ein Nicht-Owner tappt. sender_uid =
            # die Tapper-uid (gepairte Partnerin 880055200 oder ungepairter Fremder). expect_node = die Node, die laufen
            # muss ('Dispatch callback' fuer ein aufgeloestes Mitglied | 'Discard non-owner callback' fuer unbekannt).
            # forbid_node (optional) = ein Owner-Admin-Node, der nicht laufen darf (Lock). cron_key (optional) =
            # cron_enable.<key> wird auf 'true' vorgesetzt + muss unveraendert bleiben (Member kann nicht togglen).
            if ($action -eq 'member_route') {
                [long]$sender = [long]$tc.sender_uid
                $expectNode = "$($tc.expect_node)"
                if ($tc.cron_key) {
                    $prep = "INSERT INTO core.config (package, category, key, value) VALUES ('core','cron_enable','$($tc.cron_key)','true') ON CONFLICT (category, key) DO UPDATE SET value = 'true';"
                    $p = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $prep)
                    if ($p.Code -ne 0) { Write-Host "    [FAIL] DB-Vorbereitung (cron_enable) fehlgeschlagen: $($p.Output -join "`n")" -ForegroundColor Red; $failed++; continue }
                }
                # Textkatalog (lang:-Picker): lang_person (optional) = deren family-Sprache vorab auf lang_before setzen, danach
                # muss sie expect_lang sein (eigene Sprache gesetzt bzw. fremde Person unveraendert).
                if ($tc.lang_person) {
                    $prep = "UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', (SELECT jsonb_agg(CASE WHEN p->>'person_id' = '$($tc.lang_person)' THEN p || jsonb_build_object('language', '$($tc.lang_before)') ELSE p END) FROM jsonb_array_elements(metadata->'facts'->'persons') p)) WHERE name = 'family';"
                    $p = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $prep)
                    if ($p.Code -ne 0) { Write-Host "    [FAIL] DB-Vorbereitung (language) fehlgeschlagen: $($p.Output -join "`n")" -ForegroundColor Red; $failed++; continue }
                }
                # Bot-Persona (persona:-Picker): persona_person vorab auf persona_before, danach muss sie expect_persona sein.
                if ($tc.persona_person -and -not (Set-TestPersonaFact -Container $Container -PersonId "$($tc.persona_person)" -Code "$($tc.persona_before)")) {
                    Write-Host "    [FAIL] DB-Vorbereitung (persona) fehlgeschlagen" -ForegroundColor Red; $failed++; continue
                }
                $orchBase = Get-MaxExecId $OrchWfId
                Send-TelegramCallback $sender $sender "$($tc.callback_data)"
                $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
                if (-not $orch) { Write-Host "    [FAIL] Keine Orchestrator-Execution gefunden (Timeout)." -ForegroundColor Red; $failed++; continue }
                $nodes    = Get-RunNodes $orch
                $ranExpect = $nodes -contains $expectNode
                $forbidAbsent = (-not $tc.forbid_node) -or (-not ($nodes -contains "$($tc.forbid_node)"))
                if ($tc.lang_person) {
                    $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT p->>'language' FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') p WHERE c.name = 'family' AND p->>'person_id' = '$($tc.lang_person)';")
                    $langVal = ($q.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)
                    if ($langVal -ne "$($tc.expect_lang)") { $forbidAbsent = $false; Write-Host "    Sprache von $($tc.lang_person) = '$langVal' (erwartet $($tc.expect_lang))" -ForegroundColor Red }
                }
                if ($tc.persona_person) {
                    $perVal = Get-TestPersonaFact -Container $Container -PersonId "$($tc.persona_person)"
                    if ("$perVal" -ne "$($tc.expect_persona)") { $forbidAbsent = $false; Write-Host "    Persona von $($tc.persona_person) = '$perVal' (erwartet '$($tc.expect_persona)')" -ForegroundColor Red }
                    [void](Set-TestPersonaFact -Container $Container -PersonId "$($tc.persona_person)" -Code '')   # self-contained: neutral hinterlassen
                }
                $cronOk = $true; $cronVal = 'n/a'
                if ($tc.cron_key) {
                    $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT value FROM core.config WHERE category='cron_enable' AND key='$($tc.cron_key)';")
                    $cronVal = ($q.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ -in @('true', 'false') } | Select-Object -First 1)
                    $cronOk = ($cronVal -eq 'true')   # unveraendert -> das Mitglied konnte den Owner-Cron nicht umschalten
                }
                $txtOk = Test-CaseTexts $tc
                Write-Host "    Orchestrator: id=$($orch.id) status=$($orch.status) ranNode($expectNode)=$ranExpect forbid($($tc.forbid_node))_absent=$forbidAbsent cron_unchanged=$cronOk($cronVal) texts=$txtOk"
                if ($orch.status -eq 'success' -and $ranExpect -and $forbidAbsent -and $cronOk -and $txtOk) {
                    $passed++; Write-Host "    [PASS]" -ForegroundColor Green
                } else {
                    $failed++; Write-Host "    [FAIL] member-route/lock stimmt nicht (status=$($orch.status), ran($expectNode)=$ranExpect, forbid_absent=$forbidAbsent, cron_unchanged=$cronOk)" -ForegroundColor Red
                }
                continue
            }

            [long]$target = [long]$tc.target_uid
            # 'block' | 'unblock'
            $expectNode = if ($action -eq 'block') { 'Run block knocker' } else { 'Run unblock knocker' }
            # Self-contained: block-Fall -> Ziel vorher entsperren; unblock-Fall -> vorher sperren.
            $prep = if ($action -eq 'block') {
                "DELETE FROM agent.access_blocks WHERE telegram_user_id = $target;"
            } else {
                "INSERT INTO agent.access_blocks (telegram_user_id) VALUES ($target) ON CONFLICT DO NOTHING;"
            }
            $p = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $prep)
            if ($p.Code -ne 0) { Write-Host "    [FAIL] DB-Vorbereitung fehlgeschlagen: $($p.Output -join "`n")" -ForegroundColor Red; $failed++; continue }

            $orchBase = Get-MaxExecId $OrchWfId
            Send-TelegramCallback $PairedUid $PairedUid ('{0}:{1}' -f $action, $target)
            $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
            if (-not $orch) { Write-Host "    [FAIL] Keine Orchestrator-Execution gefunden (Timeout)." -ForegroundColor Red; $failed++; continue }
            $nodes   = Get-RunNodes $orch
            $ranNode = $nodes -contains $expectNode

            $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT count(*) FROM agent.access_blocks WHERE telegram_user_id = $target;")
            $cntLine = ($q.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)
            $cnt = if ($q.Code -eq 0 -and $cntLine) { [int]$cntLine } else { -1 }
            $dbOk = if ($action -eq 'block') { $cnt -eq 1 } else { $cnt -eq 0 }

            $txtOk = Test-CaseTexts $tc
            Write-Host "    Orchestrator: id=$($orch.id) status=$($orch.status) ranNode($expectNode)=$ranNode access_blocks_count=$cnt texts=$txtOk"
            if ($orch.status -eq 'success' -and $ranNode -and $dbOk -and $txtOk) {
                $passed++; Write-Host "    [PASS]" -ForegroundColor Green
            } else {
                $failed++; Write-Host "    [FAIL] callback-Wiring/DB stimmt nicht (status=$($orch.status), ranNode=$ranNode, dbOk=$dbOk, cnt=$cnt)" -ForegroundColor Red
            }
            continue
        }

        # ================= NODE_RAN: feuert message oder callback -> asserted welcher Top-Level-Knoten lief ====
        # Generischer Zweig fuer deterministische Orchestrator-Knoten ohne eigene route/hitl/knock/callback-
        # Semantik (z. B. Welcome/Help-Callback-Zweige): optional einen Onboarding-Vorzustand seeden -> Update
        # feuern (message oder callback je `update`) -> pruefen, dass `expected_node` im runData steht und die
        # Execution success ist. Damit laufen die deterministischen Zweige, die kein Routing/keinen Write
        # haben (Send welcome back/new, Send help cb), ueber den echten Eingang.
        if ($tc.kind -eq 'node_ran') {
            # Optional: Onboarding-Vorzustand setzen (Welcome zurueck = completed; Welcome neu = unknown).
            # Self-contained je Case (wie die callback-Faelle ihre Sperre/Config vorbereiten).
            if ($tc.onboarding) {
                try { Set-TestHouseholdOnboarding -Container $Container -Status "$($tc.onboarding)" }
                catch { Write-Host "    [FAIL] $($_.Exception.Message)" -ForegroundColor Red; $failed++; continue }
            }
            # Optionale Karte-offen-Sperr-Zeile seeden (hitl_pending.chat = Chat der Zeile, Default der Fall-Chat;
            # expired=true -> bereits abgelaufen). Self-contained: die Zeile wird nach dem Fall wieder entfernt.
            if ($tc.hitl_pending) {
                $hpChat = if ($tc.hitl_pending.chat) { "$($tc.hitl_pending.chat)" } else { "$chatId" }
                $hpTimes = if ($tc.hitl_pending.expired) { "now() - interval '30 minutes', now() - interval '1 minute'" } else { "now(), now() + interval '15 minutes'" }
                $hpOwn = if ($tc.hitl_pending.own_card -eq $false) { 'false' } else { 'true' }
                $hp = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', "INSERT INTO agent.hitl_pending (chat_id, execution_id, own_card, opened_at, expires_at) VALUES ($hpChat, 'ingress-$($tc.id)', $hpOwn, $hpTimes);")
                if ($hp.Code -ne 0) { Write-Host "    [FAIL] hitl_pending-Seed fehlgeschlagen: $($hp.Output -join "`n")" -ForegroundColor Red; $failed++; continue }
            }
            # pre_sql (optional): freie Vorbereitung im Substrat VOR dem Update (Bot mit Gesicht: Sticker-Bremse leeren,
            # endgueltig bestaetigte Karte dieses Laufs seeden). Nur erfundene Testdaten; Aufraeumen per post_sql.
            if ($tc.pre_sql) {
                $ps = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "$($tc.pre_sql)")
                if ($ps.Code -ne 0) { Write-Host "    [FAIL] pre_sql fehlgeschlagen: $($ps.Output -join "`n")" -ForegroundColor Red; $failed++; continue }
            }

            # before (optional): fruehere Zuege {text, chat_id?, from_uid?} durch den echten Eingang, je bis zum Ende abgewartet; das
            # Gedaechtnis bleibt stehen (Agenten-Wechsel: der Folgezug liest den vorigen Zug aus dem Router-Gedaechtnis). Ein Zug aus
            # einem anderen Chat leert vorher dessen Gedaechtnis. Die Sub-Basis unten zaehlt erst danach.
            $beforeOk = $true
            foreach ($bt in @($tc.before)) {
                if (-not $bt) { continue }
                [long]$btChat = if ($bt.chat_id) { [long]$bt.chat_id } else { $chatId }
                [long]$btFrom = if ($bt.from_uid) { [long]$bt.from_uid } else { $fromUid }
                if ($btChat -ne $chatId) { Clear-ChatSessionMemory -Container $Container -SessionId "$btChat" }
                $btBase = Get-MaxExecId $OrchWfId
                Send-TelegramUpdate $btChat $btFrom "$($bt.text)" | Out-Null
                $btExec = Wait-NewExecTerminal $OrchWfId $btBase $Timeout
                if (-not $btExec -or $btExec.status -ne 'success') { $beforeOk = $false; break }
            }
            if (-not $beforeOk) { Write-Host "    [FAIL] Vorzug (before) lief nicht erfolgreich durch" -ForegroundColor Red; $failed++; continue }
            if ($tc.before) { Clear-MockTelegramRequests -Container $Container }

            # Optionale Sub-Execution-Assertion. Der Core-first-Gate-Redirect ('Core onboarding required')
            # bzw. der durchgelassene 'Finance Agent' laufen in der finance/advisor-Sub, nicht im Orchestrator-
            # runData (Get-RunNodes prueft Top-Level-Orchestrator-Knoten). expected_sub = Sub-Workflow-Name ->
            # dort wird expected_node geprueft (der route-Kind erreicht die Sub-Execution analog).
            $subWfId = $null; $subBase = 0
            if ($tc.expected_sub) {
                $subWf = $wfList.data | Where-Object { $_.name -eq "$($tc.expected_sub)" } | Select-Object -First 1
                if (-not $subWf) { Write-Host "    [FAIL] Sub-Workflow '$($tc.expected_sub)' nicht gefunden." -ForegroundColor Red; $failed++; continue }
                $subWfId = $subWf.id; $subBase = Get-MaxExecId $subWfId
            }

            # Bot-Persona: persona_person vorab auf persona_before setzen; expect_system_tail = Teilstring, der im Ende des
            # System-Prompts eines Mock-LLM-Aufrufs stehen muss (Runtime-Flag erreicht das Modell; Mock loggt system_tail).
            if ($tc.persona_person -and -not (Set-TestPersonaFact -Container $Container -PersonId "$($tc.persona_person)" -Code "$($tc.persona_before)")) {
                Write-Host "    [FAIL] DB-Vorbereitung (persona) fehlgeschlagen" -ForegroundColor Red; $failed++; continue
            }
            if ($tc.expect_system_tail) { Save-ReplayLost; Clear-MockLlmRequests -Container $Container }

            if ($tc.as_child -and -not (Set-TestChildPairing $true)) { Write-Host "    [FAIL] Kind-Pairing (as_child) fehlgeschlagen" -ForegroundColor Red; $failed++; continue }; if ($tc.cards -and -not (Set-TestCardRenderer -Container $Container -On:("$($tc.cards)" -eq 'on') -Off:("$($tc.cards)" -eq 'off'))) { Write-Host "    [FAIL] Bild-Maler liess sich nicht auf '$($tc.cards)' schalten" -ForegroundColor Red; $failed++; continue }
            if ($tc.fail_tg) { Set-MockTelegramFail $tc.fail_tg $true }
            try {
                $orchBase = Get-MaxExecId $OrchWfId
                if ("$($tc.update)" -eq 'callback') {
                    # callback_query.from.id muss der gepairte Owner sein (sonst verwirft 'Callback owner?'); chat_id
                    # = callback_query.message.chat.id (die Welcome-Buttons sitzen in der Owner-Nachricht).
                    Send-TelegramCallback $fromUid $chatId "$($tc.callback_data)" "$($tc.callback_caption)"
                } else {
                    Send-TelegramUpdate $chatId $fromUid $tc.text "$($tc.voice_file_id)" '' $tc.message_extra ($tc.from_is_bot -eq $true) | Out-Null
                }
                $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
            } finally {
                if ($tc.fail_tg) { Set-MockTelegramFail $tc.fail_tg $false }
                if ($tc.as_child) { [void](Set-TestChildPairing $false) }
            }
            if ($tc.hitl_pending) { Clear-HitlPending -Container $Container }
            # check_sql (optional): Wirkung in der DB, VOR post_sql; die Abfrage muss genau 't' liefern. expect_tg_method (optional):
            # eine abgefangene Bot-API-Methode dieses Falls (z. B. editMessageText nach einem Knopf-Tipp).
            $effectOk = $true
            if ($tc.check_sql) {
                $cs = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "$($tc.check_sql)")
                $csVal = "$($cs.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)"
                if ($cs.Code -ne 0 -or $csVal -ne 't') { $effectOk = $false; Write-Host "    check_sql lieferte '$csVal' (erwartet t)" -ForegroundColor Red }
            }
            # Der Knopf-Ausgang (core.sub_mark_tapped) wartet nicht -> die Methode kann kurz nach dem Orchestrator-Ende ankommen.
            for ($tgTry = 0; $tc.expect_tg_method -and $tgTry -lt 15; $tgTry++) { if (@(Get-MockTelegramRequests -Container $Container) | Where-Object { $_.method -eq "$($tc.expect_tg_method)" }) { break }; Start-Sleep -Seconds 1 }
            if ($tc.expect_tg_method -and $tgTry -ge 15) { $effectOk = $false; Write-Host "    keine abgefangene Methode $($tc.expect_tg_method)" -ForegroundColor Red }
            if ($tc.post_sql) { [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "$($tc.post_sql)")) }
            if (-not $orch) { Write-Host "    [FAIL] Keine Orchestrator-Execution gefunden (Timeout)." -ForegroundColor Red; $failed++; continue }

            if ($subWfId) {
                $sub = Wait-NewExecTerminal $subWfId $subBase $Timeout
                if (-not $sub) { Write-Host "    [FAIL] Keine $($tc.expected_sub)-Sub-Execution gefunden (Timeout)." -ForegroundColor Red; $failed++; continue }
                $subNodes = Get-RunNodes $sub
                $ranNode = $subNodes -contains "$($tc.expected_node)"
                # Optional: die Knoten-Ausgabe muss einen Text enthalten bzw. darf ihn nicht enthalten (z. B. einen
                # deterministisch angehaengten Prompt-Abschnitt; das Gegenstueck belegt, dass er nicht immer erscheint).
                # expected_not_ran = Knoten, die in der Sub-Execution nicht laufen duerfen (z. B. der Agent hinter einem Tor).
                $outOk = $true
                foreach ($nr in @($tc.expected_not_ran)) {
                    if ($nr -and ($subNodes -contains "$nr")) { $outOk = $false; Write-Host "    Sub-Knoten '$nr' lief, darf aber nicht" -ForegroundColor Red }
                }
                if ($tc.expected_output_contains -or $tc.expected_output_not_contains) {
                    $outText = Get-NodeOutputText $sub "$($tc.expected_node)"
                    if ($tc.expected_output_contains)     { $outOk = $outOk -and $outText.Contains("$($tc.expected_output_contains)") }
                    if ($tc.expected_output_not_contains) { $outOk = $outOk -and $outText -ne '' -and -not $outText.Contains("$($tc.expected_output_not_contains)") }
                }
                # expect_task_contains: jeder Teiltext muss in der kompakten JSON-Ausgabe des Knotens stehen (z. B. '"task":"<Satz>"' =
                # task endet direkt nach dem Satz; ohne schliessendes Anfuehrungszeichen = task beginnt mit dem Satz).
                if ($tc.expect_task_contains) {
                    $taskText = Get-NodeOutputText $sub "$($tc.expected_node)"
                    foreach ($frag in @($tc.expect_task_contains)) {
                        if (-not $taskText.Contains("$frag")) { $outOk = $false; Write-Host "    Ausgabe von '$($tc.expected_node)' ohne: $frag" -ForegroundColor Red }
                    }
                    if ($Verbose -or -not $outOk) { Write-Host "    Ausgabe: $taskText" }
                }
                $txtOk = Test-CaseTexts $tc
                Write-Host "    Orchestrator: id=$($orch.id) status=$($orch.status); Sub ($($tc.expected_sub)): id=$($sub.id) status=$($sub.status) ranNode($($tc.expected_node))=$ranNode outputOk=$outOk texts=$txtOk"
                if ($orch.status -eq 'success' -and $sub.status -eq 'success' -and $ranNode -and $outOk -and $txtOk) {
                    $passed++; Write-Host "    [PASS]" -ForegroundColor Green
                } else {
                    $failed++; Write-Host "    [FAIL] erwarteter Sub-Knoten lief nicht / Ausgabe falsch / Execution nicht success (orch=$($orch.status), sub=$($sub.status), ranNode=$ranNode, outputOk=$outOk)" -ForegroundColor Red
                }
                continue
            }

            $runNodes = Get-RunNodes $orch
            $ranNode = $runNodes -contains "$($tc.expected_node)"
            # Optional wie im Sub-Zweig: Ausgabe-Text des Knotens; dazu expected_not_node = ein Knoten, der nicht laufen darf.
            $outOk = $true
            if ($tc.expected_output_contains -or $tc.expected_output_not_contains) {
                $outText = Get-NodeOutputText $orch "$($tc.expected_node)"
                if ($tc.expected_output_contains)     { $outOk = $outOk -and $outText.Contains("$($tc.expected_output_contains)") }
                if ($tc.expected_output_not_contains) { $outOk = $outOk -and $outText -ne '' -and -not $outText.Contains("$($tc.expected_output_not_contains)") }
            }
            $notRanOk = (-not ($tc.expected_not_node -and ($runNodes -contains "$($tc.expected_not_node)"))) -and $effectOk
            $txtOk = Test-CaseTexts $tc
            if ($tc.expect_system_tail) {
                $tails = @(Get-MockLlmRequests -Container $Container | ForEach-Object { [string]$_.system_tail })
                if (-not ($tails | Where-Object { $_.Contains("$($tc.expect_system_tail)") })) {
                    $outOk = $false; Write-Host "    System-Prompt-Ende ohne '$($tc.expect_system_tail)' ($($tails.Count) LLM-Aufruf(e))" -ForegroundColor Red
                }
            }
            # expect_router_memory: die juengste ai-Zeile des Router-Gedaechtnisses dieses Chats (Router memory signal setzt
            # eine eigene Router-Fassung nach einem Spezialisten aufs Signal zurueck).
            if ($tc.expect_router_memory) {
                $memSql = "SELECT message->>'content' FROM agent.orchestrator_chat_memory WHERE session_id = '$([long]$tc.chat_id)' AND message->>'type' = 'ai' ORDER BY id DESC LIMIT 1;"
                $mem = "$((Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', $memSql)).Output | Select-Object -First 1)".Trim()
                if ($mem -ne "$($tc.expect_router_memory)") {
                    $outOk = $false; Write-Host "    Router-Gedaechtnis: erwartet '$($tc.expect_router_memory)', got '$mem'" -ForegroundColor Red
                }
            }
            if ($tc.persona_person) { [void](Set-TestPersonaFact -Container $Container -PersonId "$($tc.persona_person)" -Code '') }   # self-contained: neutral hinterlassen
            $outcome = @(Get-RunOutcomeProblems $tc $orch); foreach ($op in $outcome) { Write-Host "    $op" -ForegroundColor Red }; Write-Host "    Orchestrator: id=$($orch.id) status=$($orch.status) ranNode($($tc.expected_node))=$ranNode outputOk=$outOk notRanOk=$notRanOk texts=$txtOk"
            if ($outcome.Count -eq 0 -and $ranNode -and $outOk -and $notRanOk -and $txtOk) {
                $passed++; Write-Host "    [PASS]" -ForegroundColor Green
            } else {
                # diag_nodes (Case-Feld): bei Rot die Ausgabe dieser Orchestrator-Knoten (gekuerzt), z. B. die Kette des Abgabe-Netzes.
                foreach ($dn in @($tc.diag_nodes)) { if ($dn) { $dt = Get-NodeOutputText $orch "$dn"; Write-Host "    Knoten '$dn': $(if ($dt) { $dt.Substring(0, [Math]::Min(800, $dt.Length)) } else { '(lief nicht)' })" -ForegroundColor DarkGray } }
                $failed++; Write-Host "    [FAIL] erwarteter Knoten lief nicht / Ausgabe falsch / verbotener Knoten lief / Execution nicht success (status=$($orch.status), ranNode=$ranNode, outputOk=$outOk, notRanOk=$notRanOk)" -ForegroundColor Red
            }
            continue
        }

        # ================= PAIRING_LANG (Textkatalog): Einladung -> Einloesen mit Telegram-language_code ->
        # Owner bestaetigt -> das neue Mitglied (noch ohne eigene Sprache) bekommt den Sprach-Picker, die App-Sprache als
        # 👉-Vorschlag markiert; family bleibt ohne language (nie still gesetzt). Self-contained: eigene Person
        # (person_id/first_name aus dem Case), ihre telegram_user_id/language werden vorab entfernt, frischer Code je Lauf.
        if ($tc.kind -eq 'pairing_lang') {
            $pairPerson = "$($tc.person_id)"
            $code = 'RIP' + (Get-Random -Minimum 10000000 -Maximum 99999999)
            $prep = @"
DELETE FROM agent.pairing_state WHERE person_id = '$pairPerson';
SELECT agent.fn_set_context_facts(jsonb_build_object('context_name','family','facts', jsonb_build_object('persons', jsonb_build_array(
  jsonb_build_object('person_id','$pairPerson','first_name','$($tc.first_name)','last_name','Ingress','role','partner','birth_date','1990-01-01')))));
UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', (SELECT jsonb_agg(CASE WHEN p->>'person_id' = '$pairPerson' THEN (p - 'telegram_user_id') - 'language' ELSE p END) FROM jsonb_array_elements(metadata->'facts'->'persons') p)) WHERE name = 'family';
SELECT agent.fn_arm_pairing_challenge(jsonb_build_object('role','partner','challenge','$code','person_id','$pairPerson'));
"@
            $p = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-v', 'ON_ERROR_STOP=1', '-c', $prep)
            if ($p.Code -ne 0) { Write-Host "    [FAIL] DB-Vorbereitung (Einladung) fehlgeschlagen: $($p.Output -join "`n")" -ForegroundColor Red; $failed++; continue }

            # (1) Mitglied loest den Code ein (mit Telegram-App-Sprache) -> Claim staged.
            $orchBase = Get-MaxExecId $OrchWfId
            Send-TelegramUpdate $fromUid $fromUid "/start $code" '' "$($tc.language_code)" | Out-Null
            $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
            if (-not $orch) { Write-Host "    [FAIL] Claim: keine Orchestrator-Execution (Timeout)." -ForegroundColor Red; $failed++; continue }
            $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT id || '|' || COALESCE(language_hint, '') FROM agent.pairing_state WHERE challenge = '$code';")
            $row = ($q.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\d+\|' } | Select-Object -First 1)
            if (-not $row) { Write-Host "    [FAIL] Claim: keine pairing_state-Zeile zum Code." -ForegroundColor Red; $failed++; continue }
            $pairId = $row.Split('|')[0]; $hint = $row.Split('|')[1]

            # (2) Owner bestaetigt -> Bestaetigt-Text + Picker an das Mitglied.
            Clear-MockTelegramRequests -Container $Container
            $orchBase = Get-MaxExecId $OrchWfId
            Send-TelegramCallback $PairedUid $PairedUid "confirm:$pairId"
            $orch = Wait-NewExecTerminal $OrchWfId $orchBase $Timeout
            if (-not $orch) { Write-Host "    [FAIL] Confirm: keine Orchestrator-Execution (Timeout)." -ForegroundColor Red; $failed++; continue }
            $ranPicker = (Get-RunNodes $orch) -contains 'Send member language picker'
            $q = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tA', '-c', "SELECT COALESCE(p->>'language', '<none>') FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') p WHERE c.name = 'family' AND p->>'person_id' = '$pairPerson';")
            $famLang = ($q.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)
            $txtOk = Test-CaseTexts $tc
            $hintOk = ($hint -eq "$($tc.expect_hint)")
            Write-Host "    Orchestrator: id=$($orch.id) status=$($orch.status) language_hint=$hint ranNode(Send member language picker)=$ranPicker family.language=$famLang texts=$txtOk"
            if ($orch.status -eq 'success' -and $hintOk -and $ranPicker -and $famLang -eq '<none>' -and $txtOk) {
                $passed++; Write-Host "    [PASS]" -ForegroundColor Green
            } else {
                $failed++; Write-Host "    [FAIL] Pairing-Sprachvorschlag stimmt nicht (status=$($orch.status), hint=$hint erwartet $($tc.expect_hint), picker=$ranPicker, family.language=$famLang, texts=$txtOk)" -ForegroundColor Red
            }
            continue
        }

        # ================= BURST (Eingangs-Buendelung, agent.ingress_buffer): mehrere Updates gleichzeitig =================
        # Wie Telegram "Weiterleiten mit Kommentar" (zwei Updates ~0,4 s) bzw. Alben liefert: alle Updates des Falls
        # parallel an den echten Webhook. Assert: genau expect_processed Laeufe erreichen 'Trigger normalize' (die
        # anderen enden nach 'Ingress action' still), alle success; expect_together = Teiltexte, die gemeinsam in der
        # Ausgabe eines verarbeiteten Laufs stehen (das zusammengefuehrte Update; together_node = anderer Node, z. B. die
        # Marker-Normalisierung; forbid_together = Teiltexte, die dort nie stehen duerfen). revoke_claim = fail-open-Probe.
        if ($tc.kind -eq 'burst') {
            $burstUpdates = Build-BurstUpdates $tc $chatId $fromUid
            $grantees = @()
            if ($tc.revoke_claim) { $grantees = @(Revoke-IngressClaim -Container $Container) }
            $orchBase = Get-MaxExecId $OrchWfId
            try {
                Send-TelegramBurst $burstUpdates
                $execs = @(Wait-NewExecsTerminal $OrchWfId $orchBase $burstUpdates.Count $Timeout)
            } finally {
                if ($tc.revoke_claim) { Grant-IngressClaim -Container $Container -Roles $grantees }
            }
            $processed = @($execs | Where-Object { (Get-RunNodes $_) -contains 'Trigger normalize' })
            $allOk = ($execs.Count -eq $burstUpdates.Count) -and -not ($execs | Where-Object { $_.status -ne 'success' })
            $togetherOk = $true
            if ($tc.expect_together) {
                $togetherNode = if ($tc.together_node) { "$($tc.together_node)" } else { 'Trigger normalize' }
                # forbid_together = Teiltexte, die in der Ausgabe desselben Nodes nie stehen duerfen (z. B. der Dateiname)
                $togetherOk = [bool]($processed | Where-Object {
                    $o = Get-NodeOutputText $_ $togetherNode
                    -not (@($tc.expect_together) | Where-Object { -not $o.Contains("$_") }) -and
                    -not (@($tc.forbid_together) | Where-Object { $_ -and $o.Contains("$_") })
                })
            }
            $maxRuns = ($execs | ForEach-Object { @($_.data.resultData.runData.'Ingress claim').Count } | Measure-Object -Maximum).Maximum
            Write-Host "    Executions: $($execs.Count)/$($burstUpdates.Count) (status: $((@($execs | ForEach-Object { $_.status }) -join ','))), verarbeitet: $($processed.Count) (erwartet $($tc.expect_processed)), gemeinsam: $togetherOk, max. Claim-Runden: $maxRuns"
            if ($allOk -and $processed.Count -eq [int]$tc.expect_processed -and $togetherOk) {
                $passed++; Write-Host "    [PASS]" -ForegroundColor Green
            } else {
                $failed++; Write-Host "    [FAIL] Buendelung stimmt nicht (alle success=$allOk, verarbeitet=$($processed.Count), gemeinsam=$togetherOk)" -ForegroundColor Red
                if ($Verbose) { foreach ($e in $processed) { Write-Host "      $($e.id): $((Get-NodeOutputText $e 'Trigger normalize'))" -ForegroundColor DarkGray } }
            }
            continue
        }

        Write-Host "    [FAIL] Unbekannter Case-kind '$($tc.kind)'." -ForegroundColor Red; $failed++
    } catch {
        # Jede unerwartete Ausnahme im Fall ist ein roter Fall, kein Ende des Laufs: die uebrigen Faelle laufen weiter, der
        # Exit-Code bleibt ungleich 0. Haeufigster Anlass: HTTP 500 vom Eingang unter Last (docs/reference/scripts.md, Flakiness-Mechanik).
        # Gemeinsamer Helfer (test_n8n_state.ps1, Fall-Abbruch): Grund, Skriptzeile, Hinweis, geschuetztes Aufraeumen (offene Karten und
        # Sperr-Zeilen wuerden sonst den Folgefall rot machen). Gezaehlt wird hier, im selben Bereich wie $failed.
        $failed++
        Write-CaseAbort -ErrorRecord $_ -CaseId $tc.id -Cleanup {
            if ($tc.owner_lang) { Set-OwnerLanguage -Container $Container -Code 'de' }
            if ($tc.post_sql) { [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "$($tc.post_sql)")) }
            Clear-RunLeftovers
        }
    }
} } finally { Stop-KernCases }
if ($personaDirty) { [void](Set-TestPersonaFact -Container $Container -PersonId $personaDirty -Code '') }

Clear-RunLeftovers

Save-ReplayLost
Write-Host ""
Write-Host "  [replay] Werkzeugaufrufe behalten beim Zurueckspielen ihre Angaben"
if ($replayLost.Count -gt 0) { $failed++; Write-Host "    [FAIL] ohne Angaben zurueckgespielt: $(($replayLost | Sort-Object -Unique) -join ', ')" -ForegroundColor Red }
else { $passed++; Write-Host "    [PASS]" -ForegroundColor Green }

$failed += Assert-ForceAbortFired $ForceAbortId

Write-Host ""
Write-Host ("-" * 64)
Write-AbortedCases
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
Write-Host "$passed/$($cases.Count + 1) Faelle bestanden, $failed fehlgeschlagen." -ForegroundColor $color
Write-Host ""
exit $failed
