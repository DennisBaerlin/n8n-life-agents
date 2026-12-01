-- tests/db/finance/test_account_label_canary.sql
-- Kanarien-Test: ein Konto wird Nutzern und dem Modell nie ohne sein Zeichen genannt (Laufzeit-Saeule des Waechters,
-- statische Saeule: scripts/account_label_lint.ps1). Kanarien = erfundene Konten "Kanarie …" und ein Kredit; ihr
-- Anzeige-Text ist finance.fn_account_label(emoji, account_type, name) (Kredit: Zeichen seines Kreditkontos + Kreditname).
-- Regel R fuer jeden Text (View-Zelle, JSON-String einer fn-Ausgabe): jede Nennung eines Kanarien-Namens steht im
-- exakten Label, ausser unter Schluessel/Spalte X, wenn dasselbe Objekt X_label/label mit dem Label oder symbol mit dem
-- Zeichen traegt (Maschinen-Feld fuer Abgleich und Tool-Eingaben).
--   (1) Jede View, die Kontonamen weitergibt (Spalten-Abhaengigkeit auf finance.accounts.name, auch ueber andere Views),
--       liefert mindestens eine Kanarien-Zeile (Abdeckungs-Riegel: neue View ohne Fixture = rot) und besteht Regel R.
--   (2) Die Anzeige-fns (Listen-Karten, Berater, Hinweise, Ablehnungstexte) bestehen Regel R.
-- Mini-App-Bildschirme (fn_app_screen_*) folgen mit eigenem Plan und stehen hier noch nicht.
BEGIN;
\ir ../../util/util_app_household.sql

CREATE TEMP TABLE canary (name text, label text, emoji text) ON COMMIT DROP;

-- Anzahl nicht ueberlappender Vorkommen von p_sub in p_s
CREATE FUNCTION pg_temp.cnt(p_s text, p_sub text) RETURNS int LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN p_s IS NULL OR p_sub = '' THEN 0
                ELSE (length(p_s) - length(replace(p_s, p_sub, ''))) / length(p_sub) END;
$$;

-- Regel R ueber einen JSON-Wert; liefert je Verstoss "<pfad> = <text>".
CREATE FUNCTION pg_temp.violations(j jsonb, p_path text) RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE k text; v jsonb; c record; s text; sib text; ok boolean; i int := 0;
BEGIN
    IF jsonb_typeof(j) = 'object' THEN
        FOR k, v IN SELECT * FROM jsonb_each(j) LOOP
            IF jsonb_typeof(v) = 'string' THEN
                s := v #>> '{}';
                FOR c IN SELECT * FROM canary LOOP
                    IF pg_temp.cnt(s, c.name) > pg_temp.cnt(s, c.label) THEN
                        ok := false;
                        FOREACH sib IN ARRAY ARRAY[k || '_label', regexp_replace(k, '_name$', '') || '_label', 'label'] LOOP
                            IF sib <> k AND j ? sib AND pg_temp.cnt(j->>sib, c.label) > 0 THEN ok := true; END IF;
                        END LOOP;
                        IF j->>'symbol' = c.emoji THEN ok := true; END IF;
                        IF NOT ok THEN RETURN NEXT p_path || '.' || k || ' = ' || s; END IF;
                    END IF;
                END LOOP;
            ELSE
                RETURN QUERY SELECT * FROM pg_temp.violations(v, p_path || '.' || k);
            END IF;
        END LOOP;
    ELSIF jsonb_typeof(j) = 'array' THEN
        FOR v IN SELECT * FROM jsonb_array_elements(j) LOOP
            RETURN QUERY SELECT * FROM pg_temp.violations(v, p_path || '[' || i || ']');
            i := i + 1;
        END LOOP;
    ELSIF jsonb_typeof(j) = 'string' THEN
        s := j #>> '{}';
        FOR c IN SELECT * FROM canary LOOP
            IF pg_temp.cnt(s, c.name) > pg_temp.cnt(s, c.label) THEN RETURN NEXT p_path || ' = ' || s; END IF;
        END LOOP;
    END IF;
END $$;

