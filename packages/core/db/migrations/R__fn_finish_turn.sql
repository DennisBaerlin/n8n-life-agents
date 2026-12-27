-- ============================================================
-- agent.fn_finish_turn(p) — die Antwort eines Laufs aus dem Eingang ist draußen
--   Eingabe p: {run_id, chat_id}. Rückgabe {ok:true}. Leert turn: Ein beendeter Lauf mit turn gilt nach einem Neustart als nicht beantwortet
--   (agent.fn_recover_updates). Offene frühere Läufe desselben Tipps (turn.earlier) bekommen vorher turn.told, sonst meldete die Rückkehr sie
--   allein. Löscht dazu die freigegebene Karten-Sperre und die Anzeige „denkt nach“ des Chats. Wiederholbar.
--   RAISE, wenn der Lauf unbekannt ist oder zu einem anderen Chat gehört.
--   Seiteneffekt: UPDATE agent.runs, DELETE agent.hitl_pending, agent.thinking_lease.
--   Tests: tests/db/core/test_fn_tg_updates.sql, tests/db/core/test_fn_run_recover.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_finish_turn(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    UPDATE agent.runs e SET turn = e.turn || '{"told":true}'
      FROM agent.runs r CROSS JOIN LATERAL jsonb_array_elements_text(r.turn->'earlier') x(id)
     WHERE r.run_id = (p->>'run_id')::uuid AND r.chat_id = p->>'chat_id' AND e.run_id = x.id::uuid AND e.turn IS NOT NULL;
    UPDATE agent.runs SET turn = NULL WHERE run_id = (p->>'run_id')::uuid AND chat_id = p->>'chat_id';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'fn_finish_turn: run % does not belong to this chat', p->>'run_id';
    END IF;
    PERFORM agent.fn_delete_hitl_pending(jsonb_build_object('chat_id', p->'chat_id'));
    PERFORM agent.fn_delete_thinking_lease(jsonb_build_object('chat_id', p->'chat_id'));
    RETURN '{"ok":true}';
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_finish_turn(jsonb) FROM public;
