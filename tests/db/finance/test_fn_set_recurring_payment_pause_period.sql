-- tests/db/finance/test_fn_set_recurring_payment_pause_period.sql
-- „Pausiere von ... bis ...“: paused mit einem Datum wird abgelehnt und schreibt nichts; die einzelnen Schritte aus dem Grund fuehren zum Ziel.
BEGIN;

DO $$
DECLARE
  v_acct INT; v_id INT; v_head INT; r JSONB; v_n INT;
  v_t  DATE := core.fn_today();
  v_m1 DATE := (date_trunc('month', core.fn_today()) + interval '1 month')::date;    -- naechster Monatserster: letzte Zahlung vor der Pause
  v_p  DATE := (date_trunc('month', core.fn_today()) + interval '2 months')::date;   -- Pause ab
  v_w  DATE := (date_trunc('month', core.fn_today()) + interval '5 months')::date;   -- laeuft wieder ab
  v_e  DATE := (date_trunc('month', core.fn_today()) + interval '20 months')::date - 1;   -- Vertragsende
  v_x  INT;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__pp__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_id := finance.fn_add_recurring_payment(v_acct, -30, '__pp_gym__', 1::smallint, 'month'::finance.schedule_unit, 1::smallint, v_m1, v_m1, NULL, NULL, NULL);

  FOREACH r IN ARRAY ARRAY[jsonb_build_object('valid_from', v_p, 'valid_to', v_w - 1), jsonb_build_object('valid_from', v_p), jsonb_build_object('valid_to', v_w - 1)] LOOP
    r := finance.fn_set_recurring_payment(r || jsonb_build_object('recurring_payment_id', v_id, 'status', 'paused'));
    IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'pause_period' THEN RAISE EXCEPTION 'FAIL [abgelehnt]: %', r; END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id = v_id AND status = 'active' AND valid_to IS NULL) THEN
    RAISE EXCEPTION 'FAIL [nichts geschrieben]: die Zahlung hat sich geaendert'; END IF;
  RAISE NOTICE 'PASS [Zeitraum in einem Aufruf abgelehnt, nichts geschrieben]';

  -- Start spaeter: Ende, dann wieder aktiv
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'valid_to', v_p - 1));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Schritt 1]: %', r; END IF;
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'status', 'active', 'valid_from', v_w));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'first_due')::date IS DISTINCT FROM v_w THEN RAISE EXCEPTION 'FAIL [Schritt 2]: %', r; END IF;
  v_head := finance.fn_recurring_lineage_head(v_id);
  SELECT count(*) INTO v_n FROM finance.recurring_payments rp
    CROSS JOIN LATERAL finance.fn_schedule_occurrences(rp.first_payment_date, rp.schedule_interval, rp.schedule_unit, rp.schedule_day_of_month, rp.schedule_days_of_month, rp.valid_from, v_w) o(d)
   WHERE rp.id IN (SELECT finance.fn_recurring_lineage(v_head)) AND rp.status = 'active' AND (rp.valid_to IS NULL OR o.d < rp.valid_to);
  IF v_n <> 2 THEN RAISE EXCEPTION 'FAIL [Termine]: erwartet nur % und %, got %', v_m1, v_w, v_n; END IF;
  RAISE NOTICE 'PASS [Start spaeter: vorher gezahlt, in der Pause nichts, danach wieder]';

  -- Start heute: pausieren, dann wieder ab dem Tag
  v_id := finance.fn_add_recurring_payment(v_acct, -40, '__pp_now__', 1::smallint, 'month'::finance.schedule_unit, 1::smallint, v_m1, v_m1, NULL, NULL, NULL);
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'status', 'paused', 'valid_from', 'today'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [heute pausieren]: %', r; END IF;
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'status', 'active', 'valid_from', v_w));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'first_due')::date IS DISTINCT FROM v_w THEN RAISE EXCEPTION 'FAIL [heute, wieder ab]: %', r; END IF;
  RAISE NOTICE 'PASS [Start heute]';

  -- Vertragsende: Schritt 1 ueberschreibt es, also nennt der Grund es und verlangt es in Schritt 2; ohne Ende steht dort keins
  v_id := finance.fn_add_recurring_payment(v_acct, -50, '__pp_offen__', 1::smallint, 'month'::finance.schedule_unit, 1::smallint, v_m1, v_m1, NULL, NULL, NULL);
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'status', 'paused', 'valid_from', v_p));
  IF r->>'reason' ~ 'current end' THEN RAISE EXCEPTION 'FAIL [ohne Ende]: %', r; END IF;
  FOREACH v_x IN ARRAY ARRAY[0, 1] LOOP   -- 0 = Start spaeter, 1 = Start heute
    v_id := finance.fn_add_recurring_payment(v_acct, -30, '__pp_end' || v_x || '__', 1::smallint, 'month'::finance.schedule_unit, 1::smallint, v_m1, v_m1, v_e + 1, NULL, NULL);
    r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'status', 'paused', 'valid_from', v_p, 'valid_to', v_w - 1));
    IF r->>'code' IS DISTINCT FROM 'pause_period' OR r->>'reason' NOT LIKE '%valid_to = ' || v_e || '%' THEN RAISE EXCEPTION 'FAIL [Ende im Grund %]: %', v_x, r; END IF;
    r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id) || CASE v_x WHEN 0 THEN jsonb_build_object('valid_to', v_p - 1) ELSE '{"status":"paused"}' END);
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Ende, Schritt 1, %]: %', v_x, r; END IF;
    r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'status', 'active', 'valid_from', v_w, 'valid_to', v_e));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'first_due')::date IS DISTINCT FROM v_w OR finance.fn_recurring_last_valid_day(v_id) IS DISTINCT FROM v_e THEN
      RAISE EXCEPTION 'FAIL [Ende, Schritt 2, %]: % | Ende %', v_x, r, finance.fn_recurring_last_valid_day(v_id); END IF;
  END LOOP;
  RAISE NOTICE 'PASS [Vertragsende bleibt]';
END $$;

ROLLBACK;
