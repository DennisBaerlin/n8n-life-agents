#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- agent.sub_dispatch_agent (Core-Vermittler zu Paket-Agenten) ------------
# WARUM: n8n (geprueft 2.21.7 + 2.44.4) aktiviert einen Workflow nur, wenn jedes LITERAL referenzierte
# Execute-Workflow-Ziel existiert + published ist (workflow-validation.service.ts) -> ein Verteiler mit fester
# Paket-Agent-ID machte den Bot ohne installierte Pakete taub, und `package uninstall` + Neustart brach ihn.
# Der Verteiler ruft Paket-Agenten deshalb nur ueber diesen Core-Sub: Ziel-ID und Paket bekommt er vom Aufrufer
# als feste Build-Zeit-Eingaben (Get-RequiredWorkflowId, name-aufgeloest), der eigentliche Aufruf nutzt eine
# Ausdrucks-ID (n8n ueberspringt sie bei der Aktivierungspruefung; zur Laufzeit muss das Ziel published sein,
# genau dann, wenn das Paket installiert ist).
# Ablauf: Start -> Package status (core.fn_package_status) -> nutzbar?
#   ja   -> Run agent (Ausdrucks-ID, wartet auf den Agenten) -> Ensure output (Agent-Ergebnis 1:1; nur ein
#           fehlendes output — z. B. das Eingangs-Gate des Agenten {ok:false,error} oder ein Laufzeitfehler —
#           wird durch einen freundlichen Text ergaenzt, die Relays lesen .output)
#   nein -> Not available: Owner bekommt den CLI-Hinweis (install/activate), Mitglieder "nicht verfuegbar".
#   In kern? -> derselbe Auftrag an den Dienst provisioning/kern statt an Run agent: runtime 'kern' (Manifest) oder Paket in der Einstellung
#           runtime.kern_packages. Kein Ausweichen auf n8n, wenn der Dienst fehlt: Ein stiller zweiter Lauf könnte doppelt speichern.
#   thinking='loop' (Paket-Befehle/-Onboarding-Tipps): eigene "Bot denkt nach"-Schleife um Run agent (Schalter
#           agent.thinking_lease, vor der Rueckgabe geloescht); der KI-Weg laesst thinking leer.
# Anti-Loop: Orchestrator -> Vermittler (Sub, KEIN Agent) -> Agent -> Tool -> Gate; call_depth wird nur
# durchgereicht (das Depth-Gate sitzt weiter am Agent-Eingang). DB-Fehler beim Status-Lesen = fail-open
# (der Agent prueft am Eingang selbst noch einmal fn_package_active).
# Textkatalog: der Anzeigename des Pakets (<pkg>.package.name) und die Hinweise (core.dispatch.*) kommen zur
# Laufzeit in der Sprache des Absenders (chat_id -> Person -> agent.fn_person_lang; unbekannt -> Owner-Sprache);
# der Aufrufer reicht nur die Paket-id durch.
function Build-AgentSubDispatchAgent {
    $start = Build-Trigger @('workflow_id', 'package', 'task', 'call_depth', 'thinking', 'audience', 'empty_ok', 'agent', 'runtime') @(-900, 300)

    $dispatchKeys = @('core.dispatch.no_answer', 'core.dispatch.unavailable', 'core.dispatch.inactive',
                      'core.dispatch.incomplete', 'core.dispatch.not_installed', 'core.dispatch.household_only')
    $status = Build-Pg 'Package status' @(-680, 300) `
        ("SELECT core.fn_package_status(`$1::jsonb) AS r, core.fn_sender_sees_household((`$1::jsonb)->>'chat_id') AS sees, core.fn_ui_texts(y.lang, $(Get-UiKeysSql $dispatchKeys)) AS t, " +
         "COALESCE(NULLIF(core.fn_ui_text((`$1::jsonb)->>'package' || '.package.name', y.lang), (`$1::jsonb)->>'package' || '.package.name'), (`$1::jsonb)->>'package') AS pkg_name " +
         "FROM (SELECT agent.fn_person_lang(agent.fn_resolve_sender(CASE WHEN (`$1::jsonb)->>'chat_id' ~ '^[0-9]{1,18}$' " +
         "THEN ((`$1::jsonb)->>'chat_id')::bigint END)->>'person_id')->>'lang' AS lang) y;") ([ordered]@{
        package = "`$('Start').item.json.package"
        chat_id = "String(`$('Start').item.json.chat_id || '')"
    })
    $status['onError'] = 'continueRegularOutput'

    # Kinder-Sicht: audience 'all' laesst jeden durch, sonst nur einen Absender mit Haushalts-Sicht (core.fn_sender_sees_household,
    # Regel der Mini-App). Fail-closed: fehlt 'sees' (DB-Fehler), sperrt das Tor auch Erwachsene (Privatsphaere vor Verfuegbarkeit).
    $audienceOk = Build-If 'Audience ok?' @(-460, 140) `
        "={{ String(`$('Start').item.json.audience || 'adults') === 'all' || `$('Package status').item.json.sees === true }}" 'true' 'equals' 'boolean'
    $householdOnly = Build-Set 'Household only' @(-220, 560) @(
        ,@('ok', 'false', 'boolean')
        ,@('error', 'household_only', 'string')
        ,@('output', "={{ String(((`$('Package status').item.json.t) || {})['core.dispatch.household_only'] || 'core.dispatch.household_only') }}", 'string')
    )

    $usable = Build-If 'Package usable?' @(-460, 300) `
        "={{ !`$json.r || `$json.r.ok === true }}" 'true' 'equals' 'boolean'

    $run = [ordered]@{
        parameters = [ordered]@{
            workflowId = [ordered]@{ __rl = $true; value = "={{ `$('Start').item.json.workflow_id }}"; mode = 'id' }
            workflowInputs = [ordered]@{
                mappingMode = 'defineBelow'
                value = [ordered]@{
                    task       = "={{ `$('Start').item.json.task }}"
                    chat_id    = "={{ String(`$('Start').item.json.chat_id || '') }}"
                    call_depth = "={{ String(`$('Start').item.json.call_depth || '1') }}"
                }
                matchingColumns = @(); schema = @(); attemptToConvertTypes = $false; convertFieldsToString = $true
            }
            options = [ordered]@{ waitForSubWorkflow = $true }
        }
        type = 'n8n-nodes-base.executeWorkflow'; typeVersion = 1.2; position = @(-220, 200)
        id = (New-Id); name = 'Run agent'; onError = 'continueRegularOutput'
    }

    # "Bot denkt nach ..." nur fuer Aufrufer ohne eigene Anzeige (thinking='loop': Paket-Befehle, Paket-Onboarding-Tipps
    # im Orchestrator). Der KI-Weg (Router-Tool) hat schon die Schleife des Orchestrator-Laufs -> hier nichts.
    # Schalter (agent.thinking_lease, dieser Lauf) synchron anlegen -> core.sub_show_thinking (fire-and-forget) erneuert
    # bis 'Close thinking lease' ihn VOR der Rueckgabe loescht (die Antwort sendet der Aufrufer erst danach). Der Zweig
    # haengt hoeher als 'Run agent' -> v1 fuehrt ihn zuerst aus. Nur private Chats (positive chat_id).
    $thinkingGate = Build-If 'Thinking private?' @(-300, 20) `
        "={{ (Number(`$('Start').item.json.chat_id) || 0) > 0 && `$('Start').item.json.thinking === 'loop' }}" 'true' 'equals' 'boolean'
    $openThinking = Build-Pg 'Open thinking lease' @(-100, 20) "SELECT agent.fn_create_thinking_lease(`$1::jsonb) AS r;" ([ordered]@{
        chat_id      = "String(`$('Start').first().json.chat_id || '')"
        execution_id = "`$execution.id"
        ttl_minutes  = '15'
    })
    $openThinking['onError'] = 'continueRegularOutput'
    $thinking = New-ShowThinkingCallNode 'Show thinking' @(120, 20) "={{ String(`$('Start').first().json.chat_id || '') }}" -ExecutionIdExpr '={{ $execution.id }}'
    # Vor der Rueckgabe (= vor der Antwort des Aufrufers): Schalter loeschen + ein evtl. laufendes Draft-Fenster abwarten.
    # Ohne Schalter (KI-Weg) ein No-op. onError continue.
    $closeThinking = Build-Pg 'Close thinking lease' @(-20, 200) "SELECT agent.fn_delete_thinking_lease(`$1::jsonb) AS r;" ([ordered]@{
        execution_id   = "`$execution.id"
        wait_for_draft = 'true'
    })
    $closeThinking['onError'] = 'continueRegularOutput'
    $closeThinking['executeOnce'] = $true   # je Einrichtungs-Ereignis kommt ein Item an

    # === Weg in den Dienst provisioning/kern ===
    # Eigene Abfrage, nicht in 'Package status': fn_config_require wirft ohne Zeile, und Paketstatus samt Haushalts-Sicht fielen mit aus.
    # Fehler oder keine Zeile -> in_kern fehlt -> n8n.
    $runtime = Build-Pg 'Runtime' @(-220, 760) `
        ("SELECT gen_random_uuid()::text AS run_id, CASE WHEN (`$1::jsonb)->>'runtime' = 'kern' THEN true " +
         "ELSE (`$1::jsonb)->>'package' = ANY (string_to_array(core.fn_config_require('core', 'runtime', 'kern_packages'), ',')) END AS in_kern;") ([ordered]@{
        package = "String(`$('Start').first().json.package || '')"
        runtime = "String(`$('Start').first().json.runtime || '')"
    }) -ContinueOnError
    $inKern = Build-If 'In kern?' @(0, 760) "={{ `$json.in_kern === true }}" 'true' 'equals' 'boolean'

    # Kein retryOnFail: Mit neverError gilt ein 503 als Erfolg. Die Schleifen unten wiederholen mit derselben run_id, der Dienst rechnet je
    # Kennung nur einmal. Werte beim Namen statt aus `$json, weil beide Knoten in einer Schleife liegen.
    function New-KernHttpNode([string]$Name, [int[]]$Pos, [string]$Url, $Timeout, $Body = $null) {
        $p = [ordered]@{ method = 'POST'; url = $Url; authentication = 'genericCredentialType'; genericAuthType = 'httpHeaderAuth' }
        if ($Body) { $p['sendBody'] = $true; $p['specifyBody'] = 'json'; $p['jsonBody'] = $Body }
        $p['options'] = [ordered]@{ timeout = $Timeout; response = [ordered]@{ response = [ordered]@{ fullResponse = $true; neverError = $true; responseFormat = 'autodetect' } } }
        [ordered]@{ parameters = $p; type = 'n8n-nodes-base.httpRequest'; typeVersion = 4.2; position = $Pos; id = (New-Id); name = $Name
                    onError = 'continueRegularOutput'; alwaysOutputData = $true; credentials = @{ httpHeaderAuth = $CRED_KERN } }
    }
    $kernStart = New-KernHttpNode 'Start kern run' @(220, 760) 'http://127.0.0.1:8095/runs' 10000 `
        "={{ JSON.stringify({ run_id: `$('Runtime').first().json.run_id, agent: String(`$('Start').first().json.agent || ''), task: String(`$('Start').first().json.task || ''), chat_id: String(`$('Start').first().json.chat_id || '') }) }}"
    $kernStarted = Build-If 'Kern run started?' @(440, 760) "={{ Number(`$json.statusCode) === 202 }}" 'true' 'equals' 'boolean'
    $retryStart = Build-If 'Retry start?' @(440, 940) `
        "={{ !(Number(`$json.statusCode) >= 400 && Number(`$json.statusCode) < 500) && `$runIndex < 9 }}" 'true' 'equals' 'boolean'
    $pauseStart = Build-WaitSeconds 'Pause start' @(220, 940) 3

    # Nach einem Fehlversuch (das Item kommt über Pause) kurz fragen: Mit 25 s Warten hielte ein hängender Dienst den Nutzer über eine Stunde hin.
    $good = "[200, 202].includes(Number(`$json.statusCode))"
    $collect = New-KernHttpNode 'Collect kern answer' @(660, 760) "={{ 'http://127.0.0.1:8095/runs/' + `$('Runtime').first().json.run_id + '/collect?wait=' + ($good ? 25 : 0) }}" "={{ $good ? 40000 : 5000 }}"
    $answerFinal = Build-If 'Kern answer final?' @(880, 760) "={{ Number(`$json.statusCode) === 200 && (`$json.body || {}).final === true }}" 'true' 'equals' 'boolean'
    $keepWaiting = Build-If 'Keep waiting?' @(880, 940) "={{ Number(`$json.statusCode) === 200 && `$runIndex < 600 }}" 'true' 'equals' 'boolean'
    $retryCollect = Build-If 'Retry collect?' @(880, 1120) "={{ Number(`$json.statusCode) !== 404 && `$runIndex < 100 }}" 'true' 'equals' 'boolean'
    $pauseCollect = Build-WaitSeconds 'Pause' @(660, 1120) 3

    $lostRun = Build-Pg 'Read lost run' @(1100, 1120) 'SELECT agent.fn_run_collect($1::jsonb) AS r;' ([ordered]@{
        run_id = "`$('Runtime').first().json.run_id"
        lost   = 'true'
    }) -ContinueOnError
    # Höher als 'Kern answer': Der höhere Zweig läuft zuerst, und die Rückgabe des Vermittlers ist die Ausgabe des zuletzt gelaufenen Knotens.
    $alarm = Build-Pg 'Kern alarm' @(1320, 620) 'SELECT core.fn_kern_alarm_note($1::jsonb) AS r;' ([ordered]@{
        code    = "((b) => b.error || b.reason || 'kern_unreachable')((`$('Collect kern answer').isExecuted ? `$('Collect kern answer') : `$('Start kern run')).first().json.body || {})"
        chat_id = "String(`$('Start').first().json.chat_id || '')"
    }) -ContinueOnError
    $sendAlarm = Build-CallWorkflow 'Send kern alarm' @(1540, 620) (Get-RequiredWorkflowId 'core.sub_send_messages' -Caller 'Build-AgentSubDispatchAgent') 'core.sub_send_messages' ([ordered]@{
        messages = "={{ JSON.stringify((`$json.r || {}).messages || []) }}"; chat_id = '' })
    $sendAlarm.parameters.options = [ordered]@{ waitForSubWorkflow = $false }; $sendAlarm['onError'] = 'continueRegularOutput'

    $kernAnswerJs = @'
