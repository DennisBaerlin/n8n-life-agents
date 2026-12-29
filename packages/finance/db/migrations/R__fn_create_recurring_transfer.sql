-- ============================================================
-- fn_create_recurring_transfer (ATOMIC WRITE)
--   Legt einen internen wiederkehrenden Transfer zwischen zwei eigenen Konten an (z. B. Dauerauftrag
--   200 EUR/Monat Owner-Konto -> Kind-Depot-Cash). Nicht fuer Einnahmen/Ausgaben nach aussen (->
--   fn_create_recurring_payment) und nicht fuer Sparplaene (-> fn_create_savings_plan). Die Zeile ist
--   per target_account_id als Transfer markiert -> strukturell cashflow-neutral (zaehlt nicht als
--   Haushalts-Ausgabe/Sparquote). Buchung je Faelligkeit zwei-beinig via fn_book_recurring_transfer
--   (ueber den bestehenden Recurring-Scheduler).
--   amount wird quellseitig negativ gespeichert (Geld verlaesst die Quelle); gebucht wird abs(amount).
--   INSERT laeuft ueber den gemeinsamen Helper fn_add_recurring_payment (single source) + Folge-UPDATE
--   fuer target_account_id (eine Transaktion, atomar). Der No-Self-Transfer-CHECK ist der Backstop.
--   Eingabe jsonb: name, from_account_id (vom Werkzeug aufgeloest), to_account_id (vom Werkzeug aufgeloest), amount (positiv),
--   schedule_interval (opt, default 1), schedule_unit, schedule_day_of_month (opt), first_payment_date,
--   valid_from (opt, default first_payment_date), valid_to (opt; letzter gueltiger Tag, inklusiv -> gespeichert
--   wird der Folgetag, Konvention [valid_from, valid_to) exklusiv), notes (opt).
--   until_free_money (opt, true): das Ende setzt die DB (fn_transfer_free_end: letzter Termin, bevor Ziel-Geld der Quelle
--   angefasst wird); nicht zusammen mit valid_to. Lehnt der Helper ab, rollt ein Savepoint den Insert zurueck (LA002).
--   valid_from der Zahlung = spaetester Eroeffnungssaldo-Stichtag beider Konten (fn_recurring_valid_from).
--   executed_by (opt, bank|manual): Nutzerangabe, ob der Uebertrag als Dauerauftrag bei der Bank laeuft (bank) oder der Nutzer
--   selbst ueberweist (manual); leer = nicht angegeben, gespeichert wird NULL (nie der Standard; Regel allein in
--   fn_transfer_executed_by). Steuert nur den Schlusssatz der Karte und die Hinweise, nie die Buchung.
--   Rueckgabe: Erfolg -> {ok:true, recurring_payment_id, monthly_equivalent, card_lines, effective (+ last_execution,
--   free_after bei until_free_money), execution} + optional savings_funding (fn_savings_funding_fold, Bericht ohne Frage:
--   Spar-Deckung von Quelle und Ziel nach dem Write, je Deckungs-Konto eine Kartenzeile „Danach ...").
--   card_lines tragen den Bank-Hinweis (fn_bank_note_recorded 'bank_setup': selbst bei der Bank einrichten), ausser bei
--   executed_by bank/manual und bei until_free_money (dort sagt der Schlusssatz des Werkzeugs es schon).
--   fn_bank_note_recorded schreibt dazu einen offenen Punkt in finance.bank_todos (auch bei until_free_money).
--   execution = aufgeloeste Ausfuehrung (bank|manual|unknown, fn_transfer_executed_by) als eigenes Feld, bewusst nicht unter
--   effective: das Tor (write_tool.ts) mischt effective in die Eingabe des echten Writes, ein abgeleitetes manual/unknown wuerde
--   sonst fest gespeichert.
--   Korrigierbar (amount<=0 oder unlesbar / Quelle==Ziel / Depot- oder Kreditkonto als Bein (fn_bookable_account_reason) /
--   until_free_money mit valid_to / ungueltiger executed_by / Buchungstag (fn_schedule_dom_reason) / Ablehnung von
--   fn_transfer_free_end) -> {ok:false, reason} ohne Write; laufende/startende freistehende Zahlung gleichen Namens
--   -> {ok:false, code:'duplicate_name', candidates} (fn_recurring_name_check); unaufloesbares Datum -> code invalid_date;
--   Ende vor dem ersten Termin -> code end_before_first_payment mit first_payment (fn_recurring_end_reject).
--   handoff_task_id (optional): Eintrag einer vereinbarten Plan-Aufgabe -> finance.fn_with_handoff (Pruefung, Abschluss
--   im selben Write, Kartenzeile core.hitl.handoff_note).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_create_recurring_transfer(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_from     INT      := (p->>'from_account_id')::int;
    v_to       INT      := (p->>'to_account_id')::int;
    -- Geld wie in fn_resolve_numeric_inputs ("1.200" = 1200); unlesbar -> {ok:false}
    v_amount   NUMERIC  := finance.fn_parse_numeric_or_null(p, 'amount', true);
    v_interval SMALLINT := COALESCE(NULLIF(p->>'schedule_interval','')::smallint, 1);
    v_unit     finance.schedule_unit := (p->>'schedule_unit')::finance.schedule_unit;
    v_dom      SMALLINT := NULLIF(p->>'schedule_day_of_month','')::smallint;
    v_first    DATE;
    v_from_dt  DATE;
    v_to_dt    DATE;
    v_rp_id    INT;
    v_me       NUMERIC;
    v_nc       JSONB;
    v_dates    JSONB;
    v_fold     JSONB;
    v_free     BOOLEAN  := COALESCE(NULLIF(p->>'until_free_money', '')::boolean, false);
    v_end      JSONB    := '{}'::jsonb;
    v_exec     TEXT     := NULLIF(p->>'executed_by', '');
    v_acct_why TEXT;
BEGIN
    -- Vereinbarte Plan-Aufgabe (Uebergabe Berater -> Buchhalter): pruefen, schreiben, abschliessen in einer Transaktion
    IF NULLIF(btrim(COALESCE(p->>'handoff_task_id', '')), '') IS NOT NULL THEN
        RETURN finance.fn_with_handoff('finance.fn_create_recurring_transfer(jsonb)'::regprocedure, p);
    END IF;
    -- relative Datumsangaben ("in 2 weeks") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY['first_payment_date', 'valid_from', 'valid_to']), ARRAY['amount']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_first   := (p->>'first_payment_date')::date;
    v_from_dt := COALESCE(NULLIF(p->>'valid_from','')::date, (p->>'first_payment_date')::date);
    v_to_dt   := NULLIF(p->>'valid_to','')::date + 1;   -- inklusiver letzter Tag -> exklusives Ende
    -- Laufende freistehende Zahlung gleichen Namens -> ok:false; Entitaets-Zahlung -> Karten-Hinweis
    v_nc := finance.fn_recurring_name_check(p->>'name');
    IF (v_nc->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN v_nc;
    END IF;
    IF finance.fn_schedule_dom_reason(v_dom) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(v_dom));
    END IF;
    -- Korrigierbare Input-Pruefungen -> {ok:false} (kein RAISE).
    IF v_amount IS NULL OR v_amount <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Transfer amount must be a positive number, got ' || COALESCE(p->>'amount','null') || '.');
    END IF;
    IF v_from = v_to THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Source and destination account are the same — a transfer needs two different accounts.');
    END IF;
    -- Depot/Kredit traegt nie eine freie Buchung: der Dauerauftrag schluege sonst erst beim Buchen fehl.
    v_acct_why := COALESCE(finance.fn_bookable_account_reason(v_from), finance.fn_bookable_account_reason(v_to));
    IF v_acct_why IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_acct_why);
    END IF;
    IF v_free AND v_to_dt IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Give either an end date or "until the free money is used up", not both.');
    END IF;
    IF v_exec IS NOT NULL AND v_exec NOT IN ('bank', 'manual') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'executed_by must be "bank" (standing order at the bank) or "manual" (the user transfers it themselves), got "' || v_exec || '". Leave it empty when the user did not say.');
    END IF;

    -- Anker auf den ersten echten Termin (Datum passt nicht zum festen Monatstag -> naechster solche Tag); ohne
    -- eigenes valid_from folgt es ihm. effective meldet beide wie gespeichert (Karte = Write).
    v_first := finance.fn_schedule_first_occurrence(v_first, v_interval, v_unit, v_dom, NULL);
    IF NULLIF(p->>'valid_from', '') IS NULL THEN
        v_from_dt := v_first;
    END IF;
    v_from_dt := GREATEST(finance.fn_recurring_valid_from(v_from, v_from_dt), finance.fn_recurring_valid_from(v_to, v_from_dt));
    v_end := finance.fn_recurring_end_reject(finance.fn_schedule_first_from(v_first, v_interval, v_unit, v_dom, NULL, v_from_dt), v_to_dt);
    IF v_end IS NOT NULL THEN
        RETURN v_end;
    END IF;

    -- INSERT via gemeinsamen Helper (single source), amount Quell-seitig negativ; target via Folge-UPDATE.
    -- until_free_money: das Ende braucht die Zeile schon (Projektion mit ihr) -> Savepoint, Ablehnung rollt zurueck.
    BEGIN
        v_rp_id := finance.fn_add_recurring_payment(
            v_from, -v_amount, p->>'name',
            v_interval, v_unit, v_dom, v_first,
            v_from_dt, v_to_dt, NULL, NULLIF(p->>'notes',''));

        UPDATE finance.recurring_payments SET target_account_id = v_to, executed_by = v_exec WHERE id = v_rp_id;
        IF v_free THEN
            v_end := finance.fn_transfer_free_end(v_rp_id);
            IF (v_end->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'until_free_money rejected';
            END IF;
            v_end := v_end - 'ok' - 'horizon_end';
        END IF;
    EXCEPTION WHEN SQLSTATE 'LA002' THEN
        RETURN v_end;
    END;

    SELECT monthly_equivalent INTO v_me FROM finance.recurring_payments WHERE id = v_rp_id;

    -- Spar-Deckung beider Konten nach dem Write (Zubringer fuellt das Ziel, ein Abzug kann die Quelle leeren);
    -- „gedeckt" berichtet nur das Ziel (Geldeingang), die Quelle nur bei einer Luecke
    v_fold := finance.fn_savings_funding_fold(ARRAY[v_from, v_to], false, false, ARRAY[v_to]);

    RETURN finance.fn_merge_fold(
        jsonb_build_object('ok', true, 'recurring_payment_id', v_rp_id, 'monthly_equivalent', v_me,
                           'card_lines', v_nc->'card_lines',
                           'effective', COALESCE(v_dates->'resolved', '{}'::jsonb)
                                        || (SELECT jsonb_build_object('first_payment_date', to_char(r.first_payment_date, 'YYYY-MM-DD'),
                                                                      'valid_from', to_char(r.valid_from, 'YYYY-MM-DD'))
                                              FROM finance.recurring_payments r WHERE r.id = v_rp_id)
                                        || COALESCE(v_end, '{}'::jsonb),
                           'execution', finance.fn_transfer_executed_by(v_rp_id)),
        -- Bank-Hinweis als letzte Kartenzeile; until_free_money hat seinen eigenen Bank-Satz im Werkzeug
        finance.fn_merge_fold(v_fold, jsonb_build_object('card_lines',
            CASE WHEN v_free THEN (SELECT '[]'::jsonb FROM finance.fn_bank_note_recorded(v_rp_id, 'bank_setup')) ELSE finance.fn_bank_note_recorded(v_rp_id, 'bank_setup') END)));
END;
$$;
