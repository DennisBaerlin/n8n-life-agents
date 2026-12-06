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
--   (3) Monats-Check-Kette, Bank-Datei und Ersteinrichtung bestehen Regel R (eigene Konten mit Bank-Profil).
-- Mini-App-Bildschirme (fn_app_screen_*) folgen mit eigenem Plan und stehen hier noch nicht.
BEGIN;
\ir ../../util/util_app_household.sql

CREATE TEMP TABLE canary (name text, label text, emoji text) ON COMMIT DROP;

-- Anzahl nicht ueberlappender Vorkommen von p_sub in p_s
CREATE FUNCTION pg_temp.n26(p_d date, p_partner text, p_amt text)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(p_d::text, p_d::text, p_partner, '', 'Presentment', '', 'Hauptkonto', p_amt, '', '', '');
$$;
CREATE FUNCTION pg_temp.tr_buy(p_d date, p_sh text, p_amt text, p_id text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(p_d::text || 'T10:00:00Z', p_d::text, 'DEFAULT', 'TRADING', 'BUY', 'FUND', 'Muster ETF', 'IE00KANARIE2',
                             p_sh, '', p_amt, '', '', 'EUR', '', '', '', '', p_id, '', '', '', '');
$$;
CREATE FUNCTION pg_temp.bd(p_d date, p_in text, p_bal text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(to_char(p_d, 'FMMM/FMDD/YYYY'), 'Go & Grow returns', p_in, '', p_bal);
$$;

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
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Kanarien-Abo', v_giro, -4.15, 'month', t - 20, t - 20);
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
  PERFORM pg_temp.check('fn_list_card_subscriptions', finance.fn_list_card_subscriptions(jsonb_build_object('person_id', v_owner)));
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

-- (3) Monats-Check-Kette, Bank-Datei, Ersteinrichtung
DO $$
DECLARE
  t       date := core.fn_today();
  ps      date := date_trunc('month', core.fn_today() - 45)::date;
  pe      date := (date_trunc('month', core.fn_today() - 45) + interval '1 month - 1 day')::date;
  v_iban  text := 'DE66500105174400000002';
  v_n26h  jsonb := '["Booking Date","Value Date","Partner Name","Partner Iban","Type","Payment Reference","Account Name","Amount (EUR)","Original Amount","Original Currency","Exchange Rate"]';
  v_trh   jsonb := '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]';
  v_n1 int; v_n2 int; v_kasse int; v_hdepot int; v_zins int;
  v_n26 jsonb; v_tr jsonb; v_bd jsonb; v_p jsonb; r jsonb;
BEGIN
  -- nur die Konten dieses Blocks tragen ein Export-Profil
  UPDATE finance.accounts SET status = 'closed' WHERE finance.fn_bank_export_account_profile(id) IS NOT NULL;
  v_n1 := (finance.fn_create_account(jsonb_build_object('name', 'Kanarie Nordkonto', 'account_type', 'cash', 'currency', 'EUR',
             'bank', 'N26', 'opening_balance', 1000, 'opening_balance_date', (t - 30)::text))->>'account_id')::int;
  v_n2 := (finance.fn_create_account(jsonb_build_object('name', 'Kanarie Nebenkonto', 'account_type', 'cash', 'currency', 'EUR',
             'bank', 'N26', 'account_number', v_iban, 'opening_balance', 50, 'opening_balance_date', (t - 30)::text))->>'account_id')::int;
  v_kasse := (finance.fn_create_account(jsonb_build_object('name', 'Kanarie Handelskasse', 'account_type', 'cash', 'currency', 'EUR',
             'bank', 'Trade Republic', 'opening_balance', 1000, 'opening_balance_date', (t - 20)::text))->>'account_id')::int;
  v_hdepot := (finance.fn_create_account(jsonb_build_object('name', 'Kanarie Handelsdepot', 'account_type', 'stocks_depot',
             'currency', 'EUR', 'settlement_id', v_kasse))->>'account_id')::int;
  v_zins := (finance.fn_create_account(jsonb_build_object('name', 'Kanarie Zinstopf', 'account_type', 'p2p', 'bank', 'Bondora',
             'currency', 'EUR', 'opening_balance', 105))->>'account_id')::int;
  UPDATE finance.accounts a SET emoji = e.emoji
    FROM (VALUES (v_n1, '💎'), (v_n2, '🌴'), (v_kasse, '🎯'), (v_hdepot, '🚗'), (v_zins, '🎁')) e(id, emoji) WHERE a.id = e.id;
  INSERT INTO canary
    SELECT a.name, finance.fn_account_label(a.emoji, a.account_type, a.name), finance.fn_account_emoji(a.emoji, a.account_type)
      FROM finance.accounts a WHERE a.id IN (v_n1, v_n2, v_kasse, v_hdepot, v_zins);

  -- Auszug mit Uebertrag auf das zweite eigene Konto
  v_p := jsonb_build_object('account_name', 'Kanarie Nordkonto', 'currency', 'EUR', 'period_start', (t - 20)::text,
           'period_end', (t - 5)::text, 'opening_balance', 1000, 'closing_balance', 900, 'lines', jsonb_build_array(
             jsonb_build_object('date', (t - 10)::text, 'amount', -100, 'counterparty', 'Eigener Name', 'counterparty_iban', v_iban)));
  PERFORM pg_temp.check('fn_statement_match', finance.fn_statement_match(v_n1, t - 21, t - 5, v_p->'lines'));
  r := finance.fn_statement_prepare(v_p);
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Vorschau: %', r; END IF;
  PERFORM pg_temp.check('fn_statement_prepare', r);
  r := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', r->>'fingerprint'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Buchen: %', r; END IF;
  PERFORM pg_temp.check('fn_apply_bank_statement', r);
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_n2, 77, t - 8, 'other');
  PERFORM pg_temp.check('fn_statement_diff_candidates', finance.fn_statement_diff_candidates(v_n1,
            '[{"for": "difference", "amount": -77}]'::jsonb, t - 20, t - 5));
  -- Gegenkonto spaeter abgeglichen -> der Void lehnt ab und nennt es
  UPDATE finance.accounts SET last_reconciled_at = t - 5 WHERE id = v_n2;
  r := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_n1));
  IF r->>'code' IS DISTINCT FROM 'partner_reconciled' THEN RAISE EXCEPTION 'SETUP Void: %', r; END IF;
  PERFORM pg_temp.check('fn_void_bank_statement', r);

  -- Bank-Datei: zwei Konten derselben Bank -> Kandidaten, mit Name -> das Konto
  v_n26 := jsonb_build_object('rows', jsonb_build_array(v_n26h, pg_temp.n26(t - 4, 'Kiosk Test', '-3.50')));
  PERFORM pg_temp.check('fn_bank_export_facts Auswahl', finance.fn_bank_export_facts(jsonb_build_object('table', v_n26)));
  PERFORM pg_temp.check('fn_bank_export_resolve_account Auswahl', finance.fn_bank_export_resolve_account(NULL, 'n26_v1', '["EUR"]'));
  PERFORM pg_temp.check('fn_bank_export_resolve_account falsche Bank',
            finance.fn_bank_export_resolve_account('Kanarie Zinstopf', 'n26_v1', '["EUR"]'));
  PERFORM pg_temp.check('fn_bank_export_load',
            finance.fn_bank_export_load(jsonb_build_object('account_name', 'Kanarie Nordkonto', 'table', v_n26)));

  -- Bestandsuebernahme -> Einzelkaeufe, einer davon nach dem Kontostart
  r := finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed', true, 'depot_id', v_hdepot, 'settlement_id', v_kasse,
         'isin', 'IE00KANARIE2', 'symbol', 'MUS', 'name', 'Muster ETF', 'shares', 10, 'price_per_share', 25, 'order_fee', 0,
         'transaction_date', (t - 5)::text, 'existing_position', true));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Uebernahme: %', r; END IF;
  v_tr := jsonb_build_object('rows', jsonb_build_array(v_trh, pg_temp.tr_buy(t - 40, '7.0000000000', '-175.00', 'k-01'),
            pg_temp.tr_buy(t - 8, '3.0000000000', '-75.00', 'k-02')));
  r := finance.fn_replace_takeover_with_lots(jsonb_build_object('account_name', 'Kanarie Handelskasse', 'table', v_tr));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Einzelkaeufe: %', r; END IF;
  PERFORM pg_temp.check('fn_replace_takeover_with_lots', r);

  -- Datei mit gedrucktem Stand, Konto zu spaet angelegt -> Kontostart verschieben
  v_bd := jsonb_build_object('rows', jsonb_build_array(
        jsonb_build_array('Test Person', '', '', 'Summary', ''),
        jsonb_build_array(to_char(ps, 'FMMM/FMDD/YYYY') || '-' || to_char(pe, 'FMMM/FMDD/YYYY'), '', '', 'Opening', '100'),
        jsonb_build_array('', '', '', 'Payments in', '5'),
        jsonb_build_array('', '', '', 'Payments out', '0'),
        jsonb_build_array('', '', '', 'Closing', '105'),
        jsonb_build_array(), jsonb_build_array('All Goals'),
        jsonb_build_array('Date', 'Payment type', 'In', 'Out', 'Balance'),
        pg_temp.bd(ps, '2', '102'), pg_temp.bd(ps + 3, '3', '105')));
  PERFORM pg_temp.check('fn_setup_reanchor_plan', finance.fn_setup_reanchor_plan(v_zins, finance.fn_bank_export_normalize(v_bd)));
  r := finance.fn_setup_begin(jsonb_build_object('chat_id', 'canary', 'file_id', 'f1', 'table', v_bd));
  IF r->>'phase' IS DISTINCT FROM 'reanchor' THEN RAISE EXCEPTION 'SETUP Ersteinrichtung: %', r; END IF;
  PERFORM pg_temp.check('fn_setup_next', finance.fn_setup_next(jsonb_build_object('chat_id', 'canary', 'table', v_bd)));
END $$;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM canary_fail) THEN
    RAISE EXCEPTION 'FAIL [Konto ohne Zeichen] %', (SELECT string_agg(what, ' || ' ORDER BY what) FROM canary_fail);
  END IF;
  RAISE NOTICE 'PASS [2][3] Views und Anzeige-fns nennen Konten mit Zeichen';
END $$;

ROLLBACK;
