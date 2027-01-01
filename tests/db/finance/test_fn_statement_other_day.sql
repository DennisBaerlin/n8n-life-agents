-- tests/db/finance/test_fn_statement_other_day.sql
-- Stufe D (finance.fn_statement_other_day): gleicher Betrag, gleicher Kalendermonat, anderer Tag. Werte erfunden, Sollwerte von Hand.
--   Erster Teil: Zuordnung mit festen Tagen 2027. Zweiter Teil: derselbe Weg ueber Vorschau und Buchung, im juengsten Jahr, dessen Mai vorbei ist.
BEGIN;
CREATE FUNCTION pg_temp.tx(p_d text, p_text text, p_amt numeric DEFAULT -39.90, p_iban text DEFAULT NULL, p_mandate text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object('date', p_d, 'amount', p_amt, 'counterparty', p_text, 'counterparty_iban', p_iban,
    'creditor_id', CASE WHEN p_mandate IS NOT NULL THEN 'DE98ZZZ09999999999' END, 'mandate_ref', p_mandate)) $$;
CREATE FUNCTION pg_temp.acct() RETURNS int LANGUAGE sql AS $$
  SELECT (finance.fn_create_account(jsonb_build_object('name', '__sod_' || gen_random_uuid() || '__', 'account_type', 'cash', 'currency', 'EUR'))->>'account_id')::int $$;
CREATE FUNCTION pg_temp.rp(p_acct int, p_name text, p_first date, p_amt numeric DEFAULT -39.90, p_every int DEFAULT 1, p_unit text DEFAULT 'month') RETURNS int LANGUAGE sql AS $$
  SELECT finance.fn_add_recurring_payment(p_acct, p_amt, p_name, p_every::smallint, p_unit::finance.schedule_unit,
           CASE WHEN p_unit <> 'week' THEN extract(day FROM p_first)::smallint END, p_first, p_first, NULL, NULL, NULL) $$;
CREATE FUNCTION pg_temp.key(p_rp int, p_type text, p_val text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (p_rp, p_type::finance.rp_key_type, p_val, 'user') $$;
CREATE FUNCTION pg_temp.booked(p_rp int, p_due date) RETURNS void LANGUAGE sql AS $$
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date)
  SELECT account_id, amount, p_due, 'other', id, p_due FROM finance.recurring_payments WHERE id = p_rp $$;
-- Treffer als "Termin:Stufe", nach Termin
CREATE FUNCTION pg_temp.hits(p_m jsonb, p_rp int) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg((x->>'due_date') || ':' || (x->>'stage'), ' ' ORDER BY x->>'due_date')
  FROM jsonb_array_elements(p_m->'matched') x WHERE (x->>'recurring_payment_id')::int = p_rp $$;

DO $$
DECLARE
  jan CONSTANT date := '2027-01-31'; feb CONSTANT date := '2027-02-28'; mar CONSTANT date := '2027-03-31';
  a int; g int; h int; m jsonb; l jsonb;
