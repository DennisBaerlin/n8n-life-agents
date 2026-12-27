-- ============================================================
-- agent.fn_run_saved(p) (READ-ONLY) — was ein Lauf samt Eltern-, Unter- und früheren Läufen desselben Tipps gespeichert hat
--   Grundlage der Meldung nach einer Unterbrechung oder einem Fehler: Niemand soll eine gespeicherte Eingabe wiederholen.
--   Eingabe p: {run_id (beliebige Ebene)}. Rückgabe {ok:true, saved}. Frühere Läufe nennt turn.earlier der Wurzel (Folge-Lauf eines Tipps).
--   Es zählen die Vorgänge mit Karte (Schritt card), geordnet nach created_at, seq: all = der letzte ist gespeichert; partly = ein
--   früherer, der letzte nicht; none = nichts. unclear = der letzte wurde vielleicht gesendet (Senden begonnen, Ausgang nicht vermerkt);
--   ebenso, wenn nichts mit Karte gespeichert ist, aber ein früherer vielleicht gesendet oder etwas ohne Karte gespeichert wurde. Der Meldungstext darf nicht mehr versprechen: all und partly sagen nichts über Wünsche ohne
--   Karte, partly gilt auch nach einem Nein des Nutzers.
--   Gespeichert heißt write_finished mit ok = true zum selben ref. Unbekannter Lauf: RAISE.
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
    v_run     uuid := (p->>'run_id')::uuid;
    v_ids     uuid[];
    v_any     boolean;
    v_last    boolean;
    v_unclear boolean;
    v_sent    boolean;
    v_plain   boolean;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM agent.runs WHERE run_id = v_run) THEN
        RAISE EXCEPTION 'fn_run_saved: unknown run %', v_run;
    END IF;
    SELECT array_agg(c.run_id) INTO v_ids FROM agent.fn_run_chain(v_run) c;
    SELECT v_ids || COALESCE(array_agg(c.run_id), '{}') INTO v_ids
      FROM agent.runs r CROSS JOIN LATERAL jsonb_array_elements_text(r.turn->'earlier') e(id) CROSS JOIN LATERAL agent.fn_run_chain(e.id::uuid) c
     WHERE r.run_id = ANY (v_ids);

    SELECT bool_or(c.saved), (array_agg(c.saved ORDER BY c.created_at DESC, c.seq DESC))[1], (array_agg(c.unclear ORDER BY c.created_at DESC, c.seq DESC))[1],
           bool_or(c.unclear)
      INTO v_any, v_last, v_unclear, v_sent
      FROM (SELECT s.created_at, s.seq,
                   EXISTS (SELECT 1 FROM agent.run_steps w
                            WHERE w.run_id = s.run_id AND w.ref = s.ref AND w.kind = 'write_finished' AND w.ok) AS saved,
                   EXISTS (SELECT 1 FROM agent.run_steps w
                            WHERE w.run_id = s.run_id AND w.ref = s.ref AND w.kind = 'write_started' AND w.content->'send' = 'true'::jsonb)
                   AND NOT EXISTS (SELECT 1 FROM agent.run_steps w
                            WHERE w.run_id = s.run_id AND w.ref = s.ref AND w.kind = 'write_finished') AS unclear
              FROM agent.run_steps s
             WHERE s.run_id = ANY (v_ids) AND s.kind = 'card') c;
    -- <ref>:a<n> ist der Nachtrag zu einem Vorgang (write_tool.ts) und gehört zu dessen Karte.
    v_plain := EXISTS (SELECT 1 FROM agent.run_steps w
                        WHERE w.run_id = ANY (v_ids) AND w.kind = 'write_finished' AND w.ok
                          AND NOT EXISTS (SELECT 1 FROM agent.run_steps s
                                           WHERE s.run_id = w.run_id AND s.kind = 'card' AND s.ref = regexp_replace(w.ref, ':a[0-9]+$', '')));
    RETURN jsonb_build_object('ok', true, 'saved', CASE WHEN v_last THEN 'all' WHEN v_unclear THEN 'unclear' WHEN v_any THEN 'partly'
                                                        WHEN v_plain OR v_sent THEN 'unclear' ELSE 'none' END);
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
