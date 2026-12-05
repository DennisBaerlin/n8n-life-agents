#Requires -Version 7.6
# Definition agent.finance.cron_reconcile_accounts -> Build-CronReconcileAccounts. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM, kein Write: Monats-Check-Erinnerung. Schedule -> Konten mit Kontoauszug, deren
# bestaetigter Stand den letzten Monat noch nicht abdeckt -> Bild-Karte, sonst die Text-Nachricht mit Anleitung
# (Inhalt, Malen und Senden: docs_due_reminder.ps1, gemeinsam mit dem Renten-Check).
# Zeitplan = Platzhalter __CFG_SCHEDULE_RECONCILE_ACCOUNTS__, den der Installer beim Einspielen aus core.config
# (schedule.reconcile_accounts) einsetzt. Nutzt aus dem Orchestrator-Scope: $RepoRoot, $Utf8NoBom, $CRED_POSTGRES,
# $CRED_TELEGRAM + build_helpers (Build-Pg/Build-If/Build-Sticky/E/Build-Workflow/New-Id).
#
# Design: kein sendAndWait-Dialog. Die Antwort ist eine Datei (Kontoauszug-PDF), und Datei/Freitext loesen ein offenes
# Warte-Tor (sendAndWait) nicht auf. Darum nur eine informierende Nachricht; der Nutzer
# schickt das PDF an den Bot -> agent.finance -> tool_reconcile_bank_statement (eine Karte je Auszug).
function Build-CronReconcileAccounts {
    # Read-only (nur SELECT + Telegram-Reminder, kein Write) -> enge Leserolle finance_ro;
    # funktions-lokaler Override (inkl. Gate-Read; fn_package_active/fn_config_get sind an finance_ro gegrantet).
    $CRED_POSTGRES = $CRED_FINANCE_RO

    $trig = Build-ScheduleTrigger @(-680, 0) -ScheduleKey 'reconcile_accounts'

    # F9 Cron-Gating: laeuft nur, wenn Paket aktiv und cron_enable -> sonst No-op (DB entscheidet, fail-closed).
    $gate = Build-Pg 'Cron enabled?' @(-500, 0) `
        "SELECT core.fn_package_active('finance') AND COALESCE(core.fn_config_get('finance','cron_enable','reconcile_accounts') = 'true', false) AS enabled"
    $gateIf = Build-If 'Cron on?' @(-340, -40) "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $gateOff = Build-NoOp 'Disabled' @(-340, 160)
    $stickyGate = Build-Sticky 'F9 Cron-Gate (WS4a)' @(-1000, -240) `
        'Paket aktiv UND cron_enable.reconcile_accounts' `
        'Erster Schritt: core.fn_package_active(''finance'') AND core.fn_config_get(''finance'',''cron_enable'',''reconcile_accounts'')=''true'' (DB entscheidet, fail-closed). Aus -> No-op. Läuft unter finance_ro (read-only). Toggle: lifeagents config set cron_enable reconcile_accounts false.' 280 400

    # Inhalt, Malen und Senden teilen sich beide Erinnerungen (docs_due_reminder.ps1); Budget unter finance_rw.
    $rem = New-DocsDueReminderNodes -Kind 'statements' -CredRo $CRED_FINANCE_RO -CredRw $CRED_FINANCE_RW -Slot 'reconcile_accounts' -X -240

    $stickyOverview = Build-Sticky 'Überblick' @(-680, -620) `
        'Monats-Check-Erinnerung (3. und 17. des Monats, kein LLM, kein Write)' `
        'Schedule (Cron aus core.config schedule.reconcile_accounts, Standard 5 10 3,17 * * im Erinnerungs-Fenster: am 3. haben die meisten Banken den Monatsauszug bereitgestellt, am 17. nur noch die fehlenden Konten). Welche Konten fällig sind, entscheidet allein finance.fn_statements_due() (Stichtag letzter Tag des Vormonats; gedruckte Auszüge folgen dem Takt ihrer Bank, Datei-Exporte müssen den Monat bis zum Ende abdecken). Dieselbe Regel liest der Bot, wenn jemand fragt, welcher Auszug fehlt. Den Inhalt baut finance.fn_docs_due_message (kind statements). IF count>0 -> Bild-Karte (Notiz daneben) mit den Knöpfen Als Text zeigen (docs:text:statements) und Abschalten (cron_off:reconcile_accounts, wieder an über /reminders); kein Bild -> die Text-Fassung. Vor dem Versand belegt Budget claim (Klasse priority, unter finance_rw) den Tages-Slot; in einer Pause entfällt die Nachricht, der nächste reguläre Lauf meldet.' 280 600

    $stickyDesign = Build-Sticky 'Workflow danach' @(-680, 320) `
        'Ein PDF -> eine Karte -> ein atomarer Write' `
        'Kein sendAndWait hier: die Antwort ist eine Datei, und Dateien/Freitext lösen ein offenes sendAndWait-Gate NICHT auf (HITL-Constraint). Der Nutzer schickt je Konto den Kontoauszug -> agent.finance ruft tool_reconcile_bank_statement -> EINE Karte (abgehakte Zahlungen, Rest als Alltagsausgaben) -> fn_apply_bank_statement bucht atomar und gleicht auf den Endstand ab. Ein Datei-Export (CSV/Excel) einer Bank mit Export-Profil -> tool_import_bank_export (fester Leser). Wer keinen Auszug hat, kann weiterhin Stände per Chat nennen (tool_reconcile_accounts_batch).' 260 580

    $nodes = @($trig, $gate, $gateIf, $gateOff) + $rem.Nodes + @($stickyOverview, $stickyDesign, $stickyGate)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E $rem.Entry ), @( E 'Disabled' ) ) }
    }
    foreach ($k in $rem.Conns.Keys) { $conns[$k] = $rem.Conns[$k] }
    return (Build-Workflow 'agent.finance.cron_reconcile_accounts' $nodes $conns)
}
