#Requires -Version 7.6
# Definition agent.finance.cron_remind_loan_end -> Build-CronRemindLoanEnd. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM. Wer erinnert wird, die Zahlen und das Merken entscheidet allein finance.fn_loan_end_claim
# (Rechnung fn_loan_runoff), den Wortlaut finance.fn_loan_runoff_message; der Workflow sendet nur: als Bild-Karte (Vorlage
# progress) mit einer Zeile darunter, sonst als Text. Nur der Owner bekommt die Nachricht; der Berater-Knopf ist je Kredit ein
# Ausdruck, der Abschalt-Knopf statisch (cron_toggle_lint liest ihn am Text-Send).
function Build-CronRemindLoanEnd {
    # Host-Verbindung fuer Build message, Load picture texts und Note turn merken (Sprach-/Texttabellen in core und agent.fn_note_proactive_turn
    # sieht die Paket-Rolle nicht); der Claim schreibt Merker -> finance_rw.
    $credMain = $CRED_POSTGRES
    $CRED_POSTGRES = $CRED_FINANCE_RW

    $trig = Build-ScheduleTrigger @(-900, 0) -ScheduleKey 'remind_loan_end'

    $gate = Build-Pg 'Cron enabled?' @(-720, 0) `
        "SELECT core.fn_package_active('finance') AND COALESCE(core.fn_config_get('finance','cron_enable','remind_loan_end') = 'true', false) AS enabled"
    $gateIf = Build-If 'Cron on?' @(-540, 0) "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $gateOff = Build-NoOp 'Disabled' @(-540, 200)

    $claim = Build-Pg 'Claim due' @(-360, 0) `
        "WITH c AS MATERIALIZED (SELECT finance.fn_loan_end_claim() AS r) SELECT c.r::text AS r FROM c;"

    # Bild-Einstellungen getrennt: fehlt ein Wert, scheitert nur dieser Knoten (-ContinueOnError) und die Nachricht kommt als Text.
    $cfg = Build-Pg 'Read cards config' @(-180, 200) `
        ("=SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, " +
         "core.fn_config_require('core', 'cards', 'paint_budget_ms') AS budget_ms;") ([ordered]@{}) -ContinueOnError

    $splitJs = @'
let list = [];
try { list = JSON.parse($('Claim due').first().json.r || '[]'); } catch (e) { list = []; }
return (Array.isArray(list) ? list : []).map(m => ({ json: m }));
'@
    $split = [ordered]@{
        parameters = [ordered]@{ jsCode = $splitJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-180, 0)
        id = (New-Id); name = 'Split messages'
    }

    # Wortlaut, Knopf-Texte und Gedaechtnis-Struktur baut finance.fn_loan_runoff_message (eine Adresse, auch fuer „Als Text
    # zeigen“ der Bildkarte); Sprache = die des Owners (chat_id aus dem Claim, core.fn_ui_texts_for).
    $build = Build-Pg 'Build message' @(100, 0) `
        ("=WITH m AS MATERIALIZED (SELECT finance.fn_loan_runoff_message(jsonb_build_object('loan_id', (`$1::jsonb)->'loan_id', " +
         "'lang', core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id'))->>'lang')) AS r) " +
         "SELECT (`$1::jsonb)->>'chat_id' AS chat_id, (`$1::jsonb)->'loan_id' AS loan_id, m.r->>'text' AS message, " +
         "m.r->>'ask_label' AS btn_ask, m.r->>'ask_data' AS ask_data, m.r->>'off_label' AS btn_off, m.r->'note_msg' AS note_msg " +
         "FROM m WHERE (m.r->>'ok')::boolean;") `
        ([ordered]@{ chat_id = "String(`$json.chat_id)"; loan_id = '$json.loan_id' }) -Cred $credMain

    # Bild-Texte einmal je Lauf in der Owner-Sprache (alle Kredite gehen an den Owner): ein Fehler hier ist EIN Item ohne ui
    # -> alle als Text, nie eine verschobene Zuordnung zwischen Krediten.
    $picKeys = Get-UiKeysSql (@('finance.dialog.loan_end_lender', 'core.list.stamp', 'core.list.show_text',
        'finance.dialog.loan_end_pic_title', 'finance.dialog.loan_end_pic_more', 'finance.dialog.loan_end_pic_rates', 'finance.dialog.loan_end_pic_rate_one',
        'finance.dialog.loan_end_pic_rates_short', 'finance.dialog.loan_end_pic_rate_one_short', 'finance.dialog.loan_end_pic_final',
        'finance.dialog.loan_end_pic_covered', 'finance.dialog.loan_end_pic_missing', 'finance.dialog.loan_end_pic_flag_missing',
        'finance.dialog.loan_end_cap_full', 'finance.dialog.loan_end_cap_final', 'finance.dialog.loan_end_cap_final_covered',
        'finance.dialog.loan_end_cap_final_missing') + $script:UiRenderKeys)
    $picTexts = Build-Pg 'Load picture texts' @(0, 200) `
        "=SELECT core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'keys', to_jsonb($picKeys))) AS ui;" `
        ([ordered]@{ chat_id = "(() => { try { return String((JSON.parse(`$('Claim due').first().json.r || '[]')[0] || {}).chat_id || ''); } catch (e) { return ''; } })()" }) `
        -Cred $credMain -ContinueOnError
    $picTexts['executeOnce'] = $true

    # Bild-Karte (packages/core/build/cards/progress.mjs) aus denselben Zahlen wie der Text; Monatsnamen der Felder nur, wenn die
    # DB je Feld ein Datum liefert (field_dates). Marke nur bei fehlendem Geld; ohne Kurs (free_eur null) weder Zusatz noch Marke.
    # Je Kredit (runOnceForEachItem): Eingang = Item von Build message, runoff per Paarung aus Split messages.
    $picJs = (Get-UiRenderLibJs) + @'
const ui = ($('Load picture texts').first().json || {}).ui;
const r = ($('Split messages').item.json || {}).runoff;
if (!ui || !r) return { json: { pic: null } };
{
  const U = uiRender(ui);
  // Kurzer Monatsname ohne Jahr und Schlusspunkt (de „Sept“) nur fuer die Feld-Beschriftung, das Jahr steht im Kopf. Bewusst hier und
  // nicht als Stil in uiRender: dieselbe Bibliothek steckt in der Auslieferung der Mini-App (nur mit App-Fenster aenderbar).
  const abbr = (d) => { try { return new Date(Date.UTC(+String(d).slice(0, 4), +String(d).slice(5, 7) - 1, 1)).toLocaleDateString(ui.locale || 'en-GB', { timeZone: 'UTC', month: 'short' }).replace(/\.$/, ''); } catch (e) { return ''; } };
  const final = r.end_kind === 'final';
  // Kreditkonto immer mit seinem Zeichen (finance.fn_account_label ueber fn_loan_runoff.account_label)
  const name = r.account_label || r.name;
  const money = (v) => ({ kind: 'money', value: v, currency: r.currency });
  const date = { kind: 'date', value: r.last_due };
  const lender = r.lender ? { kind: 'tpl', value: 'finance.dialog.loan_end_lender', params: { lender: r.lender } } : '';
  const L = (k, params) => U.val({ kind: 'tpl', value: 'finance.dialog.' + k, params: params || {} });
  const n = Number(r.remaining), fields = Number(r.fields), filled = Number(r.filled);
  const hasFields = r.fields !== null && r.fields !== undefined && fields > 0;
  const dates = hasFields && Array.isArray(r.field_dates) && r.field_dates.length === fields ? r.field_dates : null;
  const freeKnown = r.free_eur !== null && r.free_eur !== undefined;
  const missing = Number(r.final_missing_eur) || 0;
  const eurMissing = { kind: 'money', value: missing, currency: 'EUR' };
  const month = { kind: 'month', value: r.free_from, style: 'long' };
  const pic = {
    title: L('loan_end_pic_title', { name, lender }),
    headline: U.val(money(r.monthly_freed)),
    headline_note: L('loan_end_pic_more', { month }),
    cells: hasFields ? fields : 0, filled: hasFields ? filled : 0,
    cell_labels: dates ? dates.map(abbr) : null,
    bar_note: final ? (n === 1 ? L('loan_end_pic_rate_one_short') : L('loan_end_pic_rates_short', { count: n }))
      : (n === 1 ? L('loan_end_pic_rate_one', { date }) : L('loan_end_pic_rates', { count: n, date })),
    rows: final ? [{ symbol: '💶', name: L('loan_end_pic_final', { date }), value: U.val(money(r.last_amount)),
      detail: freeKnown ? (missing > 0 ? L('loan_end_pic_missing', { missing: eurMissing }) : L('loan_end_pic_covered')) : '',
      flag: freeKnown && missing > 0 ? { text: L('loan_end_pic_flag_missing'), tone: 'alert' } : null }] : [],
    stamp: U.val({ kind: 'tpl', value: 'core.list.stamp', params: { date: { kind: 'date', value: $now.toFormat('yyyy-MM-dd') } } }),
  };
  const capKey = !final ? 'loan_end_cap_full' : (!freeKnown ? 'loan_end_cap_final' : (missing > 0 ? 'loan_end_cap_final_missing' : 'loan_end_cap_final_covered'));
  const caption = L(capKey, { name, month, date, amount: money(final ? r.last_amount : r.monthly_freed), missing: eurMissing });
  return { json: { pic, caption, lang: ui.lang || 'en', btn_text: U.t('core.list.show_text') } };
}
'@
    $pic = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForEachItem'; jsCode = $picJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                       position = @(500, 0); id = (New-Id); name = 'Build picture' }

    # Malen vor dem Senden; jeder Fehlschlag (Dienst fehlt, Zeitlimit, missing_glyph, Einstellung fehlt) -> png null -> Text.
    # Budget wie list_picture.js: das erste Bild darf das ganze cards.paint_budget_ms nutzen (Kaltstart), jedes weitere 8,5 s.
    $sequenceJs = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages/core/build/cards/picture_sequence.js'), [System.Text.UTF8Encoding]::new($false))
    $paintJs = $sequenceJs + @'
const R = $('Read cards config').first().json;
const ready = !R.error && !!R.theme && Number(R.budget_ms) > 0;
const helpers = this.helpers;
const start = Date.now();
const out = [];
const items = $input.all();
for (let i = 0; i < items.length; i++) {
  const j = items[i].json;
  let png = null;
  const left = Number(R.budget_ms) - (Date.now() - start);
  if (ready && j.pic && left > 0) {
    try {
      const res = await helpers.httpRequest({ method: 'POST', url: 'http://127.0.0.1:8085/render', timeout: Math.max(1, Math.round(i === 0 ? left : Math.min(left, 8500))),
        headers: { 'content-type': 'application/json' }, json: false, encoding: 'arraybuffer', returnFullResponse: true, ignoreHttpStatusErrors: true,
        body: JSON.stringify({ template: 'progress', theme: R.theme === 'dark' ? 'dark' : 'light', lang: j.lang, data: j.pic }) });
      if (res.statusCode === 200) png = Buffer.from(res.body).toString('base64');
    } catch (e) { png = null; }
  }
  // je Kredit ein Bild: keine Marke „Bild i von n“ (sonst Text)
  if (png && checkPictureSequence([{ template: 'progress', data: j.pic }], [j.caption || ''])) png = null;
  out.push({ json: { png, caption: j.caption || '', btn_text: j.btn_text || '' }, pairedItem: { item: i } });
}
return out;
'@
    $paint = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $paintJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(700, 0); id = (New-Id); name = 'Paint picture' }
    $ifPic = Build-If 'Picture?' @(900, 0) '={{ !!$json.png }}' 'true' 'equals' 'boolean'
    # Knoepfe wie die Text-Fassung, dazu „Als Text zeigen“ (loan:text:<loan_id> -> finance.fn_handle_loan_text_cb, derselbe Wortlaut frisch).
    $M = "`$('Build message').item.json"
    $photo = New-TelegramPhotoSendChain -Message 'remind_loan_end' @(1100, -100) -ItemJs "`$('Paint picture').item.json" -OnSent 'Note turn' -OnFailed 'Send owner' -ChatIdJs "String($M.chat_id)" -PhotoJs '$json.png' -CaptionJs '$json.caption' `
        -ButtonsJs "[[{ text: $M.btn_ask, data: $M.ask_data }], [{ text: `$json.btn_text, data: 'loan:text:' + String($M.loan_id) }], [{ text: $M.btn_off, data: 'cron_off:remind_loan_end' }]]"

    # Text-Weg (kein Bild oder Foto nicht gesendet): Werte aus Build message, das Fehler-Item des Fotos traegt sie nicht.
    $send = New-TelegramInlineKeyboardSendNode 'Send owner' -Message 'remind_loan_end' @(1300, 150) "={{ $M.message }}" -Rows @(
        ,@( @{ Text = "={{ $M.btn_ask }}"; Data = "={{ $M.ask_data }}" } ),
        @( @{ Text = "={{ $M.btn_off }}"; Data = 'cron_off:remind_loan_end' } ))
    $send['onError'] = 'continueRegularOutput'

    # Nach dem Senden in beide Gedaechtnisse (Berater + Router), damit eine freie Antwort die Nachricht kennt.
    $note = Build-Pg 'Note turn' @(1520, 0) `
        ("=SELECT agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', 'agent.finance_advisor', 'msg', (`$1::jsonb)->'msg')) AS a, " +
         "agent.fn_note_proactive_turn(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'agent', 'orchestrator', 'via', 'agent.finance_advisor', 'msg', (`$1::jsonb)->'msg')) AS b;") `
        ([ordered]@{ chat_id = "String(`$('Build message').item.json.chat_id)"; msg = "`$('Build message').item.json.note_msg" }) `
        -Cred $credMain -ContinueOnError

    $stickyOverview = Build-Sticky 'Überblick' @(-920, -420) -Header 'Ablauf' `
        'Erinnerung: Kredit läuft aus (täglich, kein LLM)' `
        'Täglich 10:27 (schedule.remind_loan_end, im Erinnerungs-Fenster). Einmal je Kredit, wenn die letzte Rate (Volltilgung) oder die Schlussrate in den nächsten finance.loan_end_notice_months Monaten liegt: wie viele Raten noch offen sind, ab wann wie viel Geld im Monat frei wird. Nur an den Owner; Kinder-Kredite nie; eine Schlussrate nicht, wenn die Zinsbindung nicht vor dem Laufzeitende endet (kann eine Anschlussfinanzierung sein). Analog cron_remind_bank_end: Claim in der DB; den Wortlaut baut finance.fn_loan_runoff_message (dieselbe fn liefert den Text für „Als Text zeigen“). Read cards config -> Load picture texts (einmal) -> Split messages -> Build message (Owner-Sprache) -> Build picture (Bild-Daten, eine Zeile Unterschrift) -> Paint picture -> Picture? -> Send photo bzw. Send owner (Text) -> Note turn.' 340 620

    $stickyPicture = Build-Sticky 'Bild-Karte' @(560, -420) `
        'Bild statt Text, Text als Ersatz' `
        'Paint picture malt die Vorlage progress (packages/core/build/cards/progress.mjs) über den Bild-Maler 127.0.0.1:8085: Kopf mit dem frei werdenden Betrag, Feld-Reihe (nur wenn die DB fields liefert, Monatsnamen nur mit field_dates), darunter bei einer größeren letzten Rate eine Zeile mit Betrag, ob das Geld reicht, und der Marke „fehlt Geld“ nur bei fehlendem Geld. Send photo schickt das Bild geschützt über das Telegram-Relay des Gateways (New-TelegramSendPhotoNode) mit genau einer Zeile darunter (finance.dialog.loan_end_cap_*) und drei Knöpfen: Berater-Knopf und Abschalten wie im Text, dazwischen „Als Text zeigen“ (loan:text:<loan_id> -> Registry-Handler finance.fn_handle_loan_text_cb -> derselbe Wortlaut aus fn_loan_runoff_message, frisch gerechnet). Kein Bild (Maler fehlt, Zeitlimit, Einstellung cards.* fehlt), Foto nicht gesendet (das Relay meldet nicht ok:true, auch nach einem zweiten Versuch 1,5 s später; bei sicherem Nein, 4xx, ohne) -> Send owner mit dem Text. Kam das Foto trotz Fehlermeldung an, steht die Nachricht doppelt da.' 340 560

    $stickyClaim = Build-Sticky 'Merker vor dem Senden' @(-420, -420) `
        'finance.fn_loan_end_claim entscheidet und merkt' `
        'Abgeschaltet (/reminders oder Knopf) oder Owner ohne Telegram-Kopplung: nichts, kein Merker, kein Budget. Sonst je Kredit: schon gemeldet? -> Tagesbudget (Slot loan_end, einmal je Lauf) -> Merker finance:loan_end/<loan_id>. Der Merker steht VOR dem Senden: Ein Telegram-Fehler verliert diese eine Nachricht (lieber einmal zu wenig als täglich doppelt), Send onError=continue, damit weitere Kredite trotzdem rausgehen. Ein später verschobenes Ende meldet derselbe Kredit nicht noch einmal.' 340 560

    $stickyButton = Build-Sticky 'Knopf' @(200, -420) `
        'Wohin mit dem Geld? / Letzte Rate planen' `
        'Knopf-Text: Wohin mit dem Geld? bei Volltilgung und wenn das Geld fuer die groessere letzte Rate reicht, sonst Letzte Rate planen (Auswahl in finance.fn_loan_runoff_message). plan:ask:finance:loan_end:<loan_id> -> core.fn_handle_plan_cb (Verb ask): prüft Schreibrecht, Mindestdaten und offene Karte, holt die Zahlen frisch über core.advisors.ask_data_fn (finance.fn_advisor_ask_data; läuft der Kredit nicht mehr aus: nur ein Hinweis, Tageslimit bleibt), dann Doppeltipp-Sperre und Tageslimit, und startet den Finanzberater mit festem Auftrag. Danach trägt Note turn die Nachricht (nur Katalog-Struktur) in Berater- und Router-Gedächtnis ein, damit eine freie Antwort verstanden wird; läuft unter der Host-Verbindung.' 340 560

    $nodes = @($trig, $gate, $gateIf, $gateOff, $claim, $cfg, $split, $build, $picTexts, $pic, $paint, $ifPic) + $photo.Nodes + @($send, $note,
        $stickyOverview, $stickyClaim, $stickyButton, $stickyPicture)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E 'Claim due' ), @( E 'Disabled' ) ) }
        'Claim due'                   = @{ main = @( ,@( E 'Read cards config' ) ) }
        'Read cards config'           = @{ main = @( ,@( E 'Load picture texts' ) ) }
        'Load picture texts'          = @{ main = @( ,@( E 'Split messages' ) ) }
        'Split messages'              = @{ main = @( ,@( E 'Build message' ) ) }
        'Build message'               = @{ main = @( ,@( E 'Build picture' ) ) }
        'Build picture'               = @{ main = @( ,@( E 'Paint picture' ) ) }
        'Paint picture'               = @{ main = @( ,@( E 'Picture?' ) ) }
        'Picture?'                    = @{ main = @( @( E 'Send photo' ), @( E 'Send owner' ) ) }
        'Send owner'                  = @{ main = @( ,@( E 'Note turn' ) ) }
    }
    foreach ($k in $photo.Connections.Keys) { $conns[$k] = $photo.Connections[$k] }
    return (Build-Workflow 'agent.finance.cron_remind_loan_end' $nodes $conns)
}
