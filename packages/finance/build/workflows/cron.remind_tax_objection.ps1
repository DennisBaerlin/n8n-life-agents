#Requires -Version 7.6
# Definition agent.finance.cron_remind_tax_objection -> Build-CronRemindTaxObjection. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM. Welcher Bescheid faellig ist, der Wortlaut (Katalog-Struktur) und das Merken kommen allein aus
# finance.fn_tax_objection_claim; der Workflow rendert, sendet und schreibt den Merker erst nach dem Senden fest.
function Build-CronRemindTaxObjection {
    # Host-Verbindung fuer Merker festschreiben und Note turn (kein Grant an Paket-Rollen); der Claim laeuft unter finance_rw.
    $credMain = $CRED_POSTGRES
    $CRED_POSTGRES = $CRED_FINANCE_RW

    $trig = Build-ScheduleTrigger @(-900, 0) -ScheduleKey 'remind_tax_objection'

    $gate = Build-Pg 'Cron enabled?' @(-720, 0) `
        "SELECT core.fn_package_active('finance') AND COALESCE(core.fn_config_get('finance','cron_enable','remind_tax_objection') = 'true', false) AS enabled"
    $gateIf = Build-If 'Cron on?' @(-540, 0) "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $gateOff = Build-NoOp 'Disabled' @(-540, 200)

    $claim = Build-Pg 'Claim due' @(-360, 0) `
        "WITH c AS MATERIALIZED (SELECT finance.fn_tax_objection_claim() AS r) SELECT c.r::text AS r FROM c;"

    $splitJs = @'
let list = [];
try { list = JSON.parse($input.first().json.r || '[]'); } catch (e) { list = []; }
return (Array.isArray(list) ? list : []).map(m => ({ json: m }));
'@
    $split = [ordered]@{
        parameters = [ordered]@{ jsCode = $splitJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-180, 0)
        id = (New-Id); name = 'Split messages'
    }

    $keys = Get-UiKeysSql (@('finance.dialog.tax_objection_title', 'finance.dialog.tax_objection_income_tax', 'finance.dialog.tax_objection_income_tax_person',
        'finance.dialog.tax_objection_prepayment', 'finance.dialog.tax_objection_prepayment_person', 'finance.dialog.tax_objection_footer',
        'core.reminders.btn_off') + $script:UiRenderKeys)
    # Die Nachricht reist in der Zeile mit, damit Build message nicht ueber Item-Paarung an sie kommen muss.
    $texts = Build-Pg 'Load texts' @(0, 0) `
        ("=SELECT core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'keys', to_jsonb($keys))) AS ui, (`$1::jsonb)->'msg' AS msg;") `
        ([ordered]@{ chat_id = "String(`$json.chat_id)"; msg = '$json' })

    $buildJs = (Get-UiRenderLibJs) + @'
