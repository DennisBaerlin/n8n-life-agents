-- tests/db/core/test_fn_advisor_record_check_findings.sql
-- Schlusspruefung als DB-gefuehrter Stapel:
--   * agent.fn_advisor_record_check_findings: kein Entwurf -> no_draft; Zitat nicht woertlich im genannten Thema ->
--     quote_not_found; Vorschlag im Probelauf abgelehnt -> proposal_rejected; nichts angelegt;
--   * DB ergaenzt offene Punkte (open_point) und fehlende Teile (missing_part); Reihenfolge contradiction -> missing ->
--     missing_part -> open_point hinter einer Uebersichts-Zeile; hoechstens advisor.check_max_passes Durchgaenge;
--   * agent.fn_prompt_answer_finding: Uebersicht go -> next; accept speichert den Vorschlag (changed), keep laesst bewusst
--     so; nach dem letzten Punkt zweiter Durchgang nur bei Aenderung, danach Auftrag "veroeffentlichen";
--   * agent.fn_advisor_publish_plan liest Funde (je Text der juengste Ausgang) und Durchgaenge aus den Zeilen, der Modell-
--     Eingang zaehlt dann nicht; offene Zeile -> final_check_open.
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  r      jsonb;
  v_ov   bigint;
  v_f1   bigint;
  v_n    int;
  v_plan int;
  v_st   jsonb;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  DELETE FROM core.advisors WHERE domain = '__ck__';
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, stages) VALUES
    ('__ck__', '__ck___planning', 'finance.fn_advisor_review', 'agent.ck_advisor', 'core',
     '[{"key":"all","sections":["debts_loans","emergency_reserve","goals_triggers"]}]');
  INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable)
  VALUES ('q', 'core.fn_answer_chat_prompt', 'core', true)
  ON CONFLICT (prefix) DO UPDATE SET handler_fn = EXCLUDED.handler_fn, member_permeable = true;
  DELETE FROM agent.advisor_plans WHERE domain = '__ck__';
  DELETE FROM agent.chat_prompts;

  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__ck__','chat_id','111','findings','[]'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'no_draft' THEN RAISE EXCEPTION 'FAIL [0 no_draft]: %', r; END IF;

  r := agent.fn_advisor_save_section(jsonb_build_object('domain','__ck__','chat_id','111','section_key','debts_loans',
         'topic','Autokredit','section_content','Der Autokredit wird am Ende aus dem Tagesgeld bezahlt.'));
  v_plan := (r->>'plan_id')::int;
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','__ck__','chat_id','111','section_key','emergency_reserve',
         'topic','Notgroschen','section_content','Das Tagesgeld ist nur für Notfälle.','open_points','["Konto wählen"]'));

  -- ---------- 1) Ablehnungen ----------
  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__ck__','chat_id','111','findings', jsonb_build_array(
         jsonb_build_object('category','contradiction','ref_a', jsonb_build_object('section_key','debts_loans','topic','Autokredit'),
           'quote_a','aus dem Girokonto bezahlt','ref_b', jsonb_build_object('section_key','emergency_reserve','topic','Notgroschen'),
           'quote_b','nur für Notfälle','question','Woher kommt das Geld?'))));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'quote_not_found' OR (r->>'index')::int <> 1 THEN
    RAISE EXCEPTION 'FAIL [1 quote_not_found]: %', r; END IF;
  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__ck__','chat_id','111','findings', jsonb_build_array(
         jsonb_build_object('category','contradiction','ref_a', jsonb_build_object('section_key','debts_loans','topic','Autokredit'),
           'quote_a','aus dem Tagesgeld bezahlt','ref_b', jsonb_build_object('section_key','emergency_reserve','topic','Notgroschen'),
           'quote_b','nur für Notfälle','proposal', jsonb_build_object('section_key','debts_loans','topic','Autokredit',
               'content','Der Autokredit wird aus einem eigenen Sparziel be비zahlt.')))));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'proposal_rejected' THEN RAISE EXCEPTION 'FAIL [1 proposal_rejected]: %', r; END IF;
  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__ck__','chat_id','111','findings', jsonb_build_array(
         jsonb_build_object('category','contradiction','ref_a', jsonb_build_object('section_key','debts_loans','topic','Autokredit'),
           'quote_a','aus dem Tagesgeld bezahlt'))));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'invalid_finding' THEN RAISE EXCEPTION 'FAIL [1 ohne Vorschlag/Frage]: %', r; END IF;
  IF EXISTS (SELECT 1 FROM agent.chat_prompts) THEN RAISE EXCEPTION 'FAIL [1 Ablehnung schrieb]'; END IF;
  RAISE NOTICE 'PASS [1 Ablehnungen]';

  -- ---------- 2) Stapel mit DB-eigenen Punkten ----------
  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__ck__','chat_id','111','findings', jsonb_build_array(
         jsonb_build_object('category','missing','ref_a', jsonb_build_object('section_key','emergency_reserve','topic','Notgroschen'),
           'quote_a','Das Tagesgeld','question','Bis wann soll der Notgroschen voll sein?'),
         jsonb_build_object('category','contradiction','ref_a', jsonb_build_object('section_key','debts_loans','topic','Autokredit'),
           'quote_a','aus dem Tagesgeld bezahlt','ref_b', jsonb_build_object('section_key','emergency_reserve','topic','Notgroschen'),
           'quote_b','nur für Notfälle','proposal', jsonb_build_object('section_key','debts_loans','topic','Autokredit',
               'content','Der Autokredit wird aus einem eigenen Sparziel bezahlt.')))));
  IF (r->>'ok')::boolean IS NOT TRUE OR (r->>'pass')::int <> 1 OR (r->>'last_pass')::boolean
     OR (r->'counts'->>'contradiction')::int <> 1 OR (r->'counts'->>'missing')::int <> 1
     OR (r->'counts'->>'open_point')::int <> 1 OR (r->'counts'->>'missing_part')::int <> 1 THEN
    RAISE EXCEPTION 'FAIL [2 ok]: %', r; END IF;
  IF (SELECT string_agg(COALESCE(payload->>'category', payload->>'role'), ',' ORDER BY ord) FROM agent.chat_prompts WHERE status = 'queued')
     <> 'overview,contradiction,missing,missing_part,open_point' THEN
    RAISE EXCEPTION 'FAIL [2 Reihenfolge]: %', (SELECT string_agg(COALESCE(payload->>'category', payload->>'role'), ',' ORDER BY ord) FROM agent.chat_prompts); END IF;
  IF (SELECT count(*) FROM agent.chat_prompts WHERE plan_id = v_plan AND kind = 'finding' AND agent = 'agent.ck_advisor') <> 5 THEN
    RAISE EXCEPTION 'FAIL [2 plan_id/agent]'; END IF;
  SELECT id INTO v_ov FROM agent.chat_prompts WHERE payload->>'role' = 'overview';
  SELECT id INTO v_f1 FROM agent.chat_prompts WHERE payload->>'category' = 'contradiction';
  IF (SELECT options FROM agent.chat_prompts WHERE id = v_f1) @> '[{"key":"accept"}]' IS NOT TRUE
     OR (SELECT options FROM agent.chat_prompts WHERE payload->>'category' = 'missing') @> '[{"key":"accept"}]' THEN
    RAISE EXCEPTION 'FAIL [2 Knoepfe je Art]'; END IF;
  RAISE NOTICE 'PASS [2 Stapel]';

  -- ---------- 3) Publish vor Abschluss -> final_check_open ----------
  r := agent.fn_advisor_publish_plan(jsonb_build_object('domain','__ck__','chat_id','111','plan_md','# Plan'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'final_check_open' THEN RAISE EXCEPTION 'FAIL [3 final_check_open]: %', r; END IF;
  RAISE NOTICE 'PASS [3 Publish wartet]';

  -- ---------- 4) Tippen: Uebersicht, accept, keep ----------
  PERFORM core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',false));
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:go', v_ov), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'next' THEN RAISE EXCEPTION 'FAIL [4 Uebersicht]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',false));
  IF (r->>'prompt_id')::bigint <> v_f1 THEN RAISE EXCEPTION 'FAIL [4 erster Punkt]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:accept', v_f1), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'next' THEN RAISE EXCEPTION 'FAIL [4 accept]: %', r; END IF;
  SELECT interview_state INTO v_st FROM agent.advisor_plans WHERE id = v_plan;
  IF v_st->'debts_loans'->'topics'->0->>'content' <> 'Der Autokredit wird aus einem eigenen Sparziel bezahlt.' THEN
    RAISE EXCEPTION 'FAIL [4 Vorschlag gespeichert]: %', v_st; END IF;
  IF (SELECT payload->>'outcome' || '/' || (payload->>'changed') FROM agent.chat_prompts WHERE id = v_f1) <> 'resolved/true' THEN
    RAISE EXCEPTION 'FAIL [4 outcome]'; END IF;
  -- die uebrigen drei Punkte so lassen; nach dem letzten -> zweiter Durchgang (ein Punkt hat Themen geaendert)
  FOR v_n IN 1..3 LOOP
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',false));
    -- vor dem letzten Tipp ging es kurz um etwas anderes: der Punkt steht oben, sein Tipp fuehrt trotzdem weiter
    IF v_n = 3 THEN PERFORM core.fn_chat_prompt_pause((r->>'prompt_id')::bigint); END IF;
    r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:keep', r->>'prompt_id'), 'chat_id','111','chat_type','private'));
  END LOOP;
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'continue' OR r->'continue'->>'as' <> 'task'
     OR r->'continue'->>'agent' <> 'agent.ck_advisor' OR position('second' IN r->'continue'->>'text') = 0 THEN
    RAISE EXCEPTION 'FAIL [4 zweiter Durchgang]: %', r; END IF;
  IF (SELECT payload->>'outcome' FROM agent.chat_prompts WHERE payload->>'category' = 'open_point') <> 'deferred'
     OR (SELECT payload->>'outcome' FROM agent.chat_prompts WHERE payload->>'category' = 'missing') <> 'accepted' THEN
    RAISE EXCEPTION 'FAIL [4 keep-outcomes]'; END IF;
  RAISE NOTICE 'PASS [4 Tippen]';

  -- ---------- 5) letzter Durchgang, Grenze, Publish liest die Zeilen ----------
  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__ck__','chat_id','111','findings','[]'));
  IF (r->>'ok')::boolean IS NOT TRUE OR (r->>'pass')::int <> 2 OR (r->>'last_pass')::boolean IS NOT TRUE
     OR (r->'counts'->>'open_point')::int <> 1 THEN
    RAISE EXCEPTION 'FAIL [5 zweiter Durchgang]: %', r; END IF;
  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__ck__','chat_id','111','findings','[]'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'check_passes_exhausted' THEN RAISE EXCEPTION 'FAIL [5 Grenze]: %', r; END IF;
  PERFORM core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',false));
  SELECT id INTO v_ov FROM agent.chat_prompts WHERE payload->>'role' = 'overview' AND (payload->>'pass')::int = 2;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:go', v_ov), 'chat_id','111','chat_type','private'));
  FOR v_n IN 1..2 LOOP
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',false));
    EXIT WHEN (r->>'send')::boolean IS NOT TRUE;
    r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:keep', r->>'prompt_id'), 'chat_id','111','chat_type','private'));
  END LOOP;
  IF r->>'then' <> 'continue' OR position('publish' IN r->'continue'->>'text') = 0 THEN
    RAISE EXCEPTION 'FAIL [5 Auftrag veroeffentlichen]: %', r; END IF;
  r := agent.fn_advisor_publish_plan(jsonb_build_object('domain','__ck__','chat_id','111','plan_md','# Plan',
         'check_findings','[]','check_passes',1));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [5 publish]: %', r; END IF;
  SELECT check_passes, jsonb_array_length(check_findings) INTO v_n, v_ov FROM agent.advisor_plans WHERE id = v_plan;
  IF v_n <> 2 OR v_ov <> 4 THEN RAISE EXCEPTION 'FAIL [5 aus den Zeilen: passes %, findings %]', v_n, v_ov; END IF;
  RAISE NOTICE 'PASS [5 letzter Durchgang + Publish]';
