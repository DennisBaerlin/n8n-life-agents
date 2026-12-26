-- tests/db/finance/test_money_input_contract.sql
-- Geld-Eingaben je Werkzeug: "200.000" als Text ist 200000, auf der Karte (Probelauf) wie in der Datenbank.
--   (1) Je Write-fn eines Werkzeugs mit Geldfeld: core.fn_dry_run nennt den gelesenen Wert dort, wo die Karte ihn liest (effective.<Feld>
--       bzw. das genannte Ergebnis-Feld), und der echte Write (Payload || effective, wie New-FnWriteGate) speichert dieselbe Zahl.
--       Auch der Write mit dem Rohtext allein speichert sie (Aufrufer ohne Karte).
--   (2) Unlesbares ("ca. 200") lehnt jede dieser fns ab, nie "nicht genannt" oder ein geratener Wert.
--   (3) Vollstaendig: jedes Geldfeld, das eine finance-fn ueber die gemeinsamen Leser liest, hat hier eine Zeile (aus pg_proc abgeleitet);
--       ein neues Feld ohne Zeile macht den Test rot. Die Geldfelder des Imports kommen aus fn_import_normalize_payload selbst.
--       Dazu vereinbarte Plan-Aufgaben: jedes Geldfeld eines Werkzeugs aus fn_handoff_tool_spec liest Vorpruefung, Bild und Abgleich wie die Write-fn.
--   (4) Stueckzahl und Kurs als Text mit Punkt vor genau drei Ziffern ("1.500") heissen zweierlei: nachfragen statt raten; echte Zahlen nie.
--   (5) Waechter: keine finance-fn liest ein Geldfeld eines Payloads per Cast, sondern ueber fn_parse_numeric_or_null.
BEGIN;

CREATE FUNCTION pg_temp.need(p_label text, r jsonb) RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Setup [%]: %', p_label, r; END IF;
    RETURN r;
END $f$;

CREATE TEMP TABLE mic_fail (msg text) ON COMMIT DROP;   -- alle Abweichungen auf einmal nennen
CREATE TEMP TABLE mic_done (fn text, k text) ON COMMIT DROP;    -- gepruefte Felder; Teil (3) vergleicht sie mit pg_proc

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

