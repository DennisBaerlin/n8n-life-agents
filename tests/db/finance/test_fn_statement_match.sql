-- tests/db/finance/test_fn_statement_match.sql
-- finance.fn_statement_match(account, cut, period_end, lines): Grenzen der Zuordnung, erfundene Werte, self-contained.
--   (1) Eine Zeile genau am Stichtag p_cut steckt schon im bestaetigten Saldo: weder zugeordnet noch im Rest.
--   (2) Stufe B mit Namens-Token toleriert +-5 % (mind. 2,00) um den Soll-Betrag, in BEIDE Richtungen: eine doppelt so
--       hohe Abbuchung trifft den Dauerauftrag nicht.
BEGIN;
DO $$
DECLARE
  t     DATE := CURRENT_DATE;
  v_acc INT;
  v_rp  INT;
  v_m   JSONB;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"__sm_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_rp := finance.fn_add_recurring_payment(v_acc, -100, '__sm Stromabschlag Testwerk__', 1::smallint, 'month'::finance.schedule_unit,
            NULL::smallint, t - 25, t - 25, NULL, NULL, NULL);

  -- (1) Stichtag t - 30: die Zeile am Stichtag zaehlt nicht, die danach schon
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 30)::text, 'amount', -40, 'counterparty', 'Baeckerei Beispiel'),
           jsonb_build_object('date', (t - 29)::text, 'amount', -7, 'counterparty', 'Kiosk Beispiel')));
  IF (v_m->>'unmatched_out')::numeric IS DISTINCT FROM -7 OR v_m->'unmatched' IS DISTINCT FROM '[2]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [1 Stichtag]: Zeile am Stichtag darf nicht zaehlen, got %', v_m; END IF;
  -- auch kein Treffer: die passende Abbuchung genau am Stichtag (Faelligkeit t - 25) gehoert zum bestaetigten Saldo
  v_m := finance.fn_statement_match(v_acc, t - 25, t, jsonb_build_array(
           jsonb_build_object('date', (t - 25)::text, 'amount', -100, 'counterparty', 'Stromabschlag Testwerk')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN
    RAISE EXCEPTION 'FAIL [1b Treffer am Stichtag]: %', v_m; END IF;
  RAISE NOTICE 'PASS [1 Zeile am Stichtag zaehlt nicht]';

  -- (2) Faelligkeit t - 25, Soll -100: -200 mit Namens-Token ist kein Treffer, -104 schon
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 25)::text, 'amount', -200, 'counterparty', 'Stromabschlag Testwerk')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN
    RAISE EXCEPTION 'FAIL [2a doppelter Betrag trifft]: %', v_m; END IF;
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 25)::text, 'amount', -104, 'counterparty', 'Stromabschlag Testwerk')));
  IF (v_m->'matched'->0->>'recurring_payment_id')::int IS DISTINCT FROM v_rp OR v_m->'matched'->0->>'stage' IS DISTINCT FROM 'B' THEN
    RAISE EXCEPTION 'FAIL [2b 4 %% Abweichung mit Token trifft]: %', v_m; END IF;
  RAISE NOTICE 'PASS [2 Toleranz in beide Richtungen]';
END $$;
ROLLBACK;