// Genau ein Item, nur was der Verteiler lesen darf: Jedes weitere Feld läse das Router-Modell mit und stünde in seinem Gedächtnis.
const j = $input.first().json || {};
const r = j.r || j.body || {};
const T = ($('Package status').first().json || {}).t || {};
const lost = r.final !== true;   // Datenbank weg oder Lauf nie angelegt
const error = lost ? 'kern_unreachable' : (r.error || '');
const output = lost ? (T['core.dispatch.no_answer'] || 'core.dispatch.no_answer') : String(r.output || '');
return [{ json: { reply: error ? { ok: false, error, output } : { output }, events: Array.isArray(r.events) ? r.events : [] } }];
'@
    $kernAnswer = [ordered]@{
        parameters = [ordered]@{ jsCode = $kernAnswerJs; mode = 'runOnceForAllItems' }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(1320, 760); id = (New-Id); name = 'Kern answer'
    }
    $hasEvents = Build-If 'Onboarding events?' @(1540, 760) "={{ (`$json.events || []).length > 0 }}" 'true' 'equals' 'boolean'
    $splitEvents = [ordered]@{
        parameters = [ordered]@{ jsCode = 'return $input.first().json.events.map((e) => ({ json: e }));'; mode = 'runOnceForAllItems' }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(1760, 680); id = (New-Id); name = 'Split events'
    }
    # Wartet, damit die Weiter-Karte vor der Antwort steht. alwaysOutputData: ohne Item liefe 'Ensure output' nie, und die Antwort wäre weg.
    $progress = Build-CallWorkflow 'Onboarding progress' @(1980, 680) (Get-RequiredWorkflowId 'core.sub_onboarding_progress' -Caller 'Build-AgentSubDispatchAgent') 'core.sub_onboarding_progress' ([ordered]@{
        chat_id            = "={{ String(`$('Start').first().json.chat_id || '') }}"
        package            = "={{ String(`$json.package || '') }}"
        area_completed_now = 'true'
        area_all_skipped   = "={{ String(`$json.area_all_skipped === true) }}"
    }) -Mode 'each'
    $progress['onError'] = 'continueRegularOutput'; $progress['alwaysOutputData'] = $true

    $ensureJs = @'
