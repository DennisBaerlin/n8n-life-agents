-- tests/db/core/test_fn_run_park.sql
-- Warten auf eine Karte und Weitermachen: agent.fn_run_park / fn_run_list_due / fn_run_claim_resume.
-- Invarianten:
--   * geparkt wird nur die ganze Kette Wurzel bis Blatt mit offener Karte; die Karte hängt am Blatt
--   * claim gibt die Wahl genau einmal heraus, samt allem, was das Weitermachen braucht (auch turn der Wurzel); offene Karte hält auf
--   * abort und Ablauf geben nie frei; eine gelöschte Karte zählt als abgelaufen
--   * list_due nennt nur Blätter, deren Karte entschieden, abgelaufen, geschlossen oder weg ist, älteste zuerst
-- Zwei gleichzeitige Übernahmen brauchen zwei Sitzungen: provisioning/kern/test/db.test.ts.
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

-- Karte zum Chat des Laufs; Tippen darf 900501.
CREATE FUNCTION pg_temp.card(p_gate text, p_stage text DEFAULT 'owner') RETURNS text LANGUAGE sql AS $$
  SELECT agent.fn_open_hitl_card(jsonb_build_object('execution_id', p_gate, 'stage', p_stage, 'approver_uid', '900501', 'origin_chat_id', '900501',
    'card_chat_id', '900501', 'choices', '["a","d"]'::jsonb, 'ttl_minutes', 10, 'resume_url', 'http://127.0.0.1:1/hitl/wake?run=x'))->>'token' $$;
CREATE FUNCTION pg_temp.run(p_parent uuid DEFAULT NULL) RETURNS uuid LANGUAGE sql AS $$
  SELECT (agent.fn_run_start(jsonb_strip_nulls(jsonb_build_object('kind', 'agent', 'name', CASE WHEN p_parent IS NULL THEN 'demo_router' ELSE 'demo_agent' END,
    'chat_id', '900501', 'task', 'Merk dir die Stelle', 'parent_run_id', p_parent, 'deliver', CASE WHEN p_parent IS NULL THEN 'telegram' END)))->>'run_id')::uuid $$;
