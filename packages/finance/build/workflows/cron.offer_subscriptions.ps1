#Requires -Version 7.6
# Definition agent.finance.cron_offer_subscriptions -> Build-CronOfferSubscriptions. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM. Ob und wem das einmalige Angebot gilt und das Merken entscheidet allein
# finance.fn_subscription_offer_due; das Angebot ist eine offene Frage (agent.chat_prompts, Art subscription_offer), gesendet ueber denselben Baustein wie im Orchestrator.
function Build-CronOfferSubscriptions {
    # fn_subscription_offer_due schreibt Merker und legt die offene Frage ueber das Core-Fenster an -> finance_rw.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $sendName = Resolve-CoreServiceAlias 'core:send_chat_prompt' $CoreServiceMap
    $SendId   = Get-RequiredWorkflowId $sendName 'Build-CronOfferSubscriptions'

    $trig = Build-ScheduleTrigger @(-900, 0) -ScheduleKey 'offer_subscriptions'

    $gate = Build-Pg 'Cron enabled?' @(-720, 0) `
        "SELECT core.fn_package_active('finance') AND COALESCE(core.fn_config_get('finance','cron_enable','offer_subscriptions') = 'true', false) AS enabled"
    $gateIf = Build-If 'Cron on?' @(-540, 0) "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $gateOff = Build-NoOp 'Disabled' @(-540, 200)

    # footer_key: die Fusszeile "Erinnerungen verwalten: /reminders" steht in der Karte der offenen Frage (DB-Spezifikation);
    # cron_toggle_lint Regel (c) findet den Key hier im Workflow.
    $due = Build-Pg 'Find due' @(-360, 0) `
        ("WITH c AS MATERIALIZED (SELECT finance.fn_subscription_offer_due(jsonb_build_object('footer_key', 'core.reminders.card_footer')) AS r) " +
         "SELECT (c.r->'items')::text AS items FROM c;")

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
        send_next       = 'true'
        note_text       = ''
        choice_json     = ''
        agent           = ''
    }) -Mode each
    $send['onError'] = 'continueRegularOutput'

    $stickyOverview = Build-Sticky 'Überblick' @(-920, -420) -Header 'Ablauf' `
        'Abo-Überblick: einmaliges Angebot je Owner und Partner (täglich geprüft, kein LLM)' `
        'Täglich (schedule.offer_subscriptions, im Erinnerungs-Fenster). finance.fn_subscription_offer_due bietet jedem Owner und Partner genau einmal überhaupt an, Abos und Gebühren als Bild zu zeigen (Kinder nie): erst ab finance.subscriptions_offer_min_count Abos laut finance.fn_subscription_overview und wenn die älteste Konsum-Kette finance.subscriptions_offer_min_age_days alt ist. Prüft Erinnerung, Budget (Slot subscription_offer), merkt das Angebot (finance.subscription_offers, auch für die Zählung, wie oft es angenommen wird) und legt die offene Frage an (Art subscription_offer). Ist der Chat beschäftigt, wird nichts gemerkt; morgen erneut.' 320 520

    $stickySend = Build-Sticky 'Senden und Knöpfe' @(-200, -420) `
        'Offene Frage: dieselbe Mechanik wie im Gespräch' `
        'Send prompt ruft core.sub_send_chat_prompt (core:send_chat_prompt) mit send_next, je Chat ein Lauf (Mode each). Knöpfe q:<id>:<key>; der Tipp läuft über core.fn_answer_chat_prompt an finance.fn_prompt_answer_subscription_offer (kein KI-Lauf): [Ja] legt die Folge-Frage subscription_list an (Bild-Karte aus finance.fn_subscription_card, Knöpfe Spar-Tipps zeigen und Als Text zeigen, beantwortet von finance.fn_prompt_answer_subscription_list; bei leerem Überblick nur ein Satz, bei beschäftigtem Chat ein Hinweis und das Angebot bleibt offen), [Nein] merkt nur die Antwort. Antwortet der Bot auf etwas anderes, verliert die Frage ihre Knöpfe (on_reply supersede); ein zweites Angebot gibt es nie. Abschalten: Fußzeile der Frage, /reminders, Schalter cron_enable.offer_subscriptions (Haushalt).' 300 420

    $nodes = @($trig, $gate, $gateIf, $gateOff, $due, $split, $send, $stickyOverview, $stickySend)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E 'Find due' ), @( E 'Disabled' ) ) }
        'Find due'                    = @{ main = @( ,@( E 'Split chats' ) ) }
        'Split chats'                 = @{ main = @( ,@( E 'Send prompt' ) ) }
    }
    return (Build-Workflow 'agent.finance.cron_offer_subscriptions' $nodes $conns)
}
