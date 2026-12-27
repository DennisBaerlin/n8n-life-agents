#Requires -Version 7.6
# Geteilter Bau-Helfer der generischen Core-Advisor-Engine-Crons. Dot-gesourct von build.ps1.
# Die zwei Crons (agent.advisor.cron_drift_check + agent.advisor.cron_review) teilen denselben Schwanz:
#   F9-Gate -> iterate core.advisors via core.fn_advisor_review_evaluate -> Build message (Code, det.)
#   -> Anything to report? -> Phrase (model.advisor_review, onError continue) -> Choose text -> Telegram.
# Faktorisiert, damit die zwei Cron-Builder nicht driften; der Phrasing-Schwanz
# (Load model config + Phrase + Umschalter + Choose text) ist der geteilte
# New-AdvisorPhrasingTail (lib/build_helpers.ps1), den auch der estate-Jahres-Review nutzt.
# Unterschied der beiden Crons = nur (a) Cadence/Enable-Key, (b) die Evaluate-Query, (c) die Build-JS,
# (d) der Send-Node-Name.
#
# Generisch: der Cron kennt keine finance-Felder, er rendert die paket-gelieferte Struktur (alert.msg / digest.lines)
#   mit dem geteilten Renderer in Owner-Sprache, das LLM formuliert in dieser Sprache um. Ein weiterer Advisor
#   fliesst ohne Cron-Aenderung durch (Registry-Iteration).
# Rolle: laeuft unter dem Haupt-RW-Credential (Build-Pg-Default = WRITE), die Evaluate-fn schreibt
#   Latch-State (Praezedenz cron_monitor_check_triggers; die SQL ist entwickler-geschrieben + deterministisch,
#   kein LLM-formuliertes SELECT -> kein core_ro/DEFINER-Fenster noetig).
# Per-Person-Faecherung: geteilter CTE-Kopf beider Advisor-Crons (drift_check + review). Faechert
# core.advisors generisch ueber die Personen: per_user-Domains (career, scope='per_user' in core.context_scopes)
# ueber agent.fn_context_persons(plan_context) je Person; household-Domains (finance) mit person_id=NULL
# (v_source 'advisor:'||domain, kein Suffix). Die VOLATILE Eval-fn faecherte sonst nur
# am Owner (1-arg). Nur die ev-Projektion danach unterscheidet die beiden Crons (alerts vs. digest) -> der
# Kopf lebt hier einmal, beide Crons prefixen ihn. Edge: per_user-Domain mit 0 Plaenen -> 0 pids-Zeilen
# -> die Domain wird nicht evaluiert (kein Plan = kein Alert); ein verwaister Person-Latch
# beim Plan-Loeschen wird im Person-Purge (fn_remove_household_person) geraeumt.
# Domaenen mit eigenem Review-Cron (core.advisors.own_review_cron, estate) laufen hier nicht mit:
# sonst latchte der geteilte Drift-Waechter ihre Alerts unter falschem Rahmen und der eigene Cron fand den Latch leer.
# person_name (Vorname; NULL bei household) liefert die eine Stelle fuer beide Crons (Person im Alert/Digest nennen).
function Get-AdvisorFanoutCte {
    @'
adv AS (
  SELECT a.domain, a.plan_context, COALESCE(cs.scope, 'household') AS scope
  FROM core.advisors a
  LEFT JOIN core.context_scopes cs ON cs.context_name = a.plan_context
  WHERE NOT a.own_review_cron
),
pids AS (
  SELECT a.domain, p.person_id,
         (SELECT split_part(ap.full_name, ' ', 1) FROM agent.persons ap WHERE ap.person_id = p.person_id) AS person_name
  FROM adv a
  CROSS JOIN LATERAL (
    SELECT person_id FROM agent.fn_context_persons(a.plan_context) WHERE a.scope = 'per_user'
    UNION ALL
    SELECT NULL::text WHERE a.scope <> 'per_user'
  ) p
)
'@
}

