-- tests/db/finance/test_fn_set_insurance.sql
-- Testet fn_set_insurance: Beitragsaenderung ueber die Beitrags-Kette mit Historie (eine Quelle: Jahres-/Monatswert
-- abgeleitet), Kuendigungs-Kaskade (Kopf paused + valid_to), neg-Praemie, Rhythmus nur mit Betrag, Namenskopie
BEGIN;

DO $$
DECLARE
  v_res    JSONB;
  v_acct   INT;
  v_id     INT;
  v_rp     INT;
  v_prem   NUMERIC;
  v_me     NUMERIC;
  v_amt    NUMERIC;
  v_istat  TEXT;
  v_rpstat TEXT;
  v_rpto   DATE;
BEGIN

  -- Setup: Konto + Versicherung (monatlich 10 -> Jahrespraemie 120)
  SELECT finance.fn_create_account('{"name":"__test_setins_acct__","account_type":"cash"}'::jsonb) INTO v_res;
  v_acct := (v_res->>'account_id')::int;

  SELECT finance.fn_create_insurance(jsonb_build_object(
    'name','__test_set_ins__','annual_premium',120,'schedule_unit','month','schedule_day_of_month',1,
    'valid_from','2026-01-01','first_payment_date','2026-01-01','debit_account_id',v_acct,'recurring_amount',-10,'policyholder','Erika'
  )) INTO v_res;
  v_id := (v_res->>'insurance_id')::int;
  v_rp := (v_res->>'recurring_payment_id')::int;

  -- TEST 1: Jahresbeitrag 120 -> 180 ab 01.02. (monatlich -15, von der fn abgeleitet) -> neues Glied, der alte Beitrag
  -- bleibt Historie; Jahres-/Monatswert der Uebersicht abgeleitet (180/15). recurring_amount (-999) wird ignoriert.
  SELECT finance.fn_set_insurance(jsonb_build_object(
    'insurance_id', v_id, 'annual_premium', 180, 'recurring_amount', -999, 'effective_from', '2026-02-01'
  )) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'split')::boolean IS DISTINCT FROM true
     OR (v_res->>'premium_amount')::numeric IS DISTINCT FROM 15.00 OR (v_res->>'annual_premium')::numeric IS DISTINCT FROM 180.00 THEN
    RAISE EXCEPTION 'FAIL set_insurance [ok]: %', v_res;
  END IF;
  SELECT annual_premium, monthly_equivalent INTO v_prem, v_me FROM finance.active_insurances WHERE id = v_id;
  IF v_prem IS DISTINCT FROM 180 OR v_me IS DISTINCT FROM 15 THEN
    RAISE EXCEPTION 'FAIL set_insurance [premium/me]: premium=% me=% (erwartet 180/15)', v_prem, v_me;
  END IF;
  IF (SELECT amount::text || '|' || valid_to FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM '-10.00|2026-02-01'
     OR (SELECT amount FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int) IS DISTINCT FROM -15.00
     OR (SELECT recurring_payment_id FROM finance.insurances WHERE id = v_id) IS DISTINCT FROM (v_res->>'recurring_payment_id')::int THEN
    RAISE EXCEPTION 'FAIL set_insurance [historie]: alter Beitrag -10 bis 01.02., Kopf -15 erwartet';
  END IF;
  v_rp := (v_res->>'recurring_payment_id')::int;
  RAISE NOTICE 'PASS set_insurance [Beitrag 180 ab 01.02. -> neues Glied, Historie -10, Uebersicht 180/15]';

  -- TEST 2: Kuendigung (status=cancelled, valid_to) -> Versicherung cancelled + recurring paused + valid_to
  SELECT finance.fn_set_insurance(jsonb_build_object(
    'insurance_id', v_id, 'status', 'cancelled', 'valid_to', '2026-06-30'
  )) INTO v_res;
  SELECT status::text INTO v_istat FROM finance.insurances WHERE id = v_id;
  SELECT status::text, valid_to INTO v_rpstat, v_rpto FROM finance.recurring_payments WHERE id = v_rp;
  IF v_istat IS DISTINCT FROM 'cancelled' THEN
    RAISE EXCEPTION 'FAIL set_insurance [cancelled]: erwartet cancelled, got %', v_istat;
  END IF;
  -- Eingabe = letzter Vertragstag 30.06. (inklusiv) -> gespeichert exklusiv 01.07.
  IF v_rpstat IS DISTINCT FROM 'paused' OR v_rpto IS DISTINCT FROM DATE '2026-07-01' THEN
    RAISE EXCEPTION 'FAIL set_insurance [kaskade]: recurring status=% valid_to=% (erwartet paused/2026-07-01 exklusiv)', v_rpstat, v_rpto;
  END IF;
  RAISE NOTICE 'PASS set_insurance [Kuendigung: insurance cancelled, recurring paused + valid_to]';

  -- TEST 3: negative Praemie -> {ok:false}
  SELECT finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'annual_premium', -10)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_insurance [neg]: erwartet ok=false, got %', v_res;
  END IF;
  RAISE NOTICE 'PASS set_insurance [neg premium -> ok:false]';

  -- TEST 4: valid_to (Kuendigung) vor valid_from (Vertragsbeginn 2026-01-01) -> {ok:false}
  SELECT finance.fn_set_insurance(jsonb_build_object(
    'insurance_id', v_id, 'status', 'cancelled', 'valid_to', '2025-12-31'
  )) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_insurance [valid_to<valid_from]: erwartet ok=false, got %', v_res;
  END IF;
  RAISE NOTICE 'PASS set_insurance [valid_to vor valid_from -> ok:false]';

  -- TEST 5: additive Nachlass-Felder partiell setzen -> persistiert, nur gelieferte Felder.
  SELECT finance.fn_set_insurance(jsonb_build_object(
    'insurance_id', v_id, 'insurance_type', 'life', 'beneficiary', 'Ehepartner',
    'coverage_amount', '300000', 'claim_deadline_hours', '72'
  )) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set_insurance [estate ok]: %', v_res;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM finance.insurances
    WHERE id = v_id AND insurance_type = 'life' AND beneficiary = 'Ehepartner'
      AND coverage_amount = 300000 AND claim_deadline_hours = 72
  ) THEN
    RAISE EXCEPTION 'FAIL set_insurance [estate-Felder]: insurance_type/beneficiary/coverage_amount/claim_deadline_hours nicht gesetzt';
  END IF;
  RAISE NOTICE 'PASS set_insurance [estate-Felder partiell gesetzt]';

  -- TEST 6: ungueltige Werte -> {ok:false} ohne Write (kein CHECK-/Cast-RAISE);
  -- Text "75.000" wird 75000 (Tausenderpunkt).
  DECLARE v_case JSONB; BEGIN
    FOREACH v_case IN ARRAY ARRAY[
        jsonb_build_object('insurance_type', 'nope'),
        jsonb_build_object('status', 'gekuendigt'),
        jsonb_build_object('schedule_unit', 'yearly'),
        jsonb_build_object('coverage_amount', '-5'),
        jsonb_build_object('claim_deadline_hours', '12.5')] LOOP
      SELECT finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id) || v_case) INTO v_res;
      IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'FAIL set_insurance [guard %]: ok:false erwartet, got %', v_case, v_res;
      END IF;
    END LOOP;
    IF NOT EXISTS (SELECT 1 FROM finance.insurances WHERE id = v_id AND insurance_type = 'life'
                     AND coverage_amount = 300000 AND claim_deadline_hours = 72) THEN
      RAISE EXCEPTION 'FAIL set_insurance [guard]: abgelehnte Aenderungen duerfen nichts schreiben';
    END IF;
    SELECT finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'coverage_amount', '75.000')) INTO v_res;
    IF (SELECT coverage_amount FROM finance.insurances WHERE id = v_id) IS DISTINCT FROM 75000 THEN
      RAISE EXCEPTION 'FAIL set_insurance [parse]: "75.000" -> 75000 erwartet';
    END IF;
  END;
  RAISE NOTICE 'PASS set_insurance [Typ/Status/Rhythmus/Summe/Frist -> ok:false ohne Write; "75.000" -> 75000]';

  -- TEST 7: Vertragsende wird in die Rate gespiegelt; Kuendigung zum kuenftigen Ende pausiert
  -- nicht sofort (Beitraege laufen bis dahin), Rhythmus-Wechsel leitet die Rate aus der bestehenden Praemie ab.
  SELECT finance.fn_create_insurance(jsonb_build_object(
    'name','__test_set_ins_end__','annual_premium',120,'schedule_unit','month','valid_from','2026-01-01','first_payment_date','2026-01-01',
    'debit_account_id',v_acct)) INTO v_res;
  v_id := (v_res->>'insurance_id')::int;
  v_rp := (v_res->>'recurring_payment_id')::int;
  SELECT finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id,
    'valid_to', (CURRENT_DATE + 60)::text)) INTO v_res;
  SELECT status::text, valid_to INTO v_rpstat, v_rpto FROM finance.recurring_payments WHERE id = v_rp;
  IF v_rpstat IS DISTINCT FROM 'active' OR v_rpto IS DISTINCT FROM CURRENT_DATE + 61 THEN
    RAISE EXCEPTION 'FAIL set_insurance [valid_to-Spiegel]: rp status=% valid_to=% (erwartet active/+61 exklusiv)', v_rpstat, v_rpto;
  END IF;
  SELECT finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'status', 'cancelled')) INTO v_res;
  SELECT status::text, valid_to INTO v_rpstat, v_rpto FROM finance.recurring_payments WHERE id = v_rp;
  IF v_rpstat IS DISTINCT FROM 'active' OR v_rpto IS DISTINCT FROM CURRENT_DATE + 61 THEN
    RAISE EXCEPTION 'FAIL set_insurance [kuenftige Kuendigung]: rp status=% valid_to=% (erwartet active/+61 exklusiv)', v_rpstat, v_rpto;
  END IF;
  -- Rhythmus ohne neuen Betrag -> ok:false (Ratenzuschlag; das LLM rechnet nicht um); mit Betrag je Abbuchung -> neues Glied
  SELECT finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'schedule_unit', 'year')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_insurance [rhythmus ohne betrag]: ok:false erwartet, got %', v_res; END IF;
  SELECT finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'schedule_unit', 'year', 'premium_amount', 115)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT amount::text || '|' || schedule_unit FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int)
        IS DISTINCT FROM '-115.00|year' THEN
    RAISE EXCEPTION 'FAIL set_insurance [rhythmus mit betrag]: got %', v_res; END IF;
  -- Umbenennung fuehrt 'Versicherung <Name>' an allen Gliedern mit
  SELECT finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'name', '__test_set_ins_neu__')) INTO v_res;
  IF EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))
             AND name <> 'Versicherung __test_set_ins_neu__') THEN
    RAISE EXCEPTION 'FAIL set_insurance [rename]: Namenskopie nicht mitgefuehrt'; END IF;
  RAISE NOTICE 'PASS set_insurance [Vertragsende an der Kette, kuenftige Kuendigung pausiert nicht, Rhythmus nur mit Betrag, Umbenennung]';