-- Sammelt Verstoesse in canary_fail, damit ein Lauf alle Stellen zeigt; der Abschluss-Block wirft.
CREATE TEMP TABLE canary_fail (what text) ON COMMIT DROP;
-- Ein Aufruf, dessen Ausgabe kein Kanarien-Konto nennt, beweist nichts: er zaehlt als Verstoss (Fixture/Argumente anpassen).
CREATE FUNCTION pg_temp.check(p_what text, j jsonb) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF j IS NULL OR j::text NOT LIKE '%Kanarie%' THEN
        INSERT INTO canary_fail VALUES (p_what || ' nennt kein Kanarien-Konto: ' || left(COALESCE(j::text, 'NULL'), 300));
        RETURN;
    END IF;
    INSERT INTO canary_fail SELECT pg_temp.violations(j, p_what);
END $$;

DO $$
DECLARE
  t       date := CURRENT_DATE;
  v_owner text := (SELECT id FROM pg_temp.app_fx WHERE key = 'p_owner');
  v_giro int; v_pot int; v_depot int; v_rp int; v_goal int; v_loan int; v_loan_acct int; r jsonb;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, emoji, owner_person_id, bank, account_number)
    VALUES ('Kanarie Wiesengiro', 'cash', 'EUR', 'active', '🍀', v_owner, 'Wiesenbank', '4711000815') RETURNING id INTO v_giro;
  INSERT INTO finance.accounts (name, account_type, currency, status, emoji, owner_person_id)
    VALUES ('Kanarie Sparhafen', 'cash', 'EUR', 'active', '🐷', v_owner) RETURNING id INTO v_pot;
  INSERT INTO finance.accounts (name, account_type, currency, status, emoji, owner_person_id, bank, settlement_account_id)
    VALUES ('Kanarie Kursdepot', 'stocks_depot', 'EUR', 'active', '🌟', v_owner, 'Wiesenbank', v_giro) RETURNING id INTO v_depot;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES
    (v_giro, 5000, t - 40, 'other'), (v_pot, 1000, t - 40, 'other');
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in, prev_last_reconciled_at)
    VALUES (v_giro, t - 34, t - 5, 5300, 5000, 'EUR', 5, 0, -300, 0, NULL);

  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Kanarien-Zubringer', v_giro, v_pot, -150, 'month', t + 1, t + 1) RETURNING id INTO v_rp;
  r := finance.fn_create_savings_goal(jsonb_build_object('name', 'Kanarien-Ziel', 'target_amount', 3000,
         'target_date', (t + 365)::text, 'monthly_savings_rate', 100, 'reserve_account_id', v_pot,
         'account_id', v_giro, 'first_payment_date', (t + 3)::text, 'already_saved', 500, 'replace_transfer', false));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Ziel: %', r; END IF;
  v_goal := (r->>'goal_id')::int;
  -- Notreserve des Haushalts: ein Anteil auf dem Kanarien-Giro (fn_emergency_reserve_status nennt es)
  r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id',
         (SELECT id FROM finance.savings_goals WHERE kind = 'emergency_reserve' AND status = 'active' ORDER BY id LIMIT 1),
         'account_id', v_giro, 'amount', 200));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Notreserve: %', r; END IF;
  -- Topf unter seiner Ziel-Reserve (fn_reserve_breach meldet die Luecke)
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_pot, -800, t - 1, 'other');
  r := finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed', true, 'depot_id', v_depot, 'settlement_id', v_giro,
         'isin', 'IE00KANARIE1', 'symbol', 'KNR', 'name', 'Kanarien ETF', 'shares', 10, 'price_per_share', 25, 'order_fee', 0,
         'transaction_date', (t - 30)::text, 'existing_position', true));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Kauf: %', r; END IF;
  r := finance.fn_create_savings_plan(jsonb_build_object('name', 'Kanarien-Sparplan', 'depot_name', 'Kanarie Kursdepot',
         'isin', 'IE00KANARIE1', 'symbol', 'KNR', 'security_name', 'Kanarien ETF', 'amount', 50,
         'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', (t + 5)::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Sparplan: %', r; END IF;
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', 'Kanarien-Haftpflicht', 'insurance_company', 'Wiesenversicherung',
         'annual_premium', 89, 'first_payment_date', (t + 10)::text, 'debit_account_id', v_giro));
  r := finance.fn_create_loan(jsonb_build_object('name', 'Kanarie Darlehen', 'lender', 'Wiesenbank', 'original_amount', 10000,
         'current_balance', 8000, 'disbursement_date', (t - 400)::text, 'interest_rate', 3, 'monthly_annuity', 200,
         'first_payment_date', (t + 20)::text, 'debit_account_id', v_giro));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Kredit: %', r; END IF;
  v_loan := (r->>'loan_id')::int;
  SELECT loan_account_id INTO v_loan_acct FROM finance.loans WHERE id = v_loan;
  -- Kreditkonto mit eigenem Namen, damit Kredit- und Kontoname einander nicht enthalten
  UPDATE finance.accounts SET name = 'Kanarie Schuldkonto' WHERE id = v_loan_acct;
  -- Die Raten-Kette traegt einen eigenen Zahlungs-Namen ("Kreditrate <Kredit>"); eine Zahlung ist kein Konto.
  UPDATE finance.recurring_payments SET name = 'Kanarien-Rate'
   WHERE id = finance.fn_recurring_lineage_head((SELECT recurring_payment_id FROM finance.loans WHERE id = v_loan));

  INSERT INTO canary
    SELECT a.name, finance.fn_account_label(a.emoji, a.account_type, a.name), finance.fn_account_emoji(a.emoji, a.account_type)
      FROM finance.accounts a WHERE a.name LIKE 'Kanarie %'
    UNION ALL
    SELECT l.name, finance.fn_account_label(la.emoji, la.account_type, l.name), finance.fn_account_emoji(la.emoji, la.account_type)
      FROM finance.loans l JOIN finance.accounts la ON la.id = l.loan_account_id WHERE l.id = v_loan;
  IF (SELECT count(*) FROM canary) <> 5 THEN RAISE EXCEPTION 'SETUP Kanarien: %', (SELECT count(*) FROM canary); END IF;
