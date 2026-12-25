-- tests/db/finance/test_fn_import_tax_assessment.sql
-- Steuerbescheid und Vorauszahlungsbescheid uebernehmen: Zahlen pruefen, Zahlungen einplanen, vorhandene erkennen,
-- doppelte und geaenderte Bescheide. Alle Personen, Betraege und Bescheide sind erfunden; as_of macht die Tage fest.
-- Jeder Fall rollt sich selbst zurueck; am Ende stehen alle Fehlschlaege in einer Meldung.
BEGIN;

-- Fehlschlaege sammelt eine plpgsql-Variable: sie ueberlebt das Zurueckrollen je Fall, eine Einstellung oder Tabelle nicht.
CREATE FUNCTION pg_temp.chk(p_ok boolean, p_msg text) RETURNS text LANGUAGE sql AS $$
  SELECT CASE WHEN p_ok IS TRUE THEN '' ELSE E'\n' || left(p_msg, 900) END $$;
-- offene Termine der Ausgaben eines Kontos als Text: 2027-06-10:330.00, ...
CREATE FUNCTION pg_temp.due(p_acc int, p_from date, p_until date) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(o.due_date || ':' || abs(r.amount), ', ' ORDER BY o.due_date, abs(r.amount)), '')
  FROM finance.fn_recurring_due_open(p_from, p_until) o JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
  WHERE r.account_id = p_acc AND NOT finance.fn_tax_refund_expected(r.id) $$;
CREATE FUNCTION pg_temp.imp(p jsonb) RETURNS jsonb LANGUAGE sql AS $$ SELECT finance.fn_import_tax_assessment(p) $$;
-- Steuerbescheid: Steuer, bezahlt, erstattet, Ergebnis (+ Nachzahlung, - Erstattung)
CREATE FUNCTION pg_temp.inc(p_date text, p_year int, p_tax numeric, p_paid numeric, p_refunded numeric, p_result numeric, p_due text DEFAULT NULL)
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('recipients', '["Alex Lindner","Kim Lindner"]'::jsonb, 'assessment_date', p_date, 'as_of', '2027-03-20',
    'account_name', '__tx Giro',
    'income_tax', jsonb_build_object('tax_year', p_year, 'assessed', jsonb_build_object('total', p_tax), 'paid', jsonb_build_array(p_paid),
      'refunded', p_refunded, 'result_amount', abs(p_result),
      'result_kind', CASE WHEN p_result > 0 THEN 'pay' WHEN p_result < 0 THEN 'refund' ELSE 'zero' END, 'due_date', p_due, 'direct_debit', 'no')) $$;
CREATE FUNCTION pg_temp.pre(p_date text, p_dates jsonb, p_from text, p_amount numeric) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('recipients', '["Alex Lindner","Kim Lindner"]'::jsonb, 'assessment_date', p_date, 'as_of', '2027-03-20',
    'prepayment', jsonb_build_object('dates', p_dates, 'ongoing',
      CASE WHEN p_from IS NULL THEN NULL ELSE jsonb_build_object('from_date', p_from, 'total', p_amount) END, 'direct_debit', 'no')) $$;

