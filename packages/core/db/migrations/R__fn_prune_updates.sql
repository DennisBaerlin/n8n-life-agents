-- ============================================================
-- agent.fn_prune_updates(p) — erledigte Zeilen des Eingangs löschen
--   Eingabe p: {}. Rückgabe {ok:true, deleted}. Löscht aus agent.tg_updates, was länger als runtime.update_keep_days erledigt ist; Offenes nie.
--   Die Frist liegt unter einer Woche: Danach vergibt Telegram Kennungen neu, eine alte Zeile verschluckte dann eine neue Nachricht.
--   Seiteneffekt: DELETE agent.tg_updates.
--   Tests: tests/db/core/test_fn_tg_updates.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_prune_updates(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_n int;
BEGIN
    DELETE FROM agent.tg_updates
     WHERE state = 'done' AND finished_at < now() - make_interval(days => core.fn_config_require('core', 'runtime', 'update_keep_days')::int);
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, 'deleted', v_n);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_prune_updates(jsonb) FROM public;
