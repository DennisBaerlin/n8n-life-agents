-- tests/db/core/test_fn_list_card.sql
-- core.fn_list_card(p) — Verteiler der Listen im Chat (docs/package-contract.md §3.13).
--   1) Owner + Partner: Handler laeuft mit {person_id}, Ergebnis + ui (Texte in der Sprache des Empfaengers) kommt zurueck;
--      Testchat (test_*) = Owner.
--   2) Kind, unbekannte chat_id, leere chat_id -> forbidden, Handler laeuft nie.
--   3) unbekannter Schluessel, Schluessel eines fremden Pakets -> unknown_list; Handler-fn fehlt -> list_unavailable.
--   4) Handler wirft -> list_failed; NULL -> handler_returned_null; falsche Form (kein v=1 / groups kein Array) ->
--      list_failed; Ablehnung des Handlers geht unveraendert durch.
--   5) Deckel: 45 Zeilen in zwei Gruppen -> 40 gezeigt, more = „und 5 weitere“, Gruppen-count bleibt voll, leere Gruppe
--      nach dem Deckel faellt weg; count/gaps unveraendert.
--   6) Frage unter der Liste: gaps.total > 0 -> card.question = core.list.gaps_question_* (Plural ueber core.fn_list_count,
--      Text in ui.t); gaps.total = 0 -> keine Frage (dann kommt nur die Liste).
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;

