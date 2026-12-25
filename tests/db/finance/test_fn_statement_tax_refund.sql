-- tests/db/finance/test_fn_statement_tax_refund.sql
-- Kontoauszug: erwartete Steuererstattungen (finance.fn_statement_tax_refund, Schritt von fn_statement_match). Werte erfunden.
--   (R1) bis 60 Tage nach dem Termin, danach nicht; (R2) nur centgenau und nur mit Finanzamt/Steuer im Text, wenn sie spaet kommt;
--   (R3) zwei Erstattungen in einer Ueberweisung, auch spaet, auch mit kleiner zweiter (Stufe B naehme sonst die ganze Summe);
--   (R4) mehrere moegliche Paare bleiben offen; (R5) Einzeltreffer vor Paar; (R6) zwei gleiche Betraege;
--   (R7) eine schon gebuchte Erstattung wird nicht noch einmal vergeben; (R8) "Anpassen" findet eine spaete Erstattung.
--   (R9) die Karte nennt beide Teile; (R10) fremder Eingang mit gleichem oder aehnlichem Betrag nimmt sie nicht weg;
--   (R11) eine Gehaltserhoehung enthaelt keine Erstattung; (R12) ab 5 Tage vor dem Bescheiddatum; (R13) Wertpapier-Zeilen nie;
--   (R14) eine Zeile, zwei gleiche Erstattungen: der naehere Termin;
--   (R15) "Steuer" im Namen einer Kanzlei oder in "Steuerklasse" ist kein Finanzamt, auch nicht als Zahlungsname; Kuerzel nur centgenau;
--   (R16) Steuer an die Gemeinde oder den Zoll (Grund-, Kfz-, Hundesteuer) ist nicht gemeint; (R17) auch Name und Termin (Stufe F) nehmen sie nicht.
BEGIN;
CREATE FUNCTION pg_temp.tx(p_d date, p_amt numeric, p_text text DEFAULT 'Finanzamt Musterstadt', p_iban text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object('date', p_d, 'amount', p_amt, 'counterparty', p_text, 'counterparty_iban', p_iban, 'purpose', 'Gutschrift')) $$;
CREATE FUNCTION pg_temp.hit(p_m jsonb, p_rp int) RETURNS numeric LANGUAGE sql AS $$
  SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_m->'matched') x WHERE (x->>'recurring_payment_id')::int = p_rp $$;
-- verknuepfte erwartete Erstattung, wie fn_import_tax_assessment sie einplant
CREATE FUNCTION pg_temp.refund(p_acc int, p_year int, p_amt numeric, p_due date) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_rp int; v_t int;
BEGIN
  v_rp := finance.fn_add_recurring_payment(p_acc, p_amt, 'Steuererstattung ' || p_year, 1::smallint, 'year'::finance.schedule_unit, NULL::smallint,
            p_due, p_due, p_due + 1, 'active', NULL);
  INSERT INTO finance.tax_assessments (kind, tax_year, assessment_date, assessed_total, paid_total, refunded_total)
  VALUES ('income_tax', p_year, p_due - 4, 1000, 1000 + p_amt, 0) RETURNING id INTO v_t;
  INSERT INTO finance.tax_assessment_payments VALUES (v_t, v_rp);
  RETURN v_rp;
END $$;
DO $$
DECLARE
  c CONSTANT date := DATE '2026-10-31';
  e CONSTANT date := DATE '2026-11-30';
  a int; r1 int; r2 int; r3 int; m jsonb; s text;
