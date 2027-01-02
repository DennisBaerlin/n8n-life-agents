-- tests/db/finance/test_balance_order_notices.sql
-- finance.balance_order_notices: eine offene Frage je Konto, Antwort und Zeitpunkt gehoeren zusammen, eine Quelle nur bei „fehlt“ offen.
-- Werte erfunden.
BEGIN;
DO $$
DECLARE a int; b int; c record; v_state text;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__bot_a__', 'cash', 'EUR', 'active') RETURNING id INTO a;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__bot_b__', 'cash', 'EUR', 'active') RETURNING id INTO b;
  INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id) VALUES (a, 'up', 1550, b, '__bot_o__');
  FOR c IN SELECT * FROM (VALUES
    ('zweite offene Frage', 'INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id) VALUES (%1$s, ''down'', 1400, %2$s, ''x'')', '23505'),
    ('andere Richtung', 'INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id) VALUES (%2$s, ''same'', 1400, %1$s, ''x'')', '23514'),
    ('Betrag 0', 'INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id) VALUES (%2$s, ''up'', 0, %1$s, ''x'')', '23514'),
    ('aendern ohne Quelle', 'INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, person_id) VALUES (%2$s, ''up'', 1550, ''x'')', '23514'),
    ('Quelle ist das Konto selbst', 'INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id) VALUES (%2$s, ''new'', 1550, %2$s, ''x'')', '23514'),
    ('beantwortet ohne Zeitpunkt', 'UPDATE finance.balance_order_notices SET status = ''kept'' WHERE account_id = %1$s', '23514'),
    ('fehlt ohne gewaehltes Konto', 'INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, person_id) VALUES (%2$s, ''new'', 1550, ''x'')', NULL),
    ('beantwortet, dann neue Frage', 'UPDATE finance.balance_order_notices SET status = ''kept'', answered_at = now() WHERE account_id = %1$s;
       INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id) VALUES (%1$s, ''up'', 1600, %2$s, ''x'')', NULL)
  ) x(c, q, want) LOOP
    v_state := NULL;
    BEGIN EXECUTE format(c.q, a, b); EXCEPTION WHEN unique_violation OR check_violation THEN v_state := SQLSTATE; END;
    IF v_state IS DISTINCT FROM c.want THEN RAISE EXCEPTION 'FAIL [%]: % statt %', c.c, v_state, c.want; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [Regeln der Tabelle]';
END $$;
ROLLBACK;
