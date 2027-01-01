-- tests/db/finance/test_fn_statement_card_bill.sql
-- Kreditkartenabrechnung im Kontoauszug des Geld-Kontos: markierte Zahlungen abhaken, offen halten, Rest zaehlen.
--   Werte erfunden, Sollwerte von Hand: Beispiel-Streaming 14,99 + Musik-Abo 10,99 = 25,98, Startstand 1.000,00.
--   Absender und Marken stehen direkt in den Tabellen (die Fragen dazu haben eigene Tests).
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
-- Grundfall: Termine am 20.1., Januar-Auszug ohne Bewegung, im Februar eine Abrechnung am 5.2.
CREATE FUNCTION pg_temp.base(p_bill numeric, p_marks int, OUT a int, OUT s int, OUT m int) LANGUAGE plpgsql AS $$
BEGIN
  a := pg_temp.acct();
  s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 20));
  m := pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 20));
  IF p_marks >= 1 THEN PERFORM pg_temp.mark(s), pg_temp.sender(a); END IF;
  IF p_marks >= 2 THEN PERFORM pg_temp.mark(m); END IF;
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000);
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 5), p_bill)));
END $$;

-- (A1) der Kern: eine Zeile, zwei Treffer und ein Rest gehen durch Vorschau und Buchung
DO $$
DECLARE b record;
BEGIN
  SELECT * INTO b FROM pg_temp.base(398.20, 2);
  PERFORM pg_temp.soll('A1 Streaming', pg_temp.state(b.s), '20.01.=05.02.-14.99'), pg_temp.soll('A1 Musik', pg_temp.state(b.m), '20.01.=05.02.-10.99'),
          pg_temp.soll('A1 Summen', pg_temp.sums(b.a), 'offen -372.22 einmalig -372.22 Rest -372.22 einzeln -372.22 Stand 601.80'),
          pg_temp.soll('A1 Merker', pg_temp.bills(b.a), 'yes 05.02. 398.20 -> 372.22 2/0');
  RAISE NOTICE 'PASS [A1 398,20]';
END $$;

DO $$
DECLARE b record; c jsonb;
BEGIN
  -- (A2) nichts markiert, Absender unbekannt: alles wie ohne Abrechnung, nur gemerkt zum Fragen
  SELECT * INTO b FROM pg_temp.base(412.80, 0);
  PERFORM pg_temp.soll('A2 Summen', pg_temp.sums(b.a), 'offen -412.80 einmalig -412.80 Rest -412.80 einzeln -412.80 Stand 587.20'),
          pg_temp.soll('A2 Streaming', pg_temp.state(b.s), 'fehlt 20.01.'), pg_temp.soll('A2 Merker', pg_temp.bills(b.a), 'ask 05.02. 412.80 -> 412.80 0/0');
  SELECT card_bills->0 INTO c FROM finance.bank_statements WHERE account_id = b.a ORDER BY period_end DESC LIMIT 1;
  PERFORM pg_temp.soll('A2 Schluessel', c->>'keys', '["name:musterbank"]');
  -- (A3) Rest unter 250: Alltag
  SELECT * INTO b FROM pg_temp.base(260.00, 2);
  PERFORM pg_temp.soll('A3', pg_temp.sums(b.a), 'offen -234.02 einmalig 0.00 Rest -234.02 einzeln -234.02 Stand 740.00');
  -- (A4) geht genau auf: keine Ausgabe, keine Rest-Buchung
  SELECT * INTO b FROM pg_temp.base(25.98, 2);
  PERFORM pg_temp.soll('A4', pg_temp.sums(b.a), 'offen 0.00 einmalig 0.00 Rest 0.00 einzeln - Stand 974.02'),
          pg_temp.soll('A4 Streaming', pg_temp.state(b.s), '20.01.=05.02.-14.99'), pg_temp.soll('A4 Merker', pg_temp.bills(b.a), 'yes 05.02. 25.98 -> 0.00 2/0');
  -- (A5) eine markierte Zahlung, Betrag gleich: trotzdem als Abrechnung erkannt
  SELECT * INTO b FROM pg_temp.base(14.99, 1);
  PERFORM pg_temp.soll('A5', pg_temp.sums(b.a), 'offen 0.00 einmalig 0.00 Rest 0.00 einzeln - Stand 985.01'),
          pg_temp.soll('A5 Streaming', pg_temp.state(b.s), '20.01.=05.02.-14.99'), pg_temp.soll('A5 Merker', pg_temp.bills(b.a), 'yes 05.02. 14.99 -> 0.00 1/0');
  -- (A6) zu niedrig: nichts abgehakt, beide offen und zum Nachfragen gemerkt
  SELECT * INTO b FROM pg_temp.base(20.00, 2);
  PERFORM pg_temp.soll('A6', pg_temp.sums(b.a), 'offen -20.00 einmalig 0.00 Rest -20.00 einzeln - Stand 980.00'),
          pg_temp.soll('A6 Streaming', pg_temp.state(b.s), ''), pg_temp.soll('A6 Musik', pg_temp.state(b.m), ''),
          pg_temp.soll('A6 Merker', pg_temp.bills(b.a), 'yes 05.02. 20.00 -> 20.00 0/2');
  RAISE NOTICE 'PASS [A2-A6 Betraege]';