// Agent-Ergebnis unveraendert durchreichen. Nur wenn KEIN Text (output) kam — Eingangs-Gate des Agenten
// ({ok:false,error}), Laufzeitfehler (onError -> {error}) — einen freundlichen Text ergaenzen, damit der
// Telegram-Relay (liest .output) und das Router-Modell nie leer ausgehen.
// Der Text kommt aus dem Textkatalog (core.dispatch.no_answer, Sprache des Absenders, geladen in 'Package status').
// Ergebnis aus 'Run agent' bzw. 'Kern answer' selbst (davor liegt 'Close thinking lease', dessen Ausgabe die DB-Antwort ist).
const T = ($('Package status').first().json || {}).t || {};
const NO_ANSWER = T['core.dispatch.no_answer'] || 'core.dispatch.no_answer';
const EMPTY_OK = String($('Start').first().json.empty_ok || '') === 'true';
const out = [];
for (const item of $('Kern answer').isExecuted ? [{ json: $('Kern answer').first().json.reply }] : $('Run agent').all()) {
  const j = item.json || {};
  if (typeof j.output === 'string' && j.output.trim() !== '') { out.push({ json: j }); continue; }
  // Berater (empty_ok): eine leere Antwort ohne Fehler ist gewollt (Karte vorgeschlagen); der Orchestrator sendet die Karte
  // am Laufende bzw. den festen Hinweis, wenn keine kam. Ein Fehler-Objekt bekommt weiter den freundlichen Text.
  if (EMPTY_OK && typeof j.output === 'string' && !j.error && j.ok !== false) { out.push({ json: Object.assign({}, j, { output: '' }) }); continue; }
  out.push({ json: Object.assign({}, j, { output: NO_ANSWER }) });
}
return out.length ? out : [{ json: { output: NO_ANSWER } }];
'@
    $ensure = [ordered]@{
        parameters = [ordered]@{ jsCode = $ensureJs; mode = 'runOnceForAllItems' }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(180, 200); id = (New-Id); name = 'Ensure output'
    }

    $msgExpr = @'
