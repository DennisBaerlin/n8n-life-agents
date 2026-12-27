-- ============================================================
-- core.fn_chat_prompt_recall_id(p_id) (WRITE) — genau diese wartende Frage erneut zeigen (Tipp auf einen Eintrag von „Was ist offen?“)
--   Schwester von core.fn_chat_prompt_recall(chat, agent): die Zeile wird offen, jede andere offene Karte des Chats pausiert, die Pause der
--   Schlussuebersicht ihres Stapels endet. payload.recall_due merkt den Versand vor; core.fn_next_chat_prompt schickt die Zeile beim
--   naechsten Aufruf und nimmt die Marke weg (nach 5 Minuten verfaellt sie). sent_at bleibt stehen: ohne sent_at gaelte eine alte
--   Paket-Meldung als verloren (core.fn_chat_prompt_lost).
--   Der Aufrufer hat geprueft, dass die Frage der tippenden Person gehoert (core.fn_open_items).
--   RUECKGABE: 'due' (kommt gleich) | 'soon' (sie ist die offene Karte und wurde vor weniger als 30 Sekunden zurueckgeholt, nicht erneut
--     senden; scheitert das Senden, nimmt core.fn_chat_prompt_sent recalled_at weg, dann geht es sofort wieder) | NULL (nicht mehr offen).
--   Tests: tests/db/core/test_fn_open_items.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_chat_prompt_recall_id(p_id bigint)
RETURNS text
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_row agent.chat_prompts%ROWTYPE;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('chat_prompt:' || c.chat_id)) FROM agent.chat_prompts c WHERE c.id = p_id;
    SELECT * INTO v_row FROM agent.chat_prompts WHERE id = p_id AND status IN ('open', 'queued') FOR UPDATE;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF v_row.status = 'open' AND (v_row.payload->>'recalled_at')::timestamptz > clock_timestamp() - interval '30 seconds' THEN
        RETURN 'soon';
    END IF;
    UPDATE agent.chat_prompts o SET payload = o.payload || jsonb_build_object('resumed_at', clock_timestamp())
     WHERE o.chat_id = v_row.chat_id AND o.batch_id = v_row.batch_id AND o.status = 'answered' AND o.answer_key = 'pause'
       AND o.payload->>'role' = 'overview' AND NOT o.payload ? 'resumed_at';
    PERFORM core.fn_chat_prompt_pause(c.id) FROM agent.chat_prompts c
      WHERE c.chat_id = v_row.chat_id AND c.status = 'open' AND c.id <> p_id;
    PERFORM core.fn_chat_prompt_resume(p_id);
    UPDATE agent.chat_prompts
       SET status = 'open', payload = payload || jsonb_build_object('recalled_at', clock_timestamp(), 'recall_due', true)
     WHERE id = p_id;
    RETURN 'due';
END;
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_recall_id(bigint) FROM public;