END $$;

-- (A7) fremder Einkauf mit gleichem Betrag am Tag nach dem Termin
DO $$
DECLARE a int; s int; p jsonb; l jsonb := jsonb_build_array(pg_temp.line(pg_temp.day(1, 21), -14.99, 'Baumarkt Nord'));
BEGIN
  a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 20));
  p := finance.fn_statement_match(a, pg_temp.day(1, 1) - 1, pg_temp.day(1, 31), l);
  PERFORM pg_temp.soll('A7 ohne Marke', p->'matched'->0->>'stage', 'B');
  PERFORM pg_temp.mark(s);
  p := pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, l);
  PERFORM pg_temp.soll('A7 Alltag', pg_temp.sums(a), 'offen -14.99 einmalig 0.00 Rest -14.99 einzeln - Stand 985.01'), pg_temp.soll('A7 offen', pg_temp.state(s), ''),
          pg_temp.soll('A7 fehlt nicht', p->>'missing', '[]');
  -- mit dem Namen im Text ist es die Zahlung selbst
  p := finance.fn_statement_match(a, pg_temp.day(1, 31), pg_temp.feb(), jsonb_build_array(pg_temp.line(pg_temp.day(2, 21), -14.99, 'Streaming Beispiel GmbH')));
  PERFORM pg_temp.soll('A7 Name', p->'matched'->0->>'stage', 'B');
  RAISE NOTICE 'PASS [A7 fremder Einkauf]';
END $$;

-- (A8) Jahresbeitrag ueber die Karte: 240,00 + 25,98 = 265,98, Rest 132,22 ist Alltag
DO $$
DECLARE a int; s int; m int; j int;
BEGIN
  a := pg_temp.acct();
  s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 20)); m := pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 20));
  j := pg_temp.rp(a, 'Jahresbeitrag Kegelclub', -240, pg_temp.day(1, 20), 'year');
  PERFORM pg_temp.mark(s), pg_temp.mark(m), pg_temp.mark(j), pg_temp.sender(a);
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.feb(), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 5), 398.20)));
  PERFORM pg_temp.soll('A8', pg_temp.sums(a), 'offen -132.22 einmalig 0.00 Rest -132.22 einzeln -132.22 Stand 601.80'),
          pg_temp.soll('A8 Jahr', pg_temp.state(j), '20.01.=05.02.-240.00');
  RAISE NOTICE 'PASS [A8 Jahresbeitrag]';
END $$;

-- (A9) Abrechnung am 3., Termine am 5.: jede hakt den Termin des Vormonats ab, in zwei Auszuegen wie in einem
DO $$
DECLARE a int; s int; m int; v jsonb; b3 jsonb := pg_temp.bill(pg_temp.day(2, 3), 398.20); c3 jsonb := pg_temp.bill(pg_temp.day(3, 3), 398.20);
BEGIN
  FOR i IN 1..2 LOOP
    a := pg_temp.acct();
    s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 5)); m := pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 5));
    PERFORM pg_temp.mark(s), pg_temp.mark(m), pg_temp.sender(a);
    IF i = 1 THEN
      PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.feb(), 1000, jsonb_build_array(b3));
      PERFORM pg_temp.soll('A9 erster', pg_temp.state(s) || ' ' || pg_temp.sums(a), '05.01.=03.02.-14.99 offen -372.22 einmalig -372.22 Rest -372.22 einzeln -372.22 Stand 601.80');
      PERFORM pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 601.80, jsonb_build_array(c3));
      PERFORM pg_temp.soll('A9 zweiter', pg_temp.sums(a), 'offen -372.22 einmalig -372.22 Rest -372.22 einzeln -372.22 Stand 203.60');
    ELSE
      PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(3, 31), 1000, jsonb_build_array(b3, c3));
      PERFORM pg_temp.soll('A9 ein Auszug', pg_temp.sums(a), 'offen -744.44 einmalig -744.44 Rest -744.44 einzeln -372.22 -372.22 Stand 203.60');
    END IF;
    PERFORM pg_temp.soll('A9 Streaming ' || i, pg_temp.state(s), '05.01.=03.02.-14.99 05.02.=03.03.-14.99'), pg_temp.soll('A9 Musik ' || i, pg_temp.state(m), '05.01.=03.02.-10.99 05.02.=03.03.-10.99');
    v := finance.fn_advisor_review('finance');
    IF v->'alerts' @? ('$[*] ? (@.metric_key == "recurring_missing:' || s || '")')::jsonpath THEN RAISE EXCEPTION 'FAIL [A9 Kuendigungs-Frage %]: %', i, v->'alerts'; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [A9 zwei Abrechnungen]';
