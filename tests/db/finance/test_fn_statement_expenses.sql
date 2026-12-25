-- tests/db/finance/test_fn_statement_expenses.sql
-- fn_statement_expenses: Einzelausgaben eines Auszugs ab finance.everyday_list_eur mit Vorschlag Alltag/Sonderausgabe
-- (finance.everyday_oneoff_eur) und ihre Kartenzeilen. Grenzen inklusive, Fremdwaehrung, ohne Kurs, hoechstens 8 Zeilen.
BEGIN;
DO $$
DECLARE
  d DATE := CURRENT_DATE - 10;
  r JSONB; c JSONB;
BEGIN
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2), ('CHF', 2) ON CONFLICT (code) DO NOTHING;
  UPDATE core.config SET value = default_value WHERE category = 'finance' AND key IN ('everyday_oneoff_eur', 'everyday_list_eur');
  INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of) VALUES ('EUR', 'USD', 1.25, d);
  DELETE FROM finance.fx_rates WHERE quote_currency = 'CHF';

  -- [1] Grenzen: 99.99 fehlt, 100 Alltag, 249.99 Alltag, 250 Sonderausgabe; Eingang nie; ohne Gegenpart der Zweck
  r := finance.fn_statement_expenses(jsonb_build_array(
         jsonb_build_object('date', d,     'amount', -99.99, 'counterparty', 'Laden'),
         jsonb_build_object('date', d,     'amount', -100,   'counterparty', '  Apotheke  '),
         jsonb_build_object('date', d + 1, 'amount', -249.99, 'counterparty', '', 'purpose', 'Kartenzahlung Moebel'),
         jsonb_build_object('date', d + 2, 'amount', -250,   'counterparty', 'Werkstatt'),
         jsonb_build_object('date', d + 3, 'amount', 500,    'counterparty', 'Kleinanzeigen'),
         jsonb_build_object('date', d + 4, 'amount', -120)), 'EUR', d + 5);
  IF (r->>'threshold')::numeric IS DISTINCT FROM 100 THEN RAISE EXCEPTION 'FAIL [1a Grenze]: %', r; END IF;
  IF r->'expenses' IS DISTINCT FROM jsonb_build_array(
         jsonb_build_object('date', d + 2, 'payee', 'Werkstatt', 'amount', -250.00, 'oneoff', true),
         jsonb_build_object('date', d + 1, 'payee', 'Kartenzahlung Moebel', 'amount', -249.99, 'oneoff', false),
         jsonb_build_object('date', d + 4, 'payee', NULL, 'amount', -120.00, 'oneoff', false),
         jsonb_build_object('date', d,     'payee', 'Apotheke', 'amount', -100.00, 'oneoff', false)) THEN
    RAISE EXCEPTION 'FAIL [1b Liste, groesste zuerst]: %', r->'expenses'; END IF;
  c := r->'card_lines';
  IF c->0->>'kind' <> 'heading' OR (c->0->'label_params'->'amount'->>'value')::numeric <> 100
     OR c->1->>'label' <> 'finance.label.expense_oneoff' OR c->2->>'label' <> 'finance.label.expense_everyday'
     OR (c->1->'params'->'amount'->>'value')::numeric <> -250 OR c->3->'params'->'name'->>'value' <> 'finance.label.expense_unnamed'
     OR c->5->>'kind' <> 'note' OR (c->5->'params'->'amount'->>'value')::numeric <> 250 OR jsonb_array_length(c) <> 6 THEN
    RAISE EXCEPTION 'FAIL [1c Kartenzeilen]: %', c; END IF;

  -- [2] nichts ab der Grenze: keine Zeilen auf der Karte, die Grenze bleibt als Stempel
  r := finance.fn_statement_expenses(jsonb_build_array(jsonb_build_object('date', d, 'amount', -20, 'counterparty', 'Kiosk')), 'EUR', d);
  IF r->'expenses' <> '[]'::jsonb OR r->'card_lines' <> '[]'::jsonb OR (r->>'threshold')::numeric <> 100 THEN
    RAISE EXCEPTION 'FAIL [2 leer]: %', r; END IF;

  -- [3] Karte hoechstens 8 Ausgaben + eine Zeile mit der Anzahl des Rests; gespeichert werden alle
  r := finance.fn_statement_expenses((SELECT jsonb_agg(jsonb_build_object('date', d, 'amount', -100 - g, 'counterparty', 'Laden ' || g))
                                      FROM generate_series(1, 11) g), 'EUR', d);
  IF jsonb_array_length(r->'expenses') <> 11 OR jsonb_array_length(r->'card_lines') <> 11
     OR r->'card_lines'->9->'value'->>'value' <> 'finance.tpl.expenses_more' OR (r->'card_lines'->9->'value'->'params'->>'count')::int <> 3 THEN
    RAISE EXCEPTION 'FAIL [3 hoechstens 8]: %', r->'card_lines'; END IF;

  -- [4] USD: 100 EUR = 125, 250 EUR = 312.50
  r := finance.fn_statement_expenses(jsonb_build_array(
         jsonb_build_object('date', d, 'amount', -124.99, 'counterparty', 'A'), jsonb_build_object('date', d, 'amount', -312.49, 'counterparty', 'B'),
         jsonb_build_object('date', d, 'amount', -312.50, 'counterparty', 'C')), 'USD', d);
  IF (r->>'threshold')::numeric <> 125 OR jsonb_array_length(r->'expenses') <> 2
     OR r->'expenses'->0->>'oneoff' <> 'true' OR r->'expenses'->1->>'oneoff' <> 'false' THEN
    RAISE EXCEPTION 'FAIL [4 USD]: %', r; END IF;

  -- [5] ohne Kurs bzw. ohne Waehrung (kein Geld-Konto): keine Grenze, keine Liste
  IF finance.fn_statement_expenses(jsonb_build_array(jsonb_build_object('date', d, 'amount', -900, 'counterparty', 'A')), 'CHF', d)
       <> '{"threshold": null, "expenses": [], "card_lines": []}'::jsonb
     OR finance.fn_statement_expenses(jsonb_build_array(jsonb_build_object('date', d, 'amount', -900, 'counterparty', 'A')), NULL, d)
       <> '{"threshold": null, "expenses": [], "card_lines": []}'::jsonb THEN
    RAISE EXCEPTION 'FAIL [5 ohne Kurs / kein Geld-Konto]'; END IF;

  -- [5b] nur eine unbekannte Lastschrift: ab der Sonder-Grenze steht der Hinweis da, darunter nichts
  r := finance.fn_statement_expenses(jsonb_build_array(jsonb_build_object('date', d, 'amount', -300, 'counterparty', 'A',
         'creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', 'M1')), 'EUR', d);
  IF jsonb_array_length(r->'card_lines') <> 1 OR r->'card_lines'->0->>'value' <> 'finance.note.expense_hint' THEN
    RAISE EXCEPTION 'FAIL [5b Lastschrift als Sonderausgabe ohne Hinweis]: %', r; END IF;
  r := finance.fn_statement_expenses(jsonb_build_array(jsonb_build_object('date', d, 'amount', -200, 'counterparty', 'A',
         'creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', 'M1')), 'EUR', d);
  IF r->'card_lines' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [5b darunter]: %', r; END IF;

  -- [6] Sonder-Grenze unter der Listen-Grenze: jede Sonderausgabe steht auch einzeln
  UPDATE core.config SET value = '50' WHERE category = 'finance' AND key = 'everyday_oneoff_eur';
  r := finance.fn_statement_expenses(jsonb_build_array(jsonb_build_object('date', d, 'amount', -60, 'counterparty', 'A')), 'EUR', d);
  IF (r->>'threshold')::numeric <> 50 OR r->'expenses'->0->>'oneoff' <> 'true' THEN RAISE EXCEPTION 'FAIL [6 Grenze 50]: %', r; END IF;

  -- [7] langer Verwendungszweck wird gekuerzt gespeichert
  r := finance.fn_statement_expenses(jsonb_build_array(jsonb_build_object('date', d, 'amount', -60, 'purpose', repeat('x', 300))), 'EUR', d);
  IF length(r->'expenses'->0->>'payee') <> 120 THEN RAISE EXCEPTION 'FAIL [7 Laenge]: %', length(r->'expenses'->0->>'payee'); END IF;
  RAISE NOTICE 'PASS fn_statement_expenses: Grenzen, Waehrung, Karte, Laenge';
END $$;
ROLLBACK;