END $$;

CREATE OR REPLACE FUNCTION pg_temp.sv(p_sec text, p_topic text, p_text text, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_save_section(jsonb_strip_nulls(jsonb_build_object('domain','__fc__','chat_id','111','section_key',p_sec,'topic',p_topic,'section_content',p_text)) || p_more) $f$;
CREATE OR REPLACE FUNCTION pg_temp.pub() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_publish_plan('{"domain":"__fc__","chat_id":"111","check_findings":"[]","check_passes":1,"reminders":"[]"}') $f$;
CREATE OR REPLACE FUNCTION pg_temp.st(p_status text DEFAULT 'draft') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT interview_state FROM agent.advisor_plans WHERE domain='__fc__' AND status=p_status $f$;

-- Ein aelterer, noch nicht aufgefuellter Entwurf wird vor dem Lesen aufgefuellt: keine falschen "fehlenden Teile", Zitate aus uebernommenen Themen gelten.
DO $$
DECLARE r jsonb; v_plan int;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step, stages)
  VALUES ('__fc__','__fc___planning','finance.fn_advisor_review','agent.finance_advisor','finance',true,'[{"key":"x","sections":["household_basics","goals_triggers"]}]');
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version, interview_state, created_at) VALUES
    ('__fc__','p','active',1,'{"household_basics":{"topics":[{"topic":"H","content":"Haushalt bleibt."}]},"goals_triggers":{"topics":[{"topic":"Z","content":"alt"}]}}', now() - interval '9 days'),
    ('__fc__','p','draft',2,'{"goals_triggers":{"topics":[{"topic":"Z","content":"neu"}]}}', now() - interval '1 day');
  INSERT INTO agent.handoff_tasks (domain,package,person_id,section_key,topic,kind,text) VALUES ('__fc__','finance','erika','goals_triggers','Z','other','t');
  -- die Schlusspruefung mit Punkten gibt es zu einem gueltigen Plan nur beim ausdruecklich gewuenschten ganzen Durchgang
  UPDATE agent.advisor_plans SET full_review = true WHERE domain = '__fc__' AND status = 'draft';
  r := agent.fn_advisor_record_check_findings('{"domain":"__fc__","chat_id":"111","findings":[{"category":"missing","ref_a":{"section_key":"household_basics","topic":"H"},"quote_a":"Haushalt bleibt.","question":"Stimmt das?"}]}');
  IF ((r->>'ok')::boolean IS NOT TRUE OR (r->'counts'->>'missing_part')::int <> 0) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [aufgefuellt]: %', r; END IF;
  IF (NOT EXISTS (SELECT 1 FROM agent.chat_prompts WHERE payload->>'role' = 'overview' AND card::text LIKE '%check_step_enter", "kind": "row", "params": {"n": 1}%')) IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [danach einzutragen]: %', (SELECT card FROM agent.chat_prompts WHERE payload->>'role' = 'overview' ORDER BY id DESC LIMIT 1); END IF;
  RAISE NOTICE 'PASS [Schlusspruefung fuellt auf]';

  -- ein Vorschlag, der ein Thema streicht, sagt das auf der Karte; ein gewoehnlicher nicht
  PERFORM pg_temp.sv('goals_triggers','Y','bleibt');
  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__fc__','chat_id','111','findings', jsonb_build_array(
         jsonb_build_object('category','missing','ref_a','{"section_key":"goals_triggers","topic":"Z"}'::jsonb,'quote_a','neu',
           'proposal','{"section_key":"goals_triggers","topic":"Z","content":"Doppelt mit Y.","remove":"true"}'::jsonb),
         jsonb_build_object('category','missing','ref_a','{"section_key":"goals_triggers","topic":"Y"}'::jsonb,'quote_a','bleibt',
           'proposal','{"section_key":"goals_triggers","topic":"Y","content":"Bleibt so."}'::jsonb))));
  IF ((r->>'ok')::boolean IS NOT TRUE) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [Streichen]: %', r; END IF;
  IF ((SELECT jsonb_path_query_array(card, '$.lines[*] ? (@.key == "core.prompt.topic_remove" || @.text == "Doppelt mit Y.")') FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>1)::bigint)
        IS DISTINCT FROM '[{"kind":"label","key":"core.prompt.topic_remove","params":{"topic":"Z"}},{"kind":"text","text":"Doppelt mit Y."}]'
      OR (SELECT card::text FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>2)::bigint) LIKE '%topic_remove%') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [Streichen Karte]: %', (SELECT card FROM agent.chat_prompts WHERE id = (r->'prompt_ids'->>1)::bigint); END IF;
  RAISE NOTICE 'PASS [Vorschlag streicht]';
