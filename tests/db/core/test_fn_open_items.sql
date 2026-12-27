-- tests/db/core/test_fn_open_items.sql
-- „Was ist offen?“: core.fn_open_items (eine Quelle), core.fn_app_nav (oben in der App), core.fn_open_items_message (Chat) und der
-- Tipp core.fn_handle_open_cb samt core.fn_chat_prompt_recall_id und core.fn_app_action. Ein erfundenes Paket zz_open liefert Eintraege;
-- die Finanz-Arten testet die gleichnamige Datei im Paket finance. Werte erfunden, BEGIN..ROLLBACK.
BEGIN;

DELETE FROM agent.chat_prompts;
DELETE FROM agent.handoff_tasks;
DELETE FROM core.app_screens;
UPDATE core.package_registry SET status = 'inactive' WHERE package <> 'core';
INSERT INTO core.package_registry (package, version, status) VALUES ('core', '0.1.0', 'active'), ('zz_open', '0.1.0', 'active')
ON CONFLICT (package) DO UPDATE SET status = 'active';
DELETE FROM core.advisors;
INSERT INTO core.advisors (domain, plan_context, review_fn, package, advisor_agent)
VALUES ('zz_dom', 'zz_ctx', 'zz_open.fn_review', 'zz_open', 'agent.zz_advisor');
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'open', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','owner','first_name','Erika','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','partner','first_name','Hans','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',222,'language','en'),
    jsonb_build_object('person_id','kid','first_name','Kim','last_name','Muster','role','child','birth_date','2015-01-01','telegram_user_id',333)))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES
  ('advisor_resume', 'core', 'person', TRUE), ('plan_rollout', 'core', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = excluded.default_enabled;
INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'cron_enable', 'advisor_resume', 'true'), ('core', 'cron_enable', 'plan_rollout', 'true'),
  ('core', 'app', 'enabled', 'true'), ('core', 'app', 'audience', 'household'), ('core', 'app', 'init_data_max_age_s', '3600'),
  ('core', 'app', 'action_max_age_s', '300')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed)
