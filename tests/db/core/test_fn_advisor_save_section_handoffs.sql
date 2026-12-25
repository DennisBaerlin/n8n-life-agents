-- tests/db/core/test_fn_advisor_save_section_handoffs.sql
-- agent.fn_advisor_save_section, vereinbarte Eintraege mit Grund, Rest und Vorpruefung (core.advisors.handoff_check_fn):
--   * why <= 160 an der Vormerkung; zu lang -> handoff_why_too_long ohne Write;
--   * rest <= 120 wird offener Punkt des Themas, open_point_id zeigt darauf (gleicher Text = derselbe Punkt); zu lang abgelehnt;
--   * Vorpruefung: Aufruf -> wanted; "geht noch nicht" -> deferred mit blocked_code und eigener Kartenzeile; mehrdeutig,
--     Wahl noetig -> ganzer Save abgelehnt mit task_index und Kandidaten bzw. Optionen; option waehlt; unbekannter Code
--     aus dem Paket abgelehnt; wirft die Paket-fn -> Eintrag ohne wanted (neutral);
--   * neuer Save ersetzt open und beim Vereinbaren zurueckgestellte, nicht die beim Eintragen zurueckgestellten.
--   * neben einem gueltigen Plan: neue planned, dessen Vormerkungen nur markiert, Tausch erst beim Veroeffentlichen; ist eine
--     ersetzte inzwischen eingetragen, lehnt der Publish ab, bis die Nachfolge neu vereinbart ist.
BEGIN;