END $$;

-- (1) Views: Abdeckung + Regel R
DO $$
DECLARE
  v_views text[]; v_more text[]; v text; j jsonb; v_missing text[] := '{}';
BEGIN
  -- Views mit Spalten-Abhaengigkeit auf finance.accounts.name, dann transitiv ueber Namens-/Konto-/Label-Spalten
  SELECT array_agg(DISTINCT rw.ev_class::regclass::text) INTO v_views
    FROM pg_depend d JOIN pg_rewrite rw ON rw.oid = d.objid
    JOIN pg_attribute at ON at.attrelid = d.refobjid AND at.attnum = d.refobjsubid
   WHERE d.classid = 'pg_rewrite'::regclass AND d.refobjid = 'finance.accounts'::regclass AND at.attname = 'name'
     AND rw.ev_class <> d.refobjid;
  LOOP
    SELECT array_agg(DISTINCT rw.ev_class::regclass::text) INTO v_more
      FROM pg_depend d JOIN pg_rewrite rw ON rw.oid = d.objid
      JOIN pg_attribute at ON at.attrelid = d.refobjid AND at.attnum = d.refobjsubid
     WHERE d.classid = 'pg_rewrite'::regclass AND d.refobjid::regclass::text = ANY (v_views)
       AND rw.ev_class <> d.refobjid AND at.attname ~ '(name|account|label)$'
       AND NOT (rw.ev_class::regclass::text = ANY (v_views));
    EXIT WHEN v_more IS NULL;
    v_views := v_views || v_more;
  END LOOP;
  IF cardinality(v_views) < 10 THEN RAISE EXCEPTION 'FAIL [Riegel] zu wenige Views gefunden: %', v_views; END IF;

  FOREACH v IN ARRAY v_views LOOP
    EXECUTE format('SELECT jsonb_agg(to_jsonb(x)) FROM %s x', v) INTO j;
    IF j IS NULL OR j::text NOT LIKE '%Kanarie%' THEN v_missing := v_missing || v; CONTINUE; END IF;
    PERFORM pg_temp.check(v, j);
  END LOOP;
  IF cardinality(v_missing) > 0 THEN
    RAISE EXCEPTION 'FAIL [Riegel] View ohne Kanarien-Zeile (Fixture oben ergaenzen): %', v_missing;
  END IF;
  RAISE NOTICE 'PASS [1] % Views mit Kontonamen haben eine Kanarien-Zeile', cardinality(v_views);
END $$;

