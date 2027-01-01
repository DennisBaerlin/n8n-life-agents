-- tests/db/finance/test_fn_card_bill_book.sql
-- Zahlungen nachtraeglich in eine schon gebuchte Kreditkartenabrechnung legen: Buchung am Tag der Abrechnung, der Rest sinkt, der Kontostand bleibt.
--   Werte erfunden, Sollwerte von Hand: Beispiel-Streaming 14,99, Musik-Abo 10,99, Startstand 1.000,00.
BEGIN;
CREATE FUNCTION pg_temp.y() RETURNS int LANGUAGE sql AS $$ SELECT extract(year FROM CURRENT_DATE - 130)::int $$;
CREATE FUNCTION pg_temp.day(p_m int, p_d int) RETURNS date LANGUAGE sql AS $$ SELECT make_date(pg_temp.y(), p_m, p_d) $$;
CREATE FUNCTION pg_temp.feb() RETURNS date LANGUAGE sql AS $$ SELECT pg_temp.day(3, 1) - 1 $$;   -- letzter Februartag
CREATE FUNCTION pg_temp.acct() RETURNS int LANGUAGE sql AS $$
  SELECT (finance.fn_create_account(jsonb_build_object('name', '__cb_' || gen_random_uuid() || '__', 'account_type', 'cash', 'currency', 'EUR',
           'opening_balance', 1000, 'opening_balance_date', (pg_temp.day(1, 1) - 1)::text))->>'account_id')::int $$;
CREATE FUNCTION pg_temp.rp(p_acct int, p_name text, p_amt numeric, p_first date, p_unit text DEFAULT 'month') RETURNS int LANGUAGE sql AS $$
  SELECT finance.fn_add_recurring_payment(p_acct, p_amt, p_name, 1::smallint, p_unit::finance.schedule_unit,
           extract(day FROM p_first)::smallint, p_first, p_first, NULL, NULL, NULL) $$;
CREATE FUNCTION pg_temp.mark(p_rp int, p_status text DEFAULT 'yes', p_at timestamptz DEFAULT '2020-01-01') RETURNS void LANGUAGE sql AS $$
  INSERT INTO finance.card_payments (root_id, account_id, status, answered_at) SELECT id, account_id, p_status, p_at FROM finance.recurring_payments WHERE id = p_rp
  ON CONFLICT (root_id) DO UPDATE SET status = excluded.status, answered_at = excluded.answered_at $$;
CREATE FUNCTION pg_temp.sender(p_acct int, p_status text DEFAULT 'yes', p_keys text[] DEFAULT '{name:musterbank}') RETURNS void LANGUAGE sql AS $$
  INSERT INTO finance.card_bill_senders (account_id, keys, status, answered_at) VALUES (p_acct, p_keys, p_status, CASE WHEN p_status <> 'asked' THEN now() END) $$;
CREATE FUNCTION pg_temp.bill(p_d date, p_amt numeric, p_text text DEFAULT 'Kreditkartenabrechnung') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('date', p_d, 'amount', -p_amt, 'counterparty', 'Musterbank', 'purpose', p_text) $$;
CREATE FUNCTION pg_temp.line(p_d date, p_amt numeric, p_name text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('date', p_d, 'amount', p_amt, 'counterparty', p_name) $$;
CREATE FUNCTION pg_temp.run(p_acct int, p_from date, p_end date, p_open numeric, p_lines jsonb DEFAULT '[]') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_stmt jsonb; v_prep jsonb; v_app jsonb;
BEGIN
  v_stmt := jsonb_build_object('account_name', (SELECT name FROM finance.accounts WHERE id = p_acct), 'currency', 'EUR', 'period_start', p_from, 'period_end', p_end,
    'opening_balance', p_open, 'closing_balance', p_open + COALESCE((SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_lines) x), 0), 'lines', p_lines);
  v_prep := finance.fn_statement_prepare(v_stmt);
  v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
  IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Auszug nicht buchbar]: % / %', v_app, v_prep; END IF;
  RETURN v_prep;
