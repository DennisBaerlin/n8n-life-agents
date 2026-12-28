-- ============================================================
-- agent.fn_run_start(p) — Lauf des Dienstes provisioning/kern anlegen
--   Eingabe p: {kind (agent|cron), name, chat_id (Pflicht bei agent), task?, parent_run_id?, deliver? (telegram|poll, Standard poll),
--     run_id? (Kennung vom Aufrufer, macht den Start wiederholbar), turn? (Objekt; nur Wurzel mit deliver telegram),
--     update_id? (führende Nachricht aus agent.tg_updates, nur an einer Wurzel)}.
--   Rückgabe {ok:true, run_id, depth, sender:{chat_id, person_id, role, is_owner, lang}, existing, fresh}
--     | {ok:false, reason:'max_call_depth'|'run_id_conflict'}.
--   Gibt es die eigene Kennung schon mit demselben Auftrag (kind, name, chat_id, task, deliver, ohne Eltern-Lauf), entsteht keine zweite
--   Zeile: existing true, fresh = läuft und hat noch keinen Schritt. Jeder andere Auftrag unter dieser Kennung: run_id_conflict.
--   update_id verknüpft Nachricht und Lauf in derselben Transaktion, und nur, wenn die Zeile neu entsteht: Danach wird die Nachricht nie
--   wiederholt. RAISE, wenn sie nicht in Arbeit ist oder schon einen Lauf hat; Folge-Läufe derselben Nachricht starten ohne update_id.
--   depth = Eltern-Lauf + 1; ab 2 abgelehnt (ein Fach-Agent ruft keinen weiteren Agenten). Der Eltern-Lauf muss running sein und
--   denselben chat_id haben, sonst RAISE (Bau-Fehler). Ein zweiter offener Unter-Lauf scheitert am Index runs_one_open_child.
--   sender kommt aus agent.fn_run_sender, nie aus der Anfrage; bei einem Zeitplan null.
--   Seiteneffekt: INSERT agent.runs, UPDATE agent.tg_updates, sperrt die Zeile des Eltern-Laufs.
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
    v_old    agent.runs%ROWTYPE;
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
    INSERT INTO agent.runs (run_id, kind, name, parent_run_id, depth, chat_id, person_id, deliver, task, turn)
    VALUES (COALESCE((p->>'run_id')::uuid, gen_random_uuid()), v_kind, p->>'name', v_parent, v_depth, v_chat, v_sender->>'person_id',
            COALESCE(p->>'deliver', 'poll'), p->>'task', NULLIF(p->'turn', 'null'))
    ON CONFLICT (run_id) DO NOTHING RETURNING run_id INTO v_id;
    IF v_id IS NULL THEN  -- nur mit eigener Kennung möglich
        SELECT * INTO v_old FROM agent.runs WHERE run_id = (p->>'run_id')::uuid;
        IF v_parent IS NULL AND v_old.parent_run_id IS NULL AND (v_old.kind, v_old.name, v_old.chat_id, v_old.task, v_old.deliver)
           IS NOT DISTINCT FROM (v_kind, p->>'name', v_chat, p->>'task', COALESCE(p->>'deliver', 'poll')) THEN
            RETURN jsonb_build_object('ok', true, 'existing', true, 'fresh', v_old.state = 'running' AND v_old.last_seq = 0,
                                      'run_id', v_old.run_id, 'depth', v_old.depth, 'sender', v_sender);
        END IF;
        RETURN jsonb_build_object('ok', false, 'reason', 'run_id_conflict');
    END IF;
    IF p->>'update_id' IS NOT NULL THEN
        UPDATE agent.tg_updates SET run_id = v_id
         WHERE update_id = (p->>'update_id')::bigint AND lead_id = update_id AND state = 'working' AND run_id IS NULL AND v_parent IS NULL;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'fn_run_start: update % is not in work or already has a run', p->>'update_id';
        END IF;
    END IF;
    RETURN jsonb_build_object('ok', true, 'existing', false, 'fresh', true, 'run_id', v_id, 'depth', v_depth, 'sender', v_sender);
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
