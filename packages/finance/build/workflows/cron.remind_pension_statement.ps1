#Requires -Version 7.6
# Definition agent.finance.cron_remind_pension_statement -> Build-CronRemindPensionStatement. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM, kein Write: Renteninformation-Erinnerung (Muster cron_reconcile_accounts).
# Schedule -> finance.fn_docs_due_message (kind pensions; faellig laut fn_pension_statements_due: aktive gesetzliche/
# betriebliche Renten, deren juengste Renteninformation aelter als 13 Monate ist oder die noch keine haben) -> Bild-Karte,
# sonst die Text-Fassung mit Anleitung + Abschalt-Knopf (Inhalt, Malen und Senden: docs_due_reminder.ps1).
# Zeitplan = Platzhalter __CFG_SCHEDULE_REMIND_PENSION_STATEMENT__.
#
# Design wie der Monats-Check: kein sendAndWait (die Antwort ist eine Datei; Dateien loesen kein offenes Gate auf). Der
# Nutzer schickt das PDF an den Bot -> agent.finance -> tool_extract_finance_document -> eine Karte.
function Build-CronRemindPensionStatement {
    # Read-only (SELECT + Telegram) -> enge Leserolle finance_ro.
    $CRED_POSTGRES = $CRED_FINANCE_RO

    $trig = Build-ScheduleTrigger @(-680, 0) -ScheduleKey 'remind_pension_statement'

    $gate = Build-Pg 'Cron enabled?' @(-500, 0) `
        "SELECT core.fn_package_active('finance') AND COALESCE(core.fn_config_get('finance','cron_enable','remind_pension_statement') = 'true', false) AS enabled"
    $gateIf = Build-If 'Cron on?' @(-340, -40) "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $gateOff = Build-NoOp 'Disabled' @(-340, 160)
    $stickyGate = Build-Sticky 'F9 Cron-Gate (WS4a)' @(-1000, -240) `
        'Paket aktiv UND cron_enable.remind_pension_statement' `
        'Erster Schritt: core.fn_package_active(''finance'') AND core.fn_config_get(''finance'',''cron_enable'',''remind_pension_statement'')=''true'' (DB entscheidet, fail-closed). Aus -> No-op. Läuft unter finance_ro (read-only). Toggle: /reminders, der Knopf an der Nachricht oder lifeagents config set cron_enable remind_pension_statement false.' 280 400

    # Inhalt, Malen und Senden teilen sich beide Erinnerungen (docs_due_reminder.ps1); Budget unter finance_rw.
    $rem = New-DocsDueReminderNodes -Kind 'pensions' -CredRo $CRED_FINANCE_RO -CredRw $CRED_FINANCE_RW -Slot 'remind_pension_statement' -X -240

    $stickyOverview = Build-Sticky 'Überblick' @(-680, -620) `
        'Renteninformation-Erinnerung (monatlich geprüft, kein LLM, kein Write)' `
        'Schedule (Cron aus core.config schedule.remind_pension_statement, Standard 15 10 5 * *). finance.fn_pension_statements_due() liefert die aktiven gesetzlichen/betrieblichen Renten, deren jüngste Renteninformation älter als 13 Monate ist oder die noch keine haben (dieselbe stale/never-Regel wie das Berater-Fenster fn_pension_outlook). Den Inhalt baut finance.fn_docs_due_message (kind pensions). IF count>0 -> Bild-Karte (Notiz daneben; Person in der grauen Zeile) mit den Knöpfen Als Text zeigen (docs:text:pensions) und Abschalten (cron_off:remind_pension_statement, wieder an über /reminders); kein Bild -> die Text-Fassung. Monatliche Prüfung: die DRV schickt die Renteninformation zu individuellen Terminen, eine fällige Rente erscheint so spätestens einen Monat nach Ablauf. Vor dem Versand belegt Budget claim (Klasse priority, unter finance_rw) den Tages-Slot; in einer Pause entfällt die Nachricht, der nächste reguläre Lauf meldet.' 280 560

    $stickyDesign = Build-Sticky 'Workflow danach' @(-680, 320) `
        'Ein PDF -> eine Karte -> ein atomarer Write' `
        'Kein sendAndWait hier: die Antwort ist eine Datei, und Dateien/Freitext lösen ein offenes Gate NICHT auf. Der Nutzer schickt die Renteninformation -> agent.finance -> tool_extract_finance_document (Vision: Anspruch, Hochrechnung, 1-%/2-%-Szenario, EM-Rente, Entgeltpunkte, Regelaltersrente) -> fn_import_stage (eine gesetzliche Rente je Person: der Bescheid hängt sich an die vorhandene) -> EINE Karte -> fn_import_bundle schreibt die datierte Zeile in finance.pension_statements (Historie, nie überschrieben).' 260 580

    $nodes = @($trig, $gate, $gateIf, $gateOff) + $rem.Nodes + @($stickyOverview, $stickyDesign, $stickyGate)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E $rem.Entry ), @( E 'Disabled' ) ) }
    }
    foreach ($k in $rem.Conns.Keys) { $conns[$k] = $rem.Conns[$k] }
    return (Build-Workflow 'agent.finance.cron_remind_pension_statement' $nodes $conns)
}
