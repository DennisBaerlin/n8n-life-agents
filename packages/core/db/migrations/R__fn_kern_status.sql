-- ============================================================
-- core.fn_kern_status(p) (READ-ONLY) — Stand der Zeitpläne und Läufe des Dienstes provisioning/kern für `doctor`
--   Eingabe p: {keys: [{key: <pkg>.<cron>, enable_key}, …]}, so wie /health des Dienstes sie unter cron_keys nennt: Der Schalter heißt
--     nicht immer wie der Zeitplan. enable_key null = kein Schalter, der Zeitplan läuft immer.
--   Rückgabe {ok:true, crons:[{key, last_due_at, finished_at, ok, error_code, enabled, package_active}] (in der Reihenfolge von keys),
--     failed_recent (gescheitert in den letzten failed_window_h Stunden, aus runtime.failed_window_s), running_over_1h, waiting (Zahlen)}.
--   enabled liest cron_enable.<enable_key> so, wie der Dienst es vor jedem Lauf tut (src/scheduler.ts, gateOpen): null = kein Schalter,
--   eine fehlende Einstellung zählt als aus. Nie beansprucht: Zeitpunkte und ok sind null.
--   Die Zahlen zählen Wurzeln: Eine Anfrage mit Unter-Lauf zählt einmal. Tests: tests/db/core/test_fn_kern_status.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_kern_status(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_window       int := core.fn_config_require('core', 'runtime', 'failed_window_s')::int;
    v_failed_since timestamptz := now() - make_interval(secs => v_window);
BEGIN
    IF jsonb_typeof(p->'keys') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'fn_kern_status: keys must be an array';
    END IF;
    RETURN (
        SELECT jsonb_build_object('ok', true, 'failed_window_h', round(v_window / 3600.0),
            'failed_recent', count(*) FILTER (WHERE r.state = 'failed' AND r.finished_at > v_failed_since),
            'running_over_1h', count(*) FILTER (WHERE r.state = 'running' AND r.started_at < now() - interval '1 hour'),
            'waiting', count(*) FILTER (WHERE r.state = 'waiting'))
          FROM agent.runs r WHERE r.parent_run_id IS NULL)
        || jsonb_build_object('crons', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'key', k.key, 'last_due_at', s.last_due_at, 'finished_at', s.finished_at, 'ok', s.ok, 'error_code', s.error_code,
                   'enabled', CASE
                       WHEN k.enable_key IS NULL THEN NULL
                       WHEN EXISTS (SELECT 1 FROM core.config c WHERE c.package = split_part(k.key, '.', 1) AND c.category = 'cron_enable' AND c.key = k.enable_key)
                           THEN core.fn_config_require(split_part(k.key, '.', 1), 'cron_enable', k.enable_key) = 'true'
                       ELSE false END,
                   'package_active', core.fn_package_active(split_part(k.key, '.', 1))) ORDER BY k.ord), '[]'::jsonb)
          FROM ROWS FROM (jsonb_to_recordset(p->'keys') AS (key text, enable_key text)) WITH ORDINALITY AS k(key, enable_key, ord)
          LEFT JOIN core.schedule_state s ON s.key = k.key));
END;
$$;

REVOKE ALL ON FUNCTION core.fn_kern_status(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_kern_status(jsonb) FROM context_ro;
    END IF;
END $$;
