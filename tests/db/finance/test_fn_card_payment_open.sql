-- tests/db/finance/test_fn_card_payment_open.sql
-- Offene Zahlungen ueber die Kreditkarte und ihr Platz in der Kontovorschau. Werte erfunden: 14,99 + 10,99 = 25,98. Heute ist der 03.02.2026.
BEGIN;
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$ SELECT DATE '2026-02-03' $$;
CREATE FUNCTION pg_temp.rp(p_acct int, p_name text, p_amt numeric, p_first date) RETURNS int LANGUAGE sql AS $$
  SELECT finance.fn_add_recurring_payment(p_acct, p_amt, p_name, 1::smallint, 'month', extract(day FROM p_first)::smallint, p_first, p_first, NULL, NULL, NULL) $$;
CREATE FUNCTION pg_temp.mark(p_rp int, p_status text DEFAULT 'yes') RETURNS void LANGUAGE sql AS $$
  INSERT INTO finance.card_payments (root_id, account_id, status, answered_at) SELECT id, account_id, p_status, CASE WHEN p_status <> 'asked' THEN now() END
  FROM finance.recurring_payments WHERE id = p_rp $$;
CREATE FUNCTION pg_temp.run(p_acct int, p_from date, p_end date, p_open numeric, p_lines jsonb DEFAULT '[]') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_stmt jsonb; r jsonb;
BEGIN
  v_stmt := jsonb_build_object('account_name', (SELECT name FROM finance.accounts WHERE id = p_acct), 'currency', 'EUR', 'period_start', p_from, 'period_end', p_end, 'opening_balance', p_open,
    'closing_balance', p_open + COALESCE((SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_lines) x), 0), 'lines', p_lines);
  r := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', finance.fn_statement_prepare(v_stmt)->>'fingerprint'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Auszug: %', r; END IF;