END $$;

-- Nach der Schlusspruefung geaendert: fn_advisor_changed_after_check nennt es, vor dem letzten Durchgang verlangt das Veroeffentlichen
-- einen weiteren, danach nennt es die Karte. Der uebernommene Vorschlag eines Pruefpunkts ist keine spaete Aenderung.
CREATE OR REPLACE FUNCTION pg_temp.chk(p_findings jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__fc__','chat_id','111','findings',p_findings)) $f$;
-- tippt die Uebersicht und alle Punkte des letzten Durchgangs durch (p_key), Rueckgabe = letzte Antwort; legt ihn danach 5 Minuten zurueck
CREATE OR REPLACE FUNCTION pg_temp.tap(p_key text) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE r jsonb; n jsonb; i int;
BEGIN
  FOR i IN 1..9 LOOP
    n := core.fn_next_chat_prompt('{"chat_id":"111","replied":false}');
    EXIT WHEN (n->>'send')::boolean IS NOT TRUE;
    r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:%s', n->>'prompt_id',
           CASE WHEN (SELECT payload->>'role' FROM agent.chat_prompts WHERE id = (n->>'prompt_id')::bigint) = 'overview' THEN 'go' ELSE p_key END),
           'chat_id','111','chat_type','private'));
  END LOOP;
  RETURN r;