CREATE FUNCTION core.fn_t_precheck(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN
  CASE p->'payload'->>'t'
    WHEN 'unsupported' THEN RETURN '{"ok":true,"unsupported":true,"blocked_code":"end_date_future"}'::jsonb;
    WHEN 'unsupported_call' THEN RETURN '{"ok":true,"unsupported":true,"blocked_code":"end_date_future","call":{"tool":"create_savings_goal","input":{"name":"Rad"}}}'::jsonb;
    WHEN 'badcode' THEN RETURN '{"ok":true,"unsupported":true,"blocked_code":"no_such_code"}'::jsonb;
    WHEN 'ambiguous' THEN RETURN '{"ok":false,"code":"handoff_ref_ambiguous","reason":"two accounts match","candidates":[{"id":1,"label":"A"},{"id":2,"label":"B"}]}'::jsonb;
    WHEN 'choice' THEN
      IF p->>'option' = 'four' THEN RETURN '{"ok":true,"call":{"tool":"create_recurring_transfer","input":{"amount":500,"count":4}}}'::jsonb; END IF;
      RETURN '{"ok":false,"code":"handoff_choice_needed","reason":"pick one","options":[{"key":"four","label_key":"finance.x","recommended":true,"call":{}},{"key":"five","label_key":"finance.y","recommended":false,"call":{}}]}'::jsonb;
    WHEN 'throw' THEN RAISE EXCEPTION 'kaputt';
    WHEN 'other' THEN RETURN '{"ok":true}'::jsonb;
    ELSE RETURN jsonb_build_object('ok', true, 'call', jsonb_build_object('tool', 'create_savings_goal', 'input', p->'payload'));
  END CASE;
END $f$;

DO $$
DECLARE
  r     jsonb;
  v_n   int;
  v_op  int;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.package_registry (package, version, status) VALUES ('finance','0.1.0','active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
  DELETE FROM core.context_scopes WHERE context_name = 'financial_planning';
  DELETE FROM core.advisors;
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step)
  VALUES ('finance', 'financial_planning', 'finance.fn_advisor_review', 'agent.finance_advisor', 'finance', true);
  INSERT INTO core.ui_texts (key, lang, text, package)
  VALUES ('finance.handoff.blocked.end_date_future', 'de', 'Ende in der Zukunft geht noch nicht.', 'finance')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  DELETE FROM agent.handoff_tasks;
  DELETE FROM agent.advisor_plans WHERE domain = 'finance';

  -- ---------- 1) why und rest ohne Vorpruefung ----------
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','goals_triggers','topic','Rente',
         'section_content','Betriebsrente aufnehmen.',
         'handoff_tasks', jsonb_build_array(jsonb_build_object('kind','other','text','Betriebsrente eintragen','why',repeat('w',161)))));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'handoff_why_too_long' OR EXISTS (SELECT 1 FROM agent.advisor_plans WHERE domain = 'finance') THEN
    RAISE EXCEPTION 'FAIL [1 why lang]: %', r; END IF;
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','goals_triggers','topic','Rente',
         'section_content','Betriebsrente aufnehmen.',
         'handoff_tasks', jsonb_build_array(jsonb_build_object('kind','other','text','Betriebsrente eintragen','rest',repeat('r',121)))));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'handoff_rest_too_long' THEN RAISE EXCEPTION 'FAIL [1 rest lang]: %', r; END IF;
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','goals_triggers','topic','Rente',
         'section_content','Betriebsrente aufnehmen.', 'open_points', jsonb_build_array('Zweites Depot klaeren'),
         'handoff_tasks', jsonb_build_array(
            jsonb_build_object('kind','other','text','Betriebsrente eintragen','why','Damit die Rentenluecke stimmt.','rest','Betrag, sobald der Anbieter sich meldet'),
            jsonb_build_object('kind','other','text','Depot zuordnen','rest','zweites depot klaeren'))));
  IF (r->>'ok')::boolean IS NOT TRUE OR jsonb_array_length(r->'handoff_task_ids') <> 2 OR (r->>'handoffs_deferred')::int <> 0 THEN
    RAISE EXCEPTION 'FAIL [1 save]: %', r; END IF;
  IF (SELECT why FROM agent.handoff_tasks WHERE text = 'Betriebsrente eintragen') <> 'Damit die Rentenluecke stimmt.' THEN RAISE EXCEPTION 'FAIL [1 why]'; END IF;
  SELECT open_point_id INTO v_op FROM agent.handoff_tasks WHERE text = 'Betriebsrente eintragen';
  IF v_op IS NULL OR NOT EXISTS (SELECT 1 FROM agent.advisor_plans ap, core.fn_plan_open_points(ap.interview_state) o
                                  WHERE ap.domain = 'finance' AND o.id = v_op AND o.text = 'Betrag, sobald der Anbieter sich meldet' AND o.topic = 'Rente') THEN
    RAISE EXCEPTION 'FAIL [1 rest als offener Punkt]: %', (SELECT interview_state FROM agent.advisor_plans WHERE domain = 'finance'); END IF;
  -- gleicher Text wie ein offener Punkt (ohne Gross-/Kleinschreibung) -> derselbe Punkt, kein zweiter
  IF (SELECT open_point_id FROM agent.handoff_tasks WHERE text = 'Depot zuordnen')
     IS DISTINCT FROM (SELECT o.id FROM agent.advisor_plans ap, core.fn_plan_open_points(ap.interview_state) o
                        WHERE ap.domain = 'finance' AND o.text = 'Zweites Depot klaeren') THEN RAISE EXCEPTION 'FAIL [1 rest doppelt]'; END IF;
  IF (SELECT count(*) FROM agent.advisor_plans ap, core.fn_plan_open_points(ap.interview_state) o WHERE ap.domain = 'finance') <> 2 THEN
    RAISE EXCEPTION 'FAIL [1 Zahl offener Punkte]'; END IF;
  IF jsonb_path_exists(r->'open_points', '$[*] ? (@.text == "Betrag, sobald der Anbieter sich meldet")') IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [1 Rueckgabe open_points]: %', r; END IF;
  IF (SELECT wanted FROM agent.handoff_tasks WHERE text = 'Betriebsrente eintragen') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1 wanted ohne Vorpruefung]'; END IF;
  RAISE NOTICE 'PASS [1 why und rest]';

  -- ---------- 2) Vorpruefung ----------
  UPDATE core.advisors SET handoff_check_fn = 'core.fn_t_precheck' WHERE domain = 'finance';
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','wealth_building','topic','Ziele',
         'section_content','Ziele.',
         'handoff_tasks', jsonb_build_array(
            jsonb_build_object('kind','savings_goal','payload',jsonb_build_object('name','Urlaub','target_amount',1200),'text','Sparziel Urlaub'),
            jsonb_build_object('kind','recurring_transfer','payload',jsonb_build_object('t','unsupported'),'text','Uebertrag bis Jahresende'),
            jsonb_build_object('kind','savings_goal','payload',jsonb_build_object('t','unsupported_call'),'text','Sparziel Rad unregelmaessig'))));
  IF (r->>'ok')::boolean IS NOT TRUE OR (r->>'handoffs_deferred')::int <> 2 THEN RAISE EXCEPTION 'FAIL [2 save]: %', r; END IF;
  -- welche Eintraege zurueckgestellt sind, mit Code (der Berater sagt es in einem Satz)
  IF r->'deferred' IS DISTINCT FROM '[{"text":"Uebertrag bis Jahresende","blocked_code":"end_date_future"},{"text":"Sparziel Rad unregelmaessig","blocked_code":"end_date_future"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [2 deferred Liste]: %', r->'deferred'; END IF;
  -- geht noch nicht, aber der Aufruf liess sich bauen: das Soll wird trotzdem gespeichert
  IF (SELECT status || '/' || (wanted->>'tool') FROM agent.handoff_tasks WHERE text = 'Sparziel Rad unregelmaessig') IS DISTINCT FROM 'deferred/create_savings_goal'
     OR (SELECT wanted FROM agent.handoff_tasks WHERE text = 'Uebertrag bis Jahresende') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [2 unsupported mit Aufruf]: %', (SELECT jsonb_agg(to_jsonb(t)) FROM agent.handoff_tasks t); END IF;
  IF (SELECT wanted FROM agent.handoff_tasks WHERE text = 'Sparziel Urlaub') <> '{"tool":"create_savings_goal","input":{"name":"Urlaub","target_amount":1200}}'::jsonb THEN
    RAISE EXCEPTION 'FAIL [2 wanted]: %', (SELECT wanted FROM agent.handoff_tasks WHERE text = 'Sparziel Urlaub'); END IF;
  IF (SELECT status || '/' || blocked_code FROM agent.handoff_tasks WHERE text = 'Uebertrag bis Jahresende') <> 'deferred/end_date_future' THEN
    RAISE EXCEPTION 'FAIL [2 deferred]'; END IF;
  IF NOT jsonb_path_exists(r->'card_lines', '$[*] ? (@.value == "core.hitl.handoff_planned_deferred" && @.params.text == "Uebertrag bis Jahresende")')
     OR NOT jsonb_path_exists(r->'card_lines', '$[*] ? (@.value == "core.hitl.handoff_planned" && @.params.text == "Sparziel Urlaub")') THEN
    RAISE EXCEPTION 'FAIL [2 Kartenzeilen]: %', r; END IF;
  RAISE NOTICE 'PASS [2 Vorpruefung: Aufruf und zurueckgestellt]';

  -- ---------- 3) Ablehnungen der Vorpruefung: kein Write ----------
  SELECT count(*) INTO v_n FROM agent.handoff_tasks;
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','risk_profile','topic','Konten',
         'section_content','x', 'handoff_tasks', jsonb_build_array(
            jsonb_build_object('kind','other','text','ok eins'),
            jsonb_build_object('kind','recurring_transfer','payload',jsonb_build_object('t','ambiguous'),'text','Uebertrag vom Sparkonto'))));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'handoff_ref_ambiguous' OR (r->>'task_index')::int <> 2
     OR jsonb_array_length(r->'candidates') <> 2 THEN RAISE EXCEPTION 'FAIL [3 mehrdeutig]: %', r; END IF;
  -- Kandidaten und Optionen erreichen den Berater nur ueber reason (das Werkzeug reicht code + reason durch)
  IF strpos(r->>'reason', 'Candidates: A | B') = 0 THEN RAISE EXCEPTION 'FAIL [3 Kandidaten im reason]: %', r; END IF;
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','risk_profile','topic','Konten',
         'section_content','x', 'handoff_tasks', jsonb_build_array(
            jsonb_build_object('kind','recurring_transfer','payload',jsonb_build_object('t','choice'),'text','Raten bis zum Ziel'))));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'handoff_choice_needed' OR jsonb_array_length(r->'options') <> 2 THEN
    RAISE EXCEPTION 'FAIL [3 Wahl]: %', r; END IF;
  IF strpos(r->>'reason', 'option=four (recommended): finance.x; option=five: finance.y') = 0 THEN RAISE EXCEPTION 'FAIL [3 Optionen im reason]: %', r; END IF;
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','risk_profile','topic','Konten',
         'section_content','x', 'handoff_tasks', jsonb_build_array(
            jsonb_build_object('kind','recurring_transfer','payload',jsonb_build_object('t','badcode'),'text','Ungueltig'))));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'unknown_blocked_code' THEN RAISE EXCEPTION 'FAIL [3 Code]: %', r; END IF;
  IF (SELECT count(*) FROM agent.handoff_tasks) <> v_n OR EXISTS (SELECT 1 FROM agent.advisor_plans WHERE interview_state ? 'risk_profile') THEN
    RAISE EXCEPTION 'FAIL [3 trotzdem geschrieben]'; END IF;
  -- die Wahl des Nutzers (option) liefert den Aufruf
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','risk_profile','topic','Konten',
         'section_content','x', 'handoff_tasks', jsonb_build_array(
            jsonb_build_object('kind','recurring_transfer','payload',jsonb_build_object('t','choice'),'option','four','text','Raten bis zum Ziel'))));
  IF (r->>'ok')::boolean IS NOT TRUE OR (SELECT wanted->'input'->>'count' FROM agent.handoff_tasks WHERE text = 'Raten bis zum Ziel') <> '4' THEN
    RAISE EXCEPTION 'FAIL [3 option]: %', r; END IF;
  -- Paket-fn wirft -> neutral: Eintrag ohne wanted; Art other ohne Aufruf ebenso
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','household_basics','topic','Allgemein',
         'section_content','x', 'handoff_tasks', jsonb_build_array(
            jsonb_build_object('kind','other','payload',jsonb_build_object('t','throw'),'text','Wirft'),
            jsonb_build_object('kind','other','payload',jsonb_build_object('t','other'),'text','Ohne Werkzeug'))));
  IF (r->>'ok')::boolean IS NOT TRUE OR EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE text IN ('Wirft', 'Ohne Werkzeug') AND (wanted IS NOT NULL OR status <> 'open')) THEN
    RAISE EXCEPTION 'FAIL [3 neutral]: %', r; END IF;
  RAISE NOTICE 'PASS [3 Ablehnungen, Wahl, neutral]';

  -- ---------- 4) erneuter Save ersetzt open + beim Vereinbaren zurueckgestellte, nicht die beim Eintragen zurueckgestellten ----------
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, topic, kind, text, status, blocked_code, claimed_at)
  VALUES ('finance', 'finance', 'erika', 'wealth_building', 'Ziele', 'other', 'Beim Eintragen zurueckgestellt', 'deferred', 'end_date_future', now());
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','wealth_building','topic','Ziele',
         'section_content','Ziele neu.', 'handoff_tasks', '[]'));
  IF (r->>'ok')::boolean IS NOT TRUE
     OR EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE text IN ('Sparziel Urlaub', 'Uebertrag bis Jahresende', 'Sparziel Rad unregelmaessig'))
     OR NOT EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE text = 'Beim Eintragen zurueckgestellt') THEN
    RAISE EXCEPTION 'FAIL [4 ersetzen]: %', (SELECT jsonb_agg(to_jsonb(t)) FROM agent.handoff_tasks t); END IF;
  RAISE NOTICE 'PASS [4 ersetzen]';
