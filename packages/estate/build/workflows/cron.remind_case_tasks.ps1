#Requires -Version 7.6
# Definition agent.estate.cron_remind_case_tasks -> Build-EstateCronRemindCaseTasks. Dot-gesourct von build.ps1.
# Taeglicher Fristen-Reminder des Ereignisfalls. No-op ohne offenen Fall. Welche Aufgaben faellig sind, wer sie bekommt (genau ein
# Erwachsener je Fall) und das Reservieren kommen allein aus estate.fn_case_tasks_claim; der Workflow rendert je Empfaenger eine
# Karte mit est:-Buttons fuer die oberste (dringlichste) Aufgabe, sendet und schreibt den Merker erst nach dem Senden fest.
# Keine monitor_triggers-Zeilen (Massen-Instanziierung; Cron-vs-Trigger-Gesetz). Default an (always-on):
# cron_enable.remind_case_tasks=true, kein Chat-Toggle (nur Konsole; cron_toggle_lint-always-on-Muster).
function Build-EstateCronRemindCaseTasks {
    # Host-Verbindung fuer das Festschreiben (core.fn_notify_commit hat keinen Grant an Paket-Rollen); der Claim laeuft unter estate_rw.
    $credMain = $CRED_POSTGRES
    $CRED_POSTGRES = $CRED_ESTATE_RW

    $trig = Build-ScheduleTrigger @(-1100, 0) -ScheduleKey 'remind_case_tasks'

    # F9-Gate: nur wenn Paket aktiv und cron_enable -> sonst No-op (fail-closed).
    $gate = Build-Pg 'Cron enabled?' @(-880, 0) `
        "=SELECT core.fn_package_active('estate') AND COALESCE(core.fn_config_get('estate','cron_enable','remind_case_tasks') = 'true', false) AS enabled" `
        $null
    $ifEnabled = Build-If 'Cron on?' @(-660, 0) '={{ $json.enabled }}' 'true' 'equals' 'boolean'
    $off = Build-NoOp 'Disabled' @(-440, 200)

    $claim = Build-Pg 'Claim due tasks' @(-440, 0) `
        "WITH c AS MATERIALIZED (SELECT estate.fn_case_tasks_claim(INTERVAL '30 minutes') AS r) SELECT c.r::text AS r FROM c;"

    $splitJs = @'
let list = [];
try { list = JSON.parse($input.first().json.r || '[]'); } catch (e) { list = []; }
return (Array.isArray(list) ? list : []).map(m => ({ json: m }));
'@
    $split = [ordered]@{
        parameters = [ordered]@{ jsCode = $splitJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-220, 0)
        id = (New-Id); name = 'Split recipients'
    }

    # Texte in der Sprache des Empfaengers (leere chat_id = Owner); doc: die title_key-Strings der Aufgaben laedt
    # fn_ui_texts_for als Keys mit. Die Nachricht reist in der Zeile mit.
    $keys = Get-UiKeysSql (@('estate.dialog.case_tasks_title', 'estate.dialog.case_task_overdue', 'estate.dialog.case_task_due',
        'estate.dialog.case_tasks_more', 'estate.dialog.btn_done', 'estate.dialog.btn_not_applicable',
        'estate.dialog.subject_fallback') + $script:UiRenderKeys)
    $texts = Build-Pg 'Load texts' @(0, 0) `
        ("=SELECT core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->'msg'->>'chat_id', 'keys', to_jsonb($keys), 'doc', (`$1::jsonb)->'msg'->'tasks')) AS ui, (`$1::jsonb)->'msg' AS msg;") `
        ([ordered]@{ msg = '$json' })

    # Geteilter Renderer; Vorlagen-Titel aus dem Katalog, manuelle Titel/Namen = gespeicherte
    # Daten (Originalsprache).
    $buildJs = (Get-UiRenderLibJs) + @'
return $input.all().map(({ json: row }, i) => {
const U = uiRender(row.ui || {});
const m = row.msg || {};
const tasks = m.tasks || [];
const mark = { critical: '‼️', recommended: '•', optional: '·' };
const titleOf = t => (t.title_key && U.has(t.title_key)) ? U.t(t.title_key) + (t.title_suffix ? ' — ' + t.title_suffix : '') : t.title;
const lines = tasks.map(t => (mark[t.hardness] || '•') + ' ' + titleOf(t) + ' ('+ (t.subject || U.t('estate.dialog.subject_fallback')) + ') — '
  + U.fill(U.t(t.overdue ? 'estate.dialog.case_task_overdue' : 'estate.dialog.case_task_due'), { date: { kind: 'date', value: t.due_date } }));
const header = U.fill(U.t('estate.dialog.case_tasks_title'), { count: tasks.length });
const foot = tasks.length > 1 ? '\n\n' + U.t('estate.dialog.case_tasks_more') : '';
return { json: { chat_id: String(m.chat_id || ''), ids: m.ids || [], top_id: String(tasks[0].id), msg: [{ kind: 'tpl', value: 'estate.dialog.case_tasks_title', params: { count: tasks.length } }], message: header + '\n' + lines.join('\n') + foot,
  btn_done: U.t('estate.dialog.btn_done'), btn_skip: U.t('estate.dialog.btn_not_applicable') }, pairedItem: { item: i } };
});
'@
    $build = [ordered]@{
        parameters = [ordered]@{ jsCode = $buildJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(220, 0)
        id = (New-Id); name = 'Build reminder'
    }

    # Eine Karte je Empfaenger (leere chat_id = Chat des Inhabers); est:-Buttons fuer die oberste Aufgabe (Trauer-UX "eine naechste
    # Aufgabe"). callback_data est:done:<id>/est:skip:<id> -> core.callback_handlers 'est' ->
    # estate.fn_handle_case_task_callback (jedes erwachsene Mitglied). Text escapt der Helper.
    $send = New-TelegramInlineKeyboardSendNode 'Send reminder' -Message 'remind_case_tasks' @(440, 0) `
        "={{ `$json.message }}" -ChatIdExpr "={{ `$json.chat_id || '__OWNER_CHAT_ID__' }}" -OnError 'continueRegularOutput' `
        -Rows @( @( @{ Text = "={{ `$json.btn_done }}"; Data = "=est:done:{{ `$json.top_id }}" } ),
                 @( @{ Text = "={{ `$json.btn_skip }}"; Data = "=est:skip:{{ `$json.top_id }}" } ) )   # untereinander: zwei lange Knopf-Texte nebeneinander kuerzt Telegram

    # Erst gesendet, dann erledigt. Ruhezeit 2 Tage 12 Stunden: am dritten Tag kommt dieselbe Aufgabe wieder, auch wenn der Lauf
    # etwas frueher startet als beim ersten Mal.
    $sent = Build-If 'Sent?' @(660, 0) '={{ !$json.error }}' 'true' 'equals' 'boolean'
    $ids = [ordered]@{ ids = "`$('Build reminder').item.json.ids" }
    $commit = Build-Pg 'Commit latch' @(880, -120) `
        "=SELECT count(core.fn_notify_commit('estate', 'case_task:' || x, INTERVAL '2 days 12 hours')) AS n FROM jsonb_array_elements_text((`$1::jsonb)->'ids') x;" $ids -Cred $credMain -ContinueOnError
    $reset = Build-Pg 'Reset latch' @(880, 120) `
        "=SELECT count(core.fn_notify_resolve('estate', 'case_task:' || x)) AS n FROM jsonb_array_elements_text((`$1::jsonb)->'ids') x;" $ids -Cred $credMain -ContinueOnError
    # In beide Gedaechtnisse (Nachlass-Berater + Router), damit eine freie Antwort die Erinnerung kennt. Nur die Kopfzeile mit der
    # Zahl: Aufgaben-Titel und Namen sind gespeicherter Text und bleiben draussen; der Berater liest die offenen Aufgaben selbst.
    $note = Build-Pg 'Note turn' @(1100, -120) `
        ("=SELECT agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', 'agent.estate_advisor', 'msg', (`$1::jsonb)->'msg')) AS a, " +
         "agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', 'orchestrator', 'via', 'agent.estate_advisor', 'msg', (`$1::jsonb)->'msg')) AS b;") `
        ([ordered]@{ chat_id = "(`$('Build reminder').item.json.chat_id || '__OWNER_CHAT_ID__')"; msg = "`$('Build reminder').item.json.msg" }) `
        -Cred $credMain -ContinueOnError
    $failed = Build-Err 'Send failed' @(1100, 120) 'The case deadline reminder could not be sent. Its tasks are released and come again on the next run.'

    $stickyOverview = Build-Sticky 'Überblick' @(-1140, -320) `
        'agent.estate.cron_remind_case_tasks — täglicher Fristen-Reminder (always-on)' `
        'Schedule (schedule.remind_case_tasks, Default 10:00) -> Cron enabled? (fn_package_active(estate) AND cron_enable.remind_case_tasks; Default true always-on, KEIN Chat-Toggle) -> Claim due tasks (estate.fn_case_tasks_claim: offene fällige/überfällige Tasks offener Fälle, 3-Tage-Vorlauf, je Empfänger eine Nachricht) -> Split recipients -> Load texts (Sprache des Empfängers) -> Build reminder (dringlichste zuerst; Vorlagen-Aufgaben mit Katalog-Titel estate.task.<key>.title, manuelle und fan_out-Aufgaben ohne Sonderfall-Zeile mit gespeichertem Titel; Datum per Intl) -> Send reminder (est:-Buttons für die OBERSTE Aufgabe: est:done/est:skip -> core.callback_handlers est -> estate.fn_handle_case_task_callback) -> Sent?. Ohne fällige Tasks endet der Lauf still. Empfänger (estate.fn_case_recipient): der Inhaber; ist er selbst betroffen, der Ansprechpartner des Falls, sonst der nächste verknüpfte Erwachsene; niemand übrig -> Chat des Inhabers. Nie Kinder, nie mehrere zugleich.' 340 720

    $stickyLatch = Build-Sticky 'Merker nach dem Senden' @(640, -480) `
        'Erst gesendet, dann erledigt' `
        'Der Claim reserviert jede Aufgabe nur für 30 Minuten. Commit latch schreibt nach dem Senden 2 Tage 12 Stunden Ruhe fest (Erinnerung am 5., wieder am 8.). Scheitert das Senden, gibt Reset latch die Aufgaben frei und Send failed beendet den Lauf als Fehler (Alarm an den Owner); stirbt der Lauf dazwischen, läuft die Reservierung aus. In beiden Fällen kommt die Frist am nächsten Tag. Note turn trägt danach die Kopfzeile mit der Zahl in das Gedächtnis von Nachlass-Berater und Router ein (nur Katalog-Struktur).' 300 460

    $nodes = @($trig, $gate, $ifEnabled, $off, $claim, $split, $texts, $build, $send, $sent, $commit, $reset, $note, $failed, $stickyOverview, $stickyLatch)
    # clone-lint: ok nur die Verdrahtung nach dem Vorbild der anderen Erinnerungs-Crons, keine Logik
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E 'Claim due tasks' ), @( E 'Disabled' ) ) }
        'Claim due tasks'             = @{ main = @( ,@( E 'Split recipients' ) ) }
        'Split recipients'            = @{ main = @( ,@( E 'Load texts' ) ) }
        'Load texts'                  = @{ main = @( ,@( E 'Build reminder' ) ) }
        'Build reminder'              = @{ main = @( ,@( E 'Send reminder' ) ) }
        'Send reminder'               = @{ main = @( ,@( E 'Sent?' ) ) }
        'Sent?'                       = @{ main = @( @( E 'Commit latch' ), @( E 'Reset latch' ) ) }
        'Commit latch'                = @{ main = @( ,@( E 'Note turn' ) ) }
        'Reset latch'                 = @{ main = @( ,@( E 'Send failed' ) ) }
    }
    return Build-Workflow 'agent.estate.cron_remind_case_tasks' $nodes $conns
}
