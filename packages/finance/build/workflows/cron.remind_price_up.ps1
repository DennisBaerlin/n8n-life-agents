#Requires -Version 7.6
# Definition agent.finance.cron_remind_price_up -> Build-CronRemindPriceUp. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM. Was gemeldet wird, an wen, und das Merken entscheidet allein finance.fn_price_up_due; die Meldung
# ist eine offene Frage (agent.chat_prompts, Art price_up), gesendet ueber denselben Baustein wie im Orchestrator.
# Huelle einer Paket-Meldung als offene Frage: Schalter, faellige Zeilen der fn ({items:[{chat_id}]}), Senden je Chat.
function New-FinancePromptCron([string]$Key, [string]$DueCall, [scriptblock]$Stickies) {
    # Die Auswahl-fn schreibt Merker und legt die offene Frage ueber das Core-Fenster an -> finance_rw.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $sendName = Resolve-CoreServiceAlias 'core:send_chat_prompt' $CoreServiceMap
    $SendId   = Get-RequiredWorkflowId $sendName "Build-Cron $Key"

    $trig = Build-ScheduleTrigger @(-900, 0) -ScheduleKey $Key

    $gate = Build-Pg 'Cron enabled?' @(-720, 0) `
        "SELECT core.fn_package_active('finance') AND COALESCE(core.fn_config_get('finance','cron_enable','$Key') = 'true', false) AS enabled"
    $gateIf = Build-If 'Cron on?' @(-540, 0) "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $gateOff = Build-NoOp 'Disabled' @(-540, 200)

    $due = Build-Pg 'Find due' @(-360, 0) "WITH c AS MATERIALIZED (SELECT $DueCall AS r) SELECT (c.r->'items')::text AS items FROM c;"

    $splitJs = @'
let list = [];
try { list = JSON.parse($input.first().json.items || '[]'); } catch (e) { list = []; }
return (Array.isArray(list) ? list : []).filter((m) => m && m.chat_id).map((m) => ({ json: { chat_id: String(m.chat_id) } }));
'@
    $split = [ordered]@{
        parameters = [ordered]@{ jsCode = $splitJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-180, 0)
        id = (New-Id); name = 'Split chats'
    }

    # Je Chat ein Lauf (Mode each: der Baustein nimmt genau einen Eintrag): core.fn_next_chat_prompt oeffnet die eben angelegte wartende Frage und sendet sie (send_next); die Busy-Sperre
    # beim Anlegen stellt sicher, dass es genau diese ist.
    $send = Build-CallWorkflow 'Send prompt' @(0, 0) $SendId $sendName ([ordered]@{
        chat_id         = '={{ $json.chat_id }}'
        replied         = 'false'
        run_started_at  = ''
        send_next       = 'notice'
        note_text       = ''
        choice_json     = ''
        agent           = ''
        asked           = ''
    }) -Mode each
    $send['onError'] = 'continueRegularOutput'

    $nodes = @($trig, $gate, $gateIf, $gateOff, $due, $split, $send) + @(& $Stickies)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E 'Find due' ), @( E 'Disabled' ) ) }
        'Find due'                    = @{ main = @( ,@( E 'Split chats' ) ) }
        'Split chats'                 = @{ main = @( ,@( E 'Send prompt' ) ) }
    }
    return (Build-Workflow "agent.finance.cron_$Key" $nodes $conns)
}

function Build-CronRemindPriceUp {
    # footer_key: die Fusszeile "Erinnerungen verwalten: /reminders" steht in der Karte der offenen Frage (DB-Spezifikation);
    # cron_toggle_lint Regel (c) findet den Key hier im Workflow.
    return (New-FinancePromptCron 'remind_price_up' "finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'))" {
        Build-Sticky 'Überblick' @(-920, -420) -Header 'Ablauf' `
            'Preis gestiegen: eine regelmäßige Zahlung wurde teurer abgebucht (täglich, kein LLM)' `
            'Täglich (schedule.remind_price_up, im Erinnerungs-Fenster). finance.fn_price_up_due vergleicht per Kontoauszug gebuchte Termine je Konsum-Kette (Wechselpunkt, Schwellen finance.spending_price_*), wählt je Empfänger höchstens eine Meldung am Tag (größte Jahres-Mehrbelastung zuerst), prüft Erinnerung, Budget (Slot price_up) und legt die offene Frage an (Art price_up, Agent agent.finance). Ist der Chat beschäftigt (offene Frage, laufender Lauf), wird nichts gemerkt; morgen erneut.' 320 520

        Build-Sticky 'Senden und Knöpfe' @(-200, -420) `
            'Offene Frage: dieselbe Mechanik wie im Gespräch' `
            'Send prompt ruft core.sub_send_chat_prompt (core:send_chat_prompt) mit send_next, je Chat ein Lauf (Mode each). Knöpfe q:<id>:<key>; der Tipp läuft über core.fn_answer_chat_prompt an finance.fn_prompt_answer_price_up: [Ja, Betrag ändern] schreibt den neuen Betrag wie die Plan-Anpassung des Monats-Checks, [Nein, Betrag lassen] schreibt nichts (kein KI-Lauf). Ist der Chat beschäftigt, legt die Auswahl nichts an; eine frische offene Frage zählt dazu, eine ältere macht Platz. Antwortet der Bot auf etwas anderes, bleibt die Meldung oben tippbar. Bestätigt Telegram das Senden nicht, holt der nächste Lauf sie nach. Als Bild-Karte (card.picture, core.sub_send_chat_prompt) mit Knopf Als Text zeigen; Abschalten: Knopf am Bild (nur Owner) bzw. Fußzeile der Text-Fassung, /reminders, Schalter cron_enable.remind_price_up (Haushalt).' 300 420
    })
}
