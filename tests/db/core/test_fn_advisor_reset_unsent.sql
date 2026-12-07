-- tests/db/core/test_fn_advisor_reset_unsent.sql
-- core.fn_advisor_reset_unsent: scheitert der Versand der Waechter-Sammel-Meldung, verlieren genau ihre in diesem Lauf frisch
-- gesetzten Merker (Punkte + Erst-Merker) den Zustand "gemeldet"; der naechste Lauf meldet dieselben Punkte erneut.
-- Liste aus core.fn_advisor_alerts_cap (latched der behaltenen Punkte) + core.fn_advisor_review_evaluate (first_run_latched).
BEGIN;

CREATE OR REPLACE FUNCTION finance.fn__test_unsent_review(p_domain text, p_person_id text, p_obs jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('alerts', COALESCE(NULLIF(current_setting('test.alerts', true), ''), '[]')::jsonb, 'digest', '{}'::jsonb);
$$;
INSERT INTO core.advisors (domain, plan_context, review_fn, package) VALUES ('__unsent__', 'x', 'finance.fn__test_unsent_review', '__unsent__');

DO $$
DECLARE
  r jsonb; c jsonb; v jsonb; v_list jsonb;
BEGIN
  -- Erstlauf: vier Punkte, die Grenze behaelt drei; einer ist ein Mengen-Alarm mit einem schon gemeldeten Element
  PERFORM core.fn_should_notify('advisor:__unsent__', 's#old');
  PERFORM set_config('test.alerts', '[{"metric_key":"a","priority":100},{"metric_key":"b","priority":90},{"metric_key":"s","priority":80,"latch_keys":["old","new"]},{"metric_key":"cut","priority":1}]', true);
  r := core.fn_advisor_review_evaluate('__unsent__');
  IF (r->>'first_run')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [Erstlauf]: %', r; END IF;
  IF r->'first_run_latched' IS DISTINCT FROM '[{"source":"advisor:__unsent__","key":"__first_run__"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [evaluate liefert first_run_latched]: %', r; END IF;

  c := core.fn_advisor_alerts_cap(r->'alerts', true);
  IF jsonb_array_length(c->'latched') <> 3
     OR NOT (c->'latched') @> '[{"source":"advisor:__unsent__","key":"a"},{"source":"advisor:__unsent__","key":"b"},{"source":"advisor:__unsent__","key":"s#new"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [cap liefert latched der behaltenen Punkte, ohne den gekuerzten und ohne s#old]: %', c; END IF;

  -- Sendefehler: genau diese Merker zuruecknehmen
  v_list := (c->'latched') || (r->'first_run_latched');
  v := core.fn_advisor_reset_unsent(jsonb_build_object('latched', v_list));
  IF (v->>'ok')::boolean IS NOT TRUE OR jsonb_array_length(v->'reset') <> 4 THEN RAISE EXCEPTION 'FAIL [reset 4]: %', v; END IF;
  IF (SELECT count(*) FROM core.notification_state WHERE source = 'advisor:__unsent__' AND key IN ('a', 'b', 's#new', '__first_run__') AND state = 'ok') <> 4 THEN
    RAISE EXCEPTION 'FAIL [Merker wieder ok]'; END IF;
  IF (SELECT state FROM core.notification_state WHERE source = 'advisor:__unsent__' AND key = 's#old') <> 'fired' THEN
    RAISE EXCEPTION 'FAIL [frueher gemeldetes Element bleibt fired]'; END IF;

  -- Doppelt aufgerufen: kein Fehler, nichts mehr zurueckzunehmen
  v := core.fn_advisor_reset_unsent(jsonb_build_object('latched', v_list));
  IF (v->>'ok')::boolean IS NOT TRUE OR jsonb_array_length(v->'reset') <> 0 THEN RAISE EXCEPTION 'FAIL [idempotent]: %', v; END IF;

  -- Naechster Lauf meldet dieselben Punkte erneut (samt dem gekuerzten), wieder als Erstlauf
  r := core.fn_advisor_review_evaluate('__unsent__');
  IF (r->>'first_run')::boolean IS NOT TRUE
     OR (SELECT array_agg(e->>'metric_key' ORDER BY e->>'metric_key') FROM jsonb_array_elements(r->'alerts') e) <> ARRAY['a', 'b', 'cut', 's'] THEN
    RAISE EXCEPTION 'FAIL [naechster Lauf meldet erneut]: %', r; END IF;

  -- Ohne neuen Erstlauf: first_run_latched leer
  r := core.fn_advisor_review_evaluate('__unsent__');
  IF r->'first_run_latched' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [first_run_latched leer]: %', r; END IF;

  -- Nur Berater-Merker: eine fremde Quelle bleibt unberuehrt
  PERFORM core.fn_should_notify('knock:__unsent__', 'k');
  v := core.fn_advisor_reset_unsent('{"latched":[{"source":"knock:__unsent__","key":"k"}]}'::jsonb);
  IF jsonb_array_length(v->'reset') <> 0
     OR (SELECT state FROM core.notification_state WHERE source = 'knock:__unsent__' AND key = 'k') <> 'fired' THEN
    RAISE EXCEPTION 'FAIL [fremde Quelle unberuehrt]: %', v; END IF;

  -- Leere/fehlende Liste
  v := core.fn_advisor_reset_unsent('{}'::jsonb);
  IF (v->>'ok')::boolean IS NOT TRUE OR jsonb_array_length(v->'reset') <> 0 THEN RAISE EXCEPTION 'FAIL [leer]: %', v; END IF;

  RAISE NOTICE 'PASS fn_advisor_reset_unsent';
END $$;
ROLLBACK;