END $$;

-- (A10) Streaming steht doch einzeln im Auszug: die Zeile erledigt den Termin, die Abrechnung nur noch Musik-Abo, die Marke bleibt
DO $$
DECLARE a int; s int; m int;
BEGIN
  a := pg_temp.acct();
  s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 20)); m := pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 20));
  PERFORM pg_temp.mark(s), pg_temp.mark(m), pg_temp.sender(a);
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.feb(), 1000, jsonb_build_array(pg_temp.line(pg_temp.day(1, 21), -14.99, 'Beispiel Streaming'), pg_temp.bill(pg_temp.day(2, 5), 398.20)));
  PERFORM pg_temp.soll('A10 Streaming', pg_temp.state(s), '20.01.=21.01.-14.99'), pg_temp.soll('A10 Musik', pg_temp.state(m), '20.01.=05.02.-10.99'),
          pg_temp.soll('A10', pg_temp.sums(a), 'offen -387.21 einmalig -387.21 Rest -387.21 einzeln -387.21 Stand 586.81'),
          pg_temp.soll('A10 Marke', (SELECT status FROM finance.card_payments WHERE root_id = s), 'yes');
  RAISE NOTICE 'PASS [A10 einzeln gebucht]';
END $$;

-- (A11) Betrag nach dem Markieren geaendert: 14,99 + 10,99 + 16,99 + 10,99 = 53,96, die Marke an der Wurzel gilt fuer beide Glieder
DO $$
DECLARE a int; s int; m int; r jsonb;
BEGIN
  a := pg_temp.acct();
  s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 20)); m := pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 20));
  PERFORM pg_temp.mark(s), pg_temp.mark(m), pg_temp.sender(a);
  r := finance.fn_adjust_recurring_amount(s, pg_temp.day(2, 1), -16.99);
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'recurring_payment_id')::int = s THEN RAISE EXCEPTION 'SETUP neuer Betrag: %', r; END IF;
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(3, 15), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(3, 5), 398.20)));
  PERFORM pg_temp.soll('A11 Streaming', pg_temp.state(s), '20.01.=05.03.-14.99 20.02.=05.03.-16.99'),
          pg_temp.soll('A11', pg_temp.sums(a), 'offen -344.24 einmalig -344.24 Rest -344.24 einzeln -344.24 Stand 601.80');
  RAISE NOTICE 'PASS [A11 neuer Betrag]';
END $$;

-- (O1) offen halten: bis 70 Tage nach dem Termin, danach fehlt er; eine Abrechnung nimmt ihn ebenso weit zurueck
DO $$
DECLARE a int; s int; d date := pg_temp.day(1, 5); p jsonb;
BEGIN
  FOR i IN 70..71 LOOP
    a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, d); PERFORM pg_temp.mark(s), pg_temp.sender(a);
    p := pg_temp.run(a, pg_temp.day(1, 1), d + i, 1000);
    PERFORM pg_temp.soll('O1 Auszug ' || i, pg_temp.state(s), CASE i WHEN 70 THEN '' ELSE 'fehlt 05.01.' END),
            pg_temp.soll('O1 Karte ' || i, jsonb_array_length(p->'missing')::text, CASE i WHEN 70 THEN '0' ELSE '1' END);
    a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, d, 'year'); PERFORM pg_temp.mark(s), pg_temp.sender(a);
    PERFORM pg_temp.run(a, pg_temp.day(1, 1), d + i, 1000, jsonb_build_array(pg_temp.bill(d + i, 50.00)));
    PERFORM pg_temp.soll('O1 Abrechnung ' || i, (pg_temp.state(s) <> 'fehlt 05.01.')::text || ' ' || split_part(pg_temp.sums(a), ' einmalig', 1),
                         CASE i WHEN 70 THEN 'true offen -35.01' ELSE 'false offen -50.00' END);
  END LOOP;
  RAISE NOTICE 'PASS [O1 70 Tage]';
END $$;