DO $$
DECLARE
  v jsonb; w jsonb; v_giro int; v_two int; v_rp int; v_rp2 int; n int; c text; f text := '';
  d3 jsonb := '[{"date":"2027-06-10","total":330},{"date":"2027-09-10","total":330},{"date":"2027-12-10","total":330}]';
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'test fixture', NULL, 'lazy', 'x', '{}'::jsonb) ON CONFLICT (name) DO NOTHING;
  UPDATE agent.core_contexts SET metadata = jsonb_build_object('managed_by','agent','protected',true,'render_fn','fn_household_context',
    'facts', jsonb_build_object('persons', jsonb_build_array(
      jsonb_build_object('person_id','__tx_alex','first_name','Alex','last_name','Lindner','role','owner','birth_date','1984-02-03','telegram_user_id',7720001),
      jsonb_build_object('person_id','__tx_kim','first_name','Kim','last_name','Lindner','role','partner','birth_date','1985-04-05','telegram_user_id',7720002))))
  WHERE name = 'family';
  UPDATE finance.accounts SET status = 'closed' WHERE status = 'active' AND account_type = 'cash';
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__tx Giro', 'cash', 'EUR', 'active') RETURNING id INTO v_giro;

  -- [1] Nachzahlung: 9.892 - 8.650 = 1.242, faellig zum gedruckten Tag, Einmalzahlung, Einspruchsfrist
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12'));
    f := f || pg_temp.chk((v->>'ok')::boolean, '1 ok: ' || v::text);
    f := f || pg_temp.chk((v->>'balance')::numeric = 1242 AND v->>'objection_deadline' = '2027-04-12', '1 Zahlen: ' || v::text);
    v_rp := (v->'payments'->0->>'recurring_payment_id')::int;
    f := f || pg_temp.chk(finance.fn_recurring_is_single(v_rp), '1 Einmalzahlung');
    f := f || pg_temp.chk(pg_temp.due(v_giro, '2027-01-01', '2029-12-31') = '2027-04-12:1242.00', '1 Termin: ' || pg_temp.due(v_giro, '2027-01-01', '2029-12-31'));
    f := f || pg_temp.chk((SELECT person_id IS NULL AND assessed_total = 9892 AND paid_total = 8650 AND balance = 1242 AND due_date = '2027-04-12'
                         FROM finance.tax_assessments WHERE id = (v->>'tax_assessment_id')::int), '1 gespeichert');
    -- [1b] derselbe Bescheid noch einmal zaehlt nicht doppelt
    w := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12'));
    f := f || pg_temp.chk(w->>'code' = 'already_imported', '1b doppelt: ' || w::text);
    -- [1c] der Nutzer hat die Zahlung geloescht: der Bescheid plant sie wieder ein
    DELETE FROM finance.recurring_payments WHERE id = v_rp;
    w := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12'));
    f := f || pg_temp.chk((w->>'ok')::boolean AND pg_temp.due(v_giro, '2027-01-01', '2029-12-31') = '2027-04-12:1242.00', '1c wieder geplant: ' || w::text);
    -- [1d] Lesefehler berichtigt: gleiche Kennung, andere Zahlen -> eine Zahlung, nicht zwei
    w := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8640, 0, 1252, '2027-04-12'));
    SELECT count(*) INTO n FROM finance.tax_assessments WHERE tax_year = 2025;
    f := f || pg_temp.chk((w->>'ok')::boolean AND n = 1 AND pg_temp.due(v_giro, '2027-01-01', '2029-12-31') = '2027-04-12:1252.00', '1d berichtigt: ' || w::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [2] Zahlen passen nicht zusammen: nichts geschrieben, gerechneter Wert im Grund
  v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1224, '2027-04-12'));
  f := f || pg_temp.chk(v->>'code' = 'numbers_mismatch' AND v->>'reason' LIKE '%1242.00%' AND v->>'reason' LIKE '%1224.00%', '2 Abweichung: ' || v::text);
  -- [2b] Erstattung als Nachzahlung gelesen (Vorzeichen)
  v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 6120, 7000, 460, 420));
  f := f || pg_temp.chk(v->>'code' = 'numbers_mismatch', '2b Vorzeichen: ' || v::text);
  -- [2c] Spalten eines Termins ergeben nicht die gedruckte Summe
  v := pg_temp.imp(pg_temp.pre('2027-03-08', '[{"date":"2027-06-10","parts":[300,20],"total":330}]', NULL, NULL));
  f := f || pg_temp.chk(v->>'code' = 'numbers_mismatch', '2c Spalten: ' || v::text);
  -- [2d] Steuer fehlt
  v := pg_temp.imp(jsonb_set(pg_temp.inc('2027-03-08', 2025, 1, 1, 0, 0), '{income_tax,assessed}', '{}'));
  f := f || pg_temp.chk(v->>'code' = 'incomplete', '2d unvollstaendig: ' || v::text);
  f := f || pg_temp.chk(NOT EXISTS (SELECT 1 FROM finance.tax_assessments), '2 nichts geschrieben');

  -- [3] geaenderter Bescheid mit Erstattung: 6.120 - 7.000 + 460 = -420; zaehlt in keiner Vorschau
  BEGIN
    PERFORM pg_temp.imp(pg_temp.inc('2027-03-01', 2024, 6540, 6000, 0, 540, '2027-04-05'));
    v := pg_temp.imp(pg_temp.inc('2027-03-15', 2024, 6120, 7000, 460, -420));
    f := f || pg_temp.chk((v->>'ok')::boolean AND (v->>'balance')::numeric = -420 AND v->>'replaces' = '2027-03-01', '3 geaendert: ' || v::text);
    f := f || pg_temp.chk(pg_temp.due(v_giro, '2027-01-01', '2029-12-31') = '', '3 alte Nachzahlung weg: ' || pg_temp.due(v_giro, '2027-01-01', '2029-12-31'));
    f := f || pg_temp.chk((SELECT amount = 420 AND finance.fn_tax_refund_expected(id) FROM finance.recurring_payments
                         WHERE id = (v->'payments'->0->>'recurring_payment_id')::int), '3 erwartete Erstattung');
    f := f || pg_temp.chk(NOT EXISTS (SELECT 1 FROM finance.fn_account_planned_flows(v_giro, '2027-01-01', '2029-12-31')), '3 Vorschau unveraendert');
    -- [3b] der aeltere kommt noch einmal
    w := pg_temp.imp(pg_temp.inc('2027-03-01', 2024, 6540, 6000, 0, 540, '2027-04-05'));
    f := f || pg_temp.chk(w->>'code' = 'newer_exists', '3b aelter: ' || w::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [3c] alte Nachzahlung faellig, aber noch nicht bezahlt: der neue Bescheid ersetzt sie; enthaelt er sie als bezahlt,
  --      bleibt sie offen, bis der Auszug sie abhakt
  BEGIN
    PERFORM pg_temp.imp(pg_temp.inc('2027-02-08', 2024, 5000, 4160, 0, 840, '2027-03-15') || '{"as_of":"2027-02-10"}');
    v := pg_temp.imp(pg_temp.inc('2027-03-16', 2024, 4760, 4160, 0, 600, '2027-04-20'));
    c := pg_temp.due(v_giro, '2027-01-01', '2029-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-04-20:600.00', '3c unbezahlt: ' || c || v::text);
    v := pg_temp.imp(pg_temp.inc('2027-03-17', 2024, 5100, 4760, 0, 340, '2027-04-21'));
    c := pg_temp.due(v_giro, '2027-01-01', '2029-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-04-21:340.00', '3c kuenftig: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;
  BEGIN
    PERFORM pg_temp.imp(pg_temp.inc('2027-02-08', 2024, 5000, 4160, 0, 840, '2027-03-15') || '{"as_of":"2027-02-10"}');
    v := pg_temp.imp(pg_temp.inc('2027-03-16', 2024, 5300, 5000, 0, 300, '2027-04-20'));
    c := pg_temp.due(v_giro, '2027-01-01', '2029-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-03-15:840.00, 2027-04-20:300.00', '3c schon enthalten: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [4] Vorauszahlungen neu: drei Termine und ab Folgejahr
  BEGIN
    v := pg_temp.imp(pg_temp.pre('2027-03-08', d3, '2028-03-10', 250));
    f := f || pg_temp.chk((v->>'ok')::boolean, '4 ok: ' || v::text);
    c := pg_temp.due(v_giro, '2027-01-01', '2028-06-30');
    f := f || pg_temp.chk(c = '2027-06-10:330.00, 2027-09-10:330.00, 2027-12-10:330.00, 2028-03-10:250.00, 2028-06-10:250.00', '4 Termine: ' || c);
    f := f || pg_temp.chk((SELECT count(DISTINCT finance.fn_recurring_lineage_head(recurring_payment_id)) = 1 FROM finance.tax_assessment_payments), '4 eine Kette');
    w := pg_temp.imp(pg_temp.pre('2027-03-08', d3, '2028-03-10', 250));
    f := f || pg_temp.chk(w->>'code' = 'already_imported', '4 doppelt: ' || w::text);
    -- [4b] neuer Bescheid ab dem Beginn der Kette (350 statt 330)
    v := pg_temp.imp(pg_temp.pre('2027-03-16', replace(d3::text, '330', '350')::jsonb, '2028-03-10', 250));
    c := pg_temp.due(v_giro, '2027-01-01', '2028-03-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-06-10:350.00, 2027-09-10:350.00, 2027-12-10:350.00, 2028-03-10:250.00', '4b ab Beginn: ' || c || v::text);
    -- [4c] ab September anders: Juni bleibt, die geplante Aenderung ab Maerz 2028 faellt weg
    v := pg_temp.imp(pg_temp.pre('2027-03-17', '[{"date":"2027-06-10","total":350},{"date":"2027-09-10","total":400},{"date":"2027-12-10","total":400}]', '2028-03-10', 400));
    c := pg_temp.due(v_giro, '2027-01-01', '2028-06-30');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-06-10:350.00, 2027-09-10:400.00, 2027-12-10:400.00, 2028-03-10:400.00, 2028-06-10:400.00', '4c dazwischen: ' || c || v::text);
    -- [4d] 0 EUR ab September beendet, Juni bleibt faellig
    v := pg_temp.imp(pg_temp.pre('2027-03-18', '[{"date":"2027-06-10","total":350},{"date":"2027-09-10","total":0},{"date":"2027-12-10","total":0}]', '2028-03-10', 0));
    c := pg_temp.due(v_giro, '2027-01-01', '2029-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-06-10:350.00', '4d null: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [5] vorhandene Dauerauftraege (einmal 2027, vierteljaehrlich ab 2028): gleich -> nichts doppelt
  BEGIN
    v_rp := finance.fn_add_recurring_payment(v_giro, -330, 'Einkommensteuer Vorauszahlung Dezember', 1::smallint, 'year', NULL, '2027-12-10', '2027-12-10', '2027-12-11', 'active', NULL);
    v_rp2 := finance.fn_add_recurring_payment(v_giro, -250, 'Einkommensteuer Vorauszahlung', 3::smallint, 'month', 10::smallint, '2028-03-10', '2028-03-10', NULL, 'active', NULL);
    PERFORM finance.fn_add_recurring_payment(v_giro, -90, 'Umsatzsteuer Vorauszahlung', 3::smallint, 'month', 10::smallint, '2027-06-10', '2027-06-10', NULL, 'active', NULL);
    v := pg_temp.imp(pg_temp.pre('2027-03-08', '[{"date":"2027-12-10","total":330}]', '2028-03-10', 250));
    c := pg_temp.due(v_giro, '2027-12-01', '2028-03-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-12-10:90.00, 2027-12-10:330.00, 2028-03-10:90.00, 2028-03-10:250.00', '5 gleich: ' || c || v::text);
    f := f || pg_temp.chk((SELECT count(*) = 2 FROM finance.tax_assessment_payments WHERE recurring_payment_id IN (v_rp, v_rp2)), '5 verknuepft');
    -- [5b] anderer Betrag ab 2028: nur der vierteljaehrliche wird ersetzt, seine Kette lebt weiter
    v := pg_temp.imp(pg_temp.pre('2027-03-16', '[{"date":"2027-12-10","total":330}]', '2028-03-10', 280));
    c := pg_temp.due(v_giro, '2027-12-01', '2028-03-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-12-10:90.00, 2027-12-10:330.00, 2028-03-10:90.00, 2028-03-10:280.00', '5b ersetzt: ' || c || v::text);
    f := f || pg_temp.chk(finance.fn_recurring_lineage_head(v_rp2) <> v_rp2 AND finance.fn_recurring_is_single(v_rp), '5b Kette und Einmalzahlung');
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [5c] anderer Buchungstag im selben Monat: gleicher Betrag -> nichts doppelt; anderer Betrag -> der Juni zaehlt einmal
  BEGIN
    v_rp := finance.fn_add_recurring_payment(v_giro, -500, 'Einkommensteuer', 3::smallint, 'month', 1::smallint, '2027-06-01', '2027-06-01', NULL, 'active', NULL);
    v := pg_temp.imp(pg_temp.pre('2027-03-08', '[{"date":"2027-06-10","total":500}]', '2027-09-10', 500));
    c := pg_temp.due(v_giro, '2027-06-01', '2027-09-30');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-06-01:500.00, 2027-09-01:500.00', '5c gleicher Betrag: ' || c || v::text);
    v := pg_temp.imp(pg_temp.pre('2027-03-09', '[{"date":"2027-06-10","total":600}]', '2027-09-10', 600));
    c := pg_temp.due(v_giro, '2027-06-01', '2027-09-30');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-06-10:600.00, 2027-09-10:600.00', '5c anderer Betrag: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;
  -- [5d] Nachzahlung und eigene Ruecklage tragen aehnliche Namen und bleiben unberuehrt
  BEGIN
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__tx Zweit', 'cash', 'EUR', 'active') RETURNING id INTO v_two;
    PERFORM finance.fn_add_recurring_payment(v_giro, -840, 'Einkommensteuer Nachzahlung 2025', 1::smallint, 'year', NULL, '2027-06-11', '2027-06-11', '2027-06-12', 'active', NULL);
    v_rp := finance.fn_add_recurring_payment(v_giro, -70, 'Steuer-Vorauszahlung Topf', 3::smallint, 'month', 10::smallint, '2027-06-10', '2027-06-10', NULL, 'active', NULL);
    UPDATE finance.recurring_payments SET target_account_id = v_two WHERE id = v_rp;
    v := pg_temp.imp(pg_temp.pre('2027-03-08', '[{"date":"2027-06-10","total":500}]', '2027-09-10', 500) || '{"account_name":"__tx Giro"}');
    c := pg_temp.due(v_giro, '2027-06-01', '2027-06-30');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-06-10:70.00, 2027-06-10:500.00, 2027-06-11:840.00', '5d fremde: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;
  -- [5e] zwei Vorauszahlungsbescheide vom selben Tag: nachtraeglich fuer das alte Jahr und laufend, beide gelten
  BEGIN
    PERFORM pg_temp.imp(pg_temp.pre('2027-03-08', '[{"date":"2027-04-12","total":900}]', NULL, NULL));
    v := pg_temp.imp(pg_temp.pre('2027-03-08', d3, '2028-03-10', 250));
    c := pg_temp.due(v_giro, '2027-01-01', '2028-03-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-04-12:900.00, 2027-06-10:330.00, 2027-09-10:330.00, 2027-12-10:330.00, 2028-03-10:250.00', '5e beide: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [6] zwei Dauerauftraege mit demselben Termin (zwei Partner): Rueckfrage; mit Auswahl nur der genannte
  BEGIN
    v_rp := finance.fn_add_recurring_payment(v_giro, -400, 'Steuer-Vorauszahlung Alex', 3::smallint, 'month', 10::smallint, '2027-06-10', '2027-06-10', NULL, 'active', NULL);
    v_rp2 := finance.fn_add_recurring_payment(v_giro, -200, 'Steuer-Vorauszahlung Kim', 3::smallint, 'month', 10::smallint, '2027-06-10', '2027-06-10', NULL, 'active', NULL);
    w := jsonb_set(pg_temp.pre('2027-03-08', '[{"date":"2027-06-10","total":250}]', '2027-09-10', 250), '{recipients}', '["Kim Lindner"]');
    v := pg_temp.imp(w);
    f := f || pg_temp.chk(v->>'code' = 'several_prepayments' AND jsonb_array_length(v->'candidates') = 2, '6 Rueckfrage: ' || v::text);
    v := pg_temp.imp(w || '{"replace_payment":"Steuer-Vorauszahlung Kim"}');
    c := pg_temp.due(v_giro, '2027-06-01', '2027-06-30');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-06-10:250.00, 2027-06-10:400.00', '6 Auswahl: ' || c || v::text);
    f := f || pg_temp.chk((SELECT person_id = '__tx_kim' FROM finance.tax_assessments WHERE id = (v->>'tax_assessment_id')::int), '6 Einzelperson');
    -- [6b] Alex danach: Kims verknuepfte Zahlung steht nicht mehr zur Wahl
    v := pg_temp.imp(jsonb_set(pg_temp.pre('2027-03-09', '[{"date":"2027-06-10","total":410}]', '2027-09-10', 410), '{recipients}', '["Alex Lindner"]'));
    c := pg_temp.due(v_giro, '2027-06-01', '2027-06-30');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-06-10:250.00, 2027-06-10:410.00', '6b zweite Person: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [7] von Hand eingetragene Nachzahlung wird verknuepft, nicht verdoppelt
  BEGIN
    v_rp := finance.fn_add_recurring_payment(v_giro, -1242, 'Finanzamt Nachzahlung', 1::smallint, 'year', NULL, '2027-04-10', '2027-04-10', '2027-04-11', 'active', NULL);
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12'));
    c := pg_temp.due(v_giro, '2027-01-01', '2029-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-04-10:1242.00' AND (v->'payments'->0->>'recurring_payment_id')::int = v_rp, '7 von Hand: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [7b] schon selbst gebucht: nichts planen, die Karte sagt es
  BEGIN
    INSERT INTO finance.transactions (account_id, transaction_date, amount, category, description) VALUES (v_giro, '2027-03-15', -1242, 'other', 'Ueberweisung');
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-22'));
    c := pg_temp.due(v_giro, '2027-01-01', '2029-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '' AND v->'card_lines' @> '[{"value":"finance.note.tax_payment_settled"}]', '7b gebucht: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [8] faellig vor zwei Tagen: nach dem letzten Abgleich noch planbar, davor steckt sie im Kontostand
  BEGIN
    UPDATE finance.accounts SET last_reconciled_at = '2027-02-28', last_reconciled_balance = 2000 WHERE id = v_giro;
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18'));
    c := pg_temp.due(v_giro, '2027-01-01', '2029-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-03-18:1242.00', '8 nach Abgleich: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;
  BEGIN
    UPDATE finance.accounts SET last_reconciled_at = '2027-03-19', last_reconciled_balance = 2000 WHERE id = v_giro;
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18'));
    c := pg_temp.due(v_giro, '2027-01-01', '2029-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '' AND v->'card_lines' @> '[{"value":"finance.note.tax_payment_assumed"}]', '8b vor Abgleich: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [8c] Konto mit Startstand nach dem Zahltag: die Zahlung steckt im Startstand
  BEGIN
    UPDATE finance.accounts SET opening_balance_date = '2027-03-19' WHERE id = v_giro;
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18'));
    c := pg_temp.due(v_giro, '2027-01-01', '2029-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '', '8c Startstand: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [9] Konto: zwei Girokonten -> Rueckfrage; Erstattung ohne Konto -> keine Frage, nichts geplant
  BEGIN
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__tx Zweit', 'cash', 'EUR', 'active') RETURNING id INTO v_two;
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12') - 'account_name');
    f := f || pg_temp.chk(v->>'code' = 'account_required' AND jsonb_array_length(v->'candidates') = 2, '9 Konto fehlt: ' || v::text);
    v := pg_temp.imp(pg_temp.inc('2027-03-15', 2024, 6120, 7000, 460, -420) - 'account_name');
    f := f || pg_temp.chk((v->>'ok')::boolean AND jsonb_array_length(v->'payments') = 0, '9 Erstattung ohne Konto: ' || v::text);
    v := pg_temp.imp(pg_temp.pre('2027-03-08', d3, NULL, NULL) || '{"account_name":"__tx Zweit"}');
    f := f || pg_temp.chk((v->>'ok')::boolean AND pg_temp.due(v_two, '2027-01-01', '2029-12-31') <> '', '9 genanntes Konto: ' || v::text);
    -- das Konto der vorhandenen Steuerzahlung gilt danach ohne Nennung
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12') - 'account_name');
    f := f || pg_temp.chk((v->>'ok')::boolean AND pg_temp.due(v_two, '2027-04-01', '2027-04-30') = '2027-04-12:1242.00', '9 Konto uebernommen: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [10] unbekannte Person -> Rueckfrage; Nutzer nennt sie
  BEGIN
    w := jsonb_set(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12'), '{recipients}', '["A. L."]');
    v := pg_temp.imp(w);
    f := f || pg_temp.chk(v->>'code' = 'person_unclear', '10 unklar: ' || v::text);
    v := pg_temp.imp(w || '{"person":"Kim"}');
    f := f || pg_temp.chk((SELECT person_id = '__tx_kim' FROM finance.tax_assessments WHERE id = (v->>'tax_assessment_id')::int), '10 genannt: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [11] Karte und Schreiben: der Probelauf schreibt nichts; Tipp nach Mitternacht nimmt den Stichtag der Karte;
  --      hat sich dazwischen etwas geaendert, wird nichts geschrieben
  BEGIN
    w := pg_temp.pre('2027-03-08', d3, '2028-03-10', 250);
    v := core.fn_dry_run('finance.fn_import_tax_assessment(jsonb)'::regprocedure, w);
    f := f || pg_temp.chk((v->>'ok')::boolean AND v->'effective'->>'as_of' = '2027-03-20' AND NOT EXISTS (SELECT 1 FROM finance.tax_assessments), '11 Probelauf: ' || v::text);
    SELECT string_agg(l->'value'->>'value' || ' ' || (l->'value'->'params'->'date'->>'value') || ' ' || (l->'value'->'params'->'amount'->>'value'), ', ') INTO c
      FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'kind' = 'raw';
    f := f || pg_temp.chk(c = 'finance.tax.term 2027-06-10 330.00, finance.tax.term 2027-09-10 330.00, finance.tax.term 2027-12-10 330.00, finance.tax.term_from 2028-03-10 250.00', '11 Terminzeilen: ' || c);
    PERFORM finance.fn_add_recurring_payment(v_giro, -330, 'Steuer-Vorauszahlung', 3::smallint, 'month', 10::smallint, '2027-06-10', '2027-06-10', NULL, 'active', NULL);
    v := pg_temp.imp(w || (v->'effective'));
    f := f || pg_temp.chk(v->>'code' = 'stale_preview' AND NOT EXISTS (SELECT 1 FROM finance.tax_assessments), '11 geaendert: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [12] Kennnummern: auch wenn das Lese-Modell sie mitschickt, stehen sie nirgends
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12')
         || '{"tax_id":"12345678901","tax_number":"11/222/33333","iban":"DE51000000000000000021"}');
    f := f || pg_temp.chk((v->>'ok')::boolean
      AND NOT EXISTS (SELECT 1 FROM finance.tax_assessments t WHERE to_jsonb(t)::text ~ '12345678901|11/222/33333|DE5100')
      AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments r WHERE to_jsonb(r)::text ~ '12345678901|11/222/33333|DE5100')
      AND NOT EXISTS (SELECT 1 FROM finance.recurring_payment_keys k WHERE k.key_value LIKE 'DE5100%'), '12 Kennnummern: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [13] Bescheid mit beidem in einem Dokument; schon gebuchter Termin bleibt; nach dem letzten gedruckten Termin laeuft der alte Plan weiter
  BEGIN
    v_rp := finance.fn_add_recurring_payment(v_giro, -280, 'Einkommensteuer-Vorauszahlung', 3::smallint, 'month', 10::smallint, '2027-03-10', '2027-03-10', NULL, 'active', NULL);
    INSERT INTO finance.transactions (account_id, transaction_date, amount, category, recurring_payment_id, recurring_due_date, description)
      VALUES (v_giro, '2027-03-10', -280, 'other', v_rp, '2027-03-10', '__tx');
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12')
         || jsonb_build_object('prepayment', jsonb_build_object('dates', '[{"date":"2027-03-10","total":330}]'::jsonb || d3)));
    c := pg_temp.due(v_giro, '2027-01-01', '2028-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-04-12:1242.00, 2027-06-10:330.00, 2027-09-10:330.00, 2027-12-10:330.00, 2028-03-10:280.00, 2028-06-10:280.00, 2028-09-10:280.00, 2028-12-10:280.00', '13 beides: ' || c || v::text);
    f := f || pg_temp.chk(v->>'card_lines' LIKE '%prepay_rest%' AND v->>'tell_user' LIKE '%says nothing after 2027-12-10%' AND v->>'tell_user' LIKE '%from 2028-03-10 on 280.00 EUR%', '13 danach: ' || v::text);
    f := f || pg_temp.chk((SELECT count(*) = 2 FROM finance.tax_assessments), '13 zwei Bescheide');
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [14] Luecke: der Bescheid nennt erst "ab Maerz 2028", fuer die drei Termine 2027 davor wurde nichts gelesen -> Hinweis mit den
  --      Terminen. Ein Termin im naechsten Monat ist gesetzlich nicht mehr zu aendern und zaehlt nicht als Luecke.
  BEGIN
    v := pg_temp.imp(pg_temp.pre('2027-03-08', '[]', '2028-03-10', 250) || '{"account_name":"__tx Giro"}');
    SELECT string_agg(l->>'value' || ' ' || (l->'params'->'from'->>'value') || ' ' || (l->'params'->'until'->>'value'), ', ') INTO c
      FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'value' LIKE '%prepay_gap%';
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = 'finance.note.tax_prepay_gap 2027-06-10 2027-12-10', '14 Luecke: ' || COALESCE(c, 'kein Hinweis') || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;
  BEGIN
    v := pg_temp.imp(pg_temp.pre('2027-03-08', d3, '2028-03-10', 250));
    w := pg_temp.imp(pg_temp.pre('2027-03-09', '[]', '2027-06-10', 250) || '{"as_of":"2027-05-20"}');
    f := f || pg_temp.chk((v->>'ok')::boolean AND (w->>'ok')::boolean AND (v->>'card_lines') || (w->>'card_lines') NOT LIKE '%prepay_gap%', '14b keine Luecke: ' || v::text || w::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [15] tell_user = der ganze Sachverhalt fuer die Antwort: wer zahlt, alle Termine (auch der unveraenderte Juni), Ersatz, Frist
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12'));
    f := f || pg_temp.chk(v->>'tell_user' LIKE '%must transfer 1242.00 EUR themselves by 2027-04-12%' AND v->>'tell_user' LIKE '%Objection possible until 2027-04-12%', '15 selbst ueberweisen: ' || v::text);
    w := pg_temp.inc('2027-03-10', 2025, 9892, 8750, 0, 1142, '2027-04-14');
    v := pg_temp.imp(jsonb_set(w, '{income_tax,direct_debit}', '"unknown"'));
    f := f || pg_temp.chk(v->>'tell_user' LIKE '%does not say who pays%' AND v->>'tell_user' LIKE '%replaces the assessment dated 2027-03-08%', '15 unklar, ersetzt: ' || v::text);
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2026, 6120, 6540, 0, -420));
    f := f || pg_temp.chk(v->>'tell_user' LIKE '%gets 420.00 EUR back%' AND v->>'tell_user' LIKE '%in no forecast%' AND v->>'tell_user' NOT LIKE '%2027-03-12%', '15 Erstattung: ' || v::text);
    PERFORM pg_temp.imp(pg_temp.pre('2027-03-08', d3, '2028-03-10', 330));
    v := pg_temp.imp(jsonb_set(pg_temp.pre('2027-03-09', '[{"date":"2027-06-10","total":330},{"date":"2027-09-10","total":400},{"date":"2027-12-10","total":400}]', '2028-03-10', 250), '{prepayment,direct_debit}', '"yes"'));
    f := f || pg_temp.chk(v->>'tell_user' LIKE '%2027-06-10 330.00 EUR, 2027-09-10 400.00 EUR, 2027-12-10 400.00 EUR, from 2028-03-10 on 250.00 EUR every 3 months%'
      AND v->>'tell_user' LIKE '%tax office collects%', '15 alle Termine: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [16] Erstattung ohne Konto gespeichert, spaeter wird ein Steuerkonto bekannt: derselbe Bescheid bringt keine zweite Karte
  BEGIN
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__tx Zweit', 'cash', 'EUR', 'active');
    w := pg_temp.inc('2027-03-08', 2025, 6120, 6540, 0, -420) - 'account_name';
    v := pg_temp.imp(w);
    PERFORM pg_temp.imp(pg_temp.pre('2027-03-08', d3, '2028-03-10', 250) || '{"account_name":"__tx Giro"}');
    f := f || pg_temp.chk((v->>'ok')::boolean AND pg_temp.imp(w)->>'code' = 'already_imported', '16 zweite Karte: ' || pg_temp.imp(w)::text);
    f := f || pg_temp.chk((pg_temp.imp(w || '{"account_name":"__tx Giro"}')->>'ok')::boolean, '16 mit Konto wird die Erstattung eingeplant');
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [17] "mit Soli und Kirchensteuer" steht nur an der Steuer, wenn wirklich mehr als eine Spalte belegt ist
  BEGIN
    w := pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12');
    v := pg_temp.imp(jsonb_set(w, '{income_tax,assessed}', '{"parts":[9892,0],"total":9892}'));
    f := f || pg_temp.chk((v->>'ok')::boolean AND v->>'card_lines' NOT LIKE '%assessed_all%', '17 nur Einkommensteuer: ' || v::text);
    v := pg_temp.imp(jsonb_set(w, '{income_tax,assessed}', '{"parts":[9500,0,392],"total":9892}') || '{"assessment_date":"2027-03-07","person":"Alex"}');
    f := f || pg_temp.chk((v->>'ok')::boolean AND v->>'card_lines' LIKE '%assessed_all%', '17 mit Kirchensteuer: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [18] Luecke mittendrin: Juni und September fehlen zwischen Maerz und Dezember; tell_user nennt sie und behauptet keine volle Liste
  BEGIN
    v := pg_temp.imp(pg_temp.pre('2027-03-08', '[{"date":"2027-06-10","total":330},{"date":"2028-03-10","total":330}]', '2028-06-10', 250) || '{"account_name":"__tx Giro"}');
    SELECT string_agg((l->'params'->'from'->>'value') || ' ' || (l->'params'->'until'->>'value'), ', ') INTO c
      FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'value' LIKE '%prepay_gap%';
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-09-10 2027-12-10', '18 Luecke mittendrin: ' || COALESCE(c, 'kein Hinweis') || v::text);
    f := f || pg_temp.chk(v->>'tell_user' LIKE '%from 2027-09-10 to 2027-12-10%' AND v->>'tell_user' NOT LIKE '%complete list%', '18 tell_user: ' || (v->>'tell_user'));
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [18b] ohne "ab"-Zeile und ohne alten Plan endet der Plan mit dem letzten Termin: kein "gilt bis zum naechsten Bescheid"
  BEGIN
    v := pg_temp.imp(pg_temp.pre('2027-03-09', d3, NULL, NULL) || '{"account_name":"__tx Giro"}');
    f := f || pg_temp.chk((v->>'ok')::boolean AND v->>'card_lines' NOT LIKE '%prepay_until%' AND v->>'card_lines' NOT LIKE '%prepay_gap%', '18b Plan endet: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [19] geaenderter Bescheid ohne offene alte Zahlung: weder Karte noch tell_user behaupten, dass eine endet
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 9892, 0, 0));
    v := pg_temp.imp(pg_temp.inc('2027-03-10', 2025, 9992, 9892, 0, 100, '2027-04-14'));
    f := f || pg_temp.chk(v->>'tell_user' LIKE '%replaces the assessment dated 2027-03-08.%' AND v->>'card_lines' NOT LIKE '%note.tax_replaced%', '19 nichts endet: ' || v::text);
    v := pg_temp.imp(pg_temp.inc('2027-03-11', 2025, 9993, 9892, 0, 101, '2027-04-15'));
    f := f || pg_temp.chk(v->>'tell_user' LIKE '%2027-03-10, what was still planned from it is removed.%' AND v->>'card_lines' LIKE '%note.tax_replaced%', '19 endet: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [20] ueberfaellig und unklar, wer zahlt: erst nachsehen, sonst zahlte der Nutzer nach einer Abbuchung doppelt
  BEGIN
    w := pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18');
    v := pg_temp.imp(jsonb_set(w, '{income_tax,direct_debit}', '"unknown"'));
    f := f || pg_temp.chk(v->>'card_lines' LIKE '%tax_pay_overdue_unknown%' AND v->>'tell_user' LIKE '%already left the account%', '20 ueberfaellig: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [21] genanntes Fremdwaehrungs-Konto: Rueckfrage statt Euro-Betrag in fremder Waehrung
  BEGIN
    INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2) ON CONFLICT (code) DO NOTHING;
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__tx Dollar', 'cash', 'USD', 'active');
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12') || '{"account_name":"__tx Dollar"}');
    f := f || pg_temp.chk(v->>'code' = 'account_required' AND v->>'reason' LIKE '%EUR%' AND NOT EXISTS (SELECT 1 FROM finance.tax_assessments), '21 Fremdwaehrung: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [22] eingeplante Nachzahlung ist gebucht, derselbe Bescheid kommt noch einmal: keine zweite Zahlung
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18') || '{"as_of":"2027-03-01"}');
    INSERT INTO finance.transactions (account_id, transaction_date, amount, category, recurring_payment_id, recurring_due_date, description)
      VALUES (v_giro, '2027-03-18', -1242, 'other', (v->'payments'->0->>'recurring_payment_id')::int, '2027-03-18', '__tx');
    w := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18'));
    f := f || pg_temp.chk(w->>'code' = 'already_imported' AND pg_temp.due(v_giro, '2027-01-01', '2029-12-31') = '', '22 gebucht: ' || w::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [23] "ab"-Termin liegt ueber zwei Jahre zurueck und gilt noch: die naechsten Termine werden geplant
  BEGIN
    v := pg_temp.imp(pg_temp.pre('2024-02-08', '[]', '2024-03-10', 250) || '{"account_name":"__tx Giro"}');
    c := pg_temp.due(v_giro, '2027-03-20', '2027-12-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-06-10:250.00, 2027-09-10:250.00, 2027-12-10:250.00' AND v->>'card_lines' NOT LIKE '%prepay_same%', '23 alt und gueltig: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;
  -- [23b] alle gedruckten Termine sind vorbei: nichts geplant, und es heisst nicht "schon so eingeplant"
  BEGIN
    v := pg_temp.imp(pg_temp.pre('2026-02-08', '[{"date":"2026-09-10","total":250},{"date":"2026-12-10","total":250}]', NULL, NULL) || '{"account_name":"__tx Giro"}');
    f := f || pg_temp.chk((v->>'ok')::boolean AND jsonb_array_length(v->'payments') = 0 AND v->>'card_lines' LIKE '%prepay_past%' AND v->>'card_lines' NOT LIKE '%prepay_same%'
      AND v->>'tell_user' LIKE '%all in the past%' AND v->>'tell_user' NOT LIKE '%already planned%', '23b vorbei: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [24] wie 5e, umgekehrte Reihenfolge: die nachtraegliche Einzelzahlung laesst den laufenden Plan stehen, die Karte sagt es
  BEGIN
    PERFORM pg_temp.imp(pg_temp.pre('2027-03-08', d3, '2028-03-10', 250) || '{"account_name":"__tx Giro"}');
    v := pg_temp.imp(pg_temp.pre('2027-03-08', '[{"date":"2027-04-12","total":900}]', NULL, NULL));
    c := pg_temp.due(v_giro, '2027-01-01', '2028-03-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-04-12:900.00, 2027-06-10:330.00, 2027-09-10:330.00, 2027-12-10:330.00, 2028-03-10:250.00', '24 beide: ' || c || v::text);
    f := f || pg_temp.chk(v->'ended_payment_ids' = '[]' AND v->>'card_lines' LIKE '%prepay_extra%' AND v->>'tell_user' NOT LIKE '%complete list%', '24 Texte: ' || v::text);
    -- [24b] danach gelten beide als der bisherige Plan: ein neuer Bescheid ersetzt den laufenden, die Einzelzahlung bleibt
    v := pg_temp.imp(pg_temp.pre('2027-03-16', replace(d3::text, '330', '350')::jsonb, '2028-03-10', 250));
    c := pg_temp.due(v_giro, '2027-01-01', '2028-03-31');
    f := f || pg_temp.chk((v->>'ok')::boolean AND c = '2027-04-12:900.00, 2027-06-10:350.00, 2027-09-10:350.00, 2027-12-10:350.00, 2028-03-10:250.00', '24b danach: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [25] letzter Abgleich nach der Bekanntgabe: die Erstattung ist trotzdem noch unterwegs; nach 60 Tagen nur noch nachsehen
  BEGIN
    UPDATE finance.accounts SET last_reconciled_at = '2027-03-19', last_reconciled_balance = 2000 WHERE id = v_giro;
    v := pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 6120, 6540, 0, -420));
    f := f || pg_temp.chk((v->>'ok')::boolean AND v->'payments'->0->>'role' = 'expected_refund', '25 unterwegs: ' || v::text);
    v := pg_temp.imp(pg_temp.inc('2027-01-04', 2024, 6120, 6540, 0, -420));
    f := f || pg_temp.chk((v->>'ok')::boolean AND jsonb_array_length(v->'payments') = 0 AND v->>'card_lines' LIKE '%tax_refund_assumed%'
      AND v->>'tell_user' LIKE '%should check%', '25 alt: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [26] noch nichts bezahlt (kein Lohnabzug, keine Vorauszahlung): importierbar; eine ueberlesene Zeile faengt die Gegenprobe
  BEGIN
    w := jsonb_set(pg_temp.inc('2027-03-08', 2025, 3100, 0, 0, 3100, '2027-04-12'), '{income_tax,paid}', '[]');
    v := pg_temp.imp(jsonb_set(w, '{income_tax,result_amount}', '2100'));
    f := f || pg_temp.chk(v->>'code' = 'numbers_mismatch', '26 ueberlesen: ' || v::text);
    v := pg_temp.imp(w);
    f := f || pg_temp.chk((v->>'ok')::boolean AND (v->>'balance')::numeric = 3100, '26 nichts bezahlt: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [27] eine Person mit gespeichertem Bescheid ist nicht entfernbar (sonst hiesse ihr Bescheid "gemeinsam")
  BEGIN
    PERFORM pg_temp.imp(pg_temp.inc('2027-03-08', 2025, 9892, 8650, 0, 1242, '2027-04-12') || '{"person":"Kim"}');
    BEGIN
      DELETE FROM agent.persons WHERE person_id = '__tx_kim';
      f := f || pg_temp.chk(false, '27 Person mit Bescheid geloescht');
    EXCEPTION WHEN foreign_key_violation THEN NULL; END;
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [28] Abbuchungstag schon vorbei: nicht "bucht ab", sondern nachsehen
  BEGIN
    w := pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18');
    v := pg_temp.imp(jsonb_set(w, '{income_tax,direct_debit}', '"yes"'));
    f := f || pg_temp.chk(v->>'card_lines' LIKE '%tax_pay_debit_past%' AND v->>'tell_user' LIKE '%was due to be collected%', '28 Abbuchung vorbei: ' || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [29] mit anderem Betrag gebucht (Saeumniszuschlag), derselbe Bescheid erneut: die Zahlung ist erledigt, keine zweite
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18') || '{"as_of":"2027-03-01"}');
    INSERT INTO finance.transactions (account_id, transaction_date, amount, category, recurring_payment_id, recurring_due_date, description)
      VALUES (v_giro, '2027-03-18', -1254.50, 'other', (v->'payments'->0->>'recurring_payment_id')::int, '2027-03-18', '__tx');
    w := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18'));
    f := f || pg_temp.chk(w->>'code' = 'already_imported' AND pg_temp.due(v_giro, '2027-01-01', '2029-12-31') = '', '29 anderer Betrag: ' || w::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [29b] erst falsch gelesen und eingeplant, dann der richtige Betrag (auch mit Zuschlag) gebucht, dann richtig gelesen: keine zweite
  FOREACH n IN ARRAY ARRAY[1252, 1262] LOOP
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18') || '{"as_of":"2027-03-01"}');
    INSERT INTO finance.transactions (account_id, transaction_date, amount, category, recurring_payment_id, recurring_due_date, description)
      VALUES (v_giro, '2027-03-18', -n, 'other', (v->'payments'->0->>'recurring_payment_id')::int, '2027-03-18', '__tx');
    w := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8640, 0, 1252, '2027-03-18'));
    f := f || pg_temp.chk((w->>'ok')::boolean AND w->'payments' = '[]' AND pg_temp.due(v_giro, '2027-01-01', '2029-12-31') = '', '29b berichtigt ' || n || ': ' || w::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;
  END LOOP;

  -- [29c] Gegenprobe: ein geaenderter Bescheid verlangt nach der gebuchten Zahlung noch einmal Geld: das wird geplant
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18') || '{"as_of":"2027-03-01"}');
    INSERT INTO finance.transactions (account_id, transaction_date, amount, category, recurring_payment_id, recurring_due_date, description)
      VALUES (v_giro, '2027-03-18', -1242, 'other', (v->'payments'->0->>'recurring_payment_id')::int, '2027-03-18', '__tx');
    w := pg_temp.imp(pg_temp.inc('2027-03-19', 2025, 11134, 9892, 0, 1242, '2027-04-23'));
    f := f || pg_temp.chk((w->>'ok')::boolean AND pg_temp.due(v_giro, '2027-01-01', '2029-12-31') = '2027-04-23:1242.00', '29c neue Forderung: ' || w::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [29d] weniger gebucht, als der berichtigte Bescheid verlangt: nichts geplant, aber Karte und Antwort behaupten nicht, alles sei bezahlt
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 9650, 0, 242, '2027-03-18') || '{"as_of":"2027-03-01"}');
    INSERT INTO finance.transactions (account_id, transaction_date, amount, category, recurring_payment_id, recurring_due_date, description)
      VALUES (v_giro, '2027-03-18', -242, 'other', (v->'payments'->0->>'recurring_payment_id')::int, '2027-03-18', '__tx');
    w := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18'));
    f := f || pg_temp.chk((w->>'ok')::boolean AND w->'payments' = '[]' AND w->>'card_lines' LIKE '%tax_booked_less%' AND w->>'card_lines' NOT LIKE '%payment_settled%'
      AND w->>'tell_user' LIKE '%less than the back payment of 1242.00 EUR%' AND w->>'tell_user' NOT LIKE '%already booked and not planned again%', '29d weniger gebucht: ' || w::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [30] Luecke im Bescheid, der alte Plan laeuft dort weiter: tell_user behauptet nicht, dort sei nichts geplant
  BEGIN
    PERFORM finance.fn_add_recurring_payment(v_giro, -330, 'Einkommensteuer Vorauszahlung', 3::smallint, 'month', 10::smallint, '2027-06-10', '2027-06-10', NULL, 'active', NULL);
    v := pg_temp.imp(pg_temp.pre('2027-03-08', '[]', '2028-03-10', 250));
    c := pg_temp.due(v_giro, '2027-01-01', '2028-03-31');
    f := f || pg_temp.chk(c = '2027-06-10:330.00, 2027-09-10:330.00, 2027-12-10:330.00, 2028-03-10:250.00' AND v->>'tell_user' LIKE '%from 2027-06-10 to 2027-12-10%'
      AND v->>'tell_user' NOT LIKE '%nothing is planned%', '30 Luecke mit altem Plan: ' || c || v::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  -- [31] faellig, unbezahlt, Konto danach abgeglichen, derselbe Bescheid erneut: die offene Zahlung bleibt, keine neue Karte
  BEGIN
    v := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18') || '{"as_of":"2027-03-01"}');
    UPDATE finance.accounts SET last_reconciled_at = '2027-03-19', last_reconciled_balance = 2000 WHERE id = v_giro;
    w := pg_temp.imp(pg_temp.inc('2027-02-15', 2025, 9892, 8650, 0, 1242, '2027-03-18'));
    f := f || pg_temp.chk(w->>'code' = 'already_imported' AND pg_temp.due(v_giro, '2027-01-01', '2029-12-31') = '2027-03-18:1242.00', '31 offen bleibt: ' || w::text);
    RAISE EXCEPTION USING ERRCODE = 'LA002';
  EXCEPTION WHEN SQLSTATE 'LA002' THEN NULL; END;

  IF f <> '' THEN RAISE EXCEPTION 'FAIL fn_import_tax_assessment:%', f; END IF;
  RAISE NOTICE 'PASS [fn_import_tax_assessment]';
END $$;

ROLLBACK;
