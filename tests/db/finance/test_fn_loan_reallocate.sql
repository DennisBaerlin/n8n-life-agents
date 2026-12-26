-- tests/db/finance/test_fn_loan_reallocate.sql
-- Zins und Tilgung nach Loeschen und Nachtragen einer Kredit-Zahlung (fn_loan_allocate, fn_loan_reallocate, fn_loan_resplit). Alle Zahlen von
-- Hand gerechnet: 90.000 zu 3,6 % = 270,00 im Monat, Rate 800. Der Vergleich beliebiger Folgen steht in test_prop_loan_resplit_vs_fresh.sql.
BEGIN;

CREATE TEMP TABLE kr (name text PRIMARY KEY, loan int, acc int, giro int, rp int, erste date);

CREATE FUNCTION pg_temp.kredit(p_name text, p_rest numeric, p_zins numeric, p_rate numeric, p_erste date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE g int; a int; l int; r int;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__lra_g_' || p_name, 'cash', 'EUR', 'active') RETURNING id INTO g;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__lra_k_' || p_name, 'loan', 'EUR', 'active') RETURNING id INTO a;
  IF p_rate IS NOT NULL THEN
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
      VALUES ('__lra_r_' || p_name, g, -p_rate, 'month', p_erste, p_erste) RETURNING id INTO r; END IF;
  INSERT INTO finance.loans (name, interest_rate, status, loan_account_id, debit_account_id, recurring_payment_id)
    VALUES ('__lra_' || p_name, p_zins, CASE WHEN r IS NULL THEN 'paused' ELSE 'active' END::finance.loan_status, a, g, r) RETURNING id INTO l;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, loan_id) VALUES (a, -p_rest, p_erste - 40, 'disbursement', l);
  INSERT INTO kr VALUES (p_name, l, a, g, r, p_erste);
END $$;
CREATE FUNCTION pg_temp.due(p_name text, p_n int) RETURNS date LANGUAGE sql AS $$ SELECT (erste + make_interval(months => p_n - 1))::date FROM kr WHERE name = p_name $$;
-- Rate Nr. n ueber ihren Termin (Weg der Erinnerung und des Kontoauszugs)
CREATE FUNCTION pg_temp.rate(p_name text, p_n int, p_betrag numeric DEFAULT NULL, p_tag date DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', rp, 'due_date', pg_temp.due(p_name, p_n), 'amount', p_betrag,
           'transaction_date', COALESCE(p_tag, pg_temp.due(p_name, p_n)))) FROM kr WHERE name = p_name $$;
