-- tests/db/finance/test_prop_account_set_vs_readers.sql
-- Eigenschafts-Test finance.fn_set_account: was geschrieben wird, liest die Lese-Seite danach genauso, alles andere
-- bleibt.
--   S1 je Feld: Kontoliste zeigt den neuen Wert, die uebrigen Spalten und die anderen Konten sind unveraendert
--   S2 Name und Zeichen: Rueckgabe, Kontoliste und Namensaufloesung nennen dasselbe
--   S3 Puffer: die Kontovorschau rechnet mit ihm; Zuruecksetzen ergibt die Vorschau von vorher
--   S4 neue Bank am Depot: die Sparplan-Aufloesung kennt den alten Kalender nicht mehr
--   S5 abgelehnte oder leere Eingabe aendert nichts
-- Namen und Betraege erfunden.
BEGIN;

CREATE FUNCTION pg_temp.acc(p_id int) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT to_jsonb(o) - 'balance_updated_at' FROM finance.account_overview o WHERE o.id = p_id;
$f$;
CREATE FUNCTION pg_temp.others(p_id int) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_agg(to_jsonb(o) - 'balance_updated_at' ORDER BY o.id) FROM finance.account_overview o WHERE o.id <> p_id;
$f$;

DO $$
DECLARE
  v_r JSONB; v_id INT; v_depot INT; v_before JSONB; v_rest JSONB; v_outlook JSONB; v_case RECORD; v_hits INT; v_res INT;
  v_plan JSONB; v_n INT := 0;
