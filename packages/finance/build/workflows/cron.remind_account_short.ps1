#Requires -Version 7.6
# Definition agent.finance.cron_remind_account_short -> Build-CronRemindAccountShort. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM. Was gemeldet wird und das Merken entscheidet allein finance.fn_account_short_due; die Meldung ist eine offene
# Frage (agent.chat_prompts, Art account_short), gesendet ueber denselben Baustein wie im Orchestrator.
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

function Build-CronRemindAccountShort {
    return (New-FinancePromptCron 'remind_account_short' "finance.fn_account_short_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'))" {
        Build-Sticky 'Überblick' @(-920, -420) -Header 'Ablauf' `
            'Konto wird knapp: ein Konto fällt bald unter den Puffer (kein LLM, ab Werk an)' `
            'Stündlich im Erinnerungs-Fenster (schedule.remind_account_short), damit ein beschäftigter Chat die Warnung nicht um einen Tag verschiebt. finance.fn_account_short_due liest die Kontohinweise des Beraters, meldet je Lauf höchstens ein Konto (frühestes Datum zuerst) und jede Lage nur einmal (Merker finance:account_short, Entwarnung löscht ihn). Hat die Antwort nach dem Kontoauszug es schon gesagt, kommt nichts. Budget-Slot account_short, Klasse deadline: Tagesgrenze und Pause halten sie nicht auf.' 320 520
        Build-Sticky 'Senden und Knöpfe' @(-200, -420) `
            'Offene Frage der Art account_short, als Bild-Karte' `
            'Send prompt ruft core.sub_send_chat_prompt (core:send_chat_prompt), je Chat ein Lauf. [Lösungen zeigen] startet den Berater (plan:ask), [Alltagsausgaben ändern] den Buchhalter (finance.fn_prompt_answer_account_short), der dritte Knopf schaltet cron_enable.remind_account_short ab. Der Text nennt immer, welche Alltagsausgaben eingerechnet sind. Bestätigt Telegram das Senden nicht, baut der nächste Lauf sie mit den dann gültigen Zahlen neu.' 300 420
    })
}