CREATE FUNCTION pg_temp.frame(p_run uuid, p_kind text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('run_id', p_run, 'agent', 'ignoriert', 'depth', 0, 'task', 'ignoriert', 'snapshot', '{"system":"s","model":"m","iterations":2,"maxIterations":9}'::jsonb,
    'history', jsonb_build_array(jsonb_build_object('role', 'user', 'content', p_run)), 'notes', '[{"id":"toolu_0","tool":"t","input":{},"result":1,"ok":true}]'::jsonb,
    'pending', jsonb_build_object('kind', p_kind, 'tool_use_id', 'toolu_1', 'stage', 'member', 'params', '{"title":"Köchin"}'::jsonb)) $$;

DO $$
DECLARE
  r jsonb; v_root uuid; v_child uuid; v_single uuid; v_tok text; v_tok2 text; v_row agent.runs%ROWTYPE;
BEGIN
  v_root := pg_temp.run();
  UPDATE agent.runs SET turn = '{"v":1}' WHERE run_id = v_root;
  v_child := pg_temp.run(v_root);
  v_tok := pg_temp.card('g1', 'member');

  -- ---------- park: was nicht geht ----------
  BEGIN PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(pg_temp.frame(v_child, 'write'))));
    RAISE EXCEPTION 'FAIL park [Kette ohne Wurzel]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(pg_temp.frame(v_root, 'write'))));
    RAISE EXCEPTION 'FAIL park [Kette ohne offenes Kind]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(pg_temp.frame(v_child, 'agent'), pg_temp.frame(v_root, 'write'))));
    RAISE EXCEPTION 'FAIL park [verkehrte Reihenfolge]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(pg_temp.frame(v_root, 'write'), pg_temp.frame(v_child, 'write'))));
    RAISE EXCEPTION 'FAIL park [zwei Schreib-Ebenen]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_park(jsonb_build_object('token', repeat('0', 32), 'frames', jsonb_build_array(pg_temp.frame(v_root, 'agent'), pg_temp.frame(v_child, 'write'))));
    RAISE EXCEPTION 'FAIL park [ohne Karte]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', '[]'::jsonb));
    RAISE EXCEPTION 'FAIL park [ohne Ebenen]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  IF EXISTS (SELECT 1 FROM agent.runs WHERE run_id IN (v_root, v_child) AND state <> 'running') THEN RAISE EXCEPTION 'FAIL park [abgewiesen, aber geändert]'; END IF;

  -- ---------- park: zwei Ebenen ----------
  r := agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(pg_temp.frame(v_root, 'agent'), pg_temp.frame(v_child, 'write'))));
  IF r IS DISTINCT FROM jsonb_build_object('ok', true, 'run_id', v_child) THEN RAISE EXCEPTION 'FAIL park [%]', r; END IF;
  IF (SELECT count(*) FROM agent.runs WHERE run_id IN (v_root, v_child) AND state = 'waiting' AND parked_at IS NOT NULL AND task = 'Merk dir die Stelle') <> 2
     OR (SELECT card_token FROM agent.runs WHERE run_id = v_child) IS DISTINCT FROM v_tok OR (SELECT card_token FROM agent.runs WHERE run_id = v_root) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL park [Zeilen]'; END IF;
  BEGIN PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(pg_temp.frame(v_root, 'agent'), pg_temp.frame(v_child, 'write'))));
    RAISE EXCEPTION 'FAIL park [zweimal]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  RAISE NOTICE 'PASS park [nur die ganze Kette, Karte am Blatt, Auftrag unverändert]';

  -- ---------- offene Karte: nichts fällig, keine Übernahme ----------
  IF agent.fn_run_list_due('{}')->'runs' @> jsonb_build_array(jsonb_build_object('run_id', v_child)) THEN RAISE EXCEPTION 'FAIL due [offene Karte fällig]'; END IF;
  r := agent.fn_run_claim_resume(jsonb_build_object('run_id', v_child));
  IF r IS DISTINCT FROM '{"ok":false,"reason":"card_open"}'::jsonb OR (SELECT state FROM agent.runs WHERE run_id = v_child) <> 'waiting' THEN RAISE EXCEPTION 'FAIL claim [offene Karte: %]', r; END IF;
  BEGIN PERFORM agent.fn_run_claim_resume(jsonb_build_object('run_id', v_root));
    RAISE EXCEPTION 'FAIL claim [Wurzel statt Blatt]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;

  -- ---------- Tipp, dann genau eine Übernahme ----------
  PERFORM agent.fn_set_hitl_card_message(jsonb_build_object('token', v_tok, 'messages', '[{"id":71,"kind":"text","text":"Karte"}]'::jsonb));
  PERFORM agent.fn_tap_hitl_card(jsonb_build_object('data', 'hitl:' || v_tok || ':a', 'chat_id', '900501', 'chat_type', 'private'));
  IF agent.fn_run_list_due(jsonb_build_object('token', v_tok)) IS DISTINCT FROM jsonb_build_object('ok', true, 'runs', jsonb_build_array(jsonb_build_object('run_id', v_child, 'reason', 'decided')))
     OR agent.fn_run_list_due(jsonb_build_object('run_id', v_child))->'runs'->0->>'reason' IS DISTINCT FROM 'decided'
     OR agent.fn_run_list_due(jsonb_build_object('run_id', v_root))->'runs' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL due [entschieden]'; END IF;
  r := agent.fn_run_claim_resume(jsonb_build_object('run_id', v_child, 'abort', false));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR r->'card' IS DISTINCT FROM '{"outcome":"approved","choice":"a","messages":[{"id":71,"kind":"text","text":"Karte"}],"stage":"member"}'::jsonb
     OR r->>'deliver' IS DISTINCT FROM 'telegram' OR r->'turn' IS DISTINCT FROM '{"v":1}'::jsonb OR r->'sender'->>'chat_id' IS DISTINCT FROM '900501' THEN RAISE EXCEPTION 'FAIL claim [%]', r; END IF;
  IF jsonb_array_length(r->'frames') <> 2
     OR r->'frames'->0 IS DISTINCT FROM pg_temp.frame(v_root, 'agent') || '{"agent":"demo_router","depth":0,"task":"Merk dir die Stelle"}'::jsonb
     OR r->'frames'->1 IS DISTINCT FROM pg_temp.frame(v_child, 'write') || '{"agent":"demo_agent","depth":1,"task":"Merk dir die Stelle"}'::jsonb THEN RAISE EXCEPTION 'FAIL claim [Ebenen: %]', r->'frames'; END IF;
  IF (SELECT count(*) FROM agent.runs WHERE run_id IN (v_root, v_child) AND state = 'running' AND pending IS NULL) <> 2 THEN RAISE EXCEPTION 'FAIL claim [Zeilen]'; END IF;
  r := agent.fn_run_claim_resume(jsonb_build_object('run_id', v_child));
  IF r IS DISTINCT FROM '{"ok":false,"reason":"not_waiting"}'::jsonb THEN RAISE EXCEPTION 'FAIL claim [zweimal: %]', r; END IF;
  IF agent.fn_run_claim_resume(jsonb_build_object('run_id', gen_random_uuid()))->>'reason' IS DISTINCT FROM 'not_waiting' THEN RAISE EXCEPTION 'FAIL claim [unbekannt]'; END IF;
  RAISE NOTICE 'PASS claim [Wahl genau einmal, ganze Kette, Karte offen hält auf]';

  -- ---------- zweite Stufe: dieselbe Kette wartet auf eine neue Karte; abort gibt nicht frei ----------
  v_tok2 := pg_temp.card('g1', 'co');
  PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok2, 'frames', jsonb_build_array(pg_temp.frame(v_root, 'agent'), pg_temp.frame(v_child, 'write'))));
  r := agent.fn_run_claim_resume(jsonb_build_object('run_id', v_child, 'abort', true));
  IF r->'card' IS DISTINCT FROM '{"outcome":"expired","choice":null,"messages":[],"stage":"co"}'::jsonb OR (SELECT status FROM agent.hitl_cards WHERE token = v_tok2) <> 'expired' THEN RAISE EXCEPTION 'FAIL claim [abort: %]', r; END IF;

  -- ---------- Ablauf, geschlossene und gelöschte Karte; älteste zuerst ----------
  v_single := pg_temp.run();
  v_tok := pg_temp.card('g2');
  PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(pg_temp.frame(v_single, 'write'))));
  UPDATE agent.hitl_cards SET created_at = now() - interval '11 minutes', expires_at = now() - interval '1 minute' WHERE token = v_tok;
  UPDATE agent.runs SET parked_at = now() - interval '11 minutes' WHERE run_id = v_single;
  v_tok2 := pg_temp.card('g3');
  PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok2, 'frames', jsonb_build_array(pg_temp.frame(v_root, 'agent'), pg_temp.frame(v_child, 'write'))));
  PERFORM agent.fn_close_hitl_card('{"execution_id":"g3"}');
  r := agent.fn_run_list_due('{}');
  IF r->'runs' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('run_id', v_single, 'reason', 'expired'), jsonb_build_object('run_id', v_child, 'reason', 'expired'))
     OR agent.fn_run_list_due('{"limit":1}')->'runs' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('run_id', v_single, 'reason', 'expired')) THEN RAISE EXCEPTION 'FAIL due [Ablauf, Reihenfolge, limit: %]', r; END IF;
  r := agent.fn_run_claim_resume(jsonb_build_object('run_id', v_single));
  IF r->'card'->>'outcome' IS DISTINCT FROM 'expired' OR jsonb_array_length(r->'frames') <> 1 OR r->'turn' IS DISTINCT FROM 'null'::jsonb THEN RAISE EXCEPTION 'FAIL claim [Ablauf: %]', r; END IF;
  DELETE FROM agent.hitl_cards WHERE token = v_tok2;
  IF agent.fn_run_list_due('{}')->'runs' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('run_id', v_child, 'reason', 'expired')) THEN RAISE EXCEPTION 'FAIL due [gelöschte Karte]'; END IF;
  r := agent.fn_run_claim_resume(jsonb_build_object('run_id', v_child));
  IF r->'card' IS DISTINCT FROM '{"outcome":"expired","choice":null,"messages":[],"stage":"member"}'::jsonb THEN RAISE EXCEPTION 'FAIL claim [gelöschte Karte: %]', r; END IF;
  RAISE NOTICE 'PASS Ablauf [abort, abgelaufen, geschlossen, gelöscht geben nie frei]';

  -- ---------- eine Karte, ein Lauf ----------
  v_tok := pg_temp.card('g4');
  PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(pg_temp.frame(v_single, 'write'))));
  BEGIN PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(pg_temp.frame(v_root, 'agent'), pg_temp.frame(v_child, 'write'))));
    RAISE EXCEPTION 'FAIL park [zwei Läufe an einer Karte]'; EXCEPTION WHEN unique_violation THEN NULL; END;
  RAISE NOTICE 'PASS eine Karte gehört zu einem Lauf';
END $$;

ROLLBACK;