-- p_deckt: Hilfs-fn, die das Feld fuer p_fn liest und damit mitgeprueft ist
CREATE FUNCTION pg_temp.chk(p_fn text, p_key text, p jsonb, p_card text[], p_sql text, p_deckt text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
    INSERT INTO mic_done VALUES (p_fn, p_key), (p_deckt, p_key);
    PERFORM pg_temp.chk_one(p_fn, p_key, p, p_card, p_sql);
EXCEPTION WHEN OTHERS THEN INSERT INTO mic_fail VALUES (left(SQLERRM, 400));
END $f$;

DO $$
DECLARE
    t DATE := core.fn_today();
    g INT; g2 INT; tg INT; d INT; per TEXT := '__mic_p'; h INT; loan INT; loan2 INT; goal INT; goal2 INT; usd INT; r JSONB; lp JSONB; k TEXT; rp INT; re INT; pen INT; ins INT;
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

    PERFORM pg_temp.chk('fn_create_account', 'fee_amount', '{"name":"__mic Gebuehr","account_type":"cash","fee_unit":"month","fee_day_of_month":1}', NULL, rpq, 'fn_account_fee_fields');
    PERFORM pg_temp.chk('fn_book_interest_occurrence', 'amount', jsonb_build_object('account_id', tg, 'period_end', t), '{amount}', format(tx, 'transaction_id'));
    usd := (pg_temp.need('Dollar-Konto', finance.fn_create_account('{"name":"__mic Dollar","account_type":"cash","currency":"USD"}'))->>'account_id')::int;
    PERFORM pg_temp.chk('fn_book_transfer', 'from_amount', jsonb_build_object('from_account_id', g, 'to_account_id', g2), '{effective,amount}', format(tx, 'debit_tx_id'));
    PERFORM pg_temp.chk('fn_book_transfer', 'to_amount', jsonb_build_object('from_account_id', g, 'to_account_id', usd, 'amount', 180000), '{effective,to_amount}', format(tx, 'credit_tx_id'));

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

    PERFORM pg_temp.need('rp Transfer', finance.fn_create_recurring_transfer(jsonb_build_object('name', '__mic DA B', 'from_account_id', g, 'to_account_id', g2, 'amount', 50,
        'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', t)));
    PERFORM pg_temp.chk('fn_book_recurring_occurrence', 'amount', jsonb_build_object('recurring_payment_id', (SELECT max(id) FROM finance.recurring_payments), 'due_date', t),
        '{effective,amount}', format(tx, 'debit_tx_id'), 'fn_book_recurring_transfer');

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
    PERFORM pg_temp.need('Zuordnung', finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', goal, 'account_id', tg, 'amount', 300000)));
    PERFORM pg_temp.chk('fn_book_savings_goal_transfer', 'amount', jsonb_build_object('savings_goal_id', goal, 'from_account_id', tg, 'to_account_id', g, 'direction', 'reassign'), '{amount}',
        format('SELECT share_native FROM finance.savings_goal_account_share WHERE goal_id = %s AND account_id = %s', goal, g), 'fn_book_savings_goal_reassign');
    INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of) VALUES ('EUR', 'USD', 1.25, t - 30);
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id) VALUES (usd, 10, t - 5, 'other', goal);
    PERFORM pg_temp.chk('fn_book_savings_goal_transfer', 'to_amount', jsonb_build_object('savings_goal_id', goal, 'from_account_id', g, 'to_account_id', usd, 'amount', 180000,
        'direction', 'deposit'), '{effective,to_amount}', format(tx, 'credit_tx_id'));
    -- eine JSON-Zahl mit drei Nachkommastellen bleibt auch durch die innere Buchung eine Zahl
    r := pg_temp.need('Zielbetrag als Zahl', core.fn_dry_run('finance.fn_book_savings_goal_transfer(jsonb)'::regprocedure, jsonb_build_object('savings_goal_id', goal, 'from_account_id', g,
             'to_account_id', usd, 'amount', 9, 'direction', 'deposit', 'to_amount', 10.005)));
    IF (r #>> '{effective,to_amount}')::numeric > 11 THEN RAISE EXCEPTION 'FAIL [Zielbetrag 10.005 als Zahl]: %', r; END IF;
    PERFORM pg_temp.chk('fn_create_savings_goal', 'already_saved', jsonb_build_object('name', '__mic Ziel B', 'goal_type', 'other', 'target_amount', 900000, 'target_date', t + 700,
        'account_id', g, 'reserve_account_id', tg), '{effective,already_saved}',
        format('SELECT s.share_native FROM finance.savings_goal_account_share s WHERE s.account_id = %s AND s.goal_id = (SELECT max(id) FROM finance.savings_goals)', tg));
    PERFORM pg_temp.chk('fn_create_savings_goal', 'monthly_savings_rate', jsonb_build_object('name', '__mic Ziel C', 'goal_type', 'other', 'target_amount', 900000,
        'account_id', g, 'reserve_account_id', tg), '{effective,monthly_savings_rate}', rpq);
    -- eine Rate direkt aendern geht nur bei einer Ruecklage
    goal2 := (pg_temp.need('Ziel mit Rate', finance.fn_create_savings_goal(jsonb_build_object('name', '__mic Ziel D', 'kind', 'emergency_reserve', 'target_amount', 900000, 'monthly_savings_rate', 5000,
        'account_id', g, 'reserve_account_id', tg)))->>'goal_id')::int;
    PERFORM pg_temp.chk('fn_set_savings_goal', 'monthly_savings_rate', jsonb_build_object('goal_id', goal2), '{effective,monthly_savings_rate}', rpq);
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
    PERFORM pg_temp.chk('fn_book_stock_sell', 'order_fee', jsonb_build_object('price_currency_confirmed', true, 'settlement_id', g, 'holding_id', h, 'shares', 5, 'price_per_share', 100000),
        '{effective,order_fee}', 'SELECT order_fee FROM finance.transactions WHERE id = ($1->>''sell_tx_id'')::int');
    -- 10 Stueck 1:4 -> 2,5: das halbe Stueck zahlt die Bank aus
    PERFORM pg_temp.chk('fn_book_corporate_action', 'cash_amount', jsonb_build_object('holding_id', h, 'kind', 'split', 'ratio_new', '1', 'ratio_old', '4', 'action_date', t - 1),
        '{effective,cash_amount}', 'SELECT abs(($1->>''settlement_change'')::numeric)');
    -- Einzelkaeufe einer Bestandsuebernahme: die Betraege stehen je Kauf in der Liste
    PERFORM pg_temp.need('Uebernahme', finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed', true, 'depot_id', d, 'settlement_id', g, 'symbol', 'MICL', 'isin', 'IE00HLOTX001',
        'name', 'Muster Lots', 'shares', 10, 'price_per_share', 100, 'transaction_date', t - 5, 'existing_position', true)));
    INSERT INTO mic_done VALUES ('fn_replace_holding_lots', 'cost_basis_total'), ('fn_replace_holding_lots', 'order_fee');
    lp := jsonb_build_object('depot_name', '__mic Depot', 'position', 'IE00HLOTX001');
    FOREACH k IN ARRAY ARRAY['cost_basis_total', 'order_fee'] LOOP
        r := finance.fn_replace_holding_lots(lp || jsonb_build_object('lots', jsonb_build_array('{"shares":10,"cost_basis_total":100000,"order_fee":0}'::jsonb
                 || jsonb_build_object('date', t - 9, k, 'ca. 200'))));
        IF (r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [Einzelkauf % "ca. 200" angenommen]: %', k, r; END IF;
    END LOOP;
    r := pg_temp.need('Einzelkaeufe', finance.fn_replace_holding_lots(lp || jsonb_build_object('lots', jsonb_build_array(
             jsonb_build_object('date', t - 9, 'shares', 10, 'cost_basis_total', '200.000', 'order_fee', '1.000')))));
    IF (r->>'avg_purchase_price')::numeric IS DISTINCT FROM 20100 THEN RAISE EXCEPTION 'FAIL [Einzelkauf 200.000 + Gebuehr 1.000]: %', r; END IF;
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
    PERFORM pg_temp.chk('fn_create_pension', 'contribution_amount', jsonb_build_object('name', '__mic Rente B', 'pension_type', 'private', 'owner_person_id', per, 'debit_account_id', g,
        'first_payment_date', t + 5), '{effective,contribution_amount}', rpq);
    PERFORM pg_temp.chk('fn_create_pension', 'guaranteed_monthly_pension', jsonb_build_object('name', '__mic Rente C', 'pension_type', 'private', 'owner_person_id', per),
        '{effective,guaranteed_monthly_pension}', 'SELECT guaranteed_monthly_pension FROM finance.pension ORDER BY id DESC LIMIT 1');
    PERFORM pg_temp.chk('fn_set_pension', 'contribution_amount', jsonb_build_object('pension_id', pen, 'debit_account_id', g, 'effective_from', t + 5), '{effective,contribution_amount}', rpq);
    PERFORM pg_temp.chk('fn_set_pension', 'guaranteed_monthly_pension', jsonb_build_object('pension_id', pen), '{effective,guaranteed_monthly_pension}',
        format('SELECT guaranteed_monthly_pension FROM finance.pension WHERE id = %s', pen));
    PERFORM pg_temp.chk('fn_create_insurance', x.k, jsonb_build_object('name', '__mic Police ' || x.k, 'insurance_type', 'liability', 'schedule_unit', 'year', 'schedule_interval', 1,
        'debit_account_id', g, 'first_payment_date', t + 5), ARRAY[x.k], rpq, 'fn_insurance_fields') FROM unnest(ARRAY['premium_amount', 'annual_premium']) x(k);
    PERFORM pg_temp.chk('fn_create_insurance', 'coverage_amount', '{"name":"__mic Haftpflicht","insurance_type":"liability"}', '{effective,coverage_amount}',
        'SELECT coverage_amount FROM finance.insurances ORDER BY id DESC LIMIT 1', 'fn_insurance_fields');
    PERFORM pg_temp.need('ins', finance.fn_create_insurance('{"name":"__mic Hausrat","insurance_type":"household"}'));
    SELECT max(id) INTO ins FROM finance.insurances;
    PERFORM pg_temp.chk('fn_set_insurance', 'coverage_amount', jsonb_build_object('insurance_id', ins), NULL, format('SELECT coverage_amount FROM finance.insurances WHERE id = %s', ins));

    PERFORM pg_temp.chk('fn_set_insurance', x.k, jsonb_build_object('insurance_id', ins, 'schedule_unit', 'year', 'schedule_interval', 1, 'debit_account_id', g,
        'effective_from', t + 5), ARRAY[x.k], rpq) FROM unnest(ARRAY['premium_amount', 'annual_premium']) x(k);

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
    PERFORM pg_temp.chk('fn_create_loan', 'current_balance', jsonb_build_object('name', '__mic Kredit D', 'lender', 'Musterbank', 'interest_rate', 2.5, 'monthly_annuity', 900,
        'original_amount', 300000, 'debit_account_id', g, 'first_payment_date', t + 5), '{effective,current_balance}',
        'SELECT abs(b.balance) FROM finance.account_balances b JOIN finance.loans l ON l.loan_account_id = b.account_id ORDER BY l.id DESC LIMIT 1');
    PERFORM pg_temp.chk('fn_create_loan', 'monthly_annuity', jsonb_build_object('name', '__mic Kredit E', 'lender', 'Musterbank', 'interest_rate', 2.5, 'original_amount', 850000,
        'debit_account_id', g, 'first_payment_date', t + 5, 'disbursement_date', t), '{effective,monthly_annuity}', rpq);
    PERFORM pg_temp.chk('fn_set_loan', 'monthly_annuity', jsonb_build_object('loan_id', loan2), '{effective,monthly_annuity}', rpq);
    -- laufender Kredit ohne Auszahlungs-Buchung: nur dort ist die Kreditsumme aenderbar
    PERFORM pg_temp.need('loan3', finance.fn_create_loan(jsonb_build_object('name', '__mic Kredit C', 'lender', 'Musterbank', 'interest_rate', 2.5, 'monthly_annuity', 900,
        'original_amount', 150000, 'current_balance', 100000, 'debit_account_id', g, 'first_payment_date', t + 5)));
    PERFORM pg_temp.chk('fn_set_loan', 'original_amount', jsonb_build_object('loan_id', (SELECT max(id) FROM finance.loans)), '{effective,original_amount}', 'SELECT original_amount FROM finance.loans ORDER BY id DESC LIMIT 1');
    PERFORM pg_temp.chk('fn_settle_loan', 'settlement_amount', jsonb_build_object('loan_name', '__mic Kredit', 'debit_account_id', g), '{effective,settlement_amount}', format(tx, 'settlement_tx_id'));

    PERFORM pg_temp.chk('fn_book_loan_payment', 'payment_amount', (SELECT jsonb_build_object('loan_id', id, 'loan_account_id', loan_account_id, 'debit_account_id', g,
        'payment_date', t) FROM finance.loans WHERE id = loan2), '{effective,payment_amount}', format(tx, 'loan_payment_tx_id'));

    PERFORM pg_temp.chk('fn_book_loan_payment', 'principal_amount', (SELECT jsonb_build_object('loan_id', id, 'loan_account_id', loan_account_id, 'debit_account_id', g,
        'payment_date', t, 'payment_amount', 205000) FROM finance.loans WHERE id = loan2), '{principal_amount}', format(tx, 'principal_tx_id'));
    -- die Aufteilung (Karte) liest Text wie die Zahl
    SELECT jsonb_build_object('loan_id', id, 'loan_account_id', loan_account_id, 'debit_account_id', g, 'payment_date', t, 'payment_amount', 205000) INTO lp FROM finance.loans WHERE id = loan2;
    FOREACH k IN ARRAY ARRAY['payment_amount', 'principal_amount'] LOOP
        INSERT INTO mic_done VALUES ('fn_get_loan_payment_split', k);
        r := pg_temp.need('Aufteilung ' || k, finance.fn_get_loan_payment_split(lp || jsonb_build_object(k, '200.000')));
        IF r IS DISTINCT FROM finance.fn_get_loan_payment_split(lp || jsonb_build_object(k, 200000)) THEN RAISE EXCEPTION 'FAIL [Aufteilung % Text wie Zahl]: %', k, r; END IF;
        r := finance.fn_get_loan_payment_split(lp || jsonb_build_object(k, 'ca. 200'));
        IF (r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [Aufteilung % "ca. 200" angenommen]: %', k, r; END IF;
    END LOOP;

    -- Ersteinrichtung: genannter Stand und Einstand
    INSERT INTO mic_done VALUES ('fn_setup_answer', 'answer'), ('fn_setup_answer', 'amount');
    INSERT INTO finance.setup_session (profile, chat_id, file_id, file_hash) VALUES ('trade_republic_v1', '__mic_chat', 'x', 'y');
    FOR r IN SELECT x FROM jsonb_array_elements('[{"question_key":"current_balance","answer":"200.000"},
                 {"question_key":"pos_a","answer":"total","amount":"200.000","item":{"key":"pos_a","type":"cost_missing","shares":2}}]') x LOOP
        PERFORM pg_temp.need('Einrichtung', finance.fn_setup_answer(r || '{"chat_id":"__mic_chat"}'));
        lp := finance.fn_setup_answer(r || '{"chat_id":"__mic_chat"}' || jsonb_build_object(CASE WHEN r ? 'amount' THEN 'amount' ELSE 'answer' END, 'ca. 200'));
        IF (lp->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [Einrichtung "ca. 200" angenommen]: %', lp; END IF;
    END LOOP;
    SELECT decisions INTO r FROM finance.setup_session WHERE chat_id = '__mic_chat';
    IF (r->>'current_balance')::numeric IS DISTINCT FROM 200000 OR (r #>> '{pos_a,amount}')::numeric IS DISTINCT FROM 200000 THEN RAISE EXCEPTION 'FAIL [Einrichtung gespeichert]: %', r; END IF;

    -- Bar-Einkauf ohne Bargeld-Konto: die Rueckfrage nennt den Betrag
    INSERT INTO mic_done VALUES ('fn_cash_route', 'amount');
    INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
        VALUES ('family', 'mic', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id', per, 'first_name', 'Person', 'last_name', 'Muster', 'role', 'partner', 'birth_date', '1982-01-01', 'telegram_user_id', 7811, 'language', 'de',
                               'as_of', '2026-11-28')))))
        ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
    INSERT INTO core.ui_texts (key, lang, text, package) SELECT 'finance.cash.ask_first', x, '{amount} {description}', 'finance' FROM unnest(ARRAY['de', 'en', 'ko']) x ON CONFLICT DO NOTHING;
    r := finance.fn_cash_route('{"chat_id":"7811","paid_in_cash":"true","amount":"200.000","description":"Muster"}');
    IF r->>'mode' IS DISTINCT FROM 'ask' OR position('200.000,00' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [Bar-Einkauf Rueckfrage]: %', r; END IF;
    r := finance.fn_cash_route('{"chat_id":"7811","paid_in_cash":"true","amount":"ca. 200","description":"Muster"}');
    IF (r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [Bar-Einkauf "ca. 200" angenommen]: %', r; END IF;

    -- Bank-Export: der Kontostand, den der Nutzer nennt, als Text oder Zahl
    INSERT INTO mic_done VALUES ('fn_statement_prepare', 'closing_balance');
    PERFORM pg_temp.need('Export-Konto', finance.fn_create_account(jsonb_build_object('name', '__mic Broker', 'account_type', 'cash', 'bank', 'Trade Republic',
        'opening_balance', 1000, 'opening_balance_date', t - 20)));
    lp := jsonb_build_object('source', 'file', 'account_name', '__mic Broker', 'table', jsonb_build_object('rows', jsonb_build_array(
        '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb,
        jsonb_build_array((t - 4) || 'T10:00:00Z', t - 4, 'DEFAULT', 'CASH', 'CARD_TRANSACTION', '', '', '', '', '', '-30.000000', '', '', 'EUR', '', '', '', 'Muster', 'mic-1', '', '', '', ''))));
    FOR k, r IN SELECT x.soll, x.v FROM (VALUES ('200000', '"200.000"'::jsonb), ('200000', '200000'), ('200.13', '200.125'), (NULL, '"ca. 200"')) x(soll, v) LOOP
        r := finance.fn_statement_prepare(lp || jsonb_build_object('closing_balance', r));
        IF (r->>'owner_balance')::numeric IS DISTINCT FROM k::numeric OR (k IS NULL AND r->>'code' IS DISTINCT FROM 'closing_balance_required') THEN
            RAISE EXCEPTION 'FAIL [Kontostand zum Bank-Export, soll %]: %', k, left(r::text, 900); END IF;
    END LOOP;

    -- Korrektur einer Zahlung auf der Karte des Monats-Checks: "Name = Betrag"
    INSERT INTO mic_done VALUES ('fn_statement_match_corrected', '(Text)');
    PERFORM pg_temp.need('Zahlung ' || x.n, finance.fn_create_recurring_payment(jsonb_build_object('name', x.n, 'account_id', g2, 'direction', 'expense', 'amount', x.a, 'category', 'other',
        'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', t - 5))) FROM (VALUES ('Micpacht', 210000), ('Micstrom', 45)) x(n, a);
    FOREACH k IN ARRAY ARRAY['200.000', '200.000 Euro', '200.000 €', '200000', 'ca. 200'] LOOP
        r := finance.fn_statement_match_corrected(g2, t - 20, t - 1, jsonb_build_array(jsonb_build_object('date', t - 5, 'amount', -200000, 'counterparty', 'Muster GmbH', 'purpose', 'x')),
                 jsonb_build_object('payment_corrections', 'Micpacht | ' || (t - 5) || ' = ' || k));
        IF (CASE k WHEN 'ca. 200' THEN r->>'code' IS DISTINCT FROM 'correction_unknown'
                  ELSE (SELECT sum(abs((m->>'amount')::numeric)) FROM jsonb_array_elements(r->'matched') m WHERE m->>'name' = 'Micpacht') IS DISTINCT FROM 200000 END) THEN
            RAISE EXCEPTION 'FAIL [Korrektur einer Zahlung "%"]: %', k, left(r::text, 900); END IF;
    END LOOP;

    -- gedruckter Kontostand aus einem Dokument
    INSERT INTO mic_done VALUES ('fn_import_balance_targets', 'balance');
    r := finance.fn_import_balance_targets(NULL, jsonb_build_array(jsonb_build_object('depot', '__mic Depot', 'balance', '200.000', 'balance_date', t),
             jsonb_build_object('depot', '__mic Depot', 'balance', 'ca. 200', 'balance_date', t)));
    IF (r #>> '{0,balance}')::numeric IS DISTINCT FROM 200000 OR (r #>> '{1,ok}')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [Kontostand aus Dokument]: %', r; END IF;

    -- Saldo-Liste: Vorschau (Karte) und Write lesen den Saldo gleich
    r := finance.fn_reconcile_accounts_preview('{"accounts":[{"account_name":"__mic Zweit","confirmed_balance":"200.000"}]}');
    IF (r #>> '{rows,0,confirmed}')::numeric IS DISTINCT FROM 200000 THEN RAISE EXCEPTION 'FAIL [Saldo-Liste Karte]: %', r; END IF;
    r := core.fn_dry_run('finance.fn_reconcile_accounts(jsonb)'::regprocedure, '{"accounts":[{"account_name":"__mic Zweit","confirmed_balance":"200.000"}]}');
    PERFORM pg_temp.need('Saldo-Liste', finance.fn_reconcile_accounts('{"accounts":[{"account_name":"__mic Zweit","confirmed_balance":"200.000"}]}'::jsonb || COALESCE(r->'effective', '{}'::jsonb)));
    IF (SELECT balance FROM finance.account_balances WHERE account_id = g2) IS DISTINCT FROM 200000 THEN RAISE EXCEPTION 'FAIL [Saldo-Liste Write]: %', r; END IF;

    INSERT INTO mic_done VALUES ('fn_reconcile_row', 'confirmed_balance');

    IF EXISTS (SELECT 1 FROM mic_fail) THEN RAISE EXCEPTION 'FAIL Geld-Vertrag: %', (SELECT string_agg(msg, E'\n') FROM mic_fail); END IF;
    RAISE NOTICE 'PASS Geld-Vertrag [Karte = gespeicherter Wert = 200000, Unlesbares abgelehnt]';
END $$;

-- Vollstaendig: Geldfelder aus dem Quelltext der fns gegen die geprueften Zeilen
DO $$
DECLARE
    v_miss TEXT; v_n INT; x RECORD; r JSONB; v_k TEXT; v_ref JSONB;
BEGIN
    CREATE TEMP TABLE mic_feld ON COMMIT DROP AS WITH src AS (
        SELECT p.proname::text AS fn, regexp_replace(p.prosrc, '--[^\n]*', '', 'g') AS s
          FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'finance'
    ), feld AS (
        SELECT fn, m[1] AS k FROM src, LATERAL regexp_matches(s, 'fn_parse_numeric_or_null\(\s*\w+\s*,\s*''(\w+)''\s*,\s*true', 'gi') m
        UNION   -- Schluessel je nach Eingabe: fn(p, CASE … END, true)
        SELECT fn, km[1] FROM src, LATERAL regexp_matches(s, 'fn_parse_numeric_or_null\(\s*\w+\s*,\s*CASE\M([^;]*?)\mEND\s*,\s*true', 'gi') l,
               LATERAL regexp_matches(l[1], '(?:THEN|ELSE)\s+''(\w+)''', 'g') km
        UNION   -- Betrag aus freiem Text statt aus einem Schluessel: fn(<Text>, true)
        SELECT fn, '(Text)' FROM src WHERE fn <> 'fn_parse_numeric_or_null'
           AND s ~ 'fn_parse_numeric_or_null\(\s*(?!\w+(?:->''\w+'')*\s*,(?!\s*(?:true|false)))'
        UNION
        SELECT fn, km[1] FROM src, LATERAL regexp_matches(s, 'fn_resolve_(?:numeric_inputs\(\s*\w+|inputs\(\s*core\.fn_resolve_input_dates\([^)]*\))\s*,\s*ARRAY\[([^]]*)\]', 'g') l,
               LATERAL regexp_matches(l[1], '''(\w+)''', 'g') km
    ) SELECT fn, k FROM feld;

    -- vereinbarte Plan-Aufgaben: alle Geldfelder des Werkzeugs auf einmal als Text, alles andere traegt einen unbekannten Namen
    v_n := 0;
    FOR x IN SELECT t.key AS tool, t.value->'kinds'->>0 AS kind, t.value->>'type' AS typ, t.value->'state' AS state,
                    ARRAY(SELECT f.k FROM mic_feld f WHERE f.fn = 'fn_' || t.key AND t.value->'inputs' ? f.k) AS keys,
                    (SELECT jsonb_object_agg(i, '__mic_ohne') FROM jsonb_array_elements_text(t.value->'inputs') i) AS inp
               FROM jsonb_each(finance.fn_handoff_tool_spec()) t LOOP
        IF cardinality(x.keys) = 0 THEN RAISE EXCEPTION 'FAIL [Vereinbart %]: kein Geldfeld erkannt', x.tool; END IF;
        x.inp := x.inp || (SELECT jsonb_object_agg(i, '200.000') FROM unnest(x.keys) i);
        r := finance.fn_handoff_check_call(x.kind, x.inp || jsonb_build_object('tool', x.tool), NULL);
        EXECUTE format('SELECT jsonb_build_object(''type'', %L, ''id'', max(id)) FROM finance.%I', x.typ, CASE x.typ WHEN 'pension' THEN 'pension' ELSE x.typ || 's' END) INTO v_ref;
        FOREACH v_k IN ARRAY x.keys LOOP
            v_n := v_n + 1;
            INSERT INTO mic_done VALUES ('fn_handoff_check_call', v_k);
            IF r->'call'->'input'->v_k IS DISTINCT FROM '200000'::jsonb THEN RAISE EXCEPTION 'FAIL [Vereinbart %.%]: %', x.tool, v_k, r; END IF;
            IF (finance.fn_handoff_check_call(x.kind, x.inp || jsonb_build_object('tool', x.tool, v_k, 'ca. 200'), NULL)->>'ok')::boolean IS DISTINCT FROM false THEN
                RAISE EXCEPTION 'FAIL [Vereinbart %.% "ca. 200" angenommen]', x.tool, v_k; END IF;
            IF v_k IN ('amount', 'new_amount', 'target_amount', 'monthly_savings_rate', 'contribution_amount')   -- Felder, die das Bild zeigt
               AND (finance.fn_handoff_item(jsonb_build_object('kind', x.kind, 'wanted', jsonb_build_object('tool', x.tool, 'input', jsonb_build_object(v_k, '200.000'))))->'value'->>'value')::numeric IS DISTINCT FROM 200000 THEN
                RAISE EXCEPTION 'FAIL [Vereinbart %.% im Bild]', x.tool, v_k; END IF;
            CONTINUE WHEN NOT x.state ? v_k;
            IF finance.fn_handoff_ref_state(x.typ, (v_ref->>'id')::int) IS NULL THEN RAISE EXCEPTION 'FAIL Setup [Vereinbart %]: keine Sache', x.tool; END IF;
            IF EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_handoff_diff_of(jsonb_build_object('tool', x.tool, 'input', jsonb_build_object(v_k, '200.000')), jsonb_build_array(v_ref))) d
                        WHERE d->'wanted' IS DISTINCT FROM '200000'::jsonb) THEN RAISE EXCEPTION 'FAIL [Vereinbart %.% im Abgleich]', x.tool, v_k; END IF;
        END LOOP;
    END LOOP;
    IF v_n < 15 THEN RAISE EXCEPTION 'FAIL Vereinbart: nur % Geldfelder erkannt', v_n; END IF;
    INSERT INTO mic_done VALUES ('fn_handoff_check_call', 'until_amount');
    r := finance.fn_handoff_check_call('recurring_transfer', jsonb_build_object('name', '__mic', 'from_account_name', '__mic_ohne', 'to_account_name', '__mic_ohne', 'amount', '200.000',
             'until_amount', '400.000', 'schedule_unit', 'month', 'schedule_day_of_month', 1, 'first_payment_date', '2027-04-01'), NULL);
    IF r->'call'->'input'->>'valid_to' IS DISTINCT FROM '2027-05-01' THEN RAISE EXCEPTION 'FAIL [Vereinbart bis Betrag]: %', r; END IF;

    SELECT count(*), string_agg(fn || '.' || k, ', ' ORDER BY fn, k) FILTER (WHERE NOT EXISTS (SELECT 1 FROM mic_done d WHERE d.fn = feld.fn AND d.k = feld.k))
      INTO v_n, v_miss FROM mic_feld feld;
    IF v_n < 50 THEN RAISE EXCEPTION 'FAIL Vollstaendig: nur % Geldfelder erkannt, das Muster passt nicht mehr zum Quelltext', v_n; END IF;
    IF v_miss IS NOT NULL THEN RAISE EXCEPTION 'FAIL Vollstaendig: Geldfeld ohne Pruef-Zeile "200.000" (oben mit pg_temp.chk ergaenzen): %', v_miss; END IF;

    -- Import: je Art jedes Geldfeld aus der Liste der fn selbst
    v_n := 0;
    FOR x IN SELECT w[1] AS typ, km[1] AS k
               FROM pg_proc p, LATERAL regexp_matches(split_part(split_part(p.prosrc, 'v_money := CASE', 2), 'END;', 1), 'WHEN ''(\w+)''\s+THEN ARRAY\[([^]]*)\]', 'g') w,
                    LATERAL regexp_matches(w[2], '''(\w+)''', 'g') km
              WHERE p.oid = 'finance.fn_import_normalize_payload(text,jsonb)'::regprocedure LOOP
        v_n := v_n + 1;
        r := finance.fn_import_normalize_payload(x.typ, jsonb_build_object(x.k, '200.000'));
        IF r->x.k IS DISTINCT FROM '200000'::jsonb THEN RAISE EXCEPTION 'FAIL [Import %.%]: %', x.typ, x.k, r; END IF;
        r := finance.fn_import_normalize_payload(x.typ, jsonb_build_object(x.k, 'ca. 200'));
        IF jsonb_typeof(COALESCE(r->x.k, r->'price_per_share')) IS DISTINCT FROM 'string' THEN RAISE EXCEPTION 'FAIL [Import %.% "ca. 200" gelesen]: %', x.typ, x.k, r; END IF;
    END LOOP;
    IF v_n < 20 THEN RAISE EXCEPTION 'FAIL Vollstaendig: nur % Geldfelder des Imports erkannt', v_n; END IF;
    RAISE NOTICE 'PASS Vollstaendig [jedes Geldfeld hat eine Zeile]';
END $$;

-- Stueckzahl und Kurs: "1.500" als Text kann 1,5 oder 1500 sein -> nachfragen, nichts gebucht; dieselbe Zahl als JSON-Zahl (Bank-Datei) bucht
DO $$
DECLARE
    t DATE := core.fn_today(); g INT; d INT; h INT; r JSONB; x RECORD; v_n BIGINT;
BEGIN
    INSERT INTO finance.accounts (name, account_type) VALUES ('__mic2 Giro', 'cash') RETURNING id INTO g;
    INSERT INTO finance.accounts (name, account_type, settlement_account_id) VALUES ('__mic2 Depot', 'stocks_depot', g) RETURNING id INTO d;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (g, 5000000, t - 400, 'other');
    h := (pg_temp.need('Bestand', finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed', true, 'depot_id', d, 'settlement_id', g, 'symbol', 'MICD', 'isin', 'US0378331005',
             'name', 'Muster AG', 'shares', 2000, 'price_per_share', 10, 'transaction_date', t - 10)))->>'holding_id')::int;
    PERFORM pg_temp.need('Sparplan', finance.fn_create_savings_plan(jsonb_build_object('name', '__mic2 Plan', 'depot_name', '__mic2 Depot', 'symbol', 'MICE', 'isin', 'IE00B4L5Y983',
        'security_name', 'Muster ETF', 'amount', 100, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', t)));
    FOR x IN SELECT f.fn, f.p, k.k FROM (VALUES
            ('fn_book_stock_buy', jsonb_build_object('price_currency_confirmed', true, 'depot_id', d, 'settlement_id', g, 'symbol', 'MICD', 'isin', 'US0378331005', 'name', 'Muster AG')),
            ('fn_book_stock_sell', jsonb_build_object('price_currency_confirmed', true, 'settlement_id', g, 'holding_id', h)),
            ('fn_book_savings_plan_execution', '{"savings_plan_name":"__mic2 Plan"}'::jsonb)) f(fn, p), unnest(ARRAY['shares', 'price_per_share']) k(k) LOOP
        SELECT count(*) INTO v_n FROM finance.transactions;
        EXECUTE format('SELECT finance.%I($1)', x.fn) INTO r USING x.p || '{"shares":2,"price_per_share":2}' || jsonb_build_object(x.k, '1.500');
        IF r->>'code' IS DISTINCT FROM (CASE x.k WHEN 'shares' THEN 'shares_ambiguous' ELSE 'price_ambiguous' END) OR r->>'reason' NOT LIKE '%1500 or 1.5%'
           OR (SELECT count(*) FROM finance.transactions) <> v_n THEN RAISE EXCEPTION 'FAIL [% % "1.500" still gelesen]: %', x.fn, x.k, r; END IF;
        -- die beiden angebotenen Schreibweisen und die Zahl selbst sind eindeutig
        FOR r IN SELECT v FROM jsonb_array_elements('["1500", "1.5", 1.500, "0.125", "1,500"]') v LOOP
            r := core.fn_dry_run(format('finance.%I(jsonb)', x.fn)::regprocedure, x.p || '{"shares":2,"price_per_share":2}' || jsonb_build_object(x.k, r));
            IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [% % eindeutig, trotzdem abgelehnt]: %', x.fn, x.k, r; END IF;
        END LOOP;
    END LOOP;
    -- ein Zusatz macht den Text unlesbar: keine Ablehnung ohne Grund, sondern die gewoehnliche "must be a number"
    FOR x IN SELECT f.fn, f.p, k.k FROM (VALUES ('fn_book_stock_sell', jsonb_build_object('price_currency_confirmed', true, 'settlement_id', g, 'holding_id', h))) f(fn, p),
             unnest(ARRAY['shares', 'price_per_share']) k(k) LOOP
        r := finance.fn_book_stock_sell(x.p || '{"shares":2,"price_per_share":2}' || jsonb_build_object(x.k, 'etwa 1.500'));
        IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' IS NULL OR r ? 'code' THEN RAISE EXCEPTION 'FAIL [% "etwa 1.500" ohne Grund]: %', x.k, r; END IF;
    END LOOP;
    -- drei echte Nachkommastellen: der Grund nennt eine Schreibweise, die danach angenommen wird
    r := finance.fn_ambiguous_number('{"shares":"1.234"}', 'shares');
    IF r->>'reason' NOT LIKE '%1234 or 1.2340%' OR finance.fn_ambiguous_number('{"shares":"1.2340"}', 'shares') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [Schreibweise fuer 1.234]: %', r; END IF;

    -- Import: Text wird nachgefragt, die Zahl aus einer Bank-Datei nie; nach der Antwort ist die Zeile gueltig
    r := finance.fn_import_stage(jsonb_build_object('source', 'csv', 'rows', jsonb_build_array(
             jsonb_build_object('entity_type', 'stock_buy', 'depot', '__mic2 Depot', 'isin', 'IE00B5BMR087', 'name', 'Muster Zwei', 'shares', 1.500, 'price_per_share', 50.125, 'transaction_date', t - 3))));
    IF (r->>'valid')::int IS DISTINCT FROM 1 OR (SELECT (payload->>'shares')::numeric FROM finance.import_staging WHERE batch_id = (r->>'batch_id')::uuid) IS DISTINCT FROM 1.5 THEN
        RAISE EXCEPTION 'FAIL [Import Zahl aus der Datei]: %', r; END IF;
    r := finance.fn_import_stage(jsonb_build_object('rows', jsonb_build_array(
             jsonb_build_object('entity_type', 'stock_buy', 'depot', '__mic2 Depot', 'isin', 'IE00B5BMR087', 'name', 'Muster Zwei', 'shares', '1.500', 'cost_basis_total', '3.000', 'transaction_date', t - 3))));
    IF (r->>'valid')::int IS DISTINCT FROM 0 OR r::text NOT LIKE '%shares%1500 or 1.5%' THEN RAISE EXCEPTION 'FAIL [Import Stueck "1.500" still gelesen]: %', r; END IF;
    r := finance.fn_import_update_row(jsonb_build_object('batch_id', r->>'batch_id', 'row_no', 1, 'payload_merge', '{"shares":"1500"}'::jsonb));
    IF NOT EXISTS (SELECT 1 FROM finance.import_staging WHERE status = 'valid' AND (payload->>'shares')::numeric = 1500 AND (payload->>'price_per_share')::numeric = 2) THEN
        RAISE EXCEPTION 'FAIL [Import nach der Antwort 1500]: % %', r, (SELECT jsonb_agg(to_jsonb(s)) FROM finance.import_staging s); END IF;
    RAISE NOTICE 'PASS Stueckzahl und Kurs [mehrdeutiger Text wird nachgefragt, Zahlen nie]';
END $$;

-- Waechter: ein Geldfeld eines Payloads (p, eine Zeile, ein Kauf) nie per Cast lesen, "200.000" waere sonst 200.
-- Ausgenommen sind fns, deren Eingabe keine Texte eines Menschen oder Modells traegt: gerechnete Zeilen und der Datei-Leser.
DO $$
DECLARE
    v_bad TEXT;
BEGIN
    SELECT string_agg(DISTINCT p.proname || '.' || m[1], ', ') INTO v_bad
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace,
           LATERAL regexp_matches(p.prosrc, '\m(?:p|v_in|v_pl|v_acct|v_row|v_lot)\s*->>\s*''(amount|actual_amount|new_amount|from_amount|to_amount|payment_amount|principal_amount'
             || '|settlement_amount|original_amount|current_balance|monthly_annuity|current_value|contribution_amount|guaranteed_monthly_pension|target_amount'
             || '|monthly_savings_rate|already_saved|confirmed_balance|sale_price|order_fee|cost_basis_total|total_credited|premium_amount|annual_premium'
             || '|coverage_amount|until_amount|fee_amount|opening_balance|min_balance|everyday_amount)''\s*\)?(?:\s*,\s*''''\s*\))?\s*\)?\s*::\s*numeric', 'g') m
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