END $f$;
-- now() steht in der Transaktion: gespeicherte Zeiten und Pruefpunkte um 5 Minuten zuruecklegen, damit die naechste Aenderung spaeter ist
CREATE OR REPLACE FUNCTION pg_temp.back() RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  UPDATE agent.chat_prompts SET created_at = created_at - interval '5 minutes', decided_at = decided_at - interval '5 minutes' WHERE chat_id = '111';
  UPDATE agent.advisor_plans ap SET interview_state = (
    SELECT jsonb_object_agg(s.key, s.value || jsonb_build_object('saved_at', COALESCE((s.value->>'saved_at')::timestamptz, now()) - interval '5 minutes',
             'topics', (SELECT jsonb_agg(t || jsonb_build_object('saved_at', COALESCE((t->>'saved_at')::timestamptz, now()) - interval '5 minutes') ORDER BY i)
                          FROM jsonb_array_elements(s.value->'topics') WITH ORDINALITY x(t, i))))
      FROM jsonb_each(ap.interview_state) s) WHERE ap.domain = '__fc__' AND ap.status = 'draft';
END $f$;
-- Offener Pruefpunkt, dann schlaegt der Berater ein Thema vor: die Themen-Karte kommt zuerst, der Pruefpunkt wartet dahinter.
DO $$
DECLARE r jsonb; v_find bigint; v_topic bigint;
BEGIN
  DELETE FROM agent.chat_prompts;
  PERFORM pg_temp.sv('goals_triggers','Z','Ziel neu.');
  r := pg_temp.chk('[{"category":"missing","ref_a":{"section_key":"goals_triggers","topic":"Z"},"quote_a":"Ziel neu.","question":"Bis wann?"}]');
  r := core.fn_next_chat_prompt('{"chat_id":"111","replied":false}');
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:go', r->>'prompt_id'), 'chat_id','111','chat_type','private'));
  v_find := (core.fn_next_chat_prompt('{"chat_id":"111","replied":false}')->>'prompt_id')::bigint;
  IF (SELECT status || kind FROM agent.chat_prompts WHERE id = v_find) IS DISTINCT FROM 'openfinding' THEN RAISE EXCEPTION 'SETUP FAIL [Q]'; END IF;
  r := agent.fn_advisor_propose_topics('{"domain":"__fc__","chat_id":"111","section_key":"goals_triggers","topics":[{"topic":"Z","content":"Ziel bis 2031."}]}');
  v_topic := (r->'prompt_ids'->>0)::bigint;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor','run_started_at',now()));
  IF v_topic IS NULL OR (r->>'prompt_id')::bigint IS DISTINCT FROM v_topic OR (r->>'send')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [Q Themen-Karte zuerst]: % (Thema %)', r, v_topic; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:accept', v_topic), 'chat_id','111','chat_type','private'));
  IF r->>'then' IS DISTINCT FROM 'next' OR (core.fn_next_chat_prompt('{"chat_id":"111","replied":false}')->>'prompt_id')::bigint IS DISTINCT FROM v_find THEN
    RAISE EXCEPTION 'FAIL [Q danach der Pruefpunkt]: %', r; END IF;
  RAISE NOTICE 'PASS [Q Themen-Karte vor offenem Pruefpunkt]';
