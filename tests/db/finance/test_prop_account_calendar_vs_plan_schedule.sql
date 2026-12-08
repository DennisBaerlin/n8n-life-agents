-- tests/db/finance/test_prop_account_calendar_vs_plan_schedule.sql
-- Eigenschafts-Test finance.fn_set_depot_plan_calendar gegen die Lese-Seite fn_resolve_plan_schedule.
--   D1 was die Aufloesung aus der Nutzer-Antwort ableitet, leitet sie nach dem Speichern ohne Antwort genauso ab
--      (je Rhythmus), und es gibt nichts mehr zu speichern
--   D2 der gespeicherte Kalender schlaegt die Vorbelegung der Bank, auch der leere
--   D3 ohne calendar_changed bleibt jede Ableitung gleich
-- Jeder Kalender in einem eigenen Savepoint. Namen erfunden.
BEGIN;

-- Ableitung ohne das Feld, das nur den Speicherbedarf meldet
CREATE FUNCTION pg_temp.derive(p_depot int, p_first date, p_days text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_object_agg(x.unit || '/' || x.n,
           finance.fn_resolve_plan_schedule(p_depot, x.unit::finance.schedule_unit, x.n::smallint, NULL, p_first, p_days)
           - 'calendar_changed')
  FROM (VALUES ('week', 1), ('week', 2), ('week', 3), ('month', 1), ('month', 3), ('year', 1)) x(unit, n);
$f$;

DO $$
DECLARE
  v_settle INT; v_depot INT; v_other INT; v_first DATE; v_case RECORD; v_want JSONB; v_got JSONB; v_res JSONB;
  v_bank TEXT; v_n INT := 0;
BEGIN
  v_settle := (finance.fn_create_account('{"name":"Propkalender Geld","account_type":"cash"}'::jsonb)->>'account_id')::int;

  FOREACH v_bank IN ARRAY ARRAY['Beispielbank', 'Trade Republic'] LOOP
    v_depot := (finance.fn_create_account(jsonb_build_object('name','Propkalender ' || v_bank,'account_type','stocks_depot',
                  'bank', v_bank, 'settlement_id', v_settle))->>'account_id')::int;
    v_other := v_depot;
    FOR v_case IN SELECT * FROM (VALUES
        ('3,10,17,24', DATE '2027-03-10'), ('7,21', DATE '2027-05-21'), ('5', DATE '2027-06-05'),
        ('1,4,8,11,15,18,22,25', DATE '2027-08-04'), ('none', DATE '2027-09-13')) c(days, first_day)
    LOOP
      v_first := v_case.first_day;
      BEGIN
        v_want := pg_temp.derive(v_depot, v_first, v_case.days);
        v_res := finance.fn_resolve_plan_schedule(v_depot, 'month'::finance.schedule_unit, 1::smallint, NULL, v_first, v_case.days);
        IF NOT (v_res->>'ok')::boolean OR NOT (v_res->>'calendar_changed')::boolean THEN
          RAISE EXCEPTION 'FAIL D1 setup [%/%]: %', v_bank, v_case.days, v_res; END IF;
        PERFORM finance.fn_set_depot_plan_calendar(v_depot, v_res);

        v_got := pg_temp.derive(v_depot, v_first, NULL);
        IF v_got IS DISTINCT FROM v_want THEN
          RAISE EXCEPTION 'FAIL D1/D2 [%/%]: nach dem Speichern % statt %', v_bank, v_case.days, v_got, v_want; END IF;
        v_res := finance.fn_resolve_plan_schedule(v_depot, 'month'::finance.schedule_unit, 1::smallint, NULL, v_first, NULL);
        IF (v_res->>'calendar_changed')::boolean THEN
          RAISE EXCEPTION 'FAIL D1 [%/%]: gespeicherter Kalender gilt noch als neu: %', v_bank, v_case.days, v_res; END IF;

        PERFORM finance.fn_set_depot_plan_calendar(v_depot, '{"calendar_changed": false, "calendar": [6, 20]}'::jsonb);
        PERFORM finance.fn_set_depot_plan_calendar(v_depot, v_res);
        IF pg_temp.derive(v_depot, v_first, NULL) IS DISTINCT FROM v_want THEN
          RAISE EXCEPTION 'FAIL D3 [%/%]: ohne Aenderungs-Merker geschrieben', v_bank, v_case.days; END IF;
        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;

  -- Isolation: der Kalender eines Depots aendert die Ableitung eines anderen nicht
  v_depot := (finance.fn_create_account(jsonb_build_object('name','Propkalender Nachbar','account_type','stocks_depot',
                'bank','Beispielbank','settlement_id', v_settle))->>'account_id')::int;
  v_want := pg_temp.derive(v_other, DATE '2027-03-02', NULL);
  PERFORM finance.fn_set_depot_plan_calendar(v_depot, '{"calendar_changed": true, "calendar": [3, 17]}'::jsonb);
  IF pg_temp.derive(v_other, DATE '2027-03-02', NULL) IS DISTINCT FROM v_want THEN
    RAISE EXCEPTION 'FAIL D3 [Isolation]: fremdes Depot geaendert'; END IF;

  RAISE NOTICE 'PASS prop account calendar vs plan schedule [% Kalender]', v_n;
END $$;

ROLLBACK;
