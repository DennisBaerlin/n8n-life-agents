-- tests/db/finance/test_fn_price_increases.sql
-- finance.fn_price_increases: faellige Preiserhoehungen aus per Kontoauszug gebuchten Terminen einer Konsum-Kette
-- (erster hoeherer Termin genuegt; Schwellen spending_price_pct/_abs; schwankende Reihe nie; selbst eingetragener Betrag
-- nie; aelter als spending_price_max_age_days nie; schon gemeldet nie; Hand-Buchungen zaehlen nicht; Kredit/Uebertrag/
-- Einnahme nie; Kette ueber Split per Wurzel; Haushalts-Konto -> Owner; Jahreswert der Differenz; Kontoname je Meldung). Erfundene Werte.
BEGIN;
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__t_pu_own__', 'Erika Mustermann', 'owner'),
  ('__t_pu_mem__', 'Max Mustermann', 'partner'), ('__t_pu_kid__', 'Mia Mustermann', 'child')
  ON CONFLICT (person_id) DO NOTHING;
DO $$
DECLARE
  t     date := CURRENT_DATE;
  v_acc int; v_acc2 int; v_stmt int; v_owner text;
  r_fit int; r_tel int; r_hand int; r_low int; r_gym int; r_inc int; r_year int; r_self int; r_self2 int; r_old int;
  r_dip int; r_step int; r_end int;
  v_res jsonb; v_it jsonb;
