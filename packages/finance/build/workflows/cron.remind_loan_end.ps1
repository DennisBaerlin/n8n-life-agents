#Requires -Version 5.1
# Definition agent.finance.cron_remind_loan_end -> Build-CronRemindLoanEnd. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM. Wer erinnert wird, die Zahlen und das Merken entscheidet allein finance.fn_loan_end_claim
# (Rechnung fn_loan_runoff), den Wortlaut finance.fn_loan_runoff_message; der Workflow sendet nur. Ein Send-Knoten: nur
# der Owner bekommt die Nachricht; der Berater-Knopf ist je Kredit ein Ausdruck, der Abschalt-Knopf statisch (cron_toggle_lint).
function Build-CronRemindLoanEnd {
    # Host-Verbindung fuer Build message und Note turn merken (Sprach-/Texttabellen in core und agent.fn_note_proactive_turn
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

    # Wortlaut, Knopf-Texte und Gedaechtnis-Struktur baut finance.fn_loan_runoff_message (eine Adresse, auch fuer „Als Text
    # zeigen“ der Bildkarte); Sprache = die des Owners (chat_id aus dem Claim, core.fn_ui_texts_for).
    $build = Build-Pg 'Build message' @(100, 0) `
        ("=WITH m AS MATERIALIZED (SELECT finance.fn_loan_runoff_message(jsonb_build_object('loan_id', (`$1::jsonb)->'loan_id', " +
         "'lang', core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id'))->>'lang')) AS r) " +
         "SELECT (`$1::jsonb)->>'chat_id' AS chat_id, (`$1::jsonb)->'loan_id' AS loan_id, m.r->>'text' AS message, " +
         "m.r->>'ask_label' AS btn_ask, m.r->>'ask_data' AS ask_data, m.r->>'off_label' AS btn_off, m.r->'note_msg' AS note_msg " +
         "FROM m WHERE (m.r->>'ok')::boolean;") `
        ([ordered]@{ chat_id = "String(`$json.chat_id)"; loan_id = '$json.loan_id' }) -Cred $credMain

    $send = New-TelegramInlineKeyboardSendNode 'Send owner' @(420, 0) '={{ $json.message }}' -Rows @(
        ,@( @{ Text = '={{ $json.btn_ask }}'; Data = '={{ $json.ask_data }}' } ),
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
        'Täglich 10:27 (schedule.remind_loan_end, im Erinnerungs-Fenster). Einmal je Kredit, wenn die letzte Rate (Volltilgung) oder die Schlussrate in den nächsten finance.loan_end_notice_months Monaten liegt: wie viele Raten noch offen sind, ab wann wie viel Geld im Monat frei wird. Nur an den Owner; Kinder-Kredite nie; eine Schlussrate nicht, wenn die Zinsbindung nicht vor dem Laufzeitende endet (kann eine Anschlussfinanzierung sein). Analog cron_remind_bank_end: Claim in der DB; den Wortlaut baut finance.fn_loan_runoff_message (dieselbe fn liefert den Text für „Als Text zeigen“). Split messages -> Build message (Owner-Sprache) -> Send owner -> Note turn.' 340 620

    $stickyClaim = Build-Sticky 'Merker vor dem Senden' @(-420, -420) `
        'finance.fn_loan_end_claim entscheidet und merkt' `
        'Abgeschaltet (/reminders oder Knopf) oder Owner ohne Telegram-Kopplung: nichts, kein Merker, kein Budget. Sonst je Kredit: schon gemeldet? -> Tagesbudget (Slot loan_end, einmal je Lauf) -> Merker finance:loan_end/<loan_id>. Der Merker steht VOR dem Senden: Ein Telegram-Fehler verliert diese eine Nachricht (lieber einmal zu wenig als täglich doppelt), Send onError=continue, damit weitere Kredite trotzdem rausgehen. Ein später verschobenes Ende meldet derselbe Kredit nicht noch einmal.' 340 560

    $stickyButton = Build-Sticky 'Knopf' @(200, -420) `
        'Wohin mit dem Geld? / Was ist jetzt zu tun?' `
        'Knopf-Text: Wohin mit dem Geld? bei Volltilgung und wenn das Geld fuer die groessere letzte Rate reicht, sonst Was ist jetzt zu tun?. plan:ask:finance:loan_end:<loan_id> -> core.fn_handle_plan_cb (Verb ask): prüft Schreibrecht, Mindestdaten und offene Karte, holt die Zahlen frisch über core.advisors.ask_data_fn (finance.fn_advisor_ask_data; läuft der Kredit nicht mehr aus: nur ein Hinweis, Tageslimit bleibt), dann Doppeltipp-Sperre und Tageslimit, und startet den Finanzberater mit festem Auftrag. Danach trägt Note turn die Nachricht (nur Katalog-Struktur) in Berater- und Router-Gedächtnis ein, damit eine freie Antwort verstanden wird; läuft unter der Host-Verbindung.' 340 560

    $nodes = @($trig, $gate, $gateIf, $gateOff, $claim, $split, $build, $send, $note,
        $stickyOverview, $stickyClaim, $stickyButton)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E 'Claim due' ), @( E 'Disabled' ) ) }
        'Claim due'                   = @{ main = @( ,@( E 'Split messages' ) ) }
        'Split messages'              = @{ main = @( ,@( E 'Build message' ) ) }
        'Build message'               = @{ main = @( ,@( E 'Send owner' ) ) }
        'Send owner'                  = @{ main = @( ,@( E 'Note turn' ) ) }
    }
    return (Build-Workflow 'agent.finance.cron_remind_loan_end' $nodes $conns)
}