END $$;

-- Altbestand ohne Beitrags-Kette -- Vertragsende/Beitrag haben keinen Speicherort -> ok:false statt still
-- verworfen; Status-Kuendigung bleibt moeglich.
DO $$
DECLARE v_id INT; v_res JSONB;
BEGIN
  INSERT INTO finance.insurances (name, valid_from) VALUES ('__test_set_ins_alt__', '2020-01-01') RETURNING id INTO v_id;
  v_res := finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'valid_to', '2026-12-31'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL set_insurance [alt valid_to]: %', v_res; END IF;
  v_res := finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'status', 'cancelled'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT status::text FROM finance.insurances WHERE id = v_id) IS DISTINCT FROM 'cancelled' THEN
    RAISE EXCEPTION 'FAIL set_insurance [alt status]: %', v_res; END IF;
  RAISE NOTICE 'PASS set_insurance [Altbestand ohne Kette: Vertragsende ok:false, Kuendigung per Status ok]';
END $$;

-- Beitrag nachtragen (Police ohne Beitrag, wie Kredit ohne Rate): Beitrag + erste Abbuchung (effective_from) + Konto
-- legen die Kette an; fehlt eins davon -> ok:false ohne Write.
DO $$
DECLARE v_id INT; v_acct INT; v_res JSONB;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__test_set_ins_nach_acct__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_acct;
  v_id := (finance.fn_create_insurance(jsonb_build_object('name','__test_set_ins_nach__','valid_from','2026-01-01'))->>'insurance_id')::int;
  v_res := finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'premium_amount', 12, 'schedule_unit', 'month',
             'debit_account_id', v_acct));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%effective_from%' THEN
    RAISE EXCEPTION 'FAIL set_insurance [nachtragen ohne Datum]: ok:false mit effective_from erwartet, got %', v_res; END IF;
  v_res := finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'premium_amount', 12, 'schedule_unit', 'month',
             'effective_from', '2026-02-01'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%debit account%' THEN
    RAISE EXCEPTION 'FAIL set_insurance [nachtragen ohne Konto]: ok:false mit debit account erwartet, got %', v_res; END IF;
  IF (SELECT recurring_payment_id FROM finance.insurances WHERE id = v_id) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL set_insurance [nachtragen]: Write trotz ok:false'; END IF;
  v_res := finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'annual_premium', 144, 'schedule_unit', 'month',
             'effective_from', '2026-02-01', 'debit_account_id', v_acct));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'premium_amount')::numeric IS DISTINCT FROM 12.00
     OR (v_res->>'annual_premium')::numeric IS DISTINCT FROM 144.00 OR v_res->>'effective_from' IS DISTINCT FROM '2026-02-01' THEN
    RAISE EXCEPTION 'FAIL set_insurance [nachtragen]: ok, 12 je Abbuchung, 144 im Jahr, ab 2026-02-01 erwartet, got %', v_res; END IF;
  IF (SELECT rp.amount::text || '|' || rp.schedule_unit || '|' || rp.first_payment_date || '|' || rp.account_id || '|' || rp.name
      FROM finance.insurances i JOIN finance.recurring_payments rp ON rp.id = i.recurring_payment_id WHERE i.id = v_id)
     IS DISTINCT FROM '-12.00|month|2026-02-01|' || v_acct || '|Versicherung __test_set_ins_nach__'
     OR (v_res->>'recurring_payment_id')::int IS DISTINCT FROM (SELECT recurring_payment_id FROM finance.insurances WHERE id = v_id) THEN
    RAISE EXCEPTION 'FAIL set_insurance [nachtragen]: Kette -12 monatlich ab 2026-02-01 am Konto erwartet'; END IF;
  -- Konto an einer bestehenden Kette -> ok:false (wuerde sonst still verworfen, die Karte zeigte es)
  v_res := finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'debit_account_id', v_acct, 'notes', 'x'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%debit account%'
     OR (SELECT notes FROM finance.insurances WHERE id = v_id) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL set_insurance [Konto an Kette]: ok:false ohne Write erwartet, got %', v_res; END IF;
  -- Danach ist es eine normale Police: Vertragsende landet an der Kette
  v_res := finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'valid_to', '2027-12-31'));
  IF (SELECT valid_to FROM finance.recurring_payments WHERE id = (SELECT recurring_payment_id FROM finance.insurances WHERE id = v_id))
     IS DISTINCT FROM DATE '2028-01-01' THEN
    RAISE EXCEPTION 'FAIL set_insurance [nachtragen]: Vertragsende an der neuen Kette erwartet, got %', v_res; END IF;
  -- Gekuendigte Police ohne Beitrag: kein Nachtragen (die neue Kette liefe sonst als Zahlung weiter), ohne Write
  v_id := (finance.fn_create_insurance(jsonb_build_object('name','__test_set_ins_nach_alt__','valid_from','2026-01-01'))->>'insurance_id')::int;
  PERFORM finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'status', 'cancelled'));
  v_res := finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'annual_premium', 50,
             'effective_from', '2026-02-01', 'debit_account_id', v_acct));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%active%'
     OR (SELECT recurring_payment_id FROM finance.insurances WHERE id = v_id) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL set_insurance [nachtragen gekuendigt]: ok:false ohne Write erwartet, got %', v_res; END IF;
  RAISE NOTICE 'PASS set_insurance [Beitrag nachtragen: ohne Datum/Konto ok:false, gekuendigt ok:false, sonst Kette angelegt und verknuepft]';