-- (O2) Chat-Stand am 10.2. erledigt den 20.1. wie heute; die naechste Abrechnung hakt nur den 20.2. ab
DO $$
DECLARE a int; s int; m int; r jsonb;
BEGIN
  a := pg_temp.acct();
  s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 20)); m := pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 20));
  PERFORM pg_temp.mark(s), pg_temp.mark(m), pg_temp.sender(a);
  r := finance.fn_reconcile_account(jsonb_build_object('account_id', a, 'confirmed_balance', 601.80, 'reconciliation_date', pg_temp.day(2, 10)::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Chat-Stand: %', r; END IF;
  PERFORM pg_temp.soll('O2 Chat', pg_temp.state(s), 'fehlt 20.01.');
  PERFORM pg_temp.run(a, pg_temp.day(2, 11), pg_temp.day(3, 15), 601.80, jsonb_build_array(pg_temp.bill(pg_temp.day(3, 5), 398.20)));
  PERFORM pg_temp.soll('O2 Streaming', pg_temp.state(s), '20.02.=05.03.-14.99 | fehlt 20.01.'),
          pg_temp.soll('O2', pg_temp.sums(a), 'offen -372.22 einmalig -372.22 Rest -372.22 einzeln -372.22 Stand 203.60');
  RAISE NOTICE 'PASS [O2 Chat-Stand]';
END $$;

-- (O3) Abweichung vor dem Zeitraum: der Abgleich am Schnitt-Tag ueberspringt den Termin nicht, auch wenn der Auszug 75 Tage nach ihm endet
DO $$
DECLARE a int; s int;
BEGIN
  a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 20), 'year'); PERFORM pg_temp.mark(s), pg_temp.sender(a);
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000);
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(1, 20) + 75, 990, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 5), 398.20)));
  PERFORM pg_temp.soll('O3', pg_temp.state(s) || ' ' || split_part(pg_temp.sums(a), ' einzeln ', 2), '20.01.=05.02.-14.99 -383.21 Stand 591.80');
  RAISE NOTICE 'PASS [O3 Abweichung davor]';
END $$;

-- (H) Abrechnung schon von Hand gebucht: nichts daraus gebucht, nichts zaehlt doppelt; Termine bis dahin werden uebersprungen und gelten nicht als gekuendigt
DO $$
DECLARE a int; s int; r jsonb; v jsonb; k text;
BEGIN
  a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 25)); PERFORM pg_temp.mark(s), pg_temp.sender(a);
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000);
  r := finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', 398.20, 'direction', 'outflow', 'category', 'other', 'transaction_date', pg_temp.day(2, 4)::text, 'description', 'Kreditkarte'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Handbuchung: %', r; END IF;
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 5), 398.20)));
  PERFORM pg_temp.soll('H1', pg_temp.sums(a), 'offen 0.00 einmalig 0.00 Rest 0.00 einzeln - Stand 601.80'), pg_temp.soll('H1 Termin', pg_temp.state(s), 'fehlt 25.01.'),
          pg_temp.soll('H1 Merker', pg_temp.bills(a), 'booked 05.02. 398.20 -> 398.20 0/0');
  r := finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', 100, 'direction', 'outflow', 'category', 'other', 'transaction_date', pg_temp.day(3, 2)::text, 'description', 'Kreditkarte'));
  PERFORM pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 601.80, jsonb_build_array(pg_temp.bill(pg_temp.day(3, 2), 100)));
  PERFORM pg_temp.soll('H2 Termine', pg_temp.state(s), 'fehlt 25.01. 25.02.'), pg_temp.soll('H2', pg_temp.sums(a), 'offen 0.00 einmalig 0.00 Rest 0.00 einzeln - Stand 501.80');
  k := '$[*] ? (@.metric_key == "recurring_missing:' || s || '")';
  v := finance.fn_advisor_review('finance')->'alerts';
  IF v @? k::jsonpath THEN RAISE EXCEPTION 'FAIL [H2 Kuendigungs-Frage]: %', v; END IF;
  PERFORM pg_temp.mark(s, 'no');
  v := finance.fn_advisor_review('finance')->'alerts';
  IF NOT v @? k::jsonpath THEN RAISE EXCEPTION 'FAIL [H2b ohne Marke fragt er]: %', v; END IF;

  -- (H3) Handbuchung am 28.1., der Termin vom 25.1. ist beim Auszugsende noch in der Frist: die naechste Abrechnung nimmt ihn trotzdem nicht
  a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 25)); PERFORM pg_temp.mark(s), pg_temp.sender(a);
  r := finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', 398.20, 'direction', 'outflow', 'category', 'other', 'transaction_date', pg_temp.day(1, 28)::text, 'description', 'Kreditkarte'));
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 28), 398.20)));
  PERFORM pg_temp.soll('H3 noch in der Frist', pg_temp.state(s), '');
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(3, 5), 601.80, jsonb_build_array(pg_temp.bill(pg_temp.feb(), 300)));
  PERFORM pg_temp.soll('H3 Termine', pg_temp.state(s), '25.02.=' || to_char(pg_temp.feb(), 'DD.MM.') || '-14.99 | fehlt 25.01.'),
          pg_temp.soll('H3', pg_temp.sums(a), 'offen -285.01 einmalig -285.01 Rest -285.01 einzeln -285.01 Stand 301.80');
  RAISE NOTICE 'PASS [H1-H3 von Hand gebucht]';