BEGIN
  v_owner := (SELECT person_id FROM agent.persons WHERE role = 'owner' ORDER BY person_id LIMIT 1);
  v_acc := (finance.fn_create_account(jsonb_build_object('name', '__t_pu_giro__', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '5000', 'opening_balance_date', to_char(t - 400, 'YYYY-MM-DD')))->>'account_id')::int;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_acc, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt;

  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Fitness', v_acc, -29.90, 'month', t - 150, t - 150) RETURNING id INTO r_fit;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Telefon', v_acc, -20, 'month', t - 150, t - 150) RETURNING id INTO r_tel;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Zeitung', v_acc, -10, 'month', t - 150, t - 150) RETURNING id INTO r_hand;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Musik', v_acc, -9.99, 'month', t - 150, t - 150) RETURNING id INTO r_low;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Gehalt', v_acc, 2000, 'month', t - 150, t - 150) RETURNING id INTO r_inc;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Jahresabo', v_acc, -60, 'year', t - 400, t - 400) RETURNING id INTO r_year;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Verein', v_acc, -15, 'month', t - 150, t - 150) RETURNING id INTO r_self;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Altabo', v_acc, -5, 'month', t - 300, t - 300) RETURNING id INTO r_old;

  -- Fitness: 29,90 / 34,90 / 34,90 per Auszug -> faellig ab dem ersten hoeheren Termin (Wechselpunkt; Diff 5, Jahr 60),
  -- auch wenn der naechste Auszug vor der Meldung kam
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_fit, 'due_date', t - 90));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_fit, 'due_date', t - 60, 'amount', 34.90));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_fit, 'due_date', t - 30, 'amount', 34.90));
  -- Telefon schwankt: 20 / 25 / 21 / 30 -> nie
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_tel, 'due_date', t - 120, 'amount', 20));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_tel, 'due_date', t - 90, 'amount', 25));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_tel, 'due_date', t - 60, 'amount', 21));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_tel, 'due_date', t - 30, 'amount', 30));
  -- Zeitung: hoeherer Betrag nur als Hand-Buchung (ohne Auszug) -> nie
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_hand, 'due_date', t - 60));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_hand, 'due_date', t - 30, 'amount', 14));
  -- Musik: 9,99 -> 10,49 (+5,0 %, aber +0,50 EUR < 1) -> nie
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_low, 'due_date', t - 60));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_low, 'due_date', t - 30, 'amount', 10.49));
  -- Gehalt steigt -> nie (Einnahme)
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_inc, 'due_date', t - 60));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_inc, 'due_date', t - 30, 'amount', 2200));
  -- Jahresabo: 60 -> 72 nach einem Jahr -> faellig, Jahreswert 12
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_year, 'due_date', t - 400));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_year, 'due_date', t - 35, 'amount', 72));
  -- Verein: der Nutzer traegt 18 EUR vorher selbst ein (Split vor dem Auszug), dann bucht der Auszug 18 -> nie
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_self, 'due_date', t - 60));
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', r_self, 'amount', 18, 'valid_from', t - 45));
  r_self2 := (v_res->>'recurring_payment_id')::int;
  UPDATE finance.recurring_payments SET created_at = now() - interval '20 days' WHERE id = r_self2;
  UPDATE finance.bank_statements SET created_at = now() - interval '2 days' WHERE id = v_stmt;
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_self2, 'due_date', t - 30, 'amount', 18));
  -- Altabo: Erhoehung vor 100 Tagen (aelter als 60) -> nie
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_old, 'due_date', t - 130));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_old, 'due_date', t - 100, 'amount', 8));

  -- Rabatt-Monat: 20 / 20 / 15 / 20 -> nie (der alte Preis 15 ist kein stabiler Preis)
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Kurs', v_acc, -20, 'month', t - 150, t - 150) RETURNING id INTO r_dip;
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_dip, 'due_date', t - 120));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_dip, 'due_date', t - 90));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_dip, 'due_date', t - 60, 'amount', 15));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_dip, 'due_date', t - 30));
  -- fruehere Preisaenderung: 10 / 10 / 12 / 12 / 15 -> faellig (12 -> 15), die alte Stufe 10 -> 12 stoert nicht
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Cloud', v_acc, -10, 'month', t - 180, t - 180) RETURNING id INTO r_step;
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_step, 'due_date', t - 150));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_step, 'due_date', t - 120));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_step, 'due_date', t - 90, 'amount', 12));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_step, 'due_date', t - 60, 'amount', 12));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_step, 'due_date', t - 30, 'amount', 15));
  -- beendete Zahlung mit hoeherer Schlussrechnung -> nie
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from, valid_to)
    VALUES ('Beispiel-Handy', v_acc, -20, 'month', t - 150, t - 150, t - 10) RETURNING id INTO r_end;
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_end, 'due_date', t - 60));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_end, 'due_date', t - 30, 'amount', 30));

  -- alle Buchungen ausser Zeitung (Hand) stammen aus dem Auszug
  UPDATE finance.transactions SET bank_statement_id = v_stmt
   WHERE account_id = v_acc AND recurring_payment_id IS NOT NULL
     AND NOT (recurring_payment_id = r_hand AND recurring_due_date = t - 30);

  v_res := finance.fn_price_increases('{}'::jsonb);
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [ok]: %', v_res; END IF;
  -- nur Fitness, Jahresabo und Cloud
  IF (SELECT count(*) FROM jsonb_array_elements(v_res->'items') i
       WHERE (i->>'root_id')::int IN (r_fit, r_tel, r_hand, r_low, r_inc, r_year, r_self, r_old, r_dip, r_step, r_end)) <> 3
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'items') i
                     WHERE (i->>'root_id')::int = r_step AND (i->>'amount_old')::numeric = 12 AND (i->>'amount_new')::numeric = 15) THEN
    RAISE EXCEPTION 'FAIL [Auswahl]: %', v_res; END IF;
  SELECT i INTO v_it FROM jsonb_array_elements(v_res->'items') i WHERE (i->>'root_id')::int = r_fit;
  IF v_it IS NULL OR (v_it->>'amount_old')::numeric <> 29.90 OR (v_it->>'amount_new')::numeric <> 34.90
     OR (v_it->>'diff')::numeric <> 5.00 OR (v_it->>'annual')::numeric <> 60.00 OR v_it->>'per' <> 'month'
     OR (v_it->>'due_date')::date <> t - 60 OR v_it->>'recipient_person_id' IS DISTINCT FROM v_owner
     OR v_it->>'currency' <> 'EUR' OR (v_it->>'account_id')::int <> v_acc
     OR v_it->>'account_label' <> finance.fn_account_label(NULL, 'cash', '__t_pu_giro__') OR v_it->>'account_label' NOT LIKE '🏦 %' THEN
    RAISE EXCEPTION 'FAIL [Fitness]: %', v_it; END IF;
  SELECT i INTO v_it FROM jsonb_array_elements(v_res->'items') i WHERE (i->>'root_id')::int = r_year;
  IF v_it IS NULL OR (v_it->>'annual')::numeric <> 12.00 OR v_it->>'per' <> 'year' THEN
    RAISE EXCEPTION 'FAIL [Jahresabo]: %', v_it; END IF;
  -- Reihenfolge: groesste Jahres-Mehrbelastung zuerst
  IF (v_res->'items'->0->>'root_id')::int <> r_fit THEN RAISE EXCEPTION 'FAIL [Reihenfolge]: %', v_res; END IF;

  -- schon gemeldet -> nicht wieder; offen und aelter als spending_price_reask_days -> noch einmal; zweimal gefragt -> nie
  INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
  VALUES (r_fit, 3490, 2990, t - 60, v_owner);
  v_res := finance.fn_price_increases('{}'::jsonb);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'items') i WHERE (i->>'root_id')::int = r_fit) THEN
    RAISE EXCEPTION 'FAIL [schon gemeldet]: %', v_res; END IF;
  UPDATE finance.price_up_notices SET asked_at = now() - interval '8 days' WHERE root_id = r_fit;
  v_res := finance.fn_price_increases('{}'::jsonb);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'items') i WHERE (i->>'root_id')::int = r_fit) THEN
    RAISE EXCEPTION 'FAIL [Nachfrage]: %', v_res; END IF;
  UPDATE finance.price_up_notices SET ask_count = 2 WHERE root_id = r_fit;
  v_res := finance.fn_price_increases('{}'::jsonb);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'items') i WHERE (i->>'root_id')::int = r_fit) THEN
    RAISE EXCEPTION 'FAIL [hoechstens zweimal]: %', v_res; END IF;
  UPDATE finance.price_up_notices SET ask_count = 1, status = 'wrong', answered_at = now() WHERE root_id = r_fit;
  v_res := finance.fn_price_increases('{}'::jsonb);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'items') i WHERE (i->>'root_id')::int = r_fit) THEN
    RAISE EXCEPTION 'FAIL [beantwortet nie wieder]: %', v_res; END IF;

  -- Mitglieds-Konto -> Mitglied ist Empfaenger; Kinder-Konto -> Owner
  UPDATE finance.accounts SET owner_person_id = '__t_pu_mem__' WHERE id = v_acc;
  v_res := finance.fn_price_increases('{}'::jsonb);
  IF (SELECT i->>'recipient_person_id' FROM jsonb_array_elements(v_res->'items') i WHERE (i->>'root_id')::int = r_year)
     IS DISTINCT FROM '__t_pu_mem__' THEN
    RAISE EXCEPTION 'FAIL [Mitglied Empfaenger]: %', v_res; END IF;
  UPDATE finance.accounts SET owner_person_id = '__t_pu_kid__' WHERE id = v_acc;
  v_res := finance.fn_price_increases('{}'::jsonb);
  IF (SELECT i->>'recipient_person_id' FROM jsonb_array_elements(v_res->'items') i WHERE (i->>'root_id')::int = r_year)
     IS DISTINCT FROM v_owner THEN
    RAISE EXCEPTION 'FAIL [Kinder-Konto -> Owner]: %', v_res; END IF;
  RAISE NOTICE 'PASS fn_price_increases [Wechselpunkt, Schwellen, schwankend, Rabatt-Monat, fruehere Stufe, beendet, Hand, Einnahme, Jahr, selbst eingetragen, alt, gemeldet/Nachfrage, Empfaenger, Konto-Angabe, Reihenfolge]';
