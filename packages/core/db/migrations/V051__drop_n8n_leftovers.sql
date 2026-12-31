-- ============================================================
-- V051 (core) — was nur n8n brauchte, entfernen: Eingangs-Puffer, Karten-Umzug, Störungs-Meldung, Gedächtnis-Korrektur
--   Den Eingang führt agent.tg_updates, Karten wartet der Dienst provisioning/kern selbst ab. Die Dateien dieser Funktionen sind
--   gelöscht; ohne diesen DROP blieben sie in bestehenden Datenbanken stehen.
--   agent.ingress_buffer trägt nur Flüchtiges und lag nie in der Sicherung: nichts umzusetzen.
--   Bewusst ohne CASCADE: Hängt doch noch etwas daran, bricht das Einspielen ab. Frische DB = no-op. Re-run-sicher.
-- ============================================================
DROP FUNCTION IF EXISTS agent.fn_record_ingress_message(jsonb);
DROP FUNCTION IF EXISTS agent.fn_claim_ingress_burst(jsonb);
DROP TABLE IF EXISTS agent.ingress_buffer;
DROP FUNCTION IF EXISTS agent.fn_expire_n8n_cards(jsonb);
DROP FUNCTION IF EXISTS agent.fn_get_hitl_card_choice(jsonb);
DROP FUNCTION IF EXISTS agent.fn_set_router_memory_signal(jsonb);
DROP FUNCTION IF EXISTS agent.fn_replace_memory_reply(jsonb);
DROP FUNCTION IF EXISTS agent.fn_chat_memory_cleanup();
DROP FUNCTION IF EXISTS core.fn_kern_alarm_note(jsonb);
DELETE FROM core.config WHERE package = 'core' AND category = 'runtime' AND key = 'alarm_repeat_s';