CREATE OR REPLACE FUNCTION core.fn_test_list_echo(p jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('ok', true, 'v', 1, 'count', 1, 'gaps', jsonb_build_object('total', 0),
           'got', p->>'person_id',
           'card', jsonb_build_object('headline', core.fn_ui_tpl('core.list.more', jsonb_build_object('n', 1)),
             'groups', jsonb_build_array(jsonb_build_object('key', 'a', 'count', 1, 'kid', false,
               'rows', jsonb_build_array(jsonb_build_object('symbol', '🔹', 'name', 'Eins'))))));
$f$;
CREATE OR REPLACE FUNCTION core.fn_test_list_boom(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN RAISE EXCEPTION 'boom'; END $f$;
CREATE OR REPLACE FUNCTION core.fn_test_list_null(p jsonb) RETURNS jsonb LANGUAGE sql AS $f$ SELECT NULL::jsonb $f$;
CREATE OR REPLACE FUNCTION core.fn_test_list_bad(p jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('ok', true, 'v', 2, 'card', jsonb_build_object('groups', '[]'::jsonb)) $f$;
CREATE OR REPLACE FUNCTION core.fn_test_list_deny(p jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('ok', false, 'code', 'forbidden', 'mark', 'handler') $f$;
CREATE OR REPLACE FUNCTION core.fn_test_list_big(p jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('ok', true, 'v', 1, 'count', 45, 'gaps', jsonb_build_object('total', 2),
           'card', jsonb_build_object('groups', jsonb_build_array(
             jsonb_build_object('key', 'a', 'count', 38, 'rows',
               (SELECT jsonb_agg(jsonb_build_object('symbol', '🔹', 'name', repeat('x', 100) || i)) FROM generate_series(1, 38) i)),
             jsonb_build_object('key', 'b', 'count', 5, 'rows',
               (SELECT jsonb_agg(jsonb_build_object('symbol', '🔹', 'name', 'b' || i)) FROM generate_series(1, 5) i)),
             jsonb_build_object('key', 'c', 'count', 2, 'rows',
               (SELECT jsonb_agg(jsonb_build_object('symbol', '🔹', 'name', 'c' || i)) FROM generate_series(1, 2) i)))));
$f$;

INSERT INTO core.package_registry (package, version, status) VALUES ('core', '0.1.0', 'active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO core.chat_lists (list_key, package, handler_fn) VALUES
  ('tl_echo', 'core', 'core.fn_test_list_echo'), ('tl_boom', 'core', 'core.fn_test_list_boom'),
  ('tl_null', 'core', 'core.fn_test_list_null'), ('tl_bad', 'core', 'core.fn_test_list_bad'),
  ('tl_deny', 'core', 'core.fn_test_list_deny'), ('tl_big', 'core', 'core.fn_test_list_big'),
  ('tl_gone', 'core', 'core.fn_no_such_list'), ('tl_other', 'finance', 'core.fn_test_list_echo');

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'list-card test fixture', NULL, 'lazy', E'## fam',
        jsonb_build_object('managed_by','agent','facts', jsonb_build_object('persons', jsonb_build_array(
          jsonb_build_object('person_id','owner','first_name','Erika','last_name','Muster',
                             'role','owner','birth_date','1980-01-01','telegram_user_id',111,'language','de','as_of','2026-06-11'),
          jsonb_build_object('person_id','partner','first_name','Hans','last_name','Muster',
                             'role','partner','birth_date','1982-01-01','telegram_user_id',222,'language','en','as_of','2026-06-11'),
          jsonb_build_object('person_id','kid','first_name','Kim','last_name','Muster',
                             'role','child','birth_date','2015-01-01','telegram_user_id',333,'as_of','2026-06-11')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;

DO $$
DECLARE r jsonb; v_n int;
BEGIN
  -- 1) Owner + Partner
  r := core.fn_list_card(jsonb_build_object('list', 'tl_echo', 'package', 'core', 'chat_id', 111));
  IF (r->>'ok') IS DISTINCT FROM 'true' OR r->>'got' IS DISTINCT FROM 'owner' THEN RAISE EXCEPTION 'FAIL [1] Owner: %', r; END IF;
  IF r->'ui'->>'lang' IS DISTINCT FROM 'de' OR NOT (r->'ui'->'t') ? 'core.list.more' OR NOT (r->'ui'->'t') ? 'core.list.details' THEN
    RAISE EXCEPTION 'FAIL [1] ui ohne Sprache/Keys: %', r->'ui';
  END IF;
  -- Bild-Karte: Vorlagen-Schluessel aus der Registry ('' = nur Text) und die Texte von Unterschrift, Knoepfen, Ankuendigung
  IF r->>'picture' IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [1] picture leer erwartet: %', r->>'picture'; END IF;
  IF NOT (r->'ui'->'t') ?& ARRAY['core.list.show_text', 'core.list.all_text', 'core.list.pictures_follow', 'core.list.caption'] THEN
    RAISE EXCEPTION 'FAIL [1] ui ohne Bild-Texte: %', r->'ui'->'t';
  END IF;
  UPDATE core.chat_lists SET picture = 'list' WHERE list_key = 'tl_echo';
  r := core.fn_list_card(jsonb_build_object('list', 'tl_echo', 'package', 'core', 'chat_id', 111));
  IF r->>'picture' IS DISTINCT FROM 'list' THEN RAISE EXCEPTION 'FAIL [1] picture list erwartet: %', r->>'picture'; END IF;
  UPDATE core.chat_lists SET picture = '' WHERE list_key = 'tl_echo';
  r := core.fn_list_card(jsonb_build_object('list', 'tl_echo', 'package', 'core', 'chat_id', '222'));
  IF r->>'got' IS DISTINCT FROM 'partner' OR r->'ui'->>'lang' IS DISTINCT FROM 'en' THEN RAISE EXCEPTION 'FAIL [1] Partner: %', r; END IF;
  -- Test-Sentinel der Agent-Harnesses (core.fn_sender_sees_household): Liste des Owners
  r := core.fn_list_card(jsonb_build_object('list', 'tl_echo', 'package', 'core', 'chat_id', 'test_tc1'));
  IF r->>'got' IS DISTINCT FROM agent.fn_owner_person_id() THEN RAISE EXCEPTION 'FAIL [1] Testchat: %', r; END IF;
  RAISE NOTICE 'PASS [1] Owner + Partner + Testchat';

  -- 2) Rolle
  FOREACH r IN ARRAY ARRAY[jsonb_build_object('chat_id', 333), jsonb_build_object('chat_id', 999),
                           jsonb_build_object('chat_id', ''), jsonb_build_object('chat_id', 'abc'), '{}'::jsonb] LOOP
    r := core.fn_list_card(r || jsonb_build_object('list', 'tl_echo', 'package', 'core'));
    IF r->>'code' IS DISTINCT FROM 'forbidden' OR r ? 'got' THEN RAISE EXCEPTION 'FAIL [2] nicht forbidden: %', r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [2] Kind/unbekannt -> forbidden';

  -- 3) Registry
  r := core.fn_list_card(jsonb_build_object('list', 'nope', 'package', 'core', 'chat_id', 111));
  IF r->>'reason' IS DISTINCT FROM 'unknown_list' THEN RAISE EXCEPTION 'FAIL [3] unbekannt: %', r; END IF;
  r := core.fn_list_card(jsonb_build_object('list', 'tl_other', 'package', 'core', 'chat_id', 111));
  IF r->>'reason' IS DISTINCT FROM 'unknown_list' THEN RAISE EXCEPTION 'FAIL [3] fremdes Paket: %', r; END IF;
  r := core.fn_list_card(jsonb_build_object('list', 'tl_gone', 'package', 'core', 'chat_id', 111));
  IF r->>'reason' IS DISTINCT FROM 'list_unavailable' THEN RAISE EXCEPTION 'FAIL [3] fn fehlt: %', r; END IF;
  RAISE NOTICE 'PASS [3] Registry';

  -- 4) Handler-Fehler
  r := core.fn_list_card(jsonb_build_object('list', 'tl_boom', 'package', 'core', 'chat_id', 111));
  IF r->>'reason' IS DISTINCT FROM 'list_failed' THEN RAISE EXCEPTION 'FAIL [4] wirft: %', r; END IF;
  r := core.fn_list_card(jsonb_build_object('list', 'tl_null', 'package', 'core', 'chat_id', 111));
  IF r->>'reason' IS DISTINCT FROM 'handler_returned_null' THEN RAISE EXCEPTION 'FAIL [4] NULL: %', r; END IF;
  r := core.fn_list_card(jsonb_build_object('list', 'tl_bad', 'package', 'core', 'chat_id', 111));
  IF r->>'reason' IS DISTINCT FROM 'list_failed' THEN RAISE EXCEPTION 'FAIL [4] Form: %', r; END IF;
  r := core.fn_list_card(jsonb_build_object('list', 'tl_deny', 'package', 'core', 'chat_id', 111));
  IF r->>'code' IS DISTINCT FROM 'forbidden' OR r->>'mark' IS DISTINCT FROM 'handler' THEN RAISE EXCEPTION 'FAIL [4] Ablehnung: %', r; END IF;
  RAISE NOTICE 'PASS [4] Handler-Fehler';

  -- 5) Deckel
  r := core.fn_list_card(jsonb_build_object('list', 'tl_big', 'package', 'core', 'chat_id', 111));
  SELECT sum(jsonb_array_length(g->'rows')) INTO v_n FROM jsonb_array_elements(r->'card'->'groups') g;
  IF v_n <> 40 THEN RAISE EXCEPTION 'FAIL [5] % statt 40 Zeilen', v_n; END IF;
  IF jsonb_array_length(r->'card'->'groups') <> 2 THEN RAISE EXCEPTION 'FAIL [5] leere Gruppe nicht weg: %', r->'card'->'groups'; END IF;
  IF (r->'card'->'groups'->1->>'count')::int <> 5 OR jsonb_array_length(r->'card'->'groups'->1->'rows') <> 2 THEN
    RAISE EXCEPTION 'FAIL [5] Gruppe b: %', r->'card'->'groups'->1;
  END IF;
  IF r->'card'->'more'->>'value' IS DISTINCT FROM 'core.list.more' OR (r->'card'->'more'->'params'->'n'->>'value')::int <> 5 THEN
    RAISE EXCEPTION 'FAIL [5] more: %', r->'card'->'more';
  END IF;
  IF (r->>'count')::int <> 45 OR (r->'gaps'->>'total')::int <> 2 THEN RAISE EXCEPTION 'FAIL [5] count/gaps: %', r; END IF;
  RAISE NOTICE 'PASS [5] Deckel 40';

  -- 6) Frage unter der Liste
  IF r->'card'->'question'->>'value' IS DISTINCT FROM 'core.list.gaps_question_other'
     OR (r->'card'->'question'->'params'->'n'->>'value')::int <> 2
     OR NOT (r->'ui'->'t') ? 'core.list.gaps_question_other'
     OR r->'card'->'picture_question'->>'value' IS DISTINCT FROM 'core.list.picture_gaps_other'
     OR r->'card'->'picture_question'->'params'->'title' IS DISTINCT FROM COALESCE(r->'card'->'title', 'null'::jsonb)
     OR NOT (r->'ui'->'t') ? 'core.list.picture_gaps_other' THEN
    RAISE EXCEPTION 'FAIL [6] Frage bei Luecken: %', r->'card'->'question';
  END IF;
  r := core.fn_list_card(jsonb_build_object('list', 'tl_echo', 'package', 'core', 'chat_id', 111));
  IF r->'card' ? 'question' THEN RAISE EXCEPTION 'FAIL [6] Frage ohne Luecken: %', r->'card'->'question'; END IF;
  RAISE NOTICE 'PASS [6] Frage unter der Liste';
END $$;
ROLLBACK;
