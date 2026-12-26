-- ============================================================
-- fn_remove_context_note (ATOMIC WRITE) — Undo einer gelernten Notiz (learn:undo)
--   Entfernt die zu einem approved note-Kandidaten gehoerende "## Gelernt"-Zeile aus dem Ziel-Kontext
--   (allowlist-geguardet) und setzt den Kandidaten auf 'rejected' -> HITL-Reversibilitaet des
--   Prosa-Schreibpfads. Trifft genau die Zeile, die core.fn_append_context_note geschrieben hat ('- <Notiz> (gelernt am <Datum> aus
--   Chat)', Leerraum normiert wie dort), hoechstens eine und bei gleichen die neueste (oberste): eine laengere Notiz mit
--   demselben Wortlaut bleibt stehen.
--   owner_only-Backstop. Gelesene p-Keys: { candidate_id (Pflicht), chat_id (fehlt/nicht numerisch -> Pass-Through wie
--   agent.fn_sender_is_member) }. INVOKER, search_path-Pin + REVOKE.
--   Rueckgabe: {ok:true, context_name, removed (bool)} | {ok:false, reason: owner_only | 'candidate_id required' |
--   'candidate not found' | 'candidate is not a note' | 'candidate is <status> (only approved notes are undoable)' |
--   'context "<name>" is not note-appendable'}.
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_remove_context_note(p jsonb)
RETURNS jsonb LANGUAGE plpgsql
SET search_path = pg_catalog, agent, core
AS $$
DECLARE
    v_cid     bigint := NULLIF(p->>'candidate_id', '')::bigint;
    v_ctx     text;
    v_val     text;
    v_kind    text;
    v_status  text;
    v_norm    text;
    v_content text;
    v_lines   text[];
    v_hit     int;
BEGIN
    IF agent.fn_sender_is_member(p->>'chat_id') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'owner_only');
    END IF;
    IF v_cid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'candidate_id required');
    END IF;
    SELECT context_name, proposed_value, target_kind, status
      INTO v_ctx, v_val, v_kind, v_status
    FROM agent.guide_learn_candidates WHERE id = v_cid FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'candidate not found');
    END IF;
    IF v_kind <> 'note' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'candidate is not a note');
    END IF;
    IF v_status <> 'approved' THEN
        RETURN jsonb_build_object('ok', false, 'reason', format('candidate is %s (only approved notes are undoable)', v_status));
    END IF;
    IF NOT core.fn_note_context_allowed(v_ctx) THEN
        RETURN jsonb_build_object('ok', false, 'reason', format('context "%s" is not note-appendable', v_ctx));
    END IF;

    v_norm := regexp_replace(btrim(v_val), '\s+', ' ', 'g');

    SELECT content INTO v_content FROM agent.core_contexts WHERE name = v_ctx FOR UPDATE;
    v_lines := string_to_array(COALESCE(v_content, ''), E'\n');
    SELECT min(t.ord) INTO v_hit
    FROM unnest(v_lines) WITH ORDINALITY AS t(ln, ord)
    WHERE (regexp_match(t.ln, '^- (.*) \(gelernt am \d{4}-\d{2}-\d{2} aus Chat\)\s*$'))[1] = v_norm;

    IF v_hit IS NOT NULL THEN
        v_content := array_to_string(v_lines[:v_hit - 1] || v_lines[v_hit + 1:], E'\n');
    END IF;

    UPDATE agent.core_contexts SET content = v_content WHERE name = v_ctx AND v_hit IS NOT NULL;
    UPDATE agent.guide_learn_candidates SET status = 'rejected', rejected_at = now() WHERE id = v_cid;

    RETURN jsonb_build_object('ok', true, 'context_name', v_ctx, 'removed', v_hit IS NOT NULL);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_remove_context_note(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN REVOKE ALL ON FUNCTION core.fn_remove_context_note(jsonb) FROM context_ro; END IF;
END $$;
