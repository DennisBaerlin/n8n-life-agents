#Requires -Version 7.6
# Definition agent.advisor.cron_drift_check -> Build-CronAdvisorDriftCheck. Dot-gesourct von build.ps1.
# Taeglicher Drift-Waechter der generischen Core-Advisor-Engine (schedule.drift_check 10:00, beim
# Einspielen aus core.config eingesetzt). Iteriert core.advisors, rechnet Soll-Ist-Drift + Staleness, latcht (geteilte core.notification_state):
# nur eine neu gebreachte Metrik schickt eine Message, ein stiller Lauf bleibt stumm (kein Tages-Spam).
# Opt-in ueber F9 (cron_enable.drift_check, default 'false' bis ein Plan publiziert ist). Geteilter Schwanz
# in New-AdvisorCron (cron.advisor_common.ps1).
function Build-CronAdvisorDriftCheck {
    # Eine Zeile: alle neu gebreachten alert-Objekte (paket-gelieferte msg-Struktur) ueber alle Advisor x Personen.
    # Vor der Kappung trennt core.fn_advisor_alert_prompts hoechstens einen Punkt als eigene offene Frage ab (Spalte prompts);
    # die Kappung zaehlt nur die Zeilen der Sammel-Meldung.
    # Per-Person-Faecherung via dem geteilten Get-AdvisorFanoutCte-Kopf (per_user je Person, household NULL).
    # MATERIALIZED CTE -> die VOLATILE Eval-fn (schreibt Latch) laeuft genau 1x je (Advisor, Person); ohne neue
    # Breaches -> '[]'. jsonb als ::text (n8n-Pg-Node-Quirk: jsonb robust ueber JSON.parse, Muster Monitor-Cron).
    # alerts werden ueber (Domain x Person) flachgezogen (jsonb_agg = je Element eine eigene Zeile, kein Collapse).
    # Textkatalog: die Texte (Owner-Sprache; Keys = die festen + alle tpl-Keys der Alerts) kommen in derselben
    # Anweisung wie der Latch — ein Ladefehler rollt den Latch zurueck (nie "gemeldet", ohne verschickt zu sein).
    # unsent = die in diesem Lauf frisch gesetzten Merker der Sammel-Meldung (behaltene Punkte + Erst-Merker); scheitert
    # Send drift, nimmt Reset unsent genau sie zurueck (-ResetUnsent in New-AdvisorCron).
    $cte = Get-AdvisorFanoutCte
    $keys = Get-UiKeysSql (@('core.advisor.drift_title', 'core.advisor.first_run_intro', 'core.advisor.drift_cta', 'core.advisor.btn_what_now') + $script:AdvisorChromeKeys + $script:UiRenderKeys)
    $evalSql = @"
=WITH $cte,
ev AS MATERIALIZED (
  SELECT domain, person_name, core.fn_advisor_review_evaluate(domain, person_id, '{}'::jsonb) AS r FROM pids
),
agg AS (
  SELECT COALESCE(jsonb_agg(al || jsonb_build_object('person_name', ev.person_name, 'domain', ev.domain)), '[]'::jsonb) AS alerts,
         COALESCE(bool_or((ev.r->>'first_run')::boolean), false) AS first_run
  FROM ev CROSS JOIN LATERAL jsonb_array_elements(ev.r->'alerts') al
),
sp AS MATERIALIZED (
  SELECT core.fn_advisor_alert_prompts(agg.alerts, agg.first_run) AS s, agg.first_run FROM agg
),
cap AS MATERIALIZED (
  SELECT core.fn_advisor_alerts_cap(sp.s->'alerts', sp.first_run) AS c, sp.first_run, sp.s->'prompts' AS prompts FROM sp
)
SELECT (cap.c->'alerts')::text AS alerts, cap.first_run, (cap.c->'more_line')::text AS more_line, cap.prompts::text AS prompts,
       core.fn_ui_texts_for(jsonb_build_object('keys', to_jsonb($keys), 'doc', cap.c))::text AS ui,
       ((cap.c->'latched') || (SELECT COALESCE(jsonb_agg(fl), '[]'::jsonb) FROM ev
                               CROSS JOIN LATERAL jsonb_array_elements(COALESCE(ev.r->'first_run_latched', '[]'::jsonb)) fl))::text AS unsent
FROM cap;
"@

    $buildJs = (Get-UiRenderLibJs) + @'
const alerts = JSON.parse($input.first().json.alerts || '[]');
const ui = JSON.parse($input.first().json.ui || '{}');
const U = uiRender(ui);
'@ + (Get-AdvisorChromeJs) + @'
if (!Array.isArray(alerts) || alerts.length === 0) {
  return [{ json: Object.assign({ det_text: '', report: false }, chrome) }];
}
const titleKey = $input.first().json.first_run === true ? 'core.advisor.first_run_intro' : 'core.advisor.drift_title';
const L = [U.t(titleKey), ''];
const moreLine = JSON.parse($input.first().json.more_line || 'null');
// msg = Struktur der Paket-Review-fn (Textkatalog Phase C); text/label nur noch Rueckfall fuer aeltere Pakete
// Roter Faden: per_user-Domaenen (career) nennen die Person (Vorname), um die es geht; Haushalt ohne Praefix.
for (const a of alerts) { L.push('• ' + (a.person_name ? a.person_name + ': ' : '') + (Array.isArray(a.msg) ? U.msg(a.msg) : (a.text || a.label || a.metric_key))); }
// Gibt es einen Rest, ersetzt sein Hinweis den Schlusssatz (Nachricht bleibt kurz).
L.push('', moreLine ? U.msg([moreLine]) : U.t('core.advisor.drift_cta'));
// Fuer das Gedaechtnis nur Katalog-Struktur; fn_note_proactive_turn verwirft den ganzen Eintrag bei einem langen Text-Parameter.
const noteOk = (m) => m && m.kind === 'tpl' && Object.values(m.params || {}).every(v => typeof v !== 'string' || (v.length <= 80 && !v.includes('://')));
const note_msg = [{ kind: 'tpl', value: titleKey }].concat(alerts.flatMap(a => Array.isArray(a.msg) ? a.msg : []).filter(noteOk));
return [{ json: Object.assign({ det_text: L.join('\n'), report: true, what_now_domain: alerts[0].domain, note_msg, btn_what_now: U.t('core.advisor.btn_what_now') }, chrome) }];
'@

    $sticky = 'Täglicher Drift-Wächter (schedule.drift_check 10:00, aus core.config, änderbar per lifeagents config set). Iteriert core.advisors, rechnet Soll-Ist-Drift + Staleness, LATCHT (geteilte core.notification_state, source=advisor:domain): nur eine NEU gebreachte Metrik schickt -> stiller Lauf = keine Message (kein Tages-Spam), Re-Arm wenn wieder im Band. F9-Gate (Cron on?): core.fn_package_active(core) AND core.fn_config_get(core,cron_enable,drift_check)=true (DB entscheidet, fail-closed; default false = opt-in bis ein Plan publiziert ist). Grenze je Nachricht über core.fn_advisor_alerts_cap: höchstens 5 Punkte, beim ersten Lauf 3 mit eigenem Titel; Gekürztes verliert seinen Merker und kommt an den Folgetagen, das Wichtigste zuerst. Was der Owner beim Eintragen schon gehört hat (told_keys), meldet der Wächter nicht. Build message rendert die paket-gelieferte alert.msg-Struktur in Owner-Sprache (geteilter Renderer, Zahlen per Intl; Texte aus derselben Anweisung wie der Latch); Phrase formuliert in dieser Sprache um (model.advisor_review, jede Zahl wörtlich), onError continue -> deterministischer Fallback.'

    return New-AdvisorCron `
        -WorkflowName  'agent.advisor.cron_drift_check' `
        -ScheduleKey   'drift_check' `
        -CronEnableKey 'drift_check' `
        -EvalSql       $evalSql `
        -BuildJs       $buildJs `
        -SendNodeName  'Send drift' `
        -StickyBody    ($sticky + ' Der Knopf core.advisor.btn_what_now startet den Berater der Domäne des ersten Punkts (plan:drift); Note turn trägt die Meldung ins Gedächtnis ein. Eigene Frage: Evaluate trennt vor der Kappung höchstens einen Punkt ab (core.fn_advisor_alert_prompts, Paket-fn core.advisors.alert_prompt_fn, z. B. Konto knapp als Bild-Frage); Split alert prompts -> Send alert prompt (core.sub_send_chat_prompt) läuft vor der Sammel-Meldung und unabhängig von ihr; Note alert prompt nur, wenn genau diese Frage hinausging. Erstlauf, offene oder wartende Frage im Chat oder Ablehnung: der Punkt bleibt Zeile der Sammel-Meldung.') `
        -WhatNow -AlertPrompts -ResetUnsent
}
