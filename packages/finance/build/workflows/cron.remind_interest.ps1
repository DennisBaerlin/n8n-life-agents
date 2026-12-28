#Requires -Version 7.6
# Definition agent.finance.cron_remind_interest -> Build-CronRemindInterest. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM, kein Versand: Schedule -> fn_interest_to_ask -> Zinsen selbst buchender Konten (auto_post) buchen.
# Was der Owner bestaetigen soll, fragt die Morgen-Nachricht (finance.fn_interest_morning). Der Betrag kommt aus der DB
# (fn_interest_amount_due). Idempotenz je (Konto, period_end) macht Mehrfach-/Backfill-Laeufe doppel-sicher.
# Nutzt aus dem Build-Scope: $CRED_FINANCE_RW + build_helpers.
function Build-CronRemindInterest {
    # Bucht via finance.fn_book_interest_occurrence -> enge Schreibrolle finance_rw.
    $CRED_POSTGRES = $CRED_FINANCE_RW

    $trig = Build-ScheduleTrigger @(-680, 0) -ScheduleKey 'remind_interest'

    # F9 Cron-Gating: laeuft nur, wenn Paket aktiv und cron_enable -> sonst No-op (DB entscheidet, fail-closed).
    $gate = Build-Pg 'Cron enabled?' @(-460, 0) `
        "SELECT core.fn_package_active('finance') AND COALESCE(core.fn_config_get('finance','cron_enable','remind_interest') = 'true', false) AS enabled"
    $gateIf = Build-If 'Cron on?' @(-240, 0) "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $gateOff = Build-NoOp 'Disabled' @(-20, 200)

    # auto_post-Konten bucht der Lauf auch an Konten mit Kontoauszug: sonst fehlte der Zins zwischen zwei Auszuegen im Saldo. Kein
    # Doppel: der Auszug-Rest ist die DB-Differenz zum Endsaldo, gebuchte Gutschriften stecken im Systemstand.
    $getOpen = Build-Pg 'Get open interest' @(-20, 0) @"
=SELECT q.account_id, q.value_date::text AS value_date, q.period_end::text AS period_end
FROM finance.fn_interest_to_ask(CURRENT_DATE) q
WHERE q.auto_post
ORDER BY q.period_end, q.account_name;
"@ $null

    # Ein Konto nach dem anderen: die naechste Periode rechnet mit der gebuchten davor.
    $loop = Build-Loop 'Loop Over Items' @(200, 0)
    $done = Build-NoOp 'Done' @(420, -200)
    $book = Build-Pg 'Book interest' @(420, 0) `
        "=SELECT (r->>'ok')::boolean AS ok, r->>'code' AS code FROM finance.fn_book_interest_occurrence(`$1::jsonb) AS r;" `
        ([ordered]@{ account_id = "`$json.account_id"; value_date = "`$json.value_date"; period_end = "`$json.period_end" })

    $stickyOverview = Build-Sticky 'Überblick' @(-680, -320) `
        'Zinsen still buchen (kein LLM, kein Versand)' `
        'Schedule (schedule.remind_interest) -> Gate -> finance.fn_interest_to_ask -> nur Konten, die ihre Zinsen selbst buchen (auto_post, Standard bei täglicher und wöchentlicher Gutschrift) -> fn_book_interest_occurrence, eins nach dem anderen in der Reihenfolge der Perioden (Zinseszins). Alle anderen fälligen Zinsen fragt die Morgen-Nachricht: finance.fn_interest_morning legt je Konto die älteste Periode als Frage bereit, finance.fn_prompt_answer_interest beantwortet den Tipp.' 260 700
    $stickyGate = Build-Sticky 'F9 Cron-Gate' @(-460, 220) `
        'Paket aktiv UND cron_enable.remind_interest' `
        'DB entscheidet, fail-closed. Der Schalter gilt für beides, das stille Buchen und die Frage am Morgen: /reminders oder lifeagents config set cron_enable remind_interest false.' 180 400

    $nodes = @($trig, $gate, $gateIf, $gateOff, $getOpen, $loop, $done, $book, $stickyOverview, $stickyGate)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E 'Get open interest' ), @( E 'Disabled' ) ) }
        'Get open interest'           = @{ main = @( ,@( E 'Loop Over Items' ) ) }
        'Loop Over Items'             = @{ main = @( @( E 'Done' ), @( E 'Book interest' ) ) }
        'Book interest'               = @{ main = @( ,@( E 'Loop Over Items' ) ) }
    }
    return (Build-Workflow 'agent.finance.cron_remind_interest' $nodes $conns)
}
