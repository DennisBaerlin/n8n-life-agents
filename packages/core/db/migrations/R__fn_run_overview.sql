-- ============================================================
-- agent.fn_run_overview(p) (READ-ONLY) — Läufe des Dienstes provisioning/kern für `lifeagents runs`
--   Eingabe p: {limit? (1..200, Standard 20), errors? (nur gescheiterte), run_id? (ein Lauf mit Schritten), content? (Texte dazu)}.
--   Rückgabe Liste, neueste zuerst: {ok:true, runs:[{run_id, kind, name, state, error_code, started_at, finished_at, ms, steps (Zahl),
--     parent_run_id}]}. Mit run_id: {ok:true, run:{…, task?, output?}, steps:[{seq, kind, name, ok, code, ms, input_tokens, output_tokens,
--     content?}]} | {ok:false, error:'unknown_run'} (auch bei einer Kennung, die keine UUID ist).
--   Ein fertiger Zeitplan-Lauf steht nicht in der Liste, nur unter seiner run_id: core.llm_probe allein füllte sie sonst alle 40 Minuten.
--   task, output und content nur mit content = true; nach runtime.run_content_days sind sie leer.
--   Tests: tests/db/core/test_fn_run_overview.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_overview(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_one     uuid;
    v_content boolean := COALESCE((p->>'content')::boolean, false);
    v_runs    jsonb;
BEGIN
    IF p->>'run_id' IS NOT NULL THEN
        IF pg_input_is_valid(p->>'run_id', 'uuid') THEN
            v_one := (p->>'run_id')::uuid;
        END IF;
        IF NOT EXISTS (SELECT 1 FROM agent.runs WHERE run_id = v_one) THEN
            RETURN jsonb_build_object('ok', false, 'error', 'unknown_run');
        END IF;
    END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'run_id', r.run_id, 'kind', r.kind, 'name', r.name, 'state', r.state, 'error_code', r.error_code,
               'started_at', r.started_at, 'finished_at', r.finished_at,
               'ms', round(extract(epoch FROM r.finished_at - r.started_at) * 1000), 'steps', r.last_seq, 'parent_run_id', r.parent_run_id)
               || CASE WHEN v_one IS NOT NULL AND v_content THEN jsonb_build_object('task', r.task, 'output', r.output) ELSE '{}'::jsonb END
               ORDER BY r.started_at DESC, r.run_id), '[]'::jsonb)
      INTO v_runs
      FROM (SELECT * FROM agent.runs
             WHERE (v_one IS NULL OR run_id = v_one)
               AND (state = 'failed' OR v_one IS NOT NULL OR NOT COALESCE((p->>'errors')::boolean, false))
               AND (v_one IS NOT NULL OR kind <> 'cron' OR state <> 'done')
             ORDER BY started_at DESC, run_id
             LIMIT LEAST(GREATEST(COALESCE((p->>'limit')::int, 20), 1), 200)) r;
    IF v_one IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'runs', v_runs);
    END IF;
    RETURN jsonb_build_object('ok', true, 'run', v_runs->0, 'steps', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'seq', s.seq, 'kind', s.kind, 'name', s.name, 'ok', s.ok, 'code', s.code, 'ms', s.ms,
                   'input_tokens', s.input_tokens, 'output_tokens', s.output_tokens)
                   || CASE WHEN v_content THEN jsonb_build_object('content', s.content) ELSE '{}'::jsonb END ORDER BY s.seq), '[]'::jsonb)
          FROM agent.run_steps s WHERE s.run_id = v_one));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_overview(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_overview(jsonb) FROM context_ro;
    END IF;
END $$;
