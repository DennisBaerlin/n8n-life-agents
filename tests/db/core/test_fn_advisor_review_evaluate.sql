-- tests/db/core/test_fn_advisor_review_evaluate.sql
-- Der generische Core-Eval-/Latch-Wrapper core.fn_advisor_review_evaluate. Isoliert die Latch-
-- Logik von der finance-Review-fn ueber einen Stub-Reviewer, dessen alerts via GUC test.alerts gesteuert
-- werden (db_test hat kein seed_data -> die core.advisors-Zeile + der Stub werden im Test angelegt).
-- (Der Latch lebt in der geteilten core.notification_state, source='advisor:'||domain, state 'fired'.)
--   (1) Erst-Breach -> send=true + state='fired'
--   (2) gleicher Breach erneut -> send=false (still, Latch haelt)
--   (3) wieder im Band (leeres alerts) -> Reconcile raeumt die Zeile (Re-Arm)
--   (4) Re-Breach -> send=true (Latch hat re-armed)
--   (5) Reconcile-GC: A+B breachen -> beide Zeilen; dann nur A -> B-Zeile geloescht, A bleibt
--   (6) unbekannte Domain -> ok=false
BEGIN;

-- Stub-Reviewer: liefert das per GUC gesetzte alerts-Array (Default leer); digest leer.
-- Uniform 3-arg (p_domain, p_person_id, p_obs) — der Wrapper dispatcht 3-arg; der Stub ignoriert person_id.
CREATE OR REPLACE FUNCTION finance.fn__test_advisor_review(p_domain text, p_person_id text, p_obs jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'alerts', COALESCE(NULLIF(current_setting('test.alerts', true), ''), '[]')::jsonb,
        'digest', '{}'::jsonb);
$$;

INSERT INTO core.advisors (domain, plan_context, review_fn, package)
VALUES ('__test__', 'x', 'finance.fn__test_advisor_review', '__test__');

INSERT INTO core.config (package, category, key, value) VALUES ('core', 'general', 'morning_retry_minutes', '30')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

DO $$
DECLARE
  r       jsonb;
  v_cnt   int;
  alert_a text := '[{"metric_key":"alloc:sp500","kind":"alloc","value":80,"target":85,"drift":5}]';
  alert_b text := '[{"metric_key":"emergency_reserve","kind":"emergency_reserve","value":1000,"target":20000,"drift":19000}]';
  alert_ab text := '[{"metric_key":"alloc:sp500","kind":"alloc","value":80,"target":85,"drift":5},'
                || '{"metric_key":"emergency_reserve","kind":"emergency_reserve","value":1000,"target":20000,"drift":19000}]';
