-- tests/db/core/test_fn_advisor_undo_topics.sql
-- agent.fn_advisor_undo_topics: Aenderungen eines Themas zuruecknehmen ist, als waeren sie nie gemacht worden.
--   * Eigenschaft: Entwurf mit den Aenderungen A und X, X zurueckgenommen = Entwurf nur mit A (Texte, Zahlen, offene Punkte,
--     Vormerkungen), fuer jede Art von X: geaendert, neu, gestrichen, umbenannt, Zahlen uebernommen, Punkt geklaert, neben Alt-Text.
--   * Gilt A ohne X nicht mehr: restore_needs_more, nichts geaendert; beide Auswege (mit zuruecknehmen, neu senden) fuehren hin.
--   * Was beim Vereinbaren feststand (Termine, Vorpruefung, Zeitpunkt), bleibt; Erledigtes und Gestrichenes lebt nicht wieder auf.
--   * Ablehnungen: kein Entwurf, unbekanntes Thema, fremde Person; Entwurf ohne Protokoll = NULL.
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

CREATE FUNCTION pg_temp.sv(p jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_save_section('{"domain":"__ut__","chat_id":"111"}'::jsonb || p) $f$;
CREATE FUNCTION pg_temp.un(p_sec text, p_topic text, p_chat text DEFAULT '111') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_undo_topics(jsonb_build_object('domain','__ut__','chat_id',p_chat,'topics',
           jsonb_build_array(jsonb_build_object('section_key',p_sec,'topic',p_topic,'restore',true)))) $f$;
CREATE FUNCTION pg_temp.uns(p_topics jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_undo_topics(jsonb_build_object('domain','__ut__','chat_id','111','topics',p_topics)) $f$;
CREATE FUNCTION pg_temp.draft() RETURNS agent.advisor_plans LANGUAGE sql AS $f$
  SELECT ap FROM agent.advisor_plans ap WHERE ap.domain = '__ut__' AND ap.status = 'draft' $f$;
CREATE FUNCTION pg_temp.pt(p_text text) RETURNS int LANGUAGE sql AS $f$
  SELECT o.id FROM core.fn_plan_open_points((pg_temp.draft()).interview_state) o WHERE o.text = p_text AND NOT o.resolved $f$;
-- Stand ohne Stempel und ohne Reihenfolge der Themen, dazu die Vormerkungen
CREATE FUNCTION pg_temp.snap() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'topics', (SELECT jsonb_agg(x ORDER BY x::text) FROM (
        SELECT jsonb_build_object('s', s.key, 't', t - 'saved_at' - 'open_points', 'p', (SELECT jsonb_agg(jsonb_build_object('text', o->'text', 'open', NOT o ? 'resolved_at') ORDER BY o->>'text') FROM jsonb_array_elements(t->'open_points') o)) AS x
          FROM agent.advisor_plans ap, jsonb_each(ap.interview_state) s, jsonb_array_elements(s.value->'topics') t
         WHERE ap.domain = '__ut__' AND ap.status = 'draft') y),
    'data', (SELECT jsonb_object_agg(s.key, s.value->'data') FROM agent.advisor_plans ap, jsonb_each(ap.interview_state) s WHERE ap.domain = '__ut__' AND ap.status = 'draft'),
    'changes', (SELECT agent.fn_advisor_plan_changes(ap.id, 'de')->'items' FROM agent.advisor_plans ap WHERE ap.domain = '__ut__' AND ap.status = 'draft'),
    'tasks', (SELECT jsonb_agg(jsonb_build_object('t', h.topic, 'x', h.text, 's', h.status, 'r', h.replaced_by_plan_id IS NOT NULL) ORDER BY h.text, h.status) FROM agent.handoff_tasks h WHERE h.domain = '__ut__')) $f$;

DO $$
DECLARE
  r      jsonb;
  v_want jsonb;
  v_got  jsonb;
  c      record;
  i_old  int;
  a      jsonb := '{"section_key":"b","topic":"Rate","section_content":"Neue Rate.","open_points":["Ab wann?"],"handoff_tasks":[{"kind":"other","text":"Rate eintragen"}],"reason":"weil"}';
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','max','first_name','Max','last_name','M','role','partner','birth_date','1982-02-02','telegram_user_id',222,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step)
  VALUES ('__ut__','__ut___planning','finance.fn_advisor_review','agent.ut_advisor','core',true);
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version, created_at, interview_state) VALUES ('__ut__','p','active',1, now() - interval '9 days',
    '{"a":{"topics":[{"topic":"Haus","content":"Haus gilt","why":"Quelle","data":{"goal":{"x":1}},"open_points":[{"id":1,"text":"Welche Bank?"}]},
                     {"topic":"Reise","content":"Reise gilt","data":{"trip":{"x":1}},"open_points":[{"id":2,"text":"Wohin?"},{"id":3,"text":"Alt","resolved_at":"2026-01-01","resolved_by":"a/Haus"}]}],
           "data":{"goal":{"x":1},"trip":{"x":1}}},
      "b":{"topics":[{"topic":"Rate","content":"Rate gilt"},{"topic":"Puffer","content":"Puffer gilt"}]},
      "c":{"content":"Alter Text C","data":{"keep":{"x":1}}},
      "e":{"topics":[{"topic":"Sparplan","content":"Sparplan gilt","data":{"plan":{"x":1}}}],"data":{"plan":{"x":1}}}}');
  INSERT INTO agent.handoff_tasks (domain,package,person_id,section_key,topic,kind,text,status,created_at) VALUES
    ('__ut__','core','erika','a','Haus','other','Sparplan Haus','open',now() - interval '8 days'),
    ('__ut__','core','erika','b','Rate','other','Rate alt','open',now() - interval '8 days');

  -- ---------- 1) kein Entwurf ----------
  r := pg_temp.un('a','Haus');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'no_draft') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [1 ohne Entwurf]: %', r; END IF;

  -- ---------- 2) Eigenschaft: zurueckgenommen = nie geaendert ----------
  FOR c IN SELECT * FROM (VALUES
      ('geaendert',        'a', 'Haus',      '[{"section_key":"a","topic":"Haus","section_content":"Haus spaeter","section_data":{"goal":{"x":2}},"open_points":["Neu?"],"handoff_tasks":[{"kind":"other","text":"Sparplan neu"}]}]'::jsonb),
      ('Zahlen heraus',    'a', 'haus ',     '[{"section_key":"a","topic":"Haus","section_content":"Haus spaeter","section_data":{}}]'),
      ('neu',              'a', 'Auto',      '[{"section_key":"a","topic":"Auto","section_content":"Auto neu","handoff_tasks":[{"kind":"other","text":"Auto sparen"}]}]'),
      ('Zahlen uebernommen','b','Auto',      '[{"section_key":"b","topic":"Auto","section_content":"Auto neu","section_data":{"trip":{"x":9}}}]'),
      ('Alt-Zahlen',       'b', 'Auto',      '[{"section_key":"b","topic":"Auto","section_content":"Auto neu","section_data":{"keep":{"x":9}}}]'),
      ('gestrichen',       'a', 'Haus',      '[{"section_key":"a","topic":"Haus","remove":true,"reason":"kein Geld"}]'),
      ('geaendert, dann gestrichen','a','Haus','[{"section_key":"a","topic":"Haus","section_content":"Haus spaeter","section_data":{"goal":{"x":3}}},{"section_key":"a","topic":"Haus","remove":true}]'),
      ('umbenannt, neuer Name','a','Hauskauf','[{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter","handoff_tasks":[{"kind":"other","text":"Sparplan neu"}]}]'),
      ('umbenannt, alter Name','a','Haus',   '[{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter"}]'),
      ('umbenannt, dann gestrichen','a','Haus','[{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter"},{"section_key":"a","topic":"Hauskauf","remove":true}]'),
      ('Punkt geklaert',   'b', 'Puffer',    '[{"section_key":"b","topic":"Puffer","section_content":"Puffer bei der Musterbank","resolves":[1]}]'),
      ('klaert den Punkt der anderen Aenderung','b','Puffer','[{"section_key":"b","topic":"Puffer","section_content":"Puffer ab Mai","resolves":["Ab wann?"]}]'),
      ('neben Alt-Text',   'c', 'Tagesgeld', '[{"section_key":"c","topic":"Tagesgeld","section_content":"Auf dem Tagesgeld","section_data":{"keep":{"x":2}}}]'),
      ('neuer Teil',       'd', 'Anbau',     '[{"section_key":"d","topic":"Anbau","section_content":"Anbau neu"}]')) v(art, sec, topic, x) LOOP
    FOR v_round IN 1 .. 2 LOOP   -- X nach A und X vor A
      BEGIN
        r := pg_temp.sv(a);
        IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [2 Vorbedingung A]: %', r; END IF;
        IF c.art = 'neben Alt-Text' THEN PERFORM pg_temp.sv('{"section_key":"c","topic":"Notgroschen","section_content":"Auch neu"}'); END IF;
        v_want := pg_temp.snap();
        RAISE EXCEPTION USING ERRCODE = 'LA009';
      EXCEPTION WHEN SQLSTATE 'LA009' THEN NULL;
      END;
      CONTINUE WHEN v_round = 2 AND c.art LIKE 'klaert den Punkt%';
      BEGIN
        IF v_round = 1 THEN PERFORM pg_temp.sv(a); END IF;
        IF v_round = 1 AND c.art = 'neben Alt-Text' THEN PERFORM pg_temp.sv('{"section_key":"c","topic":"Notgroschen","section_content":"Auch neu"}'); END IF;
        FOR i IN 0 .. jsonb_array_length(c.x) - 1 LOOP
          r := pg_temp.sv(CASE WHEN c.x->i->'resolves' = '["Ab wann?"]' THEN (c.x->i) || jsonb_build_object('resolves', (SELECT jsonb_agg(o.id) FROM agent.advisor_plans ap, core.fn_plan_open_points(ap.interview_state) o
                            WHERE ap.domain = '__ut__' AND ap.status = 'draft' AND o.text = 'Ab wann?')) ELSE c.x->i END);
          IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [2 Vorbedingung %]: %', c.art, r; END IF;
        END LOOP;
        IF v_round = 2 THEN PERFORM pg_temp.sv(a); END IF;
        IF v_round = 2 AND c.art = 'neben Alt-Text' THEN PERFORM pg_temp.sv('{"section_key":"c","topic":"Notgroschen","section_content":"Auch neu"}'); END IF;
        IF pg_temp.snap() = v_want THEN RAISE EXCEPTION 'FAIL [2 Vorbedingung %: aendert nichts]', c.art; END IF;
        r := pg_temp.un(c.sec, c.topic);
        IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [2 % %]: %', c.art, v_round, r; END IF;
        v_got := pg_temp.snap();
        IF v_got IS DISTINCT FROM v_want THEN
          RAISE EXCEPTION E'FAIL [2 % %]\nist  %\nsoll %', c.art, v_round, (SELECT jsonb_object_agg(key, value) FROM jsonb_each(v_got) WHERE value IS DISTINCT FROM v_want->key),
            (SELECT jsonb_object_agg(key, value) FROM jsonb_each(v_want) WHERE value IS DISTINCT FROM v_got->key); END IF;
        RAISE EXCEPTION USING ERRCODE = 'LA009';
      EXCEPTION WHEN SQLSTATE 'LA009' THEN NULL;
      END;
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PASS [2 wie nie geaendert]';

  -- ---------- 2b) eine andere Aenderung haengt mit X zusammen: wie ohne X; gilt sie so nicht mehr, nennt die Ablehnung sie, und nichts ist geaendert ----------
  FOR c IN SELECT * FROM (VALUES
      ('Zahlen von einem danach geaenderten Thema', 'b', 'Auto', NULL::jsonb,
        '[{"section_key":"b","topic":"Auto","section_content":"Auto neu","section_data":{"trip":{"x":9}}},{"section_key":"a","topic":"Reise","section_content":"Reise kuerzer"}]'::jsonb,
        '[{"section_key":"a","topic":"Reise","section_content":"Reise kuerzer"}]'::jsonb),
      ('ebenso, danach gestrichen', 'b', 'Rate', NULL,
        '[{"section_key":"b","topic":"Rate","section_content":"Rate neu","section_data":{"trip":{"x":9}}},{"section_key":"a","topic":"Reise","section_content":"Reise kuerzer"},{"section_key":"b","topic":"Rate","remove":true}]',
        '[{"section_key":"a","topic":"Reise","section_content":"Reise kuerzer"}]'),
      ('Zahl selbst herausgenommen', 'b', 'Auto', NULL,
        '[{"section_key":"a","topic":"Reise","section_content":"Ohne Betrag","section_data":{"trip":null}},{"section_key":"b","topic":"Auto","section_content":"Auto neu","section_data":{"trip":{"x":9}}}]',
        '[{"section_key":"a","topic":"Reise","section_content":"Ohne Betrag","section_data":{"trip":null}}]'),
      ('gestrichen, seine Nummer neu vergeben', 'a', 'Reise', NULL,
        '[{"section_key":"a","topic":"Reise","remove":true},{"section_key":"b","topic":"Rate","section_content":"Neue Rate.","open_points":["Ab wann?","Wie lange?"]}]',
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate.","open_points":["Ab wann?","Wie lange?"]}]'),
      ('ebenso, danach wieder gespeichert', 'a', 'Reise', NULL,
        '[{"section_key":"a","topic":"Reise","remove":true},{"section_key":"b","topic":"Rate","section_content":"Neue Rate.","open_points":["Ab wann?","Wie lange?"]},{"section_key":"a","topic":"Reise","section_content":"Reise doch"}]',
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate.","open_points":["Ab wann?","Wie lange?"]}]'),
      ('alter Name neu vergeben', 'a', 'Hauskauf', '[{"topic":"Haus","section_key":"a"}]',
        '[{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter"},{"section_key":"a","topic":"Haus","section_content":"Ferienhaus"}]',
        '[]'),
      ('neu unter dem alten Namen', 'a', 'Haus', NULL,
        '[{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter","handoff_tasks":[{"kind":"other","text":"Sparplan neu"}]},{"section_key":"a","topic":"Haus","section_content":"Ferienhaus"}]',
        '[{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter","handoff_tasks":[{"kind":"other","text":"Sparplan neu"}]}]'),
      ('neben einem gestrichenen Thema mit Zahlen', 'b', 'Auto', NULL,
        '[{"section_key":"a","topic":"Haus","remove":true},{"section_key":"b","topic":"Auto","section_content":"Auto neu"}]',
        '[{"section_key":"a","topic":"Haus","remove":true}]'),
      ('neu, dann gestrichen', 'a', 'Auto', NULL,
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate."},{"section_key":"a","topic":"Auto","section_content":"Auto neu"},{"section_key":"a","topic":"Auto","remove":true}]',
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate."}]'),
      ('anderes Thema heisst jetzt so', 'a', 'Hauskauf', '[{"topic":"Haus","section_key":"a"}]',
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate."},{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter"},{"section_key":"a","topic":"Haus","replaces_topic":"Reise","section_content":"Reisehaus"}]',
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate."}]'),
      ('neu, das einzige alte gestrichen', 'e', 'Neu', '[{"topic":"Sparplan","section_key":"e"}]',
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate."},{"section_key":"e","topic":"Neu","section_content":"Neu statt Sparplan"},{"section_key":"e","topic":"Sparplan","remove":true}]',
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate."}]'),
      ('ein anderes neu und wieder gestrichen', 'd', 'Notgroschen', NULL,
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate."},{"section_key":"d","topic":"Notgroschen","section_content":"Drei Monate"},{"section_key":"d","topic":"Ort","section_content":"Tagesgeld"},{"section_key":"d","topic":"Ort","remove":true}]',
        '[{"section_key":"b","topic":"Rate","section_content":"Neue Rate."}]'),
      ('Punkt des umbenannten Themas geklaert', 'a', 'Hauskauf', NULL,
        '[{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter"},{"section_key":"b","topic":"Puffer","section_content":"Puffer bei der Musterbank","resolves":[1]}]',
        '[{"section_key":"b","topic":"Puffer","section_content":"Puffer bei der Musterbank","resolves":[1]}]'),
      ('neben einem Thema, das seine Zahlen verloren hat', 'b', 'Rate', NULL,
        '[{"section_key":"e","topic":"Sparplan","section_content":"Gilt nicht.","section_data":{}},{"section_key":"b","topic":"Rate","section_content":"Neue Rate."}]',
        '[{"section_key":"e","topic":"Sparplan","section_content":"Gilt nicht.","section_data":{}}]')) v(art, sec, topic, more, x, rest) LOOP
    BEGIN
      IF c.rest = '[]'::jsonb THEN PERFORM pg_temp.sv(a); PERFORM pg_temp.un('b', 'Rate'); END IF;
      FOR i IN 0 .. jsonb_array_length(c.rest) - 1 LOOP PERFORM pg_temp.sv(c.rest->i); END LOOP;
      v_want := pg_temp.snap();
      RAISE EXCEPTION USING ERRCODE = 'LA009';
    EXCEPTION WHEN SQLSTATE 'LA009' THEN NULL;
    END;
    BEGIN
      FOR i IN 0 .. jsonb_array_length(c.x) - 1 LOOP
        r := pg_temp.sv(c.x->i);
        IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [2b Vorbedingung %]: %', c.art, r; END IF;
      END LOOP;
      v_got := pg_temp.snap();
      r := pg_temp.un(c.sec, c.topic);
      IF c.more IS NOT NULL THEN
        IF ((r->>'ok')::boolean = false AND r->>'code' = 'restore_needs_more' AND r->'topics' = c.more AND pg_temp.snap() = v_got) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [2b % abgelehnt]: %', c.art, r; END IF;
        r := pg_temp.uns(jsonb_build_array(jsonb_build_object('section_key', c.sec, 'topic', c.topic, 'restore', true))
                         || (SELECT jsonb_agg(m || '{"restore": true}'::jsonb) FROM jsonb_array_elements(r->'topics') m));
      END IF;
      IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [2b %]: %', c.art, r; END IF;
      v_got := pg_temp.snap();
      IF v_got IS DISTINCT FROM v_want THEN RAISE EXCEPTION E'FAIL [2b %]\nist  %\nsoll %', c.art, v_got, v_want; END IF;
      RAISE EXCEPTION USING ERRCODE = 'LA009';
    EXCEPTION WHEN SQLSTATE 'LA009' THEN NULL;
    END;
  END LOOP;
  RAISE NOTICE 'PASS [2b verwobene Aenderungen]';

  -- ---------- 3) alles zurueckgenommen: kein Unterschied; zurueckgenommen und neu gefasst geht weiter ----------
  PERFORM pg_temp.sv(a);
  r := pg_temp.un('b','Rate');
  IF (r->>'ok')::boolean IS NOT TRUE OR (pg_temp.snap()->'changes') <> '[]'::jsonb
     OR (SELECT string_agg(text || ':' || status || ':' || (replaced_by_plan_id IS NULL), ',' ORDER BY text) FROM agent.handoff_tasks WHERE domain = '__ut__')
        <> 'Rate alt:open:true,Sparplan Haus:open:true' THEN RAISE EXCEPTION 'FAIL [3 alles zurueck]: % %', r, pg_temp.snap(); END IF;
  r := pg_temp.un('b','Rate');
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [3 noch einmal]: %', r; END IF;
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Puffer","remove":true}');
  PERFORM pg_temp.un('b','Puffer');
  r := pg_temp.sv('{"section_key":"b","topic":"Puffer","section_content":"Puffer neu"}');
  IF pg_temp.snap()->'changes' IS DISTINCT FROM '[{"kind":"changed","section_key":"b","topic":"Puffer","why":null}]'::jsonb THEN RAISE EXCEPTION 'FAIL [3 danach neu gefasst]: % %', r, pg_temp.snap()->'changes'; END IF;

  -- ---------- 4) Ablehnungen: die Liste nennt, was zurueckzunehmen ist, und damit geht es ----------
  r := pg_temp.un('b','Gibt es nicht');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'unknown_topic' AND r->'topics' = '["Puffer"]'::jsonb) IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [4 unbekannt]: %', r; END IF;
  r := pg_temp.un('b', r->'topics'->>0);
  IF (r->>'ok')::boolean IS NOT TRUE OR pg_temp.snap()->'changes' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [4 Ausweg]: %', r; END IF;
  r := pg_temp.un('b','Puffer','222');
  IF ((r->>'ok')::boolean = false AND r->>'code' = 'no_permission') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [4 Mitglied]: %', r; END IF;
  RAISE NOTICE 'PASS [3+4 alles zurueck, Ablehnungen]';

  -- ---------- 5) mehrere in einem Aufruf: die Reihenfolge zaehlt nicht ----------
  FOR c IN SELECT * FROM (VALUES
      ('neu und gestrichen', '[{"section_key":"e","topic":"Neu","section_content":"Neu statt Sparplan"},{"section_key":"e","topic":"Sparplan","remove":true}]'::jsonb,
        '[{"section_key":"e","topic":"Neu","restore":true},{"section_key":"e","topic":"Sparplan","restore":true}]'::jsonb),
      ('Zahl gewandert', '[{"section_key":"b","topic":"Auto","section_content":"Auto neu","section_data":{"trip":{"x":9}}},{"section_key":"a","topic":"Reise","section_content":"Reise kuerzer"}]',
        '[{"section_key":"b","topic":"Auto","restore":true},{"section_key":"a","topic":"Reise","restore":true}]'),
      ('Name neu vergeben', '[{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter"},{"section_key":"a","topic":"Haus","section_content":"Ferienhaus"}]',
        '[{"section_key":"a","topic":"Hauskauf","restore":true},{"section_key":"a","topic":"Haus","restore":true}]'),
      ('gestrichen, dann heisst ein anderes so', '[{"section_key":"a","topic":"Haus","remove":true},{"section_key":"a","topic":"Haus","replaces_topic":"Reise","section_content":"Reisehaus"}]',
        '[{"section_key":"a","topic":"Haus","restore":true},{"section_key":"a","topic":"Reise","restore":true}]'),
      ('alte und neue Bezeichnung desselben Themas', '[{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter"},{"section_key":"a","topic":"Hauskauf","section_content":"Haus viel spaeter"}]',
        '[{"section_key":"a","topic":"Hauskauf","restore":true},{"section_key":"a","topic":"Haus","restore":true}]')) v(art, x, u) LOOP
    FOR v_round IN 1 .. 2 LOOP
      FOR i IN 0 .. 1 LOOP
        r := pg_temp.sv(c.x->i);
        IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [5 Vorbedingung %]: %', c.art, r; END IF;
      END LOOP;
      r := pg_temp.uns(CASE WHEN v_round = 1 THEN c.u ELSE jsonb_build_array(c.u->1, c.u->0) END);
      IF (r->>'ok')::boolean IS NOT TRUE OR pg_temp.snap()->'changes' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [5 % %]: % %', c.art, v_round, r, pg_temp.snap()->'changes'; END IF;
    END LOOP;
  END LOOP;
  -- zweimal derselbe Name: das Gestrichene und das, was jetzt so heisst
  PERFORM pg_temp.sv('{"section_key":"e","topic":"Neu","section_content":"Neu statt Sparplan"}');
  PERFORM pg_temp.sv('{"section_key":"e","topic":"Sparplan","remove":true}');
  PERFORM pg_temp.sv('{"section_key":"e","topic":"Sparplan","replaces_topic":"Neu","section_content":"Neu statt Sparplan"}');
  r := pg_temp.un('e','Sparplan');
  IF r->>'code' IS DISTINCT FROM 'restore_needs_more' OR r->'topics' IS DISTINCT FROM '[{"topic":"Sparplan","section_key":"e"}]'::jsonb THEN RAISE EXCEPTION 'FAIL [5 gleicher Name]: %', r; END IF;
  r := pg_temp.uns('[{"section_key":"e","topic":"Sparplan","restore":true},{"section_key":"e","topic":"Sparplan","restore":true}]');
  IF (r->>'ok')::boolean IS NOT TRUE OR pg_temp.snap()->'changes' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [5 gleicher Name, Ausweg]: %', r; END IF;
  -- der Grund nennt die heutige Bezeichnung: das Modell sieht nur ihn
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter"}');
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Haus","section_content":"Ferienhaus"}');
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Ferienhaus","replaces_topic":"Haus","section_content":"Ferienhaus"}');
  r := pg_temp.un('a','Hauskauf');
  IF r->>'code' IS DISTINCT FROM 'restore_needs_more' OR r->>'reason' NOT LIKE '%"Ferienhaus" in a:%' THEN RAISE EXCEPTION 'FAIL [5 danach umbenannt]: %', r; END IF;
  r := pg_temp.uns('[{"section_key":"a","topic":"Hauskauf","restore":true},{"section_key":"a","topic":"Ferienhaus","restore":true}]');
  IF (r->>'ok')::boolean IS NOT TRUE OR pg_temp.snap()->'changes' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [5 danach umbenannt, Ausweg]: %', r; END IF;
  RAISE NOTICE 'PASS [5 mehrere in beiden Reihenfolgen]';

  -- ---------- 5b) ohne eigene Aenderung, aber ein anderes Thema hat seinen Punkt geklaert oder seine Zahlen uebernommen ----------
  FOR c IN SELECT * FROM (VALUES
      ('Punkt geklaert', 'Haus', 'Puffer', '{"section_key":"b","topic":"Puffer","section_content":"Puffer bei der Musterbank","resolves":[1]}'::jsonb),
      ('Zahlen uebernommen', 'Reise', 'Auto', '{"section_key":"b","topic":"Auto","section_content":"Auto neu","section_data":{"trip":{"x":9}}}')) v(art, topic, other, x) LOOP
    PERFORM pg_temp.sv(c.x);
    v_got := pg_temp.snap();
    r := pg_temp.un('a', c.topic);
    IF (r->>'code' = 'restore_needs_more' AND r->'topics' = jsonb_build_array(jsonb_build_object('section_key', 'b', 'topic', c.other)) AND pg_temp.snap() = v_got) IS NOT TRUE THEN
      RAISE EXCEPTION 'FAIL [5b %]: %', c.art, r; END IF;
    r := pg_temp.uns(jsonb_build_array(jsonb_build_object('section_key','a','topic',c.topic,'restore',true), jsonb_build_object('section_key','b','topic',c.other,'restore',true)));
    IF (r->>'ok')::boolean IS NOT TRUE OR pg_temp.snap()->'changes' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [5b % Ausweg]: % %', c.art, r, pg_temp.snap()->'changes'; END IF;
  END LOOP;
  -- soll das andere bleiben: neu gesendet ohne den geklaerten Punkt, so sagt es der Grund
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Puffer","section_content":"Puffer bei der Musterbank","resolves":[1]}');
  r := pg_temp.un('a','Haus');
  IF r->>'reason' NOT LIKE '%without that%' THEN RAISE EXCEPTION 'FAIL [5b Grund]: %', r; END IF;
  PERFORM pg_temp.uns('[{"section_key":"a","topic":"Haus","restore":true},{"section_key":"b","topic":"Puffer","restore":true}]');
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Puffer","section_content":"Puffer bei der Musterbank"}');
  IF (SELECT string_agg(x->>'topic', ',') FROM jsonb_array_elements(pg_temp.snap()->'changes') x) IS DISTINCT FROM 'Puffer' THEN RAISE EXCEPTION 'FAIL [5b bleibt]: %', pg_temp.snap()->'changes'; END IF;
  PERFORM pg_temp.un('b','Puffer');
  -- ein neues Thema unter einem Namen, den ein altes zwischendurch trug, gehoert nicht zu diesem
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Hauskauf","replaces_topic":"Haus","section_content":"Haus spaeter"}');
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Hauskauf","remove":true}');
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Haus","section_content":"Haus doch"}');
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Hauskauf","section_content":"Ganz neu"}');
  r := pg_temp.un('a','Hauskauf');
  IF (r->>'ok')::boolean IS NOT TRUE OR (SELECT string_agg(concat_ws(':', x->>'kind', x->>'topic'), ',') FROM jsonb_array_elements(pg_temp.snap()->'changes') x) IS DISTINCT FROM 'changed:Haus' THEN
    RAISE EXCEPTION 'FAIL [5b Name zwischendurch]: % %', r, pg_temp.snap()->'changes'; END IF;
  PERFORM pg_temp.un('a','Haus');
  IF pg_temp.snap()->'changes' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [5b Name zwischendurch, alles]: %', pg_temp.snap()->'changes'; END IF;
  -- im falschen Teil gesucht: die Ablehnung nennt den richtigen
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Rate","section_content":"Neue Rate."}');
  r := pg_temp.un('a','Rate');
  IF r->>'code' IS DISTINCT FROM 'unknown_topic' OR r->>'reason' NOT LIKE '%section_key b%' THEN RAISE EXCEPTION 'FAIL [5b anderer Teil]: %', r; END IF;
  -- ein Feld, das beim Speichern nicht zaehlt, zaehlt auch beim Abspielen nicht
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Reise","section_content":"Reise bald","data":{"trip":{"x":77}}}');
  r := pg_temp.un('b','Rate');
  IF (r->>'ok')::boolean IS NOT TRUE OR (pg_temp.draft()).interview_state::text LIKE '%77%' THEN RAISE EXCEPTION 'FAIL [5b fremdes Feld]: %', r; END IF;
  PERFORM pg_temp.un('a','Reise');
  RAISE NOTICE 'PASS [5b Aenderung an einem anderen Thema]';

  -- ---------- 6) was beim Vereinbaren feststand, bleibt: Termin, Vorpruefung, Zeitpunkt; Gestrichenes und Erledigtes ----------
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Reise","section_content":"Reise bald","section_data":{"trip":{"target_date":"in 3 weeks"}},
                       "handoff_tasks":[{"kind":"other","text":"Reise sparen"},{"kind":"other","text":"Reise buchen"}]}');
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Rate","section_content":"Neue Rate.","handoff_tasks":[{"kind":"other","text":"Rate neu"}]}');
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Puffer","section_content":"Puffer neu"}');
  IF (pg_temp.draft()).draft_steps->0->'data'->'trip'->>'target_date' IS DISTINCT FROM (core.fn_today() + 21)::text THEN
    RAISE EXCEPTION 'FAIL [6 Termin steht im Schritt]: %', (pg_temp.draft()).draft_steps->0; END IF;
  -- als waeren die ersten beiden Schritte drei Tage alt
  UPDATE agent.advisor_plans ap SET draft_steps = (
      SELECT jsonb_agg(CASE WHEN n = 3 THEN s ELSE s || jsonb_build_object('at', now() - interval '3 days') END
                       || CASE WHEN n = 1 THEN '{"data":{"trip":{"target_date":"2030-01-23","as_of":"2030-01-02"}},"checked":[{"wanted":{"tool":"x"},"blocked_code":null},{"wanted":null,"blocked_code":null}]}'::jsonb ELSE '{}'::jsonb END ORDER BY n)
        FROM jsonb_array_elements(ap.draft_steps) WITH ORDINALITY AS x(s, n)) WHERE ap.id = (pg_temp.draft()).id;
  UPDATE agent.handoff_tasks SET created_at = now() - interval '3 days' WHERE domain = '__ut__' AND status = 'planned';
  r := core.fn_cancel_handoff_task(jsonb_build_object('chat_id', '111', 'reason', 'dropped', 'handoff_task_id', (SELECT id FROM agent.handoff_tasks WHERE domain = '__ut__' AND text = 'Reise buchen')));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [6 Vorbedingung gestrichen]: %', r; END IF;
  UPDATE agent.handoff_tasks SET status = 'done', closed_at = now() - interval '1 day', close_reason = 'entered' WHERE domain = '__ut__' AND text = 'Rate alt';
  r := pg_temp.un('b','Puffer');
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [6 zurueck]: %', r; END IF;
  IF (pg_temp.draft()).interview_state->'a'->'data'->'trip' IS DISTINCT FROM '{"target_date":"2030-01-23","as_of":"2030-01-02"}'::jsonb THEN
    RAISE EXCEPTION 'FAIL [6 Termin wandert]: %', (pg_temp.draft()).interview_state->'a'->'data'; END IF;
  IF (SELECT string_agg(concat_ws(':', text, status, wanted->>'tool', (now() - created_at)::text), ',' ORDER BY text) FROM agent.handoff_tasks WHERE domain = '__ut__' AND text LIKE 'Reise%' OR text = 'Rate neu')
     IS DISTINCT FROM 'Rate neu:planned:3 days,Reise buchen:cancelled:3 days,Reise sparen:planned:x:3 days' THEN
    RAISE EXCEPTION 'FAIL [6 Vormerkungen]: %', (SELECT jsonb_agg(to_jsonb(h)) FROM agent.handoff_tasks h WHERE domain = '__ut__'); END IF;
  r := agent.fn_advisor_replaced_done((pg_temp.draft()).id);
  IF r->>'code' IS DISTINCT FROM 'replaced_entry_done' THEN RAISE EXCEPTION 'FAIL [6 erledigter Eintrag vergessen, ein zweiter entstuende]: %', r; END IF;
  -- neu vereinbart (neuer Schritt) entsteht der gestrichene Eintrag wieder
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Reise","section_content":"Reise bald","handoff_tasks":[{"kind":"other","text":"Reise buchen"}]}');
  IF NOT EXISTS (SELECT 1 FROM agent.handoff_tasks WHERE domain = '__ut__' AND text = 'Reise buchen' AND status = 'planned') THEN RAISE EXCEPTION 'FAIL [6 neu vereinbart]'; END IF;
  r := pg_temp.uns('[{"section_key":"a","topic":"Reise","restore":true},{"section_key":"b","topic":"Rate","restore":true}]');
  IF pg_temp.snap()->'changes' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [6 alles zurueck]: %', r; END IF;
  RAISE NOTICE 'PASS [6 fest Vereinbartes bleibt]';

  -- ---------- 7) die Nummern in resolves der uebrigen Themen gelten nach dem Zuruecknehmen fuer dieselben Punkte ----------
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Puffer","section_content":"Puffer neu","open_points":["Wo?"]}');
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Rate","section_content":"Neue Rate.","open_points":["Ab wann?"]}');
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Reise","section_content":"Reise bald","open_points":["Bis wann?"]}');
  i_old := pg_temp.pt('Ab wann?');
  r := pg_temp.uns(jsonb_build_array('{"section_key":"b","topic":"Puffer","restore":true}'::jsonb,
         jsonb_build_object('section_key','e','topic','Sparplan','section_content','x','resolves', jsonb_build_array(i_old, pg_temp.pt('Wo?'), 999)),
         jsonb_build_object('section_key','e','topic','Sparplan','section_content','x','resolves', '[kaputt')));
  IF pg_temp.pt('Ab wann?') = i_old OR r->'topics'->1->'resolves' IS DISTINCT FROM jsonb_build_array(pg_temp.pt('Ab wann?'), 999) OR r->'topics'->2->>'resolves' IS DISTINCT FROM '[kaputt' THEN
    RAISE EXCEPTION 'FAIL [7 Nummern]: % % %', i_old, pg_temp.pt('Ab wann?'), r; END IF;
  PERFORM pg_temp.uns('[{"section_key":"a","topic":"Reise","restore":true},{"section_key":"b","topic":"Rate","restore":true}]');
  -- auch ein im Entwurf schon geklaerter Punkt: zuruecknehmen und im selben Aufruf neu senden darf keinen anderen schliessen
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Puffer","section_content":"Puffer neu","open_points":["P1"]}');
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Rate","section_content":"Neue Rate.","open_points":["P2","P3"]}');
  i_old := pg_temp.pt('P2');
  PERFORM pg_temp.sv(jsonb_build_object('section_key','b','topic','Puffer','section_content','Puffer neu','resolves', jsonb_build_array(i_old)));
  r := pg_temp.uns(jsonb_build_array('{"section_key":"b","topic":"Puffer","restore":true}'::jsonb,
         jsonb_build_object('section_key','b','topic','Puffer','section_content','Puffer anders','resolves', jsonb_build_array(i_old))));
  IF r->'topics'->1->'resolves' IS DISTINCT FROM jsonb_build_array(pg_temp.pt('P2')) THEN RAISE EXCEPTION 'FAIL [7 geklaerte Nummer]: % %', pg_temp.pt('P2'), r; END IF;
  PERFORM pg_temp.un('b','Rate');
  -- bleibt er geklaert, trifft seine Nummer keinen gleichlautenden eines anderen Themas
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Rate","section_content":"Neue Rate.","open_points":["Ab wann?"]}');
  i_old := pg_temp.pt('Ab wann?');
  PERFORM pg_temp.sv(jsonb_build_object('section_key','b','topic','Rate','section_content','Neue Rate ab Mai.','resolves', jsonb_build_array(i_old)));
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Puffer","section_content":"Puffer neu","open_points":["Ab wann?"]}');
  PERFORM pg_temp.sv('{"section_key":"a","topic":"Reise","section_content":"Reise bald"}');
  r := pg_temp.uns(jsonb_build_array('{"section_key":"a","topic":"Reise","restore":true}'::jsonb,
         jsonb_build_object('section_key','b','topic','Rate','section_content','Neue Rate ab Mai.','resolves', jsonb_build_array(i_old))));
  IF r->'topics'->1->'resolves' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 gleichlautend]: % %', i_old, r; END IF;
  PERFORM pg_temp.uns('[{"section_key":"b","topic":"Rate","restore":true},{"section_key":"b","topic":"Puffer","restore":true}]');

  -- ---------- 8) Alt-Text: seine Aenderung bleibt an ihm, auch wenn ihn erst X zum Thema gemacht hat ----------
  PERFORM pg_temp.sv('{"section_key":"c","topic":"Tagesgeld","section_content":"Auf dem Tagesgeld"}');
  PERFORM pg_temp.sv(jsonb_build_object('section_key','c','topic',(SELECT t->>'topic' FROM jsonb_array_elements((pg_temp.draft()).interview_state->'c'->'topics') t WHERE t->>'was' = ''),'section_content','Text C neu'));
  r := pg_temp.un('c','Tagesgeld');
  IF (r->>'ok')::boolean IS NOT TRUE OR jsonb_path_query_array((pg_temp.draft()).interview_state, '$.c.topics[*].content') IS DISTINCT FROM '["Text C neu"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [8 Alt-Text]: % %', r, (pg_temp.draft()).interview_state->'c'; END IF;
  r := pg_temp.un('c','');
  IF (r->>'ok')::boolean IS NOT TRUE OR pg_temp.snap()->'changes' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [8 Alt-Text zurueck]: %', r; END IF;
  RAISE NOTICE 'PASS [7+8 Nummern, Alt-Text]';

  -- ---------- 9) Entwurf ohne Protokoll: bleibt ohne (ein halbes verloere Aelteres), das Zuruecknehmen sagt nichts zu ----------
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Puffer","section_content":"Puffer neu"}');
  UPDATE agent.advisor_plans SET draft_steps = NULL WHERE id = (pg_temp.draft()).id;
  PERFORM pg_temp.sv('{"section_key":"b","topic":"Rate","section_content":"Neue Rate."}');
  v_got := pg_temp.snap();
  r := pg_temp.un('b','Rate');
  IF r IS NOT NULL OR (pg_temp.draft()).draft_steps IS NOT NULL OR pg_temp.snap() IS DISTINCT FROM v_got THEN RAISE EXCEPTION 'FAIL [9 ohne Protokoll]: %', r; END IF;

  -- ---------- 10) persoenlicher Plan ohne Themen: nur der eigene Entwurf, der Abschnitt hat keine Bezeichnung ----------
  INSERT INTO core.context_scopes (context_name, scope, write_permission, package) VALUES ('__utp___planning','per_user','own_user_only','core');
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step)
  VALUES ('__utp__','__utp___planning','finance.fn_advisor_review','agent.utp_advisor','core',true);
  INSERT INTO agent.advisor_plans (domain, person_id, plan_name, status, version, interview_state)
  SELECT '__utp__', x, 'p', 'active', 1, '{"path":{"content":"Weg gilt"},"skills":{"content":"Kurs gilt"}}' FROM unnest(ARRAY['erika','max']) x;
  FOR c IN SELECT * FROM (VALUES ('111'), ('222')) v(chat) LOOP
    PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__utp__','chat_id',c.chat,'section_key','path','section_content','Weg neu','handoff_tasks','[{"kind":"other","text":"Weg eintragen"}]'::jsonb));
    PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__utp__','chat_id',c.chat,'section_key','skills','section_content','Kurs neu'));
  END LOOP;
  r := agent.fn_advisor_undo_topics('{"domain":"__utp__","chat_id":"222","topics":[{"section_key":"path","topic":"","restore":true}]}');
  IF (r->>'ok')::boolean IS NOT TRUE
     OR (SELECT string_agg(concat_ws(':', person_id, interview_state->'path'->>'content', interview_state->'skills'->>'content'), ',' ORDER BY person_id) FROM agent.advisor_plans WHERE domain = '__utp__' AND status = 'draft')
        IS DISTINCT FROM 'erika:Weg neu:Kurs neu,max:Weg gilt:Kurs neu'
     OR (SELECT string_agg(person_id, ',') FROM agent.handoff_tasks WHERE domain = '__utp__') IS DISTINCT FROM 'erika' THEN
    RAISE EXCEPTION 'FAIL [10 persoenlich]: % %', r, (SELECT jsonb_agg(interview_state) FROM agent.advisor_plans WHERE domain = '__utp__' AND status = 'draft'); END IF;
  RAISE NOTICE 'PASS [9+10 ohne Protokoll, persoenlicher Plan]';
END $$;

ROLLBACK;
