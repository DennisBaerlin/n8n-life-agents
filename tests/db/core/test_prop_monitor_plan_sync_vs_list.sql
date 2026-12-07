-- tests/db/core/test_prop_monitor_plan_sync_vs_list.sql
-- Eigenschafts-Test: der Plan-Abgleich der Erinnerungen gegen Faelligkeit, Liste und Zaehler.
--   P1 Jede angelegte Erinnerung steht scharf mit ihrem Datum in der Liste, zaehlt mit und wird geprueft
--   P2 Verschieben ergibt dieselbe Sicht wie ein Abgleich, der gleich das neue Datum nennt
--   P3 Derselbe Abgleich noch einmal aendert nichts
--   P4 Wegraeumen nimmt die Erinnerung aus Faelligkeit und Zaehler; erneutes Nennen stellt die Sicht wieder her
--   P5 Ablehnen aendert weder Faelligkeit noch Zaehler und zeigt den Eintrag als abgelehnt; mit force entsteht die Sicht
--      eines Abgleichs ohne Ablehnung
-- Namen und Abstaende erfunden. Daten relativ zu heute.
BEGIN;

INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24'),
  ('core', 'advisor', 'reminder_deadline_warn_days', '6')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

CREATE FUNCTION pg_temp.sicht() RETURNS text LANGUAGE sql AS $f$
  SELECT (SELECT s.armed || '/' || s.fired FROM core.fn_monitor_trigger_summary('__prop_plan__') s)
      || ' | ' || COALESCE((SELECT string_agg(l.label || ':' || l.status || ':' || l.spec_summary, ', ' ORDER BY l.label, l.status)
                              FROM core.fn_list_monitor_triggers('__prop_plan__') l), '-')
      || ' | ' || COALESCE((SELECT string_agg(x.label, ', ' ORDER BY x.label) FROM agent.fn_monitor_due(now()) x
                             WHERE x.domain = '__prop_plan__'), '-');
$f$;

DO $$
DECLARE
  d CONSTANT text := '__prop_plan__';
  v_r jsonb; v_rem jsonb; v_base text; v_fresh text; v_gap int; v_deadline boolean; v_n int := 0;
  v_t date := core.fn_today();
BEGIN
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES (d, 'Eigenschaft', 'active', 1);

  FOREACH v_gap IN ARRAY ARRAY[0, 4, 90] LOOP
    FOREACH v_deadline IN ARRAY ARRAY[false, true] LOOP
      v_rem := jsonb_build_array(
        jsonb_build_object('label', 'Unterlagen sichten', 'remind_on', v_t + v_gap, 'deadline', v_deadline),
        jsonb_build_object('label', 'Beitrag ansehen', 'remind_on', v_t + v_gap + 11));

      BEGIN
        -- P1
        v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', v_rem));
        IF NOT (v_r->>'ok')::boolean OR jsonb_array_length(v_r->'created') <> 2 THEN RAISE EXCEPTION 'FAIL P1 sync: %', v_r; END IF;
        IF (SELECT s.armed FROM core.fn_monitor_trigger_summary(d) s) <> 2
           OR (SELECT count(*) FROM core.fn_list_monitor_triggers(d) l
                JOIN jsonb_array_elements(v_rem) x ON x->>'label' = l.label AND l.spec_summary = 'date ' || (x->>'remind_on')
               WHERE l.status = 'armed') <> 2
           OR (SELECT count(*) FROM agent.fn_monitor_due(now()) x WHERE x.domain = d) <> 2 THEN
          RAISE EXCEPTION 'FAIL P1 [+% deadline %]: %', v_gap, v_deadline, pg_temp.sicht(); END IF;
        v_base := pg_temp.sicht();

        -- P3
        v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', v_rem));
        IF (v_r->>'changes')::int <> 0 OR pg_temp.sicht() <> v_base THEN RAISE EXCEPTION 'FAIL P3: % / %', v_r, pg_temp.sicht(); END IF;

        -- P4
        v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'retire', jsonb_build_array(jsonb_build_object('label', 'Beitrag ansehen'))));
        IF jsonb_array_length(v_r->'retired') <> 1
           OR (SELECT s.armed FROM core.fn_monitor_trigger_summary(d) s) <> 1
           OR (SELECT count(*) FROM core.fn_list_monitor_triggers(d) l WHERE l.label = 'Beitrag ansehen' AND l.status = 'disabled') <> 1
           OR (SELECT count(*) FROM agent.fn_monitor_due(now() + interval '500 days') x WHERE x.domain = d) <> 1 THEN
          RAISE EXCEPTION 'FAIL P4 weg: % / %', v_r, pg_temp.sicht(); END IF;
        v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', v_rem));
        IF NOT (v_r->>'ok')::boolean OR pg_temp.sicht() <> v_base THEN
          RAISE EXCEPTION 'FAIL P4 zurueck [+%]: % statt %', v_gap, pg_temp.sicht(), v_base; END IF;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;

      -- P2 Soll: gleich das neue Datum
      BEGIN
        v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(
          jsonb_build_object('label', 'Unterlagen sichten', 'remind_on', v_t + v_gap + 33, 'deadline', v_deadline))));
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL P2 frisch: %', v_r; END IF;
        v_fresh := pg_temp.sicht();
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
      BEGIN
        v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(
          jsonb_build_object('label', 'Unterlagen sichten', 'remind_on', v_t + v_gap, 'deadline', v_deadline))));
        v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(
          jsonb_build_object('label', 'Unterlagen sichten', 'remind_on', v_t + v_gap + 33, 'deadline', v_deadline))));
        IF jsonb_array_length(v_r->'moved') <> 1 OR pg_temp.sicht() <> v_fresh THEN
          RAISE EXCEPTION 'FAIL P2 [+% deadline %]: verschoben % frisch %', v_gap, v_deadline, pg_temp.sicht(), v_fresh; END IF;
        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;

  -- P5
  v_rem := jsonb_build_array(jsonb_build_object('label', 'Mappe ordnen', 'remind_on', v_t + 25));
  BEGIN
    v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', v_rem));
    v_fresh := pg_temp.sicht();
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;
  v_base := pg_temp.sicht();
  v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'declined', v_rem));
  IF NOT (v_r->>'ok')::boolean
     OR (SELECT s.armed + s.fired FROM core.fn_monitor_trigger_summary(d) s) <> 0
     OR EXISTS (SELECT 1 FROM agent.fn_monitor_due(now() + interval '500 days') x WHERE x.domain = d)
     OR (SELECT count(*) FROM core.fn_list_monitor_triggers(d) l
          WHERE l.label = 'Mappe ordnen' AND l.status = 'declined' AND l.spec_summary = 'date ' || (v_t + 25)::text) <> 1 THEN
    RAISE EXCEPTION 'FAIL P5 abgelehnt: % / % (vorher %)', v_r, pg_temp.sicht(), v_base; END IF;
  v_r := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array((v_rem->0) || jsonb_build_object('force', true))));
  IF NOT (v_r->>'ok')::boolean OR pg_temp.sicht() <> v_fresh THEN
    RAISE EXCEPTION 'FAIL P5 force: % statt %', pg_temp.sicht(), v_fresh; END IF;

  IF v_n <> 6 THEN RAISE EXCEPTION 'FAIL P: nur % Lagen geprueft', v_n; END IF;
  RAISE NOTICE 'PASS prop monitor plan sync vs list [% Datums-Lagen, Ablehnung]', v_n;
END $$;

ROLLBACK;