BEGIN
  v_id := (finance.fn_create_account('{"name":"Propsetz Giro","account_type":"cash","bank":"Beispielbank","opening_balance":318.46}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_create_account('{"name":"Propsetz Nachbar","account_type":"cash","opening_balance":72.19}'::jsonb);
  PERFORM finance.fn_add_recurring_payment(v_id, -41.60, 'Propsetz Beitrag', 1::smallint, 'month'::finance.schedule_unit,
    NULL::smallint, current_date + 3, NULL, NULL, NULL, NULL);

  -- S1: Feld -> Spalte der Kontoliste
  FOR v_case IN SELECT * FROM (VALUES
      ('bank',  'bank',  to_jsonb('Musterkasse'::text)),
      ('notes', 'notes', to_jsonb('zweiter Zugang'::text)),
      ('name',  'name',  to_jsonb('Propsetz Haushalt'::text))) c(field, col, val)
  LOOP
    v_before := pg_temp.acc(v_id);
    v_rest := pg_temp.others(v_id);
    v_r := finance.fn_set_account(jsonb_build_object('account_id', v_id, v_case.field, v_case.val));
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL S1 [%]: %', v_case.field, v_r; END IF;
    IF pg_temp.acc(v_id)->v_case.col IS DISTINCT FROM v_case.val THEN
      RAISE EXCEPTION 'FAIL S1 [%]: Kontoliste zeigt %', v_case.field, pg_temp.acc(v_id)->v_case.col; END IF;
    -- label haengt am Namen und wird unter S2 geprueft
    IF (pg_temp.acc(v_id) - v_case.col - 'label') IS DISTINCT FROM (v_before - v_case.col - 'label') THEN
      RAISE EXCEPTION 'FAIL S1 [%]: weitere Spalten geaendert: % statt %', v_case.field, pg_temp.acc(v_id), v_before; END IF;
    IF pg_temp.others(v_id) IS DISTINCT FROM v_rest THEN
      RAISE EXCEPTION 'FAIL S1 [%]: andere Konten geaendert', v_case.field; END IF;
    v_n := v_n + 1;
  END LOOP;

  -- S2: Name
  IF v_r->>'label' IS DISTINCT FROM pg_temp.acc(v_id)->>'label' THEN
    RAISE EXCEPTION 'FAIL S2 [name]: Rueckgabe % Kontoliste %', v_r->>'label', pg_temp.acc(v_id)->>'label'; END IF;
  SELECT r.id, r.hit_count INTO v_res, v_hits FROM finance.fn_resolve_account('Propsetz Haushalt', NULL, TRUE) r;
  IF v_hits <> 1 OR v_res <> v_id THEN RAISE EXCEPTION 'FAIL S2 [neuer Name]: % Treffer, id %', v_hits, v_res; END IF;
  SELECT r.hit_count INTO v_hits FROM finance.fn_resolve_account('Propsetz Giro', NULL, TRUE) r;
  IF v_hits <> 0 THEN RAISE EXCEPTION 'FAIL S2 [alter Name]: noch % Treffer', v_hits; END IF;

  -- S2: Zeichen und zurueck auf die Kontoart
  v_before := pg_temp.acc(v_id);
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_id, 'emoji', (finance.fn_account_emoji_choices())[
           array_length(finance.fn_account_emoji_choices(), 1)]));
  IF NOT (v_r->>'ok')::boolean OR v_r->>'label' IS DISTINCT FROM pg_temp.acc(v_id)->>'label'
     OR v_r->>'label' = v_before->>'label' THEN
    RAISE EXCEPTION 'FAIL S2 [emoji]: % Kontoliste %', v_r, pg_temp.acc(v_id)->>'label'; END IF;
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_id, 'emoji_default', 'true'));
  IF NOT (v_r->>'ok')::boolean OR pg_temp.acc(v_id) IS DISTINCT FROM v_before THEN
    RAISE EXCEPTION 'FAIL S2 [emoji_default]: % statt %', pg_temp.acc(v_id), v_before; END IF;

  -- S3: Puffer
  v_outlook := finance.fn_account_outlook(v_id);
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_id, 'min_balance', '583.70'));
  IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL S3 set: %', v_r; END IF;
  v_plan := finance.fn_account_outlook(v_id);
  IF (v_plan->>'buffer')::numeric <> 583.70 OR v_plan->>'buffer_source' <> 'account'
     OR (v_plan->>'shortfall')::numeric <> GREATEST(583.70 - (v_plan->>'min_projected')::numeric, 0)
     OR v_plan->>'min_projected' IS DISTINCT FROM v_outlook->>'min_projected' THEN
    RAISE EXCEPTION 'FAIL S3 [Puffer]: %', v_plan; END IF;
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_id, 'min_balance_default', 'true'));
  IF NOT (v_r->>'ok')::boolean OR finance.fn_account_outlook(v_id) IS DISTINCT FROM v_outlook THEN
    RAISE EXCEPTION 'FAIL S3 [zurueck]: % statt %', finance.fn_account_outlook(v_id), v_outlook; END IF;

  -- S4: Bankwechsel am Depot
  v_depot := (finance.fn_create_account(jsonb_build_object('name','Propsetz Depot','account_type','stocks_depot',
                'bank','Beispielbank','settlement_id', v_id))->>'account_id')::int;
  PERFORM finance.fn_set_depot_plan_calendar(v_depot, '{"calendar_changed": true, "calendar": [3, 10, 17, 24]}'::jsonb);
  v_plan := finance.fn_resolve_plan_schedule(v_depot, 'week'::finance.schedule_unit, 1::smallint, NULL, DATE '2027-03-10', NULL);
  IF NOT (v_plan->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL S4 setup: %', v_plan; END IF;
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_depot, 'bank', 'Beispielbank'));
  IF finance.fn_resolve_plan_schedule(v_depot, 'week'::finance.schedule_unit, 1::smallint, NULL, DATE '2027-03-10', NULL)
     IS DISTINCT FROM v_plan THEN
    RAISE EXCEPTION 'FAIL S4 [gleiche Bank]: Kalender verloren'; END IF;
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_depot, 'bank', 'Musterkasse'));
  v_plan := finance.fn_resolve_plan_schedule(v_depot, 'week'::finance.schedule_unit, 1::smallint, NULL, DATE '2027-03-10', NULL);
  IF v_plan->>'code' IS DISTINCT FROM 'needs_calendar' THEN
    RAISE EXCEPTION 'FAIL S4 [neue Bank]: alter Kalender gilt weiter: %', v_plan; END IF;

  -- S5: leer und abgelehnt
  v_before := pg_temp.acc(v_id);
  v_rest := pg_temp.others(v_id);
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_id, 'name', '', 'bank', '', 'notes', ''));
  IF NOT (v_r->>'ok')::boolean OR pg_temp.acc(v_id) IS DISTINCT FROM v_before THEN
    RAISE EXCEPTION 'FAIL S5 [leer]: %', pg_temp.acc(v_id); END IF;
  FOR v_case IN SELECT * FROM (VALUES
      ('{"bank":"Andersbank","min_balance":"-5"}'::jsonb),
      ('{"bank":"Andersbank","min_balance":"12","min_balance_default":"true"}'::jsonb),
      ('{"name":"Neu","emoji":"x"}'::jsonb)) c(payload)
  LOOP
    v_r := finance.fn_set_account(v_case.payload || jsonb_build_object('account_id', v_id));
    IF (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL S5 [%]: angenommen %', v_case.payload, v_r; END IF;
    IF pg_temp.acc(v_id) IS DISTINCT FROM v_before OR pg_temp.others(v_id) IS DISTINCT FROM v_rest THEN
      RAISE EXCEPTION 'FAIL S5 [%]: Ablehnung hat geschrieben', v_case.payload; END IF;
  END LOOP;

  RAISE NOTICE 'PASS prop account set vs readers [% Felder]', v_n;
END $$;

ROLLBACK;
