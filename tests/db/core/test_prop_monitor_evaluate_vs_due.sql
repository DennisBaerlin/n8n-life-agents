-- tests/db/core/test_prop_monitor_evaluate_vs_due.sql
-- Eigenschafts-Test: Auswertung und Ruecknahme nach Sendefehler gegen Faelligkeit, Liste und Zaehler.
--   E1 Die Auswertung prueft genau die vorher faelligen Waechter; danach ist zum selben Zeitpunkt nichts mehr faellig
--   E2 Die als ausgeloest gemeldeten Waechter sind genau die, die Liste und Zaehler als ausgeloest zeigen
--   R1 Ruecknahme nach Sendefehler stellt Liste und Zaehler von vor dem Lauf wieder her, und der naechste faellige Lauf
--      meldet dieselben Waechter erneut
--   R2 Ein nicht zugestellter Problembericht kommt im naechsten Lauf genau einmal wieder
-- Werte erfunden. Das Erinnerungs-Fenster steht auf ganztags, damit der Test von der Uhrzeit unabhaengig ist.
BEGIN;

INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

CREATE FUNCTION pg_temp.liste() RETURNS text LANGUAGE sql AS $f$
  SELECT (SELECT s.armed || '/' || s.fired FROM core.fn_monitor_trigger_summary('__prop_eval__') s)
      || ' | ' || COALESCE((SELECT string_agg(l.label || ':' || l.status || ':' || l.spec_summary, ', ' ORDER BY l.label)
                              FROM core.fn_list_monitor_triggers('__prop_eval__') l), '-');
$f$;
CREATE FUNCTION pg_temp.faellig(p_at timestamptz) RETURNS text LANGUAGE sql AS $f$
  SELECT COALESCE(string_agg(x.label, ', ' ORDER BY x.label), '-') FROM agent.fn_monitor_due(p_at) x WHERE x.domain = '__prop_eval__';
$f$;
CREATE FUNCTION pg_temp.labels(p jsonb) RETURNS text LANGUAGE sql AS $f$
  SELECT COALESCE(string_agg(e->>'label', ', ' ORDER BY e->>'label'), '-') FROM jsonb_array_elements(p) e WHERE e->>'domain' = '__prop_eval__';
$f$;

DO $$
DECLARE
  d CONSTANT text := '__prop_eval__';
  v_level int; v_r jsonb; v_ev jsonb; v_ev2 jsonb; v_x jsonb;
  v_before text; v_due text; v_fired text; v_n int := 0;
  v_armed int; v_ndue int; v_nfired int; v_ids jsonb;
