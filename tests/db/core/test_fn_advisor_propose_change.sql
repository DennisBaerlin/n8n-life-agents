-- tests/db/core/test_fn_advisor_propose_change.sql
-- Kleine Aenderung am gueltigen Plan (Phase change): genau eine Frage statt eines Durchgangs durch alle Teile.
--   * Szene: Plan mit drei Teilen gilt, ein Thema wird geaendert -> Karte ohne "Teil k von m", nach dem Tipp der Auftrag fuer die
--     eine Frage, dann eine Karte plan_change; [Ja] veroeffentlicht mit den Werten der Karte.
--   * [Verwerfen] fragt nach und loescht erst dann den Entwurf samt Vormerkungen; der gueltige Plan bleibt unveraendert.
--   * Entwurf seit der Karte geaendert -> nichts veroeffentlicht, neuer Auftrag. Reine Streichung und mehrere Aenderungen.
--   * Kein Eingriff (handled false): erster Plan, ausdruecklicher ganzer Durchgang, nichts geaendert.
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

CREATE FUNCTION pg_temp.prop(p_sec text, p_topics text, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_propose_topics(jsonb_build_object('domain','__pc__','chat_id','111','section_key',p_sec,'topics',p_topics) || p_more) $f$;
CREATE FUNCTION pg_temp.ask(p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_propose_change('{"domain":"__pc__","chat_id":"111","check_findings":"[]","check_passes":1,"reminders":"[]"}'::jsonb || p_more) $f$;
CREATE FUNCTION pg_temp.nxt() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_next_chat_prompt('{"chat_id":"111","replied":false}') $f$;
CREATE FUNCTION pg_temp.tap(p_id bigint, p_key text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:%s', p_id, p_key), 'chat_id','111','chat_type','private')) $f$;
CREATE FUNCTION pg_temp.phase() RETURNS text LANGUAGE sql AS $f$
  SELECT core.fn_advisor_progress('{"domain":"__pc__","chat_id":"111"}')->>'phase' $f$;
CREATE FUNCTION pg_temp.vers() RETURNS text LANGUAGE sql AS $f$
  SELECT string_agg(status || ':' || version, ',' ORDER BY version) FROM agent.advisor_plans WHERE domain = '__pc__' $f$;
CREATE FUNCTION pg_temp.keys(p_id bigint) RETURNS text LANGUAGE sql AS $f$
  SELECT string_agg(COALESCE(l->>'key', l->>'title_key', '-'), ',' ORDER BY i)
    FROM agent.chat_prompts c, jsonb_array_elements(c.card->'lines') WITH ORDINALITY x(l, i) WHERE c.id = p_id $f$;

DO $$
DECLARE
  r      jsonb;
  v_id   bigint;
  v_id2  bigint;
  v_txt  text;
  v_day  text := (current_date + 40)::text;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','max','first_name','Max','last_name','M','role','partner','birth_date','1982-02-02','telegram_user_id',222,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  DELETE FROM core.advisors WHERE domain = '__pc__';
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step, stages) VALUES
    ('__pc__', '__pc___planning', 'finance.fn_advisor_review', 'agent.pc_advisor', 'core', true,
     '[{"key":"basis","sections":["household_basics","emergency_reserve"]},{"key":"ziele","sections":["goals_triggers"]}]');
  INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable)
  VALUES ('q', 'core.fn_answer_chat_prompt', 'core', true)
  ON CONFLICT (prefix) DO UPDATE SET handler_fn = EXCLUDED.handler_fn, member_permeable = true;
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.tpl.plan_sync_item', 'de', '{date}: {name}', 'core') ON CONFLICT (key, lang) DO NOTHING;
  DELETE FROM agent.advisor_plans WHERE domain = '__pc__';
  DELETE FROM agent.handoff_tasks WHERE domain = '__pc__';
  DELETE FROM agent.chat_prompts;

  -- ---------- 1) erster Plan: kein Eingriff ----------
  PERFORM pg_temp.prop('household_basics', '[{"topic":"Haushalt","content":"Zwei Erwachsene."}]');
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  IF pg_temp.keys(v_id) NOT LIKE 'core.prompt.topic_head,%' THEN RAISE EXCEPTION 'FAIL [1 Kopf erster Plan]: %', pg_temp.keys(v_id); END IF;
  PERFORM pg_temp.tap(v_id, 'accept');
  r := pg_temp.ask();
  IF ((r->>'ok')::boolean AND NOT (r->>'handled')::boolean) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [1 erster Plan]: %', r; END IF;
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','emergency_reserve','topic','Notgroschen','section_content','Drei Monatsausgaben.'));
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','goals_triggers','topic','Haus','section_content','Eigenkapital ansparen.',
    'handoff_tasks', '[{"kind":"other","text":"Sparplan Haus"}]'));
  r := agent.fn_advisor_publish_plan('{"domain":"__pc__","chat_id":"111","check_findings":"[]","check_passes":1,"reminders":"[]"}');
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [1 Vorbedingung]: %', r; END IF;
  DELETE FROM agent.chat_prompts;
  RAISE NOTICE 'PASS [1 erster Plan]';

  -- ---------- 2) Szene: eine neue Regel -> nie "Teil k von m", eine Frage ----------
  PERFORM pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","content":"Festgeld nur für Geld, das ein Jahr liegen kann."}]');
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  IF pg_temp.keys(v_id) NOT LIKE 'core.prompt.topic_head_change,%' THEN RAISE EXCEPTION 'FAIL [2 Kopf]: %', pg_temp.keys(v_id); END IF;
  -- solange die Themen-Karte wartet, gibt es nichts zu fragen
  r := pg_temp.tap(v_id, 'accept');
  v_txt := r->'continue'->>'text';
  IF (r->>'then' = 'continue' AND v_txt LIKE '%tool_publish_plan%' AND v_txt NOT LIKE '%next step%') IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [2 Folgeauftrag]: %', r; END IF;
  r := core.fn_advisor_progress('{"domain":"__pc__","chat_id":"111"}');
  IF (r->>'phase' = 'change' AND r->'current' = 'null'::jsonb AND r->'changes'->'new' = '["Festgeld-Regel"]'::jsonb
      AND r->'changes'->'changed' = '[]'::jsonb AND r->'changes'->'removed' = '[]'::jsonb) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [2 Stand]: %', r; END IF;
  r := pg_temp.ask(jsonb_build_object('reminders', jsonb_build_array(jsonb_build_object('label','Festgeld prüfen','remind_on',v_day))::text));
  IF ((r->>'ok')::boolean AND (r->>'handled')::boolean) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [2 Frage]: %', r; END IF;
  v_id := (r->>'prompt_id')::bigint;
  IF pg_temp.vers() <> 'active:1,draft:2' THEN RAISE EXCEPTION 'FAIL [2 Frage veroeffentlicht schon]: %', pg_temp.vers(); END IF;
  IF pg_temp.keys(v_id) <> 'core.prompt.change_head,core.prompt.change_ready,-,core.prompt.change_details,core.prompt.change_question' THEN
    RAISE EXCEPTION 'FAIL [2 Karte]: %', pg_temp.keys(v_id); END IF;
  IF (SELECT string_agg(o->>'key', ',' ORDER BY i) FROM agent.chat_prompts c, jsonb_array_elements(c.options) WITH ORDINALITY x(o, i) WHERE c.id = v_id)
     <> 'apply,note,discard' THEN RAISE EXCEPTION 'FAIL [2 Knoepfe]'; END IF;
  r := pg_temp.nxt();
  IF ((r->>'prompt_id')::bigint = v_id AND r->'card'->'lines'->2->>'text' LIKE '%Festgeld prüfen%'
      AND r->'card'->'lines'->3->>'text' = 'Festgeld nur für Geld, das ein Jahr liegen kann.') IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [2 gesendet]: %', r; END IF;
  r := pg_temp.tap(v_id, 'apply');
  IF ((r->>'ok')::boolean AND r->>'then' = 'next' AND (r->>'rollout')::boolean AND r->'edit'->>'append' IS NOT NULL) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [2 Ja]: %', r; END IF;
  IF pg_temp.vers() <> 'superseded:1,active:2' OR pg_temp.phase() <> 'enter' THEN RAISE EXCEPTION 'FAIL [2 gilt]: % %', pg_temp.vers(), pg_temp.phase(); END IF;
  IF (SELECT interview_state->'household_basics'->'topics'->0->>'content' FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'active')
     IS DISTINCT FROM 'Zwei Erwachsene.' THEN RAISE EXCEPTION 'FAIL [2 Rest des Plans]'; END IF;
  RAISE NOTICE 'PASS [2 eine Regel, eine Frage]';

  -- ---------- 3) reine Streichung ----------
  PERFORM pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","remove":true,"content":"Gilt nicht mehr."}]');
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  -- die Themen-Karte wartet noch auf den Tipp
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','household_basics','topic','Haushalt','section_content','Zwei Erwachsene, ein Kind.'));
  r := pg_temp.ask();
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'topic_card_open') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [3 Karte wartet]: %', r; END IF;
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','household_basics','topic','Haushalt','section_content','Zwei Erwachsene.'));
  PERFORM pg_temp.tap(v_id, 'accept');
  r := pg_temp.ask();
  v_id := (r->>'prompt_id')::bigint;
  IF pg_temp.keys(v_id) IS DISTINCT FROM 'core.prompt.change_head,core.prompt.change_removed,core.prompt.change_question' THEN
    RAISE EXCEPTION 'FAIL [3 Karte]: % %', r, pg_temp.keys(v_id); END IF;

  -- ---------- 4) Entwurf seit der Karte geaendert -> nichts gilt, neuer Auftrag ----------
  PERFORM pg_temp.nxt();
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','goals_triggers','topic','Haus','section_content','Eigenkapital in fünf Jahren.',
    'handoff_tasks', '[{"kind":"other","text":"Sparplan Haus neu"}]'));
  r := pg_temp.tap(v_id, 'apply');
  IF (r->>'then' = 'continue' AND r->'continue'->>'text' LIKE '%tool_publish_plan%') IS NOT TRUE OR pg_temp.vers() <> 'superseded:1,active:2,draft:3' THEN
    RAISE EXCEPTION 'FAIL [4 veraltet]: % %', r, pg_temp.vers(); END IF;
  RAISE NOTICE 'PASS [3+4 Streichung, veraltete Karte]';

  -- ---------- 5) mehrere Aenderungen; ein zweiter Aufruf ersetzt die Karte ----------
  r := pg_temp.ask();
  v_id := (r->>'prompt_id')::bigint;
  IF pg_temp.keys(v_id) IS DISTINCT FROM 'core.prompt.change_head,core.prompt.change_many,-,core.prompt.change_details,core.prompt.change_question' THEN
    RAISE EXCEPTION 'FAIL [5 Karte]: % %', r, pg_temp.keys(v_id); END IF;
  PERFORM pg_temp.nxt();
  v_id2 := (pg_temp.ask()->>'prompt_id')::bigint;
  IF (SELECT string_agg(status, ',' ORDER BY id) FROM agent.chat_prompts WHERE id IN (v_id, v_id2)) <> 'superseded,queued' THEN
    RAISE EXCEPTION 'FAIL [5 ersetzt]'; END IF;

  -- ---------- 6) Verwerfen: erst die Nachfrage, Zurueck bringt die Frage wieder ----------
  r := pg_temp.nxt();
  IF (r->>'prompt_id')::bigint <> v_id2 THEN RAISE EXCEPTION 'FAIL [6 offen]: %', r; END IF;
  r := pg_temp.tap(v_id2, 'discard');
  IF (r->>'then' = 'next') IS NOT TRUE OR pg_temp.vers() <> 'superseded:1,active:2,draft:3' THEN RAISE EXCEPTION 'FAIL [6 Nachfrage]: %', r; END IF;
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  IF pg_temp.keys(v_id) <> 'core.prompt.change_discard_ask' THEN RAISE EXCEPTION 'FAIL [6 Nachfrage-Karte]: %', pg_temp.keys(v_id); END IF;
  PERFORM pg_temp.tap(v_id, 'back');
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  IF pg_temp.keys(v_id) NOT LIKE 'core.prompt.change_head,%' THEN RAISE EXCEPTION 'FAIL [6 zurueck]: %', pg_temp.keys(v_id); END IF;
  PERFORM pg_temp.tap(v_id, 'discard');
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  IF NOT EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE domain = '__pc__' AND status = 'planned')
     OR NOT EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE domain = '__pc__' AND replaced_by_plan_id IS NOT NULL) THEN
    RAISE EXCEPTION 'FAIL [6 Vorbedingung Vormerkungen]'; END IF;
  r := pg_temp.tap(v_id, 'discard_yes');
  IF ((r->>'ok')::boolean AND r->'edit'->>'append' IS NOT NULL) IS NOT TRUE OR pg_temp.vers() <> 'superseded:1,active:2' THEN
    RAISE EXCEPTION 'FAIL [6 verworfen]: % %', r, pg_temp.vers(); END IF;
  IF (SELECT string_agg(text || ':' || status || ':' || (replaced_by_plan_id IS NULL), ',') FROM agent.handoff_tasks WHERE domain = '__pc__')
     IS DISTINCT FROM 'Sparplan Haus:open:true' THEN
    RAISE EXCEPTION 'FAIL [6 Vormerkungen]: %', (SELECT jsonb_agg(to_jsonb(t)) FROM agent.handoff_tasks t WHERE domain = '__pc__'); END IF;
  IF EXISTS (SELECT 1 FROM agent.chat_prompts WHERE status IN ('open', 'queued')) THEN RAISE EXCEPTION 'FAIL [6 Karte bleibt offen]'; END IF;
  RAISE NOTICE 'PASS [5+6 mehrere, verwerfen]';

  -- ---------- 7) nichts geaendert, Mitglied, ausdruecklicher ganzer Durchgang ----------
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','household_basics','topic','Haushalt','section_content','Zwei Erwachsene.'));
  r := pg_temp.ask();
  IF ((r->>'ok')::boolean AND NOT (r->>'handled')::boolean) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [7 nichts geaendert]: %', r; END IF;
  r := agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"222"}');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'no_permission') IS NOT TRUE OR pg_temp.vers() <> 'superseded:1,active:2,draft:3' THEN
    RAISE EXCEPTION 'FAIL [7 Mitglied verwirft]: %', r; END IF;
  r := pg_temp.ask('{"chat_id":"222"}');
  IF ((r->>'ok')::boolean AND NOT (r->>'handled')::boolean) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [7 Mitglied]: %', r; END IF;
  r := agent.fn_advisor_record_check_findings('{"domain":"__pc__","chat_id":"111","findings":"[]"}');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'small_change') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [7 Schlusspruefung]: %', r; END IF;
  r := agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [7 verwerfen]: %', r; END IF;
  r := agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  IF (r->>'code' = 'no_draft') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [7 ohne Entwurf]: %', r; END IF;

  PERFORM pg_temp.prop('household_basics', '[{"topic":"Haushalt","content":"Zwei Erwachsene, zwei Kinder."}]', '{"full_review":true}');
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  IF pg_temp.keys(v_id) NOT LIKE 'core.prompt.topic_head,%' THEN RAISE EXCEPTION 'FAIL [7 Kopf ganzer Durchgang]: %', pg_temp.keys(v_id); END IF;
  r := pg_temp.tap(v_id, 'accept');
  IF r->'continue'->>'text' NOT LIKE '%next step%' OR pg_temp.phase() <> 'talk' THEN RAISE EXCEPTION 'FAIL [7 ganzer Durchgang]: % %', r, pg_temp.phase(); END IF;
  r := pg_temp.ask();
  IF ((r->>'ok')::boolean AND NOT (r->>'handled')::boolean) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [7 kein Eingriff]: %', r; END IF;
  RAISE NOTICE 'PASS [7 kein Eingriff]';
END $$;

ROLLBACK;