-- (2) Anzeige-fns
DO $$
DECLARE
  t       date := CURRENT_DATE;
  v_owner text := (SELECT id FROM pg_temp.app_fx WHERE key = 'p_owner');
  v_giro int := (SELECT id FROM finance.accounts WHERE name = 'Kanarie Wiesengiro');
  v_pot int := (SELECT id FROM finance.accounts WHERE name = 'Kanarie Sparhafen');
  v_depot int := (SELECT id FROM finance.accounts WHERE name = 'Kanarie Kursdepot');
  v_rp int := (SELECT id FROM finance.recurring_payments WHERE name = 'Kanarien-Zubringer');
  v_goal int := (SELECT id FROM finance.savings_goals WHERE name = 'Kanarien-Ziel');
BEGIN
  PERFORM pg_temp.check('fn_list_card_accounts', finance.fn_list_card_accounts(jsonb_build_object('person_id', v_owner)));
  PERFORM pg_temp.check('fn_list_card_recurring', finance.fn_list_card_recurring(jsonb_build_object('person_id', v_owner)));
  PERFORM pg_temp.check('fn_list_card_insurances', finance.fn_list_card_insurances(jsonb_build_object('person_id', v_owner)));
  PERFORM pg_temp.check('fn_list_card_loans', finance.fn_list_card_loans(jsonb_build_object('person_id', v_owner)));
  PERFORM pg_temp.check('fn_advisor_snapshot', finance.fn_advisor_snapshot());
  PERFORM pg_temp.check('fn_emergency_reserve_status', finance.fn_emergency_reserve_status());
  PERFORM pg_temp.check('fn_emergency_reserve_candidates', to_jsonb(finance.fn_emergency_reserve_candidates()));
  PERFORM pg_temp.check('fn_account_register', finance.fn_account_register());
  PERFORM pg_temp.check('fn_bookable_account_reason', to_jsonb(finance.fn_bookable_account_reason(v_depot)));
  PERFORM pg_temp.check('fn_resolve_account_by_number', to_jsonb(finance.fn_resolve_account_by_number('4711000815')));
  PERFORM pg_temp.check('fn_entity_name_report', to_jsonb(finance.fn_entity_name_report('account', 'Kanarie Wiesengiro')));
  PERFORM pg_temp.check('fn_find_holding', finance.fn_find_holding(jsonb_build_object('depot_name', 'Kanarie Kursdepot', 'isin', 'XX0000000000')));
  PERFORM pg_temp.check('fn_holding_price_status', (SELECT jsonb_agg(to_jsonb(x)) FROM finance.fn_holding_price_status() x));
  PERFORM pg_temp.check('fn_savings_goal_sources', to_jsonb(finance.fn_savings_goal_sources(v_goal)));
  PERFORM pg_temp.check('fn_savings_funding_fold', finance.fn_savings_funding_fold(ARRAY[v_pot, v_giro], true));
  PERFORM pg_temp.check('fn_reserve_breach', to_jsonb(finance.fn_reserve_breach(v_pot)));
  PERFORM pg_temp.check('fn_handoff_ref_state', to_jsonb(finance.fn_handoff_ref_state('recurring_payment', v_rp)));
  PERFORM pg_temp.check('fn_transfer_free_end', to_jsonb(finance.fn_transfer_free_end(v_rp)));
  PERFORM pg_temp.check('fn_create_account dup', finance.fn_create_account(jsonb_build_object('name', 'Kanarie Wiesengiro',
            'account_type', 'cash', 'currency', 'EUR')));
  PERFORM pg_temp.check('fn_create_account Nummer', finance.fn_create_account(jsonb_build_object('name', 'Kanarien-Neu',
            'account_type', 'cash', 'currency', 'EUR', 'account_number', '4711000815')));
  PERFORM pg_temp.check('fn_advisor_review', to_jsonb(finance.fn_advisor_review('finance')));
END $$;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM canary_fail) THEN
    RAISE EXCEPTION 'FAIL [Konto ohne Zeichen] %', (SELECT string_agg(what, ' || ' ORDER BY what) FROM canary_fail);
  END IF;
  RAISE NOTICE 'PASS [2] Views und Anzeige-fns nennen Konten mit Zeichen';
END $$;

ROLLBACK;
