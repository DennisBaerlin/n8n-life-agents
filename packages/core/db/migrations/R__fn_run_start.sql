-- ============================================================
-- agent.fn_run_start(p) — Lauf des Dienstes provisioning/kern anlegen
--   Eingabe p: {kind (agent|cron), name, chat_id (Pflicht bei agent), task?, parent_run_id?, deliver? (telegram|poll, Standard poll)}.
--   Rückgabe {ok:true, run_id, depth, sender:{chat_id, person_id, role, is_owner, lang}} | {ok:false, reason:'max_call_depth'}.
--   depth = Eltern-Lauf + 1; ab 2 abgelehnt (ein Fach-Agent ruft keinen weiteren Agenten). Der Eltern-Lauf muss running sein und
--   denselben chat_id haben, sonst RAISE (Bau-Fehler). Ein zweiter offener Unter-Lauf scheitert am Index runs_one_open_child.
--   sender kommt aus agent.fn_run_sender, nie aus der Anfrage; bei einem Zeitplan null.
--   Seiteneffekt: INSERT agent.runs, sperrt die Zeile des Eltern-Laufs.
--   Tests: tests/db/core/test_fn_run_lifecycle.sql
-- agent.fn_run_sender(p_chat) — Absender eines Laufs: Person, Rolle, Owner ja/nein, Sprache fester Texte
--   Unbekannter Chat und Test-Sentinel (test_*): person_id und role null, is_owner false, Sprache des Owners. NULL -> NULL.
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_sender(p_chat text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_who jsonb := '{}'::jsonb;
BEGIN
    IF p_chat IS NULL THEN
        RETURN NULL;
    END IF;
    IF p_chat ~ '^[0-9]{1,18}$' THEN
        v_who := agent.fn_resolve_sender(p_chat::bigint);
    END IF;
    RETURN jsonb_build_object(
        'chat_id', p_chat,
        'person_id', v_who->>'person_id',
        'role', v_who->>'role',
        'is_owner', COALESCE(v_who->>'role' = 'owner', false),
        'lang', agent.fn_person_lang(v_who->>'person_id')->>'lang');
END;
$$;

CREATE OR REPLACE FUNCTION agent.fn_run_start(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_kind   text := p->>'kind';
    v_chat   text := p->>'chat_id';
    v_parent uuid := NULLIF(p->>'parent_run_id', '')::uuid;
    v_up     agent.runs%ROWTYPE;
    v_depth  int := 0;
    v_sender jsonb;
    v_id     uuid;
BEGIN
    IF v_kind IS NULL OR p->>'name' IS NULL THEN
        RAISE EXCEPTION 'fn_run_start: kind and name are required';
    END IF;
    IF v_parent IS NOT NULL THEN
        SELECT * INTO v_up FROM agent.runs WHERE run_id = v_parent FOR UPDATE;
        IF NOT FOUND OR v_up.state <> 'running' OR v_up.chat_id IS DISTINCT FROM v_chat THEN
            RAISE EXCEPTION 'fn_run_start: parent run % must be running and belong to the same chat', v_parent;
        END IF;
        v_depth := v_up.depth + 1;
        IF v_depth > 1 THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'max_call_depth');
        END IF;
    END IF;

    v_sender := agent.fn_run_sender(v_chat);
    INSERT INTO agent.runs (kind, name, parent_run_id, depth, chat_id, person_id, deliver, task)
    VALUES (v_kind, p->>'name', v_parent, v_depth, v_chat, v_sender->>'person_id', COALESCE(p->>'deliver', 'poll'), p->>'task')
    RETURNING run_id INTO v_id;
    RETURN jsonb_build_object('ok', true, 'run_id', v_id, 'depth', v_depth, 'sender', v_sender);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_sender(text) FROM public;
REVOKE ALL ON FUNCTION agent.fn_run_start(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_sender(text) FROM context_ro;
        REVOKE ALL ON FUNCTION agent.fn_run_start(jsonb) FROM context_ro;
    END IF;
END $$;