={{ (() => {
  const s = $('Package status').item.json || {};
  const r = s.r || {};
  const T = s.t || {};
  const pkg = $('Start').item.json.package;
  const name = s.pkg_name || pkg;
  const k = !r.is_owner ? 'core.dispatch.unavailable' : (r.reason === 'inactive' ? 'core.dispatch.inactive' : (r.reason === 'incomplete' ? 'core.dispatch.incomplete' : 'core.dispatch.not_installed'));
  return String(T[k] || k).split('{name}').join(name);
})() }}
'@
    $notAvail = Build-Set 'Not available' @(-220, 420) @(
        ,@('ok', 'false', 'boolean')
        ,@('error', "={{ (`$('Package status').item.json.r || {}).reason || 'unavailable' }}", 'string')
        ,@('output', $msgExpr.Trim(), 'string')
    )

    $sticky = Build-Sticky 'Doc: Überblick' @(-900, -60) 'agent.sub_dispatch_agent — Core-Vermittler zu Paket-Agenten' (@'
Der Verteiler (agent.orchestrator.main_route) ruft Paket-Agenten und den Haushalts-Knopf (agent.guide, package core) NUR hierueber. Der Fehler-Durchlass an Run agent ist tragend: ohne ihn stuerzt der Knoten ab, sobald der Agent auf eine Freigabe wartet. Grund: n8n aktiviert einen Workflow nur, wenn alle FEST eingetragenen Execute-Workflow-Ziele existieren -> ohne installiertes Paket war der Bot taub.

**Eingaben (fest vom Aufrufer, Build-Zeit):** workflow_id, package + task, chat_id, call_depth, empty_ok, thinking ('loop' = Paket-Befehle/-Onboarding-Tipps ohne eigene Anzeige; leer = KI-Weg, dort zeigt der Orchestrator die Anzeige), agent (Name ohne agent.) + runtime (leer oder kern; bei kern ist workflow_id leer). Anzeigename + Hinweise aus dem Textkatalog in der Sprache des Absenders (Package status).
**Ablauf:** core.fn_package_status -> aktiv? [thinking='loop' + privater Chat: Open thinking lease (agent.thinking_lease) -> Show thinking (core.sub_show_thinking, fire-and-forget, Erneuerung alle 5 s)] + Run agent (AUSDRUCKS-ID = keine Aktivierungspruefung) -> Close thinking lease (Schalter weg + Draft-Fenster abwarten, VOR der Rückgabe = vor der Antwort; ohne Schalter No-op) -> Ensure output. Sonst Not available: Owner sieht `lifeagents package install|activate <pkg>`, Mitglieder "nicht verfügbar".
**Kinder-Sicht:** feste Eingabe audience (Manifest provides.agents[].audience, fehlt = adults). Audience ok? laesst bei all jeden durch, sonst nur, wenn core.fn_sender_sees_household(chat_id) true ist (owner/partner, Regel der Mini-App); sonst Household only = {ok:false, error:household_only, output = core.dispatch.household_only} ohne Agent-Lauf. Fail-closed: ein DB-Fehler im Package status sperrt hier auch Erwachsene.
**Rueckgabe:** immer ein Item mit .output (Relays + Router-Modell lesen es). Ensure output fuellt ein fehlendes oder leeres .output mit core.dispatch.no_answer; Ausnahme empty_ok='true' (der Aufrufer setzt es fuer Berater): eine leere Antwort ohne Fehler bleibt leer, weil der Berater eine Karte vorgeschlagen hat (der Orchestrator sendet sie am Laufende, sonst den festen Hinweis).
**Anti-Loop:** Sub, kein Agent; call_depth nur durchgereicht. Naht-Lint: kein Core-Workflow traegt eine literale Paket-Workflow-ID.
'@) 300 520 'Ablauf'

    $kernSticky = Build-Sticky 'Doc: Kern' @(-900, 720) 'Weg in den Dienst provisioning/kern' (@'
Runtime entscheidet einmal je Aufruf: runtime 'kern' vom Aufrufer (Manifest des Pakets) oder das Paket steht in der Einstellung runtime.kern_packages (Standard none). Alles andere, auch ein Lesefehler, bleibt bei Run agent.

**Starten:** Start kern run schickt den Auftrag mit einer eigenen run_id. Ohne Verbindung oder bei 5xx neun Wiederholungen alle 3 s mit derselben run_id (der Dienst rechnet je Kennung nur einmal), bei 4xx keine.
**Abholen:** Collect kern answer hält die Verbindung bis zu 25 s und fragt weiter, auch während eine Karte offen ist (Notgrenze rund 4 Stunden). Fehlversuche: 100 mit je 3 s Pause, zusammen 5 bis 13 Minuten.
**Aufgeben:** Read lost run (agent.fn_run_collect mit lost) nennt den Text nach dem Stand der Datenbank, denn der Lauf kann schon gespeichert haben. Kern alarm (core.fn_kern_alarm_note) meldet dem Owner den Code, denselben nicht öfter als runtime.alarm_repeat_s erlaubt. Kein Ausweichen auf den n8n-Agenten: Das könnte doppelt speichern.
**Rückgabe:** Kern answer gibt nur output oder ok, error und output weiter. Hat der Lauf einen Einrichtungs-Bereich geschlossen, ruft Onboarding progress je Ereignis core.sub_onboarding_progress und wartet, damit die Weiter-Karte vor der Antwort steht.
'@) 460 640 'Ablauf'

    $nodes = @($start, $status, $usable, $audienceOk, $householdOnly, $thinkingGate, $openThinking, $thinking, $run, $closeThinking, $ensure, $notAvail, $sticky,
               $runtime, $inKern, $kernStart, $kernStarted, $retryStart, $pauseStart, $collect, $answerFinal, $keepWaiting, $retryCollect, $pauseCollect,
               $lostRun, $alarm, $sendAlarm, $kernAnswer, $hasEvents, $splitEvents, $progress, $kernSticky)
    $conns = [ordered]@{
        'Start'               = @{ main = @( ,@( E 'Package status' ) ) }
        'Package status'      = @{ main = @( ,@( E 'Package usable?' ) ) }
        'Package usable?'     = @{ main = @( @( E 'Audience ok?' ), @( E 'Not available' ) ) }
        'Audience ok?'        = @{ main = @( @( (E 'Thinking private?'), (E 'Runtime') ), @( E 'Household only' ) ) }
        'Thinking private?'   = @{ main = @( ,@( E 'Open thinking lease' ) ) }   # [0] Schleife; [1] KI-Weg/Gruppe -> nichts
        'Open thinking lease' = @{ main = @( ,@( E 'Show thinking' ) ) }
        'Run agent'           = @{ main = @( ,@( E 'Close thinking lease' ) ) }
        'Close thinking lease' = @{ main = @( ,@( E 'Ensure output' ) ) }
        'Runtime'             = @{ main = @( ,@( E 'In kern?' ) ) }
        'In kern?'            = @{ main = @( @( E 'Start kern run' ), @( E 'Run agent' ) ) }
        'Start kern run'      = @{ main = @( ,@( E 'Kern run started?' ) ) }
        'Kern run started?'   = @{ main = @( @( E 'Collect kern answer' ), @( E 'Retry start?' ) ) }
        'Retry start?'        = @{ main = @( @( E 'Pause start' ), @( E 'Read lost run' ) ) }
        'Pause start'         = @{ main = @( ,@( E 'Start kern run' ) ) }
        'Collect kern answer' = @{ main = @( ,@( E 'Kern answer final?' ) ) }
        'Kern answer final?'  = @{ main = @( @( E 'Kern answer' ), @( E 'Keep waiting?' ) ) }
        'Keep waiting?'       = @{ main = @( @( E 'Collect kern answer' ), @( E 'Retry collect?' ) ) }
        'Retry collect?'      = @{ main = @( @( E 'Pause' ), @( E 'Read lost run' ) ) }
        'Pause'               = @{ main = @( ,@( E 'Collect kern answer' ) ) }
        'Read lost run'       = @{ main = @( ,@( (E 'Kern alarm'), (E 'Kern answer') ) ) }
        'Kern alarm'          = @{ main = @( ,@( E 'Send kern alarm' ) ) }
        'Kern answer'         = @{ main = @( ,@( E 'Onboarding events?' ) ) }
        'Onboarding events?'  = @{ main = @( @( E 'Split events' ), @( E 'Close thinking lease' ) ) }
        'Split events'        = @{ main = @( ,@( E 'Onboarding progress' ) ) }
        'Onboarding progress' = @{ main = @( ,@( E 'Close thinking lease' ) ) }
    }
    return (Build-Workflow 'agent.sub_dispatch_agent' $nodes $conns)
}