END $$;

DO $$
DECLARE r jsonb; v_plan int; v_id bigint;
BEGIN
  DELETE FROM agent.chat_prompts; DELETE FROM agent.handoff_tasks WHERE domain = '__fc__'; DELETE FROM agent.advisor_plans WHERE domain = '__fc__';
  PERFORM pg_temp.sv('household_basics','H','Haushalt.'); PERFORM pg_temp.sv('goals_triggers','Z','Ziel.'); PERFORM pg_temp.sv('goals_triggers','Y','Weiteres.');
  SELECT id INTO v_plan FROM agent.advisor_plans WHERE domain = '__fc__' AND status = 'draft';

  -- [N1] uebernommener Vorschlag: keine spaete Aenderung, der Auftrag "zweiter Durchgang" kommt wie bisher
  r := pg_temp.chk('[{"category":"missing","ref_a":{"section_key":"goals_triggers","topic":"Z"},"quote_a":"Ziel.","proposal":{"section_key":"goals_triggers","topic":"Z","content":"Ziel mit Datum."}}]');
  PERFORM pg_temp.back();
  r := pg_temp.tap('accept');
  IF agent.fn_advisor_changed_after_check(v_plan) <> '[]' OR r->'continue'->>'text' NOT LIKE '%second and last check pass%' THEN
    RAISE EXCEPTION 'FAIL [N1]: % / %', agent.fn_advisor_changed_after_check(v_plan), r; END IF;

  -- [N2] neuer erster Durchgang ohne Funde, danach ein Thema geaendert: Stand zurueck auf Pruefen, Veroeffentlichen verlangt den Durchgang
  DELETE FROM agent.chat_prompts; PERFORM pg_temp.back();
  PERFORM pg_temp.chk('[]'); PERFORM pg_temp.back(); PERFORM pg_temp.tap('go');
  IF core.fn_advisor_progress('{"domain":"__fc__","chat_id":"111"}')->>'phase' <> 'publish' THEN RAISE EXCEPTION 'FAIL [N2 vorher]: %', core.fn_advisor_progress('{"domain":"__fc__","chat_id":"111"}'); END IF;
  PERFORM pg_temp.sv('goals_triggers','Z','Ziel, doch anders.');
  IF agent.fn_advisor_changed_after_check(v_plan) <> '[{"section_key":"goals_triggers","topic":"Z"}]'
     OR core.fn_advisor_progress('{"domain":"__fc__","chat_id":"111"}')->>'phase' <> 'check' THEN
    RAISE EXCEPTION 'FAIL [N2]: % / %', agent.fn_advisor_changed_after_check(v_plan), core.fn_advisor_progress('{"domain":"__fc__","chat_id":"111"}'); END IF;
  r := pg_temp.pub();
  IF r->>'code' IS DISTINCT FROM 'final_check_open' OR r->>'reason' NOT LIKE '%tool_record_check_findings%' THEN RAISE EXCEPTION 'FAIL [N2 publish]: %', r; END IF;

  -- [N3] Aenderung waehrend der Punkte: nach dem letzten Punkt folgt der zweite Durchgang, auch wenn alles bleibt wie es ist
  DELETE FROM agent.chat_prompts; PERFORM pg_temp.back();
  PERFORM pg_temp.chk('[{"category":"missing","ref_a":{"section_key":"household_basics","topic":"H"},"quote_a":"Haushalt.","question":"Stimmt das?"}]');
  PERFORM pg_temp.back(); PERFORM pg_temp.sv('household_basics','H','Haushalt zu dritt.');
  r := pg_temp.tap('keep');
  IF r->'continue'->>'text' NOT LIKE '%second and last check pass%' THEN RAISE EXCEPTION 'FAIL [N3]: %', r; END IF;

  -- [N4] letzter Durchgang, danach ein Thema gestrichen: kein dritter Durchgang, die Karte nennt es
  PERFORM pg_temp.back(); PERFORM pg_temp.chk('[]'); PERFORM pg_temp.back(); PERFORM pg_temp.tap('go');
  r := pg_temp.sv('goals_triggers','Y','Hat sich erledigt.','{"remove":"true"}');
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'SETUP FAIL [N4 streichen]: %', r; END IF;
  IF agent.fn_advisor_changed_after_check(v_plan) <> '[{"section_key":"goals_triggers","topic":"Y"}]'
     OR core.fn_advisor_progress('{"domain":"__fc__","chat_id":"111"}')->>'phase' <> 'publish' THEN
    RAISE EXCEPTION 'FAIL [N4]: %', agent.fn_advisor_changed_after_check(v_plan); END IF;
  r := pg_temp.pub();
  IF (r->>'ok')::boolean IS NOT TRUE OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(r->'card_lines') l WHERE l->>'label' = 'core.label.changed_after_check' AND l->>'value' <> '') THEN
    RAISE EXCEPTION 'FAIL [N4 Karte]: %', r; END IF;

  -- [N5] danach im selben Abschnitt etwas anderes gespeichert: das gestrichene Thema bleibt genannt; wieder angelegt zaehlt es einmal
  UPDATE agent.advisor_plans SET status = 'superseded' WHERE domain = '__fc__' AND status = 'active'; DELETE FROM agent.chat_prompts;
  PERFORM pg_temp.sv('goals_triggers','Z','Ziel.'); PERFORM pg_temp.sv('goals_triggers','Y','Weiteres.'); PERFORM pg_temp.back();
  SELECT id INTO v_plan FROM agent.advisor_plans WHERE domain = '__fc__' AND status = 'draft';
  PERFORM pg_temp.chk('[]'); PERFORM pg_temp.back(); PERFORM pg_temp.back();
  PERFORM pg_temp.sv('goals_triggers','Y','Hat sich erledigt.','{"remove":"true"}');
  UPDATE agent.advisor_plans SET interview_state = replace(interview_state::text, to_jsonb(now())::text, to_jsonb(now() - interval '1 minute')::text)::jsonb WHERE id = v_plan;
  PERFORM pg_temp.sv('goals_triggers','Z','Ziel, neu gefasst.');
  IF agent.fn_advisor_changed_after_check(v_plan) <> '[{"section_key":"goals_triggers","topic":"Y"},{"section_key":"goals_triggers","topic":"Z"}]' THEN
    RAISE EXCEPTION 'FAIL [N5 gestrichen, dann anderes gespeichert]: %', agent.fn_advisor_changed_after_check(v_plan); END IF;
  PERFORM pg_temp.sv('goals_triggers','Y','Doch wieder.');
  IF agent.fn_advisor_changed_after_check(v_plan) <> '[{"section_key":"goals_triggers","topic":"Z"},{"section_key":"goals_triggers","topic":"Y"}]' THEN
    RAISE EXCEPTION 'FAIL [N5 wieder angelegt]: %', agent.fn_advisor_changed_after_check(v_plan); END IF;
  IF EXISTS (SELECT 1 FROM core.fn_advisor_read_plan('__fc__', '111') x WHERE to_jsonb(x)::text LIKE '%gone_at%') THEN RAISE EXCEPTION 'FAIL [N5 Merkliste sichtbar]'; END IF;
  RAISE NOTICE 'PASS [N1-N5 Aenderung nach der Schlusspruefung]';
END $$;

ROLLBACK;