BEGIN
  -- (D1) geplant 13., abgebucht 1.2. und 1.3., ein Auszug
  a := pg_temp.acct();
  g := pg_temp.rp(a, 'Beitrag Turnverein', '2027-01-13');
  PERFORM pg_temp.booked(g, '2027-01-13');
  l := jsonb_build_array(pg_temp.tx('2027-02-01', 'Turnverein Muster eV', p_iban => 'DE78000000000000000020', p_mandate => 'TV-1'), pg_temp.tx('2027-03-01', 'Turnverein Muster eV'));
  m := finance.fn_statement_match(a, jan, mar, l);
  IF pg_temp.hits(m, g) IS DISTINCT FROM '2027-02-13:D 2027-03-13:D' OR (m->>'unmatched_out')::numeric <> 0 THEN RAISE EXCEPTION 'FAIL [D1 ein Auszug]: %', m; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(m->'matched') x WHERE x->>'learn_iban' IS NOT NULL OR x->>'learn_mandate' IS NOT NULL
               OR (x->>'amount')::numeric <> -39.90 OR (x->>'expected')::numeric <> -39.90) THEN RAISE EXCEPTION 'FAIL [D1b lernt nichts]: %', m; END IF;
  -- (D2) Termin nach dem Auszugsende: der vorige ist gebucht oder hat im selben Lauf einen Treffer
  m := finance.fn_statement_match(a, jan, '2027-02-05', jsonb_build_array(l->0));
  IF pg_temp.hits(m, g) IS DISTINCT FROM '2027-02-13:D' THEN RAISE EXCEPTION 'FAIL [D2 Auszug bis 5.2.]: %', m; END IF;
  m := finance.fn_statement_match(a, jan, '2027-03-05', l);
  IF pg_temp.hits(m, g) IS DISTINCT FROM '2027-02-13:D 2027-03-13:D' THEN RAISE EXCEPTION 'FAIL [D2b voriger im selben Lauf]: %', m; END IF;
  -- (D3) beide Zeilen im selben Monat: der 13. gilt, die andere bleibt offen
  m := finance.fn_statement_match(a, jan, feb, jsonb_build_array(l->0, pg_temp.tx('2027-02-13', 'Turnverein Muster eV')));
  IF pg_temp.hits(m, g) IS DISTINCT FROM '2027-02-13:B' OR (m->>'unmatched_out')::numeric <> -39.90 THEN RAISE EXCEPTION 'FAIL [D3 der 13. gilt]: %', m; END IF;
  -- (D4) zwei offene Zeilen desselben Absenders: nicht raten, auch wenn nur eine den Betrag hat
  m := finance.fn_statement_match(a, jan, feb, jsonb_build_array(l->0, pg_temp.tx('2027-02-28', 'Turnverein Fest', -12)));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [D4 zwei Zeilen]: %', m; END IF;
  -- (D5) ein Cent daneben, anderer Monat, fremder Name mit demselben Allerweltswort, Eingang
  FOR m IN SELECT finance.fn_statement_match(a, '2027-01-25', feb, jsonb_build_array(z)) FROM (VALUES
      (pg_temp.tx('2027-02-01', 'Turnverein', -39.91)), (pg_temp.tx('2027-01-31', 'Turnverein')), (pg_temp.tx('2027-02-01', 'Beitrag Bücherclub')),
      (pg_temp.tx('2027-02-01', 'Turnverein', 39.90))) v(z) LOOP
    IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [D5 kein Treffer erwartet]: %', m; END IF;
  END LOOP;
  -- (D6) die IBAN allein reicht nicht: ein Zahlungsdienst zieht auch fremde Einkaeufe ein
  PERFORM pg_temp.key(g, 'counterparty_iban', 'DE02000000000000000030');
  m := finance.fn_statement_match(a, jan, feb, jsonb_build_array(pg_temp.tx('2027-02-01', 'Zahlungsdienst', p_iban => 'DE02000000000000000030')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [D6 nur IBAN]: %', m; END IF;
  -- (D7) die Zahlung kennt einen anderen Absender
  m := finance.fn_statement_match(a, jan, feb, jsonb_build_array(l->0));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [D7 andere IBAN]: %', m; END IF;
  -- (D8) ohne vorigen Termin darf der erste nach dem Auszugsende liegen
  a := pg_temp.acct();
  g := pg_temp.rp(a, 'Beitrag Turnverein', '2027-02-13');
  m := finance.fn_statement_match(a, jan, '2027-02-05', jsonb_build_array(pg_temp.tx('2027-02-01', 'Turnverein')));
  IF pg_temp.hits(m, g) IS DISTINCT FROM '2027-02-13:D' THEN RAISE EXCEPTION 'FAIL [D8 erster Termin]: %', m; END IF;
  RAISE NOTICE 'PASS [D1-D8 anderer Tag im selben Monat]';
END $$;

DO $$
DECLARE
  jan CONSTANT date := '2027-01-31'; feb CONSTANT date := '2027-02-28';
  a int; b int; lina int; ben int; g int; m jsonb; l jsonb;
BEGIN
  -- (D9) 13.1. ausgefallen, am 1.2. nachgeholt: kein Treffer, ob der Termin noch offen oder uebersprungen ist; der 13.2. trifft seine echte Zeile
  a := pg_temp.acct();
  g := pg_temp.rp(a, 'Beitrag Turnverein', '2027-01-13');
  l := jsonb_build_array(pg_temp.tx('2027-02-01', 'Turnverein'));
  m := finance.fn_statement_match(a, '2027-01-20', '2027-02-05', l);
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [D9 voriger offen]: %', m; END IF;
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (g, '2027-01-13');
  m := finance.fn_statement_match(a, jan, '2027-02-05', l);
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [D9b voriger uebersprungen]: %', m; END IF;
  m := finance.fn_statement_match(a, '2027-02-05', feb, jsonb_build_array(pg_temp.tx('2027-02-13', 'Turnverein')));
  IF pg_temp.hits(m, g) IS DISTINCT FROM '2027-02-13:B' THEN RAISE EXCEPTION 'FAIL [D9c Folgeauszug]: %', m; END IF;

  -- (D10) Lina 13., Ben 20., gleicher Betrag: Bens Mandat entscheidet
  a := pg_temp.acct();
  lina := pg_temp.rp(a, 'Turnverein Lina', '2027-01-13');
  ben  := pg_temp.rp(a, 'Turnverein Ben', '2027-01-20');
  PERFORM pg_temp.booked(lina, '2027-01-13'), pg_temp.booked(ben, '2027-01-20'), pg_temp.key(ben, 'sepa_mandate', 'DE98ZZZ09999999999|BEN-1');
  m := finance.fn_statement_match(a, jan, feb, jsonb_build_array(pg_temp.tx('2027-02-01', 'Turnverein Muster eV', p_mandate => 'BEN-1')));
  IF pg_temp.hits(m, ben) IS DISTINCT FROM '2027-02-20:D' OR pg_temp.hits(m, lina) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [D10 Mandat]: %', m; END IF;
  m := finance.fn_statement_match(a, jan, feb, jsonb_build_array(pg_temp.tx('2027-02-01', 'Turnverein Muster eV', p_mandate => 'BEN-1'), pg_temp.tx('2027-02-13', 'Turnverein Muster eV')));
  IF pg_temp.hits(m, ben) IS DISTINCT FROM '2027-02-20:D' OR pg_temp.hits(m, lina) IS DISTINCT FROM '2027-02-13:B' THEN RAISE EXCEPTION 'FAIL [D10b beide]: %', m; END IF;
  -- (D11) ohne Mandat passt die Zeile auf beide: offen, auch wenn Lina schon ihre Zeile hat; der Weg ist die Korrektur
  l := jsonb_build_array(pg_temp.tx('2027-02-01', 'Turnverein Beitrag Ben'));
  m := finance.fn_statement_match(a, jan, feb, l);
  IF jsonb_array_length(m->'matched') <> 0 OR (m->>'unmatched_out')::numeric <> -39.90 THEN RAISE EXCEPTION 'FAIL [D11 ohne Mandat]: %', m; END IF;
  m := finance.fn_statement_match(a, jan, feb, l || pg_temp.tx('2027-02-13', 'Turnverein Beitrag Lina'));
  IF pg_temp.hits(m, lina) IS DISTINCT FROM '2027-02-13:B' OR pg_temp.hits(m, ben) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [D11b Lina hat ihre]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, jan, feb, l, '{"payment_corrections":"Turnverein Ben | 2027-02-01 = 39,90"}');
  IF pg_temp.hits(m, ben) IS DISTINCT FROM '2027-02-20:S' OR pg_temp.hits(m, lina) IS NOT NULL OR (m->>'unmatched_out')::numeric <> 0 THEN RAISE EXCEPTION 'FAIL [D11c Korrektur]: %', m; END IF;
  -- eine erkannte Zahlung laesst sich loesen; ueber die Monatsgrenze geht auch die Korrektur nicht
  m := finance.fn_statement_match_corrected(a, jan, feb, jsonb_build_array(pg_temp.tx('2027-02-01', 'Turnverein', p_mandate => 'BEN-1')), '{"payment_corrections":"Turnverein Ben = 0"}');
  IF m ? 'code' OR jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [D11d loesen]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, '2027-01-25', feb, jsonb_build_array(pg_temp.tx('2027-01-31', 'Turnverein Ben')), '{"payment_corrections":"Turnverein Ben | 2027-01-31 = 39,90"}');
  IF m->>'code' IS DISTINCT FROM 'correction_not_possible' THEN RAISE EXCEPTION 'FAIL [D11e anderer Monat]: %', m; END IF;

  -- (D12) Rhythmus: Jahr und Quartal ja; Wochen, feste Monatstage, Uebertrag und Einnahme nein
  a := pg_temp.acct(); b := pg_temp.acct();
  g := pg_temp.rp(a, 'Jahresbeitrag Kegelclub', '2027-02-13', p_unit => 'year');
  m := finance.fn_statement_match(a, jan, feb, jsonb_build_array(pg_temp.tx('2027-02-01', 'Kegelclub')));
  IF pg_temp.hits(m, g) IS DISTINCT FROM '2027-02-13:D' THEN RAISE EXCEPTION 'FAIL [D12 Jahr]: %', m; END IF;
  g := pg_temp.rp(a, 'Zeitung Beispiel', '2027-02-25', p_every => 3);
  m := finance.fn_statement_match(a, jan, feb, jsonb_build_array(pg_temp.tx('2027-02-01', 'Zeitung Beispiel')));
  IF pg_temp.hits(m, g) IS DISTINCT FROM '2027-02-25:D' THEN RAISE EXCEPTION 'FAIL [D12b Quartal]: %', m; END IF;
  PERFORM pg_temp.rp(a, 'Wochenmarkt', '2027-02-15', p_every => 4, p_unit => 'week');
  g := pg_temp.rp(a, 'Hausgeld', '2027-02-20');
  UPDATE finance.recurring_payments SET schedule_days_of_month = '{20,28}', schedule_day_of_month = NULL WHERE id = g;
  g := pg_temp.rp(a, 'Sparrate', '2027-02-20');
  UPDATE finance.recurring_payments SET target_account_id = b WHERE id = g;
  PERFORM pg_temp.rp(a, 'Musterwerk', '2027-02-25', 2400);
  FOR m IN SELECT finance.fn_statement_match(a, jan, feb, jsonb_build_array(z)) FROM (VALUES (pg_temp.tx('2027-02-01', 'Wochenmarkt')),
      (pg_temp.tx('2027-02-01', 'Hausgeld')), (pg_temp.tx('2027-02-01', 'Sparrate')), (pg_temp.tx('2027-02-01', 'Musterwerk', 2400))) v(z) LOOP
    IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [D12c kein Treffer erwartet]: %', m; END IF;
  END LOOP;
  m := finance.fn_statement_match_corrected(a, jan, feb, jsonb_build_array(pg_temp.tx('2027-02-01', 'Musterwerk', 2400)), '{"payment_corrections":"Musterwerk | 2027-02-01 = 2400"}');
  IF m->>'code' IS DISTINCT FROM 'correction_not_possible' THEN RAISE EXCEPTION 'FAIL [D12d Einnahme bleibt bei 10 Tagen]: %', m; END IF;
  RAISE NOTICE 'PASS [D9-D12 Nachholung, zwei gleiche, Rhythmus]';
