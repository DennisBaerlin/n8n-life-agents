-- ============================================================
-- core.fn_advisor_reset_unsent (WRITE, Fehlerweg der Waechter-Sammel-Meldung)
--   Scheitert der Versand im Drift-Waechter-Cron, nimmt die fn die in diesem Lauf frisch gesetzten Merker zurueck
--   (core.fn_notify_resolve): der naechste Lauf meldet dieselben Punkte erneut, ein Erst-Merker macht ihn wieder zum Erstlauf.
--   Nur Quellen 'advisor:%' (andere Producer re-armen ihre Merker selbst); nur Merker im Zustand 'fired' zaehlen.
--   Eingabe jsonb: { latched?: [{source, key}] } = latched aus core.fn_advisor_alerts_cap + first_run_latched aus
--   core.fn_advisor_review_evaluate. Rueckgabe: { ok, reset:[{source,key}] }. Doppelt aufgerufen: reset = [].
--   Der Tages-Slot (core.fn_proactive_claim) bleibt belegt, wie beim Monitor-Pendant agent.fn_monitor_reset_unsent.
--   SECURITY INVOKER wie der Evaluate-Aufrufer (Haupt-RW-Cron).
--   Tests: tests/db/core/test_fn_advisor_reset_unsent.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_advisor_reset_unsent(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog
AS $$
DECLARE
    v_reset jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(DISTINCT jsonb_build_object('source', n.source, 'key', n.key)), '[]'::jsonb) INTO v_reset
      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p->'latched') = 'array' THEN p->'latched' ELSE '[]'::jsonb END) l
      JOIN core.notification_state n ON n.source = l->>'source' AND n.key = l->>'key'
     WHERE n.source LIKE 'advisor:%' AND n.state = 'fired';

    PERFORM core.fn_notify_resolve(e->>'source', e->>'key') FROM jsonb_array_elements(v_reset) e;

    RETURN jsonb_build_object('ok', true, 'reset', v_reset);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_advisor_reset_unsent(jsonb) FROM public;
