#Requires -Version 5.1
# Definition agent.finance.cron_remind_loan_end -> Build-CronRemindLoanEnd. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM. Wer erinnert wird, die Zahlen und das Merken entscheidet allein finance.fn_loan_end_claim
# (Rechnung fn_loan_runoff); der Workflow setzt nur Texte zusammen und sendet. Ein Send-Knoten: nur der Owner bekommt
# die Nachricht; der Berater-Knopf ist je Kredit ein Ausdruck, der Abschalt-Knopf statisch (cron_toggle_lint).
function Build-CronRemindLoanEnd {
    # Host-Verbindung fuer Note turn merken (agent.fn_note_proactive_turn liegt in agent, Paket-Rollen sehen das Schema
    # nicht); der Claim schreibt Merker -> finance_rw.
    $credMain = $CRED_POSTGRES
    $CRED_POSTGRES = $CRED_FINANCE_RW

    $trig = Build-ScheduleTrigger @(-900, 0) -ScheduleKey 'remind_loan_end'

    $gate = Build-Pg 'Cron enabled?' @(-720, 0) `
        "SELECT core.fn_package_active('finance') AND COALESCE(core.fn_config_get('finance','cron_enable','remind_loan_end') = 'true', false) AS enabled"
    $gateIf = Build-If 'Cron on?' @(-540, 0) "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $gateOff = Build-NoOp 'Disabled' @(-540, 200)

    $claim = Build-Pg 'Claim due' @(-360, 0) `
        "WITH c AS MATERIALIZED (SELECT finance.fn_loan_end_claim() AS r) SELECT c.r::text AS r FROM c;"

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

    $keys = Get-UiKeysSql (@('finance.dialog.loan_end_title_full', 'finance.dialog.loan_end_title_final', 'finance.dialog.loan_end_final_covered', 'finance.dialog.loan_end_final_missing',
        'finance.dialog.loan_end_final_none', 'finance.dialog.loan_end_lender',
        'finance.dialog.loan_end_rates', 'finance.dialog.loan_end_rate_one', 'finance.dialog.loan_end_last_amount',
        'finance.dialog.loan_end_free', 'finance.dialog.loan_end_free_after', 'finance.dialog.loan_end_btn_full',
        'core.advisor.btn_todo', 'core.reminders.btn_off') + $script:UiRenderKeys)
    # chat_id = Owner (aus dem Claim) -> Owner-Sprache. Der Eintrag reist in der Zeile mit (keine Item-Paarung noetig).
    $texts = Build-Pg 'Load texts' @(0, 0) `
        ("=SELECT core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'keys', to_jsonb($keys))) AS ui, " +
         "(`$1::jsonb)->'msg' AS msg;") `
        ([ordered]@{ chat_id = "String(`$json.chat_id)"; msg = '$json' })

    $buildJs = (Get-UiRenderLibJs) + @'