END $$;

CREATE OR REPLACE FUNCTION pg_temp.sv(p_sec text, p_topic text, p_text text, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_save_section(jsonb_strip_nulls(jsonb_build_object('domain','__hv__','chat_id','111','section_key',p_sec,'topic',p_topic,'section_content',p_text)) || p_more) $f$;
CREATE OR REPLACE FUNCTION pg_temp.pub() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_publish_plan('{"domain":"__hv__","chat_id":"111","check_findings":"[]","check_passes":1,"reminders":"[]"}') $f$;
CREATE OR REPLACE FUNCTION pg_temp.st(p_status text DEFAULT 'draft') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT interview_state FROM agent.advisor_plans WHERE domain='__hv__' AND status=p_status $f$;

CREATE OR REPLACE FUNCTION pg_temp.hl(p text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT COALESCE(jsonb_agg(concat_ws('|', t.topic, t.text, t.status) ORDER BY t.id), '[]') FROM agent.handoff_tasks t WHERE t.domain = '__hv__' AND (p IS NULL OR t.status = p) $f$;
CREATE OR REPLACE FUNCTION pg_temp.ht(VARIADIC p text[]) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('handoff_tasks', COALESCE(jsonb_agg(jsonb_build_object('kind','other','text',x)), '[]')) FROM unnest(p) x WHERE x <> '' $f$;

-- Entwurf neben gueltigem Plan: dessen Vormerkungen bleiben bis zum Veroeffentlichen unveraendert und eintragbar.
DO $$
DECLARE r jsonb; v_id int; v_rep int;
BEGIN
  PERFORM pg_temp.sv('a','Sparen','300 im Monat', pg_temp.ht('Rate 300'));
  PERFORM pg_temp.sv('a','Urlaub','Reise', pg_temp.ht('Urlaub 50'));
  PERFORM pg_temp.sv('a','Auto','Auto', pg_temp.ht('Auto 20'));
  PERFORM pg_temp.sv('b','Haus','Haus', pg_temp.ht('Haus 10'));
  r := pg_temp.pub();
  IF ((r->>'ok')::boolean IS NOT TRUE OR jsonb_array_length(pg_temp.hl('open')) <> 4) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V0]: % %', r, pg_temp.hl(NULL); END IF;

  -- V1) 900, dann 800, umbenennen im Ringtausch-Rest, streichen: gueltige unveraendert
  PERFORM pg_temp.sv('a','Sparen','900', pg_temp.ht('Rate 900'));
  PERFORM pg_temp.sv('a','Sparen','800', pg_temp.ht('Rate 800'));
  IF (pg_temp.hl('open') <> '["Sparen|Rate 300|open","Urlaub|Urlaub 50|open","Auto|Auto 20|open","Haus|Haus 10|open"]' OR pg_temp.hl('planned') <> '["Sparen|Rate 800|planned"]') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V1]: %', pg_temp.hl(NULL); END IF;
  PERFORM pg_temp.sv('a','Ferien','Reise','{"replaces_topic":"Urlaub"}');        -- Urlaub -> Ferien
  PERFORM pg_temp.sv('a','Urlaub','Sparen heisst jetzt so','{"replaces_topic":"Sparen"}');  -- Sparen -> Urlaub (alte Bezeichnung wieder vergeben)
  r := pg_temp.sv('a','Auto','Kein Auto mehr.','{"remove":true}');
  IF ((r->>'ok')::boolean IS NOT TRUE OR pg_temp.hl('open') <> '["Sparen|Rate 300|open","Urlaub|Urlaub 50|open","Auto|Auto 20|open","Haus|Haus 10|open"]'
     OR pg_temp.hl('planned') <> '["Urlaub|Rate 800|planned"]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V1 umbenennen/streichen]: % %', r, pg_temp.hl(NULL); END IF;
  -- die alte ist waehrend des Entwurfs eintragbar: Liste zeigt nur gueltige
  r := core.fn_handoff_overview('{"domain":"__hv__","chat_id":"111"}');
  IF ((r->>'count')::int <> 4) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V1 Liste]: %', r; END IF;
  r := core.fn_advisor_open_handoffs('__hv__');
  IF (NOT r @> '[{"text":"Rate 800","status":"planned"}]' OR r @> '[{"text":"Rate 300"}]' OR NOT r @> '[{"text":"Urlaub 50"}]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V1 Snapshot]: %', r; END IF;
  r := pg_temp.pub();
  IF ((r->>'ok')::boolean IS NOT TRUE OR pg_temp.hl('open') <> '["Ferien|Urlaub 50|open","Haus|Haus 10|open","Urlaub|Rate 800|open"]' OR pg_temp.hl('planned') <> '[]') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V1 publish]: % %', r, pg_temp.hl(NULL); END IF;
  RAISE NOTICE 'PASS [V1 zweimal speichern, umbenennen, streichen, veroeffentlichen]';

  -- V2) [] streicht; zurueckgestellt entsteht als planned mit Grund; working wird beim Publish geschlossen, Folge-Aufgabe bleibt
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, topic, kind, text, status, claimed_at, blocked_code)
  VALUES ('__hv__','core','erika','a','Ferien','other','laeuft','working',now(),NULL), ('__hv__','core','erika','a','Ferien','other','spaeter','deferred',now(),'end_date_future'),
         ('__hv__','core','erika','a','Ferien','other','vereinbart zurueck','deferred',NULL,'end_date_future');
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, topic, kind, text, status, closed_at, close_reason)
  VALUES ('__hv__','core','erika','a','Ferien','other','fertig','done',now(),'entered') RETURNING id INTO v_id;
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, topic, kind, text, follows_task_id)
  VALUES ('__hv__','core','erika','a','Ferien','other','Nachtrag',v_id);
  r := pg_temp.sv('a','Ferien','Keine Reise', pg_temp.ht(''));
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, topic, kind, text, status, blocked_code)
  VALUES ('__hv__','core','erika','a','Ferien','other','geplant zurueck','planned','end_date_future');
  IF ((SELECT count(*) FROM agent.handoff_tasks WHERE domain = '__hv__' AND replaced_by_plan_id IS NOT NULL) <> 4) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V2 markiert]: %', pg_temp.hl(NULL); END IF;
  r := pg_temp.pub();
  IF (pg_temp.hl(NULL) <> '["Haus|Haus 10|open","Urlaub|Rate 800|open","Ferien|laeuft|cancelled","Ferien|spaeter|cancelled","Ferien|fertig|done","Ferien|Nachtrag|open","Ferien|geplant zurueck|deferred"]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V2 publish]: % %', r, pg_temp.hl(NULL); END IF;
  -- der Abschluss der ersetzten haelt: freigeben, ueberspringen, Kartenabbruch
  SELECT id INTO v_id FROM agent.handoff_tasks WHERE text = 'laeuft';
  PERFORM core.fn_release_handoff_tasks(jsonb_build_object('task_ids', jsonb_build_array(v_id)));
  PERFORM core.fn_cancel_handoff_task(jsonb_build_object('handoff_task_id', v_id, 'chat_id', '111'));
  PERFORM core.fn_reopen_handoff_task(jsonb_build_object('handoff_task_id', v_id, 'chat_id', '111'));
  IF ((SELECT status FROM agent.handoff_tasks WHERE id = v_id) <> 'cancelled'
     OR (core.fn_complete_handoff_task(jsonb_build_object('handoff_task_id', v_id, 'chat_id', '111'))->>'ok')::boolean IS NOT FALSE) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V2 wieder offen]'; END IF;
  RAISE NOTICE 'PASS [V2 leere Liste, Stände, Folge-Aufgabe]';

  -- V3) Ringtausch A -> C, B -> A in einer Anweisung
  PERFORM pg_temp.sv('c','A','a', pg_temp.ht('ta')); PERFORM pg_temp.sv('c','B','b', pg_temp.ht('tb')); PERFORM pg_temp.pub();
  PERFORM pg_temp.sv('c','C','a','{"replaces_topic":"A"}'); PERFORM pg_temp.sv('c','A','b','{"replaces_topic":"B"}'); PERFORM pg_temp.pub();
  IF (NOT pg_temp.hl('open') @> '["C|ta|open","A|tb|open"]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V3]: %', pg_temp.hl('open'); END IF;
  -- was gilt beim naechsten Entwurf neu: A heisst jetzt C
  PERFORM pg_temp.sv('c','C','a neu', pg_temp.ht('ta2')); PERFORM pg_temp.pub();
  IF (pg_temp.hl('open') @> '["C|ta|open"]' OR NOT pg_temp.hl('open') @> '["C|ta2|open","A|tb|open"]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V3 naechster Entwurf]: %', pg_temp.hl('open'); END IF;
  RAISE NOTICE 'PASS [V3 Ringtausch]';

  -- V4) ohne gueltigen Plan streicht remove die eigenen offenen
  DELETE FROM agent.handoff_tasks WHERE domain = '__hv__'; DELETE FROM agent.advisor_plans WHERE domain = '__hv__';
  PERFORM pg_temp.sv('a','X','x', pg_temp.ht('tx')); PERFORM pg_temp.sv('a','Y','y', pg_temp.ht('ty'));
  PERFORM pg_temp.sv('a','X','weg','{"remove":true}');
  IF (pg_temp.hl(NULL) <> '["Y|ty|open"]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V4]: %', pg_temp.hl(NULL); END IF;
  RAISE NOTICE 'PASS [V4 ohne gueltigen Plan]';

  -- V5) Vormerkung ohne Thema gehoert zum Alt-Text-Thema
  DELETE FROM agent.handoff_tasks WHERE domain = '__hv__'; DELETE FROM agent.advisor_plans WHERE domain = '__hv__';
  PERFORM pg_temp.sv('a',NULL,'Alter Gesamttext', pg_temp.ht('ohne Thema')); PERFORM pg_temp.pub();
  r := pg_temp.sv('a','Neu','neu', pg_temp.ht('neu'));
  IF (jsonb_array_length(r->'topics') <> 2 OR EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE text = 'ohne Thema' AND replaced_by_plan_id IS NOT NULL)) IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V5 fremdes Thema]: %', r; END IF;
  r := pg_temp.sv('a', r->'topics'->>0, 'weg', '{"remove":true}');
  IF ((r->>'ok')::boolean IS NOT TRUE OR NOT EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE text = 'ohne Thema' AND replaced_by_plan_id IS NOT NULL AND status = 'open')) IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V5 gestrichen]: %', r; END IF;
  RAISE NOTICE 'PASS [V5 Alt-Text-Thema]';

  -- V6) gestrichen und im selben Entwurf doch behalten: das Thema des gueltigen Plans samt Zahlen, offenen Punkten und Vormerkung
  DELETE FROM agent.handoff_tasks WHERE domain = '__hv__'; DELETE FROM agent.advisor_plans WHERE domain = '__hv__';
  PERFORM pg_temp.sv('a','Sparen','300 im Monat', pg_temp.ht('Rate 300') || '{"section_data":{"goal":{"x":1},"glidepath":{"x":1}},"open_points":["Depot klaeren"]}');
  PERFORM pg_temp.sv('a','Urlaub','Reise', pg_temp.ht('Urlaub 50') || '{"open_points":["Ziel klaeren"]}'); PERFORM pg_temp.pub();
  PERFORM pg_temp.sv('a','Sparen','Kein Sparen.','{"remove":true}');
  r := pg_temp.sv('a','sparen','Doch 300 im Monat','{"open_points":["Bank klaeren"]}');
  IF ((r->>'ok')::boolean IS NOT TRUE OR jsonb_path_query_first(pg_temp.st(), '$.a.topics[*] ? (@.topic == "sparen").was') IS DISTINCT FROM '"Sparen"'
     OR pg_temp.st()->'a'->'data'->'goal'->>'x' IS DISTINCT FROM '1' OR pg_temp.st()->'a'->'data'->'glidepath'->>'x' IS DISTINCT FROM '1') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V6 Thema]: % %', r, pg_temp.st(); END IF;
  IF ((SELECT jsonb_agg(o.text ORDER BY o.text) FROM core.fn_plan_open_points(pg_temp.st()) o) IS DISTINCT FROM '["Bank klaeren","Depot klaeren","Ziel klaeren"]'
     OR (SELECT count(DISTINCT o.id) FROM core.fn_plan_open_points(pg_temp.st()) o) <> 3) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V6 offene Punkte]: %', pg_temp.st(); END IF;
  r := pg_temp.pub();
  IF ((r->>'ok')::boolean IS NOT TRUE OR pg_temp.hl(NULL) <> '["sparen|Rate 300|open","Urlaub|Urlaub 50|open"]'
     OR (SELECT metadata->'facts'->'goal'->>'x' FROM agent.core_contexts WHERE name = '__hv___planning') IS DISTINCT FROM '1') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V6 publish]: % %', r, pg_temp.hl(NULL); END IF;
  -- Block inzwischen beim anderen Thema: bleibt dort allein; mit Liste gilt nur die neue Vormerkung
  PERFORM pg_temp.sv('a','sparen','weg','{"remove":true}');
  PERFORM pg_temp.sv('a','Urlaub','Reise und Ziel','{"section_data":{"goal":{"x":2}}}');
  r := pg_temp.sv('a','sparen','Doch, 400', pg_temp.ht('Rate 400'));
  IF ((r->>'ok')::boolean IS NOT TRUE OR (SELECT count(*) FROM jsonb_path_query(pg_temp.st(), '$.*.topics[*].data.goal')) <> 1
     OR pg_temp.st()->'a'->'data'->'goal'->>'x' IS DISTINCT FROM '2' OR pg_temp.st()->'a'->'data'->'glidepath'->>'x' IS DISTINCT FROM '1') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V6 Block doppelt]: % %', r, pg_temp.st(); END IF;
  r := pg_temp.pub();
  IF ((r->>'ok')::boolean IS NOT TRUE OR pg_temp.hl(NULL) <> '["Urlaub|Urlaub 50|open","sparen|Rate 400|open"]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V6 mit Liste]: % %', r, pg_temp.hl(NULL); END IF;
  -- ersetzte Liste, dann nur der Text: die Vormerkung bleibt ersetzt; umbenannt ist nicht gestrichen: die alte Bezeichnung ist neu
  PERFORM pg_temp.sv('a','sparen','500', pg_temp.ht('Rate 500')); PERFORM pg_temp.sv('a','sparen','500 im Monat');
  PERFORM pg_temp.sv('a','Reise','Reise','{"replaces_topic":"Urlaub"}'); PERFORM pg_temp.sv('a','Urlaub','anderer Urlaub');
  IF (jsonb_path_query_first(pg_temp.st(), '$.a.topics[*] ? (@.topic == "Urlaub")') ?| ARRAY['was','data'] OR NOT EXISTS (
      SELECT 1 FROM agent.handoff_tasks WHERE text = 'Rate 400' AND replaced_by_plan_id IS NOT NULL)) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V6 umbenannt]: %', pg_temp.st(); END IF;
  -- Alt-Text ohne Thema: gestrichen und unter seiner Bezeichnung wieder gespeichert
  DELETE FROM agent.handoff_tasks WHERE domain = '__hv__'; DELETE FROM agent.advisor_plans WHERE domain = '__hv__';
  PERFORM pg_temp.sv('a',NULL,'Alter Gesamttext', pg_temp.ht('ohne Thema')); PERFORM pg_temp.pub();
  r := pg_temp.sv('a','Neu','neu');
  PERFORM pg_temp.sv('a', r->'topics'->>0, 'weg', '{"remove":true}');
  r := pg_temp.sv('a', r->'topics'->>0, 'doch');
  IF ((r->>'ok')::boolean IS NOT TRUE OR jsonb_path_query_first(pg_temp.st(), '$.a.topics[*] ? (@.content == "doch").was') IS DISTINCT FROM '""'
     OR EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE text = 'ohne Thema' AND replaced_by_plan_id IS NOT NULL)) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V6 Alt-Text]: % %', r, pg_temp.st(); END IF;
  RAISE NOTICE 'PASS [V6 gestrichen und doch behalten]';

  -- V7) ein ersetzter Eintrag wird waehrend des Entwurfs eingetragen: die geplante Nachfolge legte dasselbe ein zweites Mal an
  DELETE FROM agent.handoff_tasks WHERE domain = '__hv__'; DELETE FROM agent.advisor_plans WHERE domain = '__hv__';
  PERFORM pg_temp.sv('a','Sparen','300', pg_temp.ht('ETF Welt 300')); PERFORM pg_temp.sv('a','Auto','Auto', pg_temp.ht('Auto 20'));
  PERFORM pg_temp.sv('a','Urlaub','Reise', pg_temp.ht('Urlaub 50')); PERFORM pg_temp.pub();
  PERFORM pg_temp.sv('a','Vorsorge','900', pg_temp.ht('Altersvorsorge 900') || '{"replaces_topic":"Sparen"}');
  PERFORM pg_temp.sv('a','Urlaub','Reise', pg_temp.ht('Urlaub 60')); PERFORM pg_temp.sv('a','Auto','weg','{"remove":true}');
  UPDATE agent.handoff_tasks SET created_at = now() - interval '1 hour' WHERE domain = '__hv__' AND status = 'planned';
  UPDATE agent.handoff_tasks SET status = 'working', claimed_at = now() WHERE domain = '__hv__' AND text IN ('ETF Welt 300', 'Auto 20');
  FOR v_id IN SELECT id FROM agent.handoff_tasks WHERE domain = '__hv__' AND status = 'working' LOOP
    PERFORM core.fn_complete_handoff_task(jsonb_build_object('handoff_task_id', v_id, 'chat_id', '111', 'entered_refs', '[{"type":"savings_plan","id":5}]'::jsonb));
  END LOOP;
  r := pg_temp.pub();
  IF ((r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'replaced_entry_done'
     OR r->'entries' IS DISTINCT FROM '[{"topic":"Vorsorge","section_key":"a","entered":["ETF Welt 300"],"planned":["Altersvorsorge 900"]}]'
     OR r->>'reason' NOT LIKE '%"ETF Welt 300" (savings_plan #5)%"Vorsorge"%"Altersvorsorge 900"%' OR pg_temp.st() IS NULL
     OR pg_temp.hl('planned') <> '["Vorsorge|Altersvorsorge 900|planned","Urlaub|Urlaub 60|planned"]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V7 Ablehnung]: % %', r, pg_temp.hl(NULL); END IF;
  -- nur der Text neu: weiter abgelehnt; die Liste danach neu vereinbart gilt (geaendert oder bewusst beides)
  PERFORM pg_temp.sv('a','Vorsorge','900 im Monat');
  IF (pg_temp.pub()->>'code' IS DISTINCT FROM 'replaced_entry_done') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V7 nur Text]'; END IF;
  PERFORM pg_temp.sv('a','Vorsorge','900 im Monat', pg_temp.ht('ETF Welt auf 900'));
  r := pg_temp.pub();
  IF ((r->>'ok')::boolean IS NOT TRUE OR pg_temp.hl(NULL) <> '["Sparen|ETF Welt 300|done","Auto|Auto 20|done","Urlaub|Urlaub 60|open","Vorsorge|ETF Welt auf 900|open"]') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V7 neu vereinbart]: % %', r, pg_temp.hl(NULL); END IF;
  -- gestrichenes Thema, Ersatz unter einem neuen: ebenso
  PERFORM pg_temp.sv('a','Urlaub','weg','{"remove":true}'); PERFORM pg_temp.sv('a','Reisekasse','70', pg_temp.ht('Reisekasse 70'));
  UPDATE agent.handoff_tasks SET created_at = now() - interval '1 hour' WHERE domain = '__hv__' AND status = 'planned';
  UPDATE agent.handoff_tasks SET status = 'done', closed_at = now(), close_reason = 'entered' WHERE domain = '__hv__' AND text = 'Urlaub 60';
  r := pg_temp.pub();
  IF (r->'entries' IS DISTINCT FROM '[{"topic":"Reisekasse","section_key":"a","entered":["Urlaub 60"],"planned":["Reisekasse 70"]}]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V7 neues Thema]: %', r; END IF;
  PERFORM pg_temp.sv('a','Reisekasse','keine', pg_temp.ht(''));
  IF ((pg_temp.pub()->>'ok')::boolean IS NOT TRUE) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V7 leere Liste]'; END IF;
  RAISE NOTICE 'PASS [V7 inzwischen eingetragen]';

  -- V8) geplant ohne Thema: der in der Ablehnung genannte Weg loest die Sperre. Erst ein Abschnitt ohne Themen ...
  DELETE FROM agent.handoff_tasks WHERE domain = '__hv__'; DELETE FROM agent.advisor_plans WHERE domain = '__hv__';
  PERFORM pg_temp.sv('a',NULL,'Alt', pg_temp.ht('Rate 300')); PERFORM pg_temp.pub();
  PERFORM pg_temp.sv('a',NULL,'Alt 900', pg_temp.ht('Rate 900'));
  UPDATE agent.handoff_tasks SET created_at = now() - interval '1 hour' WHERE domain = '__hv__' AND status = 'planned';
  UPDATE agent.handoff_tasks SET status = 'done', closed_at = now(), close_reason = 'entered' WHERE domain = '__hv__' AND text = 'Rate 300';
  r := pg_temp.pub();
  IF (r->>'code' IS DISTINCT FROM 'replaced_entry_done' OR r->>'reason' NOT LIKE '%section "a" without a topic still plans%' OR r->>'reason' LIKE '%topic "a"%'
     OR r->>'reason' NOT LIKE '%may set up a second one%the same list again%') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V8 ohne Themen]: %', r; END IF;
  -- ... dann der Alt-Text als Thema neben einem neuen: genannt ist seine Bezeichnung
  PERFORM pg_temp.sv('a','Neu','neu');
  r := pg_temp.pub();
  IF (r->'entries'->0->>'topic' IS DISTINCT FROM jsonb_path_query_first(pg_temp.st(), '$.a.topics[*] ? (@.was == "")')->>'topic'
     OR r->>'reason' NOT LIKE '%topic "' || (r->'entries'->0->>'topic') || '" still plans%') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V8 Alt-Text-Thema]: % %', r, pg_temp.st(); END IF;
  PERFORM pg_temp.sv('a', r->'entries'->0->>'topic', 'Alt 900', pg_temp.ht('Rate auf 900'));
  r := pg_temp.pub();
  IF ((r->>'ok')::boolean IS NOT TRUE OR pg_temp.hl(NULL) <> jsonb_build_array('Rate 300|done', (SELECT topic FROM agent.handoff_tasks WHERE text = 'Rate auf 900') || '|Rate auf 900|open')) IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V8 geloest]: % %', r, pg_temp.hl(NULL); END IF;
  -- ohne Alt-Text-Thema (Vormerkung eines alten Entwurfs): auch dann ein Thema, dessen Liste sie abloest
  PERFORM pg_temp.sv('a','Neu','weg','{"remove":true}'); PERFORM pg_temp.sv('a','Zwei','zwei');
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, created_at) VALUES ('__hv__','core','erika','a','other','alt geplant','planned',now() - interval '1 hour');
  UPDATE agent.handoff_tasks SET replaced_by_plan_id = (SELECT id FROM agent.advisor_plans WHERE domain = '__hv__' AND status = 'draft') WHERE domain = '__hv__' AND text = 'Rate auf 900';
  UPDATE agent.handoff_tasks SET status = 'done', closed_at = now(), close_reason = 'entered' WHERE domain = '__hv__' AND text = 'Rate auf 900';
  r := pg_temp.pub();
  IF (r->>'code' IS DISTINCT FROM 'replaced_entry_done') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V8 alter Entwurf]: %', r; END IF;
  PERFORM pg_temp.sv('a', r->'entries'->0->>'topic', 'x', pg_temp.ht(''));
  IF ((pg_temp.pub()->>'ok')::boolean IS NOT TRUE) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V8 alter Entwurf geloest]: %', r; END IF;
  RAISE NOTICE 'PASS [V8 geplant ohne Thema]';

  -- V9) umbenannt, gestrichen, unter der neuen Bezeichnung doch behalten: dasselbe Thema des gueltigen Plans
  DELETE FROM agent.handoff_tasks WHERE domain = '__hv__'; DELETE FROM agent.advisor_plans WHERE domain = '__hv__';
  PERFORM pg_temp.sv('a','Sparen','300', pg_temp.ht('Rate 300') || '{"section_data":{"goal":{"x":1}},"open_points":["Depot klaeren"]}'); PERFORM pg_temp.sv('a','Auto','Auto');
  PERFORM pg_temp.pub();
  PERFORM pg_temp.sv('a','Vorsorge','300','{"replaces_topic":"Sparen"}');
  PERFORM pg_temp.sv('a','Sparen','anderes Sparen','{"section_data":{"glidepath":{"x":7}}}');      -- alte Bezeichnung neu vergeben, eigener Block
  PERFORM pg_temp.sv('a','Vorsorge','weg','{"remove":true}');
  r := pg_temp.sv('a','vorsorge','doch');
  IF ((r->>'ok')::boolean IS NOT TRUE OR jsonb_path_query_array(pg_temp.st(), '$.a.topics[*] ? (@.was == "Sparen").topic') IS DISTINCT FROM '["vorsorge"]'
     OR jsonb_path_query_first(pg_temp.st(), '$.a.topics[*] ? (@.topic == "vorsorge").data') IS DISTINCT FROM jsonb_path_query_first(pg_temp.st('active'), '$.a.topics[*] ? (@.topic == "Sparen").data')
     OR (SELECT count(*) FROM core.fn_plan_open_points(pg_temp.st())) <> 1 OR EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE text = 'Rate 300' AND replaced_by_plan_id IS NOT NULL)) IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V9 zurueckgeholt]: % %', r, pg_temp.st(); END IF;
  -- zweites Streichen nach dem Zurueckholen, wieder zurueck, diesmal mit leerer Liste: Thema und Zahlen bleiben, die Vormerkung entfaellt
  PERFORM pg_temp.sv('a','vorsorge','doch nicht','{"remove":true}');
  IF (pg_temp.st()->'a'->'data' ? 'goal' OR NOT EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE text = 'Rate 300' AND replaced_by_plan_id IS NOT NULL AND status = 'open')) IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [V9 zweites Streichen]: %', pg_temp.st(); END IF;
  r := pg_temp.sv('a','Vorsorge','ohne Rate', pg_temp.ht(''));
  IF ((r->>'ok')::boolean IS NOT TRUE OR pg_temp.st()->'a'->'data'->'goal'->>'x' IS DISTINCT FROM '1') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V9 leere Liste]: % %', r, pg_temp.st(); END IF;
  r := pg_temp.pub();
  IF ((r->>'ok')::boolean IS NOT TRUE OR pg_temp.hl(NULL) <> '[]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V9 publish]: % %', r, pg_temp.hl(NULL); END IF;
  -- die Merkliste gilt nur fuer diesen Entwurf
  PERFORM pg_temp.sv('a','Auto','Auto 2');
  IF (pg_temp.st()->'a' ? 'gone') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V9 Merkliste im naechsten Entwurf]: %', pg_temp.st(); END IF;
  RAISE NOTICE 'PASS [V9 umbenannt, gestrichen, doch behalten; zweites Streichen; leere Liste]';

  -- V10) ein im Entwurf neues Thema unter einer frueheren Bezeichnung bleibt neu, auch gestrichen und wieder gespeichert
  DELETE FROM agent.handoff_tasks WHERE domain = '__hv__'; DELETE FROM agent.advisor_plans WHERE domain = '__hv__';
  PERFORM pg_temp.sv('a','Sparen','300', pg_temp.ht('Rate 300') || '{"section_data":{"goal":{"x":1}}}'); PERFORM pg_temp.sv('a','Auto','Auto'); PERFORM pg_temp.pub();
  PERFORM pg_temp.sv('a','Vorsorge','300','{"replaces_topic":"Sparen"}'); PERFORM pg_temp.sv('a','Sparen','etwas Neues');
  PERFORM pg_temp.sv('a','Sparen','weg','{"remove":true}'); PERFORM pg_temp.sv('a','Vorsorge','weg','{"remove":true}');
  r := pg_temp.sv('a','Sparen','wieder etwas Neues');
  IF ((r->>'ok')::boolean IS NOT TRUE OR jsonb_path_query_first(pg_temp.st(), '$.a.topics[*] ? (@.topic == "Sparen")') ?| ARRAY['was','data']
     OR NOT EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE text = 'Rate 300' AND replaced_by_plan_id IS NOT NULL)) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [V10 neu bleibt neu]: % %', r, pg_temp.st(); END IF;
  r := pg_temp.sv('a','Vorsorge','doch');
  IF (jsonb_path_query_first(pg_temp.st(), '$.a.topics[*] ? (@.topic == "Vorsorge")') @> '{"was":"Sparen","data":{"goal":{"x":1}}}') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [V10 das alte kommt zurueck]: %', pg_temp.st(); END IF;
  RAISE NOTICE 'PASS [V10 neues Thema bleibt neu]';
END $$;

ROLLBACK;