END $$;

-- (K1) zweimal gefehlt, danach markiert: was vor dem Ja fehlte, zaehlt nicht
DO $$
DECLARE a int; s int; v jsonb; k text;
BEGIN
  a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 5));
  PERFORM pg_temp.run(a, pg_temp.day(1, 1), pg_temp.feb(), 1000);
  k := '$[*] ? (@.metric_key == "recurring_missing:' || s || '")';
  v := finance.fn_advisor_review('finance')->'alerts';
  IF NOT v @? k::jsonpath THEN RAISE EXCEPTION 'FAIL [K1 ohne Marke]: %', v; END IF;
  PERFORM pg_temp.mark(s, 'yes', (pg_temp.day(3, 1))::timestamptz);
  v := finance.fn_advisor_review('finance')->'alerts';
  IF v @? k::jsonpath THEN RAISE EXCEPTION 'FAIL [K1 nach dem Ja]: %', v; END IF;
  RAISE NOTICE 'PASS [K1 Fehlen vor dem Ja]';
END $$;

-- (N1) Alltag je Tag: 310,00 in 31 Tagen bleiben 10,00, mit und ohne Abrechnung ueber 400,00 (25,98 abgehakt, 374,02 einmalig)
DO $$
DECLARE a int; s int; m int; l jsonb;
BEGIN
  FOR i IN 0..1 LOOP
    a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(2, 20)); m := pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(2, 20));
    PERFORM pg_temp.mark(s), pg_temp.mark(m), pg_temp.sender(a);
    PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 1000);
    l := jsonb_build_array(pg_temp.line(pg_temp.day(3, 9), -110, 'Lebensmittel'), pg_temp.line(pg_temp.day(3, 20), -200, 'Werkstatt'))
         || CASE i WHEN 1 THEN jsonb_build_array(pg_temp.bill(pg_temp.day(3, 5), 400)) ELSE '[]'::jsonb END;
    PERFORM pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 1000, l);
    PERFORM pg_temp.soll('N1 je Tag ' || i, (SELECT e.per_day::text FROM finance.fn_account_everyday_basis(a) e WHERE e.period_end = pg_temp.day(3, 31)), '-10.00'),
            pg_temp.soll('N1 einmalig ' || i, (SELECT oneoff_out::text FROM finance.bank_statements WHERE account_id = a AND period_end = pg_temp.day(3, 31)), CASE i WHEN 1 THEN '-374.02' ELSE '0.00' END);
  END LOOP;
  RAISE NOTICE 'PASS [N1 Alltag je Tag]';
END $$;

-- (N2) Termine am 1., Abrechnungen am 5.: keine Frage zum Abbuchungstag, ohne Marke schon
DO $$
DECLARE a int; s int;
BEGIN
  a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(2, 1)); PERFORM pg_temp.mark(s), pg_temp.sender(a);
  PERFORM pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(3, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 5), 398.20), pg_temp.bill(pg_temp.day(3, 5), 398.20)));
  PERFORM pg_temp.soll('N2 gebucht', pg_temp.state(s), '01.02.=05.02.-14.99 01.03.=05.03.-14.99');
  IF EXISTS (SELECT 1 FROM finance.fn_debit_day_evidence() e WHERE e.head_id = s) THEN RAISE EXCEPTION 'FAIL [N2 Abbuchungstag]'; END IF;
  PERFORM pg_temp.mark(s, 'no');
  IF NOT EXISTS (SELECT 1 FROM finance.fn_debit_day_evidence() e WHERE e.head_id = s AND e.new_day = 5) THEN RAISE EXCEPTION 'FAIL [N2b ohne Marke]'; END IF;
  RAISE NOTICE 'PASS [N2 Abbuchungstag]';
END $$;

-- (N3) unbekannte Mandate: eine Abrechnung ist keine unbekannte Lastschrift, nach "Nein" schon
DO $$
DECLARE a int; p jsonb; l jsonb := jsonb_build_array(pg_temp.bill(pg_temp.day(2, 5), 398.20) || '{"creditor_id":"DE98ZZZ09999999999","mandate_ref":"KK-1"}'::jsonb,
                                                    pg_temp.line(pg_temp.day(2, 6), -30, 'Fitness Muster') || '{"creditor_id":"DE98ZZZ09999999999","mandate_ref":"FM-1"}'::jsonb);