-- Zahlung im Chat
CREATE FUNCTION pg_temp.zahl(p_name text, p_betrag numeric, p_tag date, p_tilgung numeric DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_book_loan_payment(jsonb_build_object('loan_id', loan, 'loan_account_id', acc, 'debit_account_id', giro,
           'payment_amount', p_betrag, 'payment_date', p_tag, 'principal_amount', p_tilgung)) FROM kr WHERE name = p_name $$;
CREATE FUNCTION pg_temp.tx(p jsonb) RETURNS int LANGUAGE sql AS $$ SELECT COALESCE(p->>'loan_payment_tx_id', p->>'transaction_id', p->>'settlement_tx_id')::int $$;
CREATE FUNCTION pg_temp.weg(p jsonb) RETURNS jsonb LANGUAGE sql AS $$ SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', pg_temp.tx(p))) $$;
CREATE FUNCTION pg_temp.rest(p_name text) RETURNS numeric LANGUAGE sql AS $$ SELECT -finance.fn_get_balance(acc) FROM kr WHERE name = p_name $$;
CREATE FUNCTION pg_temp.stand(p_name text) RETURNS text LANGUAGE sql AS $$ SELECT l.status::text FROM finance.loans l JOIN kr ON kr.loan = l.id WHERE kr.name = p_name $$;
CREATE FUNCTION pg_temp.zinssatz(p_name text, p numeric) RETURNS void LANGUAGE sql AS $$ UPDATE finance.loans SET interest_rate = p WHERE id = (SELECT loan FROM kr WHERE name = p_name) $$;
-- gespeicherter Zins einer Zahlung = Betrag minus Tilgungs-Bein
CREATE FUNCTION pg_temp.zins(p jsonb) RETURNS numeric LANGUAGE sql AS $$
  SELECT -t.amount - COALESCE((SELECT sum(x.amount) FROM finance.transactions x WHERE x.group_id = t.group_id AND x.category = 'principal'), 0)
    FROM finance.transactions t WHERE t.id = pg_temp.tx(p) $$;
-- Parameter der Kartenzeile mit diesem Text, NULL = Zeile fehlt
CREATE FUNCTION pg_temp.zeile(p jsonb, p_key text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT e->'params' FROM jsonb_array_elements(p->'card_lines') e WHERE e->>'value' = 'finance.note.' || p_key LIMIT 1 $$;
CREATE FUNCTION pg_temp.soll(p_fall text, p_ist numeric, p_soll numeric) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_ist IS DISTINCT FROM p_soll THEN RAISE EXCEPTION 'FAIL %: % statt %', p_fall, p_ist, p_soll; END IF; END $$;
CREATE FUNCTION pg_temp.wahr(p_fall text, p_ok boolean, p_info text DEFAULT '') RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_ok IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL %: %', p_fall, p_info; END IF; END $$;
CREATE FUNCTION pg_temp.gut(p_fall text, p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN IF (p->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL %: %', p_fall, p; END IF; RETURN p; END $$;

-- Loeschen und neu buchen
DO $$
DECLARE e date := (current_date - interval '3 months')::date; x jsonb; r1 jsonb; r2 jsonb; r3 jsonb; v jsonb;
BEGIN
  -- [A1] Sondertilgung 15.000 traegt 270 (Tilgung 14.730), Rate 1 traegt 0, Rate 2 auf 74.470 = 223,41. Ohne die Sondertilgung: Rate 1 270/530 -> 89.470,
  --      Rate 2 268,41/531,59 -> 88.938,41. Zwei Raten neu aufgeteilt, Zins 270 + 45 = 315,00 mehr.
  PERFORM pg_temp.kredit('a1', 90000, 3.6, 800, e);
  x := pg_temp.gut('A1', pg_temp.zahl('a1', 15000, pg_temp.due('a1', 1) + 5)); r1 := pg_temp.gut('A1', pg_temp.rate('a1', 1)); r2 := pg_temp.gut('A1', pg_temp.rate('a1', 2));
  PERFORM pg_temp.soll('A1 Zins Rate 2 vorher', pg_temp.zins(r2), 223.41);
  v := pg_temp.gut('A1', pg_temp.weg(x));
  PERFORM pg_temp.soll('A1 Rest', pg_temp.rest('a1'), 88938.41);
  PERFORM pg_temp.soll('A1 Zins Rate 1', pg_temp.zins(r1), 270); PERFORM pg_temp.soll('A1 Zins Rate 2', pg_temp.zins(r2), 268.41);
  PERFORM pg_temp.wahr('A1 Karte', (pg_temp.zeile(v, 'loan_resplit_more')->'n'->>'value')::int = 2
          AND (pg_temp.zeile(v, 'loan_resplit_more')->'amount'->>'value')::numeric = 315
          AND pg_temp.zeile(v, 'loan_resplit_more')->'date' = core.fn_ui_date(pg_temp.due('a1', 1)) AND pg_temp.zeile(v, 'loan_resplit_kept') IS NULL, v::text);
  PERFORM pg_temp.wahr('A1 Rueckgabe', v->'loan_resplit' @> '{"count": 2, "kept": 0}' AND (v->'loan_resplit'->>'interest_change')::numeric = 315
          AND (v->'loan_resplit'->>'from')::date = pg_temp.due('a1', 1), v::text);
  PERFORM pg_temp.wahr('A1 Kreditkonto auf der Karte', EXISTS (SELECT 1 FROM jsonb_array_elements(v->'accounts') a, kr WHERE kr.name = 'a1'
          AND (a->>'account_id')::int = kr.acc AND (a->>'balance')::numeric = -88938.41 AND (a->>'change')::numeric = -(14730 + 315)), v::text);
  PERFORM pg_temp.wahr('A1 Text der Rate', (SELECT description LIKE '%Tilgung 531.59 + Zins 268.41%' FROM finance.transactions WHERE id = pg_temp.tx(r2)));

  -- [A2] Rate 1 -> 89.470, Sondertilgung (Zins 0) -> 74.470, Rate 2 223,41 -> 73.893,41, Rate 3 221,68 -> 73.315,09. Loeschen, neu buchen, gleich.
  PERFORM pg_temp.kredit('a2', 90000, 3.6, 800, e);
  PERFORM pg_temp.gut('A2', pg_temp.rate('a2', 1)); x := pg_temp.gut('A2', pg_temp.zahl('a2', 15000, pg_temp.due('a2', 1) + 5));
  r2 := pg_temp.gut('A2', pg_temp.rate('a2', 2)); r3 := pg_temp.gut('A2', pg_temp.rate('a2', 3));
  PERFORM pg_temp.soll('A2 Rest', pg_temp.rest('a2'), 73315.09);
  PERFORM pg_temp.gut('A2', pg_temp.weg(x));
  -- 88.938,41 * 0,3 % = 266,82 -> 88.405,23
  PERFORM pg_temp.soll('A2 ohne Sondertilgung', pg_temp.rest('a2'), 88405.23);
  v := pg_temp.gut('A2', pg_temp.zahl('a2', 15000, pg_temp.due('a2', 1) + 5));
  PERFORM pg_temp.soll('A2 neu gebucht', pg_temp.rest('a2'), 73315.09);
  PERFORM pg_temp.soll('A2 Rueckgabe', (v->>'remaining_debt')::numeric, 73315.09);
  -- Zins beider Raten zusammen: 445,09 statt 535,23 = 90,14 weniger
  PERFORM pg_temp.wahr('A2 Karte beim Nachtragen', (pg_temp.zeile(v, 'loan_resplit_less')->'n'->>'value')::int = 2
          AND (pg_temp.zeile(v, 'loan_resplit_less')->'amount'->>'value')::numeric = 90.14, v::text);

  -- [A3] genannte Sondertilgung bleibt reine Tilgung, auch wenn ihre Rate wegfaellt
  PERFORM pg_temp.kredit('a3', 90000, 3.6, 800, e);
  r1 := pg_temp.gut('A3', pg_temp.rate('a3', 1)); PERFORM pg_temp.gut('A3', pg_temp.zahl('a3', 15000, pg_temp.due('a3', 1) + 5, 15000));
  PERFORM pg_temp.gut('A3', pg_temp.weg(r1)); PERFORM pg_temp.soll('A3 Rest', pg_temp.rest('a3'), 75000);
  -- [A4] die nachgetragene Rate rechnet auf die Schuld an ihrem Termin: 270, nicht 225
  r1 := pg_temp.gut('A4', pg_temp.rate('a3', 1)); PERFORM pg_temp.soll('A4 Zins', pg_temp.zins(r1), 270);

  -- [A5] Rate 1 geloescht: Die Sondertilgung traegt den Zins des Termins, neu gebucht ist er wieder einmal da
  PERFORM pg_temp.kredit('a5', 90000, 3.6, 800, e);
  r1 := pg_temp.gut('A5', pg_temp.rate('a5', 1)); x := pg_temp.gut('A5', pg_temp.zahl('a5', 15000, pg_temp.due('a5', 1) + 5));
  PERFORM pg_temp.gut('A5', pg_temp.weg(r1)); PERFORM pg_temp.soll('A5 Zins Sondertilgung', pg_temp.zins(x), 270);
  r1 := pg_temp.gut('A5', pg_temp.rate('a5', 1)); PERFORM pg_temp.soll('A5 Rest', pg_temp.rest('a5'), 74470);

  -- [A6] genannter Zins im selben Termin geht vor: Rate 1 mit 270, dann 1.000 mit 990 Tilgung -> die Rate traegt 260, Rest 90.000 - 540 - 990
  PERFORM pg_temp.kredit('a6', 90000, 3.6, 800, e);
  r1 := pg_temp.gut('A6', pg_temp.rate('a6', 1)); x := pg_temp.gut('A6', pg_temp.zahl('a6', 1000, pg_temp.due('a6', 1) + 5, 990));
  PERFORM pg_temp.soll('A6 Zins Rate', pg_temp.zins(r1), 260); PERFORM pg_temp.soll('A6 Rest', pg_temp.rest('a6'), 88470);
  PERFORM pg_temp.wahr('A6 Karte', (pg_temp.zeile(x, 'loan_resplit_less')->'amount'->>'value')::numeric = 10, x::text);
  PERFORM pg_temp.gut('A6', pg_temp.weg(x)); PERFORM pg_temp.soll('A6 zurueck', pg_temp.rest('a6'), 89470);

  -- [A7] ohne Rate, zwei Zahlungen am selben Tag: die groessere zuerst. 1.000 traegt 270 -> 89.270, 500 traegt 267,81 -> 89.037,81; egal, wann gebucht
  PERFORM pg_temp.kredit('a7', 90000, 3.6, NULL, e);
  x := pg_temp.gut('A7', pg_temp.zahl('a7', 1000, e)); r1 := pg_temp.gut('A7', pg_temp.zahl('a7', 500, e));
  PERFORM pg_temp.soll('A7 Rest', pg_temp.rest('a7'), 89037.81);
  PERFORM pg_temp.gut('A7', pg_temp.weg(x)); PERFORM pg_temp.soll('A7 nur 500', pg_temp.rest('a7'), 89770);
  PERFORM pg_temp.gut('A7', pg_temp.zahl('a7', 1000, e)); PERFORM pg_temp.soll('A7 neu gebucht', pg_temp.rest('a7'), 89037.81);
  RAISE NOTICE 'PASS reallocate [A1-A7 loeschen und neu buchen]';
END $$;

-- Zinsaenderung und Altbestand
DO $$
DECLARE e date := (current_date - interval '3 months')::date; x jsonb; r1 jsonb; r2 jsonb; r3 jsonb; v jsonb;
BEGIN
  -- [B1] Rate 1 und 2 zu 3,6 %, Rate 3 zu 2,4 %: 88.938,41 * 0,2 % = 177,88 -> 88.316,29. Eine spaetere Loeschung laesst jede Rate bei ihrem Satz.
  PERFORM pg_temp.kredit('b1', 90000, 3.6, 800, e);
  r1 := pg_temp.gut('B1', pg_temp.rate('b1', 1)); r2 := pg_temp.gut('B1', pg_temp.rate('b1', 2)); PERFORM pg_temp.zinssatz('b1', 2.4);
  r3 := pg_temp.gut('B1', pg_temp.rate('b1', 3)); PERFORM pg_temp.soll('B1 Rest', pg_temp.rest('b1'), 88316.29);
  -- reine Tilgung 1.000 nach Rate 1: Rate 2 265,41 -> 87.935,41, Rate 3 175,87 -> 87.311,28
  x := pg_temp.gut('B1', pg_temp.zahl('b1', 1000, pg_temp.due('b1', 1) + 5, 1000)); PERFORM pg_temp.soll('B1 mit Tilgung', pg_temp.rest('b1'), 87311.28);
  PERFORM pg_temp.gut('B1', pg_temp.weg(x)); PERFORM pg_temp.soll('B1 zurueck', pg_temp.rest('b1'), 88316.29);
  -- [B2] bewusste Grenze: Rate 2 neu gebucht nimmt den Satz von Rate 3 (89.470 * 0,2 % = 178,94 -> 88.848,94, Rate 3 177,70 -> 88.226,64); die Karte nennt beide
  PERFORM pg_temp.gut('B2', pg_temp.weg(r2)); r2 := pg_temp.gut('B2', pg_temp.zahl('b1', 800, pg_temp.due('b1', 2)));
  PERFORM pg_temp.soll('B2 Rest', pg_temp.rest('b1'), 88226.64);
  PERFORM pg_temp.wahr('B2 Karte', (pg_temp.zeile(r2, 'loan_rate_differs')->'now'->>'value')::numeric = 2.4
          AND (pg_temp.zeile(r2, 'loan_rate_differs')->'old'->>'value')::numeric = 3.6, r2::text);
  -- [B3] der genannte Ausweg: loeschen und mit der Tilgung der Bank buchen (800 - 268,41 = 531,59)
  PERFORM pg_temp.gut('B3', pg_temp.weg(r2)); r2 := pg_temp.gut('B3', pg_temp.zahl('b1', 800, pg_temp.due('b1', 2), 531.59));
  PERFORM pg_temp.soll('B3 Rest', pg_temp.rest('b1'), 88316.29);
  PERFORM pg_temp.wahr('B3 Rate zugeordnet, kein Hinweis', (r2->>'matched_due_date')::date = pg_temp.due('b1', 2) AND pg_temp.zeile(r2, 'loan_rate_differs') IS NULL, r2::text);

  -- [B4] falscher Satz: Der Zins wurde erst nach Rate 2 berichtigt. Rate 2 geloescht und neu gebucht -> neuer Satz, 88.848,94, mit Hinweis
  PERFORM pg_temp.kredit('b4', 90000, 3.6, 800, e);
  PERFORM pg_temp.gut('B4', pg_temp.rate('b4', 1)); r2 := pg_temp.gut('B4', pg_temp.rate('b4', 2)); PERFORM pg_temp.zinssatz('b4', 2.4);
  PERFORM pg_temp.gut('B4', pg_temp.weg(r2)); r2 := pg_temp.gut('B4', pg_temp.zahl('b4', 800, pg_temp.due('b4', 2)));
  PERFORM pg_temp.soll('B4 Rest', pg_temp.rest('b4'), 88848.94);
  PERFORM pg_temp.wahr('B4 Karte', (pg_temp.zeile(r2, 'loan_rate_differs')->'now'->>'value')::numeric = 2.4, r2::text);
  -- noch einmal, jetzt mit gleichem Satz: kein Hinweis
  PERFORM pg_temp.gut('B4', pg_temp.weg(r2)); r2 := pg_temp.gut('B4', pg_temp.zahl('b4', 800, pg_temp.due('b4', 2)));
  PERFORM pg_temp.wahr('B4 gleicher Satz', pg_temp.zeile(r2, 'loan_rate_differs') IS NULL AND pg_temp.rest('b4') = 88848.94, r2::text);

  -- [B5] Altbestand ohne gespeicherten Satz: A1 mit Buchungen von frueher
  PERFORM pg_temp.kredit('b5', 90000, 3.6, 800, e);
  x := pg_temp.gut('B5', pg_temp.zahl('b5', 15000, pg_temp.due('b5', 1) + 5)); r1 := pg_temp.gut('B5', pg_temp.rate('b5', 1)); PERFORM pg_temp.gut('B5', pg_temp.rate('b5', 2));
  UPDATE finance.transactions SET loan_interest_rate = NULL WHERE loan_id = (SELECT loan FROM kr WHERE name = 'b5');
  PERFORM pg_temp.gut('B5', pg_temp.weg(x)); PERFORM pg_temp.soll('B5 Rest', pg_temp.rest('b5'), 88938.41);
  PERFORM pg_temp.soll('B5 Satz eingetragen', (SELECT loan_interest_rate FROM finance.transactions WHERE id = pg_temp.tx(r1)), 3.6);
  -- [B6] Altbestand, der nicht zur Regel passt (inzwischen anderer Satz): Rate 2 behaelt 223,41 + 1,59 = 225,00, die Karte sagt es
  PERFORM pg_temp.kredit('b6', 90000, 3.6, 800, e);
  x := pg_temp.gut('B6', pg_temp.zahl('b6', 15000, pg_temp.due('b6', 1) + 5, 15000)); r2 := pg_temp.gut('B6', pg_temp.rate('b6', 2));
  PERFORM pg_temp.soll('B6 Zins Rate 2 vorher', pg_temp.zins(r2), 225);
  UPDATE finance.transactions SET loan_interest_rate = NULL WHERE loan_id = (SELECT loan FROM kr WHERE name = 'b6'); PERFORM pg_temp.zinssatz('b6', 2.4);
  v := pg_temp.gut('B6', pg_temp.weg(x)); PERFORM pg_temp.soll('B6 Zins Rate 2', pg_temp.zins(r2), 225);
  PERFORM pg_temp.wahr('B6 Karte', (pg_temp.zeile(v, 'loan_resplit_kept')->'n'->>'value')::int = 1, v::text);
  RAISE NOTICE 'PASS reallocate [B1-B6 Zinsaenderung, Altbestand]';
END $$;

-- Abloesung, zu kleine Rate, Guthaben
DO $$
DECLARE e date := (current_date - interval '2 months')::date; x jsonb; r1 jsonb; r2 jsonb; s jsonb; v jsonb; w numeric; g int;
BEGIN
  -- [C1] Abloesung vor der ersten Rate: 90.000 + 270; zurueck laeuft der Kredit wieder
  PERFORM pg_temp.kredit('c1', 90000, 3.6, 800, current_date + 20);
  x := pg_temp.gut('C1', pg_temp.zahl('c1', 90270, current_date));
  PERFORM pg_temp.wahr('C1', pg_temp.rest('c1') = 0 AND pg_temp.stand('c1') = 'paid_off', x::text);
  PERFORM pg_temp.gut('C1', pg_temp.weg(x)); PERFORM pg_temp.wahr('C1 zurueck', pg_temp.rest('c1') = 90000 AND pg_temp.stand('c1') = 'active');

  -- [C2] Abloese-Zahlung nach gebuchter Rate: 89.470 + 268,41. Rate 1 geloescht: Die Zahlung traegt 270, offen 90.000 - 89.468,41 = 531,59; neu gebucht wieder 0
  PERFORM pg_temp.kredit('c2', 90000, 3.6, 800, e);
  r1 := pg_temp.gut('C2', pg_temp.rate('c2', 1)); x := pg_temp.gut('C2', pg_temp.zahl('c2', 89738.41, pg_temp.due('c2', 1) + 5));
  PERFORM pg_temp.wahr('C2', pg_temp.zins(x) = 268.41 AND pg_temp.stand('c2') = 'paid_off', x::text);
  PERFORM pg_temp.gut('C2', pg_temp.weg(r1)); PERFORM pg_temp.wahr('C2 offen', pg_temp.rest('c2') = 531.59 AND pg_temp.stand('c2') = 'active', pg_temp.rest('c2')::text);
  r1 := pg_temp.gut('C2', pg_temp.rate('c2', 1));
  PERFORM pg_temp.wahr('C2 neu gebucht', pg_temp.rest('c2') = 0 AND pg_temp.stand('c2') = 'paid_off' AND pg_temp.zins(r1) = 270 AND pg_temp.zins(x) = 268.41, r1::text);

  -- [C3] Rate 1, Rate 2, Abloesung 88.938,41, Rate 1 geloescht -> Rate 2 traegt 270, offen 531,59; neu gebucht -> wieder abbezahlt
  PERFORM pg_temp.kredit('c3', 90000, 3.6, 800, e);
  r1 := pg_temp.gut('C3', pg_temp.rate('c3', 1)); r2 := pg_temp.gut('C3', pg_temp.rate('c3', 2));
  s := pg_temp.gut('C3', finance.fn_settle_loan(jsonb_build_object('loan_name', '__lra_c3', 'debit_account_id', (SELECT giro FROM kr WHERE name = 'c3'), 'settlement_date', pg_temp.due('c3', 2) + 5)));
  PERFORM pg_temp.gut('C3', pg_temp.weg(r1)); PERFORM pg_temp.wahr('C3 offen', pg_temp.rest('c3') = 531.59 AND pg_temp.stand('c3') = 'active', pg_temp.rest('c3')::text);
  PERFORM pg_temp.gut('C3', pg_temp.rate('c3', 1)); PERFORM pg_temp.wahr('C3 neu gebucht', pg_temp.rest('c3') = 0 AND pg_temp.stand('c3') = 'paid_off', pg_temp.rest('c3')::text);
  PERFORM pg_temp.gut('C3', pg_temp.weg(s)); PERFORM pg_temp.wahr('C3 Abloesung zurueck', pg_temp.rest('c3') = 88938.41 AND pg_temp.stand('c3') = 'active', pg_temp.rest('c3')::text);

  -- [C4] frueh gebuchte Rate 2, Abloesung vor ihrem Termin, Rate 2 geloescht: Neu buchen geht erst nach der Ruecknahme der Abloesung; der genannte Weg bis ans Ende
  PERFORM pg_temp.kredit('c4', 90000, 3.6, 800, current_date - 20);
  PERFORM pg_temp.gut('C4', pg_temp.rate('c4', 1)); r2 := pg_temp.gut('C4', pg_temp.rate('c4', 2, NULL, current_date - 5));
  s := pg_temp.gut('C4', finance.fn_settle_loan(jsonb_build_object('loan_name', '__lra_c4', 'debit_account_id', (SELECT giro FROM kr WHERE name = 'c4'), 'settlement_date', current_date - 3)));
  PERFORM pg_temp.gut('C4', pg_temp.weg(r2)); w := pg_temp.rest('c4'); v := pg_temp.rate('c4', 2, NULL, current_date - 5);
  PERFORM pg_temp.wahr('C4 abgelehnt', (v->>'ok')::boolean IS FALSE AND v->>'reason' LIKE '%transaction id ' || pg_temp.tx(s) || ')%' AND NOT v ? 'payoff_amount' AND pg_temp.rest('c4') = w, v::text);
  v := finance.fn_get_loan_payment_split((SELECT jsonb_build_object('loan_id', loan, 'payment_date', current_date) FROM kr WHERE name = 'c4'));
  PERFORM pg_temp.wahr('C4 ohne Betrag nie still kleiner', (v->>'ok')::boolean IS FALSE AND v->>'reason' LIKE '%transaction id ' || pg_temp.tx(s) || ')%', v::text);
  PERFORM pg_temp.gut('C4', pg_temp.weg(s)); PERFORM pg_temp.gut('C4', pg_temp.rate('c4', 2, NULL, current_date - 5));
  PERFORM pg_temp.soll('C4 Rest', pg_temp.rest('c4'), 88938.41);
  PERFORM pg_temp.gut('C4', finance.fn_settle_loan(jsonb_build_object('loan_name', '__lra_c4', 'debit_account_id', (SELECT giro FROM kr WHERE name = 'c4'), 'settlement_date', current_date - 3)));
  PERFORM pg_temp.wahr('C4 am Ende', pg_temp.rest('c4') = 0 AND pg_temp.stand('c4') = 'paid_off');

  -- [C5] kleine Rate: Die Sondertilgung 5.000 trug 270, Rate 1 mit 100 nichts. Ohne sie reicht die Rate nicht: Zins 100, Tilgung 0, es fehlen 170.
  PERFORM pg_temp.kredit('c5', 90000, 3.6, 800, e);
  x := pg_temp.gut('C5', pg_temp.zahl('c5', 5000, pg_temp.due('c5', 1) + 5)); r1 := pg_temp.gut('C5', pg_temp.rate('c5', 1, 100));
  PERFORM pg_temp.soll('C5 Rest vorher', pg_temp.rest('c5'), 85170);
  v := pg_temp.gut('C5', pg_temp.weg(x)); PERFORM pg_temp.soll('C5 Rest', pg_temp.rest('c5'), 90000);
  PERFORM pg_temp.wahr('C5 Karte', (pg_temp.zeile(v, 'loan_rate_short')->'amount'->>'value')::numeric = 170
          AND pg_temp.zeile(v, 'loan_rate_short')->'date' = core.fn_ui_date(pg_temp.due('c5', 1)), v::text);
  PERFORM pg_temp.wahr('C5 kein leeres Bein', NOT EXISTS (SELECT 1 FROM finance.transactions t JOIN finance.transactions x2 ON x2.group_id = t.group_id
          WHERE t.id = pg_temp.tx(r1) AND x2.category = 'principal'));
  -- [C6] Sondertilgung neu gebucht: traegt den Rest 170 -> 4.830 Tilgung, derselbe Stand wie vorher
  x := pg_temp.gut('C6', pg_temp.zahl('c5', 5000, pg_temp.due('c5', 1) + 5)); PERFORM pg_temp.soll('C6 Rest', pg_temp.rest('c5'), 85170);
  PERFORM pg_temp.gut('C6', pg_temp.weg(x));
  -- [C7] der genannte Weg: Rate loeschen, mit dem Zins der Bank buchen (70, Tilgung 30). Der Termin ist wieder erledigt.
  PERFORM pg_temp.gut('C7', pg_temp.weg(r1)); r1 := pg_temp.gut('C7', pg_temp.zahl('c5', 100, pg_temp.due('c5', 1), 30));
  PERFORM pg_temp.wahr('C7', pg_temp.rest('c5') = 89970 AND (r1->>'matched_due_date')::date = pg_temp.due('c5', 1), r1::text);

  -- [C8] dieselbe kleine Rate im bestaetigten Zeitraum: erst den Abgleich zuruecknehmen, dann der Weg aus C7
  PERFORM pg_temp.kredit('c8', 90000, 3.6, 800, e);
  x := pg_temp.gut('C8', pg_temp.zahl('c8', 5000, pg_temp.due('c8', 1) + 5)); r1 := pg_temp.gut('C8', pg_temp.rate('c8', 1, 100)); SELECT giro INTO g FROM kr WHERE name = 'c8';
  PERFORM pg_temp.gut('C8', finance.fn_reconcile_account(jsonb_build_object('account_id', g, 'confirmed_balance', finance.fn_get_balance(g), 'reconciliation_date', pg_temp.due('c8', 1) + 7)));
  v := pg_temp.gut('C8', pg_temp.weg(x));
  PERFORM pg_temp.wahr('C8 Karte', (pg_temp.zeile(v, 'loan_rate_short_confirmed')->'amount'->>'value')::numeric = 170 AND pg_temp.zeile(v, 'loan_rate_short') IS NULL, v::text);
  PERFORM pg_temp.gut('C8', finance.fn_void_bank_statement(jsonb_build_object('account_id', g)));
  PERFORM pg_temp.gut('C8', pg_temp.weg(r1)); PERFORM pg_temp.gut('C8', pg_temp.zahl('c8', 100, pg_temp.due('c8', 1), 30)); PERFORM pg_temp.soll('C8 Rest', pg_temp.rest('c8'), 89970);

  -- [C9] Nachtrag ins Guthaben: 1.500 zu 12 %, Rate 2 traegt 15 -> 715 offen, 600 Tilgung -> 115. Rate 1 mit 800 passt nicht mehr: nichts gebucht, der genannte Betrag geht
  PERFORM pg_temp.kredit('c9', 1500, 12, 800, e);
  PERFORM pg_temp.gut('C9', pg_temp.rate('c9', 2)); PERFORM pg_temp.gut('C9', pg_temp.zahl('c9', 600, pg_temp.due('c9', 2) + 2, 600)); PERFORM pg_temp.soll('C9 offen', pg_temp.rest('c9'), 115);
  v := pg_temp.zahl('c9', 800, pg_temp.due('c9', 1));
  PERFORM pg_temp.wahr('C9 abgelehnt', (v->>'ok')::boolean IS FALSE AND (v->>'payoff_amount')::numeric BETWEEN 100 AND 131 AND pg_temp.rest('c9') = 115, v::text);
  PERFORM pg_temp.gut('C9', pg_temp.rate('c9', 1, (v->>'payoff_amount')::numeric));
  PERFORM pg_temp.wahr('C9 hoechster Betrag', pg_temp.rest('c9') BETWEEN 0 AND 0.01, pg_temp.rest('c9')::text);
  RAISE NOTICE 'PASS reallocate [C1-C9 Abloesung, kleine Rate, Guthaben]';
END $$;

-- Pause, Kontoabgleich, Auszug
DO $$
DECLARE e date := (current_date - interval '2 months')::date; a jsonb; b jsonb; r1 jsonb; v jsonb; k kr%ROWTYPE; s int; m int;
BEGIN
  -- [D1] zwei Zahlungen in der Pause tragen einen Monatszins; faellt die erste weg, traegt ihn die zweite: 90.000 - 730
  PERFORM pg_temp.kredit('d1', 90000, 3.6, 800, e); SELECT * INTO k FROM kr WHERE name = 'd1';
  PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', k.loan, 'status', 'paused')); UPDATE finance.recurring_payments SET paused_since = e - 1 WHERE id = k.rp;
  a := pg_temp.gut('D1', pg_temp.zahl('d1', 4000, e + 3)); b := pg_temp.gut('D1', pg_temp.zahl('d1', 1000, e + 4));
  PERFORM pg_temp.soll('D1 Rest', pg_temp.rest('d1'), 85270);
  PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', k.loan, 'status', 'active'));
  PERFORM pg_temp.gut('D1', pg_temp.weg(a)); PERFORM pg_temp.soll('D1 erste weg', pg_temp.rest('d1'), 89270);
  PERFORM pg_temp.gut('D1', pg_temp.zahl('d1', 4000, e + 3)); PERFORM pg_temp.soll('D1 neu gebucht', pg_temp.rest('d1'), 85270);

  -- [D2] Abgleich erledigt Termin 1 (die Rate steckt im Stand). Die Zahlung davor trug 270 und behaelt ihn, die danach ist reine Tilgung und bleibt es, auch wenn die erste wegfaellt
  PERFORM pg_temp.kredit('d2', 90000, 3.6, 800, e); SELECT * INTO k FROM kr WHERE name = 'd2';
  a := pg_temp.gut('D2', pg_temp.zahl('d2', 4000, e + 3));
  PERFORM pg_temp.gut('D2', finance.fn_reconcile_account(jsonb_build_object('account_id', k.giro, 'confirmed_balance', -4000, 'reconciliation_date', e + 12)));
  -- in einer Transaktion steht now() still, die Reihenfolge muss der Test selbst eintragen
  UPDATE finance.recurring_payment_skips SET skipped_at = now() - interval '1 hour' WHERE recurring_payment_id = k.rp;
  UPDATE finance.transactions SET created_at = now() - interval '2 hours' WHERE loan_id = k.loan;
  b := pg_temp.gut('D2', pg_temp.zahl('d2', 1000, e + 13));
  PERFORM pg_temp.wahr('D2', pg_temp.zins(a) = 270 AND pg_temp.zins(b) = 0 AND pg_temp.rest('d2') = 85270, pg_temp.rest('d2')::text);
  PERFORM pg_temp.gut('D2', pg_temp.weg(a)); PERFORM pg_temp.wahr('D2 erste weg', pg_temp.zins(b) = 0 AND pg_temp.rest('d2') = 89000, pg_temp.rest('d2')::text);

  -- [D3] Auszug zurueckgenommen: Seine Rate 1 faellt weg, die spaeter von Hand gebuchte Rate 2 traegt 270 statt 268,41; die Karte sagt es einmal fuer alles zusammen
  PERFORM pg_temp.kredit('d3', 90000, 3.6, 800, e); SELECT * INTO k FROM kr WHERE name = 'd3';
  r1 := pg_temp.gut('D3', pg_temp.rate('d3', 1));
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (k.giro, e - 5, e + 5, 0, -800, 'EUR', 1, 1, 0, 0) RETURNING id INTO s;
  UPDATE finance.transactions SET bank_statement_id = s WHERE group_id = (SELECT group_id FROM finance.transactions WHERE id = pg_temp.tx(r1));
  UPDATE finance.accounts SET last_reconciled_at = e + 5, last_reconciled_balance = -800 WHERE id = k.giro;
  b := pg_temp.gut('D3', pg_temp.rate('d3', 2));
  v := pg_temp.gut('D3', finance.fn_void_bank_statement(jsonb_build_object('account_id', k.giro)));
  PERFORM pg_temp.wahr('D3', pg_temp.zins(b) = 270 AND (pg_temp.zeile(v, 'loan_resplit_more')->'n'->>'value')::int = 1
          AND (pg_temp.zeile(v, 'loan_resplit_more')->'amount'->>'value')::numeric = 1.59, v::text);

  -- [D4] kleine Rate aus einem Auszug, deren Sondertilgung wegfaellt: Das Tilgungs-Bein geht ins Audit; entsteht es neu, traegt es Gruppe, Tag und Auszug der Rate
  PERFORM pg_temp.kredit('d4', 90000, 3.6, 800, e); SELECT * INTO k FROM kr WHERE name = 'd4';
  a := pg_temp.gut('D4', pg_temp.zahl('d4', 5000, e + 5)); r1 := pg_temp.gut('D4', pg_temp.rate('d4', 1, 200));
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (k.giro, e - 5, e + 5, 0, 0, 'EUR', 1, 1, 0, 0) RETURNING id INTO s;
  UPDATE finance.transactions SET bank_statement_id = s WHERE group_id = (SELECT group_id FROM finance.transactions WHERE id = pg_temp.tx(r1));
  PERFORM pg_temp.gut('D4', pg_temp.weg(a));
  PERFORM pg_temp.wahr('D4 Audit', EXISTS (SELECT 1 FROM finance.transaction_audit WHERE (payload->>'loan_id')::int = k.loan AND payload->>'category' = 'principal' AND (payload->>'amount')::numeric = 200));
  PERFORM pg_temp.gut('D4', pg_temp.zahl('d4', 300, e + 6, 200));   -- 100 genannter Zins: der Rate bleiben 170 von 200, Tilgung 30
  PERFORM pg_temp.wahr('D4 neues Bein', EXISTS (SELECT 1 FROM finance.transactions t JOIN finance.transactions l ON l.group_id = t.group_id AND l.category = 'principal'
          WHERE t.id = pg_temp.tx(r1) AND l.amount = 30 AND l.transaction_date = t.transaction_date AND l.bank_statement_id = s AND l.account_id = k.acc));

  -- [D5] pausierter Kredit mit einer offenen Rate von davor (faellig vor 20 Tagen, Pause seit 10): ohne und mit Betrag ist es diese Rate, nie die naehere nach
  --      der Pause; nach dem Fortsetzen ist nichts mehr offen, Zins einmal 270
  FOR m IN 1..2 LOOP
    PERFORM pg_temp.kredit('d5' || m, 90000, 3.6, 800, current_date - 20); SELECT * INTO k FROM kr WHERE name = 'd5' || m;
    PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', k.loan, 'status', 'paused')); UPDATE finance.recurring_payments SET paused_since = current_date - 10 WHERE id = k.rp;
    v := pg_temp.gut('D5', pg_temp.zahl(k.name, CASE m WHEN 2 THEN 800 END, current_date));
    PERFORM pg_temp.wahr('D5 Rate vor der Pause', (v->>'matched_due_date')::date = k.erste AND (v->>'payment_amount')::numeric = 800 AND pg_temp.rest(k.name) = 89470, v::text);
    v := pg_temp.zahl(k.name, NULL, current_date);
    PERFORM pg_temp.wahr('D5 danach keine offen', (v->>'ok')::boolean IS FALSE, v::text);
    PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', k.loan, 'status', 'active'));
    PERFORM pg_temp.wahr('D5 nach dem Fortsetzen', NOT EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(current_date) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(
            (SELECT recurring_payment_id FROM finance.loans WHERE id = k.loan)))));
  END LOOP;

  -- [D6] Der Auszug traegt Rate 1 nach, als Rate 2 schon gebucht ist: Rate 2 traegt 268,41 statt 270, die Rueckgabe nennt es
  PERFORM pg_temp.kredit('d6', 90000, 3.6, 800, e); SELECT * INTO k FROM kr WHERE name = 'd6';
  b := pg_temp.gut('D6', pg_temp.rate('d6', 2)); PERFORM pg_temp.soll('D6 vorher', pg_temp.zins(b), 270);
  a := jsonb_build_object('account_name', (SELECT name FROM finance.accounts WHERE id = k.giro), 'currency', 'EUR', 'period_start', e - 5, 'period_end', e + 5, 'opening_balance', 0,
         'closing_balance', -800, 'lines', jsonb_build_array(jsonb_build_object('date', e, 'amount', -800, 'counterparty', '__lra_r_d6', 'purpose', 'Kreditrate')));
  v := pg_temp.gut('D6', finance.fn_apply_bank_statement(a || jsonb_build_object('fingerprint', pg_temp.gut('D6', finance.fn_statement_prepare(a))->>'fingerprint')));
  PERFORM pg_temp.wahr('D6', pg_temp.zins(b) = 268.41 AND pg_temp.rest('d6') = 88938.41 AND jsonb_array_length(v->'loan_payments_resplit') = 1
          AND v->'loan_payments_resplit'->0 @> '{"count": 1, "interest_change": -1.59}', v::text);
  RAISE NOTICE 'PASS reallocate [D1-D6 Pause, Abgleich, Auszug]';
END $$;

-- unter den Rollen der Werkzeuge: Buchen und Storno finance_rw, Vorschau auch finance_ro
DO $$
DECLARE e date := (current_date - interval '2 months')::date; x jsonb; v jsonb; k kr%ROWTYPE;
BEGIN
  PERFORM pg_temp.kredit('r1', 90000, 3.6, 800, e); SELECT * INTO k FROM kr WHERE name = 'r1';
  SET LOCAL ROLE finance_rw;
  x := finance.fn_book_loan_payment(jsonb_build_object('loan_id', k.loan, 'loan_account_id', k.acc, 'debit_account_id', k.giro, 'payment_amount', 5000, 'payment_date', e + 5));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', k.rp, 'due_date', e, 'amount', 100));
  v := finance.fn_void_transaction(jsonb_build_object('transaction_id', x->'loan_payment_tx_id'));
  RESET ROLE;
  PERFORM pg_temp.wahr('R1 finance_rw', (v->>'ok')::boolean AND pg_temp.rest('r1') = 90000 AND pg_temp.zeile(v, 'loan_rate_short') IS NOT NULL, v::text);
  SET LOCAL ROLE finance_ro;
  v := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id', k.loan, 'payment_amount', 5000, 'payment_date', e + 5));
  RESET ROLE;
  PERFORM pg_temp.wahr('R1 finance_ro', (v->>'ok')::boolean AND (v->>'interest_portion')::numeric = 170, v::text);
  RAISE NOTICE 'PASS reallocate [Rollen]';
END $$;

ROLLBACK;
