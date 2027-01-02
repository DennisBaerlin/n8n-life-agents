-- tests/db/finance/test_fn_bank_change_seen.sql
-- Zeigt ein Kontoauszug den neuen Betrag, ist die Aenderung bei der Bank erledigt: nichts mehr offen, keine Nachfrage, auch ohne Tipp.
-- Alles andere (alter Betrag, Buchung im Chat, nur ein neuer Tag) belegt nichts. Die Auszuege laufen durch fn_apply_bank_statement. Werte erfunden.
BEGIN;
DELETE FROM finance.bank_todos;
CREATE FUNCTION pg_temp.acct(p_bal numeric) RETURNS int LANGUAGE sql AS $f$
  SELECT (finance.fn_create_account(jsonb_build_object('name', '__bs_' || gen_random_uuid(), 'account_type', 'cash', 'currency', 'EUR', 'bank', 'Lindenbank', 'opening_balance', p_bal, 'opening_balance_date', (core.fn_today() - 130)::text))->>'account_id')::int;
$f$;
CREATE FUNCTION pg_temp.is(p_got text, p_want text, p_case text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: % statt %', p_case, p_got, p_want; END IF; RAISE NOTICE 'PASS [%]', p_case; END $f$;
-- Dauerauftrag ueber 1.200 seit vier Monaten, vor einem Monat (Termin d) auf 1.350 geaendert; der Punkt ist gemeldet
CREATE FUNCTION pg_temp.change(p_src int, p_tgt int, d date, p_amount numeric DEFAULT -1350, p_dom smallint DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $f$
DECLARE v_old int; v_new int; v_id int;
BEGIN
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, created_at)
  VALUES ('Ausgleich', p_src, p_tgt, -1200, 'month', 5, (d - interval '3 months')::date, (d - interval '3 months')::date, now() - interval '120 days') RETURNING id INTO v_old;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
  VALUES (p_src, -1200, (d - interval '1 month')::date, 'transfer', v_old, (d - interval '1 month')::date, gen_random_uuid());
  v_new := (finance.fn_split_recurring_payment(v_old, d, p_amount, NULL, NULL, p_dom, NULL, NULL, NULL)->>'recurring_payment_id')::int;
  PERFORM finance.fn_bank_note_recorded(v_new, 'bank_change');
  SELECT id INTO v_id FROM finance.bank_todos WHERE head_id = v_new AND status = 'open';
  UPDATE finance.bank_todos SET created_at = now() - interval '40 days', event_at = now(), first_sent_at = now() - interval '40 days' WHERE id = v_id;
  RETURN v_id;
END $f$;
CREATE FUNCTION pg_temp.statement(p_acct int, p_from date, p_to date, p_open numeric, p_day date, p_amount numeric, p_iban text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE s jsonb; r jsonb;
BEGIN
  s := jsonb_build_object('account_name', (SELECT name FROM finance.accounts WHERE id = p_acct), 'period_start', p_from, 'period_end', p_to, 'opening_balance', p_open, 'closing_balance', p_open + p_amount, 'currency', 'EUR',
       'lines', jsonb_build_array(jsonb_build_object('date', p_day, 'amount', p_amount, 'purpose', 'Ausgleich', 'counterparty', 'Ausgleich', 'counterparty_iban', p_iban)));
  r := finance.fn_apply_bank_statement(s || jsonb_build_object('fingerprint', finance.fn_statement_prepare(s)->>'fingerprint'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [Auszug]: %', r; END IF;
END $f$;

DO $$
DECLARE
  d date := (date_trunc('month', core.fn_today()) - interval '1 month')::date + 4;
  v_a int; v_h int; v_id int; v_rp int; v_next int; v_amt numeric; v_acct text; c text;
BEGIN
  FOREACH c IN ARRAY ARRAY['neuer Betrag', 'alter Betrag', 'im Chat gebucht', 'im Chat gebucht, im Auszug abgehakt'] LOOP
    v_a := pg_temp.acct(5000); v_h := pg_temp.acct(100);
    UPDATE finance.accounts SET account_number = 'KTO' || v_h WHERE id = v_h;
    v_id := pg_temp.change(v_a, v_h, d);
    v_rp := (SELECT head_id FROM finance.bank_todos WHERE id = v_id);
    PERFORM pg_temp.is(finance.fn_bank_todo_visible(v_id)::text, 'true', c || ': vorher offen');
    IF c LIKE 'im Chat%' THEN PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', d, 'transaction_date', d)); END IF;
    IF c <> 'im Chat gebucht' THEN
      v_amt := CASE c WHEN 'alter Betrag' THEN -1200 ELSE -1350 END;
      PERFORM pg_temp.statement(v_a, d - 3, d + 3, (SELECT balance FROM finance.account_balances WHERE account_id = v_a) - CASE WHEN c LIKE 'im Chat%' THEN v_amt ELSE 0 END, d, v_amt, 'KTO' || v_h);
    END IF;
    PERFORM pg_temp.is(finance.fn_bank_todo_visible(v_id)::text, (c IN ('alter Betrag', 'im Chat gebucht'))::text, c);
    CONTINUE WHEN c <> 'neuer Betrag';

    -- die naechste Aenderung ist ein eigener Punkt; „Vorher“ reicht nicht hinter die schon ausgefuehrte zurueck
    UPDATE finance.bank_statements SET created_at = now() - interval '5 days' WHERE account_id = v_a;
    UPDATE finance.bank_todos SET event_at = now() - interval '40 days' WHERE id = v_id;
    UPDATE finance.recurring_payments SET created_at = now() - interval '40 days' WHERE id = v_rp;
    PERFORM pg_temp.is(finance.fn_bank_todo_visible(v_id)::text, 'false', 'neuer Betrag, Tage spaeter');
    v_next := (finance.fn_split_recurring_payment(v_rp, (d + interval '2 months')::date, -1500, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;
    PERFORM finance.fn_bank_note_recorded(v_next, 'bank_change');
    PERFORM pg_temp.is((SELECT status FROM finance.bank_todos WHERE id = v_id), 'done', 'belegter Punkt ist geschlossen');
    SELECT id INTO v_id FROM finance.bank_todos WHERE head_id = v_next AND status = 'open';
    PERFORM pg_temp.is(finance.fn_bank_todo_visible(v_id)::text, 'true', 'zweite Aenderung offen');
    PERFORM pg_temp.is((finance.fn_bank_todo_since(v_id) = now())::text, 'true', 'Vorher beginnt neu');
  END LOOP;

  -- nur der Tag geaendert: derselbe Betrag belegt nichts
  v_a := pg_temp.acct(5000); v_h := pg_temp.acct(100);
  UPDATE finance.accounts SET account_number = 'KTO' || v_h WHERE id = v_h;
  v_id := pg_temp.change(v_a, v_h, d, -1200, 7::smallint);
  PERFORM pg_temp.statement(v_a, d - 3, d + 5, 5000 - 1200, d + 2, -1200, 'KTO' || v_h);
  PERFORM pg_temp.is(finance.fn_bank_todo_visible(v_id)::text, 'true', 'nur der Tag');
END $$;
ROLLBACK;