-- Verspaetete Abbuchung: gleicher Betrag + Namensbezug bis 14 Tage nach Faelligkeit, nur Monats-/Jahres-Rhythmus; danach Stufe D.
BEGIN;
DO $$
DECLARE
  t date := CURRENT_DATE; v_acc int; v_rp int; v_w int; v_m jsonb;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"__sm14_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_rp := finance.fn_add_recurring_payment(v_acc, -120, '__sm Versicherung Muster__', 1::smallint, 'month'::finance.schedule_unit,
            NULL::smallint, t - 25, t - 25, NULL, NULL, NULL);
  -- +14: zugeordnet, nichts im Rest
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 11)::text, 'amount', -120, 'counterparty', 'Versicherung Muster', 'purpose', 'Beitrag')));
  IF (v_m->'matched'->0->>'recurring_payment_id')::int IS DISTINCT FROM v_rp OR (v_m->>'unmatched_out')::numeric IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL [14 Tage zugeordnet]: %', v_m; END IF;
  -- +15, feste Tage: im selben Kalendermonat greift Stufe D (gleicher Betrag, anderer Tag), im naechsten nichts mehr
  v_w := finance.fn_add_recurring_payment(v_acc, -130, '__sm Werkstatt Beispiel__', 1::smallint, 'month'::finance.schedule_unit,
            5::smallint, DATE '2026-03-05', DATE '2026-03-05', NULL, NULL, NULL);
  v_m := finance.fn_statement_match(v_acc, DATE '2026-02-28', DATE '2026-03-31', jsonb_build_array(
           jsonb_build_object('date', '2026-03-20', 'amount', -130, 'counterparty', 'Werkstatt Beispiel', 'purpose', 'Beitrag')));
  IF jsonb_array_length(v_m->'matched') <> 1 OR (v_m->'matched'->0->>'recurring_payment_id')::int IS DISTINCT FROM v_w
     OR v_m->'matched'->0->>'stage' IS DISTINCT FROM 'D' OR v_m->'matched'->0->>'due_date' IS DISTINCT FROM '2026-03-05' THEN
    RAISE EXCEPTION 'FAIL [15 Tage, gleicher Monat]: %', v_m; END IF;
  v_w := finance.fn_add_recurring_payment(v_acc, -140, '__sm Kletterhalle Beispiel__', 1::smallint, 'month'::finance.schedule_unit,
            25::smallint, DATE '2026-03-25', DATE '2026-03-25', NULL, NULL, NULL);
  v_m := finance.fn_statement_match(v_acc, DATE '2026-02-28', DATE '2026-04-10', jsonb_build_array(
           jsonb_build_object('date', '2026-04-09', 'amount', -140, 'counterparty', 'Kletterhalle', 'purpose', 'Beitrag')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [15 Tage, anderer Monat]: %', v_m; END IF;
  -- +12 ohne Namensbezug: bleibt bei 10 Tagen
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 13)::text, 'amount', -120, 'counterparty', 'Assekuranz', 'purpose', 'Beitrag')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [ohne Name]: %', v_m; END IF;
  -- +12, Betrag nur aehnlich: bleibt bei 10 Tagen
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 13)::text, 'amount', -121, 'counterparty', 'Versicherung Muster', 'purpose', 'Beitrag')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [Betrag nicht exakt]: %', v_m; END IF;
  -- 4-Wochen-Rhythmus: +12 schliesst kein altes Vorkommen
  v_w := finance.fn_add_recurring_payment(v_acc, -55, '__sm Zeitung Beispiel__', 4::smallint, 'week'::finance.schedule_unit,
            NULL::smallint, t - 25, t - 25, NULL, NULL, NULL);
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 13)::text, 'amount', -55, 'counterparty', 'Zeitung Beispiel', 'purpose', 'Abo')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [4-Wochen-Rhythmus]: %', v_m; END IF;
  -- feste Monatstage (1. und 20.): +12 schliesst kein altes Vorkommen, auch wenn der naechste Termin ausser Reichweite ist
  v_w := finance.fn_add_recurring_payment(v_acc, -70, '__sm Hausgeld Beispiel__', 1::smallint, 'month'::finance.schedule_unit,
            NULL::smallint, DATE '2026-03-01', DATE '2026-03-01', NULL, NULL, NULL);
  UPDATE finance.recurring_payments SET schedule_days_of_month = '{1,20}' WHERE id = v_w;
  v_m := finance.fn_statement_match(v_acc, DATE '2026-02-25', DATE '2026-03-31', jsonb_build_array(
           jsonb_build_object('date', '2026-03-13', 'amount', -70, 'counterparty', 'Hausgeld Beispiel', 'purpose', 'Abschlag')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [feste Monatstage]: %', v_m; END IF;
  RAISE NOTICE 'PASS [verspaetete Abbuchung: 14 Tage nur exakt + Name + Monats-Rhythmus]';
END $$;
ROLLBACK;

-- Stufe 0 (Handbuchung): eine von Hand gebuchte Einzelbuchung (fn_book_transaction: kein Dauerauftrag, keine Gruppe,
-- nicht aus einem Auszug) erklaert die Zeile mit gleichem Betrag +-5 Tage, aber nur eindeutig: die Buchung passt zu
-- genau einer offenen Zeile und die Zeile zu genau einer solchen Buchung. Sonst keine stille Zuordnung.
BEGIN;
DO $$
DECLARE
  t date := CURRENT_DATE; v_acc int; v_tx int; v_tx2 int; v_m jsonb;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"__smh_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_tx := (finance.fn_book_transaction(jsonb_build_object('account_id', v_acc, 'amount', 37.40, 'direction', 'outflow',
             'description', 'Buchladen Beispiel', 'transaction_date', (t - 14)::text))->>'tx_id')::int;

  -- (H1) passende Zeile 2 Tage spaeter -> Stufe 0 booked mit der transaction_id, nichts offen
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 12)::text, 'amount', -37.40, 'counterparty', 'Buchhandlung Muster')));
  IF jsonb_array_length(v_m->'matched') <> 1 OR v_m->'matched'->0->>'stage' IS DISTINCT FROM '0'
     OR v_m->'matched'->0->>'kind' IS DISTINCT FROM 'booked'
     OR (v_m->'matched'->0->>'transaction_id')::int IS DISTINCT FROM v_tx
     OR (v_m->>'unmatched_out')::numeric IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL [H1 Handbuchung erklaert die Zeile]: %', v_m; END IF;

  -- (H2) Zeile 6 Tage daneben bzw. anderer Betrag -> kein Treffer
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 8)::text, 'amount', -37.40, 'counterparty', 'Buchhandlung Muster'),
           jsonb_build_object('date', (t - 14)::text, 'amount', -37.41, 'counterparty', 'Buchhandlung Muster')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [H2 Fenster/Betrag]: %', v_m; END IF;

  -- (H3) zwei gleiche Zeilen, eine Handbuchung -> mehrdeutig, keine Zuordnung (beide bleiben offen)
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 14)::text, 'amount', -37.40, 'counterparty', 'Buchhandlung Muster'),
           jsonb_build_object('date', (t - 13)::text, 'amount', -37.40, 'counterparty', 'Buchhandlung Muster')));
  IF jsonb_array_length(v_m->'matched') <> 0 OR (v_m->>'unmatched_out')::numeric IS DISTINCT FROM -74.80 THEN
    RAISE EXCEPTION 'FAIL [H3 zwei Zeilen, eine Buchung]: %', v_m; END IF;

  -- (H4) zwei gleiche Handbuchungen, eine Zeile -> mehrdeutig, keine Zuordnung
  v_tx2 := (finance.fn_book_transaction(jsonb_build_object('account_id', v_acc, 'amount', 37.40, 'direction', 'outflow',
             'description', 'Buchladen Beispiel 2', 'transaction_date', (t - 13)::text))->>'tx_id')::int;
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 13)::text, 'amount', -37.40, 'counterparty', 'Buchhandlung Muster')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [H4 zwei Buchungen, eine Zeile]: %', v_m; END IF;
  DELETE FROM finance.transactions WHERE id = v_tx2;

  -- (H5) Handbuchung ohne Zeile -> kein Treffer, die andere Zeile bleibt offen
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 10)::text, 'amount', -12, 'counterparty', 'Kiosk Beispiel')));
  IF jsonb_array_length(v_m->'matched') <> 0 OR (v_m->>'unmatched_out')::numeric IS DISTINCT FROM -12 THEN
    RAISE EXCEPTION 'FAIL [H5 ohne Zeile]: %', v_m; END IF;

  -- (H6) eine Abgleichsbuchung (Rest/Drift eines Abgleichs) ist keine Handbuchung
  UPDATE finance.transactions SET category = 'reconciliation' WHERE id = v_tx;
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 14)::text, 'amount', -37.40, 'counterparty', 'Buchhandlung Muster')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [H6 Abgleichsbuchung zaehlt nicht]: %', v_m; END IF;
  UPDATE finance.transactions SET category = 'other' WHERE id = v_tx;

  -- (H7) zweite Zeile gleichen Betrags gehoert per Schluessel (Stufe A) einem Dauerauftrag: sie zaehlt fuer die
  --      Eindeutigkeit nicht, die Handbuchung erklaert die erste Zeile, der Dauerauftrag die zweite
  v_tx2 := finance.fn_add_recurring_payment(v_acc, -37.40, '__smh Abo Muster__', 1::smallint, 'month'::finance.schedule_unit,
             NULL::smallint, t - 12, t - 12, NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_tx2, 'counterparty_iban', 'DE09000000000000000001', 'user');
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 14)::text, 'amount', -37.40, 'counterparty', 'Buchhandlung Muster'),
           jsonb_build_object('date', (t - 12)::text, 'amount', -37.40, 'counterparty', 'Verlag', 'counterparty_iban', 'DE09 0000 0000 0000 0000 01')));
  IF jsonb_array_length(v_m->'matched') <> 2
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_m->'matched') x WHERE (x->>'line_idx')::int = 1 AND (x->>'transaction_id')::int = v_tx)
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_m->'matched') x WHERE (x->>'line_idx')::int = 2 AND x->>'stage' = 'A') THEN
    RAISE EXCEPTION 'FAIL [H7 Schluessel-Zeile zaehlt nicht mit]: %', v_m; END IF;
  DELETE FROM finance.recurring_payments WHERE id = v_tx2;

  -- (H8) Handbuchung nach dem Auszugsende (noch nicht abgebucht) erklaert keine Zeile im Zeitraum
  UPDATE finance.transactions SET transaction_date = t - 8 WHERE id = v_tx;
  v_m := finance.fn_statement_match(v_acc, t - 30, t - 10, jsonb_build_array(
           jsonb_build_object('date', (t - 11)::text, 'amount', -37.40, 'counterparty', 'Buchhandlung Muster')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [H8 nach period_end]: %', v_m; END IF;
  RAISE NOTICE 'PASS [Stufe 0 Handbuchung: eindeutig, Fenster, Mehrdeutigkeit, ohne Zeile, Schluessel-Zeile, nach Auszugsende]';
END $$;
ROLLBACK;

-- Stufe C (Einnahme ueber 150 % mit Schluessel): Gehalt und Sonderzahlung kommen in einer Ueberweisung vom bekannten Absender
-- (Gegen-IBAN der Kette) und liegen ueber 150 % des Solls. Die Zeile gehoert zum Gehalts-Vorkommen, sonst gaelte das
-- Gehalt als fehlend und die ganze Summe stuende im Rest. Untergrenze 50 % und Ausgaben (Obergrenze 150 %) bleiben.
BEGIN;
DO $$
DECLARE
  t date := CURRENT_DATE; v_acc int; v_sal int; v_exp int; v_m jsonb;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"__smx_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_sal := finance.fn_add_recurring_payment(v_acc, 2400, '__smx Lohn Beispielfirma__', 1::smallint, 'month'::finance.schedule_unit,
             NULL::smallint, t - 25, t - 25, NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_sal, 'counterparty_iban', 'DE09000000000000000001', 'user');

  -- (X1) 2400 + 1800 = 4200 (175 %) mit Schluessel -> Stufe C auf das Gehalts-Vorkommen, nichts im Rest
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 24)::text, 'amount', 4200, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09 0000 0000 0000 0000 01', 'purpose', 'Bezuege')));
  IF (v_m->'matched'->0->>'recurring_payment_id')::int IS DISTINCT FROM v_sal OR v_m->'matched'->0->>'stage' IS DISTINCT FROM 'C'
     OR (v_m->'matched'->0->>'amount')::numeric IS DISTINCT FROM 4200 OR (v_m->>'unmatched_in')::numeric IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL [X1 Gehalt plus Sonderzahlung ueber 150 %% trifft das Gehalt]: %', v_m; END IF;

  -- (X2) ohne Schluessel (fremde IBAN) bleibt die Obergrenze: kein Treffer
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 24)::text, 'amount', 4200, 'counterparty', 'Jemand Anderes',
                              'counterparty_iban', 'DE78000000000000000020', 'purpose', 'Bezuege')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [X2 ohne Schluessel]: %', v_m; END IF;

  -- (X3) Untergrenze bleibt: 1000 (42 %) vom Schluessel trifft nicht
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 24)::text, 'amount', 1000, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [X3 Untergrenze]: %', v_m; END IF;

  -- (X4) Gehalt und Sonderzahlung auf zwei Zeilen: das Gehalt nimmt die Zeile mit der kleineren Abweichung
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 24)::text, 'amount', 5000, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Praemie'),
           jsonb_build_object('date', (t - 24)::text, 'amount', 2400, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege')));
  IF jsonb_array_length(v_m->'matched') <> 1 OR (v_m->'matched'->0->>'line_idx')::int IS DISTINCT FROM 2
     OR (v_m->>'unmatched_in')::numeric IS DISTINCT FROM 5000 THEN
    RAISE EXCEPTION 'FAIL [X4 zwei Zeilen: Gehalt = kleinere Abweichung]: %', v_m; END IF;

  -- (X5) Ausgabe mit Mandat: doppelte Abbuchung (200 %) trifft weiter nicht
  v_exp := finance.fn_add_recurring_payment(v_acc, -60, '__smx Verein Beispiel__', 1::smallint, 'month'::finance.schedule_unit,
             NULL::smallint, t - 20, t - 20, NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_exp, 'sepa_mandate', 'DE00ZZZ00000000001|SMX-1', 'user');
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 19)::text, 'amount', -120, 'counterparty', 'Verein Beispiel',
                              'creditor_id', 'DE00ZZZ00000000001', 'mandate_ref', 'SMX-1', 'purpose', 'Beitrag')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [X5 Ausgabe behaelt Obergrenze]: %', v_m; END IF;
  RAISE NOTICE 'PASS [Stufe C: Einnahme mit Schluessel ohne Obergrenze, Untergrenze und Ausgaben unveraendert]';

  -- (X6) zweite, kleinere Einnahme-Kette mit demselben Absender (Zuschuss): sie bekommt keine Zeile ueber 150 %, auch wenn
  --      das Gehalt ausserhalb seines Fensters liegt (frueh gezahltes Gehalt bleibt offen statt auf dem Zuschuss zu landen)
  v_exp := finance.fn_add_recurring_payment(v_acc, 40, '__smx Zuschuss Beispiel__', 1::smallint, 'month'::finance.schedule_unit,
             NULL::smallint, t - 8, t - 8, NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_exp, 'counterparty_iban', 'DE09000000000000000001', 'user');
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 8)::text, 'amount', 2400, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege')));
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_m->'matched') x WHERE (x->>'recurring_payment_id')::int = v_exp) THEN
    RAISE EXCEPTION 'FAIL [X6 kleinere Kette mit gleichem Schluessel bleibt bei 150 %%]: %', v_m; END IF;
  -- die groesste Kette des Absenders behaelt den Treffer ohne Obergrenze
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 24)::text, 'amount', 4200, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege')));
  IF (v_m->'matched'->0->>'recurring_payment_id')::int IS DISTINCT FROM v_sal THEN
    RAISE EXCEPTION 'FAIL [X6b groesste Kette behaelt den Treffer]: %', v_m; END IF;
  DELETE FROM finance.recurring_payment_keys WHERE recurring_payment_id = v_exp;

  -- (X7) von Hand gebuchte grosse Einnahme vom selben Absender (Abfindung): die Handbuchung erklaert ihre Zeile weiter,
  --      das Gehalt nimmt die passende Zeile
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id', v_acc, 'amount', 9000, 'direction', 'inflow',
             'description', 'Abfindung Beispiel', 'transaction_date', (t - 24)::text));
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 24)::text, 'amount', 2400, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege'),
           jsonb_build_object('date', (t - 24)::text, 'amount', 9000, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Abfindung')));
  IF jsonb_array_length(v_m->'matched') <> 2 OR (v_m->>'unmatched_in')::numeric IS DISTINCT FROM 0
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_m->'matched') x WHERE (x->>'line_idx')::int = 2 AND x->>'kind' = 'booked')
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_m->'matched') x WHERE (x->>'line_idx')::int = 1
                    AND (x->>'recurring_payment_id')::int = v_sal) THEN
    RAISE EXCEPTION 'FAIL [X7 Handbuchung ueber 150 %% bleibt erkannt]: %', v_m; END IF;
  RAISE NOTICE 'PASS [Stufe C: nur groesste Einnahme-Kette des Schluessels, Handbuchung gewinnt]';

  -- (X8) groessere Einnahme-Kette mit derselben IBAN auf einem anderen Konto (zwei Renten derselben Kasse) sperrt nicht
  v_exp := (finance.fn_create_account('{"name":"__smx_giro_b__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_exp := finance.fn_add_recurring_payment(v_exp, 3000, '__smx Lohn Partner__', 1::smallint, 'month'::finance.schedule_unit,
             NULL::smallint, t - 25, t - 25, NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_exp, 'counterparty_iban', 'DE09000000000000000001', 'user');
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 24)::text, 'amount', 4200, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege')));
  IF (v_m->'matched'->0->>'recurring_payment_id')::int IS DISTINCT FROM v_sal THEN
    RAISE EXCEPTION 'FAIL [X8 Kette auf anderem Konto sperrt nicht]: %', v_m; END IF;

  -- (X9) jaehrliche Sonderzahlungs-Kette mit hoeherem Einzelbetrag, aber kleinerem Monatswert: das Gehalt behaelt den
  --      Treffer ueber 150 % (sonst ginge das Gehalt des Monats verloren)
  v_exp := finance.fn_add_recurring_payment(v_acc, 3000, '__smx Weihnachtsgeld Beispiel__', 1::smallint, 'year'::finance.schedule_unit,
             NULL::smallint, t - 23, t - 23, NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_exp, 'counterparty_iban', 'DE09000000000000000001', 'user');
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 24)::text, 'amount', 7000, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege')));
  IF (v_m->'matched'->0->>'recurring_payment_id')::int IS DISTINCT FROM v_sal THEN
    RAISE EXCEPTION 'FAIL [X9 Jahres-Kette nimmt das Gehalt nicht]: %', v_m; END IF;
  DELETE FROM finance.recurring_payment_keys WHERE recurring_payment_id = v_exp;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_exp;

  -- (X10) exakter Treffer ohne IBAN (Stufe B) geht vor: die Praemien-Zeile mit IBAN nimmt dem Gehalt die Zeile nicht
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 24)::text, 'amount', 5000, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Praemie'),
           jsonb_build_object('date', (t - 24)::text, 'amount', 2400, 'counterparty', 'Arbeitgeber Muster', 'purpose', 'Lohn')));
  IF jsonb_array_length(v_m->'matched') <> 1 OR (v_m->'matched'->0->>'line_idx')::int IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'FAIL [X10 Stufe B vor Stufe C]: %', v_m; END IF;

  -- (X11) Vorkommen nach dem Auszugsende bekommt keine Zeile ueber 150 % (das Gehalt kommt erst im naechsten Auszug)
  v_m := finance.fn_statement_match(v_acc, t - 60, t - 27, jsonb_build_array(
           jsonb_build_object('date', (t - 29)::text, 'amount', 5000, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Erstattung')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [X11 Faelligkeit nach period_end]: %', v_m; END IF;
  RAISE NOTICE 'PASS [Stufe C: Monatswert, nur eigenes Konto, nach Stufe B, bis period_end]';
END $$;
ROLLBACK;

-- Stufe C nach einer Gehaltserhoehung: der gelernte Schluessel bleibt am alten Glied, die groessere Kette zaehlt trotzdem
-- (sonst naehme der kleine Zuschuss mit derselben IBAN ein frueh gezahltes Gehalt). Mandat ohne IBAN: keine Stufe C.
BEGIN;
DO $$
DECLARE
  v_acc int; v_sal int; v_new int; v_all int; v_m jsonb;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"__smy_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_sal := finance.fn_add_recurring_payment(v_acc, 2400, '__smy Lohn Beispielfirma__', 1::smallint, 'month'::finance.schedule_unit,
             NULL::smallint, DATE '2026-03-01', DATE '2026-03-01', NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_sal, 'counterparty_iban', 'DE09000000000000000001', 'user');
  v_new := (finance.fn_split_recurring_payment(v_sal, DATE '2026-04-15', 2600, NULL, NULL, NULL, NULL, NULL, NULL)
            ->>'recurring_payment_id')::int;
  IF v_new IS NULL OR v_new = v_sal THEN RAISE EXCEPTION 'SETUP split: %', v_new; END IF;
  v_all := finance.fn_add_recurring_payment(v_acc, 40, '__smy Zuschuss Beispiel__', 1::smallint, 'month'::finance.schedule_unit,
             NULL::smallint, DATE '2026-05-15', DATE '2026-05-15', NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_all, 'counterparty_iban', 'DE09000000000000000001', 'user');

  -- (Y1) 2600 am Zuschuss-Termin, Gehalt 14 Tage entfernt: kein Treffer
  v_m := finance.fn_statement_match(v_acc, DATE '2026-04-30', DATE '2026-05-31', jsonb_build_array(
           jsonb_build_object('date', '2026-05-15', 'amount', 2600, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Bezuege')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN
    RAISE EXCEPTION 'FAIL [Y1 Split-Kette mit Schluessel am alten Glied sperrt den Zuschuss]: %', v_m; END IF;

  -- (Y2) Einnahme ueber 150 % nur mit Mandat (keine Gegen-IBAN): keine Stufe C
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_new, 'sepa_mandate', 'DE00ZZZ00000000002|SMY-1', 'user');
  v_m := finance.fn_statement_match(v_acc, DATE '2026-04-30', DATE '2026-05-31', jsonb_build_array(
           jsonb_build_object('date', '2026-05-01', 'amount', 9000, 'counterparty', 'Arbeitgeber Muster',
                              'creditor_id', 'DE00ZZZ00000000002', 'mandate_ref', 'SMY-1', 'purpose', 'Bezuege')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [Y2 Mandat ohne IBAN]: %', v_m; END IF;

  -- (Y3) Einnahme-Kette nur mit Mandat, Zeile mit Mandat und unbekannter IBAN ueber 150 %: keine Stufe C (Stufe C nur ueber die Gegen-IBAN)
  v_all := finance.fn_add_recurring_payment(v_acc, 30, '__smy Bonus Beispiel__', 1::smallint, 'month'::finance.schedule_unit,
             NULL::smallint, DATE '2026-05-20', DATE '2026-05-20', NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (v_all, 'sepa_mandate', 'DE00ZZZ00000000006|SMY-2', 'user');
  v_m := finance.fn_statement_match(v_acc, DATE '2026-04-30', DATE '2026-05-31', jsonb_build_array(
           jsonb_build_object('date', '2026-05-20', 'amount', 9000, 'counterparty', 'Arbeitgeber Muster',
                              'counterparty_iban', 'DE78000000000000000020', 'creditor_id', 'DE00ZZZ00000000006',
                              'mandate_ref', 'SMY-2', 'purpose', 'Bezuege')));
  IF jsonb_array_length(v_m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [Y3 Mandat-Treffer ist kein Stufe-C-Schluessel]: %', v_m; END IF;
  RAISE NOTICE 'PASS [Stufe C: Split-Kette zaehlt ueber ihr aktives Glied, nur mit Gegen-IBAN]';
END $$;
ROLLBACK;

-- Sammelzahlung: eine Zeile enthaelt mehrere erwartete Zahlungen desselben Absenders. Die Summe der Teile ist immer die Zeile.
BEGIN;
CREATE FUNCTION pg_temp.ln(p_d text, p_amt numeric, p_iban text DEFAULT 'DE09000000000000000001') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('date', p_d, 'amount', p_amt, 'counterparty', 'Absender Muster', 'counterparty_iban', p_iban, 'purpose', 'Zahlung') $$;
CREATE FUNCTION pg_temp.hit(p_m jsonb, p_rp int) RETURNS numeric LANGUAGE sql AS $$
  SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_m->'matched') x WHERE (x->>'recurring_payment_id')::int = p_rp $$;
CREATE FUNCTION pg_temp.rp(p_acc int, p_amt numeric, p_name text, p_unit text, p_dom int, p_first date, p_iban text DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v int;
BEGIN
  v := finance.fn_add_recurring_payment(p_acc, p_amt, p_name, 1::smallint, p_unit::finance.schedule_unit, p_dom::smallint, p_first, p_first, NULL, NULL, NULL);
  IF p_iban IS NOT NULL THEN
    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (v, 'counterparty_iban', p_iban, 'user');
  END IF;
  RETURN v;
END $$;
DO $$
DECLARE
  k CONSTANT text := 'DE09000000000000000001';
  c CONSTANT date := DATE '2026-11-16';
  e CONSTANT date := DATE '2026-11-27';
  a int; b int; sal int; xm int; x int; y int; v int; m jsonb;
BEGIN
  a := (finance.fn_create_account('{"name":"__smk_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  sal := pg_temp.rp(a, 2400, '__smk Gehalt Beispiel__', 'month', -1, DATE '2026-01-31', k);
  xm  := pg_temp.rp(a, 1200, '__smk Weihnachtsgeld__', 'year', 28, DATE '2026-11-28');

  -- (S1) normales Gehalt eine Woche vor dem Termin, Auszug endet am selben Tag; die Sonderzahlung bleibt offen
  m := finance.fn_statement_match(a, c, DATE '2026-11-23', jsonb_build_array(pg_temp.ln('2026-11-23', 2400)));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2400 OR pg_temp.hit(m, xm) IS NOT NULL OR (m->>'unmatched_in')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [S1 frueh gezahltes Gehalt]: %', m; END IF;
  -- 11 Tage davor bleibt offen; ohne den Absender auch
  m := finance.fn_statement_match(a, c, DATE '2026-11-19', jsonb_build_array(pg_temp.ln('2026-11-19', 2400)));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [S1b 11 Tage]: %', m; END IF;
  m := finance.fn_statement_match(a, c, DATE '2026-11-23', jsonb_build_array(pg_temp.ln('2026-11-23', 2400, 'DE78000000000000000020')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [S1c fremder Absender]: %', m; END IF;

  -- (S2) hoeher als geplant: Gehalt = Soll, Sonderzahlung = Mehrbetrag, Absender wird gelernt, beide Teile auf derselben Zeile
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4000)));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2400 OR pg_temp.hit(m, xm) IS DISTINCT FROM 1600
     OR jsonb_array_length(m->'matched') <> 2 OR m->'unmatched' <> '[]'::jsonb OR (m->>'unmatched_in')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [S2 hoeher]: %', m; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(m->'matched') h WHERE (h->>'recurring_payment_id')::int = xm AND h->>'stage' = 'S'
                   AND h->>'due_date' = '2026-11-28' AND (h->>'line_idx')::int = 1 AND h->>'learn_iban' = k AND (h->>'guessed')::boolean
                   AND (h->>'expected')::numeric = 1200 AND h->'combined_with'->>'due_date' = '2026-11-30'
                   AND (h->'combined_with'->>'total')::numeric = 4000 AND (h->'combined_with'->>'rest')::boolean) THEN
    RAISE EXCEPTION 'FAIL [S2b Felder des Partners]: %', m; END IF;
  -- niedriger als geplant, auch unter 150 % des Gehalts (Stufe A)
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 3300)));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2400 OR pg_temp.hit(m, xm) IS DISTINCT FROM 900 THEN RAISE EXCEPTION 'FAIL [S2c niedriger]: %', m; END IF;

  -- (S3) Grenze Haelfte: 600 mehr = Sonderzahlung, 599,99 mehr = alles Gehalt
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 3000)));
  IF pg_temp.hit(m, xm) IS DISTINCT FROM 600 THEN RAISE EXCEPTION 'FAIL [S3 Haelfte]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 2999.99)));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2999.99 OR pg_temp.hit(m, xm) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S3b darunter]: %', m; END IF;

  -- (S4) selber Monat, Termin weiter als 10 Tage weg: Gehalt am 1. und Sonderzahlung am 28. desselben Monats
  b := (finance.fn_create_account('{"name":"__smk_giro_b__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  x := pg_temp.rp(b, 2000, '__smk Lohn B__', 'month', 1, DATE '2026-01-01', k);
  y := pg_temp.rp(b, 1000, '__smk Praemie B__', 'year', 28, DATE '2026-11-28');
  m := finance.fn_statement_match(b, DATE '2026-10-31', DATE '2026-11-10', jsonb_build_array(pg_temp.ln('2026-11-02', 3100)));
  IF pg_temp.hit(m, x) IS DISTINCT FROM 2000 OR pg_temp.hit(m, y) IS DISTINCT FROM 1100 THEN RAISE EXCEPTION 'FAIL [S4 selber Monat]: %', m; END IF;
  -- anderer Monat und weit weg: bleibt offen, die Zeile ist Gehalt
  m := finance.fn_statement_match(b, DATE '2026-09-30', DATE '2026-10-10', jsonb_build_array(pg_temp.ln('2026-10-02', 3100)));
  IF pg_temp.hit(m, x) IS DISTINCT FROM 3100 OR pg_temp.hit(m, y) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S4b anderer Monat]: %', m; END IF;

  -- (S5) die Sonderzahlung hat eine eigene Zeile: nichts wird aus dem Gehalt herausgerechnet
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 3300),
         jsonb_build_object('date', '2026-11-26', 'amount', 1200, 'counterparty', 'Arbeitgeber', 'purpose', 'Sonderzahlung')));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 3300 OR pg_temp.hit(m, xm) IS DISTINCT FROM 1200 THEN RAISE EXCEPTION 'FAIL [S5 eigene Zeile]: %', m; END IF;

  -- (S6) keine falschen Partner: monatliche Kette ohne Absender, Kette mit anderem Absender, anderes Konto, Uebertrag
  x := pg_temp.rp(a, 1500, '__smk Mieteinnahme__', 'month', 26, DATE '2026-01-26');
  y := pg_temp.rp(a, 1590, '__smk Dividende Fremd__', 'year', 26, DATE '2026-11-26', 'DE78000000000000000020');
  PERFORM pg_temp.rp(b, 1600, '__smk Fremdkonto__', 'year', 27, DATE '2026-11-27');
  v := pg_temp.rp(b, -1600, '__smk Uebertrag__', 'year', 27, DATE '2026-11-27');
  UPDATE finance.recurring_payments SET target_account_id = a WHERE id = v;
  IF NOT EXISTS (SELECT 1 FROM finance.recurring_payments WHERE target_account_id = a) THEN RAISE EXCEPTION 'SETUP Uebertrag fehlt'; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4000)));
  IF pg_temp.hit(m, xm) IS DISTINCT FROM 1600 OR jsonb_array_length(m->'matched') <> 2 THEN RAISE EXCEPTION 'FAIL [S6 falscher Partner]: %', m; END IF;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id IN (x, y) OR target_account_id = a;
  -- kleine Jahreszahlung ohne Absender: mehr als das Doppelte ihres Solls ist keine Annahme wert, der Mehrbetrag ist Gehalt
  UPDATE finance.recurring_payments SET amount = 20 WHERE id = xm;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 2700)));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2700 OR pg_temp.hit(m, xm) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S6b Annahme ueber dem Doppelten]: %', m; END IF;
  UPDATE finance.recurring_payments SET amount = 1200 WHERE id = xm;

  -- (S7) zwei Sonderzahlungen: die Teilmenge, die am besten passt; beide anteilig, Summe centgenau
  x := pg_temp.rp(a, 700, '__smk Bonus__', 'year', 27, DATE '2026-11-27');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 3100)));
  IF pg_temp.hit(m, x) IS DISTINCT FROM 700 OR pg_temp.hit(m, xm) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S7 nur Bonus]: %', m; END IF;
  -- zwei geratene nur bei passender Summe; sonst nur die eine, die am besten passt
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4300)));
  IF pg_temp.hit(m, xm) IS DISTINCT FROM 1200 OR pg_temp.hit(m, x) IS DISTINCT FROM 700 THEN RAISE EXCEPTION 'FAIL [S7a Summe passt]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4400)));
  IF pg_temp.hit(m, xm) IS DISTINCT FROM 2000 OR pg_temp.hit(m, x) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S7a2 nur eine Annahme]: %', m; END IF;
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
  VALUES (x, 'counterparty_iban', k, 'user'), (xm, 'counterparty_iban', k, 'user');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4400.01)));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2400 OR pg_temp.hit(m, x) + pg_temp.hit(m, xm) IS DISTINCT FROM 2000.01
     OR pg_temp.hit(m, x) NOT BETWEEN 736 AND 738 THEN RAISE EXCEPTION 'FAIL [S7b beide anteilig]: %', m; END IF;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = x;
  DELETE FROM finance.recurring_payment_keys WHERE recurring_payment_id = xm;

  -- (S8) Absender der Sonderzahlung bekannt: sie nimmt dem Gehalt die gemeinsame Zahlung nicht weg, allein gezahlt bleibt sie allein
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (xm, 'counterparty_iban', k, 'user');
  UPDATE finance.recurring_payments SET amount = 3000 WHERE id = xm;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4400)));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2400 OR pg_temp.hit(m, xm) IS DISTINCT FROM 2000 THEN RAISE EXCEPTION 'FAIL [S8 gemeinsam]: %', m; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(m->'matched') h WHERE h->>'learn_iban' IS NOT NULL OR (h->>'guessed')::boolean) THEN
    RAISE EXCEPTION 'FAIL [S8b bekannter Absender ist keine Annahme]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4000)));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2400 OR pg_temp.hit(m, xm) IS DISTINCT FROM 1600 THEN RAISE EXCEPTION 'FAIL [S8b2 ab der Haelfte]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 3000)));
  IF pg_temp.hit(m, xm) IS DISTINCT FROM 3000 OR pg_temp.hit(m, sal) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S8c allein]: %', m; END IF;
  UPDATE finance.recurring_payments SET amount = 1200 WHERE id = xm;
  DELETE FROM finance.recurring_payment_keys WHERE recurring_payment_id = xm;

  -- (S9) Korrekturen des Nutzers: 0 = nicht enthalten, Betrag am Partner, Betrag am Gehalt, kein Gehalt, unmoegliche Summe
  m := finance.fn_statement_match_corrected(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4000)), jsonb_build_object('payment_corrections', (SELECT name FROM finance.recurring_payments WHERE id = xm) || ' = 0'));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 4000 OR pg_temp.hit(m, xm) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S9 alles Gehalt]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4000)), jsonb_build_object('payment_corrections', (SELECT name FROM finance.recurring_payments WHERE id = xm) || ' = 1300'));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2700 OR pg_temp.hit(m, xm) IS DISTINCT FROM 1300 THEN RAISE EXCEPTION 'FAIL [S9b Betrag am Partner]: %', m; END IF;
  -- auch unter der Haelfte, wo von selbst nichts aufgeteilt wird
  m := finance.fn_statement_match_corrected(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 2700)), jsonb_build_object('payment_corrections', (SELECT name FROM finance.recurring_payments WHERE id = sal) || ' = 2450; ' || (SELECT name FROM finance.recurring_payments WHERE id = xm) || ' | 2026-11-27 = 250'));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2450 OR pg_temp.hit(m, xm) IS DISTINCT FROM 250 THEN RAISE EXCEPTION 'FAIL [S9c unter der Haelfte]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4000)), jsonb_build_object('payment_corrections', (SELECT name FROM finance.recurring_payments WHERE id = sal) || ' = 2500'));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2500 OR pg_temp.hit(m, xm) IS DISTINCT FROM 1500 THEN RAISE EXCEPTION 'FAIL [S9d Betrag am Gehalt]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4000)), jsonb_build_object('payment_corrections', (SELECT name FROM finance.recurring_payments WHERE id = sal) || ' = 0'));
  IF jsonb_array_length(m->'matched') <> 0 OR (m->>'unmatched_in')::numeric <> 4000 THEN RAISE EXCEPTION 'FAIL [S9e kein Gehalt]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, jsonb_build_array(pg_temp.ln('2026-11-27', 4000)), jsonb_build_object('payment_corrections', (SELECT name FROM finance.recurring_payments WHERE id = xm) || ' = 4000'));
  IF pg_temp.hit(m, xm) IS DISTINCT FROM 4000 OR pg_temp.hit(m, sal) IS NOT NULL OR (m->>'unmatched_in')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [S9f nur die Sonderzahlung]: %', m; END IF;
  -- die Korrektur gilt nur fuer ihre Zeile: das Gehalt des anderen Monats bleibt erkannt
  m := finance.fn_statement_match_corrected(a, DATE '2026-10-16', e, jsonb_build_array(pg_temp.ln('2026-11-27', 4000), pg_temp.ln('2026-10-30', 2400)),
         jsonb_build_object('payment_corrections', (SELECT name FROM finance.recurring_payments WHERE id = sal) || ' | 2026-11-27 = 0'));
  IF pg_temp.hit(m, sal) IS DISTINCT FROM 2400 OR m->'unmatched' <> '[1]'::jsonb THEN RAISE EXCEPTION 'FAIL [S9g nur diese Zeile]: %', m; END IF;
  RAISE NOTICE 'PASS [Sammelzahlung: Gehalt plus Sonderzahlung]';

  -- (S10) Ausgabe: Miete und Stellplatz in einer Abbuchung
  x := pg_temp.rp(b, -900, '__smk Miete__', 'month', 3, DATE '2026-01-03', 'DE78000000000000000020');
  y := pg_temp.rp(b, -60, '__smk Stellplatz__', 'month', 3, DATE '2026-01-03', 'DE78000000000000000020');
  m := finance.fn_statement_match(b, DATE '2026-10-31', DATE '2026-11-10', jsonb_build_array(pg_temp.ln('2026-11-03', -960, 'DE78000000000000000020')));
  IF pg_temp.hit(m, x) IS DISTINCT FROM -900 OR pg_temp.hit(m, y) IS DISTINCT FROM -60 OR (m->>'unmatched_out')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [S10 Miete plus Stellplatz]: %', m; END IF;
  -- Cent-Abweichung traegt die Miete
  m := finance.fn_statement_match(b, DATE '2026-10-31', DATE '2026-11-10', jsonb_build_array(pg_temp.ln('2026-11-03', -961, 'DE78000000000000000020')));
  IF pg_temp.hit(m, x) IS DISTINCT FROM -901 OR pg_temp.hit(m, y) IS DISTINCT FROM -60 THEN RAISE EXCEPTION 'FAIL [S10b Abweichung an der Miete]: %', m; END IF;
  -- Miete allein, leichte Erhoehung bzw. deutlich mehr: der Stellplatz bleibt offen
  FOREACH v IN ARRAY ARRAY[900, 930, 940, 955, 975, 1200] LOOP
    m := finance.fn_statement_match(b, DATE '2026-10-31', DATE '2026-11-10', jsonb_build_array(pg_temp.ln('2026-11-03', -v, 'DE78000000000000000020')));
    IF pg_temp.hit(m, x) IS DISTINCT FROM -v OR pg_temp.hit(m, y) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S10c nur Miete %]: %', v, m; END IF;
  END LOOP;
  -- zwei aehnlich hohe Beitraege in einer Abbuchung (ueber 150 % des groesseren); doppelte Abbuchung eines Beitrags bleibt offen
  x := pg_temp.rp(b, -60, '__smk Beitrag Eins__', 'month', 6, DATE '2026-01-06', 'DE02000000000000000030');
  y := pg_temp.rp(b, -50, '__smk Beitrag Zwei__', 'month', 6, DATE '2026-01-06', 'DE02000000000000000030');
  m := finance.fn_statement_match(b, DATE '2026-10-31', DATE '2026-11-10', jsonb_build_array(pg_temp.ln('2026-11-06', -110, 'DE02000000000000000030')));
  IF pg_temp.hit(m, x) IS DISTINCT FROM -60 OR pg_temp.hit(m, y) IS DISTINCT FROM -50 OR (m->>'unmatched_out')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [S10d zwei Beitraege]: %', m; END IF;
  m := finance.fn_statement_match(b, DATE '2026-10-31', DATE '2026-11-10', jsonb_build_array(pg_temp.ln('2026-11-06', -180, 'DE02000000000000000030')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [S10e passt zu keiner Summe]: %', m; END IF;
  -- drei Abos ueber denselben Zahlungsdienst: ein Einkauf knapp daneben hakt keines ab
  PERFORM pg_temp.rp(b, -17.99, '__smk Abo Eins__', 'month', 12, DATE '2026-01-12', 'DE09000000000000000001');
  PERFORM pg_temp.rp(b, -12.99, '__smk Abo Zwei__', 'month', 14, DATE '2026-01-14', 'DE09000000000000000001');
  PERFORM pg_temp.rp(b, -9.99, '__smk Abo Drei__', 'month', 15, DATE '2026-01-15', 'DE09000000000000000001');
  m := finance.fn_statement_match(b, DATE '2026-10-31', DATE '2026-11-10', jsonb_build_array(pg_temp.ln('2026-11-09', -40.50)));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [S10g Zahlungsdienst]: %', m; END IF;
  -- Ausgabe behaelt das Fenster bis 5 Tage nach Auszugsende
  m := finance.fn_statement_match(b, DATE '2026-10-31', DATE '2026-11-27', jsonb_build_array(pg_temp.ln('2026-11-26', -900, 'DE78000000000000000020')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [S10f Ausgabe 7 Tage frueher]: %', m; END IF;
  RAISE NOTICE 'PASS [Sammelzahlung: Ausgaben]';

  -- (S11) von Hand gebuchte Zahlung schlaegt den Termin nach dem Auszugsende (sonst doppelt gebucht)
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = xm;
  m := finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', 2400, 'direction', 'inflow',
         'category', 'other', 'transaction_date', '2026-11-23', 'description', '__smk von Hand__'));
  IF (m->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Handbuchung: %', m; END IF;
  m := finance.fn_statement_match(a, c, DATE '2026-11-24', jsonb_build_array(pg_temp.ln('2026-11-23', 2400)));
  IF jsonb_array_length(m->'matched') <> 1 OR m->'matched'->0->>'kind' IS DISTINCT FROM 'booked' THEN
    RAISE EXCEPTION 'FAIL [S11 Handbuchung vor fruehem Termin]: %', m; END IF;
  -- spaete Export-Zeile: es zaehlt der echte Buchungstag, nicht der auf den Schnitt geschobene
  m := finance.fn_statement_match(a, c, DATE '2026-11-24', jsonb_build_array(pg_temp.ln('2026-11-22', 2450) || '{"booking_date":"2026-11-05"}'::jsonb));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [S11b spaete Zeile]: %', m; END IF;
  RAISE NOTICE 'PASS [frueher Termin: Handbuchung und spaete Zeile]';
END $$;
ROLLBACK;

-- Korrekturen aus "Anpassen": Zeile einer anderen genannten Zahlung, offene Zeile aufteilen, gleiche Namen, Uebertrag; dazu
-- eine Erstattung des Arbeitgebers kurz vor dem naechsten Gehalt.
BEGIN;
CREATE FUNCTION pg_temp.tx(p_d text, p_amt numeric, p_text text, p_iban text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object('date', p_d, 'amount', p_amt, 'counterparty', p_text, 'counterparty_iban', p_iban)) $$;
CREATE FUNCTION pg_temp.hit(p_m jsonb, p_rp int) RETURNS numeric LANGUAGE sql AS $$
  SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_m->'matched') x WHERE (x->>'recurring_payment_id')::int = p_rp $$;
CREATE FUNCTION pg_temp.rp(p_acct int, p_amt numeric, p_name text, p_day int, p_iban text DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE r int;
BEGIN
  r := finance.fn_add_recurring_payment(p_acct, p_amt, p_name, 1::smallint, 'month'::finance.schedule_unit, p_day::smallint,
         make_date(2026, 1, p_day), make_date(2026, 1, p_day), NULL, NULL, NULL);
  IF p_iban IS NOT NULL THEN
    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (r, 'counterparty_iban', p_iban, 'user');
  END IF;
  RETURN r;
END $$;
DO $$
DECLARE
  c CONSTANT date := DATE '2026-10-31';
  e CONSTANT date := DATE '2026-11-30';
  a int; b int; rent int; park int; power int; x1 int; x2 int; m jsonb; l jsonb; txt text;
BEGIN
  a := (finance.fn_create_account('{"name":"__smk_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  b := (finance.fn_create_account('{"name":"__smk_topf__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  -- (K1) zwei Abbuchungen am selben Tag: der Stellplatz gehoert zur Zeile der Miete, in jeder Reihenfolge
  rent  := pg_temp.rp(a, -900, 'Miete', 1, 'DE78000000000000000020');
  park  := pg_temp.rp(a, -45, 'Stellplatz', 1);
  power := pg_temp.rp(a, -85, 'Strom', 1);
  l := jsonb_build_array(pg_temp.tx('2026-11-01', -950, 'Hausverwaltung', 'DE78000000000000000020'), pg_temp.tx('2026-11-01', -85, 'Strom'));
  FOREACH txt IN ARRAY ARRAY['Miete = 900; Stellplatz | 2026-11-01 = 50', 'Stellplatz | 2026-11-01 = 50; Miete = 900'] LOOP
    m := finance.fn_statement_match_corrected(a, c, e, l, jsonb_build_object('payment_corrections', txt));
    IF pg_temp.hit(m, rent) IS DISTINCT FROM -900 OR pg_temp.hit(m, park) IS DISTINCT FROM -50 OR pg_temp.hit(m, power) IS DISTINCT FROM -85 THEN
      RAISE EXCEPTION 'FAIL [K1 Zeile der anderen Zahlung, %]: %', txt, m; END IF;
  END LOOP;
  -- (K2) offene Zeile, die mehrere genannte Zahlungen zusammen ergeben
  x1 := pg_temp.rp(a, -90, 'Musikschule', 15);
  x2 := pg_temp.rp(a, -45, 'Schwimmkurs', 15);
  l := jsonb_build_array(pg_temp.tx('2026-11-16', -150, 'Kursanbieter'));
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Musikschule | 2026-11-16 = 100; Schwimmkurs | 2026-11-16 = 50"}');
  IF pg_temp.hit(m, x1) IS DISTINCT FROM -100 OR pg_temp.hit(m, x2) IS DISTINCT FROM -50 OR (m->>'unmatched_out')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [K2 offene Zeile aufteilen]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Musikschule | 2026-11-16 = 100; Schwimmkurs | 2026-11-16 = 40"}');
  IF m->>'code' IS DISTINCT FROM 'correction_not_possible' THEN RAISE EXCEPTION 'FAIL [K2b Summe passt nicht]: %', m; END IF;
  -- (K3) zwei Zahlungen mit gleichem Namen: die an der genannten Zeile ist gemeint
  x1 := pg_temp.rp(a, -20, 'Zusatzschutz', 3);
  x2 := pg_temp.rp(a, -33, 'Zusatzschutz', 20);
  l := jsonb_build_array(pg_temp.tx('2026-11-03', -20, 'A'), pg_temp.tx('2026-11-20', -33, 'B'));
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Zusatzschutz | 2026-11-03 = 0"}');
  IF pg_temp.hit(m, x1) IS NOT NULL OR pg_temp.hit(m, x2) IS DISTINCT FROM -33 THEN RAISE EXCEPTION 'FAIL [K3 gleicher Name]: %', m; END IF;
  -- (K4) falsch erkannter Uebertrag laesst sich loesen
  x1 := pg_temp.rp(a, -70, 'Sparrate Tagesgeld', 8);
  UPDATE finance.recurring_payments SET target_account_id = b WHERE id = x1;
  l := jsonb_build_array(pg_temp.tx('2026-11-08', -70, 'Baumarkt'));
  IF pg_temp.hit(finance.fn_statement_match(a, c, e, l), x1) IS DISTINCT FROM -70 THEN RAISE EXCEPTION 'SETUP K4'; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Sparrate Tagesgeld = 0"}');
  IF m ? 'code' OR jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [K4 Uebertrag loesen]: %', m; END IF;
  -- (K5) Gehalt am 1.: eine hohe Erstattung am 28.11. ist nicht das Dezember-Gehalt
  x1 := pg_temp.rp(a, 2400, 'Lohn Beispiel', 1, 'DE02000000000000000030');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-02', 2400, 'Beispiel AG', 'DE02000000000000000030'),
         pg_temp.tx('2026-11-28', 4000, 'Beispiel AG', 'DE02000000000000000030')));
  IF pg_temp.hit(m, x1) IS DISTINCT FROM 2400 OR (m->>'unmatched_in')::numeric <> 4000 THEN RAISE EXCEPTION 'FAIL [K5 Erstattung]: %', m; END IF;
  RAISE NOTICE 'PASS [K1-K5 Korrekturen und Erstattung]';
END $$;
DO $$
DECLARE
  c CONSTANT date := DATE '2026-10-31';
  a int; lohn int; bonus int; turn int; m jsonb; l jsonb; txt text;
BEGIN
  a := (finance.fn_create_account('{"name":"__smk_zwei__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  lohn  := pg_temp.rp(a, 2400, 'Lohn Zwei', 28, 'DE02000000000000000030');
  bonus := finance.fn_add_recurring_payment(a, 1200, 'Weihnachtsgeld Zwei', 1::smallint, 'year'::finance.schedule_unit, 28::smallint,
             DATE '2026-11-28', DATE '2026-11-28', NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (bonus, 'counterparty_iban', 'DE02000000000000000030', 'user');
  -- (K6) Erstattung 1500: abgelehnt bleibt die Zeile offen, das Gehalt rueckt nicht nach
  l := jsonb_build_array(pg_temp.tx('2026-11-27', 1500, 'Beispiel AG', 'DE02000000000000000030'));
  IF pg_temp.hit(finance.fn_statement_match(a, c, DATE '2026-11-27', l), bonus) IS DISTINCT FROM 1500 THEN RAISE EXCEPTION 'SETUP K6'; END IF;
  FOREACH txt IN ARRAY ARRAY['Weihnachtsgeld Zwei = 0', 'Weihnachtsgeld Zwei = 0; Lohn Zwei = 0', 'Lohn Zwei = 0; Weihnachtsgeld Zwei = 0',
                             'Lohn Zwei | 2026-11-27 = 0; Weihnachtsgeld Zwei | 2026-11-27 = 0'] LOOP
    m := finance.fn_statement_match_corrected(a, c, DATE '2026-11-27', l, jsonb_build_object('payment_corrections', txt));
    IF m ? 'code' OR jsonb_array_length(m->'matched') <> 0 OR (m->>'unmatched_in')::numeric <> 1500 THEN RAISE EXCEPTION 'FAIL [K6 abgelehnt, %]: %', txt, m; END IF;
  END LOOP;
  -- (K6b) doch das Gehalt: beides genannt, dieselbe Zeile
  m := finance.fn_statement_match_corrected(a, c, DATE '2026-11-27', l, '{"payment_corrections":"Weihnachtsgeld Zwei = 0; Lohn Zwei | 2026-11-27 = 1500"}');
  IF pg_temp.hit(m, lohn) IS DISTINCT FROM 1500 OR pg_temp.hit(m, bonus) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [K6b andere Zahlung]: %', m; END IF;
  -- (K7) dazu das echte Oktober-Gehalt im selben Auszug: eine Korrektur laesst alles nicht Genannte stehen
  l := l || jsonb_build_array(pg_temp.tx('2026-10-28', 2400, 'Beispiel AG', 'DE02000000000000000030'));
  FOREACH txt IN ARRAY ARRAY['Weihnachtsgeld Zwei = 0', 'Weihnachtsgeld Zwei = 0; Lohn Zwei | 2026-11-27 = 0'] LOOP
    m := finance.fn_statement_match_corrected(a, DATE '2026-09-30', DATE '2026-11-27', l, jsonb_build_object('payment_corrections', txt));
    IF pg_temp.hit(m, lohn) IS DISTINCT FROM 2400 OR jsonb_array_length(m->'matched') <> 1 THEN RAISE EXCEPTION 'FAIL [K7 echtes Gehalt bleibt, %]: %', txt, m; END IF;
  END LOOP;
  -- (K7c) an diesem Tag bzw. gar nicht erkannt: melden, nicht still uebergehen
  FOREACH txt IN ARRAY ARRAY['Lohn Zwei | 2026-11-05 = 0', 'Lohn Zwei | 2026-11-27 = 0'] LOOP
    m := finance.fn_statement_match_corrected(a, DATE '2026-09-30', DATE '2026-11-27', l, jsonb_build_object('payment_corrections', txt));
    IF m->>'code' IS DISTINCT FROM 'correction_unknown' THEN RAISE EXCEPTION 'FAIL [K7c nicht erkannt, %]: %', txt, m; END IF;
  END LOOP;
  -- (K8) die Zahlung gehoert zu einer anderen Zeile: beides nennen; sonst nichts buchen und sagen, wo sie noch haengt
  turn := pg_temp.rp(a, -40, 'Turnverein', 10);
  l := jsonb_build_array(pg_temp.tx('2026-11-10', -40, 'Kiosk'), pg_temp.tx('2026-11-12', -47, 'Turnverein'));
  IF pg_temp.hit(finance.fn_statement_match(a, c, DATE '2026-11-27', l), turn) IS DISTINCT FROM -40 THEN RAISE EXCEPTION 'SETUP K8'; END IF;
  FOREACH txt IN ARRAY ARRAY['Turnverein | 2026-11-10 = 0; Turnverein | 2026-11-12 = 47', 'Turnverein = 0; Turnverein | 2026-11-12 = 47',
                             'Turnverein | 2026-11-12 = 47; Turnverein = 0'] LOOP
    m := finance.fn_statement_match_corrected(a, c, DATE '2026-11-27', l, jsonb_build_object('payment_corrections', txt));
    IF pg_temp.hit(m, turn) IS DISTINCT FROM -47 OR m->'unmatched' IS DISTINCT FROM '[1]'::jsonb THEN RAISE EXCEPTION 'FAIL [K8 andere Zeile, %]: %', txt, m; END IF;
  END LOOP;
  FOREACH txt IN ARRAY ARRAY['Turnverein | 2026-11-12 = 47', 'Turnverein = 47'] LOOP
    m := finance.fn_statement_match_corrected(a, c, DATE '2026-11-27', l, jsonb_build_object('payment_corrections', txt));
    IF m->>'code' IS DISTINCT FROM 'correction_not_possible' OR m->>'reason' NOT LIKE (CASE WHEN txt LIKE '%|%' THEN '%Turnverein | 2026-11-10 = 0%' ELSE '%40.00 on 2026-11-10%0 for this date%' END) THEN
      RAISE EXCEPTION 'FAIL [K8b sagt, wo sie haengt, %]: %', txt, m; END IF;
  END LOOP;
  -- (K9) nur der Anteil des Gehalts genannt: der Rest geht nie ueber das Doppelte an eine Zahlung ohne bekannten Absender
  PERFORM finance.fn_add_recurring_payment(a, 300, 'Steuererstattung', 1::smallint, 'year'::finance.schedule_unit, 25::smallint,
             DATE '2026-11-25', DATE '2026-11-25', NULL, NULL, NULL);
  l := jsonb_build_array(pg_temp.tx('2026-11-27', 4000, 'Beispiel AG', 'DE02000000000000000030'));
  m := finance.fn_statement_match_corrected(a, c, DATE '2026-11-28', l, '{"payment_corrections":"Lohn Zwei = 2400; Weihnachtsgeld Zwei = 0"}');
  IF m->>'code' IS DISTINCT FROM 'correction_not_possible' THEN RAISE EXCEPTION 'FAIL [K9 fremde Jahreszahlung]: %', m; END IF;
  -- (K10) Sonderzahlung aehnlich hoch wie das Gehalt: ein Gehalt mit kleinem Zuschlag bleibt Gehalt, die Sonderzahlung allein bleibt sie selbst
  UPDATE finance.recurring_payments SET amount = 2500 WHERE id = bonus;
  m := finance.fn_statement_match(a, c, DATE '2026-11-28', jsonb_build_array(pg_temp.tx('2026-11-27', 2460, 'Beispiel AG', 'DE02000000000000000030')));
  IF pg_temp.hit(m, lohn) IS DISTINCT FROM 2460 OR pg_temp.hit(m, bonus) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [K10 Gehalt mit Zuschlag]: %', m; END IF;
  m := finance.fn_statement_match(a, c, DATE '2026-11-28', jsonb_build_array(pg_temp.tx('2026-11-27', 2500, 'Beispiel AG', 'DE02000000000000000030')));
  IF pg_temp.hit(m, bonus) IS DISTINCT FROM 2500 THEN RAISE EXCEPTION 'FAIL [K10b Sonderzahlung allein]: %', m; END IF;
  -- (K11) Gehalt und Sonderzahlung getrennt am selben Tag, Absender der Sonderzahlung unbekannt: die Zeile mit genau dem Betrag zaehlt
  UPDATE finance.recurring_payments SET amount = 1200 WHERE id = bonus;
  DELETE FROM finance.recurring_payment_keys WHERE recurring_payment_id = bonus;
  l := jsonb_build_array(pg_temp.tx('2026-11-28', 2400, 'Beispiel AG', 'DE02000000000000000030'), pg_temp.tx('2026-11-28', 1600, 'Beispiel AG', 'DE02000000000000000030'));
  FOREACH txt IN ARRAY ARRAY['Weihnachtsgeld Zwei | 2026-11-28 = 1600', 'Weihnachtsgeld Zwei | 2026-11-28 = 1600; Lohn Zwei = 2400',
                             'Lohn Zwei | 2026-11-28 = 2400; Weihnachtsgeld Zwei | 2026-11-28 = 1600'] LOOP
    m := finance.fn_statement_match_corrected(a, c, DATE '2026-11-30', l, jsonb_build_object('payment_corrections', txt));
    IF pg_temp.hit(m, lohn) IS DISTINCT FROM 2400 OR pg_temp.hit(m, bonus) IS DISTINCT FROM 1600 THEN RAISE EXCEPTION 'FAIL [K11 selber Tag, %]: %', txt, m; END IF;
  END LOOP;
  -- (K11b) dieselben Betraege in einer Zeile, daneben eine offene Zeile mit genau 1500: die Aufteilung bleibt in der Zeile des Gehalts
  l := jsonb_build_array(pg_temp.tx('2026-11-28', 4000, 'Beispiel AG', 'DE02000000000000000030'), pg_temp.tx('2026-11-28', 1500, 'Andere GmbH'));
  m := finance.fn_statement_match_corrected(a, c, DATE '2026-11-30', l, '{"payment_corrections":"Lohn Zwei = 2500; Weihnachtsgeld Zwei | 2026-11-28 = 1500"}');
  IF pg_temp.hit(m, lohn) IS DISTINCT FROM 2500 OR pg_temp.hit(m, bonus) IS DISTINCT FROM 1500 OR m->'unmatched' IS DISTINCT FROM '[2]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [K11b in einer Zeile]: %', m; END IF;
  RAISE NOTICE 'PASS [K6-K11 mehrfach anpassen]';
END $$;
DO $$
DECLARE
  c CONSTANT date := DATE '2026-10-31';
  e CONSTANT date := DATE '2026-11-28';
  a int; rent int; park int; power int; x int; y int; m jsonb; l jsonb; l0 jsonb; txt text;
BEGIN
  a := (finance.fn_create_account('{"name":"__smk_drei__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  rent  := pg_temp.rp(a, -900, 'Miete', 1, 'DE02000000000000000040');
  park  := pg_temp.rp(a, -60, 'Stellplatz', 1);
  power := pg_temp.rp(a, -85, 'Strom', 1, 'DE02000000000000000041');
  l := jsonb_build_array(pg_temp.tx('2026-11-01', -950, 'Vermieter', 'DE02000000000000000040'), pg_temp.tx('2026-11-01', -85, 'Stadtwerk', 'DE02000000000000000041'));
  -- (K12) Betrag groesser als die eigene Zeile bzw. Summe passt nicht: nie in eine fremde Zahlung, keine Rueckfrage nach dem Datum
  FOREACH txt IN ARRAY ARRAY['Strom = 95', 'Strom | 2026-11-01 = 95', 'Miete = 920; Stellplatz | 2026-11-01 = 50',
                             'Miete = 920', 'Stellplatz | 2026-11-01 = 50', 'Strom = 80'] LOOP
    m := finance.fn_statement_match_corrected(a, c, e, l, jsonb_build_object('payment_corrections', txt));
    IF m->>'code' IS DISTINCT FROM 'correction_not_possible' THEN RAISE EXCEPTION 'FAIL [K12 passt nicht, %]: %', txt, m; END IF;
  END LOOP;
  -- (K13) zwei Termine im Fenster: nur die genannte Zeile aendert sich, die richtige bleibt
  x := pg_temp.rp(a, -50, 'Taschengeld', 2);
  y := pg_temp.rp(a, -50, 'Taschengeld', 15);
  l := jsonb_build_array(pg_temp.tx('2026-11-02', -50, 'Kind'), pg_temp.tx('2026-11-09', -55, 'Kind'), pg_temp.tx('2026-11-15', -50, 'Baeckerei'));
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Taschengeld | 2026-11-15 = 0; Taschengeld | 2026-11-09 = 55"}');
  IF pg_temp.hit(m, x) IS DISTINCT FROM -50 OR pg_temp.hit(m, y) IS DISTINCT FROM -55 OR m->'unmatched' IS DISTINCT FROM '[3]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [K13 nur die genannte Zeile]: %', m; END IF;
  -- (K14) Nicht-Genanntes bleibt wortgleich stehen, auch wenn eine Zahlung frei wird, die jetzt besser passte
  PERFORM pg_temp.rp(a, -40, 'Turnverein', 10);
  PERFORM pg_temp.rp(a, -40, 'Buecherbus', 10);
  l := jsonb_build_array(pg_temp.tx('2026-11-10', -40, 'Kiosk'), pg_temp.tx('2026-11-01', -85, 'Stadtwerk', 'DE02000000000000000041'));
  l0 := finance.fn_statement_match(a, c, e, l);
  txt := (SELECT h->>'name' FROM jsonb_array_elements(l0->'matched') h WHERE (h->>'line_idx')::int = 1);
  m := finance.fn_statement_match_corrected(a, c, e, l, jsonb_build_object('payment_corrections', txt || ' = 0'));
  IF m->'unmatched' IS DISTINCT FROM '[1]'::jsonb
     OR m->'matched' IS DISTINCT FROM (SELECT jsonb_agg(h) FROM jsonb_array_elements(l0->'matched') h WHERE (h->>'line_idx')::int = 2) THEN
    RAISE EXCEPTION 'FAIL [K14 nichts rueckt nach]: % / %', l0, m; END IF;
  -- (K15) falsch erkannter Uebertrag: keine zweite Zahlung hineinrechnen
  x := pg_temp.rp(a, -70, 'Sparrate Topf', 8);
  UPDATE finance.recurring_payments SET target_account_id = (finance.fn_create_account('{"name":"__smk_topf3__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int WHERE id = x;
  l := jsonb_build_array(pg_temp.tx('2026-11-08', -70, 'Baumarkt'));
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Sparrate Topf = 10; Stellplatz | 2026-11-08 = 60"}');
  IF m->>'code' IS DISTINCT FROM 'correction_not_possible' THEN RAISE EXCEPTION 'FAIL [K15 Uebertrag teilen]: %', m; END IF;
  -- (K12b) der Grund nennt die erkannte Zahlung, an der es scheitert
  l := jsonb_build_array(pg_temp.tx('2026-11-01', -950, 'Vermieter', 'DE02000000000000000040'));
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Miete = 920; Stellplatz | 2026-11-01 = 50"}');
  IF m->>'reason' NOT LIKE '%"Miete" is in the payment of 950.00 on 2026-11-01%' THEN RAISE EXCEPTION 'FAIL [K12b Grund]: %', m; END IF;
  -- (K15b) Uebertrag umhaengen: geht nicht, und der Grund sagt es
  l := jsonb_build_array(pg_temp.tx('2026-11-08', -70, 'Baumarkt'), pg_temp.tx('2026-11-09', -70, 'Bank'));
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Sparrate Topf | 2026-11-08 = 0; Sparrate Topf | 2026-11-09 = 70"}');
  IF m->>'code' IS DISTINCT FROM 'correction_not_possible' OR m->>'reason' NOT LIKE '%only be removed%' THEN RAISE EXCEPTION 'FAIL [K15b Uebertrag umhaengen]: %', m; END IF;
  RAISE NOTICE 'PASS [K12-K15 nur das Genannte]';
END $$;
DO $$
DECLARE
  c CONSTANT date := DATE '2026-09-30';
  e CONSTANT date := DATE '2026-11-28';
  a int; rent int; park int; gar int; fit int; x int; y int; z int; m jsonb; l jsonb; txt text;
BEGIN
  a := (finance.fn_create_account('{"name":"__smk_vier__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  -- (K16) dieselbe Zahlung ist in einem anderen Monat erkannt und eine passende Zeile wurde frei: nach dem Datum fragen
  fit := pg_temp.rp(a, -30, 'Fitnessstudio', 10);
  x := finance.fn_add_recurring_payment(a, -30, 'Jahresbeitrag', 1::smallint, 'year'::finance.schedule_unit, 10::smallint,
         DATE '2026-11-10', DATE '2026-11-10', NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (x, 'counterparty_iban', 'DE02000000000000000040', 'user');
  l := jsonb_build_array(pg_temp.tx('2026-10-10', -30, 'Studio'), pg_temp.tx('2026-11-10', -30, 'Studio', 'DE02000000000000000040'));
  IF pg_temp.hit(finance.fn_statement_match(a, c, e, l), x) IS DISTINCT FROM -30 THEN RAISE EXCEPTION 'SETUP K16'; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Jahresbeitrag = 0; Fitnessstudio = 30"}');
  IF m->>'code' IS DISTINCT FROM 'correction_unknown' OR m->'payment_dates' IS DISTINCT FROM '["2026-10-10", "2026-11-10"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [K16 fragt nach dem Datum]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Jahresbeitrag = 0; Fitnessstudio | 2026-11-10 = 30"}');
  IF pg_temp.hit(m, fit) IS DISTINCT FROM -60 OR pg_temp.hit(m, x) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [K16b mit Datum]: %', m; END IF;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id IN (fit, x);
  -- (K17) Ersatz fuer einen geloesten Teil: nie still in eine fremde Zeile mit gleichem Betrag
  rent := pg_temp.rp(a, 2400, 'Lohn Vier', 3, 'DE02000000000000000041');
  park := finance.fn_add_recurring_payment(a, 1200, 'Weihnachtsgeld Vier', 1::smallint, 'year'::finance.schedule_unit, 3::smallint, DATE '2026-11-03', DATE '2026-11-03', NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (park, 'counterparty_iban', 'DE02000000000000000041', 'user');
  gar  := finance.fn_add_recurring_payment(a, 5000, 'Bonus Vier', 1::smallint, 'year'::finance.schedule_unit, 4::smallint, DATE '2026-11-04', DATE '2026-11-04', NULL, NULL, NULL);
  FOREACH txt IN ARRAY ARRAY['2026-11-03', '2026-11-08'] LOOP
    l := jsonb_build_array(pg_temp.tx('2026-11-03', 4000, 'Beispiel AG', 'DE02000000000000000041'), pg_temp.tx(txt, 1600, 'Verkauf', 'DE02000000000000000042'));
    m := finance.fn_statement_match(a, DATE '2026-10-31', e, l);
    IF pg_temp.hit(m, park) IS DISTINCT FROM 1600 OR m->'unmatched' IS DISTINCT FROM '[2]'::jsonb THEN RAISE EXCEPTION 'SETUP K17: %', m; END IF;
    m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, l, '{"payment_corrections":"Weihnachtsgeld Vier = 0; Bonus Vier = 1600"}');
    IF m->>'code' IS DISTINCT FROM 'correction_unknown' THEN RAISE EXCEPTION 'FAIL [K17 ohne Datum, %]: %', txt, m; END IF;
    m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, l, '{"payment_corrections":"Weihnachtsgeld Vier = 0; Bonus Vier | 2026-11-03 = 1600"}');
    IF (pg_temp.hit(m, rent) IS DISTINCT FROM 2400 OR pg_temp.hit(m, gar) IS DISTINCT FROM 1600 OR m->'unmatched' IS DISTINCT FROM '[2]'::jsonb) THEN
      RAISE EXCEPTION 'FAIL [K17 selber Tag]: %', m; END IF;
  END LOOP;
  -- (K18) zwei gleichnamige Zahlungen am selben Tag: ein Datum hilft nicht, also nicht danach fragen
  PERFORM pg_temp.rp(a, -20, 'Zusatzschutz', 5);
  PERFORM pg_temp.rp(a, -33, 'Zusatzschutz', 5);
  l := jsonb_build_array(pg_temp.tx('2026-11-05', -20, 'A'), pg_temp.tx('2026-11-05', -33, 'B'));
  FOREACH txt IN ARRAY ARRAY['Zusatzschutz = 0', 'Zusatzschutz | 2026-11-05 = 0'] LOOP
    m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, l, jsonb_build_object('payment_corrections', txt));
    IF m->>'code' IS DISTINCT FROM 'correction_not_possible' THEN RAISE EXCEPTION 'FAIL [K18 keine Kreisfrage, %]: %', txt, m; END IF;
  END LOOP;
  -- (K19) zwei unabhaengige Korrekturen in einer Nachricht
  x := pg_temp.rp(a, -40, 'Turnverein', 10);
  y := pg_temp.rp(a, -90, 'Musikschule', 15);
  z := pg_temp.rp(a, -45, 'Schwimmkurs', 15);
  l := jsonb_build_array(pg_temp.tx('2026-11-10', -40, 'Kiosk'), pg_temp.tx('2026-11-12', -47, 'Turnverein'), pg_temp.tx('2026-11-16', -150, 'Kursanbieter'));
  FOREACH txt IN ARRAY ARRAY['Turnverein = 0; Turnverein | 2026-11-12 = 47; Musikschule | 2026-11-16 = 100; Schwimmkurs | 2026-11-16 = 50',
                             'Musikschule | 2026-11-16 = 100; Schwimmkurs | 2026-11-16 = 50; Turnverein | 2026-11-12 = 47; Turnverein | 2026-11-10 = 0'] LOOP
    m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, l, jsonb_build_object('payment_corrections', txt));
    IF pg_temp.hit(m, x) IS DISTINCT FROM -47 OR pg_temp.hit(m, y) IS DISTINCT FROM -100 OR pg_temp.hit(m, z) IS DISTINCT FROM -50 THEN
      RAISE EXCEPTION 'FAIL [K19 zwei Korrekturen, %]: %', txt, m; END IF;
  END LOOP;
  -- (K20) nicht auf der Karte: ohne Datum immer nachfragen, auch wenn nur eine Zahlung passt
  FOREACH txt IN ARRAY ARRAY['Musikschule = 100; Schwimmkurs = 50', 'Turnverein = 0; Turnverein = 47', 'Musikschule = 150'] LOOP
    m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, l, jsonb_build_object('payment_corrections', txt));
    IF m->>'code' IS DISTINCT FROM 'correction_unknown' OR m->>'reason' NOT LIKE '%YYYY-MM-DD%' OR jsonb_array_length(m->'payment_dates') <> 1 THEN
      RAISE EXCEPTION 'FAIL [K20 fragt nach dem Datum, %]: %', txt, m; END IF;
  END LOOP;
  -- (K20b) keine Zahlung des Auszugs passt: genau das sagen statt nach einem Datum zu fragen
  FOREACH txt IN ARRAY ARRAY['Bonus Vier = 77', 'Lohn Vier = 5'] LOOP
    m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, jsonb_build_array(pg_temp.tx('2026-11-20', -30, 'Laden Beispiel')), jsonb_build_object('payment_corrections', txt));
    IF m->>'code' IS DISTINCT FROM 'correction_unknown' OR m->>'reason' NOT LIKE '%not on this statement%' OR m->>'reason' LIKE '%name the date of the payment%'
       OR m->'payment_dates' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [K20b nicht auf dem Auszug, %]: %', txt, m; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [K16-K20 nicht raten]';
END $$;
DO $$
DECLARE
  c CONSTANT date := DATE '2026-09-30';
  e CONSTANT date := DATE '2026-11-28';
  a int; rent int; park int; gar int; turn int; x int; y int; m jsonb; l jsonb; txt text;
BEGIN
  a := (finance.fn_create_account('{"name":"__smk_fuenf__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  rent := pg_temp.rp(a, -900, 'Miete', 3, 'DE02000000000000000041');
  park := pg_temp.rp(a, -60, 'Stellplatz', 3, 'DE02000000000000000041');
  gar  := pg_temp.rp(a, -60, 'Garage', 3, 'DE02000000000000000043');
  turn := pg_temp.rp(a, -40, 'Turnverein', 12, 'DE02000000000000000044');
  -- (K21) die Zahlung steht unveraendert in einem anderen Monat: nicht still annehmen, sondern nach dem Datum fragen
  l := jsonb_build_array(pg_temp.tx('2026-10-03', -60, 'Garagenhof', 'DE02000000000000000043'), pg_temp.tx('2026-11-03', -960, 'Vermieter', 'DE02000000000000000041'));
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Stellplatz = 0; Garage = 60"}');
  IF m->>'code' IS DISTINCT FROM 'correction_unknown' OR m->'payment_dates' IS DISTINCT FROM '["2026-10-03", "2026-11-03"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [K21 freier Teil]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Stellplatz = 0; Garage | 2026-11-03 = 60"}');
  IF pg_temp.hit(m, rent) IS DISTINCT FROM -900 OR pg_temp.hit(m, gar) IS DISTINCT FROM -120 OR pg_temp.hit(m, park) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [K21b mit Datum]: %', m; END IF;
  l := jsonb_build_array(pg_temp.tx('2026-10-12', -47, 'Turnverein', 'DE02000000000000000044'), pg_temp.tx('2026-11-12', -47, 'TV Muster'));
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Turnverein = 47"}');
  IF m->>'code' IS DISTINCT FROM 'correction_unknown' OR m->'payment_dates' IS DISTINCT FROM '["2026-10-12", "2026-11-12"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [K21c offene Zeile]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, c, e, l, '{"payment_corrections":"Turnverein | 2026-11-12 = 47"}');
  IF pg_temp.hit(m, turn) IS DISTINCT FROM -94 THEN RAISE EXCEPTION 'FAIL [K21d mit Datum]: %', m; END IF;
  -- (K22) die Angabe aendert nichts: sagen statt still weitermachen
  l := jsonb_build_array(pg_temp.tx('2026-11-12', -47, 'Turnverein', 'DE02000000000000000044'));
  FOREACH txt IN ARRAY ARRAY['Turnverein = 47', 'Turnverein | 2026-11-12 = 47'] LOOP
    m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, l, jsonb_build_object('payment_corrections', txt));
    IF m->>'code' IS DISTINCT FROM 'correction_not_possible' OR m->>'reason' NOT LIKE '%change nothing%' THEN
      RAISE EXCEPTION 'FAIL [K22 aendert nichts, %]: %', txt, m; END IF;
  END LOOP;
  -- (K23) Rest in einer erkannten Zahlung zieht keine Zahlung eines anderen Tages an
  x := pg_temp.rp(a, -90, 'Musikschule', 8);
  y := pg_temp.rp(a, -45, 'Schwimmkurs', 8);
  l := jsonb_build_array(pg_temp.tx('2026-11-03', -960, 'Vermieter', 'DE02000000000000000041'), pg_temp.tx('2026-11-08', -150, 'Kursanbieter'));
  m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, l, '{"payment_corrections":"Stellplatz = 50; Musikschule = 100; Schwimmkurs = 50"}');
  IF m->>'code' IS DISTINCT FROM 'correction_unknown' THEN RAISE EXCEPTION 'FAIL [K23 ohne Datum]: %', m; END IF;
  m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, l,
         '{"payment_corrections":"Stellplatz = 50; Musikschule | 2026-11-08 = 100; Schwimmkurs | 2026-11-08 = 50"}');
  IF pg_temp.hit(m, rent) IS DISTINCT FROM -910 OR pg_temp.hit(m, park) IS DISTINCT FROM -50 OR pg_temp.hit(m, x) IS DISTINCT FROM -100
     OR pg_temp.hit(m, y) IS DISTINCT FROM -50 THEN RAISE EXCEPTION 'FAIL [K23b mit Datum]: %', m; END IF;
  -- (K23c) beide am selben Tag wie die Miete: mehrdeutig, also ablehnen statt waehlen
  l := jsonb_build_array(pg_temp.tx('2026-11-03', -960, 'Vermieter', 'DE02000000000000000041'), pg_temp.tx('2026-11-03', -150, 'Kursanbieter'));
  m := finance.fn_statement_match_corrected(a, DATE '2026-10-31', e, l,
         '{"payment_corrections":"Stellplatz = 50; Musikschule | 2026-11-03 = 100; Schwimmkurs | 2026-11-03 = 50"}');
  IF m->>'code' IS DISTINCT FROM 'correction_not_possible' THEN RAISE EXCEPTION 'FAIL [K23c selber Tag]: %', m; END IF;
  RAISE NOTICE 'PASS [K21-K23 Datum entscheidet]';
END $$;
ROLLBACK;

-- Stufe F: geaenderter Betrag ohne bekannten Absender, erkannt am Namen im Buchungstext und am Termin; nur eindeutig.
BEGIN;
CREATE FUNCTION pg_temp.tx(p_d text, p_amt numeric, p_text text, p_iban text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object('date', p_d, 'amount', p_amt, 'counterparty', p_text, 'counterparty_iban', p_iban, 'purpose', 'Abbuchung')) $$;
CREATE FUNCTION pg_temp.hit(p_m jsonb, p_rp int) RETURNS numeric LANGUAGE sql AS $$
  SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_m->'matched') x WHERE (x->>'recurring_payment_id')::int = p_rp $$;
DO $$
DECLARE
  c CONSTANT date := DATE '2026-10-31';
  e CONSTANT date := DATE '2026-11-30';
  a int; g int; m jsonb;
BEGIN
  a := (finance.fn_create_account('{"name":"__smk_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  g := finance.fn_add_recurring_payment(a, -40, 'Beitrag Turnverein', 1::smallint, 'month'::finance.schedule_unit, 10::smallint,
         DATE '2026-01-10', DATE '2026-01-10', NULL, NULL, NULL);
  -- (N1) 47,20 statt 40 (18 % mehr), Name im Text, drei Tage nach dem Termin
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-13', -47.20, 'TURNVEREIN Muster eV', 'DE78000000000000000020')));
  IF pg_temp.hit(m, g) IS DISTINCT FROM -47.20 OR m->'matched'->0->>'stage' IS DISTINCT FROM 'F' OR (m->'matched'->0->>'expected')::numeric IS DISTINCT FROM -40
     OR m->'matched'->0->>'learn_iban' IS NOT NULL OR (m->>'unmatched_out')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [N1 Name und Termin]: %', m; END IF;
  -- (N2) Grenzen: 30 % ja, darueber nein; ausserhalb des Termins nein; nur ein Allerweltswort nein; Wortmitte nein; Eingang nein
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-10', -52, 'Turnverein')));
  IF pg_temp.hit(m, g) IS DISTINCT FROM -52 THEN RAISE EXCEPTION 'FAIL [N2 30 Prozent]: %', m; END IF;
  FOR m IN SELECT finance.fn_statement_match(a, c, e, jsonb_build_array(l)) FROM (VALUES
      (pg_temp.tx('2026-11-10', -52.01, 'Turnverein')), (pg_temp.tx('2026-11-21', -47, 'Turnverein')), (pg_temp.tx('2026-11-10', -47, 'Beitrag Kegelclub')),
      (pg_temp.tx('2026-11-10', -47, 'Altturnverein')), (pg_temp.tx('2026-11-10', 47, 'Turnverein'))) v(l) LOOP
    IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N2b kein Treffer erwartet]: %', m; END IF;
  END LOOP;
  -- (N3) zwei passende Zeilen: nicht raten; steht der Planbetrag auf einer, gilt diese
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-10', -47, 'Turnverein'), pg_temp.tx('2026-11-12', -35, 'Turnverein Fest')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N3 zwei Zeilen]: %', m; END IF;
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-10', -40, 'Turnverein'), pg_temp.tx('2026-11-12', -35, 'Turnverein Fest')));
  IF pg_temp.hit(m, g) IS DISTINCT FROM -40 THEN RAISE EXCEPTION 'FAIL [N3b Planbetrag geht vor]: %', m; END IF;
  -- (N4) Korrektur: gehoert nicht dazu
  m := finance.fn_statement_match_corrected(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-10', -47, 'Turnverein')), '{"payment_corrections":"Beitrag Turnverein = 0"}');
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N4 Korrektur 0]: %', m; END IF;
  -- (N5) zwei Monate in einem Auszug: je Zeile der naechste Termin
  m := finance.fn_statement_match(a, DATE '2026-09-30', e, jsonb_build_array(pg_temp.tx('2026-10-12', -47, 'Turnverein'), pg_temp.tx('2026-11-11', -47, 'Turnverein')));
  IF pg_temp.hit(m, g) IS DISTINCT FROM -94 THEN RAISE EXCEPTION 'FAIL [N5 zwei Monate]: %', m; END IF;
  -- (N6) die Zahlung kennt schon einen anderen Absender
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (g, 'counterparty_iban', 'DE02000000000000000030', 'user');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-10', -47, 'Turnverein', 'DE78000000000000000020')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N6 anderer Absender]: %', m; END IF;
  -- (N7) zwei Rechnungen desselben Versorgers: auch die mit unpassendem Betrag zaehlt, also offen
  g := finance.fn_add_recurring_payment(a, -85, 'Strom Stadtwerke [Haus]', 1::smallint, 'month'::finance.schedule_unit, 5::smallint,
         DATE '2026-01-05', DATE '2026-01-05', NULL, NULL, NULL);
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', -120, 'Stadtwerke Strom'), pg_temp.tx('2026-11-05', -70, 'Stadtwerke Wasser')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N7 Versorger]: %', m; END IF;
  -- (N8) nachgereichte Export-Zeile: es zaehlt der echte Buchungstag, nicht das Zeilendatum
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-01', -92, 'Stadtwerke') || '{"booking_date":"2026-10-20"}'));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N8 echter Buchungstag]: %', m; END IF;
  -- (N8b) die Zahlung kennt ein anderes Mandat
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (g, 'sepa_mandate', 'DE98ZZZ09999999999|STROM-1', 'user');
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-05', -95, 'Stadtwerke') || '{"creditor_id":"DE98ZZZ09999999999","mandate_ref":"GAS-7"}'));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N8b anderes Mandat]: %', m; END IF;
  -- (N9) Einnahme: allein erkannt; ist daneben eine Sonderzahlung offen, bleibt die Zeile offen
  g := finance.fn_add_recurring_payment(a, 2400, 'Lohn Musterwerk', 1::smallint, 'month'::finance.schedule_unit, 25::smallint,
         DATE '2026-01-25', DATE '2026-01-25', NULL, NULL, NULL);
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-25', 3100, 'Musterwerk AG')));
  IF pg_temp.hit(m, g) IS DISTINCT FROM 3100 THEN RAISE EXCEPTION 'FAIL [N9 Einnahme]: %', m; END IF;
  PERFORM finance.fn_add_recurring_payment(a, 700, 'Weihnachtsgeld', 1::smallint, 'year'::finance.schedule_unit, 15::smallint,
         DATE '2026-11-15', DATE '2026-11-15', NULL, NULL, NULL);
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-25', 3100, 'Musterwerk AG')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N9b Sonderzahlung offen]: %', m; END IF;
  -- (N10) Sammelkonto eines Anbieters: das klaert die Prepare als Uebertrag
  PERFORM finance.fn_add_recurring_payment(a, -100, 'Bondora Sparen', 1::smallint, 'month'::finance.schedule_unit, 20::smallint,
         DATE '2026-01-20', DATE '2026-01-20', NULL, NULL, NULL);
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-20', -120, 'Bondora AS')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N10 Anbieter-Sammelkonto]: %', m; END IF;
  -- (N11) Zusatzkosten kurz vor dem naechsten Termin: die echte Abbuchung steht erst im naechsten Auszug
  g := finance.fn_add_recurring_payment(a, -30, 'Fitnessstudio Muster', 1::smallint, 'month'::finance.schedule_unit, 1::smallint,
         DATE '2026-01-01', DATE '2026-01-01', NULL, NULL, NULL);
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-02', -30, 'Fitnessstudio'), pg_temp.tx('2026-11-27', -35, 'Fitnessstudio Kurs')));
  IF pg_temp.hit(m, g) IS DISTINCT FROM -30 THEN RAISE EXCEPTION 'FAIL [N11 naechster Termin]: %', m; END IF;
  -- (N12) "Versicherung" allein erkennt keine Zahlung
  PERFORM finance.fn_add_recurring_payment(a, -80, 'Kfz-Versicherung', 1::smallint, 'month'::finance.schedule_unit, 28::smallint,
         DATE '2026-01-28', DATE '2026-01-28', NULL, NULL, NULL);
  m := finance.fn_statement_match(a, c, e, jsonb_build_array(pg_temp.tx('2026-11-27', -75, 'Muster Versicherung AG')));
  IF jsonb_array_length(m->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [N12 Versicherung]: %', m; END IF;
  RAISE NOTICE 'PASS [Stufe F: Name und Termin]';
END $$;
ROLLBACK;

-- Stufe T: der Treffer ist ein eigenes Konto -> neben dem Namen der Anzeigename; ein Dauerauftrag ist kein Konto.
BEGIN;
DO $$
DECLARE
  t date := CURRENT_DATE; v_acc int; v_z int; v_m jsonb; v_hit jsonb;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"__sml_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_z := (finance.fn_create_account('{"name":"__sml_ziel__","account_type":"cash","currency":"EUR","account_number":"SML-ZIEL"}'::jsonb)->>'account_id')::int;
  UPDATE finance.accounts SET emoji = '🐷' WHERE id = v_z;
  PERFORM finance.fn_add_recurring_payment(v_acc, -100, '__sml Stromabschlag__', 1::smallint, 'month'::finance.schedule_unit,
            NULL::smallint, t - 25, t - 25, NULL, NULL, NULL);
  v_m := finance.fn_statement_match(v_acc, t - 30, t, jsonb_build_array(
           jsonb_build_object('date', (t - 25)::text, 'amount', -100, 'counterparty', 'Stromabschlag'),
           jsonb_build_object('date', (t - 20)::text, 'amount', -40, 'counterparty', 'Ich', 'counterparty_iban', 'SML-ZIEL')));
  SELECT x INTO v_hit FROM jsonb_array_elements(v_m->'matched') x WHERE x->>'stage' = 'T';
  IF v_hit->>'name' IS DISTINCT FROM '__sml_ziel__' OR v_hit->>'label' IS DISTINCT FROM '🐷 __sml_ziel__' THEN
    RAISE EXCEPTION 'FAIL [T Zeichen]: %', v_m; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_m->'matched') x WHERE x->>'kind' = 'recurring' AND x ? 'label') THEN
    RAISE EXCEPTION 'FAIL [kein Label an Nicht-Konten]: %', v_m; END IF;
  RAISE NOTICE 'PASS [Stufe T traegt den Anzeigenamen]';
END $$;
ROLLBACK;

-- Steuer: Nachzahlung und Vorauszahlung haben dasselbe Mandat. Endet der Auszug dazwischen, gewinnt der centgenaue Betrag vor
-- dem Mandat (sonst gaelte die Vorauszahlung als bezahlt). Bei anderen Zahlungen bleibt das Mandat der staerkere Beleg.
BEGIN;
CREATE FUNCTION pg_temp.tx(p_d text, p_amt numeric, p_mandate text DEFAULT 'STEUER-1') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('date', p_d, 'amount', p_amt, 'counterparty', 'Finanzamt Musterstadt', 'purpose', 'Lastschrift',
                            'creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', p_mandate) $$;
CREATE FUNCTION pg_temp.hit(p_m jsonb, p_rp int) RETURNS numeric LANGUAGE sql AS $$
  SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_m->'matched') x WHERE (x->>'recurring_payment_id')::int = p_rp $$;
DO $$
DECLARE
  c CONSTANT date := DATE '2026-11-30';
  a int; pre int; back int; phone int; t int; m jsonb;
BEGIN
  a := (finance.fn_create_account('{"name":"__stx_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  pre := finance.fn_add_recurring_payment(a, -500, 'Steuer-Vorauszahlung', 3::smallint, 'month'::finance.schedule_unit, 10::smallint,
           DATE '2026-03-10', DATE '2026-12-01', NULL, NULL, NULL);
  back := finance.fn_add_recurring_payment(a, -612.40, 'Steuernachzahlung 2025', 1::smallint, 'year'::finance.schedule_unit, NULL::smallint,
           DATE '2026-12-04', DATE '2026-12-04', DATE '2026-12-05', 'active', NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (pre, 'sepa_mandate', 'DE98ZZZ09999999999|STEUER-1', 'user');
  INSERT INTO finance.tax_assessments (kind, tax_year, assessment_date, assessed_total, paid_total, refunded_total)
  VALUES ('income_tax', 2025, '2026-10-28', 1612.40, 1000, 0) RETURNING id INTO t;
  INSERT INTO finance.tax_assessment_payments VALUES (t, back);

  -- (X20) Auszug bis 07.12.: nur die Nachzahlung ist abgebucht
  m := finance.fn_statement_match(a, c, DATE '2026-12-07', jsonb_build_array(pg_temp.tx('2026-12-04', -612.40)));
  IF pg_temp.hit(m, back) IS DISTINCT FROM -612.40 OR pg_temp.hit(m, pre) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [X20 Nachzahlung]: %', m; END IF;
  -- (X21) naechster Auszug: die Vorauszahlung findet ihren Termin
  m := finance.fn_statement_match(a, DATE '2026-12-07', DATE '2026-12-31', jsonb_build_array(pg_temp.tx('2026-12-10', -500)));
  IF pg_temp.hit(m, pre) IS DISTINCT FROM -500 THEN RAISE EXCEPTION 'FAIL [X21 Vorauszahlung]: %', m; END IF;
  -- (X22) beide im selben Auszug
  m := finance.fn_statement_match(a, c, DATE '2026-12-31', jsonb_build_array(pg_temp.tx('2026-12-04', -612.40), pg_temp.tx('2026-12-10', -500)));
  IF pg_temp.hit(m, back) IS DISTINCT FROM -612.40 OR pg_temp.hit(m, pre) IS DISTINCT FROM -500 THEN RAISE EXCEPTION 'FAIL [X22 beide]: %', m; END IF;
  -- (X23) ohne passende Nachzahlung zaehlt das Mandat weiter, auch bei geaendertem Betrag
  m := finance.fn_statement_match(a, c, DATE '2026-12-31', jsonb_build_array(pg_temp.tx('2026-12-10', -530)));
  IF pg_temp.hit(m, pre) IS DISTINCT FROM -530 OR m->'matched'->0->>'stage' IS DISTINCT FROM 'A' THEN RAISE EXCEPTION 'FAIL [X23 Mandat]: %', m; END IF;
  -- (X24) von Hand gebuchte Nachzahlung: weder doppelt noch als Vorauszahlung
  INSERT INTO finance.transactions (account_id, transaction_date, amount, category, description) VALUES (a, '2026-12-04', -612.40, 'other', 'Steuer von Hand');
  m := finance.fn_statement_match(a, c, DATE '2026-12-07', jsonb_build_array(pg_temp.tx('2026-12-04', -612.40)));
  IF pg_temp.hit(m, pre) IS NOT NULL OR pg_temp.hit(m, back) IS NOT NULL OR m->'matched'->0->>'kind' IS DISTINCT FROM 'booked' THEN
    RAISE EXCEPTION 'FAIL [X24 Handbuchung]: %', m; END IF;
  DELETE FROM finance.transactions WHERE account_id = a;
  -- (X27) die einmalige Nachzahlung lernt kein Mandat, die Vorauszahlung schon
  DELETE FROM finance.recurring_payment_keys WHERE recurring_payment_id = pre;
  m := finance.fn_statement_match(a, c, DATE '2026-12-07', jsonb_build_array(pg_temp.tx('2026-12-04', -612.40)));
  IF pg_temp.hit(m, back) IS DISTINCT FROM -612.40 OR m->'matched'->0->>'learn_mandate' IS NOT NULL THEN RAISE EXCEPTION 'FAIL [X27a]: %', m; END IF;
  m := finance.fn_statement_match(a, DATE '2026-12-07', DATE '2026-12-31', jsonb_build_array(pg_temp.tx('2026-12-10', -500)));
  IF m->'matched'->0->>'learn_mandate' IS NULL THEN RAISE EXCEPTION 'FAIL [X27b]: %', m; END IF;
  -- (X25) ein fremdes Mandat gewinnt gegen einen zufaellig gleichen Steuerbetrag
  phone := finance.fn_add_recurring_payment(a, -600, 'Werkstattrate', 1::smallint, 'month'::finance.schedule_unit, 5::smallint,
             DATE '2026-01-05', DATE '2026-12-01', NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (phone, 'sepa_mandate', 'DE98ZZZ09999999999|WERK-1', 'user');
  m := finance.fn_statement_match(a, c, DATE '2026-12-07', jsonb_build_array(pg_temp.tx('2026-12-04', -612.40, 'WERK-1')));
  IF pg_temp.hit(m, phone) IS DISTINCT FROM -612.40 OR pg_temp.hit(m, back) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [X25 fremdes Mandat]: %', m; END IF;
  -- (X28) Grundsteuer und Kfz-Steuer haben verschiedene Empfaenger: das Mandat zaehlt mehr als ein zufaellig gleicher Betrag
  t := finance.fn_add_recurring_payment(a, -120, 'Grundsteuer', 3::smallint, 'month'::finance.schedule_unit, 15::smallint,
         DATE '2026-03-15', DATE '2026-12-01', NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (t, 'sepa_mandate', 'DE98ZZZ09999999999|GRUND-1', 'user');
  PERFORM finance.fn_add_recurring_payment(a, -132, 'Kfz-Steuer', 1::smallint, 'year'::finance.schedule_unit, 14::smallint,
         DATE '2025-12-14', DATE '2026-12-01', NULL, NULL, NULL);
  m := finance.fn_statement_match(a, DATE '2026-12-07', DATE '2026-12-31', jsonb_build_array(pg_temp.tx('2026-12-15', -132, 'GRUND-1')));
  IF pg_temp.hit(m, t) IS DISTINCT FROM -132 THEN RAISE EXCEPTION 'FAIL [X28 Grundsteuer]: %', m; END IF;
  -- (X26) von Hand gebucht und nie geplant (Bescheid erst nach dem Buchen eingelesen)
  INSERT INTO finance.transactions (account_id, transaction_date, amount, category, description) VALUES (a, '2026-12-04', -612.40, 'other', 'Steuer von Hand');
  DELETE FROM finance.recurring_payments WHERE id IN (back, phone);
  m := finance.fn_statement_match(a, c, DATE '2026-12-07', jsonb_build_array(pg_temp.tx('2026-12-04', -612.40)));
  IF pg_temp.hit(m, pre) IS NOT NULL OR m->'matched'->0->>'kind' IS DISTINCT FROM 'booked' THEN RAISE EXCEPTION 'FAIL [X26 nur Handbuchung]: %', m; END IF;
  RAISE NOTICE 'PASS [Steuer: Cent vor Mandat]';
END $$;

-- Zwei Abos mit gleichem Betrag, die Tage vertauscht: der Name entscheidet vor dem naeheren Tag, sonst lernt jedes den Absender des
-- anderen. Ohne Namen im Auszug bleibt die Zuordnung geraten: beide sind abgehakt, gelernt wird nichts.
DO $$
DECLARE a int; film int; ton int; m jsonb; k text;
  v_l jsonb := jsonb_build_array(
    jsonb_build_object('date', '2026-11-10', 'amount', -9.99, 'counterparty', 'Tonwerk GmbH', 'counterparty_iban', 'DE09000000000000000001', 'purpose', 'Abo'),
    jsonb_build_object('date', '2026-11-12', 'amount', -9.99, 'counterparty', 'Filmkiste AG', 'counterparty_iban', 'DE68000000000000000006', 'purpose', 'Abo'));
BEGIN
  a := (finance.fn_create_account('{"name":"__sab_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  film := finance.fn_add_recurring_payment(a, -9.99, 'Filmkiste', 1::smallint, 'month'::finance.schedule_unit, 10::smallint, DATE '2026-11-10', DATE '2026-11-01', NULL, NULL, NULL);
  ton  := finance.fn_add_recurring_payment(a, -9.99, 'Tonwerk', 1::smallint, 'month'::finance.schedule_unit, 12::smallint, DATE '2026-11-12', DATE '2026-11-01', NULL, NULL, NULL);
  m := finance.fn_statement_match(a, DATE '2026-10-31', DATE '2026-11-30', v_l);
  SELECT string_agg((e->>'line_idx') || ':' || CASE (e->>'recurring_payment_id')::int WHEN film THEN 'film' WHEN ton THEN 'ton' END || ':' || right(COALESCE(e->>'learn_iban', '-'), 2), ' ' ORDER BY e->>'line_idx')
  INTO k FROM jsonb_array_elements(m->'matched') e;
  IF k IS DISTINCT FROM '1:ton:01 2:film:06' THEN RAISE EXCEPTION 'FAIL [X29 Name vor Tag]: %', m; END IF;
  m := finance.fn_statement_match(a, DATE '2026-10-31', DATE '2026-11-30',
         jsonb_set(jsonb_set(v_l, '{0,counterparty}', '"Zahldienst Nord"'), '{1,counterparty}', '"Zahldienst Sued"'));
  IF jsonb_array_length(m->'matched') <> 2 OR EXISTS (SELECT 1 FROM jsonb_array_elements(m->'matched') e WHERE e->>'learn_iban' IS NOT NULL) THEN
    RAISE EXCEPTION 'FAIL [X30 geraten, nichts gelernt]: %', m; END IF;
  -- nur ein Abo kommt in Frage: der Absender wird wie bisher gelernt
  DELETE FROM finance.recurring_payments WHERE id = ton;
  m := finance.fn_statement_match(a, DATE '2026-10-31', DATE '2026-11-30', jsonb_build_array(v_l->0));
  IF m->'matched'->0->>'learn_iban' IS DISTINCT FROM 'DE09000000000000000001' THEN RAISE EXCEPTION 'FAIL [X31 eindeutig]: %', m; END IF;
  RAISE NOTICE 'PASS [X29-X31 gleiche Betraege]';
END $$;
-- Von Hand gebuchte Sondertilgung oder Abloesung (Kreditzahlung ohne Rate): die Zeile der Bank ist dieselbe Zahlung, keine Ausgabe
DO $$
DECLARE t DATE := CURRENT_DATE; v_acc INT; v_loan INT; r JSONB; m JSONB; v_tx INT; v_kto INT;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"Abbuchungskonto Tilgung","account_type":"cash"}'::jsonb)->>'account_id')::int;
  r := finance.fn_create_loan(jsonb_build_object('name', '__sm_kredit__', 'lender', 'Beispielbank', 'current_balance', 5000, 'interest_rate', 3,
         'debit_account_id', v_acc, 'monthly_annuity', 200, 'first_payment_date', (t + 20)::text));
  v_loan := (r->>'loan_id')::int; v_kto := (r->>'loan_account_id')::int;
  IF v_loan IS NULL THEN RAISE EXCEPTION 'SETUP FAIL [Kredit]: %', r; END IF;
  r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_loan, 'loan_account_id', v_kto, 'debit_account_id', v_acc, 'payment_amount', 1000, 'principal_amount', 1000, 'payment_date', t::text));
  v_tx := (r->>'loan_payment_tx_id')::int;
  IF v_tx IS NULL THEN RAISE EXCEPTION 'SETUP FAIL [Sondertilgung]: %', r; END IF;
  m := finance.fn_statement_match(v_acc, t - 30, t + 1, jsonb_build_array(
         jsonb_build_object('date', (t + 1)::text, 'amount', -1000, 'counterparty', 'Beispielbank', 'purpose', 'Sondertilgung')));
  IF (m->'matched'->0->>'transaction_id')::int IS DISTINCT FROM v_tx OR m->'matched'->0->>'kind' IS DISTINCT FROM 'booked'
     OR m->'matched'->0->>'name' IS DISTINCT FROM '__sm_kredit__' THEN
    RAISE EXCEPTION 'FAIL [Sondertilgung schon gebucht]: %', m; END IF;
  r := finance.fn_settle_loan(jsonb_build_object('loan_name', '__sm_kredit__', 'debit_account_id', v_acc, 'settlement_date', t::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [Abloesung]: %', r; END IF;
  SELECT id INTO v_tx FROM finance.transactions WHERE loan_id = v_loan AND account_id = v_acc AND category = 'settlement';
  m := finance.fn_statement_match(v_acc, t - 30, t + 1, jsonb_build_array(jsonb_build_object('date', t::text,
         'amount', (SELECT amount FROM finance.transactions WHERE id = v_tx), 'counterparty', 'Beispielbank')));
  IF v_tx IS NULL OR (m->'matched'->0->>'transaction_id')::int IS DISTINCT FROM v_tx THEN
    RAISE EXCEPTION 'FAIL [Abloesung schon gebucht]: % | %', v_tx, m; END IF;
  RAISE NOTICE 'PASS [Sondertilgung und Abloesung von Hand gebucht]';
END $$;
ROLLBACK;
