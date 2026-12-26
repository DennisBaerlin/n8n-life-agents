-- ============================================================
-- fn_reconcile_accounts (ATOMIC BATCH WRITE)
--   Gleicht mehrere Konten in einer Transaktion ab (alles-oder-nichts): ein HITL-Gate
--   im Tool deckt den ganzen Batch ab (analog Multi-Leg = ein logischer Write).
--   Eingabe jsonb: { accounts: [{account_name, confirmed_balance, reconciliation_date?, notes?}, ...], chat_id?, user_message? }
--   Mit user_message (Auftrag des Werkzeugs) prueft Pass 1 jeden Stand und Stichtag gegen Nachricht und Angebot an das
--   Konto (finance.fn_stated_or_offered; ohne genannten Tag gilt der Tag des Angebots, fuer Blocker und Buchung;
--   {ok:false, code:'balance_not_stated'|'date_not_stated', account_name, account_names = alle so fehlenden Konten,
--   finance.fn_unstated_values}), Pass 2 reicht chat_id und user_message an fn_reconcile_account weiter (erneute
--   Pruefung, Einloesen des Angebots, Herkunft je Zeile).
--   Zwei Paesse fuer echte Atomaritaet:
--     Pass 1: alle Namen aufloesen. Faellt einer (0/>1) -> RETURN {ok:false} bevor irgendetwas
--             geschrieben wurde (RETURN ohne RAISE committed den bisherigen TX-Stand -> ein
--             Schreiben-dann-Abbrechen waere ein Teilzustand; darum vor dem ersten Write pruefen).
--     Pass 2: je Konto an finance.fn_reconcile_account delegieren -> eine Quelle der Reconcile-Logik.
--             Ein RAISE dort (echte Ausnahme) rollt die ganze TX zurueck.
--   Eingaben kommen vom Modell -> Form-Guards in Pass 1 als {ok:false} statt Cast-RAISE (Absturz +
--     Owner-Alert): accounts muss ein nicht leeres Array sein, confirmed_balance eine Zahl (Geld-Regel von fn_parse_numeric_or_null),
--     reconciliation_date ISO oder relativ ("yesterday"; core.fn_resolve_input_dates je Zeile, leer = heute).
--     effective.accounts = die Liste mit aufgeloestem Stichtag (der Gate-Write mischt sie ueber die Roh-Liste ->
--     Karte und Abgleich zeigen denselben Tag).
--   Pass 1 lehnt zusaetzlich ein doppeltes Konto im Batch und die Gruende aus
--     finance.fn_reconcile_blocker ab (Depot-/Kreditkonto, Stichtag Zukunft / vor letztem Abgleich) -- identisch
--     mit fn_reconcile_accounts_preview -> Vorschau = Buchung.
--   Rueckgabe: { ok:false, reason (+ account_name bei Pass-2-Ablehnung, + code:'invalid_date' bei unlesbarem Datum) }
--              | { ok:true, count,
--              results:[{ok, account_id, account_name, currency, db_balance_before, confirmed_balance, difference,
--              reconciliation_tx_id, balance_after, skipped_occurrences, skipped, effective}],
--              effective:{accounts} }
--   Seiteneffekte: die von fn_reconcile_account je Konto (Korrekturbuchung, last_reconciled_*, Skips).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_reconcile_accounts(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_acct    JSONB;
    v_num     NUMERIC;
    v_id      INT;
    v_hit     INT;
    v_one     JSONB;
    v_resolved JSONB := '[]'::jsonb;   -- [{account_id, confirmed_balance, reconciliation_date, notes, account_name}]
    v_results JSONB := '[]'::jsonb;
    v_reason  TEXT;
    v_reject  JSONB;
    v_dates   JSONB;
    v_eff     JSONB := '[]'::jsonb;   -- accounts mit aufgeloestem Stichtag (effective -> der Write nach der Karte)
    v_origin   JSONB;
    v_missing  JSONB := '[]'::jsonb;
BEGIN
    IF jsonb_typeof(p->'accounts') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'accounts') = 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'No accounts provided to reconcile (accounts must be a JSON array).');
    END IF;

    -- Pass 1: alles aufloesen + Form pruefen, nichts schreiben.
    FOR v_acct IN SELECT * FROM jsonb_array_elements(p->'accounts') LOOP
        -- clone-lint: ok nur der Durchlauf wie in der Vorschau, das Lesen der Zeile liegt in fn_reconcile_row
        -- Saldo und Stichtag der Zeile gelesen (fn_reconcile_row); leerer Stichtag = heute (Haushalts-Zeitzone).
        -- Beides geht ueber effective.accounts fest in den Write nach der Karte.
        v_dates := finance.fn_reconcile_row(v_acct);
        IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
        v_num := (v_dates->'p'->'confirmed_balance')::numeric;
        SELECT id, hit_count INTO v_id, v_hit
        FROM finance.fn_resolve_account(v_acct->>'account_name');

        IF v_hit <> 1 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', format('Account %L resolves to %s matches.', v_acct->>'account_name', v_hit));
        END IF;

        -- Ein Konto nur einmal je Batch (sonst wiche die Vorschau -- je Zeile gegen den DB-Stand --
        -- von der Buchung ab, die nacheinander korrigiert); Kontotyp/Stichtag wie im Einzel-Abgleich.
        IF v_resolved @> jsonb_build_array(jsonb_build_object('account_id', v_id)) THEN
            RETURN jsonb_build_object('ok', false, 'reason', format(
                'Account %L is listed more than once; reconcile each account once per batch.', v_acct->>'account_name'));
        END IF;
        -- Herkunft wie Vorschau und Einzel-Abgleich (eine Adresse), vor dem Blocker: ein Angebot traegt den Stichtag
        v_origin := finance.fn_stated_or_offered(p, v_num,
                        NULLIF(v_dates->'p'->>'reconciliation_date', '')::date,
                        jsonb_build_object('account_id', v_id, 'currency', (SELECT a.currency FROM finance.accounts a WHERE a.id = v_id)),
                        v_acct->>'account_name');
        IF NOT (v_origin->>'ok')::boolean THEN v_missing := v_missing || v_origin; CONTINUE; END IF;
        v_acct := (v_dates->'p') || jsonb_build_object('reconciliation_date', to_char(COALESCE((v_origin->>'balance_date')::date,
                      NULLIF(v_dates->'p'->>'reconciliation_date', '')::date, core.fn_today()), 'YYYY-MM-DD'));
        v_eff := v_eff || jsonb_build_array(v_acct);
        v_reason := finance.fn_reconcile_blocker(v_id, (v_acct->>'reconciliation_date')::date);
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_reason);
        END IF;

        v_resolved := v_resolved || jsonb_build_array(jsonb_build_object(
            'account_id',          v_id,
            'account_name',        v_acct->>'account_name',
            'confirmed_balance',   v_num,
            'reconciliation_date', v_acct->>'reconciliation_date',
            'notes',               v_acct->>'notes'));
    END LOOP;
    IF jsonb_array_length(v_missing) > 0 THEN RETURN finance.fn_unstated_values(v_missing); END IF;

    -- Pass 2: jetzt schreiben. Pass 1 hat gegen den Altstand geprueft; ein Konto kann sich seitdem geaendert haben
    -- -> eine Ablehnung hier rollt den ganzen Stapel zurueck (Block-Savepoint,
    -- Sentinel LA002, Muster fn_create_recurring_transfer) und kommt als {ok:false, reason, account_name} zurueck,
    -- kein Teilzustand und kein Owner-Alarm. Echte Exceptions der delegierten fn werden nicht abgefangen.
    BEGIN
        FOR v_acct IN SELECT * FROM jsonb_array_elements(v_resolved) LOOP
            -- chat_id + user_message weiter: fn_reconcile_account prueft erneut, loest das Angebot ein, setzt value_origin
            SELECT finance.fn_reconcile_account(jsonb_build_object(
                'account_id',          (v_acct->>'account_id')::int,
                'confirmed_balance',   v_acct->'confirmed_balance',
                'reconciliation_date', v_acct->>'reconciliation_date',
                'notes',               v_acct->>'notes'
            ) || CASE WHEN p ? 'user_message' THEN jsonb_build_object('user_message', p->>'user_message', 'chat_id', p->>'chat_id')
                      ELSE '{}'::jsonb END) INTO v_one;
            IF (v_one->>'ok')::boolean IS DISTINCT FROM true THEN
                v_reject := jsonb_build_object('ok', false, 'account_name', v_acct->>'account_name',
                    'reason', 'Account "' || (v_acct->>'account_name') || '": ' || COALESCE(v_one->>'reason', 'rejected')
                              || ' - nothing was saved for the whole batch.');
                RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'reconcile batch rolled back';
            END IF;

            v_results := v_results || jsonb_build_array(
                v_one || jsonb_build_object('account_id', (v_acct->>'account_id')::int,
                                            'account_name', v_acct->>'account_name'));
        END LOOP;
    EXCEPTION WHEN SQLSTATE 'LA002' THEN
        RETURN v_reject;
    END;

    RETURN jsonb_build_object('ok', true, 'count', jsonb_array_length(v_results), 'results', v_results,
        'effective', jsonb_build_object('accounts', v_eff));
