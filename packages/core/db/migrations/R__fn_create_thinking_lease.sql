-- ============================================================
-- fn_create_thinking_lease ("Bot denkt nach"-Schalter)
--   Der Dienst (provisioning/kern/src/ingress/thinking.ts) ruft sie im privaten Chat, bevor er die Anzeige startet (Nachricht
--   an die KI, Sprachnachricht, Befehl oder Tipp, der einen Agenten startet): Zeile (execution_id, chat_id) mit
--   expires_at = now() + ttl. Je Chat ein Schalter (Telegram zeigt je Chat eine Blase): andere Schalter des Chats
--   werden geloescht — auch der liegengebliebene eines abgebrochenen Laufs (nach einem Absturz raeumt ihn sonst niemand weg);
--   deren Schleife endet beim naechsten Claim ('stop'). Raeumt ausserdem Abgelaufene weg. Erneutes Anlegen derselben
--   execution_id = Upsert. Nicht-numerische chat_id (Test-Sentinel) -> keine Zeile.
--   Fehlende execution_id/ttl_minutes = Bau-Fehler des Aufrufers -> RAISE (nicht nutzerkorrigierbar).
--   Eingabe p: { chat_id, execution_id, ttl_minutes }
--   Rueckgabe: {ok:true, expires_at} | {ok:false, reason}; reason = "chat_id must be numeric".
--   Seiteneffekt: DELETE abgelaufener/fremder Schalter des Chats, UPSERT agent.thinking_lease.
--   Tests: tests/db/core/test_fn_thinking_lease.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_create_thinking_lease(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_exec text := NULLIF(trim(p->>'execution_id'), '');
    v_ttl  int;
    v_chat bigint;
    v_exp  timestamptz;
BEGIN
    IF v_exec IS NULL THEN
        RAISE EXCEPTION 'fn_create_thinking_lease: execution_id is required';
    END IF;
    v_ttl := NULLIF(p->>'ttl_minutes', '')::int;
    IF v_ttl IS NULL OR v_ttl <= 0 THEN
        RAISE EXCEPTION 'fn_create_thinking_lease: ttl_minutes must be a positive integer';
    END IF;
    IF COALESCE(p->>'chat_id', '') !~ '^-?[0-9]+$' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'chat_id must be numeric');
    END IF;
    v_chat := (p->>'chat_id')::bigint;

    DELETE FROM agent.thinking_lease
     WHERE expires_at <= now() OR (chat_id = v_chat AND execution_id <> v_exec);

    INSERT INTO agent.thinking_lease (execution_id, chat_id, expires_at)
    VALUES (v_exec, v_chat, now() + make_interval(mins => v_ttl))
    ON CONFLICT (execution_id) DO UPDATE
        SET chat_id = EXCLUDED.chat_id, opened_at = now(), expires_at = EXCLUDED.expires_at, drafting_until = NULL
    RETURNING expires_at INTO v_exp;

    RETURN jsonb_build_object('ok', true, 'expires_at', v_exp);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_create_thinking_lease(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_create_thinking_lease(JSONB) FROM context_ro;
    END IF;
END $$;