END $$;

-- Kette ohne gespeicherten Namen (Versicherung): name = Art + Bezugsname als tpl, Karte und Bild tragen ihn als Parameter
DO $$
DECLARE
  t date := CURRENT_DATE;
  v_acc int; v_stmt int; v_rp int; v_it jsonb; v_card jsonb; v_lbl jsonb;
BEGIN
  v_acc := (finance.fn_create_account(jsonb_build_object('name', '__t_pu_giro2__', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '5000', 'opening_balance_date', to_char(t - 400, 'YYYY-MM-DD')))->>'account_id')::int;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_acc, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt;
  v_rp := (finance.fn_create_insurance(jsonb_build_object('name', '__t_pu_glasbruch__', 'premium_amount', 29.90,
              'schedule_unit', 'month', 'first_payment_date', to_char(t - 150, 'YYYY-MM-DD'), 'debit_account_id', v_acc))
           ->>'recurring_payment_id')::int;
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 90));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 60, 'amount', 34.90));
  UPDATE finance.transactions SET bank_statement_id = v_stmt WHERE recurring_payment_id = v_rp;
  SELECT i INTO v_it FROM jsonb_array_elements(finance.fn_price_increases('{}'::jsonb)->'items') i WHERE (i->>'head_id')::int = v_rp;
  v_lbl := core.fn_ui_tpl('finance.recurring_name.insurance', jsonb_build_object('name', '__t_pu_glasbruch__'));
  IF v_it IS NULL OR v_it->'name' IS DISTINCT FROM v_lbl THEN RAISE EXCEPTION 'FAIL [Name aus der Art]: %', v_it; END IF;
  v_card := finance.fn_price_up_card(v_it, NULL);
  IF v_card->'card'->'lines'->0->'params'->'name'->'params'->'name' IS DISTINCT FROM v_lbl
     OR v_card->'card'->'picture'->'data'->'rows'->0->'name' IS DISTINCT FROM v_lbl
     OR v_card->'card'->'picture'->'caption'->'params'->'name' IS DISTINCT FROM v_lbl THEN
    RAISE EXCEPTION 'FAIL [Karte und Bild mit Name aus der Art]: %', v_card; END IF;
  RAISE NOTICE 'PASS fn_price_increases [Kette ohne gespeicherten Namen: Art + Bezugsname in Meldung, Karte und Bild]';
END $$;
ROLLBACK;