END $$;

-- Wieder aktiv: die Beitrags-Kette laeuft wieder (nur der Status liesse die Police aus active_insurances fallen, ohne Abbuchung).
-- Tage relativ zu heute, m(k) = Monatserster in k Monaten; geplant ist je 20 -> 25 ab m(5).
CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
CREATE FUNCTION pg_temp.rp(p_id int) RETURNS int LANGUAGE sql AS $$ SELECT recurring_payment_id FROM finance.insurances WHERE id = p_id $$;
CREATE FUNCTION pg_temp.due(p_id int) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(COALESCE((SELECT string_agg(abs(r.amount)::int::text, '+') FROM finance.fn_recurring_due_open(pg_temp.m(k), pg_temp.m(k + 1) - 1) o
                                 JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
                                WHERE r.id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(p_id)))), '-'), ' ' ORDER BY k) FROM generate_series(1, 7) k $$;
CREATE FUNCTION pg_temp.listed(p_id int) RETURNS boolean LANGUAGE sql AS $$ SELECT EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = p_id) $$;
CREATE FUNCTION pg_temp.notes(p_r jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(replace(l->>'value', 'finance.note.', '') || '@' || (l->'params'->'date'->>'value')
                               || COALESCE('=' || (l->'params'->'amount'->>'value')::numeric::int, ''), ' '), '')
      FROM jsonb_array_elements(COALESCE(p_r->'card_lines', '[]')) l $$;
