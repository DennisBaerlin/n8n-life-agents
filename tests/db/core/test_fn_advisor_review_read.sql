-- tests/db/core/test_fn_advisor_review_read.sql
-- core.fn_advisor_review_read: voller Lagebericht ohne Merker; bewusst so entschiedene Alerts fehlen im Standard,
-- p_include_accepted liefert sie markiert; Stufe und acceptable entscheiden (core.fn_advisor_alert_accepted).
BEGIN;

CREATE OR REPLACE FUNCTION finance.fn__test_read_review(p_domain text, p_person_id text, p_obs jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('alerts', COALESCE(NULLIF(current_setting('test.alerts', true), ''), '[{"metric_key":"a"}]')::jsonb,
                              'digest', jsonb_build_object('lines', '[]'::jsonb, 'person', p_person_id));
$$;
INSERT INTO core.advisors (domain, plan_context, review_fn, package) VALUES ('__rd__', 'x', 'finance.fn__test_read_review', '__rd__');

DO $$
DECLARE r jsonb; v_before bigint;
BEGIN
  SELECT count(*) INTO v_before FROM core.notification_state;
  r := core.fn_advisor_review_read('__rd__', 'erika');
  IF NOT (r->>'ok')::boolean OR jsonb_array_length(r->'alerts') <> 1 OR r->'digest'->>'person' <> 'erika' THEN
    RAISE EXCEPTION 'FAIL [liefert Alarme und Digest]: %', r; END IF;
  IF (SELECT count(*) FROM core.notification_state) <> v_before THEN RAISE EXCEPTION 'FAIL [schreibt nie]'; END IF;

  r := core.fn_advisor_review_read('__nope__');
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [unbekannte Domain -> ok:false]: %', r; END IF;

  IF to_regprocedure('core.fn_advisor_review_read(text,text,jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [alte 3-arg-Signatur noch da]'; END IF;

  -- bewusst so: acc (abwaehlbar, Eintrag) fehlt im Standard; stufe hat eine neue Stufe; fix ist nicht abwaehlbar;
  -- fremd gehoert einer anderen Person
  PERFORM set_config('test.alerts', '[{"metric_key":"acc","acceptable":true},'
    || '{"metric_key":"stufe","acceptable":true,"latch_keys":["b2"]},'
    || '{"metric_key":"fix"},{"metric_key":"fremd","acceptable":true}]', true);
  INSERT INTO agent.advisor_accepted_alerts (domain, package, person_id, metric_key, latch_keys, note) VALUES
    ('__rd__', 'core', NULL, 'acc', NULL, 'weil so'),
    ('__rd__', 'core', NULL, 'stufe', '["b1"]', 'alte Stufe'),
    ('__rd__', 'core', NULL, 'fix', NULL, 'alter Eintrag'),
    ('__rd__', 'core', 'lena', 'fremd', NULL, 'andere Person');
  r := core.fn_advisor_review_read('__rd__');
  IF (SELECT array_agg(a->>'metric_key' ORDER BY a->>'metric_key') FROM jsonb_array_elements(r->'alerts') a) <> ARRAY['fix', 'fremd', 'stufe'] THEN
    RAISE EXCEPTION 'FAIL [Standard laesst nur passend Angenommenes weg]: %', r; END IF;
  r := core.fn_advisor_review_read('__rd__', NULL, '{}'::jsonb, true);
  IF jsonb_array_length(r->'alerts') <> 4 OR r->'alerts'->0->'accepted'->>'note' <> 'weil so' OR r->'alerts'->0->'accepted'->>'accepted_at' IS NULL
     OR r->'alerts'->1 ? 'accepted' THEN
    RAISE EXCEPTION 'FAIL [include_accepted markiert]: %', r; END IF;
  RAISE NOTICE 'PASS fn_advisor_review_read';
END $$;
ROLLBACK;