END $$;

-- (D13) erledigte Termine desselben Monats zaehlen mit: Lina am 3., Ben am 28., gleicher Betrag, die Zeile vom 20.2. nennt nur den Verein
DO $$
DECLARE
  cut CONSTANT date := '2027-02-15'; fin CONSTANT date := '2027-02-25';
  a int; lina int; ben int; m jsonb; l jsonb := jsonb_build_array(pg_temp.tx('2027-02-20', 'Turnverein Muster eV'));
BEGIN
  a := pg_temp.acct();
  lina := pg_temp.rp(a, 'Turnverein Lina', '2027-01-03');
  ben  := pg_temp.rp(a, 'Turnverein Ben', '2027-01-28');
  PERFORM pg_temp.booked(lina, '2027-01-03'), pg_temp.booked(ben, '2027-01-28');
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (lina, '2027-02-03');
  m := finance.fn_statement_match(a, cut, fin, l);
  IF jsonb_array_length(m->'matched') <> 0 OR (m->>'unmatched_out')::numeric <> -39.90 THEN RAISE EXCEPTION 'FAIL [D13 uebersprungen]: %', m; END IF;
  DELETE FROM finance.recurring_payment_skips WHERE recurring_payment_id = lina;
  PERFORM pg_temp.booked(lina, '2027-02-03');
  m := finance.fn_statement_match(a, cut, fin, l);
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [D13b gebucht]: %', m; END IF;
  -- traegt die Zeile Bens Mandat, ist sie eindeutig; ein erledigter Termin im Vormonat zaehlt nicht
  PERFORM pg_temp.key(ben, 'sepa_mandate', 'DE98ZZZ09999999999|BEN-2');
  m := finance.fn_statement_match(a, cut, fin, jsonb_build_array(pg_temp.tx('2027-02-17', 'Turnverein Muster eV', p_mandate => 'BEN-2')));
  IF pg_temp.hits(m, ben) IS DISTINCT FROM '2027-02-28:D' OR pg_temp.hits(m, lina) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [D13c Bens Mandat]: %', m; END IF;
  DELETE FROM finance.transactions WHERE recurring_payment_id = lina AND recurring_due_date = '2027-02-03';
  UPDATE finance.recurring_payments SET valid_to = '2027-02-01' WHERE id = lina;
  m := finance.fn_statement_match(a, cut, fin, l);
  IF pg_temp.hits(m, ben) IS DISTINCT FROM '2027-02-28:D' THEN RAISE EXCEPTION 'FAIL [D13d nur der Vormonat erledigt]: %', m; END IF;
  RAISE NOTICE 'PASS [D13 erledigte Termine zaehlen mit]';