END $$;
-- gebucht als "Termin=Buchungstag Betrag", dazu uebersprungene Termine
CREATE FUNCTION pg_temp.state(p_rp int) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' | ', (SELECT string_agg(to_char(recurring_due_date, 'DD.MM.') || '=' || to_char(transaction_date, 'DD.MM.') || amount, ' ' ORDER BY recurring_due_date)
                           FROM finance.transactions WHERE recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp))),
                          (SELECT 'fehlt ' || string_agg(to_char(due_date, 'DD.MM.'), ' ' ORDER BY due_date) FROM finance.recurring_payment_skips
                           WHERE recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp)))) $$;
-- juengster Auszug: offene Ausgaben, davon einmalig, Rest-Buchung, Einzelausgaben, Kontostand
CREATE FUNCTION pg_temp.sums(p_acct int) RETURNS text LANGUAGE sql AS $$
  SELECT 'offen ' || s.unmatched_out || ' einmalig ' || s.oneoff_out
      || ' Rest ' || COALESCE((SELECT sum(t.amount) FROM finance.transactions t WHERE t.bank_statement_id = s.id AND t.recurring_payment_id IS NULL), 0.00)
      || ' einzeln ' || COALESCE((SELECT string_agg(e.amount::text, ' ' ORDER BY e.id) FROM finance.statement_expenses e WHERE e.statement_id = s.id), '-')
      || ' Stand ' || finance.fn_get_balance(p_acct)
  FROM finance.bank_statements s WHERE s.account_id = p_acct ORDER BY s.period_end DESC LIMIT 1 $$;
-- Merker der Abrechnungen des juengsten Auszugs: "status Tag Betrag->Rest abgehakt/zu niedrig"
CREATE FUNCTION pg_temp.bills(p_acct int) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(' ', b->>'status', to_char((b->>'booked_on')::date, 'DD.MM.'), b->>'amount', '->', b->>'rest',
                              jsonb_array_length(b->'payments') || '/' || jsonb_array_length(b->'low')), ', ' ORDER BY o)
  FROM (SELECT card_bills FROM finance.bank_statements WHERE account_id = p_acct ORDER BY period_end DESC LIMIT 1) s, jsonb_array_elements(s.card_bills) WITH ORDINALITY x(b, o) $$;
CREATE FUNCTION pg_temp.soll(p_case text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: ist "%", soll "%"', p_case, p_got, p_want; END IF; END $$;
-- Januar-Auszug mit Terminen am 5.1. (uebersprungen) oder 25.1. (offen) und einer Abrechnung am 20.1.
CREATE FUNCTION pg_temp.jan(p_bill numeric, p_rps jsonb, p_marked boolean, p_more jsonb DEFAULT '[]', p_due int DEFAULT 5, OUT a int, OUT r int[]) LANGUAGE plpgsql AS $$
DECLARE e jsonb; v int;
BEGIN
  a := pg_temp.acct(); PERFORM pg_temp.sender(a);
  FOR e IN SELECT x FROM jsonb_array_elements(p_rps) x LOOP
    v := pg_temp.rp(a, e->>0, -(e->>1)::numeric, pg_temp.day(1, p_due));
    IF p_marked THEN PERFORM pg_temp.mark(v); END IF;
    r := r || v;
  END LOOP;
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), p_bill)) || p_more);
END $$;
CREATE FUNCTION pg_temp.book(p_acct int, p_rps int[], p_due date DEFAULT pg_temp.day(1, 5)) RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_card_bill_book((SELECT id FROM finance.bank_statements WHERE account_id = p_acct ORDER BY period_end DESC LIMIT 1), 0,
           (SELECT jsonb_agg(jsonb_build_object('recurring_payment_id', x, 'due_date', p_due)) FROM unnest(p_rps) x)) $$;