BEGIN
  FOREACH v_level IN ARRAY ARRAY[60, 140, 260] LOOP
    BEGIN
      FOREACH v_x IN ARRAY ARRAY[
          jsonb_build_object('label','Oben','trigger_type','threshold','acquisition_method','sql','acquisition_sql','SELECT ' || v_level,
                             'comparator','gte','threshold_value','170'),
          jsonb_build_object('label','Unten','trigger_type','threshold','acquisition_method','sql','acquisition_sql','SELECT ' || v_level,
                             'comparator','lte','threshold_value','90'),
          jsonb_build_object('label','Termin heute','trigger_type','date','due_date',core.fn_today()::text),
          jsonb_build_object('label','Termin spaeter','trigger_type','date','due_date',(core.fn_today() + 50)::text,'warn_days_before','5'),
          jsonb_build_object('label','Termin Vorwarnung','trigger_type','date','due_date',(core.fn_today() + 8)::text,'warn_days_before','12'),
          jsonb_build_object('label','Info','trigger_type','recurring_info')] LOOP
        v_r := agent.fn_create_monitor_trigger(v_x || jsonb_build_object('domain', d, 'check_interval', '1 day'));
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL E setup: %', v_r; END IF;
      END LOOP;

      v_before := pg_temp.liste();
      v_due := pg_temp.faellig(now());
      SELECT count(*) INTO v_ndue FROM agent.fn_monitor_due(now());
      SELECT s.armed INTO v_armed FROM core.fn_monitor_trigger_summary(d) s;

      -- E1/E2
      v_ev := agent.fn_monitor_evaluate(jsonb_build_object('now', now()));
      IF (v_ev->>'checked')::int <> v_ndue THEN
        RAISE EXCEPTION 'FAIL E1 [Wert %]: geprueft %, faellig waren % (%)', v_level, v_ev->>'checked', v_ndue, v_due; END IF;
      IF pg_temp.faellig(now()) <> '-' THEN
        RAISE EXCEPTION 'FAIL E1 [Wert %]: noch faellig %', v_level, pg_temp.faellig(now()); END IF;
      v_fired := pg_temp.labels(v_ev->'fired');
      SELECT count(*) INTO v_nfired FROM jsonb_array_elements(v_ev->'fired') e WHERE e->>'domain' = d;
      IF v_fired IS DISTINCT FROM (SELECT COALESCE(string_agg(l.label, ', ' ORDER BY l.label), '-')
                                     FROM core.fn_list_monitor_triggers(d) l WHERE l.status = 'fired')
         OR (SELECT s.fired FROM core.fn_monitor_trigger_summary(d) s) <> v_nfired
         OR (SELECT s.armed FROM core.fn_monitor_trigger_summary(d) s) <> v_armed - v_nfired THEN
        RAISE EXCEPTION 'FAIL E2 [Wert %]: gemeldet %, Liste %', v_level, v_fired, pg_temp.liste(); END IF;
      IF v_nfired < 1 THEN RAISE EXCEPTION 'FAIL E2 [Wert %]: nichts ausgeloest, Fall prueft nichts', v_level; END IF;

      -- R1
      SELECT jsonb_agg((e->>'id')::int) INTO v_ids FROM jsonb_array_elements(v_ev->'fired') e WHERE e->>'domain' = d;
      v_r := agent.fn_monitor_reset_unsent(jsonb_build_object('trigger_ids', v_ids));
      IF jsonb_array_length(v_r->'reset') <> v_nfired OR pg_temp.liste() IS DISTINCT FROM v_before THEN
        RAISE EXCEPTION 'FAIL R1 [Wert %]: % statt % (%)', v_level, pg_temp.liste(), v_before, v_r; END IF;
      IF (SELECT count(*) FROM agent.fn_monitor_due(now()) x WHERE x.domain = d AND x.trigger_type = 'date')
         <> (SELECT count(*) FROM jsonb_array_elements(v_ev->'fired') e WHERE e->>'domain' = d AND e->>'trigger_type' = 'date') THEN
        RAISE EXCEPTION 'FAIL R1 [Wert %]: Termine nicht sofort wieder faellig: %', v_level, pg_temp.faellig(now()); END IF;
      v_ev2 := agent.fn_monitor_evaluate(jsonb_build_object('now', now() + interval '1 day 1 hour'));
      IF pg_temp.labels(v_ev2->'fired') IS DISTINCT FROM v_fired THEN
        RAISE EXCEPTION 'FAIL R1 [Wert %]: zweiter Lauf % statt %', v_level, pg_temp.labels(v_ev2->'fired'), v_fired; END IF;
      v_n := v_n + 1;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;

  -- R2: Beschaffung liefert keine Zahl -> Problembericht
  v_r := agent.fn_create_monitor_trigger(jsonb_build_object('domain', d, 'label', 'Ohne Wert', 'trigger_type', 'threshold',
    'acquisition_method', 'sql', 'acquisition_sql', 'SELECT NULL::numeric', 'comparator', 'gte', 'threshold_value', '170', 'check_interval', '1 week'));
  IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R2 setup: %', v_r; END IF;
  v_ev := agent.fn_monitor_evaluate(jsonb_build_object('now', now(), 'fail_alert_streak', 1));
  IF pg_temp.labels(v_ev->'problems') <> 'Ohne Wert' THEN RAISE EXCEPTION 'FAIL R2 erster Bericht: %', v_ev; END IF;
  v_r := agent.fn_monitor_reset_unsent(jsonb_build_object('problem_ids',
    (SELECT jsonb_agg((e->>'id')::int) FROM jsonb_array_elements(v_ev->'problems') e WHERE e->>'domain' = d)));
  IF jsonb_array_length(v_r->'problems_pending') <> 1 THEN RAISE EXCEPTION 'FAIL R2 reset: %', v_r; END IF;
  IF pg_temp.faellig(now()) <> '-' THEN RAISE EXCEPTION 'FAIL R2: Ruecknahme eines Berichts macht nichts faellig: %', pg_temp.faellig(now()); END IF;
  v_ev := agent.fn_monitor_evaluate(jsonb_build_object('now', now(), 'fail_alert_streak', 1));
  IF pg_temp.labels(v_ev->'problems') <> 'Ohne Wert' OR (v_ev->>'checked')::int <> 0 THEN
    RAISE EXCEPTION 'FAIL R2 nachgereicht: %', v_ev; END IF;
  v_ev := agent.fn_monitor_evaluate(jsonb_build_object('now', now(), 'fail_alert_streak', 1));
  IF pg_temp.labels(v_ev->'problems') <> '-' THEN RAISE EXCEPTION 'FAIL R2 doppelt gemeldet: %', v_ev; END IF;

  IF v_n <> 3 THEN RAISE EXCEPTION 'FAIL E: nur % Werte geprueft', v_n; END IF;
  RAISE NOTICE 'PASS prop monitor evaluate vs due [% Wertlagen, Problembericht]', v_n;
END $$;

ROLLBACK;
