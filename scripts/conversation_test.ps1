#Requires -Version 7.6
# Durchspiel-Werkzeug: fuehrt Gespraeche wie ein Mensch ueber den echten Eingang des Dienstes kern
# (Freitext, /befehl, Knopf-Tipp; Absender Owner oder Mitglied) und schreibt jede Bot-Ausgabe je Runde auf:
# Text, Knoepfe, Sticker, Reaktion, Knopf-Quittung, dazu welcher Agent lief, HITL-Karten und Kosten der Runde.
# Ueber den Inhalt urteilt es nicht; jede Runde misst es mit der Laien-Messung (Form: lib/lay_metrics.ps1, ein Verstoss ist
# ein Fehler). Optionale Pruefungen je Runde (expect_texts / forbid_texts / expect_agent) sind fuer die feste
# Vorher/Nachher-Abnahme gedacht. Faelle: tests/agent/cross/conversation_cases.json.
#
# Eingang: Das Update liegt in der Telegram-Attrappe, der Test-Dienst (Start-TestKern in lib/test_stack.ps1) holt es dort ab wie bei
# Telegram. Ein Fall kann mehrere Runden fahren, ohne das Gedaechtnis dazwischen zu leeren (einmal je Fall), auch mit dem echten Modell.
#
# Fall: { id, name, sender: owner|member, start: onboarding_done|member_confirmed|no_cash_account|household_open|fresh_household,
#         hitl: decline|approve (Default decline), mock_fresh_memory: true (nur Mock: Chat-Gedaechtnis vor jeder Runde leeren),
#         setup_sql / precondition_sql / teardown_sql (optional, nach dem Startzustand; Regeln wie in den anderen Treibern:
#         Invoke-TestCaseSetup / Register-TestCaseTeardown in dev/test_n8n_state.ps1, __E2E__-Entitaeten, fn_clear_e2e_data danach),
#         router_history (fruehere Spezialisten-Zuege im Gedaechtnis von Router und Agenten, lib/router_history.ps1),
#         memory_sql (SQL-Bedingung, unmittelbar vor Runde 1 geprueft, z. B. Zahl der proaktiven Zeilen; falsch = Fall bricht ab),
#         expect_shape: {"<Knoten>": {"<Feld>": "<Text aus ConvertTo-ShapeValue>"}} (in jeder Runde gegen die Form des Laufs; Abweichung =
#         rot als "Zustand verfehlt", zaehlt nicht zu F; Get-ExpectShapeFailures in dev/lib/run_outcome_checks.ps1; nur fuer Faelle,
#         deren Runden den Knoten durchlaufen: ein Knopf-Tipp am Router vorbei ergibt "missing"),
#         mock_only: true (nur Attrappe, mit -Real uebersprungen; Select-RunnableCase in dev/lib/run_outcome_checks.ps1),
#         turns: [ { text: "hallo" } | { tap: "<callback_data>" } | { doc: "<file_id>", caption: "...", [file_name, mime_type] },
#                  optional expect_texts, forbid_texts, expect_agent, expect_node, hitl (ueberschreibt die Fall-Vorgabe fuer diese Runde),
#                  timeout_s, expect_sql: [ { sql: "SELECT ...", equals: "<Wert>" } ] (nach der Runde, erste Zeile gleich equals),
#                  lay: "off" (Runde ohne Laien-Messung, nur zusammen mit notes: Grund), expect_cards: <Zahl der Karten dieser Runde>,
#                  expect_card_texts / forbid_card_texts: [Texte] im / nicht im Text einer Karte dieser Runde, je Karte geprueft, die
#                  Antwort zaehlt nicht (Get-CardTextFailures, dev/lib/run_outcome_checks.ps1; ohne Karte: expect rot, forbid erfuellt),
#                  stop_on_fail: true (rote Runde bricht den Fall ab, die Folgerunden haetten keinen Boden),
#                  expect_fail: {symptom, class, main_route_rows} (die Runde verlangt Weiterleiten und muss genau so scheitern:
#                  Symptom und Klasse aus Get-RouterFailSymptom / Get-RouterFailClass in dev/lib/run_outcome_checks.ps1),
#                  expect_c2_form: true|false (zeigt eine main_route-Zeile der Runde die Form C2, Test-C2Form ebenda),
#                  expected_behavior: Rubric fuer judge_eval (nur -Real, ein Eintrag je Runde im Judge-Bundle) ] }
# Ein /befehl ist ein Text mit fuehrendem Schraegstrich. Startzustand: alle Onboarding-Abschnitte completed, keine
# Berater-Plaene, Owner (Fixture-Person) und Mitglied (Fixture-Person Lena) gepairt, Sprache de, Persona neutral.
# no_cash_account = wie onboarding_done, aber ohne aktives Geldkonto (die Fixture-Konten sind nur waehrend des Falls
# geschlossen; Wiederherstellung auch nach Abbruch, Mechanik beim Pfad $ClosedAccountsFile unten). Ein Fall, der Konten
# anlegt, nennt sie mit __E2E__-Praefix, sonst raeumt agent.fn_clear_e2e_data sie nicht weg.
# household_open = wie onboarding_done, aber der Haushalt-Bereich steht auf 'unknown' (Set-TestHouseholdOnboarding; Finanz-Bereiche bleiben
# completed). Der Absender kommt allein aus `sender`: sender owner = Owner bei offenem Haushalt, sender member = bestaetigtes Mitglied
# (Lena, gepairt) bei offenem Haushalt; einen eigenen Mitglied-Start gibt es nicht, member_confirmed setzt den Absender ebenfalls nicht.
# fresh_household = Zustand direkt nach der Installation: Werkszustand-Reset (core.fn_reset_user_data), nur der Owner im
# family-Skelett (gepairt), Haushalt und alle Finanz-Bereiche offen, keine Daten. Danach ist das Substrat leer; der Lauf
# stellt am Ende per Reset + Fixture-Seed den Fixture-Stand wieder her (auch nach Abbruch). Nur auf dem Test-Substrat.
# Die Rubrics einer Runde wissen, wie die Karte entschieden wird: bei hitl approve darf sie das Ergebnis nach der Bestaetigung
# verlangen, bei decline nur die Antwort danach (tests/CLAUDE.md, Flakiness-Absatz zu abgelehnten Karten).
#
# Usage:  .\scripts\conversation_test.ps1 [-Id s1,s2] [-Timeout 120] [-OutDir <Ordner>] [-Verbose]       # gratis, Mock-Modell
#         -MaxCostUsd 2.0 (nur -Real): haelt den Lauf vor der naechsten Runde an, sobald die Summe darueber liegt (0 = aus)
#         -Repeat n: jeder Fall n-mal als <id>#<lauf>, reihum, je Lauf frischer Startzustand; -MaxCostUsd gilt ueber alle Laeufe.
#         Am Ende je Fall die Weiterleit-Zaehlung (Get-RouterFailSummary): n, F (Runde verlangt Weiterleiten, kein Route-Knoten lief),
#         Symptome, Klassen, falsch geroutet, Timeout, Zustand verfehlt, gueltige Runden, Netz; je Runde in .md/.json die Form des Laufs
#         (Format-ExecShape), die main_route-Zeilen und das Netz-Merkmal (Handover check.net, file_net). Danach die Zeile "alle Faelle des
#         Aufrufs" mit Klassen je Symptom, der Zaehlung der Form C2 (weitergeleitet, gescheitert samt main_route-Zeilen je Runde,
#         anderes Scheitern) und dem Ergebnis der Entscheidungs-Tabelle; -MinValid n = Mindestzahl gueltiger Runden dafuer
#         (0 = ohne Ergebnis). Verteiler-Faelle zaehlen dort nicht mit, sie bekommen je Fall "richtig x/n" mit den gerufenen Zielen
#         (Get-RouteCaseSummary). -Repeat hoechstens 60; vor zu hohen Kosten schuetzt -MaxCostUsd.
#         -ForceAbortId s2: wirft am Anfang dieses Falls (zeigt den Abbruch-Pfad ohne Kosten; gemeinsame Absicherung: lib/paid_guard.ps1)
#         .\scripts\conversation_test.ps1 -Real [-Id s2]                                                   # kostet LLM-Credits
#         .\scripts\conversation_test.ps1 -Real -Id oc01,oc29   # einzelne Verteiler-Faelle (tests/agent/core/orch_cases*.json), nur mit Namen
# Beispiel-Runden der Faelle: "hallo", "und jetzt?", "kannst du mich beraten?", "wie viel Geld haben wir?", "/help",
# "da sind gerade 1.200 Euro drauf", "Das Gehalt sind 3000 netto, das kommt am 1." (Mock-Szenarien matchen woertlich, mock_lint C2).
# s6 (Mock-Treffer): "Wir sind nur zu zweit im Haushalt", "Der Haushalt ist damit fertig", "Mein Girokonto ist das __E2E__ Erlenbank Giro",
# "Das waren alle Konten", "Buche bitte am 17.03.2000 eine Ausgabe von 37,40 Euro", "Kontoauszug März von der Erlenbank", "Sparziele überspringe ich erst einmal", "Gehalt sind 2.400 netto".
# ct01 (Mock-Treffer, conversation_cases_router.json): "Kartenprobe: buche eine Ausgabe von 12,34 Euro".
# cr01/cr02/cr04 (Mock-Treffer, conversation_cases_router.json): "Wie viel liegt gerade auf dem Lindenbank Giro";
#   cr06: "Mach den letzten Kontoabgleich beim Girokonto"; cr05: "Leerprobe Verteiler immer leer";
#   cr07: "Kontostand-Abgleich fuer zwei Konten"; cr08: "Leerprobe Verteiler Werkzeug-Form einmal".
#   cr03 (Datei ohne Bildunterschrift, Text des Eingangs): "ohne Bildunterschrift gesendet. [attachment file_id=mock_photo_after_period".
# Voraussetzung: Substrat (bootstrap_test_stack.ps1) + enable_mock_telegram.ps1; ohne -Real zusaetzlich enable_mock_llm.ps1,
# mit -Real das Gegenteil (Assert-LlmGatewayUpstream prueft den tatsaechlichen Upstream); -Real sperrt der Owner-Fenster-Hook.
# Ausgabe: .local/conversation_runs/<Zeit>-<mock|real>.md (lesbar) + .json (maschinenlesbar), Pfad am Ende.
# -Shard k/n: nur Block k von n der Faelle (Select-TestShard, scripts/lib/test_common.ps1; je Block ein frisches Substrat in der CI).
# Exit-Code = Anzahl Fehler (Execution nicht success/Timeout, Setup-Fehler, verletzte expect_*/forbid_*, Laien-Regel).
param(
    [string[]]$Id,
    [string]$Shard,
    [switch]$Real,
    [int]$Timeout = 120,
    [double]$MaxCostUsd = 2.0,
    [string]$ForceAbortId,
    [ValidateRange(1, 60)][int]$Repeat = 1,
    [ValidateRange(0, 1000)][int]$MinValid = 0,
    [string]$CasesFile,
    [string]$OutDir,
    [switch]$Verbose
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

. "$PSScriptRoot\dev\test_n8n_state.ps1"
. "$PSScriptRoot\lib\paid_guard.ps1"
. "$PSScriptRoot\lib\judge_card_text.ps1"
. "$PSScriptRoot\dev\lib\run_outcome_checks.ps1"
. "$PSScriptRoot\lib\router_history.ps1"
. "$PSScriptRoot\lib\lay_metrics.ps1"
$conn      = Get-TestN8nConnection
$Container = $conn.Container

$state = Get-TestN8nState
if (-not $state.mock_telegram) { throw "Mock-Telegram nicht aktiv (die Antworten des Bots werden dort aufgefangen). Zuerst: .\scripts\dev\enable_mock_telegram.ps1" }
if ($Real) { Assert-LlmGatewayUpstream -Container $Container -Expect real }
else {
    if (-not $state.mock_llm) { throw "Mock-LLM nicht aktiv. Zuerst: .\scripts\dev\enable_mock_llm.ps1 (oder -Real fuer das echte Modell)" }
    Assert-LlmGatewayUpstream -Container $Container -Expect mock
}
$mode = if ($Real) { 'real' } else { 'mock' }

$routeAgents = Get-TestRouteAgent
$prices      = Get-LlmPriceTable -RepoRoot $RepoRoot
$MemberUid   = 880055200   # Fixture-Person Lena (Fixture-Konstante, kein echter Wert)

function Test-HasField($Obj, [string]$Name) { return ($Obj.PSObject.Properties.Name -contains $Name) -and $null -ne $Obj.$Name -and "$($Obj.$Name)" -ne '' }

# --- Eine Runde im Dienst kern -------------------------------------------------------------------------------------------------
# Rein bis auf Get-KernRoundRecord und Wait-KernRound; Selbsttest mit Sollwerten von Hand: dev/run_free_gates_filter_test.ps1. Die Form einer
# Runde traegt die Knoten-Namen des n8n-Verteilers, weil Symptom, Klasse und Zaehlung (dev/lib/run_outcome_checks.ps1) sie lesen.
function Get-KernRoundRecord([string]$Since, [long[]]$Sent) {
    $ids = $Sent -join ','
    return Get-SqlValue @"
WITH r AS (SELECT * FROM agent.runs WHERE kind = 'agent' AND started_at >= '$Since')
SELECT jsonb_build_object(
  'done',  (SELECT count(*) FROM agent.tg_updates WHERE update_id IN ($ids) AND state = 'done'),
  'busy',  (SELECT count(*) FROM agent.tg_updates WHERE state <> 'done') + (SELECT count(*) FROM r WHERE state IN ('running', 'waiting') OR turn IS NOT NULL),
  'codes', (SELECT coalesce(jsonb_agg(code), '[]') FROM agent.tg_updates WHERE update_id IN ($ids) AND code IS NOT NULL),
  'runs',  (SELECT coalesce(jsonb_agg(jsonb_build_object('id', run_id, 'parent', parent_run_id, 'name', name, 'state', state, 'task', task, 'output', output) ORDER BY started_at), '[]') FROM r),
  'steps', (SELECT coalesce(jsonb_agg(jsonb_build_object('run_id', s.run_id, 'kind', s.kind, 'name', s.name, 'ref', s.ref, 'output_tokens', s.output_tokens,
                                                         'content', CASE WHEN s.kind = 'model' THEN s.content END) ORDER BY s.seq), '[]')
              FROM agent.run_steps s JOIN r USING (run_id) WHERE s.kind IN ('model', 'tool')))::text;
"@ | ConvertFrom-Json
}
function Get-RouterRun($Record) { return @($Record.runs | Where-Object { $_.name -ceq 'orchestrator' })[0] }
function Get-MainRouteRows($Record) {
    $r = Get-RouterRun $Record
    foreach ($s in @($Record.steps | Where-Object { $r -and $_.run_id -ceq $r.id -and $_.kind -ceq 'model' })) {
        [pscustomobject]@{ wf = 'agent.orchestrator.main_route'; stop = $s.content.stop; tool_uses = $s.content.tool_uses; texts = $s.content.texts; output_tokens = $s.output_tokens }
    }
}
# Was der Verteiler selbst rief: tools in Aufruf-Reihenfolge, data in der Form von runData (lib/router_history.ps1 liest sie). Der Netz-Lauf
# nach einer Abgabe oder zu einer Datei (Verweis toolu_handover_) steht getrennt in net, er ist keine Entscheidung des Verteilers.
function Get-KernCallData($Record) {
    $r = Get-RouterRun $Record
    $steps = @($Record.steps | Where-Object { $r -and $_.run_id -ceq $r.id -and $_.kind -ceq 'tool' -and $_.name -cmatch '^Call_agent_' })
    $net = @($steps | Where-Object { $_.ref -cmatch '^toolu_handover_' })[-1]
    $left = [System.Collections.Generic.List[object]]@($Record.runs | Where-Object { $r -and $_.parent -ceq $r.id })
    $data = [ordered]@{}; $tools = @(); $texts = @(); $at = 0
    foreach ($s in @($steps | Where-Object { $_ -ne $net })) {
        $agent = $s.name -creplace '^Call_agent_', ''; $node = "Call 'agent.$agent'"; $tools += $node
        $child = @($left | Where-Object { $_.name -ceq $agent })[0]
        if ($child) { [void]$left.Remove($child); $texts += "$($child.output)" }
        $data[$node] = @(@($data[$node]) + @{ startTime = ++$at; data = @{ ai_tool = @(, @(@{ json = @{ output = "$($child.output)" } })) }
                inputOverride = @{ ai_tool = @(, @(@{ json = @{ task = "$($child.task)" } })) } } | Where-Object { $_ })
    }
    return @{ tools = $tools; data = [pscustomobject]$data; net = $net; specialist = "$(@($texts | Sort-Object Length)[-1])" }
}
# Signal-Zeile des Verteilers, gleiche Regeln wie compose() in provisioning/kern/src/ingress/compose.ts.
function Get-RouterSignal([string]$Text, [bool]$Called) {
    $said = $Text.Trim(); $first = ($said -split "`n")[0]
    $react = -not $Called -and $first -match '^\W*REACT\b'
    $signal = if ($said -match '^\W*(NOFRAME|FRAME)\b') { $Matches[1].ToUpperInvariant() } else { '' }
    $line = $first -match '^[^A-Za-z]*(NOFRAME|FRAME)([^A-Za-z]+(LOVE|CHEER|RELIEF|FUN))?[^A-Za-z]*$'
    $mood = if (($react -or ($line -and $signal -ceq 'FRAME')) -and $first -match '\b(LOVE|CHEER|RELIEF|FUN)\b') { $Matches[1].ToUpperInvariant() } else { '' }
    return [pscustomobject]@{ signal = $signal; mood = $mood; react = $react; only = $line -and -not $said.Contains("`n") }
}
# Endete der Verteiler mit einem Werkzeug-Aufruf, traf er die Schrittgrenze: Der Lauf heisst trotzdem done.
function Test-StepLimit($Record) { $last = @(Get-MainRouteRows $Record)[-1]; return [bool]($last -and [long]$last.tool_uses -gt 0) }
function Get-KernRoundStatus($Record) {
    if (@($Record.codes).Count -or @($Record.runs | Where-Object { $_.state -in @('failed', 'expired') }).Count -or (Test-StepLimit $Record)) { return 'error' }
    return 'success'
}
# $Body = gesendeter Text ohne Karten; $Pins = Hinweise fuer den Verteiler, vor der Runde gelesen (nur expect_shape braucht sie).
function Get-KernRoundShape($Record, [string]$Body, $Pins) {
    $calls = Get-KernCallData $Record; $called = [bool]$calls.tools.Count; $net = [bool]$calls.net; $r = Get-RouterRun $Record
    $n = [ordered]@{}
    if ($Pins) {
        $n['Interview pin'] = [ordered]@{ interview_advisor = $Pins.interview_advisor; paused_advisor = $Pins.paused_advisor; open_prompt_agent = $Pins.open_prompt_agent }
        $n['Followup pin'] = [ordered]@{ followup_agent = $Pins.followup_agent }
    }
    foreach ($t in $calls.tools) { $n[$t] = [ordered]@{} }
    if ($r) {
        $limit = Test-StepLimit $Record; $raw = "$($r.output)"; $sig = Get-RouterSignal $raw $called
        $n['Handover check'] = [ordered]@{ net = $net; file_net = $net -and -not $called }
        if ($limit -or $r.state -cne 'done') { $n['Agent error reply'] = [ordered]@{ step_limit = $limit } }
        else {
            $open = -not $net -and $raw -cmatch '(?m)^[\s*_`]*HANDOVER\b'
            $n['Relay compose'] = [ordered]@{ tool_called = $called; net_parts = [int]$net; open = $open; has_text = [bool]$Body
                reply_ok = $called -or $net -or ([bool]$raw.Trim() -and -not $sig.only -and -not $open); react_only = $sig.react -and -not $Body; body = $Body }
        }
    }
    return [pscustomobject]@{ nodes = @(foreach ($k in $n.Keys) {
        [pscustomobject]@{ name = $k; runs = [Math]::Max(1, @($calls.tools | Where-Object { $_ -ceq $k }).Count); status = 'success'
            fields = @(foreach ($f in $n[$k].Keys) { ConvertTo-ShapeValue $n[$k][$f] | Add-Member -NotePropertyName name -NotePropertyValue $f -PassThru }) } }) }
}
# Namen fuer expect_node: feste Wege am Verteiler vorbei. $Log = Protokoll des Dienstes zum Update der Runde.
function Get-KernNodeName($Record, $Outputs, [string]$Log) {
    if ($Log -match '"step":"welcome_new"') { 'Send welcome new' }
    foreach ($a in @($Record.runs | Where-Object { -not $_.parent -and $_.name -cne 'orchestrator' })) { if ($a.name -ceq 'guide') { 'Run onboarding cb' } else { "Run onboarding $($a.name)" } }
    if (@($Outputs | Where-Object { $_.method -ceq 'sendMessage' } | ForEach-Object { $_.buttons } | Where-Object { $_.target -cmatch '^cb:(onboarding|plan):' }).Count) { 'Send with next step' }
}
# Karten mit Ja und Nein aus den Anfragen an Telegram. Braucht ein Eintrag zwei Zustimmungen, kommt dieselbe Karte noch einmal an den Owner.
function Get-OpenCard($Requests) {
    foreach ($q in @($Requests | Where-Object { $_.method -cin @('sendMessage', 'sendPhoto') -and $_.body.reply_markup })) {
        if ((ConvertTo-Json -InputObject $q.body.reply_markup -Depth 8 -Compress) -cmatch 'hitl:([0-9a-f]{32}):[ad]') {
            [pscustomobject]@{ token = $Matches[1]; chat = [long]$q.body.chat_id; message_id = [long]$q.result_message_id }
        }
    }
}
# Wartet, bis der Dienst mit dem Update und allem daraus fertig ist, und beantwortet dabei jede Karte einmal, mit einem Tipp wie ein Mensch.
function Wait-KernRound([string]$Container, [string]$Since, [long]$UpdateId, [bool]$Approve, [int]$TimeoutSec) {
    $sent = @($UpdateId); $tapped = [System.Collections.Generic.HashSet[string]]::new(); $quiet = 0; $end = (Get-Date).AddSeconds($TimeoutSec)
    do {
        $rec = Get-KernRoundRecord $Since $sent; $new = $false
        foreach ($c in @(Get-OpenCard (Get-MockTelegramRequests -Container $Container))) {
            if (-not $tapped.Add("$($c.token)|$($c.chat)|$($c.message_id)")) { continue }
            $id = New-TestUpdateId; $sent += $id; $new = $true
            Send-TestKernUpdate ([ordered]@{ update_id = $id; callback_query = [ordered]@{ id = "$id"; from = [ordered]@{ id = $c.chat; is_bot = $false; first_name = 'IngressTest' }
                message = [ordered]@{ message_id = $c.message_id; date = [System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); chat = [ordered]@{ id = $c.chat; type = 'private' }; text = 'card' }
                data = "hitl:$($c.token):$(if ($Approve) { 'a' } else { 'd' })" } })
        }
        # Zweimal: Zwischen dem Ende eines Laufs und dem naechsten (Uebergabe-Kette) liegt ein Augenblick ohne beides.
        if (-not $new -and [int]$rec.done -eq $sent.Count -and [int]$rec.busy -eq 0) { $quiet++ } else { $quiet = 0 }
        if ($quiet -ge 2) { return [pscustomobject]@{ over = $true; record = $rec } }
        Start-Sleep -Milliseconds 700
    } while ((Get-Date) -lt $end)
    return [pscustomobject]@{ over = $false; record = $rec }
}

# --- Einzelne Verteiler-Faelle (tests/agent/core/orch_cases*.json) ----------------------------------------------------------------
# Felder: expected_route (null = antwortet selbst), expected_route_via (auch erlaubt: erst dieser Agent mit Abgabe-Zeile), expected_signal
# FRAME|NOFRAME, expected_mood LOVE|CHEER|RELIEF|FUN|'' (keine), expect_body_empty (nur eine Reaktion), verbatim_relay (Antwort des Spezialisten
# woertlich, dazu hoechstens ein Satz), persona, followup_agent (wie nach einem Knopf-Tipp), package_onboarding, router_history, setup_sql,
# precondition_sql, teardown_sql, quarantined (laeuft, zaehlt nicht), expected_behavior.
function ConvertTo-ConversationCase($Oc) {
    $turn = [ordered]@{ text = "$($Oc.task)"; route_case = $Oc; lay = 'off'; notes = 'Verteiler-Fall: geprueft wird der Weg.' }
    foreach ($f in 'expected_behavior', 'timeout_s') { if (Test-HasField $Oc $f) { $turn[$f] = $Oc.$f } }
    $case = [ordered]@{ id = "$($Oc.id)"; name = "$($Oc.name)"; sender = 'owner'; start = 'onboarding_done'; turns = @([pscustomobject]$turn) }
    foreach ($f in 'persona', 'followup_agent', 'package_onboarding', 'router_history', 'setup_sql', 'precondition_sql', 'teardown_sql', 'quarantined') { if (Test-HasField $Oc $f) { $case[$f] = $Oc.$f } }
    return [pscustomobject]$case
}
# Grund der Abweichung oder nichts.
function Test-VerbatimRelay([string]$Specialist, [string]$Final) {
    $norm = { param($s) ([regex]::Replace("$s", '\s+', ' ')).Trim() }
    # Marken-Zeilen nimmt der Dienst vor dem Senden heraus.
    $sp = & $norm ([regex]::Replace($Specialist, '(?m)^\s*(NEXT_STEP|NO_REPLY|CHOICES\b.*)\s*$', '')); $fi = & $norm $Final
    if (-not $sp) { return 'kein Spezialisten-Text gefunden' }
    $at = $fi.IndexOf($sp, [StringComparison]::Ordinal)
    if ($at -lt 0) { return 'Spezialisten-Text nicht woertlich im Endtext' }
    $rest = ($fi.Substring(0, $at) + ' ' + $fi.Substring($at + $sp.Length)).Trim()
    $more = @([regex]::Split($rest, '(?<=[.!?。！？])\s+') | Where-Object { $_ -match '\w' }).Count
    if ($more -gt 1) { return "$more Saetze ausserhalb des Spezialisten-Texts (hoechstens 1)" }
}
function Get-RouteCaseFailures($Oc, $Record, [string]$Body, $RouteAgents) {
    $calls = Get-KernCallData $Record; $routed = @(Get-RoutedAgent -Tools $calls.tools -RouteAgents $RouteAgents); $want = "$($Oc.expected_route)"
    if (-not ((Test-ExpectedRoute -Routed $routed -Expected $want -RouteAgents $RouteAgents) -or
            (Test-RouteVia -RunData $calls.data -Tools $calls.tools -Expected $want -Via "$($Oc.expected_route_via)" -RouteAgents $RouteAgents))) { "Route '$($routed -join '+')', erwartet '$want'" }
    if ($Oc.verbatim_relay) { $v = Test-VerbatimRelay $calls.specialist $Body; if ($v) { "verbatim_relay: $v" } }
    $sig = Get-RouterSignal "$((Get-RouterRun $Record).output)" ([bool]$calls.tools.Count)
    if ($Oc.expected_signal -and $sig.signal -cne "$($Oc.expected_signal)") { "signal '$($sig.signal)', erwartet '$($Oc.expected_signal)'" }
    if ($null -ne $Oc.expected_mood -and $sig.mood -cne "$($Oc.expected_mood)") { "mood '$($sig.mood)', erwartet '$($Oc.expected_mood)'" }
    if ($Oc.expect_body_empty -and $Body) { 'Text gesendet, erwartet nur eine Reaktion' }
}
# Mit -Repeat je Verteiler-Fall: wie viele Laeufe ohne Fehler blieben und welche Ziele der Verteiler rief.
function Get-RouteCaseSummary($Cases, $Results) {
    $planned = @($Cases | Where-Object { $_.id.Contains('#') -and (Test-HasField @($_.turns)[0] 'route_case') } | ForEach-Object { $_.id })
    if (-not $planned.Count) { return }
    $rows = @(foreach ($r in @($Results | Where-Object { $_.id -cin $planned })) { foreach ($rd in @($r.rounds)) {
        [pscustomobject]@{ id = $r.id; pass = -not @($rd.failures).Count; route = $(if (@($rd.agents).Count) { @($rd.agents) -join '+' } else { '(Router direkt)' }) } } })
    Get-RepeatSummary $rows $planned
}

if (-not $CasesFile) { $CasesFile = Join-Path $RepoRoot 'tests\agent\cross\conversation_cases.json' }
. "$PSScriptRoot\build\lib\agent_cases.ps1"
$allCases = @(Get-SuiteCases $CasesFile)   # samt Teil-Dateien <name>_<teil>.json, nur Faelle mit id, doppelte id wirft
if (@($Id | Where-Object { $_ -and $_ -notin @($allCases.id) }).Count) {
    . "$PSScriptRoot\lib\date_placeholder.ps1"
    $route = @(Get-SuiteCases (Join-Path $RepoRoot 'tests\agent\core\orch_cases.json') | Where-Object { $_.id -in $Id })
    if ($route -and -not $Real) { throw "Verteiler-Faelle brauchen das echte Modell (-Real): $(@($route.id) -join ', ')." }
    $allCases += @($route | ForEach-Object { ConvertTo-ConversationCase (Resolve-DatePlaceholderDeep -Obj $_) })
}
$cases    = @(if ($Id) { $allCases | Where-Object { $_.id -in $Id } } else { $allCases })
$cases    = @(Select-TestShard -Items $cases -Shard $Shard)
$missing  = @(foreach ($one in @($Id)) { if ($one -and $one -notin @($allCases.id)) { $one } })
if ($missing.Count) { throw "Fall nicht gefunden: $($missing -join ', ')." }
if (-not $cases) { throw "Keine Faelle in $CasesFile." }
$cases    = @(Select-RunnableCase $cases -Real:$Real)
if ($ForceAbortId -and $ForceAbortId -notin @($cases.id)) { throw "-ForceAbortId $ForceAbortId ist nicht unter den ausgewaehlten Faellen." }
# mock_fresh_memory leerte vor jeder Runde das Gedaechtnis, das router_history und memory_sql eben aufgebaut und geprueft haben.
foreach ($c in $cases) { if ($c.PSObject.Properties['mock_fresh_memory'] -and [bool]$c.mock_fresh_memory -and ($c.PSObject.Properties['router_history'] -or $c.PSObject.Properties['memory_sql'])) { throw "[$($c.id)] mock_fresh_memory zusammen mit router_history/memory_sql: der Zustand ginge vor Runde 1 verloren." } }
$cases = @(Expand-RepeatedCase $cases $Repeat)
if ($ForceAbortId -and $Repeat -gt 1) { $ForceAbortId = "$ForceAbortId#1" }

# Start no_cash_account: schliesst die aktiven Fixture-Geldkonten voruebergehend. Die Merkdatei haelt id+Name der
# geschlossenen Konten; sie wird VOR dem Schliessen geschrieben und heilt jeden Abbruch (Ctrl-C, Absturz, Kill) beim
# naechsten Lauf. Wiederoeffnet wird nur, wenn id UND Name noch passen und das Konto geschlossen ist (ein neu
# aufgebautes Substrat vergibt dieselben ids an andere Konten). Bis zur Heilung fehlen allen anderen Suiten dieses
# Substrats die Geldkonten; ein Kill ohne Folgelauf bleibt daher sichtbar: Restore-ClosedAccounts laeuft zu Beginn jedes
# Durchspiels, Hand-Heilung = einmal .\scripts\conversation_test.ps1 -Id s1.
$ClosedAccountsFile = Join-Path $RepoRoot ".local\conversation_closed_accounts.$Container.json"

# SQL mit JSON geht als Datei: docker exec verliert in -c die doppelten Anfuehrungszeichen (psql meldet dann einen Rollen-Namen als Fehler).
function Invoke-SqlViaFile([string]$Sql, [string[]]$PsqlArgs = @('-q')) {
    $tmp = Join-Path $RepoRoot ".local\conversation_sql.$Container.sql"
    [System.IO.Directory]::CreateDirectory((Split-Path $tmp)) | Out-Null
    [System.IO.File]::WriteAllText($tmp, $Sql, $Utf8NoBom)
    try { return Invoke-TestN8nPsqlFile -Container $Container -HostFile $tmp -PsqlArgs $PsqlArgs }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Restore-ClosedAccounts {
    if (-not (Test-Path $ClosedAccountsFile)) { return }
    $saved = [System.IO.File]::ReadAllText($ClosedAccountsFile, $Utf8NoBom)
    $json = $saved.Replace("'", "''")
    $sql = "UPDATE finance.accounts a SET status = 'active' FROM jsonb_to_recordset('$json'::jsonb) AS x(id text, name text) WHERE a.id::text = x.id AND a.name = x.name AND a.status = 'closed'; SELECT agent.fn_clear_e2e_data();"
    $r = Invoke-SqlViaFile $sql
    if ($r.Code -ne 0) { throw "Geschlossene Geldkonten wieder oeffnen fehlgeschlagen (Merkdatei $ClosedAccountsFile bleibt): $($r.Output -join ' ')" }
    Remove-Item -LiteralPath $ClosedAccountsFile -Force
}

function Close-CashAccounts {
    $sel = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', "SELECT coalesce(json_agg(json_build_object('id', id::text, 'name', name)), '[]'::json) FROM finance.accounts WHERE account_type = 'cash' AND status = 'active' AND name NOT LIKE '\_\_E2E%';")
    if ($sel.Code -ne 0) { throw "Geldkonten lesen fehlgeschlagen: $($sel.Output -join ' ')" }
    $list = (@($sel.Output) -join '').Trim()
    [System.IO.Directory]::CreateDirectory((Split-Path $ClosedAccountsFile)) | Out-Null
    [System.IO.File]::WriteAllText($ClosedAccountsFile, $list, $Utf8NoBom)
    $json = $list.Replace("'", "''")
    $sql = "UPDATE finance.accounts a SET status = 'closed' FROM jsonb_to_recordset('$json'::jsonb) AS x(id text, name text) WHERE a.id::text = x.id AND a.name = x.name AND a.status = 'active';"
    $u = Invoke-SqlViaFile $sql
    if ($u.Code -ne 0) { throw "Geldkonten schliessen fehlgeschlagen: $($u.Output -join ' ')" }
    $left = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', "SELECT count(*) FROM finance.accounts WHERE account_type = 'cash' AND status = 'active';")
    if ((@($left.Output) -join '').Trim() -ne '0') { throw "Nach dem Schliessen gibt es noch aktive Geldkonten: $($left.Output -join ' ')" }
}

$script:FreshRan = $false

# SQL-Einzelwert: erste nicht leere Ausgabezeile.
function Get-SqlValue([string]$Sql) {
    $q = Invoke-SqlViaFile $Sql @('-tA')
    if ($q.Code -ne 0) { throw "SQL fehlgeschlagen: $(($q.Output | Where-Object { $_ }) -join ' ')" }
    return "$(@($q.Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1))"
}

# fresh_household: Werkszustand wie nach der Installation. Die Vorbedingungen werden geprueft, weil ein Fall, der auf einem
# nicht leeren Haushalt startet, einen anderen Ablauf prueft als er behauptet (Setup-Fehler statt stiller Falsch-Gruen).
function Reset-ToFreshHousehold {
    Clear-HitlPending -Container $Container
    Clear-ThinkingLease -Container $Container
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', "SELECT core.fn_reset_user_data('RESET');")
    if ($r.Code -ne 0) { throw "Werkszustand-Reset fehlgeschlagen: $(($r.Output | Where-Object { $_ }) -join ' ')" }
    Set-TestCardPicture -Container $Container -Value false   # der Werkszustand setzt auch die Einstellungen zurueck, Karten kaemen als Bild
    $script:FreshRan = $true
}
function Assert-FreshHousehold {
    # Paketfrei: jedes <schema>.onboarding_state (Konvention contract §3.2) muss Zeilen haben und darf keinen erledigten Bereich tragen.
    # Dass die Paket-Daten selbst leer sind (z. B. keine Konten), prueft der Fall in seiner ersten Runde per expect_sql.
    $schemas = @((Get-SqlValue "SELECT string_agg(table_schema, ',' ORDER BY table_schema) FROM information_schema.tables WHERE table_name = 'onboarding_state' AND table_schema <> 'agent';") -split ',' | Where-Object { $_ })
    if ($schemas.Count -eq 0) { throw 'fresh_household: keine <paket>.onboarding_state-Tabelle gefunden (Substrat ohne Pakete?).' }
    $checks = @(foreach ($s in $schemas) {
        @{ sql = "SELECT (count(*) > 0)::int FROM $s.onboarding_state;"; want = '1'; what = "Bereiche von $s (Zeilen vorhanden)" }
        @{ sql = "SELECT count(*) FROM $s.onboarding_state WHERE status <> 'unknown';"; want = '0'; what = "erledigte Bereiche von $s" }
    })
    $checks += @(
        @{ sql = "SELECT count(*) FROM agent.guide_onboarding_state WHERE status <> 'unknown';"; want = '0'; what = 'erledigter Haushalts-Bereich' },
        @{ sql = "SELECT count(*) FROM agent.advisor_plans;"; want = '0'; what = 'Berater-Plaene' },
        @{ sql = "SELECT count(*) FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') p WHERE c.name = 'family' AND (p->>'telegram_user_id') = '${script:TestOwnerTelegramUid}';"; want = '1'; what = 'gepairter Owner' }
    )
    foreach ($c in $checks) {
        $got = Get-SqlValue $c.sql
        if ($got -ne $c.want) { throw "fresh_household: $($c.what) = '$got', erwartet '$($c.want)' (Reset hat den Zustand nicht hergestellt)." }
    }
}

function Initialize-ConversationState($Tc) {
    Restore-ClosedAccounts   # Rest eines frueheren Falls/Abbruchs, bevor der Fixture-Seed laeuft
    $fresh = ("$($Tc.start)" -eq 'fresh_household')
    if ($fresh) { Reset-ToFreshHousehold } else { Initialize-AgentTestState -Container $Container -RepoRoot $RepoRoot }
    # Folge-Bindung eines Knopf-Tipps aus einem frueheren Fall (gilt 30 Min) setzte sonst followup_agent im naechsten Fall.
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-tAc', "DO `$`$ BEGIN IF to_regclass('agent.dispatch_followup') IS NOT NULL THEN DELETE FROM agent.dispatch_followup; END IF; END `$`$;")
    if ($r.Code -ne 0) { throw "Folge-Bindung leeren fehlgeschlagen: $($r.Output -join ' ')" }
    $pairSql = @"
UPDATE agent.core_contexts
SET metadata = jsonb_set(metadata, '{facts,persons}',
  (SELECT jsonb_agg(
     CASE WHEN p->>'person_id' = 'owner' THEN (p - 'persona') || jsonb_build_object('telegram_user_id', ${script:TestOwnerTelegramUid}::bigint, 'language', 'de')
          WHEN p->>'person_id' = 'lena'  THEN (p - 'persona') || jsonb_build_object('telegram_user_id', ${MemberUid}::bigint, 'language', 'de')
          ELSE p END)
   FROM jsonb_array_elements(metadata->'facts'->'persons') p))
WHERE name = 'family';
"@
    $r = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', $pairSql)
    if ($r.Code -ne 0) { throw "Pairing (Container-DB) fehlgeschlagen: $($r.Output -join ' ')" }
    if ("$($Tc.start)" -notin @('onboarding_done', 'member_confirmed', 'no_cash_account', 'household_open', 'fresh_household')) { throw "Unbekannter start '$($Tc.start)' (onboarding_done|member_confirmed|no_cash_account|household_open|fresh_household)." }
    if ($fresh) {
        Clear-TestNextStepOffers -Container $Container
        Assert-FreshHousehold
        return
    }
    Set-TestHouseholdOnboarding -Container $Container -Status $(if ("$($Tc.start)" -eq 'household_open') { 'unknown' } else { 'completed' })
    Set-TestPackageOnboarding -Container $Container -Sections $null
    Clear-TestNextStepOffers -Container $Container   # Gruss-/Lebenszeichen-Knopf je Fall frisch (fruehere Suiten verbrauchen den Tagesmerker)
    $p = Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', 'DELETE FROM agent.advisor_plans;')
    if ($p.Code -ne 0) { throw "Berater-Plaene leeren fehlgeschlagen: $($p.Output -join ' ')" }
    if ("$($Tc.start)" -eq 'no_cash_account') { Close-CashAccounts }
}

# Beendet, was nach der Frist noch laeuft, sonst schriebe es in die naechste Runde. Ein Lauf lebt im Dienst, darum steht er dabei still.
function Reset-KernRound {
    Invoke-Native docker @('stop', '-t', '40', $TestKern.Name) | Out-Null
    [void](Get-SqlValue "WITH u AS (DELETE FROM agent.tg_updates WHERE state <> 'done' RETURNING 1), r AS (DELETE FROM agent.runs WHERE state IN ('running', 'waiting') OR turn IS NOT NULL RETURNING 1) SELECT count(*) FROM u;")
    $r = Invoke-Native docker @('start', $TestKern.Name)
    if ($r.Code -ne 0) { throw "Test-Dienst kern startet nicht wieder: $($r.Output -join ' ')" }
    Wait-KernHealth
}

function Invoke-Round($Tc, $Turn, [int]$N, [long]$Uid, $History) {
    # mock_fresh_memory: der Mock zaehlt Werkzeug-Runden im Gedaechtnis mit und waehlt sein Szenario ueber alle frueheren Nutzertexte;
    # elf aufeinander aufbauende Runden waeren so an die Zaehlstaende der Runden davor gekettet. Mit dem echten Modell nie (die
    # Runden sollen aufeinander aufbauen).
    if (-not $Real -and (Test-HasField $Tc 'mock_fresh_memory') -and [bool]$Tc.mock_fresh_memory) { Clear-ChatSessionMemory -Container $Container -SessionId "$Uid" }
    Clear-MockTelegramRequests -Container $Container
    # Nur die Karten-Sperre: offene Fragen aus setup_sql oder Vorrunde sind Zustand dieser Runde (Fall-Start raeumt beides).
    Clear-HitlPending -Container $Container -KeepPrompts
    Clear-ThinkingLease -Container $Container
    $since = Get-SqlValue 'SELECT clock_timestamp();'
    # Vor dem Senden gelesen: Der Zug verbraucht die Folge-Bindung.
    $pins = if (Test-HasField $Tc 'expect_shape') { Get-SqlValue "SELECT (core.fn_advisor_pins(agent.fn_resolve_sender($Uid) || jsonb_build_object('chat_id', '$Uid')) || jsonb_build_object('followup_agent', (SELECT agent FROM agent.dispatch_followup WHERE chat_id = '$Uid')))::text;" | ConvertFrom-Json }
    $t0 = Get-Date
    $kind = 'text'; $input = ''; $update = [ordered]@{ update_id = New-TestUpdateId }
    $from = [ordered]@{ id = $Uid; is_bot = $false; first_name = 'IngressTest' }
    $message = [ordered]@{ message_id = (Get-Random -Minimum 1000 -Maximum 99999); date = [System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); chat = [ordered]@{ id = $Uid; type = 'private' } }
    if (Test-HasField $Turn 'tap') {
        $kind = 'tap'; $input = "$($Turn.tap)"; $message.text = 'button message'
        $update.callback_query = [ordered]@{ id = "$($update.update_id)"; from = $from; message = $message; data = $input }
    } elseif (Test-HasField $Turn 'doc') {
        $kind = 'doc'; $input = "$($Turn.doc)"; $message.from = $from; $update.message = $message
        $message.document = [ordered]@{ file_id = $input; file_unique_id = "u$input"
            file_name = $(if (Test-HasField $Turn 'file_name') { "$($Turn.file_name)" } else { 'auszug.pdf' })
            mime_type = $(if (Test-HasField $Turn 'mime_type') { "$($Turn.mime_type)" } else { 'application/pdf' }) }
        if (Test-HasField $Turn 'caption') { $message.caption = "$($Turn.caption)"; $input = "$input | $($Turn.caption)" }
    } elseif (Test-HasField $Turn 'text') {
        $input = "$($Turn.text)"; $message.from = $from; $message.text = $input; $update.message = $message
    } else { throw "Runde $N von $($Tc.id): weder text noch tap noch doc." }
    Send-TestKernUpdate $update
    $approve = if (Test-HasField $Turn 'hitl') { "$($Turn.hitl)" -eq 'approve' } else { "$($Tc.hitl)" -eq 'approve' }
    $roundTimeout = if (Test-HasField $Turn 'timeout_s') { [int]$Turn.timeout_s } else { $Timeout }
    $round = Wait-KernRound $Container $since $update.update_id $approve $roundTimeout; $rec = $round.record
    Start-Sleep -Milliseconds 1500   # die letzte Reaktion und die Verbrauchs-Zeile koennen erst nach dem Lauf-Ende kommen
    $secs = [Math]::Round(((Get-Date) - $t0).TotalSeconds, 1)

    $calls = Get-KernCallData $rec
    # Ein Knopf oder Befehl startet seinen Agenten am Verteiler vorbei.
    $agents = @(@(Get-RoutedAgent -Tools $calls.tools -RouteAgents $routeAgents) + @($rec.runs | Where-Object { -not $_.parent -and $_.name -cne 'orchestrator' } | ForEach-Object { $_.name }) | Select-Object -Unique)
    $conv = ConvertTo-BotOutputs (Get-MockTelegramRequests -Container $Container)
    $nodes = @(Get-KernNodeName $rec $conv.outputs (@((Invoke-Native docker @('logs', '--tail', '400', $TestKern.Name)).Output | Where-Object { "$_".Contains("$($update.update_id)") }) -join "`n"))
    $body = @($conv.outputs | Where-Object { $_.method -ceq 'sendMessage' -and -not $_.card -and $_.text } | ForEach-Object { $_.text }) -join "`n`n"

    $usage = @(Add-KernUsage)
    $cost = 0.0; $unpriced = 0
    foreach ($u in $usage) { $c = Get-LlmRequestCost -Row $u -Prices $prices; if ($c) { $cost += $c.Cost } else { $unpriced++ } }
    $models = @($usage | Group-Object { "$($_.model)" } | ForEach-Object { "$($_.Name) x$($_.Count)" })

    $status = if ($round.over) { Get-KernRoundStatus $rec } else { 'timeout' }
    # Form der Runde ohne Inhalt und die Modell-Schritte des Verteilers (Zaehlung des Weiterleitens, dev/lib/run_outcome_checks.ps1).
    $shape = Get-KernRoundShape $rec $body $pins; $mainRows = @(Get-MainRouteRows $rec)
    $shapeLines = @(Format-ExecShape $shape); $route = @(Get-ShapeRoute $shape); $symptom = Get-RouterFailSymptom $shape
    $net = [bool]$calls.net; $fileNet = $net -and -not $calls.tools.Count
    $class = if ($round.over -and -not $route.Count) { Get-RouterFailClass $mainRows -Symptom $symptom } else { '' }
    $fails = @()
    if ($status -ne 'success') {
        $why = @(@($rec.runs | Where-Object { $_.state -cne 'done' } | ForEach-Object { "$($_.name) $($_.state)" }) + @($rec.codes)) -join ', '
        $fails += "Status '$status', erwartet success ($why)"
    }
    if (Test-HasField $Turn 'route_case') { $fails += @(Get-RouteCaseFailures $Turn.route_case $rec $body $routeAgents) }
    # expect_fail: die Runde verlangt Weiterleiten und muss genau so scheitern (Attrappe, Weg einer gescheiterten Runde).
    if (Test-HasField $Turn 'expect_fail') {
        $ef = $Turn.expect_fail
        if ($route.Count) { $fails += "expect_fail: Route-Knoten lief ($($route -join ', '))" }
        if ($symptom -cne "$($ef.symptom)") { $fails += "expect_fail: Symptom '$symptom' (erwartet '$($ef.symptom)')" }
        if ($class -cne "$($ef.class)") { $fails += "expect_fail: Klasse '$class' (erwartet '$($ef.class)')" }
        if ($mainRows.Count -ne [int]$ef.main_route_rows) { $fails += "expect_fail: $($mainRows.Count) main_route-Zeilen (erwartet $($ef.main_route_rows))" }
    }
    $c2Form = Test-C2Form $mainRows
    if (Test-HasField $Turn 'expect_c2_form') {
        if ($Turn.expect_c2_form -isnot [bool]) { $fails += "expect_c2_form ungueltig: true oder false ohne Anfuehrungszeichen" }
        elseif ($c2Form -ne $Turn.expect_c2_form) { $fails += "expect_c2_form: Form C2 $(if ($c2Form) { 'gesehen' } else { 'nicht gesehen' }) (erwartet $($Turn.expect_c2_form))" }
    }
    # expect_shape: lief die Runde im Zustand, den der Fall behauptet? Sonst rot als "Zustand verfehlt", nie als F (Get-RouterFailSummary).
    $stateMiss = $false
    if (Test-HasField $Tc 'expect_shape') { $sf = @(Get-ExpectShapeFailures $Tc.expect_shape $shape); if ($sf.Count) { $fails += $sf; $stateMiss = $true } }
    $hay = Get-OutputText $conv.outputs
    foreach ($e in @($Turn.expect_texts)) { if ($e -and -not $hay.Contains("$e")) { $fails += "Text fehlt: '$e'" } }
    foreach ($e in @($Turn.forbid_texts)) { if ($e -and $hay.Contains("$e")) { $fails += "Text darf nicht vorkommen: '$e'" } }
    foreach ($f in @(Get-CardTextFailures $Turn $conv.outputs)) { $fails += $f }
    if ($Turn.PSObject.Properties['expect_agent'] -and $Turn.expect_agent -and $agents -notcontains "$($Turn.expect_agent)") {
        $fails += "Agent '$($Turn.expect_agent)' nicht gerufen (gerufen: $($agents -join ', '))"
    }
    # expect_node: ein fester Weg am Verteiler vorbei (Get-KernNodeName).
    if ((Test-HasField $Turn 'expect_node') -and $nodes -notcontains "$($Turn.expect_node)") {
        $fails += "Knoten '$($Turn.expect_node)' lief nicht"
    }
    if (Test-HasField $Turn 'expect_cards') {
        $cardCount = @($conv.outputs | Where-Object { $_.card -and $_.method -eq 'sendMessage' }).Count
        if ($cardCount -ne [int]$Turn.expect_cards) { $fails += "Karten: erwartet $($Turn.expect_cards), gesendet $cardCount" }
    }
    # expect_sql: Zustand nach der Runde (Karte entschieden, Write gelaufen). Ein Fehler der Abfrage selbst ist ein roter Fall, kein Abbruch.
    $sqlChecks = @()
    foreach ($chk in @($Turn.expect_sql)) {
        if (-not $chk) { continue }
        $got = ''
        try { $got = Get-SqlValue "$($chk.sql)" } catch { $got = "(Abfrage-Fehler: $($_.Exception.Message))" }
        $okSql = ($got -eq "$($chk.equals)")
        $sqlChecks += [pscustomobject]@{ sql = "$($chk.sql)"; equals = "$($chk.equals)"; got = $got; ok = $okSql }
        if (-not $okSql) { $fails += "DB-Pruefung: erwartet '$($chk.equals)', gefunden '$got' ($($chk.sql))" }
    }
    # Laien-Messung (lib/lay_metrics.ps1) auf jeder Runde; Ausnahme je Runde nur mit "lay": "off" und Grund in notes (mock_lint C9).
    # Ein Laien-Verstoss zaehlt als Fehler, loest aber kein stop_on_fail aus: der Zustand fuer die Folgerunden steht ja.
    $functional = $fails.Count
    $layOff = (Test-HasField $Turn 'lay') -and "$($Turn.lay)" -eq 'off' -and (Test-HasField $Turn 'notes')
    $lay = @(if (-not $layOff) { Measure-BotOutput -Outputs $conv.outputs -UserInput $input -History $History })
    foreach ($f in $lay) { $fails += "Laien-Regel $($f.rule): $($f.detail) ('$($f.excerpt)')" }
    $rubric = if (Test-HasField $Turn 'expected_behavior') { "$($Turn.expected_behavior)" } else { '' }
    $stopOnFail = (Test-HasField $Turn 'stop_on_fail') -and [bool]$Turn.stop_on_fail
    return [pscustomobject]@{
        n = $N; kind = $kind; input = $input; status = $status; seconds = $secs; execution = "$(@($rec.runs)[0].id)"
        agents = $agents; cards = @($conv.outputs | Where-Object { $_.card }).Count; card_decision = $(if ($approve) { 'angenommen' } else { 'abgelehnt' })
        outputs = $conv.outputs; other_calls = $conv.other; lay = $lay; lay_off = $layOff; functional_failures = $functional
        usage = [pscustomobject]@{ requests = $usage.Count; cost_usd = [Math]::Round($cost, 4); unpriced = $unpriced; models = $models }
        nodes = $nodes; failures = $fails; sql_checks = $sqlChecks; rubric = $rubric; stop_on_fail = $stopOnFail
        specialist = $calls.specialist; tool_input = (Get-RouterToolInput $calls.data {})
        wants_route = ((Test-HasField $Turn 'expect_agent') -or (Test-HasField $Turn 'expect_fail')); route = $route; symptom = $symptom; class = $class
        wrong = ((Test-HasField $Turn 'expect_agent') -and $route.Count -gt 0 -and $agents -notcontains "$($Turn.expect_agent)"); state_miss = $stateMiss
        net = $net; file_net = $fileNet; shape = $shapeLines; main_route = @($mainRows | ForEach-Object { Format-UsageShapeRow $_ }); c2_form = $c2Form
    }
}

$runStart = Get-Date
$runKernSince = Get-SqlValue 'SELECT clock_timestamp();'
$script:kernUsage = @()
# Seit dem letzten Aufruf neue Zeilen des Dienstes, auch verspaetete einer frueheren Runde. Gesammelt, weil fresh_household core.llm_usage leert.
function Add-KernUsage {
    $new = @(Select-NewUsage (Get-KernUsage $Container $runKernSince) $script:kernUsage)
    $script:kernUsage += $new; $new
}
$failed = 0
$results = @()
$judgeBundle = @()
$script:runCost = 0.0; $script:stopRun = $false

Write-Host ""
Write-Host "Durchspiel ($mode) -- $($cases.Count) Fall/Faelle"
if ($Real) { Write-Host "  KOSTET LLM-Credits." -ForegroundColor Yellow }
Write-Host ("-" * 64)

Enter-TestSubstrateLock   # vor dem try: Bei belegtem Verbund darf auch das finally den Dienst des anderen Laufs nicht anhalten
try {
Set-OwnerTelegramPairing -Container $Container   # ohne gekoppelten Owner schreibt der Installer keine kern.env
Start-TestKern $Container $RepoRoot -RealLlm:$Real
Restore-ClosedAccounts   # Rest eines frueher abgebrochenen Laufs, auch wenn dieser Lauf keinen no_cash_account-Fall hat
foreach ($tc in $cases) {
    Write-Host ""
    Write-Host "  [$($tc.id)] $($tc.name)  ($(@($tc.turns).Count) Runden, Absender $($tc.sender))"
    $uid = if ("$($tc.sender)" -eq 'member') { [long]$MemberUid } else { [long]$script:TestOwnerTelegramUid }
    $res = [ordered]@{ id = "$($tc.id)"; name = "$($tc.name)"; sender = "$($tc.sender)"; start = "$($tc.start)"; hitl = $(if ("$($tc.hitl)" -eq 'approve') { 'approve' } else { 'decline' }); setup_error = ''; rounds = @() }
    try {
        Test-ForceAbort $tc.id $ForceAbortId   # zeigt den Abbruch-Pfad (roter Fall, Lauf geht weiter) ohne LLM-Kosten
        Initialize-ConversationState $tc
        Register-TestCaseTeardown $tc   # vor dem setup_sql: laeuft auch, wenn die Vorbereitung mittendrin scheitert
        # Leeren vor Verlauf und setup_sql: setup_sql schreibt selbst ins Gedaechtnis (z. B. agent.fn_note_proactive_turn), ein spaeteres
        # Leeren loeschte das still. Danach bauen die Runden aufeinander auf.
        Clear-ChatSessionMemory -Container $Container -SessionId "$uid"
        if (Test-HasField $tc 'router_history') {
            Set-TestRouterHistory -Container $Container -SessionId "$uid" -Turn $tc.router_history
            foreach ($mh in @(Get-AgentMemoryHistory $tc.router_history)) { Set-TestChatHistory -Container $Container -SessionId "$uid" -ChatHistory $mh }
        }
        if ((Test-HasField $tc 'persona') -and -not (Set-TestPersonaFact -Container $Container -PersonId 'owner' -Code "$($tc.persona)")) { throw "Persona '$($tc.persona)' nicht gesetzt." }
        if (Test-HasField $tc 'followup_agent') { [void](Get-SqlValue "SELECT agent.fn_set_dispatch_followup(jsonb_build_object('chat_id', '$uid', 'agent', '$($tc.followup_agent)'));") }
        if (Test-HasField $tc 'package_onboarding') { Set-TestPackageOnboarding -Container $Container -Sections $tc.package_onboarding }
        if (Test-HasField $tc 'setup_sql') { Invoke-TestCaseSetup -Container $Container -Sql "$($tc.setup_sql)" -Precondition "$($tc.precondition_sql)" }
        # Unmittelbar vor Runde 1: Verlauf und proaktive Runden muessen jetzt im Gedaechtnis stehen, sonst laeuft die (bezahlte) Runde
        # in einem anderen Zustand, als der Fall behauptet.
        if (Test-HasField $tc 'memory_sql') {
            $memOk = Get-SqlValue "SELECT CASE WHEN ($($tc.memory_sql)) THEN 'ok' ELSE 'nein' END;"
            if ($memOk -ne 'ok') { throw "memory_sql nicht erfuellt (Gedaechtnis vor Runde 1): $($tc.memory_sql)" }
        }
    } catch {
        Write-Host "    [FAIL] Setup: $($_.Exception.Message)" -ForegroundColor Red
        Write-CaseAbort -ErrorRecord $_ -CaseId "$($tc.id)"
        $res.setup_error = $_.Exception.Message; $failed++; $results += [pscustomobject]$res
        # eine halb gelaufene Vorbereitung nicht liegen lassen: dieselben Aufraeum-Schritte wie nach den Runden
        if (Test-HasField $tc 'setup_sql') { [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', 'SELECT agent.fn_clear_e2e_data();')) }
        $td = Complete-TestCaseTeardown -Container $Container
        if ($td) { Write-Host "    [FAIL] $td" -ForegroundColor Red; $failed++ }
        continue
    }
    $n = 0; $abortCase = $false
    foreach ($turn in @($tc.turns)) {
        $n++
        if ($Real -and (Test-CostLimitExceeded -CostUsd $script:runCost -MaxCostUsd $MaxCostUsd)) {
            Write-Host "    [FAIL] Kostengrenze $MaxCostUsd USD ueberschritten ($([Math]::Round($script:runCost, 3)) USD) - Lauf angehalten." -ForegroundColor Red
            $failed++; $script:stopRun = $true; break
        }
        try { $rd = Invoke-Round $tc $turn $n $uid $res.rounds }
        catch { Write-Host "    [FAIL] Runde ${n}: $($_.Exception.Message)" -ForegroundColor Red; Write-CaseAbort -ErrorRecord $_ -CaseId "$($tc.id)"; $failed++; break }
        $res.rounds += $rd
        $script:runCost += $rd.usage.cost_usd
        if ($rd.status -in $script:UnfinishedRunStatus) {
            Reset-KernRound
            $abortCase = $true   # der Status-Fehler selbst steht in $rd.failures und wird unten gezaehlt
        }
        $line ="    Runde ${n}: '$($rd.input)' -> $($rd.status), Agent: $(if ($rd.agents.Count) { $rd.agents -join '+' } else { '(Router direkt)' }), $(@($rd.outputs).Count) Ausgabe(n), $($rd.usage.requests) Anfr., $($rd.usage.cost_usd) USD"
        $counts = -not (Test-HasField $tc 'quarantined')
        if ($rd.failures.Count) { Write-Host "$line$(if (-not $counts) { ' [Quarantaene, zaehlt nicht]' })" -ForegroundColor Red; foreach ($f in $rd.failures) { Write-Host "      - $f" -ForegroundColor Red }; if ($counts) { $failed += $rd.failures.Count } }
        else { Write-Host $line -ForegroundColor Green }
        # Bei einer roten Runde immer die gesendeten Texte (nur Testdaten des Verbunds; gekuerzt), sonst nur mit -Verbose.
        if ($Verbose -or $rd.failures.Count) { foreach ($o in $rd.outputs) { $ot = "$($o.text)"; Write-Host "      > [$($o.method)] $($ot.Substring(0, [Math]::Min(300, $ot.Length)))" -ForegroundColor DarkGray } }
        # Rubric der Runde -> Judge-Bundle (nur das echte Modell; die gescripteten Mock-Antworten sagen nichts ueber echte Texte).
        if ($Real -and $rd.rubric -and $counts) {
            $agentShown = if ($rd.agents.Count) { $rd.agents -join '+' } else { '(kein)' }
            $rc = if (Test-HasField $turn 'route_case') { $turn.route_case }
            $split = Split-JudgeCardOutput $rd.outputs
            $judgeBundle += [ordered]@{
                id = ("{0}-r{1:D2}" -f $tc.id, $rd.n); name = "$($tc.name) / Runde $($rd.n)"; task = "$($rd.input)"
                expected_behavior = $rd.rubric; expected_tool = "$($rc.expected_route)"
                card_decision = $(if ($rd.card_decision -eq 'angenommen') { 'approved' } else { 'declined' })
                det_pass = ($rd.failures.Count -eq 0); actual_tool = $agentShown; actual_tool_input = $rd.tool_input
                read_tools = ''; specialist_output = $(if ($rc) { $rd.specialist } else { '' }); det_note = $(if ($rc) { $rd.failures -join '; ' } else { '' }); card_text = $split.card; db_checks = (Format-JudgeDbChecks $rd.sql_checks); actual_output = $split.reply
            }
        }
        if ($abortCase) { break }
        if ($rd.stop_on_fail -and $rd.functional_failures) {
            Write-Host "    Fall abgebrochen: Runde $n ist rot und als stop_on_fail markiert (die Folgerunden haetten keinen Boden)." -ForegroundColor Red
            break
        }
    }
    $results += [pscustomobject]$res
    if (Test-HasField $tc 'setup_sql') { [void](Invoke-TestN8nPsql -Container $Container -PsqlArgs @('-q', '-c', 'SELECT agent.fn_clear_e2e_data();')) }
    $td = Complete-TestCaseTeardown -Container $Container
    if ($td) { Write-Host "    [FAIL] $td" -ForegroundColor Red; $failed++ }
    if ($script:stopRun) { break }
}
} finally {
    $td = Complete-TestCaseTeardown -Container $Container
    if ($td) { Write-Host "    [FAIL] $td" -ForegroundColor Red; $failed++ }
    # Auch bei Ctrl-C oder Fehler: Karten-Sperre loesen (lib/paid_guard.ps1), Dienst anhalten.
    Invoke-PaidRunCleanup -Container $Container
    try { Stop-TestKern;[void]@(Add-KernUsage) } catch { Write-Host "    [FAIL] $($_.Exception.Message)" -ForegroundColor Red; $failed++ }
    # Geschlossene Geldkonten wieder oeffnen, __E2E__-Konten wegraeumen.
    try { Restore-ClosedAccounts } catch { Write-Host "    [FAIL] Wiederherstellung: $($_.Exception.Message)" -ForegroundColor Red; $failed++ }
    # fresh_household hat das Substrat geleert (und der Fall Daten angelegt, die nicht alle __E2E__ heissen): erst leeren, dann den
    # Fixture-Stand neu saeen, damit die naechste Suite auf demselben Substrat nicht ohne Fixtures startet.
    if ($script:FreshRan) {
        try {
            Reset-ToFreshHousehold
            Initialize-AgentTestState -Container $Container -RepoRoot $RepoRoot
        } catch { Write-Host "    [FAIL] Fixture-Stand nach fresh_household nicht wiederhergestellt: $($_.Exception.Message) (Abhilfe: bootstrap_test_stack.ps1 -Reset)" -ForegroundColor Red; $failed++ }
    }
}

if (-not $OutDir) { $OutDir = Join-Path $RepoRoot '.local\conversation_runs' }
[System.IO.Directory]::CreateDirectory($OutDir) | Out-Null
$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
$base  = Join-Path $OutDir "$stamp-$mode"

$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine("# Durchspiel ($mode) $((Get-Date).ToString('yyyy-MM-dd HH:mm'))")
[void]$md.AppendLine("")
[void]$md.AppendLine("Eingang: Der Dienst kern holt die Nachrichten bei der Telegram-Attrappe ab, dort landen auch die Antworten. Modell: $(if ($Real) { 'echt (bezahlt)' } else { 'Mock (gratis, gescriptete Antworten, keine Aussage ueber echte Texte)' }).")
foreach ($r in $results) {
    [void]$md.AppendLine("")
    [void]$md.AppendLine("## $($r.name)")
    [void]$md.AppendLine("Absender: $($r.sender), Start: $($r.start), HITL-Karten: $(if ($r.hitl -eq 'approve') { 'angenommen' } else { 'abgelehnt' })")
    if ($r.setup_error) { [void]$md.AppendLine(""); [void]$md.AppendLine("**Setup-Fehler:** $($r.setup_error)") }
    foreach ($rd in $r.rounds) {
        $who = if ($r.sender -eq 'member') { 'Mitglied' } else { 'Owner' }
        $what = if ($rd.kind -eq 'tap') { "tippt Knopf ``$($rd.input)``" } elseif ($rd.kind -eq 'doc') { "schickt Dokument ``$($rd.input)``" } else { "schreibt: `"$($rd.input)`"" }
        [void]$md.AppendLine("")
        [void]$md.AppendLine("### Runde $($rd.n) - $who $what")
        $ag = if ($rd.agents.Count) { $rd.agents -join ' + ' } else { '(Router antwortet selbst / fester Pfad)' }
        $cost = if ($rd.usage.requests -eq 0) { 'keine Modell-Anfrage' } else { "$($rd.usage.requests) Anfr., $($rd.usage.cost_usd) USD$(if ($rd.usage.unpriced) { " ($($rd.usage.unpriced) ohne Preis)" })  [$($rd.usage.models -join '; ')]" }
        [void]$md.AppendLine("Agent: $ag | Status: $($rd.status) | $($rd.seconds) s | $cost$(if ($rd.cards) { " | Karte(n): $($rd.cards) $($rd.card_decision)" })")
        if (@($rd.outputs).Count -eq 0) { [void]$md.AppendLine(""); [void]$md.AppendLine("*(keine Telegram-Ausgabe)*") }
        foreach ($o in $rd.outputs) {
            [void]$md.AppendLine("")
            $tag = switch ($o.method) { 'sendMessage' { 'Nachricht' } 'sendSticker' { 'Sticker' } 'setMessageReaction' { 'Reaktion' } 'answerCallbackQuery' { 'Knopf-Quittung' } 'editMessageText' { 'Nachricht bearbeitet' } 'editMessageReplyMarkup' { 'Knoepfe bearbeitet' } default { $o.method } }
            if ($o.card) { $tag += ' (HITL-Karte)' }
            [void]$md.AppendLine("**$tag**$(if ($o.sticker) { " $($o.sticker)" })$(if ($o.reaction) { " $($o.reaction)" })")
            if ($o.text) { foreach ($l in ($o.text -split "`r?`n")) { [void]$md.AppendLine("> $l") } }
            if (@($o.buttons).Count) { [void]$md.AppendLine("Knoepfe: " + ((@($o.buttons) | ForEach-Object { "[$($_.label)]" }) -join ' ')) }
        }
        if ($rd.other_calls) { [void]$md.AppendLine(""); [void]$md.AppendLine("*($($rd.other_calls) weitere technische Telegram-Aufrufe)*") }
        if ($rd.lay_off) { [void]$md.AppendLine(""); [void]$md.AppendLine("*Laien-Messung fuer diese Runde ausgeschaltet (Grund in der Fall-Datei).*") }
        if ($rd.wants_route) {
            [void]$md.AppendLine("")
            [void]$md.AppendLine("Weiterleiten: route=$(if (@($rd.route).Count) { @($rd.route) -join ',' } else { 'none' }), Symptom $($rd.symptom)$(if ($rd.class) { ", Klasse $($rd.class)" }), Netz $(if ($rd.net) { "ja$(if ($rd.file_net) { ' (Datei)' })" } else { 'nein' })")
            foreach ($l in @($rd.main_route)) { [void]$md.AppendLine("- $l") }
        }
        if (@($rd.shape).Count) { [void]$md.AppendLine(""); [void]$md.AppendLine('```text'); foreach ($l in @($rd.shape)) { [void]$md.AppendLine($l) }; [void]$md.AppendLine('```') }
        foreach ($c in @($rd.sql_checks)) { [void]$md.AppendLine("");[void]$md.AppendLine("DB-Pruefung $(if ($c.ok) { 'ok' } else { 'ROT' }): ``$($c.sql)`` = '$($c.got)' (erwartet '$($c.equals)')") }
        foreach ($f in $rd.failures) { [void]$md.AppendLine(""); [void]$md.AppendLine("**Pruefung:** $f") }
    }
}
$routeRows = @(foreach ($r in $results) { foreach ($rd in @($r.rounds)) { [pscustomobject]@{ id = $r.id; wants_route = $rd.wants_route; status = $rd.status; route = $rd.route; symptom = $rd.symptom; class = $rd.class; wrong = $rd.wrong; state_miss = $rd.state_miss; net = $rd.net; c2_form = $rd.c2_form; main_rows = @($rd.main_route).Count } } })
# Geplant sind nur Faelle mit einer Weiterleit-Runde: ein anderer Fall, der vor Runde 1 abbricht, stuende sonst als "ohne Ergebnis" im Arm.
$routePlanned = @($cases | Where-Object { @($_.turns | Where-Object { (Test-HasField $_ 'expect_agent') -or (Test-HasField $_ 'expect_fail') }).Count } | ForEach-Object { $_.id })
$routeSummary = @(if (@($routeRows | Where-Object wants_route).Count) { Get-RouterFailSummary @($routeRows | Where-Object { $_.id -cin $routePlanned }) $routePlanned -MinValid $MinValid })
if ($routeSummary.Count) {
    [void]$md.AppendLine(""); [void]$md.AppendLine("## Weiterleiten (je Fall, dann alle Faelle des Aufrufs)"); [void]$md.AppendLine("")
    foreach ($l in $routeSummary) { [void]$md.AppendLine("- $l") }
}
$repeatSummary = @(Get-RouteCaseSummary $cases $results)
if ($repeatSummary.Count) {
    [void]$md.AppendLine(""); [void]$md.AppendLine("## Verteiler-Faelle (je Fall ueber alle Laeufe)"); [void]$md.AppendLine("")
    foreach ($l in $repeatSummary) { [void]$md.AppendLine("- $l") }
}
[System.IO.File]::WriteAllText("$base.md", $md.ToString(), $Utf8NoBom)
# Vor Aufzeichnung und Schlusszeile: beide tragen die Fehlerzahl, auf die sich der Exit-Code stuetzt.
$failed += Assert-ForceAbortFired $ForceAbortId
[System.IO.File]::WriteAllText("$base.json", (ConvertTo-Json -InputObject ([pscustomobject]@{ mode = $mode; started = $runStart.ToUniversalTime().ToString('o'); failures = $failed; route_summary = $routeSummary; repeat_summary = $repeatSummary; cases = $results }) -Depth 14), $Utf8NoBom)

Write-Host ""
Write-Host ("-" * 64)
Write-AbortedCases
if ($routeSummary.Count) { Write-Host "Weiterleiten (F = Runde verlangt Weiterleiten, kein Route-Knoten lief):"; foreach ($l in $routeSummary) { Write-Host "  $l" } }
if ($repeatSummary.Count) { Write-Host "Verteiler-Faelle ueber alle Laeufe:"; foreach ($l in $repeatSummary) { Write-Host "  $l" } }
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
$verdict = if ($failed -eq 0) { 'bestanden' } else { 'FAIL' }   # run_free_gates liest die letzte Zeile mit einem dieser Woerter
Write-Host "$($cases.Count) Fall/Faelle gespielt, $failed Fehler -- $verdict." -ForegroundColor $color
Write-Host "Aufzeichnung: $base.md" -ForegroundColor Cyan
Write-Host "              $base.json" -ForegroundColor Cyan
# Ohne Rubric-Runde bleibt ein vorhandenes Bundle (z. B. von n8n_test) unangetastet; mit -Real ersetzt es dieser Lauf.
if ($judgeBundle.Count -gt 0) { Write-JudgeBundle -Entries $judgeBundle -RepoRoot $RepoRoot -Suite "conversation_test-$mode" }
Write-LlmCostReport -Usage $script:kernUsage -Label "conversation_test-$mode" -RepoRoot $RepoRoot
Write-Host ""
exit $failed