END $$;

-- (D14) Hinweis auf der Karte: nennt den wirklichen und den geplanten Tag; Wortlaut und Laenge prueft provisioning/kern/test/finance_cards.test.ts
DO $$
DECLARE
  jan CONSTANT date := '2027-01-31'; feb CONSTANT date := '2027-02-28'; mar CONSTANT date := '2027-03-31';
  a int; g int; m jsonb; l jsonb;
BEGIN
  a := pg_temp.acct();
  g := pg_temp.rp(a, 'Turnverein Musterstadt', '2027-02-13');
  m := finance.fn_statement_match(a, jan, feb, jsonb_build_array(pg_temp.tx('2027-02-01', 'Turnverein Musterstadt')));
  l := finance.fn_statement_match_notes(m->'matched', 'EUR');
  IF jsonb_array_length(l) IS DISTINCT FROM 1 OR l->0->'params'->'paid'->>'value' IS DISTINCT FROM '2027-02-01' OR l->0->'params'->'due'->>'value' IS DISTINCT FROM '2027-02-13' THEN
    RAISE EXCEPTION 'FAIL [D14 beide Tage]: %', l; END IF;
  UPDATE finance.recurring_payments SET valid_to = '2027-03-01' WHERE id = g;
  -- (D14c) spaet nachgereichte Zeile einer Umsatz-Datei: es zaehlt der Buchungstag der Bank, nicht der verschobene Tag
  m := finance.fn_statement_match(a, '2027-03-10', mar, jsonb_build_array(pg_temp.tx('2027-03-11', 'Turnverein Musterstadt') || '{"booking_date": "2027-02-02"}'));
  IF pg_temp.hits(m, g) IS DISTINCT FROM '2027-02-13:D' OR finance.fn_statement_match_notes(m->'matched', 'EUR')->0->'params'->'paid'->>'value' IS DISTINCT FROM '2027-02-02' THEN
    RAISE EXCEPTION 'FAIL [D14c Buchungstag der Bank]: %', m; END IF;
  RAISE NOTICE 'PASS [D14 Hinweis nennt beide Tage]';
