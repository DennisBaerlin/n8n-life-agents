-- ============================================================
-- agent.fn_run_saved(p) (READ-ONLY) — was ein Lauf samt Eltern- und Unter-Läufen gespeichert hat
--   Grundlage der Meldung nach einer Unterbrechung oder einem Fehler: Niemand soll eine gespeicherte Eingabe wiederholen.
--   Eingabe p: {run_id (beliebige Ebene)}. Rückgabe {ok:true, saved}. Es zählen nur Schreibvorgänge mit Karte (Schritt card), geordnet
--   nach created_at, seq: none = keiner gespeichert; all = der letzte ist gespeichert; partly = ein früherer ist gespeichert, der
--   letzte nicht. Gespeichert heißt write_finished mit ok = true zum selben ref. Unbekannter Lauf: RAISE.
--   Tests: tests/db/core/test_fn_run_write.sql
-- agent.fn_run_chain(p_run) — alle Läufe der Kette (Wurzel und alle Nachfahren) zu einem Lauf beliebiger Ebene; run_id und depth
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_chain(p_run uuid)
RETURNS TABLE (run_id uuid, depth smallint)
LANGUAGE sql STABLE AS $$
    WITH RECURSIVE up AS (
        SELECT r.run_id, r.parent_run_id FROM agent.runs r WHERE r.run_id = p_run
        UNION ALL
        SELECT r.run_id, r.parent_run_id FROM agent.runs r JOIN up ON r.run_id = up.parent_run_id
    ), down AS (
        SELECT r.run_id, r.depth FROM agent.runs r JOIN up ON r.run_id = up.run_id WHERE up.parent_run_id IS NULL
        UNION ALL
        SELECT r.run_id, r.depth FROM agent.runs r JOIN down ON r.parent_run_id = down.run_id
    )
    SELECT down.run_id, down.depth FROM down;
$$;

CREATE OR REPLACE FUNCTION agent.fn_run_saved(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_run  uuid := (p->>'run_id')::uuid;
    v_any  boolean;
    v_last boolean;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM agent.runs WHERE run_id = v_run) THEN
        RAISE EXCEPTION 'fn_run_saved: unknown run %', v_run;
    END IF;
    SELECT bool_or(c.saved), (array_agg(c.saved ORDER BY c.created_at DESC, c.seq DESC))[1]
      INTO v_any, v_last
      FROM (SELECT s.created_at, s.seq,
                   EXISTS (SELECT 1 FROM agent.run_steps w
                            WHERE w.run_id = s.run_id AND w.ref = s.ref AND w.kind = 'write_finished' AND w.ok) AS saved
              FROM agent.fn_run_chain(v_run) r JOIN agent.run_steps s ON s.run_id = r.run_id
             WHERE s.kind = 'card') c;
    RETURN jsonb_build_object('ok', true, 'saved', CASE WHEN v_last THEN 'all' WHEN v_any THEN 'partly' ELSE 'none' END);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_chain(uuid) FROM public;
REVOKE ALL ON FUNCTION agent.fn_run_saved(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_chain(uuid) FROM context_ro;
        REVOKE ALL ON FUNCTION agent.fn_run_saved(jsonb) FROM context_ro;
    END IF;
END $$;
