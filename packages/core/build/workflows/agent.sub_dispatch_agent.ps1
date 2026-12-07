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
#   ja   -> Runtime switch -> Run agent (Ausdrucks-ID, wartet auf den Agenten) | Run in kern (Paket steht im Laufzeit-Schalter) -> Ensure output (Agent-Ergebnis 1:1; nur ein
#           fehlendes output — z. B. das Eingangs-Gate des Agenten {ok:false,error} oder ein Laufzeitfehler —
#           wird durch einen freundlichen Text ergaenzt, die Relays lesen .output)
#   nein -> Not available: Owner bekommt den CLI-Hinweis (install/activate), Mitglieder "nicht verfuegbar".
#   thinking='loop' (Paket-Befehle/-Onboarding-Tipps): eigene "Bot denkt nach"-Schleife um Run agent (Schalter
#           agent.thinking_lease, vor der Rueckgabe geloescht); der KI-Weg laesst thinking leer.
# Anti-Loop: Orchestrator -> Vermittler (Sub, KEIN Agent) -> Agent -> Tool -> Gate; call_depth wird nur
# durchgereicht (das Depth-Gate sitzt weiter am Agent-Eingang). DB-Fehler beim Status-Lesen = fail-open
# (der Agent prueft am Eingang selbst noch einmal fn_package_active).
# Textkatalog: der Anzeigename des Pakets (<pkg>.package.name) und die Hinweise (core.dispatch.*) kommen zur
# Laufzeit in der Sprache des Absenders (chat_id -> Person -> agent.fn_person_lang; unbekannt -> Owner-Sprache);
# der Aufrufer reicht nur die Paket-id durch.
# Laufzeit-Schalter: nennt core.config runtime.kern_packages (Liste mit Komma, none = keines) das Paket, laeuft sein Agent im Dienst
# provisioning/kern statt in n8n (Run in kern, HTTP im Verbund). Runtime switch liest die Liste in einem eigenen Knoten:
# scheitert das Lesen, bleibt der Lauf bei n8n, statt dass Package status mit ausfaellt. Rueckfall auf Run agent nur, wenn der Kern die Verbindung gar nicht annimmt oder den Agenten nicht kennt (dann hat dort nichts begonnen);
# jede andere Stoerung endet ohne zweiten Lauf, sonst koennte eine schon bestaetigte Karte doppelt schreiben.
function Build-AgentSubDispatchAgent {
    $start = Build-Trigger @('workflow_id', 'package', 'task', 'call_depth', 'thinking', 'audience', 'empty_ok') @(-900, 300)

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

    # Laufzeit-Schalter des Pakets (Kopf dieser Datei). Der Kern bekommt dieselben drei Eingaben wie der n8n-Agent, dazu die
    # Ziel-ID, an der er den Agenten erkennt. Zeitgrenze 30 Minuten: ein Lauf kann auf mehrere Karten warten (je 10 Minuten).
    $switch = Build-Pg 'Runtime switch' @(-330, 100) `
        "SELECT ((`$1::jsonb)->>'package') = ANY (string_to_array(core.fn_config_require('core', 'runtime', 'kern_packages'), ',')) AS in_kern;" `
        ([ordered]@{ package = "String(`$('Start').item.json.package || '')" }) -ContinueOnError
    $inKern = Build-If 'Runs in kern?' @(-220, 100) "={{ `$json.in_kern === true }}" 'true' 'equals' 'boolean'
    $runKern = [ordered]@{
        parameters = [ordered]@{
            method = 'POST'; url = 'http://127.0.0.1:8095/agent/run'   # Dienst kern im Verbund (provisioning/kern), nur 127.0.0.1
            sendBody = $true; specifyBody = 'json'
            jsonBody = "={{ JSON.stringify({ workflow_id: `$('Start').item.json.workflow_id, task: `$('Start').item.json.task, chat_id: String(`$('Start').item.json.chat_id || ''), call_depth: String(`$('Start').item.json.call_depth || '1') }) }}"
            options = [ordered]@{ timeout = 1800000; response = [ordered]@{ response = [ordered]@{ fullResponse = $true; neverError = $true } } }
        }
        type = 'n8n-nodes-base.httpRequest'; typeVersion = 4.2; position = @(0, 100)
        id = (New-Id); name = 'Run in kern'; onError = 'continueRegularOutput'
    }
    # Abgelehnte Verbindung: n8n liefert den rohen Fehler als Objekt (code ECONNREFUSED), manche Fassungen nur den Klartext.
    # Ebenso zurueck zu n8n: der Kern kennt den Agenten nicht (404 unknown_agent, nicht gebaut oder mit offenen Teilen nicht geladen).
    $kernUp = Build-If 'Kern took run?' @(220, 100) "={{ !(/ECONNREFUSED|refused the connection/i.test(JSON.stringify(`$json.error || '')) || (Number(`$json.statusCode) === 404 && (`$json.body || {}).error === 'unknown_agent')) }}" 'true' 'equals' 'boolean'
    $kernResult = [ordered]@{
        parameters = [ordered]@{
            mode = 'runOnceForEachItem'
            jsCode = "const b = `$json.body;`nreturn { json: (b && typeof b === 'object' && !Array.isArray(b)) ? b : { ok: false, error: 'kern_failed' } };"
        }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(440, 100); id = (New-Id); name = 'Kern result'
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

    $ensureJs = @'
// Agent-Ergebnis unveraendert durchreichen. Nur wenn KEIN Text (output) kam — Eingangs-Gate des Agenten
// ({ok:false,error}), Laufzeitfehler (onError -> {error}) — einen freundlichen Text ergaenzen, damit der
// Telegram-Relay (liest .output) und das Router-Modell nie leer ausgehen.
// Der Text kommt aus dem Textkatalog (core.dispatch.no_answer, Sprache des Absenders, geladen in 'Package status').
// Ergebnis aus 'Run agent' selbst (davor liegt 'Close thinking lease', dessen Ausgabe die DB-Antwort ist); lief der Agent
// im Kern, aus 'Kern result'. Nach einem Rueckfall sind beide gelaufen, dann zaehlt 'Run agent'.
const T = ($('Package status').first().json || {}).t || {};
const NO_ANSWER = T['core.dispatch.no_answer'] || 'core.dispatch.no_answer';
const EMPTY_OK = String($('Start').first().json.empty_ok || '') === 'true';
const out = [];
for (const item of ($('Run agent').isExecuted ? $('Run agent') : $('Kern result')).all()) {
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
  return String(T[k] || k).split('{name}').join(name).split('{package}').join(pkg);
})() }}
'@
    $notAvail = Build-Set 'Not available' @(-220, 420) @(
        ,@('ok', 'false', 'boolean')
        ,@('error', "={{ (`$('Package status').item.json.r || {}).reason || 'unavailable' }}", 'string')
        ,@('output', $msgExpr.Trim(), 'string')
    )

    $sticky = Build-Sticky 'Doc: Überblick' @(-900, -60) 'agent.sub_dispatch_agent — Core-Vermittler zu Paket-Agenten' (@'
Der Verteiler (agent.orchestrator.main_route) ruft Paket-Agenten und den Haushalts-Knopf (agent.guide, package core) NUR hierueber. Der Fehler-Durchlass an Run agent ist tragend: ohne ihn stuerzt der Knoten ab, sobald der Agent auf eine Freigabe wartet. Grund: n8n aktiviert einen Workflow nur, wenn alle FEST eingetragenen Execute-Workflow-Ziele existieren -> ohne installiertes Paket war der Bot taub.

**Eingaben (fest vom Aufrufer, Build-Zeit):** workflow_id, package + task, chat_id, call_depth, empty_ok, thinking ('loop' = Paket-Befehle/-Onboarding-Tipps ohne eigene Anzeige; leer = KI-Weg, dort zeigt der Orchestrator die Anzeige). Anzeigename + Hinweise aus dem Textkatalog in der Sprache des Absenders (Package status).
**Ablauf:** core.fn_package_status -> aktiv? [thinking='loop' + privater Chat: Open thinking lease (agent.thinking_lease) -> Show thinking (core.sub_show_thinking, fire-and-forget, Erneuerung alle 5 s)] + Runtime switch (s. Laufzeit-Schalter) -> Run agent (AUSDRUCKS-ID = keine Aktivierungspruefung) -> Close thinking lease (Schalter weg + Draft-Fenster abwarten, VOR der Rückgabe = vor der Antwort; ohne Schalter No-op) -> Ensure output. Sonst Not available: Owner sieht `lifeagents package install|activate <pkg>`, Mitglieder "nicht verfügbar".
**Kinder-Sicht:** feste Eingabe audience (Manifest provides.agents[].audience, fehlt = adults). Audience ok? laesst bei all jeden durch, sonst nur, wenn core.fn_sender_sees_household(chat_id) true ist (owner/partner, Regel der Mini-App); sonst Household only = {ok:false, error:household_only, output = core.dispatch.household_only} ohne Agent-Lauf. Fail-closed: ein DB-Fehler im Package status sperrt hier auch Erwachsene.
**Laufzeit-Schalter:** Runtime switch liest core.config runtime.kern_packages (Paket-Liste mit Komma; Lesefehler = n8n). Runs in kern? leitet nur um, wenn das Paket darin steht: Run in kern ruft den Dienst provisioning/kern (POST 127.0.0.1:8095/agent/run, wartet bis 30 Minuten, weil ein Lauf auf Karten warten kann) -> Kern took run? -> Kern result -> Close thinking lease. Nimmt der Kern die Verbindung nicht an (ECONNREFUSED) oder kennt er den Agenten nicht (404 unknown_agent), laeuft stattdessen Run agent; jede andere Stoerung endet ohne zweiten Lauf (kern_failed) (eine bestaetigte Karte darf nie doppelt schreiben). Rueckweg: lifeagents config reset runtime kern_packages.
**Rueckgabe:** immer ein Item mit .output (Relays + Router-Modell lesen es). Ensure output fuellt ein fehlendes oder leeres .output mit core.dispatch.no_answer; Ausnahme empty_ok='true' (der Aufrufer setzt es fuer Berater): eine leere Antwort ohne Fehler bleibt leer, weil der Berater eine Karte vorgeschlagen hat (der Orchestrator sendet sie am Laufende, sonst den festen Hinweis).
**Anti-Loop:** Sub, kein Agent; call_depth nur durchgereicht. Naht-Lint: kein Core-Workflow traegt eine literale Paket-Workflow-ID.
'@) 300 520 'Ablauf'

    $nodes = @($start, $status, $usable, $audienceOk, $householdOnly, $thinkingGate, $openThinking, $thinking, $switch, $inKern, $runKern, $kernUp, $kernResult, $run, $closeThinking, $ensure, $notAvail, $sticky)
    $conns = [ordered]@{
        'Start'               = @{ main = @( ,@( E 'Package status' ) ) }
        'Package status'      = @{ main = @( ,@( E 'Package usable?' ) ) }
        'Package usable?'     = @{ main = @( @( E 'Audience ok?' ), @( E 'Not available' ) ) }
        'Audience ok?'        = @{ main = @( @( (E 'Thinking private?'), (E 'Runtime switch') ), @( E 'Household only' ) ) }
        'Runtime switch'      = @{ main = @( ,@( E 'Runs in kern?' ) ) }
        'Runs in kern?'       = @{ main = @( @( E 'Run in kern' ), @( E 'Run agent' ) ) }
        'Run in kern'         = @{ main = @( ,@( E 'Kern took run?' ) ) }
        'Kern took run?'      = @{ main = @( @( E 'Kern result' ), @( E 'Run agent' ) ) }
        'Kern result'         = @{ main = @( ,@( E 'Close thinking lease' ) ) }
        'Thinking private?'   = @{ main = @( ,@( E 'Open thinking lease' ) ) }   # [0] Schleife; [1] KI-Weg/Gruppe -> nichts
        'Open thinking lease' = @{ main = @( ,@( E 'Show thinking' ) ) }
        'Run agent'           = @{ main = @( ,@( E 'Close thinking lease' ) ) }
        'Close thinking lease' = @{ main = @( ,@( E 'Ensure output' ) ) }
    }
    return (Build-Workflow 'agent.sub_dispatch_agent' $nodes $conns)
}
