-- tests/db/core/test_prop_monitor_lifecycle_vs_due_list.sql
-- Eigenschafts-Test: Anlegen, Aendern und Loeschen eines Waechters gegen die Lese-Seiten (Faelligkeit, Liste, Zaehler).
--   L1 Anlegen fuegt genau einen scharfen Eintrag hinzu; ohne Starttermin ist er sofort faellig, mit Starttermin erst ab dem Tag
--   L2 Abschalten nimmt ihn aus Faelligkeit und Zaehler, Einschalten stellt den Stand nach dem Anlegen wieder her
--   L3 Aendern ergibt dieselbe Sicht wie ein Waechter, der gleich mit den neuen Werten angelegt wird
--   L4 Loeschen stellt die Sicht von vor dem Anlegen wieder her
-- Werte erfunden. Jeder Fall in einem eigenen Savepoint.
BEGIN;

INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

CREATE FUNCTION pg_temp.sicht(p_at timestamptz) RETURNS text LANGUAGE sql AS $f$
  SELECT (SELECT s.armed || '/' || s.fired FROM core.fn_monitor_trigger_summary('__prop_mon__') s)
      || ' | ' || COALESCE((SELECT string_agg(l.label || ':' || l.trigger_type || ':' || l.status || ':' || l.spec_summary, ', ' ORDER BY l.label)
                              FROM core.fn_list_monitor_triggers('__prop_mon__') l), '-')
      || ' | ' || COALESCE((SELECT string_agg(d.label, ', ' ORDER BY d.label) FROM agent.fn_monitor_due(p_at) d WHERE d.domain = '__prop_mon__'), '-');
$f$;

DO $$
DECLARE
  d CONSTANT text := '__prop_mon__';
  v_specs jsonb[];
  v_changes jsonb[];
  v_spec jsonb; v_chg jsonb; v_r jsonb; v_i int; v_n int := 0;
  v_before text; v_after text; v_fresh text; v_far timestamptz := now() + interval '400 days';
  v_armed int;
