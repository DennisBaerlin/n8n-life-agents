-- ============================================================
-- fn_release_handoff_tasks (ATOMIC WRITE) — gibt beanspruchte Plan-Aufgaben wieder frei
--   p: { task_ids: [int, ...] } (die task_ids aus core.fn_handle_handoff_cb; fehlend/ungueltig -> released 0). working -> open; claimed_at
--   bleibt als Provenienz der Runde (core.fn_handoff_position zaehlt "k von n" stabil weiter, auch nach "ueberspringen"); andere
--   Zustaende bleiben (eine schon erledigte Aufgabe wird nie wieder offen). Rueckgabe {ok:true, released}.
--   Aufgerufen vom Dienst (Host-Rolle): wenn der Lauf hinter [Jetzt eintragen] nicht startet (ingress/callbacks/handoff.ts), und wenn ein Lauf
--   endet, ohne dass ein Folge-Lauf den naechsten Eintrag uebernimmt (ingress/deliver.ts). Frei wird dann alles, was noch in Arbeit steht;
--   fragt der Agent zurueck, bleibt der gefragte Eintrag belegt.
--   Tests: tests/db/core/test_fn_handoff_tasks.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_release_handoff_tasks(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_n int;
BEGIN
    UPDATE agent.handoff_tasks
       SET status = 'open'
     WHERE status = 'working'
       AND id IN (SELECT (e #>> '{}')::int FROM jsonb_array_elements(
                      CASE WHEN jsonb_typeof(p->'task_ids') = 'array' THEN p->'task_ids' ELSE '[]'::jsonb END) e
                  WHERE (e #>> '{}') ~ '^[0-9]{1,9}$');
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, 'released', v_n);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_release_handoff_tasks(jsonb) FROM public;
