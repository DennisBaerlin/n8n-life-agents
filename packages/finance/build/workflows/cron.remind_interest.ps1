#Requires -Version 7.6
# Definition agent.finance.cron_remind_interest -> Build-CronRemindInterest. Dot-gesourct von build.ps1.
# Deterministisch, kein LLM: Schedule -> fn_interest_to_ask -> Loop -> auto-buchen ODER HITL "Zinsgutschrift buchen?".
# Eigener Cron: Zins ist eine zweite Due-Quelle (account_interest_rates), eigene
# Cadence/Toggle. Der Betrag wird von der DB berechnet (fn_interest_amount_due, nie das LLM); auto_post-Konten
# (taeglich/woechentlich) werden ohne Gate gebucht, sonst HITL. Idempotenz je (Konto, period_end) macht
# Mehrfach-/Backfill-Laeufe doppel-sicher. Schedule (Cron) aus core.config, beim Einspielen eingesetzt.
# Nutzt aus dem Build-Scope: $RepoRoot, $Utf8NoBom, $CRED_FINANCE_RW, $CRED_TELEGRAM + build_helpers.
function Build-CronRemindInterest {
    # Bucht via finance.fn_book_interest_occurrence/fn_skip_interest_occurrence -> enge Schreibrolle finance_rw.
    $CRED_POSTGRES = $CRED_FINANCE_RW

    $trig = Build-ScheduleTrigger @(-680, 0) -ScheduleKey 'remind_interest'

    # F9 Cron-Gating: laeuft nur, wenn Paket aktiv und cron_enable -> sonst No-op (DB entscheidet, fail-closed).
    $gate = Build-Pg 'Cron enabled?' @(-500, 0) `
        "SELECT core.fn_package_active('finance') AND COALESCE(core.fn_config_get('finance','cron_enable','remind_interest') = 'true', false) AS enabled"
    $gateIf = Build-If 'Cron on?' @(-340, -40) "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $gateOff = Build-NoOp 'Disabled' @(-340, 200)
    $stickyGate = Build-Sticky 'F9 Cron-Gate' @(-680, -240) `
        'Paket aktiv UND cron_enable.remind_interest' `
        'Erster Schritt: core.fn_package_active(''finance'') AND core.fn_config_get(''finance'',''cron_enable'',''remind_interest'')=''true'' (DB entscheidet, fail-closed). Aus -> No-op. Läuft unter finance_rw (bucht via fn_book_interest_occurrence). Toggle: lifeagents config set cron_enable remind_interest false.' 280 400

    # Was heute zu buchen oder zu fragen ist, entscheidet finance.fn_interest_to_ask: Betrag > 0, nicht schon abgeglichen, je Konto
    # nur die aelteste Frage, keine Frage an Konten mit Kontoauszug (dort hakt der Auszug die Gutschrift ab, fn_statement_match).
    # auto_post-Konten (taeglich/woechentlich) bucht der Cron auch dort still: sonst fehlte der Zins zwischen zwei Auszuegen im
    # Saldo. Kein Doppel: der Auszug-Rest ist die DB-Differenz zum Endsaldo, gebuchte Gutschriften stecken im Systemstand.
    $getOpen = Build-Pg 'Get open interest' @(-240, 0) @"
=SELECT q.account_id, q.value_date::text AS value_date, q.period_end::text AS period_end, q.account_name, q.account_label, q.amount, q.auto_post, q.currency
FROM finance.fn_interest_to_ask(CURRENT_DATE) q
ORDER BY q.period_end, q.account_name;
"@ $null

    $loop = Build-Loop 'Loop Over Items' @(0, 0)
    $done = Build-NoOp 'Done' @(220, -260)

    # Auto-Post-Branch: auto_post=true (Default day/week) -> direkt buchen (kein Gate); sonst HITL-Loop.
    $autoIf = Build-If 'Auto-post?' @(220, 0) "={{ `$json.auto_post }}" 'true' 'equals' 'boolean'

    # Texte einmal in Owner-Sprache (read-only vor jedem Write).
    $loadTexts = Build-Pg 'Load texts' @(-240, -200) `
        ("SELECT core.fn_ui_texts_for(jsonb_build_object('keys', to_jsonb(" + (Get-UiKeysSql @(
            'finance.dialog.interest_ask', 'finance.dialog.interest_defer', 'finance.dialog.btn_book',
            'finance.dialog.btn_other', 'finance.dialog.btn_tomorrow', 'finance.dialog.btn_skip',
            'finance.dialog.interest_booked', 'finance.dialog.book_failed', 'finance.dialog.already_booked', 'finance.dialog.skipped',
            'finance.dialog.remind_tomorrow', 'core.hitl.unauthorized', 'core.reminders.card_footer')) + "))) AS r;")
    $T   = "`$('Load texts').first().json.r.t"
    $LOC = "(`$('Load texts').first().json.r.locale || 'en-GB')"
    $it  = "`$('Loop Over Items').item.json"
    $popup = Get-UiTextExpr $T 'core.hitl.unauthorized'

    # Betrag waehrungs-korrekt (Fmt-MoneyJs mit der Konto-Waehrung), Daten im Owner-Locale (Fmt-DateJs).
    $intAmt = Fmt-MoneyJs "$it.amount" "$it.currency" $LOC
    $intPe  = Fmt-DateJs  "$it.period_end" $LOC
    $intVd  = Fmt-DateJs  "$it.value_date" $LOC
    # Die Bestaetigungs-Frage hat genau zwei Knoepfe (sendAndWait) -> statt eines Abschalten-Knopfs
    # die Fusszeile core.reminders.card_footer ("Erinnerungen abschalten oder wieder einschalten: Tippe auf /reminders."); cron_toggle_lint verlangt eins von beiden.
    $txtInterest = (Get-UiTextJs $T 'finance.dialog.interest_ask' @{ amount = $intAmt; account = "$it.account_label"; period_end = $intPe; value_date = $intVd }) +
        " + '\n\n' + " + (Get-UiTextJs $T 'core.reminders.card_footer')
    $askInterest = New-TelegramSendAndWaitNode 'Ask interest booked' -Message 'remind_interest' @(440, 60) ('={{ ' + $txtInterest + ' }}') `
        -ApproveLabel (Get-UiTextExpr $T 'finance.dialog.btn_book') -DisapproveLabel (Get-UiTextExpr $T 'finance.dialog.btn_other') `
        -UnauthorizedReply $popup
    $ifBooked = Build-If 'Book interest?' @(660, 60) "={{ `$json.data.approved }}" 'true' 'equals' 'boolean'

    # Berechneten Zins buchen (kein amount -> DB rechnet selbst, eine Quelle). value_date=Gutschrift-Datum,
    # period_end=abgedeckte Vorperiode (Idempotenz-Key). Ein Book-Knoten fuer beide Wege; danach entscheidet
    # 'Auto-posted?': der Auto-Branch bleibt still (Verifikation spaeter gegen den Auszug), der bestaetigte
    # HITL-Pfad bekommt seine Ergebnis-Zeile.
    $book = Build-Pg 'Book interest' @(880, -120) `
        "=SELECT (r->>'ok')::boolean AS ok, r->>'code' AS code FROM finance.fn_book_interest_occurrence(`$1::jsonb) AS r;" `
        ([ordered]@{
            account_id = "$it.account_id"
            value_date = "$it.value_date"
            period_end = "$it.period_end"
        })
    $ifAuto = Build-If 'Auto-posted?' @(1100, -120) "={{ $it.auto_post }}" 'true' 'equals' 'boolean'

    $askDefer = New-TelegramSendAndWaitNode 'Ask defer' -Message 'remind_interest' @(880, 120) `
        (Get-UiTextExpr $T 'finance.dialog.interest_defer' @{ account = "$it.account_label" }) `
        -ApproveLabel (Get-UiTextExpr $T 'finance.dialog.btn_tomorrow') -DisapproveLabel (Get-UiTextExpr $T 'finance.dialog.btn_skip') `
        -UnauthorizedReply $popup
    $ifTomorrow = Build-If 'Tomorrow?' @(1100, 120) "={{ `$json.data.approved }}" 'true' 'equals' 'boolean'
    # Knopf-Ausgang je Frage (nur nach frischem Tipp, siehe unten): die Frage zeigt die Wahl, die Ergebnis-Zeile kommt als neue Nachricht.
    $markInterest = New-MarkWaitCardNode 'Ask interest booked' @(700, 300) $txtInterest (Get-UiTextJs $T 'finance.dialog.btn_book') (Get-UiTextJs $T 'finance.dialog.btn_other')
    $markDefer = New-MarkWaitCardNode 'Ask defer' @(1140, 340) (Get-UiTextJs $T 'finance.dialog.interest_defer' @{ account = "$it.account_label" }) (Get-UiTextJs $T 'finance.dialog.btn_tomorrow') (Get-UiTextJs $T 'finance.dialog.btn_skip')

    # Ergebnis-Zeilen nach jedem Tipp als neue Nachricht (die Frage selbst zeigt die Wahl); onError continue. Den Fehlgrund
    # liefert die fn als code (der englische reason ist Modell-Text und kommt nie in die Nachricht).
    $nBooked = New-TelegramSendNode 'Notify booked' -Message 'remind_interest' @(1320, -280) `
        ("={{ `$('Book interest').item.json.ok ? " + (Get-UiTextJs $T 'finance.dialog.interest_booked' @{ account = "$it.account_label" }) +
         " : `$('Book interest').item.json.code === 'already_booked' ? " + (Get-UiTextJs $T 'finance.dialog.already_booked' @{ name = "$it.account_label" }) +
         ' : ' + (Get-UiTextJs $T 'finance.dialog.book_failed' @{ name = "$it.account_label" }) + ' }}') `
        -OnError 'continueRegularOutput'
    $nSkipped = New-TelegramSendNode 'Notify skipped' -Message 'remind_interest' @(1540, 260) `
        (Get-UiTextExpr $T 'finance.dialog.skipped' @{ name = "$it.account_label" }) -OnError 'continueRegularOutput'
    $nTomorrow = New-TelegramSendNode 'Notify tomorrow' -Message 'remind_interest' @(1320, 60) `
        (Get-UiTextExpr $T 'finance.dialog.remind_tomorrow' @{ name = "$it.account_label" }) -OnError 'continueRegularOutput'

    $skip = Build-Pg 'Skip occurrence' @(1320, 260) `
        "=SELECT (r->>'ok')::boolean AS ok FROM finance.fn_skip_interest_occurrence(`$1::jsonb) AS r;" `
        ([ordered]@{
            account_id = '$(''Loop Over Items'').item.json.account_id'
            period_end = '$(''Loop Over Items'').item.json.period_end'
        })

    $stickyOverview = Build-Sticky 'Überblick' @(-460, -320) `
        'Zins-Fälligkeits-Scheduler (kein LLM, DB rechnet den Betrag)' `
        'Schedule (Cron aus core.config schedule.remind_interest, beim Einspielen eingesetzt) -> fn_interest_to_ask(CURRENT_DATE) liefert, was heute zu buchen oder zu fragen ist (account_id, value_date, period_end, auto_post) je zins-fähigem Einlagen-Konto (cash/fixed_deposit/p2p, fn_interest_eligible_account_type): je Konto höchstens EINE Frage, die älteste; die nächste kommt am Tag nach der Antwort; fn_interest_amount_due rechnet je Vorkommen den Betrag (basis zum period_end x Satz JE SEGMENT (taggenaue Mischung bei unterjährigem Satzwechsel) x day-count-Anteil, EINMAL gerundet). Nur Vorschläge > 0. "gebucht" wird aus finance.transactions (category=interest, interest_period_end=period_end) abgeleitet; nur Skips materialisiert (interest_skips.period_end). ORDER BY period_end ASC = korrekte Zinseszins-Reihenfolge.' 240 600
    $stickyAuto = Build-Sticky 'Auto vs HITL' @(220, 220) `
        'Auto-post? -> auto buchen ODER HITL' `
        'Auto-post? (auto_post=true, Default täglich/wöchentlich) -> direkt Book interest ohne Gate (deterministisch, cron-vs-trigger-konform; der Owner verifiziert später gegen den Auszug, Idempotenz je period_end schützt vor Doppel). Sonst (monatlich/jährlich, false) -> HITL "Ask interest booked": Bestätigen -> Book interest (berechnet, KEIN Override). Ablehnen -> Ask defer (morgen erneut = kein Write, taucht morgen wieder auf / überspringen = fn_skip_interest_occurrence -> interest_skips). Anderer Betrag: der Nutzer nennt dem Agenten den Ist-Betrag -> tool_book_interest bucht den Override. TEXTKATALOG: Texte + Aktions-Knöpfe in Owner-Sprache aus Load texts (core.fn_ui_texts_for, read-only VOR jedem Write), Beträge/Daten per Intl. Nach jedem Tipp eine Ergebnis-Zeile (Notify booked / skipped / tomorrow, onError continue; Fehlgrund als code aus der fn, nie der englische reason). Beide Wege buchen über denselben Knoten Book interest; Auto-posted? lässt den Auto-Branch still zurück in die Schleife, nur der bestätigte Pfad bekommt Notify booked.' 340 720

    # Stale-Tap-Schutz hinter jeder Frage (mehrere Fragen nacheinander in einer Execution; New-StaleTapGuard).
    $gInterest = New-StaleTapGuard -AskName 'Ask interest booked' -Next 'Book interest?' -Pos @(500, 260)
    $gDefer    = New-StaleTapGuard -AskName 'Ask defer'           -Next 'Tomorrow?'      -Pos @(940, 300)
    $stickyStale = Build-Sticky 'Doppel-Tipp-Schutz' @(1300, -320) `
        'Tipp auf eine schon beantwortete Frage' `
        'Bestätigen im Chat: n8n bindet einen Tipp an diese Execution, nicht an die Nachricht. Ohne Schutz könnte ein Doppel-Tipp auf "buchen?" die danach wartende Frage "morgen erneut?" gleich mit beantworten. Hinter jeder Frage merkt sich "(tap check)" die beantworteten Nachrichten ($execution.customData); ein Tipp auf eine schon beantwortete Nachricht stellt die aktuelle Frage neu (New-StaleTapGuard). Nur ein frischer Tipp geht zusaetzlich an Mark tapped (<Frage>): die Frage zeigt die Wahl (Knopf-Ausgang core.sub_mark_tapped), die Ergebnis-Zeile kommt als neue Nachricht.' 320 320

    $nodes = @($markInterest, $markDefer, $trig, $gate, $gateIf, $gateOff, $loadTexts, $getOpen, $loop, $done, $autoIf,
               $ifAuto, $nBooked, $nSkipped, $nTomorrow,
               $askInterest, $ifBooked, $book, $askDefer, $ifTomorrow, $skip,
               $stickyOverview, $stickyAuto, $stickyGate, $stickyStale) + $gInterest.Nodes + $gDefer.Nodes

    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @(
            @( E 'Load texts' ),
            @( E 'Disabled' )
        ) }
        'Load texts'                  = @{ main = @( ,@( E 'Get open interest' ) ) }
        'Get open interest'           = @{ main = @( ,@( E 'Loop Over Items' ) ) }
        'Loop Over Items'             = @{ main = @(
            @( E 'Done' ),
            @( E 'Auto-post?' )
        ) }
        'Auto-post?'                  = @{ main = @(
            @( E 'Book interest' ),
            @( E 'Ask interest booked' )
        ) }
        'Book interest?'              = @{ main = @(
            @( E 'Book interest' ),
            @( E 'Ask defer' )
        ) }
        'Book interest'               = @{ main = @( ,@( E 'Auto-posted?' ) ) }
        'Auto-posted?'                = @{ main = @(
            @( E 'Loop Over Items' ),
            @( E 'Notify booked' )
        ) }
        'Notify booked'               = @{ main = @( ,@( E 'Loop Over Items' ) ) }
        'Tomorrow?'                   = @{ main = @(
            @( E 'Notify tomorrow' ),
            @( E 'Skip occurrence' )
        ) }
        'Skip occurrence'             = @{ main = @( ,@( E 'Notify skipped' ) ) }
        'Notify skipped'              = @{ main = @( ,@( E 'Loop Over Items' ) ) }
        'Notify tomorrow'             = @{ main = @( ,@( E 'Loop Over Items' ) ) }
    }
    foreach ($g in @($gInterest, $gDefer)) { foreach ($k in $g.Connections.Keys) { $conns[$k] = $g.Connections[$k] } }
    # Frischer Tipp -> zusaetzlich Knopf-Ausgang (ein Tipp auf eine schon beantwortete Nachricht stellt nur die Frage neu).
    foreach ($a in @('Ask interest booked', 'Ask defer')) { $conns["$a (fresh tap?)"].main[0] = @(@($conns["$a (fresh tap?)"].main[0]) + (E "Mark tapped ($a)")) }
    return (Build-Workflow 'agent.finance.cron_remind_interest' $nodes $conns)
}
