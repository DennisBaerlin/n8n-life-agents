-- ============================================================
-- fn_reconcile_accounts_preview (READ-ONLY)
--   Batch-Vorschau fuer tool_reconcile_accounts_batch: loest jeden Konto-Namen
--   auf, liest den DB-Saldo zum Stichtag (fn_get_balance_as_of; reconciliation_date, Default heute) + Waehrung und
--   berechnet die Differenz zum auf die Waehrungseinheit gerundeten bestaetigten Saldo. Dieselben
--   Ablehnungen wie die Buchung (doppeltes Konto, finance.fn_reconcile_blocker) -> Vorschau = Buchung.
--   Eingabe jsonb: { accounts: [{account_name, confirmed_balance, reconciliation_date?, notes? (ignoriert)}, ...],
--     chat_id?, user_message? (Auftrag des Werkzeugs: jeder Stand und Stichtag steht darin oder gleicht dem Angebot eines
--     Dokuments an das Konto, finance.fn_stated_or_offered, wie fn_reconcile_accounts; ohne genannten Tag gilt der Tag
--     des Angebots) }. Zeilen tragen confirmed_value (Kartenwert, mit user_message samt Herkunft der Zeile,
--     finance.fn_ui_value_origin mit dem Stichtag der Zeile, wie auf der Einzel-Karte).
--   Rueckgabe:
--     - bei 0/>1 Treffer oder leerer Liste: { ok:false, reason, candidates? }  (Tool -> Build-ToolError)
--     - sonst: { ok:true, n, rows:[{account_id, name, label (mit Konto-Zeichen), currency, db_balance, confirmed, diff, reconciliation_date
--       (aufgeloester Stichtag; relativ wie "yesterday" erlaubt, core.fn_resolve_input_dates), skip_count, skip_until}] }
--       skip_until = spaeteste Faelligkeit der Termine, die der Abgleich als erledigt markiert (null ohne)
--       Feldnamen vs. fn_reconcile_accounts: name = account_name, db_balance = db_balance_before, confirmed =
--       confirmed_balance, diff = difference.
--   Read-only -> baut die eine Approval-Summary, bevor geschrieben wird (CQRS-Read-Seite).
--   Form-Guards (accounts nicht leeres Array, confirmed_balance schlichte Zahl) als {ok:false} statt
--     Cast-RAISE — die Eingabe kommt vom Modell (Spiegel der Guards in fn_reconcile_accounts).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_reconcile_accounts_preview(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_acct  JSONB;
    v_id    INT;
    v_skip_n     INT;
    v_skip_until TEXT;
    v_hit   INT;
    v_cand  JSONB;
    v_bal   NUMERIC;
    v_cur   TEXT;
    v_conf  NUMERIC;
    v_date  DATE;
    v_reason TEXT;
    v_rows  JSONB := '[]'::jsonb;
    v_dates JSONB;
    v_origin   JSONB;
    v_missing  JSONB := '[]'::jsonb;
BEGIN
    IF jsonb_typeof(p->'accounts') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'accounts') = 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'No accounts provided to reconcile (accounts must be a JSON array).');
    END IF;

    FOR v_acct IN SELECT * FROM jsonb_array_elements(p->'accounts') LOOP
        IF COALESCE(v_acct->>'confirmed_balance', '') !~ '^\s*[+-]?[0-9]+(\.[0-9]+)?\s*$' THEN
            RETURN jsonb_build_object('ok', false, 'reason', format(
                'confirmed_balance for %L must be a plain number like 1234.56, got %L',
                v_acct->>'account_name', v_acct->>'confirmed_balance'));
        END IF;

        -- Stichtag je Zeile wie fn_reconcile_accounts: ISO oder relativ -> ISO, leer = heute (Haushalts-Zeitzone)
        v_dates := core.fn_resolve_input_dates(v_acct, ARRAY['reconciliation_date']);
        IF NOT (v_dates->>'ok')::boolean THEN
            RETURN v_dates || jsonb_build_object('reason', format('Account %L: %s',
                v_acct->>'account_name', v_dates->>'reason'));
        END IF;
        SELECT id, hit_count, candidates INTO v_id, v_hit, v_cand
        FROM finance.fn_resolve_account(v_acct->>'account_name');

        IF v_hit <> 1 THEN
            RETURN jsonb_build_object(
                'ok', false,
                'reason', format('Account %L resolves to %s matches. Ask the user which exact account.',
                                 v_acct->>'account_name', v_hit),
                'candidates', v_cand);
        END IF;

        -- Dieselben Ablehnungen wie die Buchung (Pass 1 von fn_reconcile_accounts) + Saldo zum Stichtag.
        IF v_rows @> jsonb_build_array(jsonb_build_object('account_id', v_id)) THEN
            RETURN jsonb_build_object('ok', false, 'reason', format(
                'Account %L is listed more than once; reconcile each account once per batch.', v_acct->>'account_name'));
        END IF;
        SELECT a.currency INTO v_cur FROM finance.accounts a WHERE a.id = v_id;
        -- vor dem Blocker: ein Angebot traegt den Stichtag; sammeln statt abbrechen (eine Rueckfrage, fn_unstated_values)
        v_origin := finance.fn_stated_or_offered(p, (v_acct->>'confirmed_balance')::numeric,
                        NULLIF(v_dates->'p'->>'reconciliation_date', '')::date,
                        jsonb_build_object('account_id', v_id, 'currency', v_cur), v_acct->>'account_name');
        IF NOT (v_origin->>'ok')::boolean THEN v_missing := v_missing || v_origin; CONTINUE; END IF;
        v_date := COALESCE((v_origin->>'balance_date')::date, NULLIF(v_dates->'p'->>'reconciliation_date', '')::date, core.fn_today());
        v_reason := finance.fn_reconcile_blocker(v_id, v_date);
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_reason);
        END IF;
        v_bal  := finance.fn_get_balance_as_of(v_id, v_date);
        v_conf := finance.fn_round_money((v_acct->>'confirmed_balance')::numeric, v_cur);

        -- offene Vorkommen, die der Abgleich als erledigt markiert (dieselbe Menge wie fn_reconcile_account), ein Durchlauf
        SELECT count(*)::int, to_char(max(COALESCE(o.due_date, o.interest_period_end)), 'YYYY-MM-DD')
          INTO v_skip_n, v_skip_until FROM finance.fn_reconcile_open_due(v_id, v_date) o;
        v_rows := v_rows || jsonb_build_array(jsonb_build_object(
            'account_id', v_id,
            'name',       v_acct->>'account_name',
            'label',      finance.fn_account_label_of(v_id),
            'currency',   v_cur,
            'db_balance', v_bal,
            'confirmed',  v_conf,
            'diff',       v_conf - v_bal,
            'reconciliation_date', to_char(v_date, 'YYYY-MM-DD'),
            'confirmed_value', finance.fn_ui_value_origin(core.fn_ui_money(v_conf, v_cur),
                                   v_origin->>'value_origin', v_date),
            'skip_count', v_skip_n,
            -- spaetester Termin dieser Menge -> die Karte nennt ein Datum statt "10 Tage vor"
            'skip_until', v_skip_until));
    END LOOP;
    IF jsonb_array_length(v_missing) > 0 THEN RETURN finance.fn_unstated_values(v_missing); END IF;

    RETURN jsonb_build_object('ok', true, 'n', jsonb_array_length(v_rows), 'rows', v_rows);
END;
$$;