END $$;
CREATE FUNCTION pg_temp.offen(p_acct int, p_from date, p_until date) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(o.name || ' ' || to_char(o.due_date, 'DD.MM.') || ' ' || o.amount, ', ' ORDER BY o.due_date, o.name), '-') FROM finance.fn_card_payment_open(p_acct, p_from, p_until) o $$;
CREATE FUNCTION pg_temp.flow(p_acct int, p_from date, p_until date) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(to_char(f.due_date, 'DD.MM.') || ' ' || f.amount, ', ' ORDER BY f.due_date, f.amount), '-') FROM finance.fn_account_planned_flows(p_acct, p_from, p_until) f $$;
CREATE FUNCTION pg_temp.soll(p_case text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: ist "%", soll "%"', p_case, p_got, p_want; END IF; END $$;

DO $$
DECLARE a int; b int; s int; m int; x int; r jsonb;
BEGIN
  a := (finance.fn_create_account('{"name":"__cpo_giro__","account_type":"cash","currency":"EUR","opening_balance":"1000","opening_balance_date":"2025-12-31"}')->>'account_id')::int;
  b := (finance.fn_create_account('{"name":"__cpo_topf__","account_type":"cash","currency":"EUR"}')->>'account_id')::int;
  s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, '2026-01-20'); m := pg_temp.rp(a, 'Musik-Abo', -10.99, '2026-01-20');
  PERFORM pg_temp.mark(s), pg_temp.mark(m);
  -- weder ohne Marke noch mit Frage oder Nein, kein Eingang, kein Uebertrag, kein anderes Konto
  PERFORM pg_temp.rp(a, 'Strom', -50, '2026-01-20');
  PERFORM pg_temp.mark(pg_temp.rp(a, 'Gefragt', -51, '2026-01-20'), 'asked'), pg_temp.mark(pg_temp.rp(a, 'Nein', -52, '2026-01-20'), 'no'), pg_temp.mark(pg_temp.rp(a, 'Eingang', 53, '2026-01-20')),
          pg_temp.mark(pg_temp.rp(b, 'Anderes Konto', -54, '2026-01-20'));
  x := (finance.fn_create_recurring_transfer(jsonb_build_object('name', 'Uebertrag', 'from_account_id', a, 'to_account_id', b, 'from_account_name', '__cpo_giro__', 'to_account_name', '__cpo_topf__',
        'amount', 55, 'schedule_interval', 1, 'schedule_unit', 'month', 'schedule_day_of_month', 20, 'first_payment_date', '2026-01-20'))->>'recurring_payment_id')::int;
  IF x IS NULL THEN RAISE EXCEPTION 'SETUP Uebertrag'; END IF;
  PERFORM pg_temp.mark(x);
  PERFORM pg_temp.soll('1 offen', pg_temp.offen(a, '2026-01-01', '2026-02-20'),
    'Beispiel-Streaming 20.01. 14.99, Musik-Abo 20.01. 10.99, Beispiel-Streaming 20.02. 14.99, Musik-Abo 20.02. 10.99');
  PERFORM pg_temp.soll('1 bis', pg_temp.offen(a, '2026-01-21', '2026-02-19'), '-');
  DELETE FROM finance.recurring_payments WHERE account_id IN (a, b) AND id NOT IN (s, m);

  -- Auszug bis 31.1.: die 25,98 zaehlen einmal, heute; spaeter kommen die Februar-Termine an ihrem Tag
  PERFORM pg_temp.run(a, '2026-01-01', '2026-01-31', 1000);
  PERFORM pg_temp.soll('2 ab dem Stand', pg_temp.flow(a, '2026-02-01', '2026-02-15'), '03.02. -14.99, 03.02. -10.99');
  PERFORM pg_temp.soll('2 ab heute', pg_temp.flow(a, '2026-02-03', '2026-02-28'), '03.02. -14.99, 03.02. -10.99, 20.02. -14.99, 20.02. -10.99');
  PERFORM pg_temp.soll('2 ab morgen', pg_temp.flow(a, '2026-02-04', '2026-02-15'), '-');
  PERFORM pg_temp.soll('2 anderes Konto', pg_temp.flow(b, '2026-02-01', '2026-02-15'), '-');
  -- zugleich zurueckgegeben und markiert: einmal
  UPDATE finance.bank_statements SET returned = jsonb_build_array(jsonb_build_object('recurring_payment_id', s, 'due_date', '2026-01-20', 'amount', 14.99, 'returned_on', '2026-01-25')) WHERE account_id = a;
  PERFORM pg_temp.soll('3 beides', pg_temp.flow(a, '2026-02-01', '2026-02-15'), '03.02. -14.99, 03.02. -10.99');
  -- was der Chat-Stand erledigt hat, zaehlt nicht
  r := finance.fn_reconcile_account(jsonb_build_object('account_id', a, 'confirmed_balance', 601.80, 'reconciliation_date', '2026-02-02'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Chat-Stand: %', r; END IF;
  PERFORM pg_temp.soll('4 Musik-Abo', (SELECT count(*)::text FROM finance.recurring_payment_skips WHERE recurring_payment_id = m), '1');
  PERFORM pg_temp.soll('4 Chat-Stand', pg_temp.flow(a, '2026-02-03', '2026-02-15'), '03.02. -14.99');   -- nur noch die zurueckgegebene
  RAISE NOTICE 'PASS [fn_card_payment_open]';
END $$;

-- Auszug von frueher, Vorschau ab heute: nur was vor dem bestaetigten Stand liegt und noch in der Frist ist, wartet. Spaetere Termine sind wie bei
-- jeder anderen Zahlung (Strom) laengst abgebucht
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$ SELECT current_setting('t_cpo.today')::date $$;
DO $$
DECLARE a int; s int; r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('5 ein Auszug zurueck',  DATE '2025-11-30', '2026-01-01', DATE '2026-01-01', '01.01. -14.99, 20.01. -50.00, 20.01. -14.99'),
      ('5 ab dem Stand',        '2025-11-30', '2026-01-01', '2025-12-01', '20.12. -50.00, 20.12. -14.99, 01.01. -14.99, 20.01. -50.00, 20.01. -14.99'),
      ('5 letzter Tag',         '2025-11-30', '2026-01-29', '2026-01-29', '29.01. -14.99'),
      ('5 Frist vorbei',        '2025-11-30', '2026-01-30', '2026-01-30', '-'),
      ('5 alter Auszug',        '2025-08-31', '2026-01-01', '2026-01-01', '20.01. -50.00, 20.01. -14.99'),
      ('5 Auszug bis gestern',  '2025-12-31', '2026-01-01', '2026-01-01', '01.01. -14.99, 01.01. -14.99, 20.01. -50.00, 20.01. -14.99'),
      ('5 ohne Auszug',         NULL,         '2026-01-01', '2026-01-01', '20.01. -50.00, 20.01. -14.99')
    ) v(fall, bis, heute, ab, soll) LOOP BEGIN
    PERFORM set_config('t_cpo.today', r.heute, true);
    a := (finance.fn_create_account('{"name":"__cpo_alt__","account_type":"cash","currency":"EUR","opening_balance":"1000","opening_balance_date":"2025-07-31"}')->>'account_id')::int;
    s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, CASE WHEN r.bis < '2025-09-01' THEN DATE '2025-08-20' ELSE '2025-11-20' END);
    PERFORM pg_temp.mark(s), pg_temp.rp(a, 'Strom', -50, CASE WHEN r.bis < '2025-09-01' THEN DATE '2025-08-20' ELSE '2025-11-20' END);
    IF r.bis IS NOT NULL THEN PERFORM pg_temp.run(a, '2025-08-01', r.bis, 1000); END IF;
    PERFORM pg_temp.soll(r.fall, pg_temp.flow(a, r.ab, '2026-01-31'), r.soll);
    RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END; END LOOP;
  RAISE NOTICE 'PASS [Vorschau mit altem Auszug]';
END $$;
ROLLBACK;