return $input.all().map(({ json: row }, i) => {
  const U = uiRender(row.ui || {});
  const m = row.msg || {};
  const lines = (Array.isArray(m.msg) ? m.msg : []).map((x) => U.msg([x]));
  return { json: { chat_id: String(m.chat_id), ids: m.assessment_ids || [], msg: m.msg || [], btn_off: U.t('core.reminders.btn_off'),
    message: [lines[0], lines.slice(1, -1).join('\n'), lines[lines.length - 1]].join('\n\n') }, pairedItem: { item: i } };
});
'@
    $build = [ordered]@{
        parameters = [ordered]@{ jsCode = $buildJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(200, 0)
        id = (New-Id); name = 'Build message'
    }

    $send = New-TelegramInlineKeyboardSendNode 'Send owner' -Message 'remind_tax_objection' @(400, 0) '={{ $json.message }}' `
        @( @{ Text = '={{ $json.btn_off }}'; Data = 'cron_off:remind_tax_objection' } )
    $send['onError'] = 'continueRegularOutput'

    $sent = Build-If 'Sent?' @(600, 0) '={{ !$json.error }}' 'true' 'equals' 'boolean'
    $ids = [ordered]@{ ids = "`$('Build message').item.json.ids" }
    $commit = Build-Pg 'Commit latch' @(800, -120) `
        "=SELECT count(core.fn_notify_commit('finance:tax_objection', x)) AS n FROM jsonb_array_elements_text((`$1::jsonb)->'ids') x;" $ids -Cred $credMain -ContinueOnError
    $reset = Build-Pg 'Reset latch' @(800, 120) `
        "=SELECT count(core.fn_notify_resolve('finance:tax_objection', x)) AS n FROM jsonb_array_elements_text((`$1::jsonb)->'ids') x;" $ids -Cred $credMain -ContinueOnError

    # In beide Gedaechtnisse (Buchhalter + Router), damit eine freie Antwort die Nachricht kennt.
    $note = Build-Pg 'Note turn' @(1000, -120) `
        ("=SELECT agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', 'agent.finance', 'msg', (`$1::jsonb)->'msg')) AS a, " +
         "agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', 'orchestrator', 'via', 'agent.finance', 'msg', (`$1::jsonb)->'msg')) AS b;") `
        ([ordered]@{ chat_id = "`$('Build message').item.json.chat_id"; msg = "`$('Build message').item.json.msg" }) `
        -Cred $credMain -ContinueOnError

    $failed = Build-Err 'Send failed' @(1000, 120) 'The tax objection deadline reminder could not be sent. It is released and comes again on the next run.'

    $stickyOverview = Build-Sticky 'Überblick' @(-920, -420) -Header 'Ablauf' `
        'Erinnerung: Einspruchsfrist endet (täglich, kein LLM)' `
        'Täglich 10:18 (schedule.remind_tax_objection, im Erinnerungs-Fenster). Einmal je Steuer- oder Vorauszahlungsbescheid, finance.tax_objection_notice_days vor dem Ende der Einspruchsfrist, nur an den Owner. finance.fn_tax_objection_claim entscheidet: nur der jüngste Bescheid, nie am Tag des Einlesens, ein ausgefallener Lauf wird bis zum letzten Tag der Frist nachgeholt. Bescheide mit derselben Frist stehen in einer Nachricht. Keine Steuerberatung: Die Nachricht nennt nur den Tag und den Bescheid. Split messages -> Load texts (Owner-Sprache) -> Build message -> Send owner -> Sent?' 340 560

    $stickyLatch = Build-Sticky 'Merker nach dem Senden' @(380, -480) `
        'Erst gesendet, dann erledigt' `
        'Der Claim merkt den Bescheid nur für 30 Minuten. Commit latch schreibt den Merker nach dem Senden fest; scheitert das Senden, setzt Reset latch ihn zurück und Send failed beendet den Lauf als Fehler (Alarm an den Owner); stirbt der Lauf dazwischen, läuft er aus. In beiden Fällen kommt die Nachricht am nächsten Tag. Anders als bei der Kredit-Erinnerung (Merker vor dem Senden), weil eine verpasste gesetzliche Frist nicht nachzuholen ist; im seltensten Fall kommt die Nachricht doppelt. Note turn trägt sie danach in das Gedächtnis von Buchhalter und Router ein (nur Katalog-Struktur).' 340 520

    $nodes = @($trig, $gate, $gateIf, $gateOff, $claim, $split, $texts, $build, $send, $sent, $commit, $reset, $note, $failed, $stickyOverview, $stickyLatch)
    # clone-lint: ok nur die Verdrahtung nach dem Vorbild der anderen Erinnerungs-Crons, keine Logik
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E 'Claim due' ), @( E 'Disabled' ) ) }
        'Claim due'                   = @{ main = @( ,@( E 'Split messages' ) ) }
        'Split messages'              = @{ main = @( ,@( E 'Load texts' ) ) }
        'Load texts'                  = @{ main = @( ,@( E 'Build message' ) ) }
        'Build message'               = @{ main = @( ,@( E 'Send owner' ) ) }
        'Send owner'                  = @{ main = @( ,@( E 'Sent?' ) ) }
        'Sent?'                       = @{ main = @( @( E 'Commit latch' ), @( E 'Reset latch' ) ) }
        # clone-lint: ok Alarm nach gescheitertem Senden, Verdrahtung wie im Nachlass-Cron, keine Logik
        'Commit latch'                = @{ main = @( ,@( E 'Note turn' ) ) }
        'Reset latch'                 = @{ main = @( ,@( E 'Send failed' ) ) }
    }
    return (Build-Workflow 'agent.finance.cron_remind_tax_objection' $nodes $conns)
}