BEGIN
  v_specs := ARRAY[
    jsonb_build_object('trigger_type','threshold','acquisition_method','sql','acquisition_sql','SELECT 130',
                       'comparator','gte','threshold_value','170','check_interval','1 day'),
    jsonb_build_object('trigger_type','threshold','acquisition_method','web_search','acquisition_prompt','fiktiver Messwert',
                       'expected_unit','pt','comparator','lte','threshold_value','40','check_interval','2 weeks'),
    jsonb_build_object('trigger_type','drawdown','acquisition_method','web_search','acquisition_prompt','fiktiver Index',
                       'expected_unit','pt','drawdown_pct','13','check_interval','1 month'),
    jsonb_build_object('trigger_type','date','due_date',(core.fn_today() + 45)::text,'warn_days_before','6','check_interval','1 day'),
    jsonb_build_object('trigger_type','recurring_info','check_interval','3 months')];
  v_changes := ARRAY[
    jsonb_build_object('threshold_value','190','comparator','lte'),
    jsonb_build_object('threshold_value','55'),
    jsonb_build_object('drawdown_pct','21'),
    jsonb_build_object('due_date',(core.fn_today() + 80)::text),
    jsonb_build_object('check_interval','5 weeks')];

  -- ein Nachbar, der bei keinem Schritt verschwinden darf
  v_r := agent.fn_create_monitor_trigger(jsonb_build_object('domain', d, 'label', 'Nachbar', 'trigger_type', 'recurring_info', 'check_interval', '1 week'));
  IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L setup: %', v_r; END IF;

  FOR v_i IN 1..array_length(v_specs, 1) LOOP
    v_spec := v_specs[v_i] || jsonb_build_object('domain', d, 'label', 'Waechter');
    v_chg := v_changes[v_i];
    BEGIN
      v_before := pg_temp.sicht(now());
      SELECT s.armed INTO v_armed FROM core.fn_monitor_trigger_summary(d) s;

      -- L1 sofort faellig
      v_r := agent.fn_create_monitor_trigger(v_spec);
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L1 create %: %', v_i, v_r; END IF;
      IF (SELECT s.armed FROM core.fn_monitor_trigger_summary(d) s) <> v_armed + 1 OR (v_r->>'armed_count')::int <> v_armed + 1 THEN
        RAISE EXCEPTION 'FAIL L1 [%] Zaehler: % vor %, Rueckgabe %', v_i, (SELECT s.armed FROM core.fn_monitor_trigger_summary(d) s), v_armed, v_r; END IF;
      IF (SELECT count(*) FROM core.fn_list_monitor_triggers(d) l WHERE l.label = 'Waechter' AND l.status = 'armed') <> 1 THEN
        RAISE EXCEPTION 'FAIL L1 [%] Liste: %', v_i, pg_temp.sicht(now()); END IF;
      IF (SELECT count(*) FROM agent.fn_monitor_due(now()) x WHERE x.id = (v_r->>'trigger_id')::int) <> 1 THEN
        RAISE EXCEPTION 'FAIL L1 [%] nicht sofort faellig: %', v_i, pg_temp.sicht(now()); END IF;
      v_after := pg_temp.sicht(now());

      -- L2 abschalten und wieder einschalten
      v_r := agent.fn_set_monitor_trigger(jsonb_build_object('domain', d, 'label', 'Waechter', 'status', 'disabled'));
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L2 disable %: %', v_i, v_r; END IF;
      IF (SELECT s.armed FROM core.fn_monitor_trigger_summary(d) s) <> v_armed
         OR (SELECT count(*) FROM core.fn_list_monitor_triggers(d) l WHERE l.label = 'Waechter' AND l.status = 'disabled') <> 1
         OR EXISTS (SELECT 1 FROM agent.fn_monitor_due(v_far) x WHERE x.label = 'Waechter' AND x.domain = d) THEN
        RAISE EXCEPTION 'FAIL L2 [%] abgeschaltet: %', v_i, pg_temp.sicht(v_far); END IF;
      v_r := agent.fn_set_monitor_trigger(jsonb_build_object('domain', d, 'label', 'Waechter', 'status', 'armed'));
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L2 enable %: %', v_i, v_r; END IF;
      IF pg_temp.sicht(now()) IS DISTINCT FROM v_after THEN
        RAISE EXCEPTION 'FAIL L2 [%]: % statt %', v_i, pg_temp.sicht(now()), v_after; END IF;

      -- L4 loeschen
      v_r := agent.fn_delete_monitor_trigger(jsonb_build_object('domain', d, 'label', 'Waechter'));
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L4 delete %: %', v_i, v_r; END IF;
      IF pg_temp.sicht(now()) IS DISTINCT FROM v_before THEN
        RAISE EXCEPTION 'FAIL L4 [%]: % statt %', v_i, pg_temp.sicht(now()), v_before; END IF;

      -- L1 mit Starttermin: erst ab dem Tag faellig
      v_r := agent.fn_create_monitor_trigger(v_spec || jsonb_build_object('first_check', (core.fn_today() + 10)::text));
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L1 first_check %: %', v_i, v_r; END IF;
      IF EXISTS (SELECT 1 FROM agent.fn_monitor_due(now()) x WHERE x.id = (v_r->>'trigger_id')::int)
         OR (SELECT count(*) FROM agent.fn_monitor_due(now() + interval '11 days') x WHERE x.id = (v_r->>'trigger_id')::int) <> 1 THEN
        RAISE EXCEPTION 'FAIL L1 [%] Starttermin: jetzt % / spaeter %', v_i, pg_temp.sicht(now()), pg_temp.sicht(now() + interval '11 days'); END IF;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;

    -- L3 Soll: gleich mit den neuen Werten angelegt
    BEGIN
      v_r := agent.fn_create_monitor_trigger(v_spec || v_chg || jsonb_build_object('label', 'Waechter neu'));
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L3 frisch %: %', v_i, v_r; END IF;
      v_fresh := pg_temp.sicht(now());
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
    -- Ist: mit den alten Werten anlegen, dann aendern (samt Umbenennen)
    BEGIN
      v_r := agent.fn_create_monitor_trigger(v_spec);
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L3 setup %: %', v_i, v_r; END IF;
      v_r := agent.fn_set_monitor_trigger(v_chg || jsonb_build_object('domain', d, 'label', 'Waechter', 'new_label', 'Waechter neu'));
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L3 set %: %', v_i, v_r; END IF;
      IF pg_temp.sicht(now()) IS DISTINCT FROM v_fresh THEN
        RAISE EXCEPTION 'FAIL L3 [%]: geaendert % frisch %', v_i, pg_temp.sicht(now()), v_fresh; END IF;
      v_n := v_n + 1;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;

  IF v_n <> array_length(v_specs, 1) THEN RAISE EXCEPTION 'FAIL L: nur % Arten geprueft', v_n; END IF;
  RAISE NOTICE 'PASS prop monitor lifecycle vs due list [% Waechter-Arten]', v_n;
END $$;

ROLLBACK;
