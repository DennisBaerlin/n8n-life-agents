-- ============================================================
-- fn_reconcile_account (ATOMIC WRITE)
--   Gleicht den Saldo eines Kontos zum Stichtag ab: vergleicht den bestaetigten Saldo mit
--   fn_get_balance_as_of(Konto, Stichtag) -- nicht mit dem heutigen Saldo, sonst galt eine spaetere Buchung als
--   Differenz -- und legt bei Differenz eine Korrekturbuchung (category='reconciliation') am Stichtag an; aktualisiert
--   last_reconciled_balance/last_reconciled_at. Der bestaetigte Saldo wird auf die Waehrungseinheit des Kontos
--   gerundet (fn_round_money), bevor verglichen/gespeichert wird.
--   Eingabe jsonb: account_id, confirmed_balance (Pflicht), reconciliation_date (opt -> heute; relativ wie "yesterday"
--   erlaubt), notes (opt), chat_id + user_message (opt; Auftrag des Werkzeugs): mit dem Schluessel gelten Betrag und
--   Stichtag nur, wenn sie in der aktuellen Nachricht stehen oder dem Angebot eines mitgeschickten Dokuments an dieses
--   Konto gleichen (finance.fn_stated_or_offered; ohne genannten Tag gilt der Tag des Angebots, auch fuer den Blocker),
--   sonst {ok:false, code:'balance_not_stated'|'date_not_stated'} vor jedem Write; das Angebot wird vor dem ersten Write
--   eingeloest (fn_redeem_offer; inzwischen ersetzt -> fn_offer_replaced, keine Buchung). Die Abgleich-Zeile traegt die
--   Herkunft (message|statement|file); interne Aufrufer ohne user_message pruefen nicht.
--   keep_open (opt, nur fn_apply_bank_statement): Termine [{recurring_payment_id, due_date}], die trotz Karenz offen bleiben: ihre
--   Zahlung kam auf genau diesem Auszug zurueck, dessen Zeile es beim Abgleich noch nicht gibt.
--   Betraege nativ in der Kontowaehrung (currency im Return fuer Tool/Approval).
--   Korrigierbar (kein Write) -> {ok:false, reason} ueber finance.fn_reconcile_blocker (eine Adresse mit Batch +
--   Vorschau): Depot-/Kreditkonto; Stichtag in der Zukunft; Stichtag vor dem letzten Abgleich; vorher (ohne Sperre)
--   fehlender/leerer/unlesbarer confirmed_balance (fn_resolve_numeric_inputs); nicht aufloesbares Datum -> {ok:false, code:'invalid_date'}.
--   Offene Vorkommen: der bestaetigte Saldo enthaelt alle Bewegungen bis zum Stichtag. Offene
--   Dauerauftrags-Vorkommen dieses Kontos (Quelle oder Transfer-Ziel) mit Faelligkeit <= Stichtag - 10 Tage und offene
--   Zins-Vorkommen mit value_date <= Stichtag - 10 sind damit erledigt (passiert oder ausgefallen, der Saldo sagt es)
--   -> als Skip materialisiert ("gebucht" bleibt abgeleitet, nur "uebersprungen" materialisiert). Die 10 Tage
--   Karenz lassen eine spaet abgebuchte Faelligkeit (30.09. -> 02.10.) fuer den naechsten Auszug offen.
--   Rueckgabe: {ok:true, db_balance_before (Saldo zum Stichtag), confirmed_balance, difference, reconciliation_tx_id
--   (NULL ohne Differenz), currency, balance_after (heutiger Saldo nach der Korrektur), skipped_occurrences (Anzahl so
--   geschlossener Vorkommen), skipped (Handles: [{recurring_payment_id, due_date} | {interest_period_end}] — die
--   Ruecknahme eines Kontoauszugs hebt genau diese wieder auf), effective (aufgeloeste relative Datumsangaben +
--   reconciliation_date), reconciliation_id (Zeile in finance.reconciliations)}.
--   Seiteneffekte: sperrt die Saldo-Zeile (keine Saldo-Zeile -> RAISE); setzt last_reconciled_*; Korrekturbuchung
--   (Trigger pflegt den Saldo); Skip-Zeilen in recurring_payment_skips/interest_skips; eine Zeile in
--   finance.reconciliations (Stand davor, gesetzte Skips, Korrektur) fuer die Ruecknahme (fn_void_bank_statement).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_reconcile_account(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account   INT     := (p->>'account_id')::int;
    v_confirmed NUMERIC := finance.fn_parse_numeric_or_null(p, 'confirmed_balance', true);
    v_date      DATE;
    v_db_bal    NUMERIC;
    v_diff      NUMERIC;
    v_tx_id     INT;
    v_currency  TEXT;
    v_reason    TEXT;
    v_after     NUMERIC;
    v_skipped   INT := 0;
    v_n         JSONB;
    v_skip_list JSONB;
    v_dates     JSONB;
    v_nums      JSONB;
    v_prev_at   DATE;
    v_prev_bal  NUMERIC;
    v_rec_id    INT;
    v_origin    JSONB;   -- fn_stated_or_offered
BEGIN
    v_nums := finance.fn_resolve_numeric_inputs(p, ARRAY['confirmed_balance']);
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
    p := v_nums->'p';
    -- relative Datumsangabe ("yesterday") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p, ARRAY['reconciliation_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_date := COALESCE(NULLIF(p->>'reconciliation_date', '')::date, core.fn_today());
    -- Korrigierbar vor jedem Write: ohne bestaetigten Saldo staende NULL als Abgleichsstand (und ok:true).
    IF v_confirmed IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The confirmed balance (confirmed_balance) is missing - ask the user for the balance shown by the bank.');
    END IF;
    IF p ? 'user_message' THEN
        v_origin := finance.fn_stated_or_offered(p, v_confirmed, NULLIF(p->>'reconciliation_date', '')::date,
                        jsonb_build_object('account_id', v_account,
                                           'currency', (SELECT a.currency FROM finance.accounts a WHERE a.id = v_account)),
                        finance.fn_account_label_of(v_account));
        IF NOT (v_origin->>'ok')::boolean THEN RETURN v_origin; END IF;
        v_date := COALESCE((v_origin->>'balance_date')::date, v_date);
    END IF;
    -- FOR UPDATE: Saldo-Zeile sperren (Cron parallel Chat) -> Differenz/Korrekturbuchung auf konsistentem Stand.
    PERFORM 1 FROM finance.account_balances WHERE account_id = v_account FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Account % has no balance row.', v_account;
    END IF;

    -- Korrigierbar: Kontotyp / Stichtag in der Zukunft / vor dem letzten Abgleich (eine Adresse mit Batch + Vorschau).
    v_reason := finance.fn_reconcile_blocker(v_account, v_date);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    -- vor dem ersten Write: ein inzwischen ersetztes Angebot bucht nicht (danach gibt es keine Ablehnung mehr)
    IF NOT finance.fn_redeem_offer(v_origin) THEN RETURN finance.fn_offer_replaced(finance.fn_account_label_of(v_account)); END IF;

    SELECT a.currency, a.last_reconciled_at, a.last_reconciled_balance INTO v_currency, v_prev_at, v_prev_bal
    FROM finance.accounts a WHERE a.id = v_account;

    v_confirmed := finance.fn_round_money(v_confirmed, v_currency);
    v_db_bal    := finance.fn_get_balance_as_of(v_account, v_date);
    v_diff      := v_confirmed - v_db_bal;

    UPDATE finance.accounts
    SET last_reconciled_balance = v_confirmed,
        last_reconciled_at      = v_date
    WHERE id = v_account;

    -- Korrekturbuchung nur bei echter Differenz (nativ in Kontowaehrung), am Stichtag
    IF v_diff <> 0 THEN
        INSERT INTO finance.transactions
            (account_id, amount, transaction_date, category, description)
        VALUES (
            v_account,
            v_diff,
            v_date,
            'reconciliation',
            COALESCE(NULLIF(p->>'notes', ''), 'Saldo-Abgleich ' || v_date)
        )
        RETURNING id INTO v_tx_id;
    END IF;

    SELECT balance INTO v_after FROM finance.account_balances WHERE account_id = v_account;

    -- Offene Vorkommen <= Stichtag-10 sind im bestaetigten Saldo enthalten -> Skip (s. Kopf); die Menge liefert
    -- fn_reconcile_open_due (die eine Adresse mit der Karten-Vorschau von tool_reconcile_account).
    -- Die Menge wird einmal berechnet (MATERIALIZED) und speist beide Skip-INSERTs.
    WITH due AS MATERIALIZED (
        SELECT * FROM finance.fn_reconcile_open_due(v_account, v_date) o
        WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p->'keep_open') k
                          WHERE (k->>'recurring_payment_id')::int = o.recurring_payment_id AND (k->>'due_date')::date = o.due_date)),
    ins_r AS (
        INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
        SELECT d.recurring_payment_id, d.due_date FROM due d
        WHERE d.recurring_payment_id IS NOT NULL
        ON CONFLICT (recurring_payment_id, due_date) DO NOTHING
        RETURNING recurring_payment_id, due_date),
    ins_i AS (
        INSERT INTO finance.interest_skips (account_id, period_end)
        SELECT v_account, d.interest_period_end FROM due d
        WHERE d.interest_period_end IS NOT NULL
        ON CONFLICT (account_id, period_end) DO NOTHING
        RETURNING period_end)
    SELECT (SELECT COALESCE(jsonb_agg(jsonb_build_object('recurring_payment_id', r.recurring_payment_id, 'due_date', r.due_date)),
                            '[]'::jsonb) FROM ins_r r)
        || (SELECT COALESCE(jsonb_agg(jsonb_build_object('interest_period_end', i.period_end)), '[]'::jsonb) FROM ins_i i)
    INTO v_skip_list;
    v_skipped := jsonb_array_length(v_skip_list);

    INSERT INTO finance.reconciliations (account_id, reconciled_at, confirmed_balance, prev_last_reconciled_at,
                                         prev_last_reconciled_balance, prev_known, skipped, reconciliation_tx_id, value_origin)
    VALUES (v_account, v_date, v_confirmed, v_prev_at, v_prev_bal, true, v_skip_list, v_tx_id,
            v_origin->>'value_origin')
    RETURNING id INTO v_rec_id;

    RETURN jsonb_build_object(
        'ok',                   true,
        'db_balance_before',    v_db_bal,
        'confirmed_balance',    v_confirmed,
        'difference',           v_diff,
        'reconciliation_tx_id', v_tx_id,
        'currency',             v_currency,
        'balance_after',        v_after,
        'skipped_occurrences',  v_skipped,
        'skipped',              v_skip_list,
        'effective',            (v_nums->'resolved') || (v_dates->'resolved') || jsonb_build_object('reconciliation_date', v_date),
        'reconciliation_id',    v_rec_id
    );
END;
$$;