BEGIN
  FOR i IN 1..3 LOOP
    a := pg_temp.acct();
    IF i > 1 THEN PERFORM pg_temp.sender(a, CASE i WHEN 2 THEN 'yes' ELSE 'no' END); END IF;
    p := pg_temp.run(a, pg_temp.day(2, 1), pg_temp.feb(), 1000, l);
    PERFORM pg_temp.soll('N3 ' || i, (SELECT string_agg(u->>'name', ', ' ORDER BY u->>'name') FROM jsonb_array_elements(p->'unknown_mandates') u),
                         CASE i WHEN 3 THEN 'Fitness Muster, Musterbank' ELSE 'Fitness Muster' END);
  END LOOP;
  RAISE NOTICE 'PASS [N3 unbekannte Mandate]';
END $$;

-- (N4) drei Abrechnungen sind kein Dauerauftrag, als Auszug wie als Export; auch nicht nach zwei Fragen ohne Antwort. Nach "Nein" wie jede Zahlung
DO $$
DECLARE a int; r jsonb; l jsonb;
BEGIN
  SELECT jsonb_agg(pg_temp.bill(make_date(pg_temp.y(), mon, 5), amt) || jsonb_build_object('kind', 'cash', 'cash_amount', -amt, 'recurring_kind', 'standing_order', 'series', 'Musterbank'))
  INTO l FROM (VALUES (1, 398.20), (2, 401.50), (3, 395.00)) v(mon, amt);
  FOR i IN 0..3 LOOP
    a := pg_temp.acct();
    IF i = 1 THEN
      PERFORM pg_temp.sender(a, 'asked'); UPDATE finance.card_bill_senders SET ask_count = 2 WHERE account_id = a;
    ELSIF i > 1 THEN PERFORM pg_temp.sender(a, CASE i WHEN 2 THEN 'yes' ELSE 'no' END); END IF;
    FOREACH r IN ARRAY ARRAY[to_jsonb('statement'::text), to_jsonb('export'::text)] LOOP
      PERFORM pg_temp.soll(format('N4 %s %s', i, r #>> '{}'), jsonb_array_length(finance.fn_get_recurring_candidates(jsonb_build_object('account_id', a, 'mode', r, 'lines', l))->'suggestions')::text,
                           CASE i WHEN 3 THEN '1' ELSE '0' END);
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PASS [N4 kein Vorschlag]';
END $$;

-- (K2) markiert, aber nie eine Abrechnung: nach der Frist fehlen die Termine, und beim zweiten kommt die Kuendigungs-Frage, auch wenn jeder erst
--      in einem viel spaeteren Auszug uebersprungen wird. Lauf 2: jeder Auszug beginnt erst am 71. Tag nach dem Termin, den er ueberspringt
DO $$
DECLARE a int; s int; v jsonb; k text; e date[]; v_from date;
BEGIN
  FOR i IN 1..2 LOOP
    a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 5)); PERFORM pg_temp.mark(s), pg_temp.sender(a);
    k := '$[*] ? (@.metric_key == "recurring_missing:' || s || '")';
    e := CASE i WHEN 1 THEN ARRAY[pg_temp.day(1, 31), pg_temp.feb(), pg_temp.day(3, 31), pg_temp.day(4, 30)]
                ELSE ARRAY[pg_temp.day(1, 5) + 70, pg_temp.day(2, 5) + 70, pg_temp.day(4, 30)] END;
    v_from := pg_temp.day(1, 1);
    FOR n IN 1..cardinality(e) LOOP
      PERFORM pg_temp.run(a, v_from, e[n], 1000); v_from := e[n] + 1;
      PERFORM pg_temp.soll(format('K2 Termine %s %s', i, n), pg_temp.state(s), CASE cardinality(e) - n WHEN 0 THEN 'fehlt 05.01. 05.02.' WHEN 1 THEN 'fehlt 05.01.' ELSE '' END);
      v := finance.fn_advisor_review('finance')->'alerts';
      PERFORM pg_temp.soll(format('K2 Frage %s %s', i, n), (v @? k::jsonpath)::text, (n = cardinality(e))::text);
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PASS [K2 Fehlen nach der Frist]';
END $$;

-- (R) markierte Zahlung ging direkt vom Konto ab und kam zurueck: Die Bank holt sie nach, die Abrechnung hakt sie nicht ab. In einem wie in zwei Auszuegen
DO $$
DECLARE a int; s int; p jsonb; v_from date;
  l jsonb := jsonb_build_array(pg_temp.line(pg_temp.day(1, 21), -14.99, 'Beispiel Streaming'), pg_temp.line(pg_temp.day(1, 25), 14.99, 'Beispiel Streaming') || '{"purpose":"Ruecklastschrift"}'::jsonb);
  b jsonb := pg_temp.bill(pg_temp.day(2, 5), 200);
