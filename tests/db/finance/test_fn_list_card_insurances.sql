-- tests/db/finance/test_fn_list_card_insurances.sql
-- finance.fn_list_card_insurances(p) — Liste „Versicherungen und Vorsorge“ (Listen-Karte v1, §3.13).
--   1) Gruppen Versicherungen · Vorsorge · Kinder; Kopfzeile „{n} Versicherungen und {m} Vorsorge-Vertraege“; Note =
--      Beitraege umgerechnet im Monat (ohne Kinder).
--   2) Versicherung: Zeichen nach Art, Wert = Beitrag je Abbuchung in Kontowaehrung, Zusatz = Rhythmus; 1-EUR-Beitrag
--      ist ein Beitrag (keine Marke); ohne Beitrags-Kette Marke „Beitrag fehlt“ + gaps.premium_missing; beendet fehlt.
--   3) Vorsorge: privater Vertrag mit Wert; ohne Wert Marke „Wert fehlt“; gesetzlich mit Renteninformation =
--      Hochrechnung im Monat, ohne Information Marke „Renteninfo fehlt“; pausiert mit Zusatz; ausgezahlt fehlt.
--   4) Inhaber leer -> „gemeinsam“ (Katalog), nie der View-Festtext; Kinder-Versicherung in der Kinder-Gruppe.
--   5) leer -> count 0; Kind/Gast -> forbidden (Ausfuehr-Rechte: tests/db/cross/test_role_permissions.sql, Listen im Chat).
--   6) Vorsorge-Beitrag aus einem USD-Konto steht in USD.
--   Versicherungs-Beitraege sind per Datenbank-Regel immer EUR (fn_create_insurance lehnt ein Fremdwaehrungs-Konto ab): kein Kurs-Fall.
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  t date := CURRENT_DATE;
  v_giro int; v_pen int; r jsonb; g jsonb; v_row jsonb; v_names text;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES
    ('lci_owner', 'Owner Beispiel', 'owner'), ('lci_partner', 'Partner Beispiel', 'partner'),
    ('lci_kid', 'Kind Beispiel', 'child'), ('lci_gast', 'Gast Beispiel', 'grandparent');

  -- 5) leer
  r := finance.fn_list_card_insurances(jsonb_build_object('person_id', 'lci_owner'));
  IF (r->>'ok') IS DISTINCT FROM 'true' OR (r->>'count')::int <> 0 THEN RAISE EXCEPTION 'FAIL [5] leer: %', r; END IF;

  v_giro := (finance.fn_create_account('{"name":"__lci_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', '__lci_kfz__', 'insurance_company', 'Beispiel Versicherung',
            'insurance_type', 'vehicle', 'premium_amount', 123.90, 'schedule_interval', 3, 'schedule_unit', 'month',
            'first_payment_date', (t + 10)::text, 'debit_account_id', v_giro, 'policyholder_person_id', 'lci_owner'));
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', '__lci_hausrat__', 'insurance_type', 'household',
            'premium_amount', 1, 'schedule_unit', 'month', 'first_payment_date', (t + 3)::text, 'debit_account_id', v_giro));
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', '__lci_recht__', 'insurance_type', 'legal'));
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', '__lci_kind__', 'insurance_type', 'accident',
            'premium_amount', 5, 'schedule_unit', 'month', 'first_payment_date', (t + 3)::text, 'debit_account_id', v_giro,
            'policyholder_person_id', 'lci_kid'));
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', '__lci_alt__', 'insurance_type', 'life'));
  UPDATE finance.insurances SET status = 'cancelled' WHERE name = '__lci_alt__';

  INSERT INTO finance.pension (name, pension_type, provider, current_value, owner_person_id)
    VALUES ('__lci_privat__', 'private', 'Beispiel Leben', 4200, 'lci_partner');
  INSERT INTO finance.pension (name, pension_type) VALUES ('__lci_riester__', 'riester');
  INSERT INTO finance.pension (name, pension_type, owner_person_id) VALUES ('__lci_drv__', 'statutory', 'lci_owner') RETURNING id INTO v_pen;
  INSERT INTO finance.pension_statements (pension_id, statement_date, reached_claim, projection) VALUES (v_pen, t - 30, 900, 1450);
  INSERT INTO finance.pension (name, pension_type, owner_person_id) VALUES ('__lci_drv2__', 'statutory', 'lci_partner');
  INSERT INTO finance.pension (name, pension_type, status, current_value) VALUES ('__lci_frei__', 'private', 'paused', 800),
                                                                                 ('__lci_weg__', 'private', 'paid_out', 1);

  r := finance.fn_list_card_insurances(jsonb_build_object('person_id', 'lci_owner'));
  IF (r->>'v')::int <> 1 OR (r->>'count')::int <> 9 THEN RAISE EXCEPTION 'FAIL [1] count/v: %', r; END IF;
  IF (SELECT string_agg(x->>'key', ',' ORDER BY o) FROM jsonb_array_elements(r->'card'->'groups') WITH ORDINALITY AS a(x, o))
     IS DISTINCT FROM 'insurance,pension,kids' THEN RAISE EXCEPTION 'FAIL [1] Gruppen: %', r->'card'->'groups'; END IF;
  IF r->'card'->'headline'->>'value' IS DISTINCT FROM 'core.list.pair'
     OR r->'card'->'headline'->'params'->'a'->>'value' IS DISTINCT FROM 'finance.list.count.insurance_other'
     OR (r->'card'->'headline'->'params'->'a'->'params'->'n'->>'value')::int <> 4
     OR (r->'card'->'headline'->'params'->'b'->'params'->'n'->>'value')::int <> 5 THEN
    RAISE EXCEPTION 'FAIL [1] Kopfzeile: %', r->'card'->'headline';
  END IF;
  -- Note: 123,90/3 + 1,00 = 42,30 im Monat, ohne die Kinder-Versicherung
  IF r->'card'->'headline_note'->>'value' IS DISTINCT FROM 'core.list.without_kids'
     OR (r->'card'->'headline_note'->'params'->'note'->'params'->'sum'->>'value')::numeric <> 42.30 THEN
    RAISE EXCEPTION 'FAIL [1] Note: %', r->'card'->'headline_note';
  END IF;
  RAISE NOTICE 'PASS [1] Gruppen, Kopfzeile, Summe';

  g := r->'card'->'groups'->0;
  SELECT x INTO v_row FROM jsonb_array_elements(g->'rows') x WHERE x->>'name' = '__lci_kfz__';
  IF v_row->>'symbol' IS DISTINCT FROM finance.fn_list_symbol('insurance', 'vehicle')
     OR (v_row->'value'->>'value')::numeric <> 123.90 OR v_row->'value'->>'currency' IS DISTINCT FROM 'EUR'
     OR v_row->'note'->>'value' IS DISTINCT FROM 'finance.app.goals.rhythm_quarterly' OR v_row->'flag' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [2] Kfz-Zeile: %', v_row;
  END IF;
  IF NOT (v_row->'detail' @> '["Beispiel Versicherung", "Owner Beispiel"]'::jsonb) THEN RAISE EXCEPTION 'FAIL [2] Kfz-Einzelheiten: %', v_row->'detail'; END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(g->'rows') x WHERE x->>'name' = '__lci_hausrat__';
  IF (v_row->'value'->>'value')::numeric <> 1 OR v_row->'flag' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [2] 1-EUR: %', v_row; END IF;
  IF NOT (v_row->'detail' @> jsonb_build_array(core.fn_ui_tpl('core.list.joint'))) THEN RAISE EXCEPTION 'FAIL [4] gemeinsam: %', v_row; END IF;
  IF v_row::text LIKE '%Haushalt%' THEN RAISE EXCEPTION 'FAIL [4] View-Festtext: %', v_row; END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(g->'rows') x WHERE x->>'name' = '__lci_recht__';
  IF v_row->'flag'->'text'->>'value' IS DISTINCT FROM 'finance.list.flag.premium_missing' OR v_row->'value' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [2] Beitrag fehlt: %', v_row;
  END IF;
  IF (r->'gaps'->>'premium_missing')::int <> 1 THEN RAISE EXCEPTION 'FAIL [2] gaps: %', r->'gaps'; END IF;
  SELECT string_agg(x->>'name', ',') INTO v_names FROM jsonb_array_elements(r->'card'->'groups') g2, jsonb_array_elements(g2->'rows') x;
  IF v_names LIKE '%__lci_alt__%' OR v_names LIKE '%__lci_weg__%' THEN RAISE EXCEPTION 'FAIL [2/3] Beendetes gezeigt: %', v_names; END IF;
  RAISE NOTICE 'PASS [2] Versicherungs-Zeilen';

  g := r->'card'->'groups'->1;
  SELECT x INTO v_row FROM jsonb_array_elements(g->'rows') x WHERE x->>'name' = '__lci_privat__';
  IF (v_row->'value'->>'value')::numeric <> 4200 OR v_row->>'symbol' IS DISTINCT FROM finance.fn_list_symbol('pension', 'private') THEN
    RAISE EXCEPTION 'FAIL [3] privat: %', v_row;
  END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(g->'rows') x WHERE x->>'name' = '__lci_riester__';
  IF v_row->'flag'->'text'->>'value' IS DISTINCT FROM 'finance.list.flag.value_missing' THEN RAISE EXCEPTION 'FAIL [3] Wert fehlt: %', v_row; END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(g->'rows') x WHERE x->>'name' = '__lci_drv__';
  IF (v_row->'value'->>'value')::numeric <> 1450 OR v_row->'note'->>'value' IS DISTINCT FROM 'finance.list.value.pension_projection' THEN
    RAISE EXCEPTION 'FAIL [3] gesetzlich: %', v_row;
  END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(g->'rows') x WHERE x->>'name' = '__lci_drv2__';
  IF v_row->'flag'->'text'->>'value' IS DISTINCT FROM 'finance.list.flag.statement_missing' THEN RAISE EXCEPTION 'FAIL [3] Info fehlt: %', v_row; END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(g->'rows') x WHERE x->>'name' = '__lci_frei__';
  IF v_row->'note'->>'value' IS DISTINCT FROM 'core.list.paused' THEN RAISE EXCEPTION 'FAIL [3] pausiert: %', v_row; END IF;
  IF (r->'gaps'->>'value_missing')::int <> 1 OR (r->'gaps'->>'statement_missing')::int <> 1 OR (r->'gaps'->>'total')::int <> 3 THEN
    RAISE EXCEPTION 'FAIL [3] gaps: %', r->'gaps';
  END IF;
  RAISE NOTICE 'PASS [3] Vorsorge-Zeilen';

  g := r->'card'->'groups'->2;
  IF (g->>'kid')::boolean IS NOT TRUE OR g->'rows'->0->>'name' IS DISTINCT FROM '__lci_kind__' OR (g->'rows'->0->>'kid')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [4] Kinder-Gruppe: %', g;
  END IF;
  RAISE NOTICE 'PASS [4] Inhaber + Kinder';

  -- 5) Rolle
  IF finance.fn_list_card_insurances(jsonb_build_object('person_id', 'lci_partner'))->'card' IS DISTINCT FROM r->'card' THEN
    RAISE EXCEPTION 'FAIL [5] Partner sieht anderes';
  END IF;
  IF finance.fn_list_card_insurances(jsonb_build_object('person_id', 'lci_kid'))->>'code' IS DISTINCT FROM 'forbidden'
     OR finance.fn_list_card_insurances(jsonb_build_object('person_id', 'lci_gast'))->>'code' IS DISTINCT FROM 'forbidden'
     OR finance.fn_list_card_insurances('{}'::jsonb)->>'code' IS DISTINCT FROM 'bad_request' THEN
    RAISE EXCEPTION 'FAIL [5] Rolle/Eingabe';
  END IF;
  RAISE NOTICE 'PASS [5] Rolle';

  -- 6) Vorsorge-Beitrag aus einem Fremdwaehrungs-Konto: Waehrung des Kontos, nie still EUR
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2) ON CONFLICT (code) DO NOTHING;
  r := finance.fn_create_pension(jsonb_build_object('name', '__lci_usd__', 'pension_type', 'private', 'contribution_amount', 100,
         'debit_account_id', (finance.fn_create_account('{"name":"__lci_usd_konto__","account_type":"cash","currency":"USD"}'::jsonb)->>'account_id')::int,
         'first_payment_date', (t + 5)::text));
  IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [6] Anlage: %', r; END IF;
  r := finance.fn_list_card_insurances(jsonb_build_object('person_id', 'lci_owner'));
  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') gg, jsonb_array_elements(gg->'rows') x WHERE x->>'name' = '__lci_usd__';
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_row->'detail') d
                  WHERE d->>'value' = 'finance.list.detail.contribution' AND d->'params'->'amount'->>'currency' = 'USD') THEN
    RAISE EXCEPTION 'FAIL [6] Beitrag nicht in USD: %', v_row;
  END IF;
  RAISE NOTICE 'PASS [6] Vorsorge-Beitrag in Kontowaehrung';
END $$;
ROLLBACK;
