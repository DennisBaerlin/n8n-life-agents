-- ============================================================
-- agent.fn_close_hitl_card(p) — Bestaetigungskarte schliessen; die einzige Stelle, aus der die Entscheidung kommt (Leser: agent.fn_run_claim_resume)
--   {token}: schliesst atomar und liefert die Wahl genau einmal. Ohne vermerkte Wahl (Ablauf) ist das
--   Ergebnis expired; ein zweites Schliessen liefert immer expired (eine Bestaetigung, ein Write). Ein Tipp danach findet keine offene
--   Karte mehr. {execution_id}: schliesst alle Karten dieser Kennung nach einem gescheiterten Lauf (agent.fn_run_finish) und gibt nie etwas frei.
--   Rueckgabe {token}: {ok:true, choice, outcome: approved|adjust|declined|expired, messages (zum Markieren, agent.fn_set_hitl_card_message)}; {execution_id}: {ok:true, closed (Anzahl)}.
--   Seiteneffekt: UPDATE agent.hitl_cards; der Karten-Inhalt wird dabei geleert (nach dem Schliessen braucht ihn niemand mehr). SECURITY DEFINER.
--   Tests: tests/db/core/test_fn_hitl_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_close_hitl_card(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_choice text;
    v_msgs   jsonb;
    v_n      int;
BEGIN
    IF NOT p ? 'token' THEN
        UPDATE agent.hitl_cards
           SET status = CASE WHEN choice IS NULL THEN 'expired' ELSE 'closed' END, closed_at = now(),
               picture = NULL, caption = NULL, card_parts = '{}', buttons = '[]', messages = '[]'
         WHERE status IN ('open', 'decided') AND execution_id = NULLIF(p->>'execution_id', '');
        GET DIAGNOSTICS v_n = ROW_COUNT;
        RETURN jsonb_build_object('ok', true, 'closed', v_n);
    END IF;
    SELECT choice, messages INTO v_choice, v_msgs FROM agent.hitl_cards
     WHERE status IN ('open', 'decided') AND token = p->>'token' FOR UPDATE;
    UPDATE agent.hitl_cards
       SET status = CASE WHEN choice IS NULL THEN 'expired' ELSE 'closed' END, closed_at = now(),
           picture = NULL, caption = NULL, card_parts = '{}', buttons = '[]', messages = '[]'
     WHERE status IN ('open', 'decided') AND token = p->>'token';
    RETURN jsonb_build_object('ok', true, 'choice', v_choice, 'messages', COALESCE(v_msgs, '[]'::jsonb),
        'outcome', CASE v_choice WHEN 'a' THEN 'approved' WHEN 'e' THEN 'adjust' WHEN 'd' THEN 'declined' ELSE 'expired' END);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_close_hitl_card(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_close_hitl_card(JSONB) FROM context_ro;
    END IF;
END $$;