BEGIN
  -- (1) Erst-Breach
  PERFORM set_config('test.alerts', alert_a, true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF NOT (r->>'send')::boolean OR jsonb_array_length(r->'alerts') <> 1 THEN
    RAISE EXCEPTION 'FAIL [1]: Erst-Breach send=% alerts=%', r->>'send', r->'alerts';
  END IF;
  IF (SELECT state FROM core.notification_state WHERE source='advisor:__test__' AND key='alloc:sp500')
       IS DISTINCT FROM 'fired' THEN
    RAISE EXCEPTION 'FAIL [1b]: Latch-Zeile advisor:__test__/alloc:sp500 nicht fired'; END IF;
  RAISE NOTICE 'PASS [Erst-Breach -> send + state=fired]';

  -- (1c) Punkt mit eigener Meldung: hier weder gesendet noch gemerkt, auch neben einem anderen Punkt; ein Merker von frueher bleibt,
  --      solange die Lage besteht (sonst kaeme sie einmal doppelt), bei latch_keys je Element
  PERFORM core.fn_should_notify('advisor:__test__', 'own:2'), core.fn_should_notify('advisor:__test__', 'own:3#a'), core.fn_should_notify('advisor:__test__', 'own:3#weg');
  PERFORM set_config('test.alerts', (alert_a::jsonb || '[{"metric_key":"own:1","kind":"own","own_message":true},{"metric_key":"own:2","kind":"own","own_message":true},
    {"metric_key":"own:3","kind":"own","own_message":true,"latch_keys":["a","b"]}]'::jsonb)::text, true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean OR EXISTS (SELECT 1 FROM core.notification_state WHERE source='advisor:__test__' AND key='own:1')
     OR NOT core.fn_notify_told('advisor:__test__', 'own:2')
     OR (SELECT string_agg(key, ',') FROM core.notification_state WHERE source='advisor:__test__' AND key LIKE 'own:3%') IS DISTINCT FROM 'own:3#a' THEN
    RAISE EXCEPTION 'FAIL [1c]: eigene Meldung ueber den Waechter: %', r; END IF;
  RAISE NOTICE 'PASS [own_message -> nie ueber den Waechter]';

  -- (2) gleicher Breach erneut -> still
  PERFORM set_config('test.alerts', alert_a, true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean THEN RAISE EXCEPTION 'FAIL [2]: Wiederhol-Breach send=true (Latch haelt nicht)'; END IF;
  RAISE NOTICE 'PASS [Wiederhol-Breach -> still]';

  -- (3) wieder im Band -> Reconcile raeumt
  PERFORM set_config('test.alerts', '[]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean THEN RAISE EXCEPTION 'FAIL [3]: in-band send=true'; END IF;
  SELECT count(*) INTO v_cnt FROM core.notification_state WHERE source='advisor:__test__' AND key <> '__first_run__';
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL [3b]: stale State-Zeile nicht geraeumt (%)', v_cnt; END IF;
  RAISE NOTICE 'PASS [wieder im Band -> Reconcile raeumt + Re-Arm]';

  -- (4) Re-Breach nach Re-Arm -> send
  PERFORM set_config('test.alerts', alert_a, true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF NOT (r->>'send')::boolean THEN RAISE EXCEPTION 'FAIL [4]: Re-Breach send=false (Re-Arm griff nicht)'; END IF;
  RAISE NOTICE 'PASS [Re-Breach nach Re-Arm -> send]';

  -- (5) Reconcile-GC: A+B -> beide; dann nur A -> B weg, A bleibt
  PERFORM set_config('test.alerts', alert_ab, true);
  PERFORM core.fn_advisor_review_evaluate('__test__');
  SELECT count(*) INTO v_cnt FROM core.notification_state WHERE source='advisor:__test__' AND key <> '__first_run__';
  IF v_cnt <> 2 THEN RAISE EXCEPTION 'FAIL [5a]: A+B nicht beide gelatcht (%)', v_cnt; END IF;
  PERFORM set_config('test.alerts', alert_a, true);
  PERFORM core.fn_advisor_review_evaluate('__test__');
  SELECT count(*) INTO v_cnt FROM core.notification_state
    WHERE source='advisor:__test__' AND key='emergency_reserve';
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL [5b]: stale B-Key nicht geGC-t'; END IF;
  SELECT count(*) INTO v_cnt FROM core.notification_state
    WHERE source='advisor:__test__' AND key='alloc:sp500';
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL [5c]: A-Key faelschlich geloescht'; END IF;
  RAISE NOTICE 'PASS [Reconcile-GC: stale Key geraeumt, aktiver bleibt]';

  -- (6) unbekannte Domain -> ok=false
  r := core.fn_advisor_review_evaluate('__nope__');
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [6]: unbekannte Domain ok=true'; END IF;
  RAISE NOTICE 'PASS [unbekannte Domain -> ok=false, graceful]';

  -- (7) Person-Faecherung: zwei Personen latchen unabhaengig (source 'advisor:__test__:<pid>'); der
  -- 1-Arg-Call (person NULL, Tests 1-6) bleibt byte-gleich 'advisor:__test__'. Reconcile-GC person-isoliert.
  PERFORM set_config('test.alerts', alert_a, true);
  r := core.fn_advisor_review_evaluate('__test__', 'erika');
  IF NOT (r->>'send')::boolean THEN RAISE EXCEPTION 'FAIL [7a] erika Erst-Breach send=false'; END IF;
  r := core.fn_advisor_review_evaluate('__test__', 'lena');   -- eigener Latch -> send trotz erikas fired-Zeile
  IF NOT (r->>'send')::boolean THEN RAISE EXCEPTION 'FAIL [7b] lena Erst-Breach send=false (Latch nicht person-getrennt)'; END IF;
  SELECT count(*) INTO v_cnt FROM core.notification_state WHERE source='advisor:__test__:erika' AND key='alloc:sp500';
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL [7c] erika person-source-Zeile fehlt (%)', v_cnt; END IF;
  SELECT count(*) INTO v_cnt FROM core.notification_state WHERE source='advisor:__test__:lena' AND key='alloc:sp500';
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL [7d] lena person-source-Zeile fehlt (%)', v_cnt; END IF;
  r := core.fn_advisor_review_evaluate('__test__', 'erika');  -- still (eigener Latch haelt)
  IF (r->>'send')::boolean THEN RAISE EXCEPTION 'FAIL [7e] erika Wiederhol-Breach send=true'; END IF;
  -- erika wieder im Band -> Reconcile raeumt nur erikas person-source, lena bleibt
  PERFORM set_config('test.alerts', '[]', true);
  PERFORM core.fn_advisor_review_evaluate('__test__', 'erika');
  SELECT count(*) INTO v_cnt FROM core.notification_state WHERE source='advisor:__test__:erika' AND key <> '__first_run__';
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL [7f] erika-Reconcile raeumte die eigene person-source nicht (%)', v_cnt; END IF;
  SELECT count(*) INTO v_cnt FROM core.notification_state WHERE source='advisor:__test__:lena' AND key <> '__first_run__';
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL [7g] lena-Zeile faelschlich vom erika-Reconcile geraeumt (%)', v_cnt; END IF;
  RAISE NOTICE 'PASS [7] Person-Faecherung: getrennte Latches je person-source + Reconcile-GC person-isoliert (M2)';
END $$;

-- (8) latch_keys: ein Mengen-Alarm (z. B. data_quality "Positionen ohne Anlageklasse")
--     latcht je Element (metric_key#k) -> neu, sobald ein Element neu ist; gleiche Menge still; verschwundene Elemente
--     re-armt der Reconcile; leeres latch_keys = Latch je metric_key.
DO $$
DECLARE r jsonb; v_cnt int;
BEGIN
  DELETE FROM core.notification_state WHERE source = 'advisor:__test__';
  PERFORM set_config('test.alerts', '[{"metric_key":"data_quality","kind":"dq","latch_keys":["11","12"]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [8a erste Menge -> send]: %', r; END IF;
  SELECT count(*) INTO v_cnt FROM core.notification_state WHERE source = 'advisor:__test__' AND key IN ('data_quality#11', 'data_quality#12');
  IF v_cnt <> 2 THEN RAISE EXCEPTION 'FAIL [8a Latch je Element erwartet, % Zeilen]', v_cnt; END IF;

  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [8b gleiche Menge -> still]: %', r; END IF;

  PERFORM set_config('test.alerts', '[{"metric_key":"data_quality","kind":"dq","latch_keys":["11","12","13"]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean IS NOT TRUE OR jsonb_array_length(r->'alerts') <> 1 THEN
    RAISE EXCEPTION 'FAIL [8c neues Element -> send (ein Alert)]: %', r; END IF;

  PERFORM set_config('test.alerts', '[{"metric_key":"data_quality","kind":"dq","latch_keys":["13"]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [8d Element weg -> still]: %', r; END IF;
  SELECT count(*) INTO v_cnt FROM core.notification_state WHERE source = 'advisor:__test__' AND key = 'data_quality#11';
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL [8d verschwundenes Element re-armt (Zeile weg)]'; END IF;

  PERFORM set_config('test.alerts', '[{"metric_key":"data_quality","kind":"dq","latch_keys":["13","11"]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [8e Wiederkehr -> send]: %', r; END IF;

  PERFORM set_config('test.alerts', '[{"metric_key":"data_quality","kind":"dq","latch_keys":[]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean IS NOT TRUE OR NOT EXISTS (SELECT 1 FROM core.notification_state
       WHERE source = 'advisor:__test__' AND key = 'data_quality') THEN
    RAISE EXCEPTION 'FAIL [8f leeres latch_keys = metric_key-Latch]: %', r; END IF;
  RAISE NOTICE 'PASS [8] latch_keys: je Element gelatcht, neues Element meldet, gleiche Menge still';
END $$;

-- (9) told_keys: Merker zuerst, gesagte Lage meldet nicht; erster Lauf.
DO $$
DECLARE r jsonb;
BEGIN
  DELETE FROM core.notification_state WHERE source LIKE 'advisor:__test__%' OR source = 'fold:told';

  -- gesagt -> kein Alarm, Merker fired, send=false; Erst-Merker bleibt unverbraucht
  PERFORM core.fn_should_notify('fold:told', 'k1', interval '3 days');
  PERFORM set_config('test.alerts', '[{"metric_key":"m1","told_keys":[{"source":"fold:told","key":"k1"}]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean OR jsonb_array_length(r->'alerts') <> 0 THEN RAISE EXCEPTION 'FAIL [9a told -> kein Alarm]: %', r; END IF;
  IF (SELECT state FROM core.notification_state WHERE source = 'advisor:__test__' AND key = 'm1') <> 'fired' THEN
    RAISE EXCEPTION 'FAIL [9a Merker fired]'; END IF;
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'advisor:__test__' AND key = '__first_run__') THEN
    RAISE EXCEPTION 'FAIL [9a alle told: Erst-Merker unverbraucht]'; END IF;

  -- abgelaufener Fold-Merker -> Alarm
  DELETE FROM core.notification_state WHERE source = 'advisor:__test__';
  UPDATE core.notification_state SET expires_at = now() - interval '1 minute' WHERE source = 'fold:told' AND key = 'k1';
  r := core.fn_advisor_review_evaluate('__test__');
  IF jsonb_array_length(r->'alerts') <> 1 THEN RAISE EXCEPTION 'FAIL [9b abgelaufen -> Alarm]: %', r; END IF;
  IF (r->>'first_run')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [9b first_run]: %', r; END IF;

  -- latch_key trifft nur ein Element, das andere meldet
  DELETE FROM core.notification_state WHERE source = 'advisor:__test__';
  PERFORM core.fn_should_notify('fold:told', 'res:1', interval '3 days');
  PERFORM set_config('test.alerts', '[{"metric_key":"res","latch_keys":["1","2"],"told_keys":[{"source":"fold:told","key":"res:1","latch_key":"1"}]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF jsonb_array_length(r->'alerts') <> 1 THEN RAISE EXCEPTION 'FAIL [9c anderes Element meldet]: %', r; END IF;
  IF r->'alerts'->0->'_latched' <> '[{"source":"advisor:__test__","key":"res#2"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [9c nur das nicht gesagte Element frisch]: %', r->'alerts'->0->'_latched'; END IF;
  -- alle Elemente gesagt -> still
  DELETE FROM core.notification_state WHERE source = 'advisor:__test__';
  PERFORM set_config('test.alerts', '[{"metric_key":"res","latch_keys":["1"],"told_keys":[{"source":"fold:told","key":"res:1","latch_key":"1"}]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF jsonb_array_length(r->'alerts') <> 0 THEN RAISE EXCEPTION 'FAIL [9d Element gesagt -> still]: %', r; END IF;

  -- erster Lauf: alle vier, alle Merker; naechster Lauf first_run=false; leerer Lauf verbraucht nichts; Reconcile laesst Erst-Merker
  DELETE FROM core.notification_state WHERE source = 'advisor:__test__';
  PERFORM set_config('test.alerts', '[]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'first_run')::boolean IS NOT FALSE
     OR EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'advisor:__test__') THEN
    RAISE EXCEPTION 'FAIL [9e leerer erster Lauf verbraucht nichts]: %', r; END IF;

  PERFORM set_config('test.alerts', '[{"metric_key":"a"},{"metric_key":"b"},{"metric_key":"c"},{"metric_key":"d"}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF jsonb_array_length(r->'alerts') <> 4 OR (r->>'first_run')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [9f vier + first_run]: %', r; END IF;
  IF (SELECT count(*) FROM core.notification_state WHERE source = 'advisor:__test__' AND state = 'fired') <> 5 THEN
    RAISE EXCEPTION 'FAIL [9f alle Merker + Erst-Merker]'; END IF;

  PERFORM set_config('test.alerts', '[]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF NOT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'advisor:__test__' AND key = '__first_run__') THEN
    RAISE EXCEPTION 'FAIL [9g Reconcile loescht Erst-Merker nicht]'; END IF;

  PERFORM set_config('test.alerts', '[{"metric_key":"z"}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'first_run')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [9h naechster Lauf first_run=false]: %', r; END IF;
  RAISE NOTICE 'PASS [9] told_keys + erster Lauf';
END $$;

-- Merker mit Frist
INSERT INTO core.advisors (domain, plan_context, review_fn, package, own_review_cron)
VALUES ('__tb2__', 'x', 'finance.fn__test_advisor_review', '__test__', FALSE), ('__tbo__', 'x', 'finance.fn__test_advisor_review', '__test__', TRUE);
DO $$
DECLARE
  r jsonb;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'tb fixture', NULL, 'lazy', E'## f',
          jsonb_build_object('managed_by','agent','facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','__tb_o__','first_name','TB','last_name','O','role','owner','birth_date','1980-01-01','telegram_user_id',7911,'as_of','2026-11-01'),
            jsonb_build_object('person_id','__tb_p__','first_name','TB','last_name','P','role','partner','birth_date','1982-01-01','telegram_user_id',7912,'as_of','2026-11-01')))))
  ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
  DELETE FROM core.proactive_budget;
  DELETE FROM core.notification_state WHERE source LIKE 'advisor:__t%';
  -- neue Meldung: nur mit Frist reserviert (core.fn_morning_done schreibt sie nach dem Senden fest), kein eigener Tagesplatz
  PERFORM set_config('test.alerts', '[{"metric_key":"m1"}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF NOT (r->>'send')::boolean OR (r->>'first_run')::boolean IS NOT TRUE OR EXISTS (SELECT 1 FROM core.proactive_budget) THEN RAISE EXCEPTION 'FAIL [B1]: %', r; END IF;
  IF (SELECT count(*) FROM core.notification_state WHERE source = 'advisor:__test__' AND key IN ('m1', '__first_run__') AND expires_at = now() + interval '30 minutes') <> 2 THEN
    RAISE EXCEPTION 'FAIL [B1 Frist]'; END IF;
  IF (core.fn_advisor_review_evaluate('__test__')->>'send')::boolean THEN RAISE EXCEPTION 'FAIL [B2 unterwegs]'; END IF;
  -- der Lauf starb vor dem Senden: nach der Frist ist die Meldung wieder neu
  UPDATE core.notification_state SET expires_at = now() - interval '1 minute' WHERE source = 'advisor:__test__';
  r := core.fn_advisor_review_evaluate('__test__');
  IF NOT (r->>'send')::boolean OR (r->>'first_run')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [B3 nach der Frist]: %', r; END IF;
  -- anderswo schon gesagt: sofort fest, sonst kaeme sie nach der Frist doch
  DELETE FROM core.notification_state WHERE source LIKE 'advisor:__t%';
  PERFORM core.fn_should_notify('__ext__', 'k');
  PERFORM set_config('test.alerts', '[{"metric_key":"m3","told_keys":[{"source":"__ext__","key":"k"}]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean OR NOT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'advisor:__test__' AND key = 'm3' AND state = 'fired' AND expires_at IS NULL) THEN
    RAISE EXCEPTION 'FAIL [B4 gesagt]: %', r; END IF;
  RAISE NOTICE 'PASS test_fn_advisor_review_evaluate Frist';
END $$;

-- Bewusst so entschieden (agent.advisor_accepted_alerts): weglassen nur bei acceptable + passender Stufe, Pflege der Liste
DO $$
DECLARE r jsonb;
BEGIN
  DELETE FROM core.notification_state WHERE source LIKE 'advisor:__t%';
  INSERT INTO agent.advisor_accepted_alerts (domain, package, person_id, metric_key, latch_keys, note) VALUES
    ('__test__', 'core', NULL, 'acc', NULL, 'weil so'),
    ('__test__', 'core', NULL, 'stufe', '["b1"]', 'Stufe 1'),
    ('__test__', 'core', NULL, 'nicht_mehr', NULL, 'war mal abwaehlbar'),
    ('__test__', 'core', NULL, 'luecke', NULL, 'kurz weg'),
    ('__test__', 'core', NULL, 'lange_weg', NULL, 'lange weg'),
    ('__test__', 'core', 'lena', 'fremd', NULL, 'andere Person'),
    ('__tb2__', 'core', NULL, 'acc2', NULL, 'andere Domain');
  UPDATE agent.advisor_accepted_alerts SET last_seen_at = now() - interval '3 days' WHERE metric_key = 'luecke';
  UPDATE agent.advisor_accepted_alerts SET last_seen_at = now() - interval '8 days' WHERE metric_key IN ('lange_weg', 'acc');
  PERFORM set_config('test.alerts', '[{"metric_key":"acc","acceptable":true},{"metric_key":"stufe","acceptable":true,"latch_keys":["b1"]}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (r->>'send')::boolean OR EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'advisor:__test__' AND key IN ('acc', 'stufe#b1')) THEN
    RAISE EXCEPTION 'FAIL [A1 angenommen: kein Merker] %', r; END IF;
  -- passender Eintrag frischt auf (acc war 8 Tage alt und bleibt)
  IF NOT EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE domain = '__test__' AND metric_key = 'acc' AND last_seen_at > now() - interval '1 minute') THEN
    RAISE EXCEPTION 'FAIL [A2 last_seen_at aufgefrischt]'; END IF;
  -- Anlass weg: < 7 Tage bleibt, >= 7 Tage weg; fremde Person/Domain unberuehrt
  IF NOT EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE metric_key = 'luecke')
     OR EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE metric_key = 'lange_weg')
     OR NOT EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE metric_key = 'fremd')
     OR NOT EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE metric_key = 'acc2') THEN
    RAISE EXCEPTION 'FAIL [A3 7-Tage-Frist / Scope]'; END IF;
  -- neue Stufe meldet; nicht mehr abwaehlbar meldet und raeumt den Eintrag; andere Person wirkt nicht
  PERFORM set_config('test.alerts', '[{"metric_key":"acc","acceptable":true},{"metric_key":"stufe","acceptable":true,"latch_keys":["b2"]},'
    || '{"metric_key":"nicht_mehr"},{"metric_key":"fremd","acceptable":true}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF (SELECT array_agg(a->>'metric_key' ORDER BY a->>'metric_key') FROM jsonb_array_elements(r->'alerts') a) <> ARRAY['fremd', 'nicht_mehr', 'stufe'] THEN
    RAISE EXCEPTION 'FAIL [A4 neue Stufe / nicht abwaehlbar / andere Person melden] %', r; END IF;
  IF EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE metric_key = 'nicht_mehr') THEN
    RAISE EXCEPTION 'FAIL [A5 nicht mehr abwaehlbar -> Eintrag weg]'; END IF;
  -- jeder Lauf pflegt die Liste
  UPDATE agent.advisor_accepted_alerts SET last_seen_at = now() - interval '8 days' WHERE metric_key = 'luecke';
  PERFORM set_config('test.alerts', '[{"metric_key":"neu_x"}]', true);
  r := core.fn_advisor_review_evaluate('__test__');
  IF EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE metric_key = 'luecke') THEN
    RAISE EXCEPTION 'FAIL [A6 raeumt auf] %', r; END IF;
  RAISE NOTICE 'PASS test_fn_advisor_review_evaluate bewusst so';
END $$;

ROLLBACK;