BEGIN
  FOR i IN 1..2 LOOP
    a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 20)); PERFORM pg_temp.mark(s), pg_temp.sender(a);
    v_from := pg_temp.day(1, 1);
    IF i = 2 THEN PERFORM pg_temp.run(a, v_from, pg_temp.day(1, 31), 1000, l); v_from := pg_temp.day(2, 1); END IF;
    p := pg_temp.run(a, v_from, pg_temp.day(2, 10), 1000, CASE i WHEN 1 THEN l || b ELSE jsonb_build_array(b) END);
    PERFORM pg_temp.soll('R Termin ' || i, pg_temp.state(s), ''), pg_temp.soll('R Merker ' || i, pg_temp.bills(a), 'yes 05.02. 200.00 -> 200.00 0/0'),
            pg_temp.soll('R Summen ' || i, pg_temp.sums(a), 'offen -200.00 einmalig 0.00 Rest -200.00 einzeln -200.00 Stand 800.00');
    PERFORM pg_temp.run(a, pg_temp.day(2, 11), pg_temp.feb(), 800, jsonb_build_array(pg_temp.line(pg_temp.day(2, 12), -14.99, 'Beispiel Streaming'), pg_temp.line(pg_temp.day(2, 21), -14.99, 'Beispiel Streaming')));
    PERFORM pg_temp.soll('R Nachholung ' || i, pg_temp.state(s), '20.01.=12.02.-14.99 20.02.=21.02.-14.99'),
            pg_temp.soll('R danach ' || i, pg_temp.sums(a), 'offen 0.00 einmalig 0.00 Rest 0.00 einzeln - Stand 770.02');
  END LOOP;
  RAISE NOTICE 'PASS [R Ruecklastschrift]';
END $$;

-- (V) Export: die Abrechnung war im vorigen App-Stand nur vorgemerkt, dazu ist ein Uebertrag vom 18.10. noch unterwegs. 14,99 + 240,00 = 254,99
--     stecken in den 398,20; der Uebertrag gehoert trotzdem hinter den bestaetigten Stand, sonst zaehlt er im naechsten Export noch einmal
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('t_cb.today', true), '')::date, (p_at AT TIME ZONE pg_catalog.current_setting('TimeZone'))::date) $$;
CREATE FUNCTION pg_temp.export(p_acct int, p_today date, p_app numeric, p_rows jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_p jsonb; v_prep jsonb; v_app jsonb;
BEGIN
  PERFORM set_config('t_cb.today', p_today::text, true);
  v_p := jsonb_build_object('source', 'file', 'account_name', (SELECT name FROM finance.accounts WHERE id = p_acct), 'closing_balance', p_app::text, 'table', jsonb_build_object('rows',
    '[["Booking Date","Value Date","Partner Name","Partner Iban","Type","Payment Reference","Account Name","Amount (EUR)","Original Amount","Original Currency","Exchange Rate"]]'::jsonb
    || (SELECT jsonb_agg(jsonb_build_array(r->>0, r->>0, r->>1, COALESCE(r->>4, ''), 'Direct Debit', r->>2, 'Hauptkonto', r->>3, '', '', '')) FROM jsonb_array_elements(p_rows) r)));
  v_prep := finance.fn_statement_prepare(v_p);
  v_app := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
  IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Export nicht buchbar]: % / %', v_app, v_prep; END IF;
  RETURN v_prep;
