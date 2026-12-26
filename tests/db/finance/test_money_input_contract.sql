-- tests/db/finance/test_money_input_contract.sql
-- Geld-Eingaben je Werkzeug: "200.000" als Text ist 200000, auf der Karte (Probelauf) wie in der Datenbank.
--   (1) Je Write-fn eines Werkzeugs mit Geldfeld: core.fn_dry_run nennt den gelesenen Wert dort, wo die Karte ihn liest (effective.<Feld>
--       bzw. das genannte Ergebnis-Feld), und der echte Write (Payload || effective, wie New-FnWriteGate) speichert dieselbe Zahl.
--       Auch der Write mit dem Rohtext allein speichert sie (Aufrufer ohne Karte).
--   (2) Unlesbares ("ca. 200") lehnt jede dieser fns ab, nie "nicht genannt" oder ein geratener Wert.
--   (3) Waechter: keine finance-fn liest ein Geldfeld eines Payloads per Cast, sondern ueber fn_parse_numeric_or_null.
BEGIN;

CREATE FUNCTION pg_temp.need(p_label text, r jsonb) RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Setup [%]: %', p_label, r; END IF;
    RETURN r;
END $f$;

CREATE TEMP TABLE mic_fail (msg text) ON COMMIT DROP;   -- alle Abweichungen auf einmal nennen

