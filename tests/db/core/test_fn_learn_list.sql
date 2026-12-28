-- tests/db/core/test_fn_learn_list.sql
-- Merk-Vorschlaege als eine Sache der Morgen-Nachricht: core.fn_learn_due, core.fn_learn_item (ueber core.fn_open_items) und die Knoepfe
-- mem:ok|no:<id>:<tag>:<ab>, mem:more (core.fn_handle_mem_cb). Werte erfunden, BEGIN..ROLLBACK.
BEGIN;
DELETE FROM core.notification_state; DELETE FROM agent.guide_learn_candidates;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, managed_by, content, metadata)
VALUES ('family', 'note', NULL, 'lazy', 'agent', '# Familie', jsonb_build_object('facts', jsonb_build_object('household', jsonb_build_object('persons', 2), 'persons', jsonb_build_array(
    jsonb_build_object('person_id','owner','first_name','Erika','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','partner','first_name','Hans','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',222,'language','de')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content, managed_by = excluded.managed_by;
INSERT INTO core.config (package, category, key, value) VALUES ('core','cron_enable','learn_context','true'), ('core','general','morning_retry_minutes','30')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled, mandatory) VALUES ('learn_context','core','household',FALSE,FALSE)
ON CONFLICT (cron_key) DO UPDATE SET scope = 'household';
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable) VALUES ('mem','core.fn_handle_mem_cb','core',FALSE), ('open','core.fn_handle_open_cb','core',TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = excluded.member_permeable;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.learn.list_head','de','MERKEN?','core'), ('core.learn.line_fact','de','{person}, {field}: {value}','core'), ('core.learn.line_update','de','{person}, {field}: neu {value}','core'),
  ('core.facts.family.birth_date','de','Geburtsdatum','core'), ('core.learn.btn_nr_save','de','Nr. {nr} merken','core'), ('core.learn.btn_nr_discard','de','Nr. {nr} nicht merken','core'),
  ('core.learn.btn_more','de','{n} weitere','core'), ('core.learn.btn_stop','de','STOPP','core'), ('core.orch.learn_undo_offer','de','Wieder loeschen?','core'), ('core.orch.btn_undo','de','Zurueck','core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE FUNCTION pg_temp.cand(p_n int, p_kind text, p_value text, p_field text DEFAULT NULL) RETURNS bigint LANGUAGE sql AS $f$
  INSERT INTO agent.guide_learn_candidates (agent_name, source_id, target_kind, context_name, person_slug, field, proposed_value, kind, slot_key, expires_at)
  VALUES ('finance', p_n, p_kind, 'family', CASE WHEN p_kind = 'fact' THEN 'owner' END, p_field, p_value, 'new', 'slot' || p_n, now() + interval '7 days') RETURNING id; $f$;
CREATE FUNCTION pg_temp.tap(p_data text, p_chat text DEFAULT '111') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_dispatch_callback(jsonb_build_object('data', p_data, 'chat_id', p_chat, 'chat_type', 'private')); $f$;

DO $t$
DECLARE v jsonb; r jsonb; d text := to_char(core.fn_today(), 'YYYYMMDD'); a bigint; b bigint; ids text;
BEGIN
  IF core.fn_learn_due('owner') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [0]'; END IF;
  a := pg_temp.cand(1, 'fact', '1980-02-02', 'birth_date'); b := pg_temp.cand(2, 'note', 'Den Hochzeitstag feiert ihr immer im Mai.');

  -- [1] nur beim Owner, eine Sache fuer alle, nicht zweimal
  IF core.fn_learn_due('partner') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [1a] Mitglied'; END IF;
  v := core.fn_learn_due('owner');
  IF jsonb_array_length(v) <> 1 OR v->0->>'key' <> 'learn:' || d OR jsonb_array_length(v->0->'latches') <> 2 OR core.fn_learn_due('owner') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [1b] %', v; END IF;

  -- [2] die Liste mit deutschem Feldnamen und Vornamen; ein Mitglied kommt auch mit dem Schluessel nicht heran
  r := pg_temp.tap('open:m:learn:' || d); ids := d || ':0';
  IF COALESCE(r->'reply'->>'text', '') NOT LIKE 'MERKEN?%1. Erika, Geburtsdatum: 1980-02-02%2. Den Hochzeitstag%' THEN RAISE EXCEPTION 'FAIL [2a] %', r; END IF;
  IF jsonb_path_query_array(r, '$.reply.buttons[*][*].data') <> jsonb_build_array('mem:ok:' || a || ':' || ids, 'mem:no:' || a || ':' || ids, 'mem:ok:' || b || ':' || ids, 'mem:no:' || b || ':' || ids, 'cron_off:learn_context') THEN
    RAISE EXCEPTION 'FAIL [2b] %', r->'reply'->'buttons'; END IF;
  IF (pg_temp.tap('open:m:learn:' || d, '222')->>'ok')::boolean OR (pg_temp.tap('mem:ok:' || a || ':' || ids, '222')->>'ok')::boolean
     OR (SELECT status FROM agent.guide_learn_candidates WHERE id = a) <> 'pending' THEN RAISE EXCEPTION 'FAIL [2c]'; END IF;
  IF jsonb_array_length(core.fn_open_items('owner')->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [2d] steht unter „Was ist offen?“'; END IF;

  -- [3] Nr. 1 nicht merken: nur die Reihe geht; Nr. 2 merken: gespeichert, mit dem Weg zurueck; ein zweiter Tipp stellt nur den Stand her
  r := pg_temp.tap('mem:no:' || a || ':' || ids);
  IF r->'edit'->>'mode' <> 'rows' OR jsonb_path_query_array(r, '$.edit.buttons[*][*].text') <> '["Nr. 2 merken", "Nr. 2 nicht merken", "STOPP"]'::jsonb
     OR (SELECT status FROM agent.guide_learn_candidates WHERE id = a) <> 'rejected' THEN RAISE EXCEPTION 'FAIL [3a] %', r; END IF;
  r := pg_temp.tap('mem:ok:' || b || ':' || ids);
  IF (r->>'ok')::boolean IS NOT TRUE OR r->'reply'->'buttons'->0->0->>'data' <> 'learn:undo:' || b OR (SELECT status FROM agent.guide_learn_candidates WHERE id = b) <> 'approved'
     OR (SELECT content FROM agent.core_contexts WHERE name = 'family') NOT LIKE '%Hochzeitstag%' THEN RAISE EXCEPTION 'FAIL [3b] %', r; END IF;
  r := pg_temp.tap('mem:ok:' || a || ':' || ids);
  IF (r->>'ok')::boolean OR jsonb_path_query_array(r, '$.edit.buttons[*][*].text') <> '["STOPP"]'::jsonb THEN RAISE EXCEPTION 'FAIL [3c] %', r; END IF;

  -- [4] vier offen (gestern gescheitert, heute neue): drei und „1 weitere“; abgelaufene nie
  UPDATE core.notification_state SET last_fired_at = last_fired_at - interval '1 day' WHERE source = 'learn';
  PERFORM pg_temp.cand(n, 'note', 'Notiz ' || n) FROM generate_series(3, 6) n;
  a := pg_temp.cand(9, 'note', 'Abgelaufen');
  UPDATE agent.guide_learn_candidates SET expires_at = now() - interval '1 hour' WHERE id = a;
  v := core.fn_learn_due('owner');
  PERFORM core.fn_morning_done(jsonb_build_object('latches', v->0->'latches', 'sent', false));
  v := core.fn_learn_due('owner');
  IF jsonb_array_length(v->0->'latches') <> 4 THEN RAISE EXCEPTION 'FAIL [4a] %', v; END IF;
  r := pg_temp.tap('open:m:learn:' || d);
  IF r->'reply'->'buttons'->3->0->>'data' IS DISTINCT FROM 'mem:more:' || d || ':3' OR r->'reply'->'buttons'->3->0->>'text' <> '1 weitere' THEN RAISE EXCEPTION 'FAIL [4b] %', r; END IF;
  IF COALESCE(pg_temp.tap('mem:more:' || d || ':3')->'reply'->>'text', '') NOT LIKE '%1. Notiz 6%' THEN RAISE EXCEPTION 'FAIL [4c]'; END IF;
  r := pg_temp.tap('mem:no:' || (SELECT min(id) FROM agent.guide_learn_candidates WHERE proposed_value = 'Notiz 3') || ':' || d || ':0');
  IF jsonb_path_query_array(r, '$.edit.buttons[*][0].text') <> '["Nr. 2 merken", "Nr. 3 merken", "1 weitere", "STOPP"]'::jsonb THEN RAISE EXCEPTION 'FAIL [4d] %', r; END IF;

  -- [5] Lernen aus: nichts mehr
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'learn_context';
  IF (pg_temp.tap('open:m:learn:' || d)->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [5]'; END IF;
  RAISE NOTICE 'PASS test_fn_learn_list';
END $t$;
ROLLBACK;
