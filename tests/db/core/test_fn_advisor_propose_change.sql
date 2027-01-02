-- tests/db/core/test_fn_advisor_propose_change.sql
-- Kleine Aenderung am gueltigen Plan (Phase change): genau eine Frage statt eines Durchgangs durch alle Teile.
--   * Szene: Plan mit drei Teilen gilt, ein Thema wird geaendert -> der Vorschlag speichert in den Entwurf und stellt sofort die
--     eine Frage (plan_change), nie eine Themen-Karte davor; [Ja] veroeffentlicht mit den Werten der Karte.
--   * Zwei Vorschlaege nacheinander -> eine Karte mit allem; ein abgelehntes Thema speichert nichts; nichts anders -> keine Karte.
--   * [Verwerfen] fragt nach und loescht erst dann den Entwurf samt Vormerkungen; der gueltige Plan bleibt unveraendert.
--   * Entwurf seit der Karte geaendert -> nichts veroeffentlicht, neuer Auftrag. Reine Streichung und mehrere Aenderungen.
--   * Kein Eingriff (handled false): erster Plan, ausdruecklicher ganzer Durchgang, nichts geaendert.
--   * Mitgenommene Themen tragen ihren Grund (reason) auf der einen Karte, auch aus mehreren Aufrufen und gestrichene; er gilt nur
--     fuer diesen Entwurf und zaehlt nie als Aenderung.
--   * Ein Aufruf traegt Themen mehrerer Teile, weitere Aufrufe kommen auf dieselbe Karte; passt der Wortlaut nicht darauf: too_long, nichts gespeichert.
--   * Eine von mehreren Aenderungen zuruecknehmen (restore) laesst die anderen stehen.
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
CREATE FUNCTION pg_temp.chg(p_id bigint) RETURNS text LANGUAGE sql AS $f$
  SELECT string_agg(l->>'text', '|' ORDER BY i)
    FROM agent.chat_prompts c, jsonb_array_elements(c.card->'lines') WITH ORDINALITY x(l, i)
   WHERE c.id = p_id AND l->>'kind' IN ('text', 'row') AND NOT l ? 'key' $f$;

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
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.tpl.plan_sync_item', 'de', '{date}: {name}', 'core'),
    ('core.plan_md.date_line', 'de', '{date} · {label}', 'core') ON CONFLICT (key, lang) DO NOTHING;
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

  -- ---------- 2) Szene: eine neue Regel -> genau eine Frage, keine Themen-Karte davor ----------
  -- ein abgelehntes zweites Thema speichert auch das erste nicht
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","content":"Festgeld nur fuer ein Jahr."},{"topic":"Ort","content":"Auf dem Tages세geld."}]');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'mixed_script' AND (r->>'topic_index')::int = 2) IS NOT TRUE
     OR pg_temp.vers() <> 'active:1' OR EXISTS (SELECT 1 FROM agent.chat_prompts) THEN
    RAISE EXCEPTION 'FAIL [2 Ablehnung speichert]: % %', r, pg_temp.vers(); END IF;
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","content":"Festgeld nur für Geld, das ein Jahr liegen kann.","why":"Sonst kostet es Zinsen.","open_points":["Welche Bank?"],
         "handoff_tasks":[{"kind":"other","text":"Festgeld anlegen"}]}]');
  IF ((r->>'ok')::boolean AND (r->>'saved')::boolean AND (r->>'cards')::int = 1) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [2 Vorschlag]: %', r; END IF;
  IF (SELECT string_agg(kind || ':' || status, ',') FROM agent.chat_prompts) IS DISTINCT FROM 'plan_change:queued' THEN
    RAISE EXCEPTION 'FAIL [2 genau eine Frage]: %', (SELECT string_agg(kind || ':' || status, ',') FROM agent.chat_prompts); END IF;
  IF pg_temp.keys((r->'prompt_ids'->>0)::bigint) IS DISTINCT FROM
     'core.prompt.change_head,core.prompt.change_ready,core.prompt.change_enter,core.prompt.topic_open_point,core.prompt.change_details,core.prompt.change_question' THEN
    RAISE EXCEPTION 'FAIL [2 Karte nennt Eintrag und offenen Punkt]: %', pg_temp.keys((r->'prompt_ids'->>0)::bigint); END IF;
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  IF v_id IS DISTINCT FROM (r->'prompt_ids'->>0)::bigint THEN RAISE EXCEPTION 'FAIL [2 Frage kommt]: %', v_id; END IF;
  IF (SELECT card::text FROM agent.chat_prompts WHERE id = v_id) LIKE '%Sonst kostet es Zinsen.%' THEN RAISE EXCEPTION 'FAIL [2 Hintergrund gehoert ins Plan-Dokument, nicht auf die Frage]'; END IF;
  -- abgelehnte Angaben (Tag vorbei): nichts gespeichert, die alte Frage bleibt mit ihrem Entwurf stehen
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Eigenkapital bald."}]', jsonb_build_object('reminders',
         jsonb_build_array(jsonb_build_object('label','Haus','remind_on',(current_date - 3)::text))::text));
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'invalid_date') IS NOT TRUE
     OR (SELECT string_agg(id || ':' || status, ',') FROM agent.chat_prompts) IS DISTINCT FROM v_id || ':open'
     OR (SELECT interview_state::text FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft') LIKE '%Eigenkapital bald%' THEN
    RAISE EXCEPTION 'FAIL [2 Ablehnung laesst die Frage stehen]: % %', r, (SELECT string_agg(id || ':' || status, ',') FROM agent.chat_prompts); END IF;
  -- die Schlusspruefung bleibt Pflicht, wo das Paket sie verlangt
  INSERT INTO core.config (category, key, value, package, value_type) VALUES ('advisor', 'final_check_required', 'true', 'core', 'boolean')
  ON CONFLICT (category, key) DO UPDATE SET value = EXCLUDED.value, package = EXCLUDED.package;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Eigenkapital bald."}]');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'final_check_missing') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [2 Schlusspruefung Pflicht]: %', r; END IF;
  UPDATE core.config SET value = 'false' WHERE package = 'core' AND category = 'advisor' AND key = 'final_check_required';
  -- wieder wie im gueltigen Plan: kein Entwurf bleibt liegen, keine Karte
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","remove":true,"content":"neu fassen"}]');
  IF pg_temp.vers() <> 'active:1' OR EXISTS (SELECT 1 FROM agent.chat_prompts WHERE status IN ('open','queued'))
     OR (r->>'cards')::int IS DISTINCT FROM 0 OR EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE domain = '__pc__' AND status = 'planned') THEN
    RAISE EXCEPTION 'FAIL [2 wieder wie vorher -> keine Karte, kein Entwurf]: % %', r, pg_temp.vers(); END IF;
  -- nur ein vereinbarter Eintrag ist neu, der Text bleibt: auch das ist eine Frage
  r := pg_temp.prop('household_basics', '[{"topic":"Haushalt","content":"Zwei Erwachsene.","handoff_tasks":[{"kind":"other","text":"Kindergeld eintragen"}]}]');
  IF pg_temp.keys((r->'prompt_ids'->>0)::bigint) IS DISTINCT FROM 'core.prompt.change_head,core.prompt.change_enter,core.prompt.change_question' THEN
    RAISE EXCEPTION 'FAIL [2 nur ein Eintrag]: % %', r, pg_temp.keys((r->'prompt_ids'->>0)::bigint); END IF;
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  PERFORM pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","content":"Festgeld nur für Geld, das ein Jahr liegen kann."}]');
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
  -- ein weiterer Vorschlag ohne Datum: die schon vereinbarte Erinnerung bleibt auf der neuen Karte
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","content":"Festgeld nur für Geld, das zwei Jahre liegen kann."}]');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF (SELECT card::text FROM agent.chat_prompts WHERE id = v_id) NOT LIKE '%Festgeld prüfen%' THEN RAISE EXCEPTION 'FAIL [2 Erinnerung verloren]: %', r; END IF;
  -- die eben vereinbarte, noch nie angelegte Erinnerung wieder abgesagt: keine Ablehnung, sie faellt nur weg; danach wieder vereinbart
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","content":"Festgeld nur für Geld, das zwei Jahre liegen kann."}]',
         '{"reminders":"[]","retire":"[{\"label\":\"Festgeld prüfen\"}]"}');
  IF ((r->>'ok')::boolean AND (r->>'cards')::int = 1) IS NOT TRUE
     OR (SELECT card::text FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint) LIKE '%Festgeld prüfen%' THEN
    RAISE EXCEPTION 'FAIL [2 Erinnerung wieder abgesagt]: %', r; END IF;
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","content":"Festgeld nur für Geld, das zwei Jahre liegen kann."}]',
         jsonb_build_object('reminders', jsonb_build_array(jsonb_build_object('label','Festgeld prüfen','remind_on',v_day))::text));
  v_id := (r->'prompt_ids'->>0)::bigint;
  PERFORM pg_temp.nxt();
  r := pg_temp.tap(v_id, 'apply');
  IF ((r->>'ok')::boolean AND r->>'then' = 'next' AND (r->>'rollout')::boolean AND r->'edit'->>'append' IS NOT NULL) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [2 Ja]: %', r; END IF;
  IF pg_temp.vers() <> 'superseded:1,active:2' OR pg_temp.phase() <> 'enter' THEN RAISE EXCEPTION 'FAIL [2 gilt]: % %', pg_temp.vers(), pg_temp.phase(); END IF;
  IF (SELECT interview_state->'household_basics'->'topics'->0->>'content' FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'active')
     IS DISTINCT FROM 'Zwei Erwachsene.' THEN RAISE EXCEPTION 'FAIL [2 Rest des Plans]'; END IF;
  RAISE NOTICE 'PASS [2 eine Regel, eine Frage]';

  -- ---------- 3) reine Streichung ----------
  -- der Termin aus dem gueltigen Plan steht weiter in der Liste, aus der sein Dokument entsteht
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Festgeld-Regel","remove":true,"content":"Gilt nicht mehr."}]', '{"reminders":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF (SELECT payload->'params'->'reminders' FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM jsonb_build_array(jsonb_build_object('label','Festgeld prüfen','remind_on',v_day,'from_plan',true)) THEN
    RAISE EXCEPTION 'FAIL [3 Termin im Plan-Dokument]: %', (SELECT payload->'params' FROM agent.chat_prompts WHERE id = v_id); END IF;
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

  -- ---------- 5) mehrere Aenderungen; ein zweiter Vorschlag ersetzt die Karte und zaehlt alles auf ----------
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Eigenkapital in fünf Jahren."}]');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF pg_temp.keys(v_id) IS DISTINCT FROM 'core.prompt.change_head,core.prompt.change_many,-,core.prompt.change_enter,core.prompt.change_drop,core.prompt.change_details,core.prompt.change_question' THEN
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

  -- ---------- 8) eine schon verschickte Themen-Karte von vor der Aenderung: der Tipp fuehrt weiter zur einen Frage ----------
  DELETE FROM agent.chat_prompts;
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, payload, message_id, sent_at)
  VALUES ('111', 'erika', 'agent.pc_advisor', 'topic', 'open', '{"lines":[]}', '[{"key":"accept","label_key":"core.prompt.button.accept"}]',
          '{"domain":"__pc__","section_key":"household_basics","topics":[{"topic":"Haushalt","section_content":"Drei Erwachsene."}]}', 5, now()) RETURNING id INTO v_id;
  r := pg_temp.ask();
  IF ((r->>'ok')::boolean AND NOT (r->>'handled')::boolean) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [8 ohne Entwurf]: %', r; END IF;
  r := pg_temp.tap(v_id, 'accept');
  IF (r->>'then' = 'continue' AND r->'continue'->>'text' LIKE '%tool_publish_plan%') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [8 alte Karte]: %', r; END IF;
  RAISE NOTICE 'PASS [8 alte Themen-Karte]';

  -- ---------- 9) dem gueltigen Plan fehlen Teile: Themen-Karte wie sonst, nichts gespeichert ----------
  DELETE FROM agent.chat_prompts;
  DELETE FROM agent.advisor_plans WHERE domain = '__pc__';
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','household_basics','topic','Haushalt','section_content','Zwei Erwachsene.'));
  UPDATE agent.advisor_plans SET status = 'active' WHERE domain = '__pc__';
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","content":"Drei Monatsausgaben."}]');
  IF ((r->>'cards')::int = 1 AND r->'saved' IS NULL) IS NOT TRUE OR pg_temp.vers() <> 'active:1'
     OR (SELECT string_agg(kind || ':' || status, ',') FROM agent.chat_prompts) IS DISTINCT FROM 'topic:queued' THEN
    RAISE EXCEPTION 'FAIL [9 Plan mit Luecken]: % %', r, pg_temp.vers(); END IF;
  RAISE NOTICE 'PASS [9 Plan mit Luecken]';

  -- ---------- 10) Erinnerung geaendert, waehrend die Frage wartet: der Tipp macht das nie rueckgaengig ----------
  DELETE FROM agent.chat_prompts;
  DELETE FROM agent.handoff_tasks WHERE domain = '__pc__';
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','emergency_reserve','topic','Notgroschen','section_content','Drei Monatsausgaben.'));
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','goals_triggers','topic','Haus','section_content','Eigenkapital ansparen.',
    'handoff_tasks', '[{"kind":"other","text":"Sparplan Haus"},{"kind":"other","text":"Bausparer"}]'));
  DELETE FROM agent.monitor_triggers WHERE domain = '__pc__';
  r := agent.fn_advisor_publish_plan(jsonb_build_object('domain','__pc__','chat_id','111','check_findings','[]','check_passes',1,'reminders', jsonb_build_array(
         jsonb_build_object('label','Steuererklärung','remind_on',v_day), jsonb_build_object('label','Bank fragen','remind_on',v_day), jsonb_build_object('label','Zins prüfen','remind_on',v_day))::text));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [10 Vorbedingung]: %', r; END IF;
  INSERT INTO agent.monitor_triggers (domain, package, label, trigger_type, acquisition_method, due_date, check_interval)
  VALUES ('__pc__', 'core', 'Steuer', 'date', 'none', v_day::date, '1 day');
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","content":"Vier Monatsausgaben."}]', '{"reminders":"[]","retire":"[{\"label\":\"Zins prüfen\"}]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  -- ein eigener Termin, dessen Name nur der Anfang einer Zeile im Dokument ist, gehoert nicht dazu
  IF (SELECT string_agg(e->>'label', ',' ORDER BY e->>'label') FROM agent.chat_prompts c, jsonb_array_elements(c.payload->'params'->'reminders') e WHERE c.id = v_id)
     IS DISTINCT FROM 'Bank fragen,Steuererklärung' THEN RAISE EXCEPTION 'FAIL [10 Termine des Plans]: %', (SELECT payload FROM agent.chat_prompts WHERE id = v_id); END IF;
  PERFORM pg_temp.nxt();
  UPDATE agent.monitor_triggers SET due_date = current_date + 90 WHERE domain = '__pc__' AND label = 'Steuererklärung';
  DELETE FROM agent.monitor_triggers WHERE domain = '__pc__' AND label IN ('Bank fragen', 'Zins prüfen');
  r := pg_temp.tap(v_id, 'apply');
  IF (r->>'rollout')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [10 Tipp]: %', r; END IF;
  IF (SELECT string_agg(label || ':' || (due_date - current_date), ',' ORDER BY label) FROM agent.monitor_triggers WHERE domain = '__pc__')
     IS DISTINCT FROM 'Steuer:40,Steuererklärung:90' THEN
    RAISE EXCEPTION 'FAIL [10 Tipp dreht Erinnerungen zurueck]: %', (SELECT string_agg(label || ':' || (due_date - current_date), ',' ORDER BY label) FROM agent.monitor_triggers WHERE domain = '__pc__'); END IF;
  IF (SELECT plan_md FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'active') NOT LIKE '%' || (current_date + 90)::text || ' · Steuererklärung%' THEN
    RAISE EXCEPTION 'FAIL [10 Dokument]: %', (SELECT replace(plan_md, E'\n', ' | ') FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'active'); END IF;
  RAISE NOTICE 'PASS [10 Erinnerungen bleiben, wie sie sind]';

  -- ---------- 11) nur ein vereinbarter Eintrag faellt weg: eine Frage, die ihn nennt; unveraendert erneut geschickt: keine ----------
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Eigenkapital ansparen.","handoff_tasks":[{"kind":"other","text":"Sparplan Haus"},{"kind":"other","text":"Bausparer"}]}]', '{"reminders":"[]"}');
  IF ((r->>'cards')::int = 0 AND pg_temp.vers() NOT LIKE '%draft%') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [11 dieselben Eintraege]: % %', r, pg_temp.vers(); END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Eigenkapital ansparen.","handoff_tasks":[{"kind":"other","text":"Sparplan Haus"}]}]', '{"reminders":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF pg_temp.keys(v_id) IS DISTINCT FROM 'core.prompt.change_head,core.prompt.change_drop,core.prompt.change_question'
     OR (SELECT card::text FROM agent.chat_prompts WHERE id = v_id) NOT LIKE '%Bausparer%' THEN
    RAISE EXCEPTION 'FAIL [11 Eintrag faellt weg]: % %', r, pg_temp.keys(v_id); END IF;
  PERFORM pg_temp.nxt();
  PERFORM pg_temp.tap(v_id, 'apply');
  IF (SELECT string_agg(text || ':' || status, ',') FROM agent.handoff_tasks WHERE domain = '__pc__') IS DISTINCT FROM 'Sparplan Haus:open' THEN
    RAISE EXCEPTION 'FAIL [11 Vormerkungen]: %', (SELECT string_agg(text || ':' || status, ',') FROM agent.handoff_tasks WHERE domain = '__pc__'); END IF;
  RAISE NOTICE 'PASS [11 Eintrag faellt weg]';

  -- ---------- 12) Abschnitt des gueltigen Plans ohne Themen (Altbestand): der neue Wortlaut steht auf der Karte ----------
  UPDATE agent.advisor_plans SET interview_state = jsonb_set(interview_state, '{emergency_reserve}', '{"content":"Alter Text zur Reserve."}')
   WHERE domain = '__pc__' AND status = 'active';
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Tagesgeld","content":"Die Reserve liegt auf dem Tagesgeldkonto.","open_points":["Welche Bank?"]}]', '{"reminders":"[]"}');
  IF ((r->>'saved')::boolean AND (r->>'cards')::int = 1
      AND (SELECT card::text FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint) LIKE ALL (ARRAY['%Die Reserve liegt auf dem Tagesgeldkonto.%', '%Welche Bank?%'])) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [12 Wortlaut fehlt]: % %', r, (SELECT card FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint); END IF;
  RAISE NOTICE 'PASS [12 Abschnitt ohne Themen]';

  -- ---------- 13) Ablehnung ohne Code: zurueck an den Berater, die offene Frage bleibt ----------
  SELECT id INTO v_id FROM agent.chat_prompts WHERE status = 'queued';
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','household_basics','topic','Haushalt','section_content','Zwei Erwachsene.','section_data','{"goal":{"amount":1}}'));
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Eigenkapital bald.","section_data":{"goal":{"amount":2}}}]', '{"reminders":"[]"}');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'publish_rejected' AND r->>'reason' LIKE '%goal%') IS NOT TRUE
     OR (SELECT string_agg(id::text, ',') FROM agent.chat_prompts WHERE status IN ('open', 'queued')) IS DISTINCT FROM v_id::text THEN
    RAISE EXCEPTION 'FAIL [13 Ablehnung ohne Code]: %', r; END IF;
  RAISE NOTICE 'PASS [13 Ablehnung ohne Code]';

  -- ---------- 14) die Frage lag ueber den Tag der neuen Erinnerung hinaus: das Ja gilt trotzdem, erinnert wird heute ----------
  DELETE FROM agent.chat_prompts;
  DELETE FROM agent.handoff_tasks WHERE domain = '__pc__';
  DELETE FROM agent.advisor_plans WHERE domain = '__pc__';
  DELETE FROM agent.monitor_triggers WHERE domain = '__pc__';
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','household_basics','topic','Haushalt','section_content','Zwei Erwachsene.'));
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','emergency_reserve','topic','Notgroschen','section_content','Drei Monatsausgaben.','open_points','["Welche Bank?"]'));
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111','section_key','goals_triggers','topic','Haus','section_content','Eigenkapital ansparen.',
    'handoff_tasks', '[{"kind":"other","text":"Sparplan Haus"}]'));
  r := agent.fn_advisor_publish_plan(jsonb_build_object('domain','__pc__','chat_id','111','check_findings','[]','check_passes',1,'reminders',
         jsonb_build_array(jsonb_build_object('label','Steuererklärung','remind_on',v_day))::text));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [14 Vorbedingung]: %', r; END IF;
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","content":"Vier Monatsausgaben."}]',
         jsonb_build_object('reminders', jsonb_build_array(jsonb_build_object('label','Zins prüfen','remind_on',core.fn_today() + 2))::text));
  v_id := (r->'prompt_ids'->>0)::bigint;
  PERFORM pg_temp.nxt();
  -- drei Tage spaeter: beide Tage der Karte ruecken in die Vergangenheit
  UPDATE agent.chat_prompts SET payload = replace(replace(payload::text, (core.fn_today())::text, (core.fn_today() - 3)::text), (core.fn_today() + 2)::text, (core.fn_today() - 1)::text)::jsonb WHERE id = v_id;
  r := pg_temp.tap(v_id, 'apply');
  IF (r->>'rollout')::boolean IS NOT TRUE
     OR (SELECT due_date FROM agent.monitor_triggers WHERE domain = '__pc__' AND label = 'Zins prüfen') IS DISTINCT FROM core.fn_today() THEN
    RAISE EXCEPTION 'FAIL [14 spaetes Ja]: % %', r, (SELECT due_date FROM agent.monitor_triggers WHERE domain = '__pc__' AND label = 'Zins prüfen'); END IF;
  RAISE NOTICE 'PASS [14 spaetes Ja]';

  -- ---------- 15) ein Thema klaert den offenen Punkt eines anderen: weiter eine Frage, mit beiden Wortlauten ----------
  r := pg_temp.prop('goals_triggers', format('[{"topic":"Haus","content":"Eigenkapital bei der Musterbank.","resolves":[%s]}]',
         (SELECT interview_state->'emergency_reserve'->'topics'->0->'open_points'->0->>'id' FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'active')), '{"reminders":"[]"}');
  IF ((r->>'saved')::boolean AND (r->>'cards')::int = 1
      AND (SELECT card::text FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint) LIKE ALL (ARRAY['%Eigenkapital bei der Musterbank.%', '%Vier Monatsausgaben.%'])) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [15 offener Punkt geklaert]: % %', r, (SELECT card FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint); END IF;
  PERFORM pg_temp.nxt();
  PERFORM pg_temp.tap((r->'prompt_ids'->>0)::bigint, 'apply');
  RAISE NOTICE 'PASS [15 offener Punkt geklaert]';

  -- ---------- 16) Text wie im gueltigen Plan, aber eine neue Erinnerung: sie geht nicht verloren ----------
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Eigenkapital bei der Musterbank."}]',
         jsonb_build_object('reminders', jsonb_build_array(jsonb_build_object('label','Bank anrufen','remind_on',v_day))::text));
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF ((r->>'cards')::int = 1 AND (SELECT card::text || (payload->>'label') FROM agent.chat_prompts WHERE id = v_id) LIKE '%Bank anrufen%') IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [16 nur Erinnerung]: %', r; END IF;
  PERFORM pg_temp.nxt();
  PERFORM pg_temp.tap(v_id, 'apply');
  IF NOT EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE domain = '__pc__' AND label = 'Bank anrufen' AND due_date::text = v_day) THEN RAISE EXCEPTION 'FAIL [16 Erinnerung fehlt]'; END IF;
  RAISE NOTICE 'PASS [16 nur Erinnerung]';

  -- ---------- 17) der Berater schickt einen bestehenden Termin unveraendert mit: verschoben bleibt verschoben ----------
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","content":"Fünf Monatsausgaben."}]',
         jsonb_build_object('reminders', jsonb_build_array(jsonb_build_object('label','Steuererklärung','remind_on',v_day))::text));
  v_id := (r->'prompt_ids'->>0)::bigint;
  PERFORM pg_temp.nxt();
  UPDATE agent.monitor_triggers SET due_date = current_date + 90 WHERE domain = '__pc__' AND label = 'Steuererklärung';
  PERFORM pg_temp.tap(v_id, 'apply');
  IF (SELECT due_date - current_date FROM agent.monitor_triggers WHERE domain = '__pc__' AND label = 'Steuererklärung') IS DISTINCT FROM 90
     OR pg_temp.vers() LIKE '%draft%' THEN
    RAISE EXCEPTION 'FAIL [17 mitgeschickter Termin]: % %', (SELECT due_date FROM agent.monitor_triggers WHERE domain = '__pc__' AND label = 'Steuererklärung'), pg_temp.vers(); END IF;
  -- zurueck auf den bestehenden Tag, nachdem die vorige Frage ihn verschieben wollte: das Neueste gilt
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","content":"Sechs Monatsausgaben."}]',
         jsonb_build_object('reminders', jsonb_build_array(jsonb_build_object('label','Steuererklärung','remind_on',v_day))::text));
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","content":"Sechs Monatsausgaben, sofort."}]',
         jsonb_build_object('reminders', jsonb_build_array(jsonb_build_object('label','Steuererklärung','remind_on',current_date + 90))::text));
  IF (SELECT e->>'remind_on' FROM agent.chat_prompts c, jsonb_array_elements(c.payload->'params'->'reminders') e
       WHERE c.id = (r->'prompt_ids'->>0)::bigint AND e->>'label' = 'Steuererklärung') IS DISTINCT FROM (current_date + 90)::text THEN
    RAISE EXCEPTION 'FAIL [17 das Neueste gilt]: %', (SELECT payload FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint); END IF;
  PERFORM pg_temp.nxt();
  PERFORM pg_temp.tap((r->'prompt_ids'->>0)::bigint, 'apply');
  RAISE NOTICE 'PASS [17 mitgeschickter Termin]';

  -- ---------- 18) Thema umbenannt, Eintrag gleich: er zaehlt weder als neu noch als weggefallen ----------
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","replaces_topic":"Haus","content":"Eigenkapital bei der Musterbank.","handoff_tasks":[{"kind":"other","text":"Sparplan Haus"}]}]', '{"reminders":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF ((r->>'cards')::int = 1 AND pg_temp.keys(v_id) !~ 'change_drop|change_enter') IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [18 umbenannt]: % %', r, pg_temp.keys(v_id); END IF;
  RAISE NOTICE 'PASS [18 umbenannt]';

  -- ---------- 19) Karte liegt weiter oben, darunter ist eine Preis-Meldung offen: Verwerfen und Zurueck antworten sofort ----------
  UPDATE agent.chat_prompts SET status = 'queued', message_id = 8101, sent_at = now(), payload = payload || jsonb_build_object('parked_at', now()) WHERE id = v_id;
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('t_pc_price', 'core.fn_prompt_answer_choice', 'finance', 'supersede');
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at)
  VALUES ('111','erika','agent.finance','t_pc_price','open','{"lines":[{"kind":"text","text":"Preis gestiegen"}]}','[{"key":"o1","label":"Passt"}]', 8102, now()) RETURNING id INTO v_id2;
  PERFORM pg_temp.tap(v_id, 'discard');
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  IF pg_temp.keys(v_id) IS DISTINCT FROM 'core.prompt.change_discard_ask' THEN RAISE EXCEPTION 'FAIL [19 Nachfrage haengt]: %', pg_temp.keys(v_id); END IF;
  PERFORM pg_temp.tap(v_id, 'back');
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  IF pg_temp.keys(v_id) NOT LIKE 'core.prompt.change_head,%' IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [19 Frage kommt nicht zurueck]: %', pg_temp.keys(v_id); END IF;
  IF (pg_temp.tap(v_id2, 'o1')->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [19 Preis-Meldung tot]'; END IF;
  RAISE NOTICE 'PASS [19 Verwerfen an der alten Karte]';

  -- ---------- 20) bewusst offen gelassener Widerspruch bleibt auf der naechsten Frage, bis er geklaert ist ----------
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","content":"Eigenkapital in vier Jahren."}]',
         '{"reminders":"[]","check_findings":"[{\"text\":\"Notgroschen und Haus passen nicht\",\"outcome\":\"deferred\"}]"}');
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","content":"Eigenkapital in drei Jahren."}]', '{"reminders":"[]","check_findings":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF (SELECT card::text LIKE '%Notgroschen und Haus passen nicht%' AND payload->'params' ? 'accepted_latch' FROM agent.chat_prompts WHERE id = v_id) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [20 offener Widerspruch verloren]: %', (SELECT payload FROM agent.chat_prompts WHERE id = v_id); END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","content":"Eigenkapital in zwei Jahren."}]',
         '{"reminders":"[]","check_findings":"[{\"text\":\"Notgroschen und Haus passen nicht\",\"outcome\":\"resolved\"}]"}');
  IF (SELECT card::text LIKE '%Notgroschen und Haus passen nicht%' FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint) IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [20 geklaert, steht aber noch da]'; END IF;
  RAISE NOTICE 'PASS [20 offener Widerspruch]';

  -- ---------- 21) hoehere Rate: abhaengige Themen anderer Teile kommen mit Grund auf dieselbe eine Karte ----------
  DELETE FROM agent.chat_prompts;
  DELETE FROM agent.handoff_tasks WHERE domain = '__pc__';
  DELETE FROM agent.advisor_plans WHERE domain = '__pc__';
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.tpl.plan_changes_new', 'de', 'Neu: {topics}', 'core'),
    ('core.tpl.plan_changes_changed', 'de', 'Geändert: {topics}', 'core'), ('core.tpl.plan_changes_removed', 'de', 'Entfällt: {topics}', 'core')
  ON CONFLICT (key, lang) DO NOTHING;
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__pc__','chat_id','111') || x) FROM (VALUES
    ('{"section_key":"household_basics","topic":"Kreditrate","section_content":"300 Euro im Monat."}'::jsonb),
    ('{"section_key":"household_basics","topic":"Puffer","section_content":"100 Euro im Monat."}'),
    ('{"section_key":"emergency_reserve","topic":"Notgroschen","section_content":"Drei Monatsausgaben."}'),
    ('{"section_key":"goals_triggers","topic":"Haus","section_content":"Eigenkapital ansparen."}'),
    ('{"section_key":"goals_triggers","topic":"Sondertilgung","section_content":"Einmal im Jahr."}'),
    ('{"section_key":"goals_triggers","topic":"Puffer","section_content":"Bleibt frei."}')) v(x);
  r := agent.fn_advisor_publish_plan('{"domain":"__pc__","chat_id":"111","check_findings":"[]","check_passes":1,"reminders":"[]"}');
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [21 Vorbedingung]: %', r; END IF;
  DELETE FROM agent.chat_prompts;

  r := pg_temp.prop('household_basics', '[{"topic":"Kreditrate","content":"350 Euro im Monat."},
         {"section_key":"emergency_reserve","topic":"Notgroschen","content":"Drei Monatsausgaben mit der neuen Rate.","reason":" weil die höhere Rate\neure festen Ausgaben erhöht. "},
         {"section_key":"goals_triggers","topic":"Sondertilgung","remove":true,"reason":"weil das Geld jetzt in die Rate geht"},
         {"section_key":"goals_triggers","topic":"Puffer","content":"Bleibt frei, 50 Euro weniger.","reason":"weil die Rate steigt"}]', '{"reminders":"[]","check_findings":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF (SELECT count(*) FROM agent.chat_prompts WHERE status IN ('open', 'queued')) <> 1 OR (r->>'cards')::int IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL [21 genau eine Frage]: %', r; END IF;
  IF pg_temp.chg(v_id) IS DISTINCT FROM '• Geändert: Kreditrate|• Geändert: Notgroschen (weil die höhere Rate eure festen Ausgaben erhöht)'
       || '|• Geändert: Puffer (weil die Rate steigt)|• Entfällt: Sondertilgung (weil das Geld jetzt in die Rate geht)' THEN
    RAISE EXCEPTION 'FAIL [21 Gruende]: %', pg_temp.chg(v_id); END IF;
  IF (SELECT card::text LIKE '%50 Euro weniger.%' AND card::text NOT LIKE '%100 Euro im Monat.%' FROM agent.chat_prompts WHERE id = v_id) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [21 Wortlaut eines unveraenderten Themas]: %', (SELECT card FROM agent.chat_prompts WHERE id = v_id); END IF;
  -- ein weiterer Aufruf behaelt die Gruende des ersten; gleicher Themen-Name in einem anderen Teil, ohne Grund: er erbt ihn nicht
  r := pg_temp.prop('household_basics', '[{"topic":"Puffer","content":"50 Euro im Monat."}]', '{"reminders":"[]","check_findings":"[]"}');
  IF pg_temp.chg((r->'prompt_ids'->>0)::bigint) NOT LIKE '• Geändert: Kreditrate, Puffer – core.plan_section.household_basics|%|• Geändert: Puffer – core.plan_section.goals_triggers (weil die Rate steigt)%' THEN
    RAISE EXCEPTION 'FAIL [21 gleicher Name, anderer Teil]: %', pg_temp.chg((r->'prompt_ids'->>0)::bigint); END IF;
  -- neu gespeichert ohne Grund: der alte gilt nicht weiter
  r := pg_temp.prop('goals_triggers', '[{"topic":"Puffer","content":"Bleibt frei, 60 Euro weniger."}]', '{"reminders":"[]","check_findings":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF pg_temp.chg(v_id) LIKE '%weil die Rate steigt%' IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [21 alter Grund]: %', pg_temp.chg(v_id); END IF;
  -- der Entwurf zeigt dem Berater den Grund (er schickt ihn beim Nachbessern wieder mit)
  IF (SELECT to_jsonb(x)::text LIKE '%festen Ausgaben%' FROM core.fn_advisor_read_plan('__pc__', '111') x WHERE x.status = 'draft') IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [21 Grund im Entwurf lesbar]'; END IF;
  RAISE NOTICE 'PASS [21 Gruende auf einer Karte]';

  -- ---------- 22) nach dem Ja: der Grund gehoert zu dieser Aenderung, nicht zum Plan ----------
  PERFORM pg_temp.nxt();
  PERFORM pg_temp.tap(v_id, 'apply');
  IF pg_temp.vers() <> 'superseded:1,active:2' THEN RAISE EXCEPTION 'FAIL [22 gilt]: %', pg_temp.vers(); END IF;
  IF EXISTS (SELECT 1 FROM core.fn_advisor_read_plan('__pc__', '111') x WHERE to_jsonb(x)::text ~ 'festen Ausgaben|change_reason|jetzt in die Rate')
    THEN RAISE EXCEPTION 'FAIL [22 Grund im gueltigen Plan]'; END IF;
  DELETE FROM agent.chat_prompts;
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Ort","content":"Auf dem Tagesgeld."}]', '{"reminders":"[]","check_findings":"[]"}');
  r := pg_temp.prop('household_basics', '[{"topic":"Kreditrate","content":"340 Euro im Monat."}]', '{"reminders":"[]","check_findings":"[]"}');
  IF pg_temp.chg((r->'prompt_ids'->>0)::bigint) IS DISTINCT FROM 'Neu: Ort · Geändert: Kreditrate' THEN
    RAISE EXCEPTION 'FAIL [22 ohne Gruende wie bisher]: %', pg_temp.chg((r->'prompt_ids'->>0)::bigint); END IF;
  IF (SELECT interview_state::text ~ 'festen Ausgaben|jetzt in die Rate' FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [22 alter Grund im neuen Entwurf]'; END IF;
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  DELETE FROM agent.chat_prompts;
  RAISE NOTICE 'PASS [22 Grund endet mit dem Ja]';

  -- ---------- 23) ein Thema allein: Karte wie bisher, auch wenn der Berater einen Grund mitschickt ----------
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","content":"Vier Monatsausgaben.","reason":"weil du es willst"}]', '{"reminders":"[]","check_findings":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF pg_temp.keys(v_id) IS DISTINCT FROM 'core.prompt.change_head,core.prompt.change_ready,core.prompt.change_details,core.prompt.change_question'
     OR (SELECT card::text LIKE '%weil du es willst%' FROM agent.chat_prompts WHERE id = v_id) IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [23 ein Thema]: %', (SELECT card FROM agent.chat_prompts WHERE id = v_id); END IF;
  -- nur der Grund ist anders: kein Unterschied zum gueltigen Plan
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","content":"Drei Monatsausgaben mit der neuen Rate.","reason":"weil du es willst"}]', '{"reminders":"[]","check_findings":"[]"}');
  IF (r->>'cards')::int IS DISTINCT FROM 0 OR pg_temp.vers() LIKE '%draft%' THEN RAISE EXCEPTION 'FAIL [23 Grund ist keine Aenderung]: %', r; END IF;
  RAISE NOTICE 'PASS [23 ein Thema wie bisher]';

  -- ---------- 24) Grund zu lang oder in gemischter Schrift: abgelehnt ohne Speichern, auch beim Streichen; kuerzer geht es ----------
  r := pg_temp.prop('goals_triggers', jsonb_build_array(jsonb_build_object('topic','Haus','content','Später.','reason',repeat('x', 121)))::text, '{"reminders":"[]","check_findings":"[]"}');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'reason_too_long' AND (r->>'max')::int = 120 AND (r->>'topic_index')::int = 1) IS NOT TRUE
     OR pg_temp.vers() LIKE '%draft%' THEN RAISE EXCEPTION 'FAIL [24 zu lang]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', jsonb_build_array(jsonb_build_object('topic','Puffer','remove',true,'reason',repeat('x', 121)))::text, '{"reminders":"[]","check_findings":"[]"}');
  IF r->>'code' IS DISTINCT FROM 'reason_too_long' THEN RAISE EXCEPTION 'FAIL [24 zu lang beim Streichen]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Später.","reason":"weil das Tages세geld fehlt"}]', '{"reminders":"[]","check_findings":"[]"}');
  IF r->>'code' IS DISTINCT FROM 'mixed_script' OR pg_temp.vers() LIKE '%draft%' THEN RAISE EXCEPTION 'FAIL [24 gemischte Schrift]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', jsonb_build_array(jsonb_build_object('topic','Haus','content','Später.','reason',repeat('x', 120)),
         jsonb_build_object('topic','Puffer','content','Keiner.'))::text, '{"reminders":"[]","check_findings":"[]"}');
  IF pg_temp.chg((r->'prompt_ids'->>0)::bigint) IS DISTINCT FROM '• Geändert: Puffer|• Geändert: Haus (' || repeat('x', 120) || ')' THEN
    RAISE EXCEPTION 'FAIL [24 gekuerzt]: % %', r, pg_temp.chg((r->'prompt_ids'->>0)::bigint); END IF;
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  DELETE FROM agent.chat_prompts;
  RAISE NOTICE 'PASS [24 Ablehnung und Ausweg]';

  -- ---------- 25) Wortlaut zu lang fuer eine Karte: nichts gespeichert, die alte Frage bleibt; kuerzer gefasst kommt eine Karte ----------
  r := pg_temp.prop('household_basics', jsonb_build_array(jsonb_build_object('topic','Kreditrate','content',repeat('Mehr. ', 250)))::text, '{"reminders":"[]","check_findings":"[]"}');
  v_id := (pg_temp.nxt()->>'prompt_id')::bigint;
  v_txt := (SELECT interview_state::text FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft');
  r := pg_temp.prop('goals_triggers', jsonb_build_array(jsonb_build_object('topic','Haus','content',repeat('Lang. ', 250),'reason','weil die Rate steigt'),
         jsonb_build_object('section_key','emergency_reserve','topic','Notgroschen','content','Vier Monatsausgaben.'))::text, '{"reminders":"[]","check_findings":"[]"}');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'too_long' AND (r->>'length')::int = 3020 AND (r->>'max')::int BETWEEN 1600 AND 3019) IS NOT TRUE
     OR (SELECT string_agg(id || ':' || status, ',') FROM agent.chat_prompts) IS DISTINCT FROM v_id || ':open'
     OR (SELECT interview_state::text FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft') IS DISTINCT FROM v_txt THEN
    RAISE EXCEPTION 'FAIL [25 zu lang]: % %', r, (SELECT string_agg(kind || ':' || status, ',') FROM agent.chat_prompts); END IF;
  -- der genannte Platz reicht, auch wenn dafuer ein Thema aus dem Entwurf kuerzer werden muss
  r := pg_temp.prop('goals_triggers', jsonb_build_array(jsonb_build_object('topic','Haus','content',repeat('Lang. ', 250),'reason','weil die Rate steigt'),
         jsonb_build_object('section_key','household_basics','topic','Kreditrate','content',rtrim(repeat('x', (r->>'max')::int - 1500 - 20))),
         jsonb_build_object('section_key','emergency_reserve','topic','Notgroschen','content','Vier Monatsausgaben.'))::text, '{"reminders":"[]","check_findings":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF (r->>'cards')::int IS DISTINCT FROM 1 OR pg_temp.chg(v_id) IS DISTINCT FROM '• Geändert: Kreditrate, Notgroschen|• Geändert: Haus (weil die Rate steigt)'
     OR (SELECT count(*) FROM agent.chat_prompts c, jsonb_array_elements(c.card->'lines') l WHERE c.id = v_id AND l->>'kind' = 'expand') <> 3 THEN
    RAISE EXCEPTION 'FAIL [25 Ausweg kuerzer]: % %', r, pg_temp.chg(v_id); END IF;
  PERFORM pg_temp.nxt();
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  DELETE FROM agent.chat_prompts;
  RAISE NOTICE 'PASS [25 zu lang fuer eine Karte]';

  -- ---------- 26) mehrere Aufrufe: alles auf einer Karte; eine Aenderung zurueckgenommen laesst die anderen stehen ----------
  PERFORM pg_temp.prop('household_basics', '[{"topic":"Kreditrate","content":"360 Euro im Monat.","open_points":["Ab wann?"],"handoff_tasks":[{"kind":"other","text":"Rate eintragen"}]}]', '{"reminders":"[]","check_findings":"[]"}');
  v_txt := (SELECT o.id::text FROM agent.advisor_plans ap, core.fn_plan_open_points(ap.interview_state) o WHERE ap.domain = '__pc__' AND ap.status = 'draft' AND o.text = 'Ab wann?');
  PERFORM pg_temp.prop('emergency_reserve', format('[{"topic":"Notgroschen","content":"Vier Monatsausgaben.","reason":"weil die Rate steigt","resolves":[%s]}]', v_txt), '{"reminders":"[]","check_findings":"[]"}');
  PERFORM pg_temp.prop('goals_triggers', '[{"topic":"Auto","content":"Ein Gebrauchter."},{"topic":"Puffer","remove":true}]', '{"reminders":"[]","check_findings":"[]"}');
  r := pg_temp.prop('goals_triggers', '[{"topic":"Wagen","replaces_topic":"Auto","content":"Ein Gebrauchter."},{"topic":"Hauskauf","replaces_topic":"Haus","content":"Ein Jahr später."}]', '{"reminders":"[]","check_findings":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF pg_temp.chg(v_id) IS DISTINCT FROM '• Neu: Hauskauf, Wagen · Geändert: Kreditrate · Entfällt: Haus, Puffer|• Geändert: Notgroschen (weil die Rate steigt)'
     OR (SELECT card::text LIKE '%Ab wann?%' FROM agent.chat_prompts WHERE id = v_id) THEN
    RAISE EXCEPTION 'FAIL [26 alles auf einer Karte]: % %', r, pg_temp.chg(v_id); END IF;
  -- auch von einer gezeigten Karte; der geklaerte Punkt ist wieder offen, die Umbenennung samt neuem Namen weg
  PERFORM pg_temp.nxt();
  UPDATE agent.chat_prompts SET message_id = id WHERE id = v_id;
  r := pg_temp.prop('emergency_reserve', '[{"topic":"notgroschen","restore":true,"content":"egal","reason":"egal"},{"section_key":"goals_triggers","topic":"Hauskauf","restore":"true"},
         {"section_key":"goals_triggers","topic":"Wagen","restore":true},{"section_key":"goals_triggers","topic":"Puffer","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF (r->>'cards')::int IS DISTINCT FROM 1 OR pg_temp.keys(v_id) IS DISTINCT FROM
       'core.prompt.change_head,core.prompt.change_ready,core.prompt.change_enter,core.prompt.topic_open_point,core.prompt.change_details,core.prompt.change_question' THEN
    RAISE EXCEPTION 'FAIL [26 zurueckgenommen]: % %', r, (SELECT card FROM agent.chat_prompts WHERE id = v_id); END IF;
  -- die letzte auch: wieder wie im gueltigen Plan, keine Karte, kein Entwurf, keine Vormerkung
  r := pg_temp.prop('household_basics', '[{"topic":"Kreditrate","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF ((r->>'cards')::int = 0 AND r ? 'next' AND pg_temp.vers() NOT LIKE '%draft%' AND NOT EXISTS (SELECT 1 FROM agent.chat_prompts WHERE status IN ('open', 'queued'))
      AND NOT EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE domain = '__pc__' AND status = 'planned')) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [26 alles zurueck]: %', r; END IF;
  -- nichts zurueckzunehmen: die Ablehnung nennt den Grund, auch in einem Aufruf mit anderen; ohne das falsche Thema geht es
  r := pg_temp.prop('household_basics', '[{"topic":"Kreditrate","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF r->>'code' IS DISTINCT FROM 'no_draft' THEN RAISE EXCEPTION 'FAIL [26 kein Entwurf]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Ein Jahr später."},{"topic":"Wagen","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF (r->>'code' = 'no_draft' AND r->>'reason' LIKE '%without the ones with restore%') IS NOT TRUE OR pg_temp.vers() LIKE '%draft%' THEN RAISE EXCEPTION 'FAIL [26 kein Entwurf, gemischt]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Ein Jahr später."}]', '{"reminders":"[]","check_findings":"[]"}');
  IF (r->>'cards')::int IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'FAIL [26 Ausweg]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Auto","content":"Ein Gebrauchter."},{"topic":"Wagen","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'unknown_topic' AND (r->>'topic_index')::int = 2 AND r->'topics' = '["Haus"]'::jsonb) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [26 unbekannt]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Auto","content":"Ein Gebrauchter."},{"topic":"Haus","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF (SELECT card::text LIKE '%Ein Gebrauchter.%' AND card::text NOT LIKE '%Ein Jahr später.%' FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [26 in einem Aufruf]: % %', r, pg_temp.chg((r->'prompt_ids'->>0)::bigint); END IF;
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  -- haengt zusammen: abgelehnt, die Karte bleibt; der genannte Ausweg (mit zuruecknehmen, was bleiben soll neu) geht in einem Aufruf, die Erinnerung bleibt
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","replaces_topic":"Haus","content":"Später."},{"topic":"Haus","content":"Ferienhaus."}]',
         jsonb_build_object('check_findings', '[]', 'reminders', format('[{"label":"Zinsen prüfen","remind_on":"%s"}]', v_day)));
  v_id := (r->'prompt_ids'->>0)::bigint;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF (r->>'code' = 'restore_needs_more' AND r->'topics' = '[{"topic":"Haus","section_key":"goals_triggers"}]'::jsonb AND (SELECT status IN ('open', 'queued') FROM agent.chat_prompts WHERE id = v_id)) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [26 haengt zusammen]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","restore":true},{"topic":"Haus","restore":true},{"topic":"Hütte","content":"Ferienhaus."}]', '{"reminders":"[]","check_findings":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF ((SELECT card::text LIKE '%Ferienhaus.%' AND card::text LIKE '%Hütte%' AND card::text NOT LIKE '%Später.%' AND card::text LIKE '%Zinsen prüfen%' FROM agent.chat_prompts WHERE id = v_id)) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [26 Ausweg neu gesendet]: % % %', r, pg_temp.chg(v_id), (SELECT card FROM agent.chat_prompts WHERE id = v_id); END IF;
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  -- was neu zu senden ist, zaehlt der Grund vollstaendig auf: ein umbenanntes Thema behaelt so Hintergrund und Vorgaenger
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","replaces_topic":"Haus","content":"Später."},{"topic":"Haus","replaces_topic":"Puffer","content":"Gepuffert.","why":"Weil sicher."}]', '{"reminders":"[]","check_findings":"[]"}');
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF (SELECT bool_and(r->>'reason' LIKE '%' || w || '%') FROM unnest(ARRAY['content', 'why', 'reason', 'replaces_topic', 'section_data', 'open_points', 'resolves', 'handoff_tasks']) w) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [26 Aufzaehlung]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","restore":true},{"topic":"Haus","restore":true},{"topic":"Reserve","replaces_topic":"Puffer","content":"Gepuffert.","why":"Weil sicher."}]', '{"reminders":"[]","check_findings":"[]"}');
  IF (SELECT jsonb_path_query_array(interview_state, '$.goals_triggers.topics[*].topic') @> '["Haus","Reserve"]' AND NOT jsonb_path_query_array(interview_state, '$.goals_triggers.topics[*].topic') ? 'Puffer'
             AND interview_state::text LIKE '%Weil sicher.%' FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft') IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [26 umbenannt neu gesendet]: % %', r, (SELECT interview_state FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft'); END IF;
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  -- Entwurf ohne Protokoll: der genannte Ausweg fuehrt ganz zum gueltigen Stand zurueck, samt Hintergrund und neuem offenen Punkt
  UPDATE agent.advisor_plans SET interview_state = jsonb_set(interview_state, '{goals_triggers,topics,0,why}', '"Weil ihr es wollt."') WHERE domain = '__pc__' AND status = 'active';
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Ein Jahr später.","open_points":["Wo?"]}]', '{"reminders":"[]","check_findings":"[]"}');
  UPDATE agent.advisor_plans SET draft_steps = NULL WHERE domain = '__pc__' AND status = 'draft';
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF r->>'code' IS DISTINCT FROM 'restore_not_here' OR r->>'reason' NOT LIKE '%why%resolves%' THEN RAISE EXCEPTION 'FAIL [26 ohne Protokoll]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', (SELECT jsonb_build_array(jsonb_build_object('topic', t->'topic', 'content', t->'content', 'why', t->'why', 'handoff_tasks', '[]'::jsonb,
           'resolves', (SELECT jsonb_agg(o.id) FROM agent.advisor_plans d, core.fn_plan_open_points(d.interview_state) o WHERE d.domain = '__pc__' AND d.status = 'draft' AND o.text = 'Wo?')))::text
         FROM agent.advisor_plans a, jsonb_array_elements(a.interview_state->'goals_triggers'->'topics') t WHERE a.domain = '__pc__' AND a.status = 'active' AND t->>'topic' = 'Haus'), '{"reminders":"[]","check_findings":"[]"}');
  IF (r->>'cards')::int IS DISTINCT FROM 0 OR pg_temp.vers() LIKE '%draft%' THEN RAISE EXCEPTION 'FAIL [26 ohne Protokoll, Ausweg]: %', r; END IF;
  -- ebenso ein umbenanntes: unter dem alten Namen, an Stelle des neuen
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","replaces_topic":"Haus","content":"Später."}]', '{"reminders":"[]","check_findings":"[]"}');
  UPDATE agent.advisor_plans SET draft_steps = NULL WHERE domain = '__pc__' AND status = 'draft';
  r := pg_temp.prop('goals_triggers', '[{"topic":"Hauskauf","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF r->>'reason' NOT LIKE '%replaces_topic%' THEN RAISE EXCEPTION 'FAIL [26 ohne Protokoll, umbenannt]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', (SELECT jsonb_build_array(jsonb_build_object('topic', t->'topic', 'replaces_topic', 'Hauskauf', 'content', t->'content', 'why', t->'why', 'handoff_tasks', '[]'::jsonb))::text
         FROM agent.advisor_plans a, jsonb_array_elements(a.interview_state->'goals_triggers'->'topics') t WHERE a.domain = '__pc__' AND a.status = 'active' AND t->>'topic' = 'Haus'), '{"reminders":"[]","check_findings":"[]"}');
  IF (r->>'cards')::int IS DISTINCT FROM 0 OR pg_temp.vers() LIKE '%draft%' THEN RAISE EXCEPTION 'FAIL [26 umbenannt, Ausweg]: %', r; END IF;
  UPDATE agent.advisor_plans SET interview_state = interview_state #- '{goals_triggers,topics,0,why}' WHERE domain = '__pc__' AND status = 'active';
  DELETE FROM agent.chat_prompts;
  -- eine mit dem Thema vereinbarte Erinnerung geht mit retire weg, sonst fragte eine Karte nur nach ihr
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Ein Jahr später."}]', jsonb_build_object('check_findings', '[]', 'reminders', format('[{"label":"Zinsen prüfen","remind_on":"%s"}]', v_day)));
  IF (SELECT card::text LIKE '%Zinsen prüfen%' FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [26 Erinnerung]: %', r; END IF;
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","restore":true}]', '{"reminders":"[]","check_findings":"[]","retire":"[{\"label\":\"Zinsen prüfen\"}]"}');
  IF (r->>'cards')::int IS DISTINCT FROM 0 OR pg_temp.vers() LIKE '%draft%' THEN RAISE EXCEPTION 'FAIL [26 samt Erinnerung zurueck]: %', r; END IF;
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  DELETE FROM agent.chat_prompts;
  RAISE NOTICE 'PASS [26 mehrere Aufrufe, zuruecknehmen]';

  -- ---------- 27) wo Themen-Karten fragen (dem Plan fehlen Teile): ein Teil je Aufruf, kein restore, der Grund steht auf der Karte ----------
  v_txt := (SELECT interview_state::text FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'active');
  UPDATE agent.advisor_plans SET interview_state = interview_state - 'emergency_reserve' - 'household_basics' WHERE domain = '__pc__' AND status = 'active';
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","content":"Vier Monatsausgaben."},{"section_key":"goals_triggers","topic":"Haus","content":"Später."}]', '{"reminders":"[]","check_findings":"[]"}');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'one_part') IS NOT TRUE OR EXISTS (SELECT 1 FROM agent.chat_prompts) THEN RAISE EXCEPTION 'FAIL [27 zwei Teile]: %', r; END IF;
  -- der Teil am Thema zaehlt, nicht der des Aufrufs
  r := pg_temp.prop('goals_triggers', '[{"section_key":"emergency_reserve","topic":"Notgroschen","content":"Vier Monatsausgaben.","reason":"weil das Haus mehr kostet."}]', '{"reminders":"[]","check_findings":"[]"}');
  v_id := (r->'prompt_ids'->>0)::bigint;
  IF (SELECT payload->>'section_key' = 'emergency_reserve' AND kind = 'topic' AND card->'lines'->0->'params'->>'section' = 'core.plan_section.emergency_reserve'
             AND card::text LIKE '%"Notgroschen (weil das Haus mehr kostet)"%' FROM agent.chat_prompts WHERE id = v_id) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [27 Teil und Grund]: % %', r, (SELECT card FROM agent.chat_prompts WHERE id = v_id); END IF;
  PERFORM pg_temp.nxt();
  PERFORM pg_temp.tap(v_id, 'accept');
  IF (SELECT interview_state->'emergency_reserve'->'topics'->0->>'content' FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft') IS DISTINCT FROM 'Vier Monatsausgaben.' THEN
    RAISE EXCEPTION 'FAIL [27 im richtigen Teil gespeichert]'; END IF;
  PERFORM pg_temp.prop('emergency_reserve', '[{"topic":"Ort","content":"Auf dem Tagesgeld."}]', '{"reminders":"[]","check_findings":"[]"}');
  PERFORM pg_temp.tap((pg_temp.nxt()->>'prompt_id')::bigint, 'accept');
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Ort","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF r->>'code' IS DISTINCT FROM 'restore_not_here' THEN RAISE EXCEPTION 'FAIL [27 restore]: %', r; END IF;
  PERFORM pg_temp.prop('emergency_reserve', '[{"topic":"Ort","remove":true}]', '{"reminders":"[]","check_findings":"[]"}');
  PERFORM pg_temp.tap((pg_temp.nxt()->>'prompt_id')::bigint, 'accept');
  IF (SELECT jsonb_path_query_array(interview_state, '$.emergency_reserve.topics[*].topic') FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft') IS DISTINCT FROM '["Notgroschen"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [27 Ausweg remove]'; END IF;
  -- damit ist nichts mehr anders als im gueltigen Plan: hier geht es auch ohne Karte
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Notgroschen","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF (r->>'cards')::int IS DISTINCT FROM 0 OR pg_temp.vers() LIKE '%draft%' THEN RAISE EXCEPTION 'FAIL [27 letztes zurueck]: %', r; END IF;
  -- der letzte fehlende Teil: was auf eigenen Karten schon bestaetigt ist, muss fuer die eine Karte nicht gekuerzt werden
  PERFORM pg_temp.prop('emergency_reserve', jsonb_build_array(jsonb_build_object('topic','Notgroschen','content',repeat('Eins. ', 140)),
         jsonb_build_object('topic','Ort','content',repeat('Zwei. ', 140)))::text, '{"reminders":"[]","check_findings":"[]"}');
  PERFORM pg_temp.tap((pg_temp.nxt()->>'prompt_id')::bigint, 'accept');
  PERFORM pg_temp.tap((pg_temp.nxt()->>'prompt_id')::bigint, 'accept');
  -- dazu ein Thema eines anderen Teils: kuerzen statt aufteilen, sonst fiele es nach dem Ja zur ersten Karte weg; kurz gefasst gilt beides
  r := pg_temp.prop('household_basics', jsonb_build_array(jsonb_build_object('topic','Kreditrate','content',repeat('Drei. ', 250)),
         jsonb_build_object('section_key','goals_triggers','topic','Haus','content','Ein Jahr später.'))::text, '{"reminders":"[]","check_findings":"[]"}');
  IF r->>'code' IS DISTINCT FROM 'too_long' THEN RAISE EXCEPTION 'FAIL [27 letzter Teil und ein anderer]: %', r; END IF;
  BEGIN
    r := pg_temp.prop('household_basics', '[{"topic":"Kreditrate","content":"350 Euro."},{"section_key":"goals_triggers","topic":"Haus","content":"Ein Jahr später."}]', '{"reminders":"[]","check_findings":"[]"}');
    PERFORM pg_temp.nxt();
    PERFORM pg_temp.tap((r->'prompt_ids'->>0)::bigint, 'apply');
    IF (SELECT interview_state::text LIKE '%350 Euro.%' AND interview_state::text LIKE '%Ein Jahr später.%' FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'active') IS NOT TRUE THEN
      RAISE EXCEPTION 'FAIL [27 beides gilt]: %', r; END IF;
    RAISE EXCEPTION USING ERRCODE = 'LA009';
  EXCEPTION WHEN SQLSTATE 'LA009' THEN NULL;
  END;
  r := pg_temp.prop('household_basics', jsonb_build_array(jsonb_build_object('topic','Kreditrate','content',repeat('Drei. ', 140)),
         jsonb_build_object('topic','Haushalt','content',repeat('Vier. ', 140)))::text, '{"reminders":"[]","check_findings":"[]"}');
  IF (r->>'cards')::int IS DISTINCT FROM 2 OR (SELECT bool_and(kind = 'topic') FROM agent.chat_prompts WHERE r->'prompt_ids' @> to_jsonb(id)) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [27 letzter fehlender Teil]: %', r; END IF;
  PERFORM pg_temp.tap((pg_temp.nxt()->>'prompt_id')::bigint, 'accept');
  PERFORM pg_temp.tap((pg_temp.nxt()->>'prompt_id')::bigint, 'accept');
  r := pg_temp.ask();
  IF (r->>'handled')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [27 Schlussfrage]: %', r; END IF;
  -- nur zuruecknehmen geht auch, wenn der Rest zu lang fuer die eine Karte ist: sein Wortlaut ist schon bestaetigt
  r := pg_temp.prop('household_basics', '[{"topic":"Haushalt","restore":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF ((r->>'ok')::boolean AND (SELECT kind = 'plan_change' FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>0)::bigint)
      AND (SELECT interview_state::text NOT LIKE '%Vier. %' AND interview_state::text LIKE '%Drei. %' FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft')) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [27 nur zurueck]: %', r; END IF;
  PERFORM pg_temp.nxt();
  PERFORM agent.fn_advisor_discard_draft('{"domain":"__pc__","chat_id":"111"}');
  DELETE FROM agent.chat_prompts;
  UPDATE agent.advisor_plans SET interview_state = v_txt::jsonb WHERE domain = '__pc__' AND status = 'active';
  RAISE NOTICE 'PASS [27 Themen-Karten]';

  -- ---------- 28) Abschnitt mit Alt-Text und umbenanntes Thema: der Grund steht auch dort ----------
  UPDATE agent.advisor_plans SET interview_state = jsonb_set(interview_state, '{emergency_reserve}', '{"content":"Alter Text zur Reserve."}')
   WHERE domain = '__pc__' AND status = 'active';
  -- ein neues Thema neben dem Alt-Text und wieder zurueck: kein Unterschied, keine Karte
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Tagesgeld","content":"Vier Monatsausgaben auf dem Tagesgeld."}]', '{"reminders":"[]","check_findings":"[]"}');
  r := pg_temp.prop('emergency_reserve', '[{"topic":"Tagesgeld","remove":true}]', '{"reminders":"[]","check_findings":"[]"}');
  IF (r->>'cards')::int IS DISTINCT FROM 0 OR pg_temp.vers() LIKE '%draft%' THEN
    RAISE EXCEPTION 'FAIL [28 neben dem Alt-Text zurueckgenommen]: % %', r, (SELECT jsonb_agg(card) FROM agent.chat_prompts WHERE status IN ('open', 'queued')); END IF;
  r := pg_temp.prop('household_basics', '[{"topic":"Kreditrate","content":"370 Euro im Monat."},
         {"section_key":"emergency_reserve","topic":"Tagesgeld","content":"Vier Monatsausgaben auf dem Tagesgeld.","reason":"weil die Rate steigt"},
         {"section_key":"goals_triggers","topic":"Hauskauf","replaces_topic":"Haus","content":"Ein Jahr später.","reason":"weil weniger übrig bleibt"}]', '{"reminders":"[]","check_findings":"[]"}');
  IF pg_temp.chg((r->'prompt_ids'->>0)::bigint) IS DISTINCT FROM '• Geändert: Kreditrate|• Geändert: core.plan_section.emergency_reserve (weil die Rate steigt)'
       || '|• Neu: Hauskauf (weil weniger übrig bleibt)|• Entfällt: Haus (weil weniger übrig bleibt)' THEN
    RAISE EXCEPTION 'FAIL [28 Alt-Text, umbenannt]: % %', r, pg_temp.chg((r->'prompt_ids'->>0)::bigint); END IF;
  RAISE NOTICE 'PASS [28 Alt-Text, umbenannt]';

  -- ---------- 29) ganzer Durchgang: ein Teil je Aufruf, sonst stuende ein Thema still im falschen Teil ----------
  r := pg_temp.prop('household_basics', '[{"topic":"Kreditrate","content":"380 Euro."},{"section_key":"goals_triggers","topic":"Haus","content":"Später."}]', '{"full_review":true}');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'one_part') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [29 zwei Teile]: %', r; END IF;
  r := pg_temp.prop('household_basics', '[{"section_key":"household_basics","topic":"Kreditrate","content":"380 Euro."}]', '{"full_review":true}');
  IF (r->>'cards')::int IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'FAIL [29 ein Teil]: %', r; END IF;
  PERFORM pg_temp.tap((pg_temp.nxt()->>'prompt_id')::bigint, 'accept');
  r := pg_temp.prop('goals_triggers', '[{"topic":"Haus","content":"Später."}]', '{"full_review":true}');
  PERFORM pg_temp.tap((pg_temp.nxt()->>'prompt_id')::bigint, 'accept');
  IF (SELECT (interview_state->'household_basics')::text LIKE '%380 Euro.%' AND (interview_state->'goals_triggers')::text LIKE '%Später.%' AND (interview_state->'household_basics')::text NOT LIKE '%Später.%'
        FROM agent.advisor_plans WHERE domain = '__pc__' AND status = 'draft') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [29 naechster Teil nach dem Tipp]: %', r; END IF;
  RAISE NOTICE 'PASS [29 ganzer Durchgang]';
END $$;

ROLLBACK;
