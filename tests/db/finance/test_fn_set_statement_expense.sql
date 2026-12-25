-- tests/db/finance/test_fn_set_statement_expense.sql
-- Einzelausgabe eines Auszugs umsortieren (Alltag <-> Sonderausgabe) ueber fn_set_account (expense_id, expense_kind):
-- die Schaetzung zieht mit, Karte mit vorher/nachher, Ablehnungen ohne Write; Zuruecknehmen des Auszugs loescht die Zeilen.
BEGIN;
DO $$
DECLARE
  t DATE := CURRENT_DATE;
  v_a INT; v_b INT; s_old INT; s_new INT; e_shop INT; e_car INT; e_first INT; r JSONB; v_n INT;
BEGIN
  UPDATE core.config SET value = default_value WHERE category = 'finance' AND key IN ('everyday_oneoff_eur', 'everyday_list_eur', 'everyday_min_months', 'everyday_window_months');
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_ex_a__', 'cash', 'EUR', 'active') RETURNING id INTO v_a;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_ex_b__', 'cash', 'EUR', 'active') RETURNING id INTO v_b;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count,
                                       unmatched_out, unmatched_in, oneoff_out, oneoff_threshold, expense_threshold)
  VALUES (v_a, t - 94, t - 65, 2000, 1800, 'EUR', 1, 0, -200, 0, 0, 250, 100) RETURNING id INTO s_old;
  -- 60 Tage: -1300 raus, davon -640 Sonderausgabe und -180 Alltag -> (1300-640)/60 = 11.00 je Tag
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count,
                                       unmatched_out, unmatched_in, oneoff_out, oneoff_threshold, expense_threshold)
  VALUES (v_a, t - 64, t - 5, 2000, 700, 'EUR', 5, 0, -1300, 0, -640, 250, 100) RETURNING id INTO s_new;
  INSERT INTO finance.statement_expenses (statement_id, expense_date, payee, amount, is_oneoff) VALUES (s_old, t - 80, 'Laden', -150, false) RETURNING id INTO e_first;
  INSERT INTO finance.statement_expenses (statement_id, expense_date, payee, amount, is_oneoff) VALUES (s_new, t - 40, 'Moebelhaus', -640, true) RETURNING id INTO e_shop;
  INSERT INTO finance.statement_expenses (statement_id, expense_date, payee, amount, is_oneoff) VALUES (s_new, t - 30, 'Werkstatt', -180, false) RETURNING id INTO e_car;
  IF (SELECT per_day FROM finance.fn_account_everyday_per_day(v_a)) IS DISTINCT FROM -11.00::numeric THEN RAISE EXCEPTION 'FAIL [0 Ausgangslage]'; END IF;

  -- [1] Werkstatt wird Sonderausgabe: (1300-640-180)/60 = 8.00; Snapshot am Auszug bleibt
  r := finance.fn_set_account(jsonb_build_object('account_id', v_a, 'expense_id', e_car::text, 'expense_kind', 'oneoff', 'name', '', 'everyday_default', ''));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR r->>'expense_kind' <> 'oneoff' OR (r->>'account_id')::int <> v_a
     OR (r->>'everyday_per_month')::numeric IS DISTINCT FROM (SELECT -per_month FROM finance.fn_account_everyday_per_day(v_a))
     OR (SELECT per_day FROM finance.fn_account_everyday_per_day(v_a)) IS DISTINCT FROM -8.00::numeric
     OR (SELECT oneoff_out FROM finance.bank_statements WHERE id = s_new) <> -640 THEN
    RAISE EXCEPTION 'FAIL [1a Wirkung]: %', r; END IF;
  -- Karte: Empfaenger als Objekt, Betrag gross, Einordnung und Schaetzung je mit bisherigem Wert
  IF (SELECT count(*) FROM jsonb_array_elements(r->'card_lines') l WHERE (l->>'object')::boolean AND l->>'value' = 'Werkstatt') <> 1
     OR (SELECT (l->>'value')::numeric FROM jsonb_array_elements(r->'card_lines') l WHERE (l->>'headline')::boolean) IS DISTINCT FROM 180
     OR (SELECT count(*) FROM jsonb_array_elements(r->'card_lines') l WHERE l ? 'before') <> 2 THEN
    RAISE EXCEPTION 'FAIL [1b Karte]: %', r->'card_lines'; END IF;

  -- [2] und zurueck; noch einmal dasselbe -> Ablehnung ohne Write
  r := finance.fn_set_account(jsonb_build_object('account_id', v_a, 'expense_id', e_car, 'expense_kind', 'everyday'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT per_day FROM finance.fn_account_everyday_per_day(v_a)) IS DISTINCT FROM -11.00::numeric THEN
    RAISE EXCEPTION 'FAIL [2a zurueck]: %', r; END IF;
  r := finance.fn_set_account(jsonb_build_object('account_id', v_a, 'expense_id', e_car, 'expense_kind', 'everyday'));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' <> 'already_set' THEN RAISE EXCEPTION 'FAIL [2b schon so]: %', r; END IF;

  -- [3] Ablehnungen: fremdes Konto, unbekannt, ungueltige Art, Art ohne Ausgabe, zusammen mit anderen Feldern
  r := finance.fn_set_account(jsonb_build_object('account_id', v_b, 'expense_id', e_car, 'expense_kind', 'oneoff'));
  IF r->>'code' IS DISTINCT FROM 'expense_unknown' THEN RAISE EXCEPTION 'FAIL [3a fremdes Konto]: %', r; END IF;
  r := finance.fn_set_account(jsonb_build_object('account_id', v_a, 'expense_id', 'abc', 'expense_kind', 'oneoff'));
  IF r->>'code' IS DISTINCT FROM 'expense_unknown' THEN RAISE EXCEPTION 'FAIL [3b keine Zahl]: %', r; END IF;
  r := finance.fn_set_account(jsonb_build_object('account_id', v_a, 'expense_id', e_car, 'expense_kind', 'urlaub'));
  IF r->>'code' IS DISTINCT FROM 'invalid_kind' THEN RAISE EXCEPTION 'FAIL [3c Art]: %', r; END IF;
  r := finance.fn_set_account(jsonb_build_object('account_id', v_a, 'expense_kind', 'oneoff'));
  IF r->>'code' IS DISTINCT FROM 'expense_unknown' THEN RAISE EXCEPTION 'FAIL [3d ohne Ausgabe]: %', r; END IF;
  r := finance.fn_set_account(jsonb_build_object('account_id', v_a, 'expense_id', e_car, 'expense_kind', 'oneoff', 'everyday_amount', '400'));
  IF r->>'code' IS DISTINCT FROM 'conflicting_input' THEN RAISE EXCEPTION 'FAIL [3e gemischt]: %', r; END IF;
  IF (SELECT is_oneoff FROM finance.statement_expenses WHERE id = e_car) THEN RAISE EXCEPTION 'FAIL [3f Ablehnung schrieb]'; END IF;

  -- [4] ohne Wirkung auf die Schaetzung (fruehester Auszug zaehlt nie): kein vorher/nachher, dafuer ein Hinweis
  r := finance.fn_set_account(jsonb_build_object('account_id', v_a, 'expense_id', e_first, 'expense_kind', 'oneoff'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT count(*) FROM jsonb_array_elements(r->'card_lines') l WHERE l ? 'before') <> 1
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(r->'card_lines') l WHERE l->>'value' = 'finance.note.expense_no_effect') THEN
    RAISE EXCEPTION 'FAIL [4 ohne Wirkung]: %', r; END IF;

  -- [5] Lese-View: positiver Betrag, Art als Wort
  IF (SELECT to_jsonb(v) - 'expense_id' - 'account_label' FROM finance.large_expenses v WHERE v.expense_id = e_shop) IS DISTINCT FROM
     jsonb_build_object('account_id', v_a, 'account_name', '__t_ex_a__', 'currency', 'EUR', 'expense_date', t - 40, 'payee', 'Moebelhaus', 'amount', 640.00, 'expense_kind', 'oneoff') THEN
    RAISE EXCEPTION 'FAIL [5 View]: %', (SELECT to_jsonb(v) FROM finance.large_expenses v WHERE v.expense_id = e_shop); END IF;

  -- [6] nie mehr Sonderausgaben als Abgaenge (Verrechnung mit dem Gegenkonto): Schaetzung nie positiv
  UPDATE finance.bank_statements SET unmatched_out = -500, oneoff_out = -500 WHERE id = s_new;
  IF (SELECT per_day FROM finance.fn_account_everyday_per_day(v_a)) IS DISTINCT FROM 0.00::numeric THEN RAISE EXCEPTION 'FAIL [6 Untergrenze]'; END IF;

  -- [7] Auszug weg -> Zeilen weg; Betrag nie positiv
  DELETE FROM finance.bank_statements WHERE id = s_new;
  SELECT count(*) INTO v_n FROM finance.statement_expenses WHERE id IN (e_shop, e_car);
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL [7a CASCADE]'; END IF;
  BEGIN
    INSERT INTO finance.statement_expenses (statement_id, expense_date, amount, is_oneoff) VALUES (s_old, t, 5, false);
    RAISE EXCEPTION 'FAIL [7b positiver Betrag angenommen]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS fn_set_statement_expense: Wirkung, Karte, Ablehnungen, View, CASCADE';
END $$;

-- Rolle des Werkzeugs: finance_rw schreibt, finance_ro liest die View
DO $$
DECLARE v_a INT; v_s INT; v_e INT; r JSONB;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_ex_r__', 'cash', 'EUR', 'active') RETURNING id INTO v_a;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count,
                                       unmatched_out, unmatched_in, oneoff_threshold, expense_threshold)
  VALUES (v_a, CURRENT_DATE - 40, CURRENT_DATE - 10, 500, 300, 'EUR', 1, 0, -200, 0, 250, 100) RETURNING id INTO v_s;
  INSERT INTO finance.statement_expenses (statement_id, expense_date, payee, amount, is_oneoff) VALUES (v_s, CURRENT_DATE - 20, 'Laden', -200, false) RETURNING id INTO v_e;
  SET LOCAL ROLE finance_rw;
  r := finance.fn_set_statement_expense(jsonb_build_object('account_id', v_a, 'expense_id', v_e, 'expense_kind', 'oneoff'));
  RESET ROLE;
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [R1 finance_rw]: %', r; END IF;
  SET LOCAL ROLE finance_ro;
  PERFORM 1 FROM finance.large_expenses WHERE expense_id = v_e AND expense_kind = 'oneoff';
  IF NOT FOUND THEN RESET ROLE; RAISE EXCEPTION 'FAIL [R2 finance_ro liest]'; END IF;
  RESET ROLE;
  RAISE NOTICE 'PASS Rollen';
END $$;
ROLLBACK;