-- p_card: Pfad des Kartenwerts im Ergebnis des Probelaufs (NULL = die Karte liest ihn woanders); p_sql: liest den gespeicherten Wert ($1 = Ergebnis des Writes)
CREATE FUNCTION pg_temp.chk_one(p_fn text, p_key text, p jsonb, p_card text[], p_sql text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE
    v_fn  regprocedure := ('finance.' || p_fn || '(jsonb)')::regprocedure;
    v_dry jsonb; v_r jsonb; v_db numeric; v_in jsonb;
BEGIN
    p := p || jsonb_build_object(p_key, '200.000');
    v_dry := core.fn_dry_run(v_fn, p);
    IF (v_dry->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [% %] Probelauf: %', p_fn, p_key, v_dry; END IF;
    IF p_card IS NOT NULL AND (jsonb_typeof(v_dry #> p_card) IS DISTINCT FROM 'number' OR abs((v_dry #>> p_card)::numeric) <> 200000) THEN
        RAISE EXCEPTION 'FAIL [% %] Karte zeigt % statt 200000: %', p_fn, p_key, v_dry #> p_card, v_dry; END IF;
    FOREACH v_in IN ARRAY ARRAY[p || COALESCE(v_dry->'effective', '{}'::jsonb), p] LOOP
        BEGIN
            EXECUTE format('SELECT finance.%I($1)', p_fn) INTO v_r USING v_in;
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [% %] Write: %', p_fn, p_key, v_r; END IF;
            EXECUTE p_sql INTO v_db USING v_r;
            IF v_db IS DISTINCT FROM 200000 THEN RAISE EXCEPTION 'FAIL [% %] gespeichert % statt 200000 (Payload %): %', p_fn, p_key, v_db, v_in, v_r; END IF;
            RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'zurueck';
        EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;
    END LOOP;
    EXECUTE format('SELECT finance.%I($1)', p_fn) INTO v_r USING p || jsonb_build_object(p_key, 'ca. 200');
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [% %] "ca. 200" angenommen: %', p_fn, p_key, v_r; END IF;
END $f$;

CREATE FUNCTION pg_temp.chk(p_fn text, p_key text, p jsonb, p_card text[], p_sql text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
    PERFORM pg_temp.chk_one(p_fn, p_key, p, p_card, p_sql);
EXCEPTION WHEN OTHERS THEN INSERT INTO mic_fail VALUES (left(SQLERRM, 400));
END $f$;

DO $$
DECLARE
    t DATE := core.fn_today();
    g INT; g2 INT; tg INT; d INT; per TEXT := '__mic_p'; h INT; loan INT; loan2 INT; goal INT; r JSONB; rp INT; re INT; pen INT; ins INT;
    tx CONSTANT TEXT := 'SELECT abs(amount) FROM finance.transactions WHERE id = ($1->>''%s'')::int';
    rpq CONSTANT TEXT := 'SELECT abs(amount) FROM finance.recurring_payments ORDER BY id DESC LIMIT 1';
BEGIN
    INSERT INTO agent.persons (person_id, full_name, role) VALUES (per, 'Person Muster', 'partner');
    INSERT INTO finance.accounts (name, account_type) VALUES ('__mic Giro', 'cash') RETURNING id INTO g;
    INSERT INTO finance.accounts (name, account_type) VALUES ('__mic Zweit', 'cash') RETURNING id INTO g2;
    INSERT INTO finance.accounts (name, account_type) VALUES ('__mic Tagesgeld', 'cash') RETURNING id INTO tg;
    INSERT INTO finance.accounts (name, account_type, settlement_account_id) VALUES ('__mic Depot', 'stocks_depot', g) RETURNING id INTO d;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category)
        SELECT x, 5000000, t - 400, 'other' FROM unnest(ARRAY[g, tg]) x;

    -- Konten und Buchungen
    PERFORM pg_temp.chk('fn_create_account', 'opening_balance', '{"name":"__mic Neu","account_type":"cash"}', '{effective,opening_balance}',
        'SELECT balance FROM finance.account_balances WHERE account_id = ($1->>''account_id'')::int');
    PERFORM pg_temp.chk('fn_set_account', 'min_balance', jsonb_build_object('account_id', g), '{min_balance}', format('SELECT min_balance FROM finance.accounts WHERE id = %s', g));
    PERFORM pg_temp.chk('fn_set_account', 'everyday_amount', jsonb_build_object('account_id', g), '{everyday_monthly}', format('SELECT ($1->>''everyday_monthly'')::numeric', g));
    PERFORM pg_temp.chk('fn_book_transaction', 'amount', jsonb_build_object('account_id', g, 'direction', 'outflow', 'category', 'other', 'description', 'x', 'transaction_date', t),
        '{effective,amount}', format(tx, 'tx_id'));
    PERFORM pg_temp.chk('fn_book_transfer', 'amount', jsonb_build_object('from_account_id', g, 'to_account_id', g2), '{effective,amount}',
        format('SELECT balance FROM finance.account_balances WHERE account_id = %s', g2));
    PERFORM pg_temp.chk('fn_reconcile_account', 'confirmed_balance', jsonb_build_object('account_id', g), '{effective,confirmed_balance}',
        format('SELECT balance FROM finance.account_balances WHERE account_id = %s', g));

    -- Wiederkehrendes
    PERFORM pg_temp.chk('fn_create_recurring_payment', 'amount', jsonb_build_object('name', '__mic Miete', 'account_id', g, 'direction', 'expense',
        'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', t + 5), '{effective,amount}', rpq);
    PERFORM pg_temp.chk('fn_create_recurring_transfer', 'amount', jsonb_build_object('name', '__mic DA', 'from_account_id', g, 'to_account_id', g2,
        'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', t + 5), '{effective,amount}', rpq);
    PERFORM pg_temp.need('rp', finance.fn_create_recurring_payment(jsonb_build_object('name', '__mic Strom', 'account_id', g, 'direction', 'expense', 'amount', 50,
        'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', t)));
    SELECT max(id) INTO rp FROM finance.recurring_payments;
    PERFORM pg_temp.chk('fn_set_recurring_payment', 'amount', jsonb_build_object('recurring_payment_id', rp, 'valid_from', t + 40), '{effective,amount}', rpq);
    PERFORM pg_temp.chk('fn_book_recurring_occurrence', 'amount', jsonb_build_object('recurring_payment_id', rp, 'due_date', t), '{effective,amount}', format(tx, 'transaction_id'));

    -- Sparziel, Zuordnung, Umbuchung, Sparplan
    PERFORM pg_temp.chk('fn_create_savings_goal', 'target_amount', jsonb_build_object('name', '__mic Ziel A', 'goal_type', 'other', 'target_date', t + 700, 'account_id', g, 'reserve_account_id', tg), '{effective,target_amount}',
        'SELECT target_amount FROM finance.savings_goals ORDER BY id DESC LIMIT 1');
    INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('__mic Ziel', 900000, t + 400) RETURNING id INTO goal;
    PERFORM pg_temp.chk('fn_set_savings_goal', 'target_amount', jsonb_build_object('goal_id', goal), '{effective,target_amount}',
        format('SELECT target_amount FROM finance.savings_goals WHERE id = %s', goal));
    PERFORM pg_temp.chk('fn_book_savings_reservation', 'amount', jsonb_build_object('savings_goal_id', goal, 'account_id', tg), '{effective,amount}',
        format('SELECT share_native FROM finance.savings_goal_account_share WHERE goal_id = %s AND account_id = %s', goal, tg));
    PERFORM pg_temp.chk('fn_book_savings_goal_transfer', 'amount', jsonb_build_object('savings_goal_id', goal, 'from_account_name', '__mic Giro',
        'to_account_name', '__mic Tagesgeld', 'direction', 'deposit'), '{effective,amount}',
        format('SELECT share_native FROM finance.savings_goal_account_share WHERE goal_id = %s AND account_id = %s', goal, tg));
    PERFORM pg_temp.chk('fn_create_savings_plan', 'amount', jsonb_build_object('name', '__mic Plan A', 'depot_name', '__mic Depot', 'symbol', 'MICA', 'isin', 'IE00B4L5Y983',
        'security_name', 'Muster ETF', 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', t + 5), '{effective,amount}', rpq);
    PERFORM pg_temp.need('sp', finance.fn_create_savings_plan(jsonb_build_object('name', '__mic Plan', 'depot_name', '__mic Depot', 'symbol', 'MICB', 'isin', 'IE00B4L5Y983',
        'security_name', 'Muster ETF', 'amount', 100, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', t)));
    PERFORM pg_temp.need('sp2', finance.fn_create_savings_plan(jsonb_build_object('name', '__mic Plan Z', 'depot_name', '__mic Depot', 'symbol', 'MICZ', 'isin', 'IE00B5BMR087',
        'security_name', 'Muster ETF Z', 'amount', 100, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', t + 5)));
    PERFORM pg_temp.chk('fn_set_savings_plan', 'new_amount', jsonb_build_object('savings_plan_name', '__mic Plan Z', 'valid_from', t + 40), '{effective,new_amount}', rpq);
    PERFORM pg_temp.chk('fn_book_savings_plan_execution', 'order_fee', '{"savings_plan_name":"__mic Plan","shares":"1","price_per_share":"100"}', '{effective,order_fee}',
        'SELECT order_fee FROM finance.transactions WHERE id = ($1->>''buy_tx_id'')::int');

    -- Depot
    PERFORM pg_temp.chk('fn_book_stock_buy', 'cost_basis_total', jsonb_build_object('price_currency_confirmed', true, 'depot_id', d, 'settlement_id', g, 'symbol', 'MICC', 'isin', 'US0378331005', 'name', 'Muster AG',
        'asset_class', 'stock', 'shares', '10'), '{effective,cost_basis_total}', 'SELECT abs(($1->>''settlement_change'')::numeric)');
    PERFORM pg_temp.chk('fn_book_stock_buy', 'order_fee', jsonb_build_object('price_currency_confirmed', true, 'depot_id', d, 'settlement_id', g, 'symbol', 'MICC', 'isin', 'US0378331005', 'name', 'Muster AG',
        'asset_class', 'stock', 'shares', '10', 'price_per_share', '5'), '{effective,order_fee}', 'SELECT order_fee FROM finance.transactions WHERE id = ($1->>''buy_tx_id'')::int');
    h := (pg_temp.need('buy', finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed', true, 'depot_id', d, 'settlement_id', g, 'symbol', 'MICC', 'isin', 'US0378331005', 'name', 'Muster AG',
        'asset_class', 'stock', 'shares', 10, 'price_per_share', 100, 'transaction_date', t - 10)))->>'holding_id')::int;
    PERFORM pg_temp.chk('fn_book_stock_sell', 'total_credited', jsonb_build_object('price_currency_confirmed', true, 'settlement_id', g, 'holding_id', h, 'shares', '5'), '{effective,total_credited}',
        'SELECT abs(($1->>''settlement_change'')::numeric)');
    PERFORM pg_temp.chk('fn_book_dividend', 'amount', jsonb_build_object('account_id', g, 'holding_id', h, 'transaction_date', t), '{effective,amount}', format(tx, 'transaction_id'));

    -- Immobilie, Vorsorge, Versicherung
    PERFORM pg_temp.chk('fn_create_real_estate', 'current_value', '{"name":"__mic Haus A"}', '{effective,current_value}', 'SELECT current_value FROM finance.real_estate ORDER BY id DESC LIMIT 1');
    re := (pg_temp.need('re', finance.fn_create_real_estate('{"name":"__mic Haus","current_value":100000}'))->>'real_estate_id')::int;
    PERFORM pg_temp.chk('fn_set_real_estate', 'current_value', jsonb_build_object('real_estate_id', re), '{effective,current_value}', format('SELECT current_value FROM finance.real_estate WHERE id = %s', re));
    PERFORM pg_temp.chk('fn_sell_real_estate', 'sale_price', jsonb_build_object('real_estate_name', '__mic Haus', 'proceeds_account_id', g2), '{effective,sale_price}',
        format('SELECT balance FROM finance.account_balances WHERE account_id = %s', g2));
    PERFORM pg_temp.chk('fn_create_pension', 'current_value', jsonb_build_object('name', '__mic Rente A', 'pension_type', 'private', 'owner_person_id', per), '{effective,current_value}',
        'SELECT current_value FROM finance.pension ORDER BY id DESC LIMIT 1');
    PERFORM pg_temp.need('pen', finance.fn_create_pension(jsonb_build_object('name', '__mic Rente', 'pension_type', 'private', 'owner_person_id', per, 'current_value', 1000)));
    SELECT max(id) INTO pen FROM finance.pension;
    PERFORM pg_temp.chk('fn_set_pension', 'current_value', jsonb_build_object('pension_id', pen), '{effective,current_value}', format('SELECT current_value FROM finance.pension WHERE id = %s', pen));
    PERFORM pg_temp.chk('fn_create_insurance', 'coverage_amount', '{"name":"__mic Haftpflicht","insurance_type":"liability"}', '{effective,coverage_amount}',
        'SELECT coverage_amount FROM finance.insurances ORDER BY id DESC LIMIT 1');
    PERFORM pg_temp.need('ins', finance.fn_create_insurance('{"name":"__mic Hausrat","insurance_type":"household"}'));
    SELECT max(id) INTO ins FROM finance.insurances;
    PERFORM pg_temp.chk('fn_set_insurance', 'coverage_amount', jsonb_build_object('insurance_id', ins), NULL, format('SELECT coverage_amount FROM finance.insurances WHERE id = %s', ins));

    -- die Karte von set_insurance liest die Summe aus fn_insurance_fields (Knoten Preview Rate)
    IF (finance.fn_insurance_fields('{"coverage_amount":"200.000"}')->>'coverage_amount')::numeric IS DISTINCT FROM 200000 THEN
        RAISE EXCEPTION 'FAIL [fn_insurance_fields coverage_amount]'; END IF;

    -- Kredit
    PERFORM pg_temp.chk('fn_create_loan', 'original_amount', jsonb_build_object('name', '__mic Kredit A', 'lender', 'Musterbank', 'interest_rate', '2,5', 'monthly_annuity', 900,
        'debit_account_id', g, 'first_payment_date', t + 5, 'disbursement_date', t), '{effective,original_amount}', 'SELECT original_amount FROM finance.loans ORDER BY id DESC LIMIT 1');
    PERFORM pg_temp.need('loan', finance.fn_create_loan(jsonb_build_object('name', '__mic Kredit', 'lender', 'Musterbank', 'interest_rate', 2.5, 'monthly_annuity', 900,
        'original_amount', 150000, 'debit_account_id', g, 'first_payment_date', t + 5, 'disbursement_date', t)));
    SELECT max(id) INTO loan FROM finance.loans;
    PERFORM pg_temp.need('loan2', finance.fn_create_loan(jsonb_build_object('name', '__mic Kredit B', 'lender', 'Musterbank', 'interest_rate', 2.5, 'monthly_annuity', 9000,
        'original_amount', 850000, 'debit_account_id', g, 'first_payment_date', t + 5, 'disbursement_date', t)));
    SELECT max(id) INTO loan2 FROM finance.loans;
    -- laufender Kredit ohne Auszahlungs-Buchung: nur dort ist die Kreditsumme aenderbar
    PERFORM pg_temp.need('loan3', finance.fn_create_loan(jsonb_build_object('name', '__mic Kredit C', 'lender', 'Musterbank', 'interest_rate', 2.5, 'monthly_annuity', 900,
        'original_amount', 150000, 'current_balance', 100000, 'debit_account_id', g, 'first_payment_date', t + 5)));
    PERFORM pg_temp.chk('fn_set_loan', 'original_amount', jsonb_build_object('loan_id', (SELECT max(id) FROM finance.loans)), '{effective,original_amount}', 'SELECT original_amount FROM finance.loans ORDER BY id DESC LIMIT 1');
    PERFORM pg_temp.chk('fn_settle_loan', 'settlement_amount', jsonb_build_object('loan_name', '__mic Kredit', 'debit_account_id', g), '{effective,settlement_amount}', format(tx, 'settlement_tx_id'));

    PERFORM pg_temp.chk('fn_book_loan_payment', 'payment_amount', (SELECT jsonb_build_object('loan_id', id, 'loan_account_id', loan_account_id, 'debit_account_id', g,
        'payment_date', t) FROM finance.loans WHERE id = loan2), '{effective,payment_amount}', format(tx, 'loan_payment_tx_id'));

    -- Saldo-Liste: Vorschau (Karte) und Write lesen den Saldo gleich
    r := finance.fn_reconcile_accounts_preview('{"accounts":[{"account_name":"__mic Zweit","confirmed_balance":"200.000"}]}');
    IF (r #>> '{rows,0,confirmed}')::numeric IS DISTINCT FROM 200000 THEN RAISE EXCEPTION 'FAIL [Saldo-Liste Karte]: %', r; END IF;
    r := core.fn_dry_run('finance.fn_reconcile_accounts(jsonb)'::regprocedure, '{"accounts":[{"account_name":"__mic Zweit","confirmed_balance":"200.000"}]}');
    PERFORM pg_temp.need('Saldo-Liste', finance.fn_reconcile_accounts('{"accounts":[{"account_name":"__mic Zweit","confirmed_balance":"200.000"}]}'::jsonb || COALESCE(r->'effective', '{}'::jsonb)));
    IF (SELECT balance FROM finance.account_balances WHERE account_id = g2) IS DISTINCT FROM 200000 THEN RAISE EXCEPTION 'FAIL [Saldo-Liste Write]: %', r; END IF;

    IF EXISTS (SELECT 1 FROM mic_fail) THEN RAISE EXCEPTION 'FAIL Geld-Vertrag: %', (SELECT string_agg(msg, E'\n') FROM mic_fail); END IF;
    RAISE NOTICE 'PASS Geld-Vertrag [Karte = gespeicherter Wert = 200000, Unlesbares abgelehnt]';
END $$;

-- Waechter: ein Geldfeld eines Payloads (p, eine Zeile, ein Kauf) nie per Cast lesen, "200.000" waere sonst 200.
-- Ausgenommen sind fns, deren Eingabe keine Texte eines Menschen oder Modells traegt: gerechnete Zeilen und der Datei-Leser.
DO $$
DECLARE
    v_bad TEXT;
BEGIN
    SELECT string_agg(DISTINCT p.proname || '.' || m[1], ', ') INTO v_bad
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace,
           LATERAL regexp_matches(p.prosrc, '\m(?:p|v_acct|v_row|v_lot)\s*->>\s*''(amount|actual_amount|new_amount|from_amount|to_amount|payment_amount|principal_amount'
             || '|settlement_amount|original_amount|current_balance|monthly_annuity|current_value|contribution_amount|guaranteed_monthly_pension|target_amount'
             || '|monthly_savings_rate|already_saved|confirmed_balance|sale_price|order_fee|cost_basis_total|total_credited|premium_amount|annual_premium'
             || '|coverage_amount|fee_amount|opening_balance|min_balance|everyday_amount)''\s*\)?(?:\s*,\s*''''\s*\))?\s*\)?\s*::\s*numeric', 'g') m
     WHERE n.nspname = 'finance' AND p.proname NOT IN (
           -- bekommen schon gelesene Zahlen einer anderen fn
           'fn_savings_goal_funding', 'fn_savings_rate_schedule', 'fn_recurring_known', 'fn_recurring_dismissed', 'fn_recurring_dismiss',
           'fn_offer_user_value', 'fn_statement_prepare',
           -- Zeilen des Imports nach fn_import_normalize_payload und Zeilen des Datei-Lesers
           'fn_import_normalize_payload', 'fn_import_validate_row', 'fn_import_goal_saved_eur', 'fn_import_fifo_lots', 'fn_replace_takeover_apply');
    IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL Waechter: Geldfeld per Cast statt ueber fn_parse_numeric_or_null: %', v_bad; END IF;
    RAISE NOTICE 'PASS Waechter [kein Geldfeld per Cast]';
END $$;

ROLLBACK;