VALUES ('open', 'core.fn_handle_open_cb', 'core', TRUE, TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE, app_allowed = TRUE;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.open.head_one','de','Eine Sache','core'), ('core.open.head_two','de','Zwei Sachen','core'), ('core.open.head_three','de','Drei Sachen','core'),
  ('core.open.head_many','de','{n} Sachen','core'), ('core.open.head_more','de','Ausserdem','core'), ('core.open.ask','de','Womit anfangen?','core'),
  ('core.open.nothing','de','Nichts offen.','core'), ('core.open.nothing','en','Nothing open.','core'),
  ('core.open.incomplete','de','Nicht alles gelesen.','core'), ('core.open.see_app','de','Zahlen: {button}.','core'),
  ('core.open.rest','de','Alles: /open','core'), ('zz_open.b_done','de','Fertig {n}','zz_open'), ('core.app.menu_button','de','Uebersicht','core'),
  ('core.open.btn_more_one','de','1 weitere','core'), ('core.open.btn_more','de','{n} weitere','core'),
  ('core.open.more_done','de','Weitere gezeigt','core'), ('core.open.line','de','{name}: {text}','core'), ('core.open.question','de','Eine Frage.','core'),
  ('core.open.question_about','de','Eine Frage zu {section}.','core'), ('core.open.btn_continue','de','Weiter mit dem {name}','core'),
  ('core.open.tasks_one','de','Ein Eintrag fehlt.','core'), ('core.open.tasks','de','{n} Eintraege fehlen.','core'),
  ('core.open.btn_tasks','de','Eintraege ansehen','core'), ('core.open.toast_coming','de','T:coming','core'),
  ('core.open.toast_gone','de','T:gone','core'), ('core.open.toast_failed','de','T:failed','core'), ('core.open.toast_gone','en','T:gone-en','core'),
  ('core.list.unavailable','de','T:private','core'), ('core.handoff.btn_go','de','Eintragen','core'),
  ('core.handoff.overview','de','Vereinbart: {list}','core'), ('core.app.title','de','App','core'), ('core.app.all_good','de','Alles gut','core'),
  ('zz_open.plan.name','de','Testplan','zz_open'), ('zz_open.plan_section.reserve','de','Notgroschen','zz_open'),
  ('zz_open.t','de','Text {n}','zz_open'), ('zz_open.b','de','Knopf {n}','zz_open')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

-- Das Paket liefert, was in zz_open.src steht; '"boom"' laesst es werfen
CREATE SCHEMA zz_open;
DO $$ BEGIN EXECUTE format('ALTER SCHEMA zz_open OWNER TO %I', (SELECT nspowner::regrole::text FROM pg_namespace WHERE nspname = 'core')); END $$;
CREATE TABLE zz_open.src (person_id text, items jsonb, ord serial);
CREATE FUNCTION zz_open.fn_open_items(p jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $f$
BEGIN
  IF EXISTS (SELECT 1 FROM zz_open.src WHERE items = '"boom"'::jsonb) THEN RAISE EXCEPTION 'boom'; END IF;
  RETURN COALESCE((SELECT jsonb_agg(items || CASE WHEN items->>'key' = p->>'reply_for'
                     THEN jsonb_build_object('reply', jsonb_build_object('text', 'Antwort ' || (items->>'key'), 'buttons', '[]'::jsonb)) ELSE '{}'::jsonb END ORDER BY ord)
                     FROM zz_open.src WHERE person_id = p->>'person_id'), '[]'::jsonb)
      || COALESCE((SELECT jsonb_agg(pg_temp.it('ask:' || (e->>'id'), 'warn') || jsonb_build_object('prompt_id', e->'id')) FROM jsonb_array_elements(p->'prompts') e), '[]'::jsonb);
END; $f$;
CREATE FUNCTION pg_temp.it(p_key text, p_state text, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('key', p_key, 'state', p_state, 'icon', 'info', 'emoji', '🧪', 'name', 'N-' || p_key,
           'text', core.fn_ui_tpl('zz_open.t', jsonb_build_object('n', p_key)), 'button', core.fn_ui_tpl('zz_open.b', jsonb_build_object('n', p_key))) || p_more;
$f$;
CREATE FUNCTION pg_temp.keys(p_pid text) RETURNS text LANGUAGE sql AS $f$
  SELECT COALESCE(string_agg(e->>'key', ',' ORDER BY o), '') FROM jsonb_array_elements(core.fn_open_items(p_pid)->'items') WITH ORDINALITY x(e, o);
$f$;
CREATE FUNCTION pg_temp.tap(p_data text, p_chat text, p_type text DEFAULT 'private') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_dispatch_callback(jsonb_build_object('data', p_data, 'chat_id', p_chat, 'chat_type', p_type));
$f$;
-- Bildschirm mit einem Zahlen-Hinweis (alert) und einem Hinweis, den ein Eintrag ueber subjects ersetzt
CREATE FUNCTION zz_open.fn_scr(p jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('ok', true, 'empty', p->>'person_id' <> 'owner', 'sections', '[]'::jsonb, 'banners', jsonb_build_array(
    jsonb_build_object('state', 'warn', 'icon', 'clock', 'text', core.fn_ui_tpl('zz_open.t', '{"n":"stale"}'), 'target', '{"screen":"zz","params":{}}'::jsonb, 'subject', 'statement:5'),
    jsonb_build_object('state', 'alert', 'icon', 'alert', 'text', core.fn_ui_tpl('zz_open.t', '{"n":"low"}'), 'target', '{"screen":"zz","params":{}}'::jsonb)));
$f$;

DO $$
DECLARE r jsonb; n jsonb; m jsonb; v_cnt bigint;
BEGIN
  -- [1] nichts offen: leere Liste, ein Satz, kein Knopf; Sprache der Person
  IF core.fn_open_items('owner') IS DISTINCT FROM '{"items": [], "failed": false}'::jsonb THEN RAISE EXCEPTION 'FAIL [1]: %', core.fn_open_items('owner'); END IF;
  m := core.fn_open_items_message('111');
  IF m->>'text' IS DISTINCT FROM 'Nichts offen.' OR m->'buttons' IS DISTINCT FROM '[]'::jsonb OR m->>'chat_id' IS DISTINCT FROM '111' THEN RAISE EXCEPTION 'FAIL [1 Satz]: %', m; END IF;
  IF core.fn_open_items_message('222')->>'text' IS DISTINCT FROM 'Nothing open.' THEN RAISE EXCEPTION 'FAIL [1 Sprache]'; END IF;
  IF core.fn_open_items_message('999') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1 fremder Chat]'; END IF;
  RAISE NOTICE 'PASS [1] nichts offen';

  -- [2] Paket-Eintraege: Rot zuerst, sonst Reihenfolge der Quelle; jeder sieht nur Eigenes
  INSERT INTO zz_open.src (person_id, items) VALUES ('owner', pg_temp.it('a', 'warn')), ('owner', pg_temp.it('b:1', 'alert')), ('kid', pg_temp.it('k', 'warn'));
  IF pg_temp.keys('owner') IS DISTINCT FROM 'b:1,a' OR pg_temp.keys('kid') IS DISTINCT FROM 'k' OR pg_temp.keys('partner') IS DISTINCT FROM '' THEN
    RAISE EXCEPTION 'FAIL [2]: % / % / %', pg_temp.keys('owner'), pg_temp.keys('kid'), pg_temp.keys('partner'); END IF;
  IF core.fn_open_items('owner')::text LIKE '%Antwort%' THEN RAISE EXCEPTION 'FAIL [2] reply ohne Tipp gebaut'; END IF;
  RAISE NOTICE 'PASS [2] Reihenfolge und Personen';

  -- [3] App: dieselben Eintraege ueber den Bannern der Bildschirme; ersetztes Banner nur einmal; kein ok-Banner
  INSERT INTO core.app_screens (screen, package, handler_fn, ord, icon) VALUES ('zz', 'zz_open', 'zz_open.fn_scr', 10, '🧪');
  UPDATE zz_open.src SET items = items || '{"subjects": ["statement:5"]}'::jsonb WHERE items->>'key' = 'a';
  n := core.fn_app_nav('owner');
  IF jsonb_array_length(n->'banners') IS DISTINCT FROM 3
     OR n->'banners'->0->'target' IS DISTINCT FROM '{"chat": "b:1"}'::jsonb OR n->'banners'->1->'text'->'params'->>'n' IS DISTINCT FROM 'low'
     OR n->'banners'->2->'target' IS DISTINCT FROM '{"chat": "a"}'::jsonb OR n->'banners'->2->'text'->>'value' IS DISTINCT FROM 'core.open.line' THEN
    RAISE EXCEPTION 'FAIL [3]: %', n->'banners'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(n->'banners') b, jsonb_object_keys(b) k WHERE k NOT IN ('state', 'icon', 'text', 'target')) THEN
    RAISE EXCEPTION 'FAIL [3] fremde Felder an der Seite: %', n->'banners'; END IF;
  -- Kind ohne Bildschirm: der Eintrag kommt trotzdem
  n := core.fn_app_nav('kid');
  IF jsonb_array_length(n->'screens') IS DISTINCT FROM 0 OR jsonb_array_length(n->'banners') IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'FAIL [3 Kind]: %', n; END IF;
  RAISE NOTICE 'PASS [3] App-Banner';

  -- [4] Chat = App: gleiche Sachen, gleiche Reihenfolge; Zahlen ohne Knopf mit Satz; Knopf je Eintrag
  m := core.fn_open_items_message('111');
  IF m->>'text' IS DISTINCT FROM E'Drei Sachen\n\n🧪 N-b:1: Text b:1\n\n⚠️ Text low\n\n🧪 N-a: Text a\n\nZahlen: Uebersicht.\n\nWomit anfangen?' THEN
    RAISE EXCEPTION 'FAIL [4 Text]: %', m->>'text'; END IF;
  IF m->'buttons' IS DISTINCT FROM '[[{"text":"Knopf b:1","data":"open:b:1"}],[{"text":"Knopf a","data":"open:a"}]]'::jsonb THEN RAISE EXCEPTION 'FAIL [4 Knoepfe]: %', m->'buttons'; END IF;
  IF NOT m->'parts' @> '[{"b": true, "t": "N-a:"}]'::jsonb THEN RAISE EXCEPTION 'FAIL [4 fett]: %', m->'parts'; END IF;
  -- gleich beschriftete Knoepfe tragen den Namen ihrer Sache
  UPDATE zz_open.src SET items = items || jsonb_build_object('button', core.fn_ui_tpl('zz_open.b', '{"n":"x"}')) WHERE person_id = 'owner';
  IF core.fn_open_items_message('111')->'buttons' IS DISTINCT FROM '[[{"text":"Knopf x: N-b:1","data":"open:b:1"}],[{"text":"Knopf x: N-a","data":"open:a"}]]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [4 gleiche Knoepfe]: %', core.fn_open_items_message('111')->'buttons'; END IF;
  UPDATE zz_open.src SET items = items || jsonb_build_object('button', core.fn_ui_tpl('zz_open.b', jsonb_build_object('n', items->>'key'))) WHERE person_id = 'owner';
  RAISE NOTICE 'PASS [4] Chat zeigt dasselbe';

  -- [5] mehr als drei: erst drei, dann der Rest per Knopf
  INSERT INTO zz_open.src (person_id, items) VALUES ('owner', pg_temp.it('c', 'warn')), ('owner', pg_temp.it('d', 'warn'));
  m := core.fn_open_items_message('111');
  IF m->>'text' NOT LIKE '5 Sachen%' OR m->'buttons'->-1->0->>'text' IS DISTINCT FROM '2 weitere' OR m->'buttons'->-1->0->>'data' !~ '^open:more:3:[0-9a-f]{8}$' THEN RAISE EXCEPTION 'FAIL [5]: %', m; END IF;
  r := pg_temp.tap(m->'buttons'->-1->0->>'data', '111');
  IF r->>'ok' IS DISTINCT FROM 'true' OR r->'reply'->>'text' IS DISTINCT FROM E'Ausserdem\n\n🧪 N-c: Text c\n\n🧪 N-d: Text d\n\nWomit anfangen?' OR r->'reply' ? 'chat_id'
     OR r->'edit'->>'append' IS DISTINCT FROM E'Weitere gezeigt\nAlles: /open' THEN
    RAISE EXCEPTION 'FAIL [5 weitere]: %', r; END IF;
  -- seit der Liste ist eine der ersten Sachen erledigt: die ganze Liste kommt neu, nichts wird uebersprungen
  INSERT INTO zz_open.src (person_id, items) VALUES ('owner', pg_temp.it('e', 'warn'));
  m := core.fn_open_items_message('111');
  DELETE FROM zz_open.src WHERE items->>'key' = 'a';
  r := pg_temp.tap(m->'buttons'->-1->0->>'data', '111');
  IF r->'reply'->>'text' NOT LIKE '%N-b:1%' OR r->'reply'->>'text' NOT LIKE '%N-c%' THEN RAISE EXCEPTION 'FAIL [5 aufgerueckt]: %', r; END IF;
  INSERT INTO zz_open.src (person_id, items) VALUES ('owner', pg_temp.it('a', 'warn'));
  DELETE FROM zz_open.src WHERE items->>'key' IN ('c', 'd', 'e');
  RAISE NOTICE 'PASS [5] weitere';

  -- [6] Tipp auf einen Eintrag mit Nachricht; danach erledigt; fremder Eintrag; Gruppenchat
  r := pg_temp.tap('open:a', '111');
  IF r->>'ok' IS DISTINCT FROM 'true' OR r->'reply'->>'text' IS DISTINCT FROM 'Antwort a' OR r ? 'then' OR r ? 'toast'
     OR r->'edit'->>'append' IS DISTINCT FROM E'Fertig a\nAlles: /open' THEN RAISE EXCEPTION 'FAIL [6]: %', r; END IF;
  r := pg_temp.tap('open:a', '222');
  IF r->>'reason' IS DISTINCT FROM 'gone' OR r->>'toast' IS DISTINCT FROM 'T:gone-en' THEN RAISE EXCEPTION 'FAIL [6 fremd]: %', r; END IF;
  r := pg_temp.tap('open:a', '111', 'group');
  IF r->>'reason' IS DISTINCT FROM 'not_private_chat' THEN RAISE EXCEPTION 'FAIL [6 Gruppe]: %', r; END IF;
  DELETE FROM zz_open.src WHERE items->>'key' = 'a';
  r := pg_temp.tap('open:a', '111');
  IF r->>'reason' IS DISTINCT FROM 'gone' OR r ? 'reply' THEN RAISE EXCEPTION 'FAIL [6 erledigt]: %', r; END IF;
  -- die letzte wartende Sache: kein Verweis auf eine Liste, in der nur sie steht
  IF pg_temp.tap('open:b:1', '111')->'edit'->>'append' IS DISTINCT FROM 'Fertig b:1' THEN RAISE EXCEPTION 'FAIL [6 letzte]: %', pg_temp.tap('open:b:1', '111'); END IF;
  RAISE NOTICE 'PASS [6] Tipp mit Nachricht';

  -- [7] werfende Quelle und kaputter Eintrag: nie „nichts offen“, nie ok-Banner, der Tipp sagt nicht „erledigt“
  DELETE FROM zz_open.src;
  UPDATE core.app_screens SET handler_fn = 'zz_open.fn_quiet';
  CREATE FUNCTION zz_open.fn_quiet(p jsonb) RETURNS jsonb LANGUAGE sql AS 'SELECT ''{"ok": true, "empty": false}''::jsonb';
  IF core.fn_app_nav('owner')->'banners'->0->>'state' IS DISTINCT FROM 'ok' THEN RAISE EXCEPTION 'FAIL [7 Ausgang]: %', core.fn_app_nav('owner'); END IF;
  INSERT INTO zz_open.src (person_id, items) VALUES ('owner', '"boom"');
  IF core.fn_app_nav('owner')->'banners' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 ok-Banner]: %', core.fn_app_nav('owner'); END IF;
  IF core.fn_open_items_message('111')->>'text' IS DISTINCT FROM 'Nicht alles gelesen.' THEN RAISE EXCEPTION 'FAIL [7 Satz]: %', core.fn_open_items_message('111'); END IF;
  IF pg_temp.tap('open:a', '111')->>'reason' IS DISTINCT FROM 'failed' THEN RAISE EXCEPTION 'FAIL [7 Tipp]'; END IF;
  UPDATE zz_open.src SET items = pg_temp.it('a', 'warn') - 'button';
  IF core.fn_open_items('owner') IS DISTINCT FROM '{"items": [], "failed": true}'::jsonb THEN RAISE EXCEPTION 'FAIL [7 ohne Knopf]: %', core.fn_open_items('owner'); END IF;
  UPDATE zz_open.src SET items = pg_temp.it('a', 'blau');
  IF NOT (core.fn_open_items('owner')->>'failed')::boolean THEN RAISE EXCEPTION 'FAIL [7 ohne Farbe]'; END IF;
  UPDATE zz_open.src SET items = pg_temp.it('a', 'warn') - 'icon';
  IF core.fn_open_items('owner') IS DISTINCT FROM '{"items": [], "failed": true}'::jsonb THEN RAISE EXCEPTION 'FAIL [7 ohne Symbol]: %', core.fn_open_items('owner'); END IF;
  -- eine gleichnamige Funktion, die nicht dem Eigentuemer von core gehoert, wird nie ausgefuehrt
  UPDATE zz_open.src SET items = pg_temp.it('a', 'warn');
  ALTER FUNCTION zz_open.fn_open_items(jsonb) OWNER TO core_ro;
  IF pg_temp.keys('owner') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [7 fremde Funktion]: %', pg_temp.keys('owner'); END IF;
  EXECUTE format('ALTER FUNCTION zz_open.fn_open_items(jsonb) OWNER TO %I', (SELECT nspowner::regrole::text FROM pg_namespace WHERE nspname = 'core'));
  IF pg_temp.keys('owner') IS DISTINCT FROM 'a' THEN RAISE EXCEPTION 'FAIL [7 eigene Funktion]: %', pg_temp.keys('owner'); END IF;
  DELETE FROM zz_open.src;
  RAISE NOTICE 'PASS [7] kaputte Quelle';

  -- [8] nur lesen: Liste, App und Nachricht aendern keine Zeile
  SELECT count(*) INTO v_cnt FROM agent.chat_prompts;
  PERFORM core.fn_open_items('owner'), core.fn_app_nav('owner'), core.fn_open_items_message('111');
  IF (SELECT count(*) FROM agent.chat_prompts) IS DISTINCT FROM v_cnt THEN RAISE EXCEPTION 'FAIL [8]'; END IF;
END $$;

-- ===== Berater-Frage und vereinbarte Eintraege (Core) =====
DO $$
DECLARE r jsonb; s jsonb; v_q1 bigint; v_q2 bigint; v_p bigint; v_b uuid := gen_random_uuid(); v_t int; v_old timestamptz := now() - interval '3 hours';
BEGIN
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, batch_id, ord, status, sent_at, created_at, message_id, card, options, payload)
  VALUES ('111', 'owner', 'agent.zz_advisor', 'topic', v_b, 1, 'queued', v_old, v_old, 41, '{"lines":[]}', '[{"key":"accept","label_key":"core.prompt.button.accept"}]',
          jsonb_build_object('domain', 'zz_dom', 'section_key', 'reserve', 'parked_at', now())) RETURNING id INTO v_q1;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, batch_id, ord, status, created_at, card, options, payload)
  VALUES ('111', 'owner', 'agent.zz_advisor', 'topic', v_b, 2, 'queued', v_old, '{"lines":[]}', '[]', jsonb_build_object('domain', 'zz_dom', 'parked_at', now())) RETURNING id INTO v_q2;

  -- [9] eine Zeile je Berater (die naechste Frage), Thema im Text; Schalter aus -> weg
  r := core.fn_open_items('owner')->'items';
  IF jsonb_array_length(r) IS DISTINCT FROM 1 OR r->0->>'key' IS DISTINCT FROM 'question:zz_dom' OR (r->0->>'prompt_id')::bigint IS DISTINCT FROM v_q1
     OR r->0->'text'->>'value' IS DISTINCT FROM 'core.open.question_about' THEN RAISE EXCEPTION 'FAIL [9]: %', r; END IF;
  IF core.fn_open_items_message('111')->>'text' IS DISTINCT FROM E'Eine Sache\n\n🧭 Testplan: Eine Frage zu Notgroschen.' THEN RAISE EXCEPTION 'FAIL [9 Text]: %', core.fn_open_items_message('111'); END IF;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'advisor_resume';
  IF pg_temp.keys('owner') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [9 abgeschaltet]: %', pg_temp.keys('owner'); END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'advisor_resume';
  RAISE NOTICE 'PASS [9] Berater-Frage';

  -- [10] Tipp: genau diese Karte kommt neu, die alte Nachricht verliert ihre Knoepfe; Doppeltipp sendet nicht erneut
  r := pg_temp.tap('open:question:zz_dom', '111');
  IF r->>'then' IS DISTINCT FROM 'next' THEN RAISE EXCEPTION 'FAIL [10]: %', r; END IF;
  IF (SELECT sent_at FROM agent.chat_prompts WHERE id = v_q1) IS DISTINCT FROM v_old THEN RAISE EXCEPTION 'FAIL [10 sent_at]'; END IF;
  r := pg_temp.tap('open:question:zz_dom', '111');
  IF r->>'reason' IS DISTINCT FROM 'soon' OR r ? 'then' THEN RAISE EXCEPTION 'FAIL [10 Doppeltipp]: %', r; END IF;
  s := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'replied', false));
  IF s->>'send' IS DISTINCT FROM 'true' OR (s->>'prompt_id')::bigint IS DISTINCT FROM v_q1 OR s->>'resend' IS DISTINCT FROM 'true' OR s->'stale_message_ids' IS DISTINCT FROM '[41]'::jsonb THEN RAISE EXCEPTION 'FAIL [10 senden]: %', s; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_q1, 'message_id', 42));
  s := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'replied', false));
  IF s->>'send' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'FAIL [10 einmal]: %', s; END IF;
  -- eben zugestellt: ein weiterer Tipp sendet nicht noch einmal
  IF core.fn_chat_prompt_recall_id(v_q1) IS DISTINCT FROM 'soon' THEN RAISE EXCEPTION 'FAIL [10 zugestellt]'; END IF;
  RAISE NOTICE 'PASS [10] Frage zurueckholen';

  -- zwischen Liste und Tipp erledigt: die Frage wird nicht wieder offen
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE id = v_q2;
  IF core.fn_chat_prompt_recall_id(v_q2) IS NOT NULL OR (SELECT status FROM agent.chat_prompts WHERE id = v_q2) IS DISTINCT FROM 'superseded' THEN RAISE EXCEPTION 'FAIL [10 erledigt]'; END IF;

  -- [11] vereinbarte Eintraege: Anzahl, Nachricht mit Eintragen-Knopf; erledigt -> weg
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE id IN (v_q1, v_q2);
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text) VALUES
    ('zz_dom', 'zz_open', 'owner', 'reserve', 'other', 'Topf anlegen') RETURNING id INTO v_t;
  IF pg_temp.keys('owner') IS DISTINCT FROM 'tasks:zz_dom' OR pg_temp.keys('partner') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [11]: %', pg_temp.keys('owner'); END IF;
  r := pg_temp.tap('open:tasks:zz_dom', '111');
  IF r->'reply'->>'text' IS DISTINCT FROM 'Vereinbart: 1. Topf anlegen' OR r->'reply'->'buttons'->0->0->>'data' IS DISTINCT FROM 'handoff:zz_dom:' || v_t THEN RAISE EXCEPTION 'FAIL [11 Nachricht]: %', r; END IF;
  -- gezeigt gemerkt: die Abfolge nach dem Plan schickt dieselbe Liste nicht noch einmal
  IF core.fn_should_notify('plan_rollout', core.fn_handoff_latch_key('zz_dom', '111', v_t), NULL) THEN RAISE EXCEPTION 'FAIL [11 gemerkt]'; END IF;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'plan_rollout';
  IF pg_temp.keys('owner') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [11 abgeschaltet]: %', pg_temp.keys('owner'); END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'plan_rollout';
  UPDATE agent.handoff_tasks SET status = 'done', closed_at = now() WHERE id = v_t;
  IF pg_temp.keys('owner') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [11 erledigt]'; END IF;
  RAISE NOTICE 'PASS [11] vereinbarte Eintraege';

  -- [12] alte Paket-Meldung zurueckholen: gilt nie als verloren; scheitert das Senden, blockiert sie keine neue Meldung
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('zz_note', 'zz_open.fn_answer', 'zz_open', 'supersede');
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, sent_at, created_at, message_id, card, options, payload)
  VALUES ('111', 'owner', 'agent.zz_advisor', 'zz_note', 'queued', v_old, v_old, 51, '{"lines":[]}', '[]', jsonb_build_object('subject', 's1', 'parked_at', now())) RETURNING id INTO v_p;
  r := pg_temp.tap('open:ask:' || v_p, '111');
  IF r->>'then' IS DISTINCT FROM 'next' THEN RAISE EXCEPTION 'FAIL [12]: %', r; END IF;
  IF (SELECT core.fn_chat_prompt_lost(c, now()) FROM agent.chat_prompts c WHERE id = v_p) THEN RAISE EXCEPTION 'FAIL [12 verloren]'; END IF;
  s := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'replied', false));
  IF (s->>'prompt_id')::bigint IS DISTINCT FROM v_p THEN RAISE EXCEPTION 'FAIL [12 senden]: %', s; END IF;
  -- Senden gescheitert (keine message_id): der sofortige zweite Tipp sendet erneut
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_p, 'message_id', ''));
  IF core.fn_app_action('111', 'owner', 'open:ask:' || v_p)->'send'->>'kind' IS DISTINCT FROM 'prompt' THEN RAISE EXCEPTION 'FAIL [12 nochmal nach Fehler]'; END IF;
  s := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'replied', false));
  IF (s->>'prompt_id')::bigint IS DISTINCT FROM v_p THEN RAISE EXCEPTION 'FAIL [12 zweites Senden]: %', s; END IF;
  -- nichts bestaetigt (Senden gescheitert): eine neue Meldung kommt trotzdem durch
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 'zz_note', 'chat_id', '111', 'agent', 'agent.zz_advisor', 'options', '[]'::jsonb, 'payload', '{"subject":"s2"}'::jsonb));
  IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [12 blockiert]: %', r; END IF;
  -- eine liegen gebliebene Marke sendet nach fuenf Minuten nichts mehr von allein
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE id = (r->>'prompt_id')::bigint;
  UPDATE agent.chat_prompts SET payload = payload || jsonb_build_object('recall_due', true, 'recalled_at', now() - interval '6 minutes') WHERE id = v_p;
  s := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'replied', false));
  IF s->>'send' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'FAIL [12 alte Marke]: %', s; END IF;
  RAISE NOTICE 'PASS [12] Paket-Meldung';

  -- [13] aus der App: Mitglied darf, Senden steht in send, die Seite schliesst sich; erledigt -> Toast ohne send
  INSERT INTO zz_open.src (person_id, items) VALUES ('kid', pg_temp.it('k', 'warn'));
  r := core.fn_app_action('333', 'kid', 'open:k');
  IF r->>'ok' IS DISTINCT FROM 'true' OR r->>'close' IS DISTINCT FROM 'true' OR r->'send'->>'kind' IS DISTINCT FROM 'message' OR r->'send'->'messages'->0->>'chat_id' IS DISTINCT FROM '333'
     OR r->'send'->'messages'->0->>'text' IS DISTINCT FROM 'Antwort k' OR NOT r->'send' ? 'failed_toast' THEN RAISE EXCEPTION 'FAIL [13]: %', r; END IF;
  UPDATE agent.chat_prompts SET payload = payload - 'recalled_at' - 'recall_due' WHERE id = v_p;
  r := core.fn_app_action('111', 'owner', 'open:ask:' || v_p);
  IF r->'send'->>'kind' IS DISTINCT FROM 'prompt' OR r->'send'->>'chat_id' IS DISTINCT FROM '111' THEN RAISE EXCEPTION 'FAIL [13 Frage]: %', r; END IF;
  r := core.fn_app_action('111', 'owner', 'open:ask:' || v_p);
  IF r->>'ok' IS DISTINCT FROM 'true' OR r ? 'send' OR r->>'close' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [13 Doppeltipp]: %', r; END IF;
  -- dazwischen eine andere Frage geholt: die pausierte kommt wieder, auch nach wenigen Sekunden
  UPDATE agent.chat_prompts SET status = 'queued' WHERE id = v_p;
  IF core.fn_app_action('111', 'owner', 'open:ask:' || v_p)->'send'->>'kind' IS DISTINCT FROM 'prompt' THEN RAISE EXCEPTION 'FAIL [13 A-B-A]'; END IF;
  r := core.fn_app_action('111', 'owner', 'open:k');
  IF r->>'ok' IS DISTINCT FROM 'false' OR r->>'toast' IS DISTINCT FROM 'T:gone' OR r ? 'send' OR r ? 'close' THEN RAISE EXCEPTION 'FAIL [13 erledigt]: %', r; END IF;
  RAISE NOTICE 'PASS [13] App-Tipp';

  IF has_function_privilege('public', 'core.fn_open_items_message(text,int,text)', 'EXECUTE') OR has_function_privilege('public', 'core.fn_chat_prompt_recall_id(bigint)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL [14] oeffentlich'; END IF;
  IF has_function_privilege('public', 'core.fn_open_items(text,text,text[])', 'EXECUTE') OR has_function_privilege('public', 'core.fn_handle_open_cb(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL [14] oeffentlich'; END IF;
END $$;
ROLLBACK;