END $$;
DO $$
DECLARE c_iban CONSTANT text[] := '{DE89370400440532013000,DE79000000000000000002}'; a int; b int; s int; j int; r jsonb; p jsonb; z jsonb := '[["2026-10-10","Lebensmittel","","-1.80"]]';
BEGIN
  FOR i IN 0..1 LOOP
    PERFORM set_config('t_cb.today', '2026-10-01', true);
    a := (finance.fn_create_account(jsonb_build_object('name', '__cb_v' || i, 'account_type', 'cash', 'currency', 'EUR', 'bank', 'N26', 'opening_balance', 1000, 'opening_balance_date', '2026-09-30'))->>'account_id')::int;
    b := (finance.fn_create_account(jsonb_build_object('name', '__cb_w' || i, 'account_type', 'cash', 'currency', 'EUR', 'opening_balance', 500, 'opening_balance_date', '2026-09-30'))->>'account_id')::int;
    UPDATE finance.accounts SET account_number = c_iban[i + 1] WHERE id = b;
    s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, '2026-10-06'); j := pg_temp.rp(a, 'Jahresbeitrag Kegelclub', -240, '2026-10-06', 'year');
    PERFORM pg_temp.sender(a);
    IF i = 1 THEN PERFORM pg_temp.mark(s), pg_temp.mark(j); END IF;
    PERFORM pg_temp.export(a, '2026-10-16', 600, z);
    PERFORM pg_temp.soll('V Vormerkung ' || i, (SELECT export_gap::text FROM finance.bank_statements WHERE account_id = a), '-398.20');
    PERFORM set_config('t_cb.today', '2026-10-21', true);
    r := finance.fn_book_transfer(jsonb_build_object('from_account_id', b, 'to_account_id', a, 'amount', 100, 'transaction_date', '2026-10-18', 'from_account_name', '__cb_w' || i, 'to_account_name', '__cb_v' || i));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Uebertrag: %', r; END IF;
    z := z || '[["2026-10-17","Musterbank","Kreditkartenabrechnung","-398.20"]]';
    p := pg_temp.export(a, '2026-10-21', 600, z);
    PERFORM pg_temp.soll('V Uebertrag ' || i, (SELECT string_agg(t.transaction_date::text, ' ') FROM finance.transactions t WHERE t.account_id = a AND t.amount = 100), '2026-10-21'),
            pg_temp.soll('V ungeklaert ' || i, (p->>'rest_unexplained')::numeric(12,2)::text, '0.00'),
            pg_temp.soll('V bestaetigt ' || i, finance.fn_get_balance_as_of(a, '2026-10-20')::numeric(12,2)::text, '600.00');
    IF i = 1 THEN PERFORM pg_temp.soll('V Streaming', split_part(pg_temp.state(s), ' ', 1), '06.10.=17.10.-14.99'), pg_temp.soll('V Jahr', pg_temp.state(j), '06.10.=17.10.-240.00'); END IF;
    p := pg_temp.export(a, '2026-10-26', 700, z || jsonb_build_array(jsonb_build_array('2026-10-22', 'Eigenes Konto', 'Uebertrag', '100.00', c_iban[i + 1])));
    PERFORM pg_temp.soll('V naechster Export ' || i, concat_ws(' ', (p->>'unmatched_in')::numeric(12,2), (p->>'lump')::numeric(12,2), finance.fn_get_balance(a)::numeric(12,2)), '0.00 0.00 700.00');
    z := '[["2026-10-10","Lebensmittel","","-1.80"]]';
  END LOOP;
  PERFORM set_config('t_cb.today', '', true);
  RAISE NOTICE 'PASS [V Vormerkung und Uebertrag]';
END $$;

-- (H) Satz auf der Buchungs-Karte je Abrechnung, in der etwas steckt: mit und ohne Rest, eine und zwei Zahlungen; zwei Termine derselben stehen mit ihrem Tag
DO $$
DECLARE a int; x record; p jsonb;
BEGIN
  FOR x IN SELECT * FROM (VALUES (398.20, 2, 'card_bill_rest Beispiel-Streaming,Musik-Abo 398.20 372.22'), (25.98, 2, 'card_bill Beispiel-Streaming,Musik-Abo 25.98 0.00'),
                                 (398.20, 1, 'card_bill_rest_one Beispiel-Streaming 398.20 383.21'), (14.99, 1, 'card_bill_one Beispiel-Streaming 14.99 0.00'), (20.00, 2, NULL)) v(bill, n, want) LOOP
    a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.mark(pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 5)));
    IF x.n = 2 THEN PERFORM pg_temp.mark(pg_temp.rp(a, 'Musik-Abo', -10.99, pg_temp.day(1, 5))); END IF;
    p := pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(1, 20), x.bill)));
    PERFORM pg_temp.soll('H ' || x.bill || '/' || x.n, (SELECT string_agg(concat_ws(' ', split_part(e->>'value', '.', 3), (SELECT string_agg(z #>> '{}', ',' ORDER BY z #>> '{}') FROM jsonb_path_query(e->'params'->'names', '$.** ? (@.type() == "string" && @ like_regex "^[BM]")') z),
                e->'params'->'amount'->>'value', e->'params'->'rest'->>'value'), ', ') FROM jsonb_array_elements(p->'card_lines') e WHERE e->>'value' LIKE 'finance.note.card_bill%' AND NOT COALESCE((e->>'detail')::boolean, false)), x.want);
  END LOOP;
  a := pg_temp.acct(); PERFORM pg_temp.sender(a), pg_temp.mark(pg_temp.rp(a, 'Beispiel-Streaming', -14.99, pg_temp.day(1, 5)));
  p := pg_temp.run(a, pg_temp.day(1, 1), pg_temp.feb(), 1000, jsonb_build_array(pg_temp.bill(pg_temp.day(2, 20), 100)));
  PERFORM pg_temp.soll('H zwei Termine', (SELECT string_agg(e->>'value' || ' ' || (SELECT string_agg(z #>> '{}', '/') FROM jsonb_path_query(e->'params'->'names', '$.**.day ? (@.type() == "string")') z) || ' ' || (e->'params'->'rest'->>'value'), ', ')
      FROM jsonb_array_elements(p->'card_lines') e WHERE e->>'value' LIKE 'finance.note.card_bill%'), 'finance.note.card_bill_rest 5/5 70.02');
  RAISE NOTICE 'PASS [H Satz auf der Karte]';
END $$;
ROLLBACK;