END $$;

-- Vorschau und Buchung. p_end/p_lines: Tage im Jahr y; der Auszug beginnt am Tag nach p_cut.
CREATE FUNCTION pg_temp.y() RETURNS int LANGUAGE sql AS $$ SELECT extract(year FROM CURRENT_DATE - 152)::int $$;
CREATE FUNCTION pg_temp.day(p_m int, p_d int) RETURNS date LANGUAGE sql AS $$ SELECT make_date(pg_temp.y(), p_m, p_d) $$;
CREATE FUNCTION pg_temp.run(p_acct int, p_from date, p_end date, p_open numeric, p_lines jsonb, p_fix text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_stmt jsonb; v_prep jsonb; v_app jsonb;
BEGIN
  v_stmt := jsonb_strip_nulls(jsonb_build_object('account_name', (SELECT name FROM finance.accounts WHERE id = p_acct), 'currency', 'EUR', 'period_start', p_from, 'period_end', p_end,
    'opening_balance', p_open, 'closing_balance', p_open + COALESCE((SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_lines) x), 0), 'lines', p_lines, 'payment_corrections', p_fix));
  v_prep := finance.fn_statement_prepare(v_stmt);
  v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
  IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Auszug nicht buchbar]: % / %', v_app, v_prep; END IF;
  RETURN v_prep;
