-- ============================================================
-- core.fn_chat_quiet(p_chat) (READ) — stoert eine Nachricht, die nicht eilt, gerade niemanden?
--   false, solange in den letzten general.morning_quiet_minutes eine Nachricht oder ein Knopf-Tipp aus diesem Chat kam
--   (agent.ingress_buffer, vom Dienst provisioning/kern in agent.tg_updates), dort noch etwas unbearbeitet ist (hoechstens runtime.update_keep_days alt:
--   ohne laufenden Eingang bliebe es fuer immer offen), der Bot antwortet (agent.thinking_lease) oder eine Freigabe-Karte offen ist (agent.fn_get_hitl_pending_state).
--   INVOKER unter der Host-Credential. Tests: tests/db/core/test_fn_morning_claim.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_chat_quiet(p_chat bigint)
RETURNS boolean
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN NOT EXISTS (SELECT 1 FROM agent.ingress_buffer b WHERE b.chat_id = p_chat
                        AND b.registered_at > now() - make_interval(mins => core.fn_config_require('core', 'general', 'morning_quiet_minutes')::int))
       AND NOT EXISTS (SELECT 1 FROM agent.tg_updates u WHERE u.chat_id = p_chat::text
                        AND ((u.state <> 'done' AND u.received_at > now() - make_interval(days => core.fn_config_require('core', 'runtime', 'update_keep_days')::int))
                             OR u.received_at > now() - make_interval(mins => core.fn_config_require('core', 'general', 'morning_quiet_minutes')::int)))
       AND NOT EXISTS (SELECT 1 FROM agent.thinking_lease tl WHERE tl.chat_id = p_chat AND tl.expires_at > now())
       AND agent.fn_get_hitl_pending_state(p_chat) IS NULL;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_chat_quiet(bigint) FROM public;
