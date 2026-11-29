-- tests/db/core/test_fn_advisor_review_block.sql
-- core.fn_advisor_review_block: Text-Block fuer den Berater-Gespraechskopf (was die taegliche Pruefung jetzt melden wuerde,
-- was bewusst so ist). Nur mit aktivem Plan oder in Phase publish, nie bei eigenem Review-Cron; Cap aus der Config.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'block fixture', NULL, 'lazy', E'## fam', jsonb_build_object('managed_by','agent','protected', TRUE,
  'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann','role','owner','birth_date','1980-05-20','telegram_user_id',111,'as_of','2026-06-11')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.config (package, category, key, value) VALUES ('core', 'advisor', 'review_block_max_items', '15')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

CREATE OR REPLACE FUNCTION finance.fn__test_block_review(p_domain text, p_person_id text, p_obs jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('alerts', COALESCE(NULLIF(current_setting('test.alerts', true), ''), '[]')::jsonb, 'digest', '{}'::jsonb);
$$;
INSERT INTO core.advisors (domain, plan_context, review_fn, package) VALUES ('tblk', 'tblk_planning', 'finance.fn__test_block_review', 'tblk');
INSERT INTO core.advisors (domain, plan_context, review_fn, package, own_review_cron) VALUES ('tbes', 'tbes_planning', 'finance.fn__test_block_review', 'tbes', TRUE);

DO $$
DECLARE
  t text;
BEGIN
  PERFORM set_config('test.alerts', '[{"metric_key":"mr:1","acceptable":true,"priority":40,"msg":["Haus A hat keine Ruecklage."]},'
    || '{"metric_key":"cash","priority":100,"msg":["Konto wird knapp."]},'
    || '{"metric_key":"derisk:3","accept_via":"bookkeeper","priority":70,"msg":["Zu viel im Depot."]},'
    || '{"metric_key":"acc:2","acceptable":true,"priority":30,"msg":["Ziel ohne Topf."]}]', true);
  INSERT INTO agent.advisor_accepted_alerts (domain, package, metric_key, note, accepted_at) VALUES ('tblk', 'tblk', 'acc:2', 'bewusst kein Topf', '2026-11-20');

  -- kein Plan, kein Entwurf in Phase publish -> leer
  t := core.fn_advisor_review_block('tblk', '111');
  IF t <> '' THEN RAISE EXCEPTION 'FAIL [ohne Plan leer]: %', t; END IF;

  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('tblk', 'p', 'active', 1);
  t := core.fn_advisor_review_block('tblk', '111');
  -- Reihenfolge nach Wichtigkeit, Wortlaut aus dem Satz, Kennzeichen, Angenommenes nur im zweiten Teil
  IF position('1. [cash] Konto wird knapp.' IN t) = 0 OR position('2. [derisk:3] Zu viel im Depot. (decided via the bookkeeper)' IN t) = 0
     OR position('3. [mr:1] Haus A hat keine Ruecklage. (can stay deliberately)' IN t) = 0
     OR position('4.' IN t) > 0 OR position('[acc:2] bewusst kein Topf (2026-11-20)' IN t) = 0 THEN
    RAISE EXCEPTION 'FAIL [Block-Inhalt]: %', t; END IF;

  -- neue Stufe: der Punkt meldet und steht nicht zusaetzlich als bewusst so da
  UPDATE agent.advisor_accepted_alerts SET latch_keys = '["alt"]' WHERE domain = 'tblk' AND metric_key = 'acc:2';
  PERFORM set_config('test.alerts', '[{"metric_key":"acc:2","acceptable":true,"latch_keys":["neu"],"priority":30,"msg":["Ziel ohne Topf."]}]', true);
  t := core.fn_advisor_review_block('tblk', '111');
  IF position('1. [acc:2] Ziel ohne Topf.' IN t) = 0 OR position('deliberately_accepted' IN t) > 0 THEN RAISE EXCEPTION 'FAIL [neue Stufe]: %', t; END IF;
  PERFORM set_config('test.alerts', '[{"metric_key":"mr:1","acceptable":true,"priority":40,"msg":["Haus A hat keine Ruecklage."]},'
    || '{"metric_key":"cash","priority":100,"msg":["Konto wird knapp."]},'
    || '{"metric_key":"derisk:3","accept_via":"bookkeeper","priority":70,"msg":["Zu viel im Depot."]}]', true);

  -- Cap aus der Config + Rest
  UPDATE core.config SET value = '2' WHERE category = 'advisor' AND key = 'review_block_max_items';
  t := core.fn_advisor_review_block('tblk', '111');
  IF position('3.' IN t) > 0 OR position('1 more' IN t) = 0 THEN RAISE EXCEPTION 'FAIL [Cap]: %', t; END IF;

  -- nichts zu melden, nichts angenommen -> leer
  PERFORM set_config('test.alerts', '[]', true);
  DELETE FROM agent.advisor_accepted_alerts WHERE domain = 'tblk';
  t := core.fn_advisor_review_block('tblk', '111');
  IF t <> '' THEN RAISE EXCEPTION 'FAIL [leer]: %', t; END IF;

  -- eigener Review-Cron (kein Publish) -> kein Block; unbekannte Domain -> leer
  PERFORM set_config('test.alerts', '[{"metric_key":"x","msg":["y"]}]', true);
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('tbes', 'p', 'active', 1);
  IF core.fn_advisor_review_block('tbes', '111') <> '' OR core.fn_advisor_review_block('nope', '111') <> '' THEN
    RAISE EXCEPTION 'FAIL [estate/unbekannt leer]'; END IF;
  RAISE NOTICE 'PASS fn_advisor_review_block';
END $$;
ROLLBACK;
