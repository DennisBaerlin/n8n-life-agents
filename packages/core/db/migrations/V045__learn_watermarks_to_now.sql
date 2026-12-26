-- ============================================================
-- V045 (core) — Lesemarken des Lern-Zeitplans auf den heutigen Stand
--   core.fn_collect_chat_since las die Nachrichten bis hier am falschen Ort und fand nie eine. Mit der Korrektur ginge sonst beim
--   ersten Lauf die ganze alte Historie ans Lern-Modell; gelernt wird ab jetzt. Ohne Bedingung auf vorhandene Marken: Ihr Fehlen
--   beweist nicht, dass der Zeitplan aus war (ohne Treffer entsteht keine). Eine hoehere Marke bleibt. Frische Installation: keine Tabelle.
--   Bewusst hier (einmalig) und nicht in der fn: dort verschluckte es jedes kuenftige erste Gespraech eines neuen Agenten.
--   Re-run-sicher. Test: tests/db/core/test_learn_watermarks_upgrade.sql
-- ============================================================
DO $$
DECLARE
    v_tbl text;
    v_max bigint;
BEGIN
    FOR v_tbl IN
        SELECT t.tablename FROM pg_catalog.pg_tables t
         WHERE t.schemaname = 'agent' AND t.tablename LIKE '%\_chat\_memory' ESCAPE '\'
           AND t.tablename <> 'orchestrator_chat_memory'
    LOOP
        EXECUTE format('SELECT COALESCE(max(id), 0) FROM agent.%I', v_tbl) INTO v_max;
        INSERT INTO agent.guide_learn_watermark AS w (agent_name, last_seen_id)
        VALUES (left(v_tbl, length(v_tbl) - length('_chat_memory')), v_max)
        ON CONFLICT ON CONSTRAINT guide_learn_watermark_pkey
        DO UPDATE SET last_seen_id = GREATEST(w.last_seen_id, EXCLUDED.last_seen_id);
    END LOOP;
END $$;