BEGIN
  a := (finance.fn_create_account('{"name":"__str_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;

  -- (R1) Termin 16.09.: am 15.11. sind es 60 Tage, am 16.11. 61
  r1 := pg_temp.refund(a, 2025, 420.50, DATE '2026-09-16');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-15', 420.50)));
  IF pg_temp.hit(m, r1) IS DISTINCT FROM 420.50 OR (m->>'unmatched_in')::numeric <> 0 OR m->'matched'->0->>'learn_iban' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [R1a 60 Tage]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-16', 420.50)));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R1b 61 Tage]: %', m; END IF;

  -- (R2) spaet nur mit passendem Text und auf den Cent
  FOREACH s IN ARRAY ARRAY['Finanzkasse Musterland', 'Steuerverwaltung Musterland', 'FA Musterstadt', 'Landeshauptkasse', 'Erstatt. EINK.ST 2025'] LOOP
    m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 420.50, s)));
    IF pg_temp.hit(m, r1) IS DISTINCT FROM 420.50 THEN RAISE EXCEPTION 'FAIL [R2a %]: %', s, m; END IF;
  END LOOP;
  FOREACH s IN ARRAY ARRAY['Erika Beispiel', 'Musterfabrik GmbH', 'Einkauf Ruecksendung'] LOOP
    m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 420.50, s)));
    IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R2b %]: %', s, m; END IF;
  END LOOP;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 420.49)));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R2c Cent]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', -420.50)));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R2d Ausgang]: %', m; END IF;

  -- (R3) zwei in einer Ueberweisung: spaet; mit Gegen-IBAN; am Termin mit kleiner zweiter
  r2 := pg_temp.refund(a, 2024, 130.25, DATE '2026-10-02');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 550.75)));
  IF pg_temp.hit(m, r1) IS DISTINCT FROM 420.50 OR pg_temp.hit(m, r2) IS DISTINCT FROM 130.25 OR (m->>'unmatched_in')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [R3a spaet]: %', m; END IF;
  IF jsonb_array_length(finance.fn_statement_match_notes(m->'matched', 'EUR')) <> 1 THEN RAISE EXCEPTION 'FAIL [R9 Hinweis]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 550.75, p_iban => 'DE78000000000000000020')));
  IF pg_temp.hit(m, r1) IS DISTINCT FROM 420.50 OR pg_temp.hit(m, r2) IS DISTINCT FROM 130.25 THEN RAISE EXCEPTION 'FAIL [R3b IBAN]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 550.75, 'Erika Beispiel')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R3c fremder Absender]: %', m; END IF;
  UPDATE finance.recurring_payments SET amount = 12.25, first_payment_date = '2026-11-03', valid_from = '2026-11-03', valid_to = '2026-11-04' WHERE id = r2;
  UPDATE finance.recurring_payments SET first_payment_date = '2026-11-02', valid_from = '2026-11-02', valid_to = '2026-11-03' WHERE id = r1;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 432.75, 'Finanzamt Steuererstattung')));
  IF pg_temp.hit(m, r1) IS DISTINCT FROM 420.50 OR pg_temp.hit(m, r2) IS DISTINCT FROM 12.25 THEN RAISE EXCEPTION 'FAIL [R3d kleine zweite]: %', m; END IF;
  -- ohne passende Summe bleibt der ungefaehre Treffer der Stufe B, wie er war
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 425, 'Finanzamt Steuererstattung')));
  IF pg_temp.hit(m, r1) IS DISTINCT FROM 425 OR pg_temp.hit(m, r2) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [R3e ungefaehr]: %', m; END IF;

  -- (R4) 420,50 + 12,25 = 400,00 + 32,75: nicht raten
  r3 := pg_temp.refund(a, 2023, 400, DATE '2026-11-03');
  PERFORM pg_temp.refund(a, 2022, 32.75, DATE '2026-11-03');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-25', 432.75)));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R4 zwei Paare]: %', m; END IF;

  -- (R5) die Zeile passt allein (432,75) und als Paar: allein
  r3 := pg_temp.refund(a, 2021, 432.75, DATE '2026-11-03');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-25', 432.75)));
  IF pg_temp.hit(m, r3) IS DISTINCT FROM 432.75 OR jsonb_array_length(m->'matched') <> 1 THEN RAISE EXCEPTION 'FAIL [R5 allein vor Paar]: %', m; END IF;

  -- (R6) zwei gleiche Betraege, zwei Zeilen: jede Erstattung hoechstens einmal
  r2 := pg_temp.refund(a, 2020, 432.75, DATE '2026-11-04');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-25', 432.75), pg_temp.tx('2026-11-26', 432.75)));
  IF pg_temp.hit(m, r3) IS DISTINCT FROM 432.75 OR pg_temp.hit(m, r2) IS DISTINCT FROM 432.75 THEN RAISE EXCEPTION 'FAIL [R6 zwei gleiche]: %', m; END IF;

  -- (R7) gebucht = weg
  INSERT INTO finance.transactions (account_id, transaction_date, amount, category, description, recurring_payment_id, recurring_due_date)
  VALUES (a, '2026-10-20', 432.75, 'other', 'Steuererstattung', r3, '2026-11-03'), (a, '2026-10-20', 432.75, 'other', 'Steuererstattung', r2, '2026-11-04');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-26', 432.75)));
  IF pg_temp.hit(m, r3) IS NOT NULL OR pg_temp.hit(m, r2) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [R7 schon gebucht]: %', m; END IF;

  -- (R8) spaet und mit anderem Betrag: "Anpassen" ordnet sie mit Datum zu
  r1 := pg_temp.refund(a, 2019, 77.10, DATE '2026-09-08');
  m := finance.fn_statement_match_corrected(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-02', 80)),
         jsonb_build_object('payment_corrections', 'Steuererstattung 2019 | 2026-11-02 = 80'));
  IF pg_temp.hit(m, r1) IS DISTINCT FROM 80 THEN RAISE EXCEPTION 'FAIL [R8 Anpassen]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-02', 77.10)),
         jsonb_build_object('payment_corrections', 'Steuererstattung 2019 = 0'));
  IF pg_temp.hit(m, r1) IS NOT NULL OR m ? 'code' THEN RAISE EXCEPTION 'FAIL [R8b Loesen]: %', m; END IF;

  -- (R10) eigenes Konto: Flohmarkt-Geld in den ersten Tagen, das Finanzamt spaeter im selben Auszug
  a := (finance.fn_create_account('{"name":"__str_giro2__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  r1 := pg_temp.refund(a, 2018, 260, DATE '2026-11-02');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 260, 'Flohmarkt Muster'), pg_temp.tx('2026-11-28', 260)));
  IF pg_temp.hit(m, r1) IS DISTINCT FROM 260 OR (m->'matched'->0->>'line_idx')::int IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'FAIL [R10a gleicher Betrag]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 265, 'Rechnung 2018')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R10b Jahreszahl im Text]: %', m; END IF;

  -- (R15)
  FOREACH s IN ARRAY ARRAY['Steuerkanzlei Muster', 'Steuerberatung Klug', 'Steuer-Beratung Klug', 'STEUERBERATER Klug', 'Lohnsteuerhilfe Muster',
                           'Steuerbüro Muster', 'Steuerbuero Muster', 'Gehalt Steuerklasse 1'] LOOP
    m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 265, s)));
    IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R15a %]: %', s, m; END IF;
    m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-28', 260, s)));
    IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R15b spaet %]: %', s, m; END IF;
  END LOOP;
  FOREACH s IN ARRAY ARRAY['Finanzamt Musterstadt', 'Einkommensteuer 2018', 'Steuererstattung', 'Steuernummer 12/345'] LOOP
    m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 265, s)));
    IF pg_temp.hit(m, r1) IS DISTINCT FROM 265 THEN RAISE EXCEPTION 'FAIL [R15c %]: %', s, m; END IF;
  END LOOP;
  FOREACH s IN ARRAY ARRAY['Fa Muster', 'Landeskasse Musterland'] LOOP
    m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 265, s)));
    IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R15e Kuerzel nur centgenau %]: %', s, m; END IF;
  END LOOP;
  -- (R16)
  FOREACH s IN ARRAY ARRAY['Stadt Musterstadt Grundsteuer', 'Kfz-Steuer Hauptzollamt', 'KFZ STEUER', 'Kraftfahrzeugsteuer', 'Hundesteuer', 'Gewerbesteuer'] LOOP
    m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 252, s)));
    IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R16 %]: %', s, m; END IF;
  END LOOP;
  -- (R17) 21 % weniger, gleicher Name: die Erstattung eines anderen Jahres
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 205, 'Finanzamt Musterstadt Steuererstattung 2014')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [R17 Stufe F]: %', m; END IF;
  r3 := finance.fn_add_recurring_payment(a, -90, 'Steuerberater Klug', 1::smallint, 'month'::finance.schedule_unit, 5::smallint,
          DATE '2026-01-05', DATE '2026-01-05', NULL, NULL, NULL);
  IF finance.fn_is_tax_payment(r3) OR NOT finance.fn_is_tax_payment(r1) THEN RAISE EXCEPTION 'FAIL [R15d Zahlungsname]'; END IF;
  DELETE FROM finance.recurring_payments WHERE id = r3;

  -- (R13) Steuerverrechnung des Brokers ist kein Geld vom Finanzamt
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', 260, 'Steuerverrechnung') || '{"kind":"tax"}'));
  IF pg_temp.hit(m, r1) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [R13 kind tax]: %', m; END IF;

  -- (R12) Bescheiddatum = Termin - 4 = 29.10. -> ab 24.10.
  m := finance.fn_statement_match(a, DATE '2026-10-01', e, jsonb_build_array(pg_temp.tx('2026-10-24', 260)));
  IF pg_temp.hit(m, r1) IS DISTINCT FROM 260 THEN RAISE EXCEPTION 'FAIL [R12a frueh]: %', m; END IF;
  m := finance.fn_statement_match(a, DATE '2026-10-01', DATE '2026-10-25', jsonb_build_array(pg_temp.tx('2026-10-24', 260)));
  IF pg_temp.hit(m, r1) IS DISTINCT FROM 260 THEN RAISE EXCEPTION 'FAIL [R12b Auszug endet vor dem Termin]: %', m; END IF;
  m := finance.fn_statement_match(a, DATE '2026-10-01', e, jsonb_build_array(pg_temp.tx('2026-10-23', 260)));
  IF pg_temp.hit(m, r1) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [R12c zu frueh]: %', m; END IF;

  -- (R14)
  r2 := pg_temp.refund(a, 2017, 260, DATE '2026-11-20');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-21', 260)));
  IF pg_temp.hit(m, r2) IS DISTINCT FROM 260 OR pg_temp.hit(m, r1) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [R14 naeherer Termin]: %', m; END IF;

  -- (R11) Gehalt 3.000 mit bekanntem Absender, es kommen 3.300; offen ist eine Erstattung ueber 400
  a := (finance.fn_create_account('{"name":"__str_giro3__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  r1 := pg_temp.refund(a, 2016, 400, DATE '2026-11-16');
  r2 := finance.fn_add_recurring_payment(a, 3000, 'Lohn Beispielfirma', 1::smallint, 'month'::finance.schedule_unit, 27::smallint,
          DATE '2026-01-27', DATE '2026-01-27', NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (r2, 'counterparty_iban', 'DE78000000000000000020', 'user');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-27', 3300, 'Beispielfirma', 'DE78000000000000000020')));
  IF pg_temp.hit(m, r2) IS DISTINCT FROM 3300 OR pg_temp.hit(m, r1) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [R11 Gehaltserhoehung]: %', m; END IF;
  RAISE NOTICE 'PASS [erwartete Steuererstattung im Auszug]';
END $$;
ROLLBACK;