CREATE FUNCTION pg_temp.ok(p_case text, p jsonb, p_want boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF (p->>'ok')::boolean IS DISTINCT FROM p_want OR (NOT p_want AND COALESCE(p->>'reason', '') = '') THEN RAISE EXCEPTION 'FAIL [%]: %', p_case, p; END IF; END $$;

-- Eine Unterabfrage im selben Aufruf saehe noch den Stand vor der Buchung, darum steht sie je in einem eigenen.
-- (E) "ist enthalten" an einer zu niedrigen Abrechnung: beide markiert, 20,00
DO $$
DECLARE x record; r jsonb; two jsonb := '[["Beispiel-Streaming",14.99],["Musik-Abo",10.99]]';
BEGIN
  SELECT * INTO x FROM pg_temp.jan(20.00, two, true);
  PERFORM pg_temp.soll('E1 davor', pg_temp.sums(x.a), 'offen -20.00 einmalig 0.00 Rest -20.00 einzeln - Stand 980.00'), pg_temp.soll('E1 davor Merker', pg_temp.bills(x.a), 'yes 20.01. 20.00 -> 20.00 0/2');
  r := pg_temp.book(x.a, x.r[1:1]);
  PERFORM pg_temp.ok('E1', r, true), pg_temp.soll('E1 Rest', r->>'rest', '5.01'), pg_temp.soll('E1 Stand', r->>'balance_after', '980.00'),
          pg_temp.soll('E1 Streaming', pg_temp.state(x.r[1]), '05.01.=20.01.-14.99'), pg_temp.soll('E1 Musik', pg_temp.state(x.r[2]), ''),
          pg_temp.soll('E1 danach', pg_temp.sums(x.a), 'offen -5.01 einmalig 0.00 Rest -5.01 einzeln - Stand 980.00'), pg_temp.soll('E1 Merker', pg_temp.bills(x.a), 'yes 20.01. 20.00 -> 5.01 1/1');
  PERFORM pg_temp.soll('E1 Buchung', (SELECT count(*) || ' ' || min(id) FROM finance.transactions WHERE bank_statement_id IS NOT NULL AND recurring_payment_id = x.r[1]), '1 ' || (r->'transaction_ids'->>0));
  -- die zweite passt nicht mehr: nichts aendert sich
  PERFORM pg_temp.ok('E1 zweite', pg_temp.book(x.a, x.r[2:2]), false), pg_temp.ok('E1 doppelt', pg_temp.book(x.a, x.r[1:1]), false),
          pg_temp.soll('E1 unveraendert', pg_temp.sums(x.a) || pg_temp.state(x.r[2]), 'offen -5.01 einmalig 0.00 Rest -5.01 einzeln - Stand 980.00');

  -- dazu 20,00 unbekannte Einnahme: es gab keine Rest-Buchung, eine Gegenbuchung haelt den Stand
  SELECT * INTO x FROM pg_temp.jan(20.00, two, true, jsonb_build_array(pg_temp.line(pg_temp.day(1, 15), 20, 'Unbekannt')));
  PERFORM pg_temp.soll('E2 davor', pg_temp.sums(x.a), 'offen -20.00 einmalig 0.00 Rest 0.00 einzeln - Stand 1000.00');
  PERFORM pg_temp.ok('E2', pg_temp.book(x.a, x.r[1:1]), true), pg_temp.soll('E2 danach', pg_temp.sums(x.a), 'offen -5.01 einmalig 0.00 Rest 14.99 einzeln - Stand 1000.00');

  -- 250,00 und 60,00 an 300,00: 60,00 enthalten, der Rest 240,00 ist Alltag statt einmalig
  SELECT * INTO x FROM pg_temp.jan(300.00, '[["Jahreskarte",250],["Sportkurs",60]]', true);
  PERFORM pg_temp.soll('E3 davor', pg_temp.sums(x.a), 'offen -300.00 einmalig -300.00 Rest -300.00 einzeln -300.00 Stand 700.00');
  PERFORM pg_temp.ok('E3', pg_temp.book(x.a, x.r[2:2]), true), pg_temp.soll('E3 danach', pg_temp.sums(x.a), 'offen -240.00 einmalig 0.00 Rest -240.00 einzeln -240.00 Stand 700.00');
  PERFORM pg_temp.soll('E3 einmalig', (SELECT bool_or(e.is_oneoff)::text FROM finance.statement_expenses e JOIN finance.bank_statements s ON s.id = e.statement_id WHERE s.account_id = x.a), 'false');
  -- jetzt die 250,00: passt nicht in den Rest 240,00, auch wenn die Abrechnung selbst 300,00 war
  PERFORM pg_temp.ok('E3 Rest', pg_temp.book(x.a, x.r[1:1]), false), pg_temp.soll('E3 bleibt', pg_temp.sums(x.a), 'offen -240.00 einmalig 0.00 Rest -240.00 einzeln -240.00 Stand 700.00');

  SELECT * INTO x FROM pg_temp.jan(12.00, two, true);
  PERFORM pg_temp.ok('E4', pg_temp.book(x.a, x.r[2:2]), true), pg_temp.soll('E4 danach', pg_temp.sums(x.a), 'offen -1.01 einmalig 0.00 Rest -1.01 einzeln - Stand 988.00');
  RAISE NOTICE 'PASS [E enthalten]';
END $$;

-- (J) Ja zu Karte 2: die Termine wurden vor der Antwort uebersprungen
DO $$
DECLARE x record; two jsonb := '[["Beispiel-Streaming",14.99],["Musik-Abo",10.99]]';
BEGIN
  SELECT * INTO x FROM pg_temp.jan(412.80, two, false);
  PERFORM pg_temp.soll('J1 davor', pg_temp.state(x.r[1]), 'fehlt 05.01.'), pg_temp.ok('J1', pg_temp.book(x.a, x.r), true),
          pg_temp.soll('J1 Streaming', pg_temp.state(x.r[1]), '05.01.=20.01.-14.99'), pg_temp.soll('J1 Musik', pg_temp.state(x.r[2]), '05.01.=20.01.-10.99'),
          pg_temp.soll('J1 danach', pg_temp.sums(x.a), 'offen -386.82 einmalig -386.82 Rest -386.82 einzeln -386.82 Stand 587.20'), pg_temp.soll('J1 Merker', pg_temp.bills(x.a), 'yes 20.01. 412.80 -> 386.82 2/0');
  SELECT * INTO x FROM pg_temp.jan(200.00, two, false);
  PERFORM pg_temp.soll('J2 davor', (SELECT round(e.per_day, 2)::text FROM finance.fn_account_everyday_basis(x.a) e), '-6.45'), pg_temp.ok('J2', pg_temp.book(x.a, x.r), true),
          pg_temp.soll('J2 danach', pg_temp.sums(x.a), 'offen -174.02 einmalig 0.00 Rest -174.02 einzeln -174.02 Stand 800.00');
  PERFORM pg_temp.soll('J2 je Tag', (SELECT round(e.per_day, 2)::text FROM finance.fn_account_everyday_basis(x.a) e), '-5.61');
  SELECT * INTO x FROM pg_temp.jan(260.00, two, false);
  PERFORM pg_temp.soll('J3 davor', pg_temp.sums(x.a), 'offen -260.00 einmalig -260.00 Rest -260.00 einzeln -260.00 Stand 740.00'), pg_temp.ok('J3', pg_temp.book(x.a, x.r), true),
          pg_temp.soll('J3 danach', pg_temp.sums(x.a), 'offen -234.02 einmalig 0.00 Rest -234.02 einzeln -234.02 Stand 740.00');
  -- alle oder keine: 25,98 passt nicht in 20,00, obwohl jede einzeln passte
  SELECT * INTO x FROM pg_temp.jan(20.00, two, false);
  PERFORM pg_temp.ok('J4', pg_temp.book(x.a, x.r), false), pg_temp.soll('J4', pg_temp.sums(x.a) || ' ' || pg_temp.state(x.r[1]), 'offen -20.00 einmalig 0.00 Rest -20.00 einzeln - Stand 980.00 fehlt 05.01.');
  -- geht genau auf: keine Rest-Buchung, keine Einzelausgabe
  SELECT * INTO x FROM pg_temp.jan(110.00, '[["Jahreskarte",99.01],["Musik-Abo",10.99]]', false);
  PERFORM pg_temp.ok('J5', pg_temp.book(x.a, x.r), true), pg_temp.soll('J5', pg_temp.sums(x.a), 'offen 0.00 einmalig 0.00 Rest 0.00 einzeln - Stand 890.00');
  PERFORM pg_temp.soll('J5 Rest-Buchung', (SELECT count(*)::text FROM finance.transactions WHERE account_id = x.a AND category = 'reconciliation'), '0');
  -- unter 100,00 steht der Rest nicht mehr einzeln da
  SELECT * INTO x FROM pg_temp.jan(110.00, '[["Beispiel-Streaming",14.99]]', false);
  PERFORM pg_temp.ok('J6', pg_temp.book(x.a, x.r), true), pg_temp.soll('J6', pg_temp.sums(x.a), 'offen -95.01 einmalig 0.00 Rest -95.01 einzeln - Stand 890.00');
  -- der Nutzer hat die 200,00 selbst als einmalig eingeordnet: 174,02 bleiben es, Alltag 0,00
  SELECT * INTO x FROM pg_temp.jan(200.00, two, false);
  UPDATE finance.statement_expenses e SET is_oneoff = true FROM finance.bank_statements s WHERE s.id = e.statement_id AND s.account_id = x.a;
  PERFORM pg_temp.ok('J7', pg_temp.book(x.a, x.r), true);
  PERFORM pg_temp.soll('J7', (SELECT e.amount || ' ' || e.is_oneoff FROM finance.statement_expenses e JOIN finance.bank_statements s ON s.id = e.statement_id WHERE s.account_id = x.a), '-174.02 true'),
          pg_temp.soll('J7 je Tag', (SELECT round(e.per_day, 2)::text FROM finance.fn_account_everyday_basis(x.a) e), '0.00');
  RAISE NOTICE 'PASS [J Ja zu Karte 2]';
END $$;

-- (S) Auszug stornieren: alles wie vor ihm, mit und ohne Rest-Buchung, auch mit der Gegenbuchung
DO $$
DECLARE x record; r jsonb; two jsonb := '[["Beispiel-Streaming",14.99],["Musik-Abo",10.99]]'; i int;
BEGIN
  FOR i IN 1..3 LOOP
    SELECT * INTO x FROM pg_temp.jan(CASE i WHEN 1 THEN 412.80 WHEN 2 THEN 25.98 ELSE 20.00 END, two, i = 3,
                                     CASE i WHEN 3 THEN jsonb_build_array(pg_temp.line(pg_temp.day(1, 15), 20, 'Unbekannt')) ELSE '[]' END);
    PERFORM pg_temp.ok('S Buchen ' || i, pg_temp.book(x.a, CASE i WHEN 3 THEN x.r[1:1] ELSE x.r END), true);
    r := finance.fn_void_bank_statement(jsonb_build_object('account_id', x.a));
    PERFORM pg_temp.ok('S Storno ' || i, r, true), pg_temp.soll('S Stand ' || i, finance.fn_get_balance(x.a)::text, '1000.00'),
            pg_temp.soll('S Termine ' || i, pg_temp.state(x.r[1]) || pg_temp.state(x.r[2]), ''),
            pg_temp.soll('S Buchungen ' || i, (SELECT count(*)::text FROM finance.transactions WHERE account_id = x.a AND transaction_date >= pg_temp.day(1, 1)), '0');   -- davor liegt nur der Startbetrag
  END LOOP;
  PERFORM pg_temp.ok('S danach', finance.fn_card_bill_book(-1, 0, '[]'), false);
  RAISE NOTICE 'PASS [S Storno]';
END $$;
ROLLBACK;