# Geteilter Rahmen der Berater-Crons (Fusszeile, Abschalten-Knopf, Prompt-Label der Sprache), eine Adresse fuer
# drift_check + review. Keys fuer die Eval-Query ($AdvisorChromeKeys); das JS setzt im Build-Code U (uiRender) und
# ui (Text-Buendel aus core.fn_ui_texts_for) voraus und definiert `chrome`.
# Der Quartals-Bericht schaltet nur sich selbst ab: eigene Texte (-Suffix '_report'), sonst nennt sein Knopf den anderen Schalter.
$script:AdvisorChromeKeys = @('core.advisor.footer_off', 'core.advisor.btn_off')
$script:AdvisorReportChromeKeys = @('core.advisor.footer_off_report', 'core.advisor.btn_off_report')
function Get-AdvisorChromeJs([string]$Suffix = '') {
    "const chrome = { footer: U.t('core.advisor.footer_off$Suffix'), btn_off: U.t('core.advisor.btn_off$Suffix'),`n" +
    "  language_label: ui.language_label || 'en' };`n"
}

# Nach dem Senden: gescheitert -> die in diesem Lauf gesetzten Merker freigeben (sonst gilt der Hinweis als gesagt und kommt nie), dann
# den Lauf als Fehler beenden (Alarm an den Owner). Geteilt von New-AdvisorCron und dem estate-Jahres-Review. -LatchedJs = JS-Ausdruck
# auf 'latched' aus core.fn_advisor_alerts_cap; ohne Merker (Rueckblick) gibt der Schritt nichts frei. Der Send-Knoten braucht
# onError continueRegularOutput. -Next = Knoten nach erfolgreichem Senden.
function New-AdvisorSendCheck {
    param([Parameter(Mandatory)][string]$SendNodeName, [Parameter(Mandatory)][string]$LatchedJs, [string]$Next = '')
    $ok = @(if ($Next) { E $Next })
    @{
        Nodes = @(
            (Build-If 'Sent?' @(840, 0) '={{ !$json.error }}' 'true' 'equals' 'boolean')
            (Build-Pg 'Release latches' @(1060, 140) `
                "=SELECT count(core.fn_notify_resolve(x->>'source', x->>'key')) AS n FROM jsonb_array_elements((`$1::jsonb)->'latched') x;" `
                ([ordered]@{ latched = $LatchedJs }) -ContinueOnError)
            (Build-Err 'Send failed' @(1280, 140) 'The advisor message could not be sent. Its hints are released and come again on the next run.')
        )
        Conns = [ordered]@{
            $SendNodeName     = @{ main = @( ,@( E 'Sent?' ) ) }
            'Sent?'           = @{ main = @( $ok, @( E 'Release latches' ) ) }
            'Release latches' = @{ main = @( ,@( E 'Send failed' ) ) }
        }
    }
}