END $$;
CREATE FUNCTION pg_temp.setup(p_first date) RETURNS int LANGUAGE sql AS $$
  SELECT (finance.fn_create_account(jsonb_build_object('name', '__sod_' || gen_random_uuid() || '__', 'account_type', 'cash', 'currency', 'EUR',
           'opening_balance', 500, 'opening_balance_date', p_first::text))->>'account_id')::int $$;
-- gebucht als "Termin am Buchungstag", dazu uebersprungene Termine
CREATE FUNCTION pg_temp.state(p_rp int) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' | ', (SELECT string_agg(to_char(recurring_due_date, 'DD.MM.') || '=' || to_char(transaction_date, 'DD.MM.') || amount, ' ' ORDER BY recurring_due_date)
                           FROM finance.transactions WHERE recurring_payment_id = p_rp),
                          (SELECT 'fehlt ' || string_agg(to_char(due_date, 'DD.MM.'), ' ' ORDER BY due_date) FROM finance.recurring_payment_skips WHERE recurring_payment_id = p_rp)) $$;
DO $$
DECLARE a int; g int; h int; p jsonb;
BEGIN
  -- (P1) zwei Auszuege: beide Termine erledigt, kein Alltag, nichts fehlt, die Karte nennt den Termin
  a := pg_temp.setup(pg_temp.day(1, 31));
  g := pg_temp.rp(a, 'Beitrag Turnverein', pg_temp.day(2, 13));
  p := pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(3, 1) - 1, 500, jsonb_build_array(pg_temp.tx(pg_temp.day(2, 1)::text, 'Turnverein')));
  IF (p->>'unmatched_out')::numeric <> 0 OR p->'missing' <> '[]'::jsonb OR p->'learn' <> '[]'::jsonb OR p->'plan_adjustments' <> '[]'::jsonb
     OR (SELECT l->'params'->'due'->>'value' FROM jsonb_array_elements(p->'card_lines') l WHERE l->>'value' = 'finance.note.statement_other_day') IS DISTINCT FROM pg_temp.day(2, 13)::text
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(p->'card_lines') l WHERE l->>'value' = 'finance.note.statement_named') THEN RAISE EXCEPTION 'FAIL [P1 Karte]: %', p; END IF;
  p := pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 460.10, jsonb_build_array(pg_temp.tx(pg_temp.day(3, 1)::text, 'Turnverein')));
  IF (p->>'unmatched_out')::numeric <> 0 OR p->'missing' <> '[]'::jsonb OR pg_temp.state(g) IS DISTINCT FROM '13.02.=01.02.-39.90 13.03.=01.03.-39.90'
     OR finance.fn_get_balance(a) <> 420.20 THEN RAISE EXCEPTION 'FAIL [P1b zwei Auszuege]: % / %', pg_temp.state(g), p; END IF;
  -- (P2) ein Auszug ueber beide Monate
  a := pg_temp.setup(pg_temp.day(1, 31));
  g := pg_temp.rp(a, 'Beitrag Turnverein', pg_temp.day(2, 13));
  p := pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(3, 31), 500, jsonb_build_array(pg_temp.tx(pg_temp.day(2, 1)::text, 'Turnverein'), pg_temp.tx(pg_temp.day(3, 1)::text, 'Turnverein')));
  IF (p->>'unmatched_out')::numeric <> 0 OR p->'missing' <> '[]'::jsonb OR pg_temp.state(g) IS DISTINCT FROM '13.02.=01.02.-39.90 13.03.=01.03.-39.90' THEN
    RAISE EXCEPTION 'FAIL [P2 ein Auszug]: % / %', pg_temp.state(g), p; END IF;
  -- (P3) Auszug bis 5.2.: 13.2. erledigt, im Folgeauszug fehlt nichts
  a := pg_temp.setup(pg_temp.day(1, 31));
  g := pg_temp.rp(a, 'Beitrag Turnverein', pg_temp.day(2, 13));
  p := pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(2, 5), 500, jsonb_build_array(pg_temp.tx(pg_temp.day(2, 1)::text, 'Turnverein')));
  p := pg_temp.run(a, pg_temp.day(2, 6), pg_temp.day(3, 1) - 1, 460.10, '[]'::jsonb);
  IF p->'missing' <> '[]'::jsonb OR pg_temp.state(g) IS DISTINCT FROM '13.02.=01.02.-39.90' THEN RAISE EXCEPTION 'FAIL [P3 Folgeauszug]: % / %', pg_temp.state(g), p; END IF;
  -- (P4) 13.1. ausgefallen, am 1.2. nachgeholt: die Nachholung ist Alltag, der 13.2. trifft seine echte Zeile
  a := pg_temp.setup(pg_temp.day(1, 1) - 1);
  g := pg_temp.rp(a, 'Beitrag Turnverein', pg_temp.day(1, 13));
  p := pg_temp.run(a, pg_temp.day(1, 1), pg_temp.day(1, 31), 500, '[]'::jsonb);
  p := pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(2, 5), 500, jsonb_build_array(pg_temp.tx(pg_temp.day(2, 1)::text, 'Turnverein')));
  IF (p->>'unmatched_out')::numeric <> -39.90 THEN RAISE EXCEPTION 'FAIL [P4 Nachholung]: %', p; END IF;
  p := pg_temp.run(a, pg_temp.day(2, 6), pg_temp.day(3, 1) - 1, 460.10, jsonb_build_array(pg_temp.tx(pg_temp.day(2, 13)::text, 'Turnverein')));
  IF pg_temp.state(g) IS DISTINCT FROM '13.02.=13.02.-39.90 | fehlt 13.01.' THEN RAISE EXCEPTION 'FAIL [P4b echte Zeile]: %', pg_temp.state(g); END IF;
  -- (P5) 1.2. und 13.2. in einem Auszug: der 13. gilt, 39,90 sind Alltag
  a := pg_temp.setup(pg_temp.day(1, 31));
  g := pg_temp.rp(a, 'Beitrag Turnverein', pg_temp.day(2, 13));
  p := pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(3, 1) - 1, 500, jsonb_build_array(pg_temp.tx(pg_temp.day(2, 1)::text, 'Turnverein'), pg_temp.tx(pg_temp.day(2, 13)::text, 'Turnverein')));
  IF (p->>'unmatched_out')::numeric <> -39.90 OR pg_temp.state(g) IS DISTINCT FROM '13.02.=13.02.-39.90' THEN RAISE EXCEPTION 'FAIL [P5 der 13. gilt]: % / %', pg_temp.state(g), p; END IF;
  -- (P6) Lina und Ben ohne Mandat: die Korrektur auf der Karte hakt Bens Termin ab, Linas fehlt
  a := pg_temp.setup(pg_temp.day(1, 31));
  g := pg_temp.rp(a, 'Turnverein Lina', pg_temp.day(2, 13));
  h := pg_temp.rp(a, 'Turnverein Ben', pg_temp.day(2, 20));
  p := pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(3, 5), 500, jsonb_build_array(pg_temp.tx(pg_temp.day(2, 1)::text, 'Turnverein Ben')), 'Turnverein Ben | ' || pg_temp.day(2, 1) || ' = 39,90');
  IF (p->>'unmatched_out')::numeric <> 0 OR pg_temp.state(h) IS DISTINCT FROM '20.02.=01.02.-39.90' OR pg_temp.state(g) IS DISTINCT FROM 'fehlt 13.02.' THEN
    RAISE EXCEPTION 'FAIL [P6 Korrektur]: % / % / %', pg_temp.state(g), pg_temp.state(h), p; END IF;
  -- (P7) Lina am 3., Ben am 28.: der 3.2. fehlt im ersten Auszug und wird uebersprungen, die Zeile vom 20.2. hakt darum nicht Bens 28.2. ab
  a := pg_temp.setup(pg_temp.day(1, 31));
  g := pg_temp.rp(a, 'Turnverein Lina', pg_temp.day(2, 3));
  h := pg_temp.rp(a, 'Turnverein Ben', pg_temp.day(2, 28));
  p := pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(2, 15), 500, '[]'::jsonb);
  p := pg_temp.run(a, pg_temp.day(2, 16), pg_temp.day(2, 25), 500, jsonb_build_array(pg_temp.tx(pg_temp.day(2, 20)::text, 'Turnverein')));
  IF (p->>'unmatched_out')::numeric <> -39.90 OR pg_temp.state(g) IS DISTINCT FROM 'fehlt 03.02.' OR pg_temp.state(h) <> '' THEN
    RAISE EXCEPTION 'FAIL [P7 uebersprungener Termin]: % / % / %', pg_temp.state(g), pg_temp.state(h), p; END IF;
  RAISE NOTICE 'PASS [P1-P7 Vorschau und Buchung]';
  -- (P8) Umsatz-Datei reicht die Zeile vom 1.2. nach, der Auszug bis 5.2. ist schon gebucht: Zeile und Hinweis der Karte nennen beide den 1.2.
  a := pg_temp.setup(pg_temp.day(1, 31));
  g := pg_temp.rp(a, 'Beitrag Turnverein', pg_temp.day(2, 13));
  p := pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(2, 5), 500, jsonb_build_array(pg_temp.tx(pg_temp.day(2, 3)::text, 'Kiosk', -10)));
  UPDATE finance.bank_statements SET balance_source = 'owner' WHERE account_id = a;   -- der vorige Abgleich kam auch aus einer Datei
  p := finance.fn_statement_prepare(jsonb_build_object('source', 'file', 'account_name', (SELECT name FROM finance.accounts WHERE id = a), 'closing_balance', '450,10',
    'table', jsonb_build_object('rows', jsonb_build_array(
      '["Booking Date","Value Date","Partner Name","Partner Iban","Type","Payment Reference","Account Name","Amount (EUR)","Original Amount","Original Currency","Exchange Rate"]'::jsonb,
      jsonb_build_array(pg_temp.day(2, 1)::text, pg_temp.day(2, 1)::text, 'Turnverein', '', 'Direct Debit', '', 'Hauptkonto', '-39.90', '', '', '')))));
  IF (SELECT string_agg(COALESCE(l->'value'->'params'->'date'->>'value', l->'params'->'date'->>'value', l->'params'->'paid'->>'value'), ' ')
      FROM jsonb_array_elements(p->'card_lines') l WHERE l::text LIKE '%statement_matched_row%' OR l->>'value' = 'finance.note.statement_other_day')
     IS DISTINCT FROM pg_temp.day(2, 1) || ' ' || pg_temp.day(2, 1) THEN RAISE EXCEPTION 'FAIL [P8 nachgereichte Zeile]: %', jsonb_pretty(p->'card_lines'); END IF;
  RAISE NOTICE 'PASS [P8 nachgereichte Zeile]';
END $$;
ROLLBACK;