CREATE FUNCTION pg_temp.setins(p_id int, p_more jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_set_insurance(jsonb_build_object('insurance_id', p_id) || p_more) $$;
CREATE FUNCTION pg_temp.mkins(p_name text, p_acc int, p_planned boolean) RETURNS int LANGUAGE plpgsql AS $$
DECLARE i int; r jsonb;
BEGIN
  i := (finance.fn_create_insurance(jsonb_build_object('name', p_name, 'premium_amount', 20, 'schedule_unit', 'month', 'valid_from', pg_temp.m(-3),
         'first_payment_date', pg_temp.m(1), 'debit_account_id', p_acc))->>'insurance_id')::int;
  IF p_planned THEN
    r := pg_temp.setins(i, jsonb_build_object('premium_amount', 25, 'effective_from', pg_temp.m(5)));
    IF pg_temp.due(i) <> '20 20 20 20 25 25 25' THEN RAISE EXCEPTION 'FAIL reactivate [Setup]: % | %', r, pg_temp.due(i); END IF;
  END IF;
  RETURN i;
END $$;

DO $$
DECLARE a int; i int; r jsonb; v_n int;
BEGIN
  a := (finance.fn_create_account('{"name":"__test_set_ins_re__","account_type":"cash"}'::jsonb)->>'account_id')::int;

  -- R1 heute gekuendigt, wieder aktiv: in der Liste, faellig ab dem naechsten Termin
  i := pg_temp.mkins('__test_set_ins_r1__', a, false);
  r := pg_temp.setins(i, '{"status":"cancelled"}');
  IF pg_temp.listed(i) OR pg_temp.due(i) <> '- - - - - - -' THEN RAISE EXCEPTION 'FAIL reactivate [R1 Setup]: %', pg_temp.due(i); END IF;
  r := pg_temp.setins(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR NOT pg_temp.listed(i) OR pg_temp.due(i) <> '20 20 20 20 20 20 20'
     OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) OR (r->>'recurring_payment_id')::int IS DISTINCT FROM pg_temp.rp(i) OR pg_temp.notes(r) <> '' THEN
    RAISE EXCEPTION 'FAIL reactivate [R1 heute gekuendigt]: % | Liste % | %', r, pg_temp.listed(i), pg_temp.due(i); END IF;

  -- R2 heute gekuendigt mit geplanter Aenderung: 20 laeuft weiter (nicht sofort 25), die Aenderung entfaellt und steht auf der Karte
  i := pg_temp.mkins('__test_set_ins_r2__', a, true);
  r := pg_temp.setins(i, '{"status":"cancelled"}');
  r := pg_temp.setins(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR NOT pg_temp.listed(i) OR pg_temp.due(i) <> '20 20 20 20 20 20 20'
     OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_change_dropped@' || pg_temp.m(5) || '=20' THEN
    RAISE EXCEPTION 'FAIL reactivate [R2 geplante Aenderung]: % | % | %', r, pg_temp.due(i), pg_temp.notes(r); END IF;

  -- R3 zum Ende von m(2) gekuendigt, geplante Aenderung danach: wieder aktiv ohne Luecke, die Aenderung kommt wie geplant
  i := pg_temp.mkins('__test_set_ins_r3__', a, true);
  r := pg_temp.setins(i, jsonb_build_object('status', 'cancelled', 'valid_to', pg_temp.m(3) - 1));
  IF pg_temp.due(i) <> '20 20 - - - - -' THEN RAISE EXCEPTION 'FAIL reactivate [R3 Setup]: %', pg_temp.due(i); END IF;
  r := pg_temp.setins(i, '{"status":"cancelled"}');   -- nochmal gekuendigt, ohne Datum: das genannte Ende bleibt
  IF pg_temp.due(i) <> '20 20 - - - - -' THEN RAISE EXCEPTION 'FAIL reactivate [R3 nochmal gekuendigt]: %', pg_temp.due(i); END IF;
  r := pg_temp.setins(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR NOT pg_temp.listed(i) OR pg_temp.due(i) <> '20 20 20 20 25 25 25'
     OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) OR r->>'later_planned' IS DISTINCT FROM '25.00 from ' || pg_temp.m(5)
     OR (SELECT last_valid_day FROM finance.active_insurances WHERE id = i) IS NOT NULL
     OR pg_temp.notes(r) IS DISTINCT FROM 'insurance_end_lifted@' || (pg_temp.m(3) - 1) || ' recurring_planned_next@' || pg_temp.m(5) || '=25' THEN
    RAISE EXCEPTION 'FAIL reactivate [R3 kuenftig gekuendigt]: % | % | %', r, pg_temp.due(i), pg_temp.notes(r); END IF;

  -- R4 wieder aktiv mit neuem Ende hinter der geplanten Aenderung: beide Betraege bis dahin
  i := pg_temp.mkins('__test_set_ins_r4__', a, true);
  r := pg_temp.setins(i, jsonb_build_object('status', 'cancelled', 'valid_to', pg_temp.m(3) - 1));
  r := pg_temp.setins(i, jsonb_build_object('status', 'active', 'valid_to', pg_temp.m(7) - 1));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '20 20 20 20 25 25 -' OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_planned_next@' || pg_temp.m(5) || '=25'
     OR (SELECT last_valid_day FROM finance.active_insurances WHERE id = i) IS DISTINCT FROM pg_temp.m(7) - 1 THEN
    RAISE EXCEPTION 'FAIL reactivate [R4 neues Ende]: % | %', r, pg_temp.due(i); END IF;
  -- R5 nur das Ende verschieben (Status bleibt gekuendigt): ohne Luecke vor der geplanten Aenderung
  r := pg_temp.setins(i, jsonb_build_object('status', 'cancelled', 'valid_to', pg_temp.m(2) - 1));
  r := pg_temp.setins(i, jsonb_build_object('valid_to', pg_temp.m(6) - 1));
  IF pg_temp.due(i) <> '20 20 20 20 25 - -' THEN RAISE EXCEPTION 'FAIL reactivate [R5 Ende verschoben]: % | %', r, pg_temp.due(i); END IF;

  -- R6 wieder aktiv mit neuem Beitrag: ab dem naechsten Termin, der alte ist genannt
  i := pg_temp.mkins('__test_set_ins_r6__', a, false);
  r := pg_temp.setins(i, '{"status":"cancelled"}');
  r := pg_temp.setins(i, '{"status":"active","premium_amount":22}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '22 22 22 22 22 22 22' OR (r->>'previous_premium_amount')::numeric IS DISTINCT FROM 20
     OR (r->>'premium_amount')::numeric IS DISTINCT FROM 22 OR (r->>'recurring_payment_id')::int IS DISTINCT FROM pg_temp.rp(i) THEN
    RAISE EXCEPTION 'FAIL reactivate [R6 neuer Beitrag]: % | %', r, pg_temp.due(i); END IF;

  -- R7 der Rest des Aufrufs wird abgelehnt: auch das Wieder-Oeffnen ist zurueckgerollt
  i := pg_temp.mkins('__test_set_ins_r7__', a, true);
  r := pg_temp.setins(i, '{"status":"cancelled"}');
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.setins(i, '{"status":"active","premium_amount":-5}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR (SELECT count(*) FROM finance.recurring_payments) <> v_n OR pg_temp.listed(i)
     OR (SELECT status::text FROM finance.insurances WHERE id = i) <> 'cancelled' THEN
    RAISE EXCEPTION 'FAIL reactivate [R7 Rollback]: % | % statt % Zeilen', r, (SELECT count(*) FROM finance.recurring_payments), v_n; END IF;

  -- R8 Police steht auf aktiv, ihr Beitrag ist aber beendet (Altbestand): derselbe Aufruf setzt ihn fort
  UPDATE finance.insurances SET status = 'active' WHERE id = i;
  r := pg_temp.setins(i, '{"status":"active"}');
  IF NOT pg_temp.listed(i) OR pg_temp.due(i) <> '20 20 20 20 20 20 20' THEN RAISE EXCEPTION 'FAIL reactivate [R8 Altbestand]: % | %', r, pg_temp.due(i); END IF;
  -- R9 laeuft schon, mit Vertragsende: status active nimmt das Ende nicht weg
  r := pg_temp.setins(i, jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  r := pg_temp.setins(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '20 20 - - - - -' OR pg_temp.notes(r) <> '' OR r ? 'first_due' THEN
    RAISE EXCEPTION 'FAIL reactivate [R9 laeuft schon]: % | %', r, pg_temp.due(i); END IF;

  -- R10 der Stichtag der geplanten Aenderung lag zwischen Ende und Wieder-Aktivieren: ihr Betrag gilt, die Antwort nennt ihn
  i := pg_temp.mkins('__test_set_ins_r10__', a, true);
  r := pg_temp.setins(i, '{"status":"cancelled"}');
  UPDATE finance.recurring_payments SET first_payment_date = pg_temp.m(-3), valid_to = pg_temp.m(-2) + 4
   WHERE id = (SELECT predecessor_id FROM finance.recurring_payments WHERE id = pg_temp.rp(i));
  UPDATE finance.recurring_payments SET first_payment_date = pg_temp.m(-3), valid_from = pg_temp.m(-1), valid_to = pg_temp.m(-1) WHERE id = pg_temp.rp(i);
  r := pg_temp.setins(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '25 25 25 25 25 25 25' OR pg_temp.notes(r) <> ''
     OR r->>'first_due' IS NULL OR (r->>'first_due_amount')::numeric IS DISTINCT FROM 25 THEN
    RAISE EXCEPTION 'FAIL reactivate [R10 Stichtag verstrichen]: % | %', r, pg_temp.due(i); END IF;

  -- R11 am Abbuchungstag gekuendigt (heute gebucht), wieder aktiv mit neuem Beitrag ab heute: der Grund nennt die Buchung, nicht eine
  -- angeblich geplante Aenderung; ohne Datum gilt der Beitrag ab der naechsten Abbuchung
  i := (finance.fn_create_insurance(jsonb_build_object('name', '__test_set_ins_r11__', 'premium_amount', 20, 'schedule_unit', 'month',
         'valid_from', pg_temp.m(-3), 'first_payment_date', core.fn_today(), 'debit_account_id', a))->>'insurance_id')::int;
  r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', pg_temp.rp(i), 'due_date', core.fn_today()));
  r := pg_temp.setins(i, '{"status":"cancelled"}');
  r := pg_temp.setins(i, jsonb_build_object('status', 'active', 'premium_amount', 30, 'effective_from', core.fn_today()));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'already_booked' OR r->>'reason' LIKE '%lready planned%' OR pg_temp.listed(i) THEN
    RAISE EXCEPTION 'FAIL reactivate [R11 ab heute]: %', r; END IF;
  r := pg_temp.setins(i, '{"status":"active","premium_amount":30}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '30 30 30 30 30 30 30' OR r ? 'previous_planned' OR r ? 'later_planned'
     OR (r->>'previous_premium_amount')::numeric IS DISTINCT FROM 20 OR (r->>'first_due_amount')::numeric IS DISTINCT FROM 30 THEN
    RAISE EXCEPTION 'FAIL reactivate [R11 ohne Datum]: % | %', r, pg_temp.due(i); END IF;

  -- R12 wieder aktiv, dazu der Abbuchungstag, der schon gilt: laeuft wieder (kein no_change)
  i := pg_temp.mkins('__test_set_ins_r12__', a, false);
  r := pg_temp.setins(i, '{"status":"cancelled"}');
  r := pg_temp.setins(i, '{"status":"active","schedule_day_of_month":1}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR r ? 'no_change' OR NOT pg_temp.listed(i) OR pg_temp.due(i) <> '20 20 20 20 20 20 20'
     OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) OR (r->>'recurring_payment_id')::int IS DISTINCT FROM pg_temp.rp(i) THEN
    RAISE EXCEPTION 'FAIL reactivate [R12 derselbe Tag]: % | %', r, pg_temp.due(i); END IF;
  -- R13 derselbe Tag und eine Notiz: die Notiz wird geschrieben
  r := pg_temp.setins(i, '{"schedule_day_of_month":1,"notes":"Kartei A"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT notes FROM finance.insurances WHERE id = i) IS DISTINCT FROM 'Kartei A' THEN
    RAISE EXCEPTION 'FAIL reactivate [R13 derselbe Tag und Notiz]: %', r; END IF;

  -- R14 neuer Beitrag und neues Vertragsende vor einer spaeteren geplanten Aenderung: sie entfaellt und steht nicht mehr als geplant da
  i := pg_temp.mkins('__test_set_ins_r14__', a, false);
  r := pg_temp.setins(i, jsonb_build_object('premium_amount', 25, 'effective_from', pg_temp.m(2)));
  r := pg_temp.setins(i, jsonb_build_object('premium_amount', 28, 'effective_from', pg_temp.m(4)));
  r := pg_temp.setins(i, jsonb_build_object('premium_amount', 30, 'effective_from', pg_temp.m(6)));
  r := pg_temp.setins(i, jsonb_build_object('premium_amount', 26, 'effective_from', pg_temp.m(2), 'valid_to', pg_temp.m(6) - 1));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '20 26 26 28 28 - -' OR r->>'later_planned' IS DISTINCT FROM '28.00 from ' || pg_temp.m(4)
     OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_planned_next@' || pg_temp.m(4) || '=28' THEN
    RAISE EXCEPTION 'FAIL reactivate [R14 Ende vor der spaeteren Aenderung]: % | % | %', r, pg_temp.due(i), pg_temp.notes(r); END IF;
  r := pg_temp.setins(i, jsonb_build_object('premium_amount', 27, 'effective_from', pg_temp.m(2), 'valid_to', pg_temp.m(4) - 1));
  IF pg_temp.due(i) <> '20 27 27 - - - -' OR r ? 'later_planned' OR pg_temp.notes(r) LIKE '%planned_next%' THEN
    RAISE EXCEPTION 'FAIL reactivate [R14 nichts mehr geplant]: % | % | %', r, pg_temp.due(i), pg_temp.notes(r); END IF;
  RAISE NOTICE 'PASS set_insurance [wieder aktiv: Beitrag laeuft, geplante Aenderung, neues Ende, neuer Beitrag, Rollback, Stichtag verstrichen, heute gebucht]';
END $$;

-- Wieder aktiv mit neuem Abbuchungstag: je Monat hoechstens ein Beitrag, nichts aus der Zwischenzeit, keine erfundene Planung
DO $$
DECLARE a int; i int; r jsonb; d int; T date := core.fn_today(); v_first date; v_n int;
BEGIN
  a := (finance.fn_create_account('{"name":"__test_set_ins_nd__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOREACH d IN ARRAY ARRAY[28, 5] LOOP
    -- N1 der Beitrag dieses Monats ist bezahlt: der erste mit dem neuen Tag kommt im naechsten Monat
    i := (finance.fn_create_insurance(jsonb_build_object('name', '__test_set_ins_n1_' || d, 'premium_amount', 20, 'schedule_unit', 'month', 'valid_from', pg_temp.m(-3),
           'first_payment_date', pg_temp.m(0), 'debit_account_id', a))->>'insurance_id')::int;
    r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', pg_temp.rp(i), 'due_date', pg_temp.m(0)));
    IF (r->>'ok')::boolean IS FALSE THEN RAISE EXCEPTION 'SETUP FAIL [N1]: %', r; END IF;
    r := pg_temp.setins(i, '{"status":"cancelled"}');
    r := pg_temp.setins(i, jsonb_build_object('status', 'active', 'schedule_day_of_month', d));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) + d - 1 OR pg_temp.due(i) <> '20 20 20 20 20 20 20'
       OR EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(pg_temp.m(-3), pg_temp.m(1) - 1) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(i))))
       OR r ? 'later_planned' OR r ? 'previous_planned' OR NOT pg_temp.listed(i) THEN
      RAISE EXCEPTION 'FAIL reactivate [N1 Tag %]: % | %', d, r, pg_temp.due(i); END IF;
    -- N2 seit dem Vormonat beendet: ab dem ersten neuen Tag ab heute, nichts davor; neuer Beitrag im selben Aufruf
    i := (finance.fn_create_insurance(jsonb_build_object('name', '__test_set_ins_n2_' || d, 'premium_amount', 20, 'schedule_unit', 'month', 'valid_from', pg_temp.m(-3),
           'first_payment_date', pg_temp.m(-2), 'debit_account_id', a))->>'insurance_id')::int;
    FOR v_n IN -2 .. -1 LOOP r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', pg_temp.rp(i), 'due_date', pg_temp.m(v_n))); END LOOP;
    r := pg_temp.setins(i, jsonb_build_object('status', 'cancelled', 'valid_to', pg_temp.m(0) - 1));
    r := pg_temp.setins(i, jsonb_build_object('status', 'active', 'schedule_day_of_month', d, 'premium_amount', 30));
    v_first := CASE WHEN pg_temp.m(0) + d - 1 >= T THEN pg_temp.m(0) + d - 1 ELSE pg_temp.m(1) + d - 1 END;
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'first_due')::date IS DISTINCT FROM v_first OR (r->>'first_due_amount')::numeric IS DISTINCT FROM 30
       OR (r->>'previous_premium_amount')::numeric IS DISTINCT FROM 20 OR r ? 'previous_planned' OR pg_temp.due(i) <> '30 30 30 30 30 30 30'
       OR EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(pg_temp.m(-3), v_first - 1) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(i)))) THEN
      RAISE EXCEPTION 'FAIL reactivate [N2 Tag %]: erwartet %, % | %', d, v_first, r, pg_temp.due(i); END IF;
  END LOOP;
  -- N3 zusammen mit einem spaeteren Stichtag: Rueckfrage, nichts geschrieben
  r := pg_temp.setins(i, '{"status":"cancelled"}');
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.setins(i, jsonb_build_object('status', 'active', 'schedule_day_of_month', 12, 'effective_from', pg_temp.m(3)));
  IF r->>'code' IS DISTINCT FROM 'resumes_today' OR pg_temp.listed(i) OR (SELECT count(*) FROM finance.recurring_payments) <> v_n THEN RAISE EXCEPTION 'FAIL reactivate [N3 spaeterer Stichtag]: %', r; END IF;
  -- N4 zu einem kuenftigen Ende gekuendigt (laeuft noch): das Ende entfaellt, der neue Tag gilt ab der naechsten Abbuchung
  i := pg_temp.mkins('__test_set_ins_n4__', a, false);
  r := pg_temp.setins(i, jsonb_build_object('status', 'cancelled', 'valid_to', pg_temp.m(3) - 1));
  r := pg_temp.setins(i, '{"status":"active","schedule_day_of_month":15}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '20 20 20 20 20 20 20' OR (SELECT last_valid_day FROM finance.active_insurances WHERE id = i) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL reactivate [N4 kuenftiges Ende]: % | %', r, pg_temp.due(i); END IF;
  RAISE NOTICE 'PASS set_insurance [N1-N4 wieder aktiv mit neuem Tag]';
END $$;

-- Korrektur einer geplanten Aenderung mit anderem Rhythmus: Beitrag und Jahresbeitrag werden an ihrem Rhythmus gemessen (Quartal: x 4)
DO $$
DECLARE a int; i int; r jsonb; v_from date := pg_temp.m(2);
BEGIN
  a := (finance.fn_create_account('{"name":"__test_set_ins_q__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  i := (finance.fn_create_insurance(jsonb_build_object('name', '__test_set_ins_q__', 'premium_amount', 20, 'schedule_unit', 'month', 'valid_from', pg_temp.m(-3),
         'first_payment_date', pg_temp.m(-2), 'debit_account_id', a))->>'insurance_id')::int;
  r := pg_temp.setins(i, jsonb_build_object('premium_amount', 66, 'schedule_unit', 'month', 'schedule_interval', 3, 'effective_from', v_from));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [Quartal]: %', r; END IF;
  r := pg_temp.setins(i, jsonb_build_object('premium_amount', 70, 'annual_premium', 300, 'effective_from', v_from));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR (r->>'annual_premium')::numeric IS DISTINCT FROM 300 THEN RAISE EXCEPTION 'FAIL set_insurance [70 und 300 im Quartal]: %', r; END IF;
  r := pg_temp.setins(i, jsonb_build_object('premium_amount', 70, 'annual_premium', 280, 'effective_from', v_from));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR NOT EXISTS (SELECT 1 FROM finance.recurring_payments x WHERE x.id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(i)))
       AND x.amount = -70 AND x.schedule_interval = 3 AND x.valid_from = v_from) THEN RAISE EXCEPTION 'FAIL set_insurance [70 und 280 im Quartal]: %', r; END IF;
  RAISE NOTICE 'PASS set_insurance [Beitrag am Rhythmus der geplanten Aenderung]';
END $$;

-- Beendete Police: jede Beitragsaenderung nennt das Ende und den Weg (wieder aktiv); eine erst spaeter endende nimmt sie bis dahin an
DO $$
DECLARE a int; i int; r jsonb; v_day date := core.fn_today() - 10; v_more jsonb; v_st text; v_n int;
BEGIN
  a := (finance.fn_create_account('{"name":"__test_set_ins_e__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOREACH v_st IN ARRAY ARRAY['cancelled', 'expired', 'later'] LOOP
    i := (finance.fn_create_insurance(jsonb_build_object('name', '__test_set_ins_e_' || v_st, 'premium_amount', 20, 'schedule_unit', 'month',
           'valid_from', pg_temp.m(-6), 'first_payment_date', pg_temp.m(-6) + 2, 'debit_account_id', a))->>'insurance_id')::int;
    IF v_st = 'later' THEN v_day := core.fn_today() + 100; END IF;
    r := pg_temp.setins(i, jsonb_build_object('status', CASE v_st WHEN 'later' THEN 'cancelled' ELSE v_st END, 'valid_to', v_day));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [% beenden]: %', v_st, r; END IF;
    SELECT count(*) INTO v_n FROM finance.recurring_payments;
    FOR v_more IN SELECT x.j FROM (VALUES (1, jsonb_build_object('premium_amount', 25, 'effective_from', core.fn_today() + CASE v_st WHEN 'later' THEN 140 ELSE 40 END)),
                                          (2, '{"premium_amount":25}'::jsonb), (2, '{"annual_premium":300}'::jsonb), (2, '{"schedule_day_of_month":3}'::jsonb),
                                          (2, '{"schedule_day_of_month":9}'::jsonb)) x(k, j) WHERE v_st <> 'later' OR x.k = 1 LOOP
      r := pg_temp.setins(i, v_more);
      IF r->>'code' IS DISTINCT FROM 'policy_ended' OR position(v_day::text IN r->>'reason') = 0 OR r->>'reason' NOT LIKE '%status active%'
         OR (SELECT count(*) FROM finance.recurring_payments) <> v_n THEN
        RAISE EXCEPTION 'FAIL set_insurance [beendet %, %]: %', v_st, v_more, r; END IF;
    END LOOP;
  END LOOP;
  r := pg_temp.setins(i, jsonb_build_object('premium_amount', 25, 'effective_from', core.fn_today() + 40));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL set_insurance [endet erst spaeter]: %', r; END IF;
  RAISE NOTICE 'PASS set_insurance [beendete Police: Grund nennt Ende und Weg]';
END $$;

ROLLBACK;
