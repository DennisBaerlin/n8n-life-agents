#Requires -Version 7.6
# Definition agent.finance.cron_remind_account_short -> Build-CronRemindAccountShort. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM. Was gemeldet wird und das Merken entscheidet allein finance.fn_account_short_due; die Huelle teilt sie mit
# "Preis gestiegen" (New-FinancePromptCron in cron.remind_price_up.ps1).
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