// Erste Zeile = ganzer Satz (worum es geht), die Kaestchen nur als Zusatz darunter, wenn die DB eine Reihe liefert.
return $input.all().map(({ json: row }) => {
  const U = uiRender(row.ui || {});
  const msg = row.msg || {};
  const r = msg.runoff || {};
  const final = r.end_kind === 'final';
  const money = (v) => ({ kind: 'money', value: v, currency: r.currency });
  const date = { kind: 'date', value: r.last_due };
  const lender = r.lender ? { kind: 'tpl', value: 'finance.dialog.loan_end_lender', params: { lender: r.lender } } : '';
  const tpls = [];
  if (final) {
    tpls.push({ kind: 'tpl', value: 'finance.dialog.loan_end_title_final', params: { name: r.name, lender, date, amount: money(r.last_amount) } });
    // Ob Geld fuer die grosse Zahlung bereitliegt (DB: fn_loan_runoff free_eur/final_missing_eur); ohne Kurs entfaellt die Zeile
    if (r.free_eur !== null && r.free_eur !== undefined) {
      const eur = (v) => ({ kind: 'money', value: v, currency: 'EUR' });
      const free = Number(r.free_eur), missing = Number(r.final_missing_eur);
      const key = missing <= 0 ? 'finance.dialog.loan_end_final_covered' : (free > 0 ? 'finance.dialog.loan_end_final_missing' : 'finance.dialog.loan_end_final_none');
      tpls.push({ kind: 'tpl', value: key, params: { free: eur(free), missing: eur(missing) } });
    }
    tpls.push({ kind: 'tpl', value: 'finance.dialog.loan_end_free_after', params: { amount: money(r.monthly_freed) } });
  } else {
    const n = Number(r.remaining);
    const last = r.last_differs === true ? { kind: 'tpl', value: 'finance.dialog.loan_end_last_amount', params: { amount: money(r.last_amount) } } : '';
    tpls.push({ kind: 'tpl', value: 'finance.dialog.loan_end_title_full', params: { name: r.name, lender } });
    tpls.push({ kind: 'tpl', value: n === 1 ? 'finance.dialog.loan_end_rate_one' : 'finance.dialog.loan_end_rates', params: { count: n, date, last } });
    tpls.push({ kind: 'tpl', value: 'finance.dialog.loan_end_free', params: { month: { kind: 'month', value: r.free_from, style: 'long' }, amount: money(r.monthly_freed) } });
  }
  const lines = tpls.map((x) => U.val(x));
  const fields = Number(r.fields), filled = Number(r.filled);
  if (!final && r.fields !== null && r.fields !== undefined && fields > 0) {
    lines.splice(2, 0, '🟩'.repeat(Math.max(0, filled)) + '⬜'.repeat(Math.max(0, fields - filled)));
  }
  // Gedaechtnis: nur Katalog-Struktur; ein String-Wert ueber 80 Zeichen oder mit '://' liesse fn_note_proactive_turn den Eintrag verwerfen
  const okStr = (v) => typeof v !== 'string' || (v.length <= 80 && !v.includes('://'));
  const note_msg = tpls.map((x) => (okStr(x.params.name) && okStr(r.lender)) ? x
    : Object.assign({}, x, { params: Object.assign({}, x.params, { name: '', lender: '' }) }));
  return { json: { chat_id: msg.chat_id, loan_id: msg.loan_id,
    message: lines.join('\n'),
    // Reicht das Geld fuer die groessere letzte Rate, ist nichts zu tun: dann wie bei der Volltilgung der Knopf fuer das frei werdende Geld
    btn_ask: U.t(final && !(r.free_eur !== null && r.free_eur !== undefined && Number(r.final_missing_eur) <= 0) ? 'core.advisor.btn_todo' : 'finance.dialog.loan_end_btn_full'),
    btn_off: U.t('core.reminders.btn_off'), note_msg } };
});
'@
    $build = [ordered]@{
        parameters = [ordered]@{ jsCode = $buildJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(200, 0)
        id = (New-Id); name = 'Build message'
    }

    $send = New-TelegramInlineKeyboardSendNode 'Send owner' @(420, 0) '={{ $json.message }}' -Rows @(
        ,@( @{ Text = '={{ $json.btn_ask }}'; Data = "={{ 'plan:ask:finance:loan_end:' + String(`$json.loan_id) }}" } ),
        @( @{ Text = '={{ $json.btn_off }}'; Data = 'cron_off:remind_loan_end' } ))
    $send['onError'] = 'continueRegularOutput'

    # Nach dem Senden in beide Gedaechtnisse (Berater + Router), damit eine freie Antwort die Nachricht kennt.
    $note = Build-Pg 'Note turn' @(640, 0) `
        ("=SELECT agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', 'agent.finance_advisor', 'msg', (`$1::jsonb)->'msg')) AS a, " +
         "agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', 'orchestrator', 'via', 'agent.finance_advisor', 'msg', (`$1::jsonb)->'msg')) AS b;") `
        ([ordered]@{ chat_id = "String(`$('Build message').item.json.chat_id)"; msg = "`$('Build message').item.json.note_msg" }) `
        -Cred $credMain -ContinueOnError

    $stickyOverview = Build-Sticky 'Überblick' @(-920, -420) -Header 'Ablauf' `
        'Erinnerung: Kredit läuft aus (täglich, kein LLM)' `
        'Täglich 10:27 (schedule.remind_loan_end, im Erinnerungs-Fenster). Einmal je Kredit, wenn die letzte Rate (Volltilgung) oder die Schlussrate in den nächsten finance.loan_end_notice_months Monaten liegt: wie viele Raten noch offen sind, ab wann wie viel Geld im Monat frei wird. Nur an den Owner; Kinder-Kredite nie; eine Schlussrate nicht, wenn die Zinsbindung nicht vor dem Laufzeitende endet (kann eine Anschlussfinanzierung sein). Analog cron_remind_bank_end: Claim in der DB, Workflow rendert. Split messages -> Load texts (Owner-Sprache) -> Build message -> Send owner -> Note turn.' 340 620

    $stickyClaim = Build-Sticky 'Merker vor dem Senden' @(-420, -420) `
        'finance.fn_loan_end_claim entscheidet und merkt' `
        'Abgeschaltet (/reminders oder Knopf) oder Owner ohne Telegram-Kopplung: nichts, kein Merker, kein Budget. Sonst je Kredit: schon gemeldet? -> Tagesbudget (Slot loan_end, einmal je Lauf) -> Merker finance:loan_end/<loan_id>. Der Merker steht VOR dem Senden: Ein Telegram-Fehler verliert diese eine Nachricht (lieber einmal zu wenig als täglich doppelt), Send onError=continue, damit weitere Kredite trotzdem rausgehen. Ein später verschobenes Ende meldet derselbe Kredit nicht noch einmal.' 340 560

    $stickyButton = Build-Sticky 'Knopf' @(200, -420) `
        'Wohin mit dem Geld? / Was ist jetzt zu tun?' `
        'Knopf-Text: Wohin mit dem Geld? bei Volltilgung und wenn das Geld fuer die groessere letzte Rate reicht, sonst Was ist jetzt zu tun?. plan:ask:finance:loan_end:<loan_id> -> core.fn_handle_plan_cb (Verb ask): prüft Schreibrecht, Mindestdaten und offene Karte, holt die Zahlen frisch über core.advisors.ask_data_fn (finance.fn_advisor_ask_data; läuft der Kredit nicht mehr aus: nur ein Hinweis, Tageslimit bleibt), dann Doppeltipp-Sperre und Tageslimit, und startet den Finanzberater mit festem Auftrag. Danach trägt Note turn die Nachricht (nur Katalog-Struktur) in Berater- und Router-Gedächtnis ein, damit eine freie Antwort verstanden wird; läuft unter der Host-Verbindung.' 340 560

    $nodes = @($trig, $gate, $gateIf, $gateOff, $claim, $split, $texts, $build, $send, $note,
        $stickyOverview, $stickyClaim, $stickyButton)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E 'Claim due' ), @( E 'Disabled' ) ) }
        'Claim due'                   = @{ main = @( ,@( E 'Split messages' ) ) }
        'Split messages'              = @{ main = @( ,@( E 'Load texts' ) ) }
        'Load texts'                  = @{ main = @( ,@( E 'Build message' ) ) }
        'Build message'               = @{ main = @( ,@( E 'Send owner' ) ) }
        'Send owner'                  = @{ main = @( ,@( E 'Note turn' ) ) }
    }
    return (Build-Workflow 'agent.finance.cron_remind_loan_end' $nodes $conns)
}