END;
$$;

-- ============================================================
-- fn_reconcile_row (READ HELPER, Hilfs-fn von fn_reconcile_accounts und fn_reconcile_accounts_preview) -- eine Zeile der Saldo-Liste lesen
--   Saldo nach der Geld-Regel ("200.000" = 200000, fn_parse_numeric_or_null), Stichtag ISO oder relativ ("yesterday") -> ISO.
--   Eingabe: p {account_name, confirmed_balance, reconciliation_date?, ...}.
--   Rueckgabe: {ok:true, p:<Zeile mit JSON-Zahl und ISO-Tag>, resolved} | {ok:false, reason, code?} mit dem Kontonamen.
--   Tests: tests/db/finance/test_fn_reconcile_accounts.sql, test_money_input_contract.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_reconcile_row(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_num   NUMERIC := finance.fn_parse_numeric_or_null(p, 'confirmed_balance', true);
    v_dates JSONB;
BEGIN
    IF v_num IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', format(
            'confirmed_balance for %L must be a plain number like 1234.56, got %L', p->>'account_name', p->>'confirmed_balance'));
    END IF;
    v_dates := core.fn_resolve_input_dates(p || jsonb_build_object('confirmed_balance', v_num), ARRAY['reconciliation_date']);
    IF NOT (v_dates->>'ok')::boolean THEN
        RETURN v_dates || jsonb_build_object('reason', format('Account %L: %s', p->>'account_name', v_dates->>'reason'));
    END IF;
    RETURN v_dates;
END;
$$;