function New-AdvisorCron {
    param(
        [Parameter(Mandatory)][string]$WorkflowName,    # agent.advisor.cron_drift_check
        [Parameter(Mandatory)][string]$ScheduleKey,     # core schedule.<key>  (drift_check | plan_review)
        [Parameter(Mandatory)][string]$CronEnableKey,   # core cron_enable.<key> (drift_check | plan_review)
        [Parameter(Mandatory)][string]$EvalSql,         # Pg-Query: eine Zeile, jsonb-Spalte als Build-Input
        [Parameter(Mandatory)][string]$BuildJs,         # Code-JS: return [{ json: { det_text, report:bool, language_label, footer, btn_off } }]
        [Parameter(Mandatory)][string]$SendNodeName,    # 'Send drift' | 'Send review'
        [Parameter(Mandatory)][string]$StickyBody,      # Ueberblicks-Sticky-Text (cron-spezifisch)
        [switch]$Silent,                                # Nachricht ohne Ton (Rueckblick)
        [switch]$WhatNow,                               # Knopf core.advisor.btn_what_now + Eintrag ins Gespraechs-Gedaechtnis (Build message liefert what_now_domain, note_msg, btn_what_now)
        [switch]$AlertPrompts                           # Eval-SQL liefert Spalte prompts (core.fn_advisor_alert_prompts): eigener Versand-Zweig je Frage
    )
    $trig = Build-ScheduleTrigger @(-1100, 0) -ScheduleKey $ScheduleKey

    # F9 Cron-Gating: nur wenn Paket aktiv und cron_enable -> sonst No-op (fail-closed).
    # DB entscheidet. Toggle: lifeagents config set cron_enable <key> true (kein Rebuild).
    $gate = Build-Pg 'Cron enabled?' @(-880, 0) `
        "=SELECT core.fn_package_active('core') AND COALESCE(core.fn_config_get('core','cron_enable','$CronEnableKey') = 'true', false) AS enabled" `
        $null
    $ifEnabled = Build-If 'Cron on?' @(-660, 0) '={{ $json.enabled }}' 'true' 'equals' 'boolean'
    $off = Build-NoOp 'Disabled' @(-440, 200)

    # Generischer Eval-Pass: iteriert core.advisors, ruft je Domain core.fn_advisor_review_evaluate
    # (Registry-Dispatch + Latch). MATERIALIZED CTE -> die VOLATILE Eval-fn laeuft genau 1x je Advisor.
    $evaluate = Build-Pg 'Evaluate advisors' @(-440, 0) $EvalSql $null

    # Deterministischer Message-Text (Fallback + LLM-Input) — Code, kein LLM. report=false -> Quiet run.
    $build = [ordered]@{
        parameters = [ordered]@{ jsCode = $BuildJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-220, 0)
        id = (New-Id); name = 'Build message'
    }

    # Stiller Lauf (drift: keine neuen Breaches) -> keine Message.
    $ifReport = Build-If 'Anything to report?' @(0, 0) '={{ $json.report }}' 'true' 'equals' 'boolean'
    $quiet = Build-NoOp 'Quiet run' @(180, 200)

    # LLM formuliert nur um (Zahlen unveraendert); Fehler -> deterministischer Text (Choose text). Geteilter Schwanz
    # (lib/build_helpers.ps1): Load model config (model.advisor_review bei jedem Lauf, Denk-Tiefe niedrig) + Phrase +
    # Umschalter + Choose text. Load model config sitzt vor Evaluate (Latch-Write erst nach erfolgreichem Laden).
    $tail = New-AdvisorPhrasingTail -ConfigPackage 'core' -ConfigKey 'advisor_review' -Effort low `
        -PromptLead 'Rewrite the following periodic advisor check-in as a short, friendly Telegram message, written in the language {language}. PLAIN TEXT only (no markdown, no asterisks). Keep EVERY number, amount and date EXACTLY as written (do not reformat them) and keep every warning or hint sentence. Maximum 16 lines. Text:\n\n'

    # Escape an (Helper-Default): der Phrase-Prompt erzwingt Plain Text, aber Modell-Output ist keine
    # Garantie — ein ungepaartes _/*/[ haette den Send gecrasht ("can't parse entities").
    # Abschalten-Knopf core.advisor.btn_off bzw. btn_off_report (callback_data cron_off:<ScheduleKey>) -> der Owner schaltet
    # diesen Waechter-Cron mit einem Tipp ab (Orchestrator-Callback -> core.fn_set_cron_enable). Fusszeile
    # nennt das. Re-Aktivieren per /reminders. Reitet nur auf echten
    # Nudges mit (Send feuert nur bei report=true). ScheduleKey = drift_check|plan_review (whitelisted).
    $buttons = @( @{ Text = "={{ `$('Build message').first().json.btn_off }}"; Data = "cron_off:$ScheduleKey" } )
    if ($WhatNow) { $buttons = @( @{ Text = "={{ `$('Build message').first().json.btn_what_now }}"; Data = "={{ 'plan:drift:' + `$('Build message').first().json.what_now_domain }}" } ) + $buttons }
    $silentArg = if ($Silent) { $true } else { $null }
    $send = New-TelegramInlineKeyboardSendNode $SendNodeName -Message $ScheduleKey @(620, 0) `
        "={{ `$json.message + '\n\n' + `$('Build message').first().json.footer }}" `
        $buttons -DisableNotification $silentArg -OnError 'continueRegularOutput'
    $check = New-AdvisorSendCheck -SendNodeName $SendNodeName -Next $(if ($WhatNow) { 'Note turn' } else { '' }) `
        -LatchedJs "JSON.parse(`$('Evaluate advisors').first().json.latched || '[]')"
    # Nach dem Senden in beide Gedaechtnisse (Berater + Router), damit eine freie Antwort die Meldung kennt; nie der vom Modell umformulierte Text.
    $note = Build-Pg 'Note turn' @(1060, -100) `
        ("=WITH t AS (SELECT core.fn_person_chat_id(agent.fn_owner_person_id())::text AS chat_id, a.advisor_agent AS agent FROM core.advisors a WHERE a.domain = (`$1::jsonb)->>'domain') " +
         "SELECT agent.fn_note_proactive_turn(jsonb_build_object('chat_id', t.chat_id, 'agent', t.agent, 'msg', (`$1::jsonb)->'msg')) AS a, " +
         "agent.fn_note_proactive_turn(jsonb_build_object('chat_id', t.chat_id, 'agent', 'orchestrator', 'via', t.agent, 'msg', (`$1::jsonb)->'msg')) AS b FROM t WHERE t.agent IS NOT NULL;") `
        ([ordered]@{ domain = "`$('Build message').first().json.what_now_domain"; msg = "`$('Build message').first().json.note_msg" }) -ContinueOnError

    $stickyOverview = Build-Sticky 'Überblick' @(-1140, -360) `
        'Generische Core-Advisor-Engine (Latch entscheidet DB, LLM nur Phrasing)' `
        ($StickyBody + " WS-3 Phase A: der Send trägt einen Abschalten-Inline-Button (callback_data cron_off:$ScheduleKey) -> der Owner schaltet diesen Wächter-Cron per Tipp ab (Orchestrator-Callback -> core.fn_set_cron_enable, core.config cron_enable); Re-Aktivieren per /reminders (Roter Faden Paket B). Scheitert das Senden, gibt Release latches die Merker dieses Laufs frei, der Hinweis kommt beim nächsten Lauf; der Lauf endet als Fehler. Tagesbudget: Die Evaluate-fn belegt den Slot des Owners, bevor sie Merker setzt; ohne Platz bleibt der Lauf still (deferred) und meldet an einem späteren Tag.") 340 760

    $stickyEval = Build-Sticky 'Doc Engine' @(-480, -360) `
        'core.fn_advisor_review_evaluate (Registry-Dispatch + Latch, off-canvas)' `
        ('Evaluate advisors FÄCHERT core.advisors x Personen (P2b-2 Get-AdvisorFanoutCte: per_user-Domains wie career je Person via agent.fn_context_persons(plan_context), household-Domains wie finance mit person_id=NULL) und ruft je (Domain, Person) core.fn_advisor_review_evaluate(domain, person_id) (MATERIALIZED CTE -> die VOLATILE Eval-fn läuft EXAKT 1x je (Advisor, Person)). Der Core-Wrapper: Registry-Lookup domain->review_fn (z. B. finance.fn_advisor_review), dyn. EXECUTE, dann LATCH gegen die geteilte core.notification_state (source=advisor:domain[:person_id]) über core.fn_should_notify/fn_notify_reconcile (Erst-/Re-Breach -> send=true; bereits fired -> still; wieder im Band -> Re-Arm via Reconcile-GC räumt stale metric_keys; person_id=NULL byte-gleich heute). Läuft unter dem Haupt-RW-Credential (Build-Pg-Default) — die fn SCHREIBT Latch-State (Präzedenz cron_monitor_check_triggers). GENERIK: der Cron kennt keine Paket-Felder, er rendert die paket-gelieferte Struktur (alert.msg / digest.lines) in Owner-Sprache, die Texte kommen aus derselben Anweisung wie der Latch (core.fn_ui_texts_for); model.advisor_review formuliert in dieser Sprache um (jede Zahl wörtlich) (Load model config liest es bei JEDEM Lauf VOR Evaluate -> ein Ladefehler stoppt den Lauf, bevor ein Latch geschrieben ist; Umschalter mit einem Knoten je Claude-Modell), onError continue -> Fallback = der deterministische Text (Choose text). Build message setzt report=false -> Quiet run (keine Message).') 360 700

    # Abgetrennte Punkte als eigene offene Frage: eigener Zweig direkt hinter Evaluate (oben = laeuft vor der Sammel-Meldung),
    # unabhaengig von report, Umformulierung und Send. Gedaechtnis nur, wenn genau die angelegte Frage hinausging (sonst haette
    # send_next eine andere, aeltere Frage gesendet); scheitert der Versand, bleibt die Zeile ohne message_id und der
    # naechste Lauf dieses Zeitplans holt sie nach (core.fn_advisor_alert_prompts), nie die naechste Antwort im Chat.
    $promptNodes = @()
    if ($AlertPrompts) {
        $splitJs = @'
let list = [];
try { list = JSON.parse($('Evaluate advisors').first().json.prompts || '[]'); } catch (e) { list = []; }
return (Array.isArray(list) ? list : []).filter((p) => p && p.chat_id && p.prompt_id)
  .map((p) => ({ json: { chat_id: String(p.chat_id), prompt_id: String(p.prompt_id), note_msg: Array.isArray(p.note_msg) ? p.note_msg : [] } }));
'@
        $split = [ordered]@{ parameters = [ordered]@{ jsCode = $splitJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                             position = @(-220, -260); id = (New-Id); name = 'Split alert prompts' }
        $sendQ = Build-CallWorkflow 'Send alert prompt' @(0, -260) (Get-RequiredWorkflowId 'core.sub_send_chat_prompt' 'New-AdvisorCron') 'core.sub_send_chat_prompt' ([ordered]@{
            chat_id = '={{ $json.chat_id }}'; replied = 'false'; run_started_at = ''; send_next = 'notice'; note_text = ''; choice_json = ''; agent = ''; asked = '' }) -Mode each
        $sendQ['onError'] = 'continueRegularOutput'
        $ifSent = Build-If 'Alert prompt sent?' @(220, -260) "={{ `$json.sent === true && String(`$json.prompt_id || '') === String(`$('Split alert prompts').item.json.prompt_id) }}" 'true' 'equals' 'boolean'
        $noteQ = Build-Pg 'Note alert prompt' @(440, -260) `
            ("=WITH t AS (SELECT (`$1::jsonb)->>'chat_id' AS chat_id, c.agent FROM agent.chat_prompts c WHERE c.id = ((`$1::jsonb)->>'prompt_id')::bigint) " +
             "SELECT agent.fn_note_proactive_turn(jsonb_build_object('chat_id', t.chat_id, 'agent', t.agent, 'msg', (`$1::jsonb)->'msg')) AS a, " +
             "agent.fn_note_proactive_turn(jsonb_build_object('chat_id', t.chat_id, 'agent', 'orchestrator', 'via', t.agent, 'msg', (`$1::jsonb)->'msg')) AS b FROM t;") `
            ([ordered]@{ chat_id = "`$('Split alert prompts').item.json.chat_id"; prompt_id = "`$('Split alert prompts').item.json.prompt_id"; msg = "`$('Split alert prompts').item.json.note_msg" }) -ContinueOnError
        $promptNodes = @($split, $sendQ, $ifSent, $noteQ)
    }

    $nodes = @($trig, $gate, $ifEnabled, $off, $tail.LoadNode, $evaluate, $build, $ifReport, $quiet) + $promptNodes +
             @($tail.Nodes) + @($send) + $check.Nodes + @($stickyOverview, $stickyEval) + $(if ($WhatNow) { ,$note } else { @() })
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @(
            @( E 'Load model config' ),
            @( E 'Disabled' )
        ) }
        'Load model config'           = @{ main = @( ,@( E 'Evaluate advisors' ) ) }
        'Evaluate advisors'           = @{ main = @( ,@( E 'Build message' ) ) }
        'Build message'               = @{ main = @( ,@( E 'Anything to report?' ) ) }
        'Anything to report?'         = @{ main = @(
            @( E 'Phrase message' ),
            @( E 'Quiet run' )
        ) }
        'Choose text'                 = @{ main = @( ,@( E $SendNodeName ) ) }
    }
    foreach ($k in $tail.Connections.Keys) { $conns[$k] = $tail.Connections[$k] }
    if ($AlertPrompts) {
        $conns['Evaluate advisors']   = @{ main = @( ,@( (E 'Split alert prompts'), (E 'Build message') ) ) }
        $conns['Split alert prompts'] = @{ main = @( ,@( E 'Send alert prompt' ) ) }
        $conns['Send alert prompt']   = @{ main = @( ,@( E 'Alert prompt sent?' ) ) }
        $conns['Alert prompt sent?']  = @{ main = @( @( E 'Note alert prompt' ), @() ) }
    }
    foreach ($k in $check.Conns.Keys) { $conns[$k] = $check.Conns[$k] }
    return Build-Workflow $WorkflowName $nodes $conns
}
