-- ============================================================
-- fn_update_request_finish (ATOMIC WRITE) — Ergebnis eines Update-Auftrags festhalten
--   Der root-Runner haelt das Ergebnis eines uebernommenen Auftrags fest (aus der Ergebnis-Datei von provision.sh
--   bzw. aus seinen eigenen Vor-Pruefungen). Nur ein uebernommener, offener Auftrag laesst sich abschliessen.
--   stage/reason_code nur als feste Codes ([a-z][a-z0-9_], z. B. master_image), sonst NULL; detail auf 500 Zeichen
--   gekuerzt (nur Anzeige im Owner-Chat, nie in Links).
--   report (Objekt) markiert die Meldung als faellig (report_state='due', core.fn_update_report_due); ohne den Key bleibt
--   report_state NULL, damit ein Runner ohne Merker, der selbst meldet, nicht zusaetzlich nachgesendet wird.
--   p: {id, outcome, stage?, reason_code?, changed?, detail?, report?:{log?, backup?, missing?, failed?, latest?}}
--   Rueckgabe: {ok:true, id, outcome} | {ok:false, reason:'invalid'|'invalid_outcome'|'not_open'}. Nie RAISE.
--   INVOKER (root ueber pg_su_psql, Postgres-Container). Tests: tests/db/core/test_fn_update_requests.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_update_request_finish(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_id      bigint;
    v_outcome text := p->>'outcome';
    v_done    bigint;
BEGIN
    BEGIN
        v_id := (p->>'id')::bigint;
    EXCEPTION WHEN OTHERS THEN
        v_id := NULL;
    END;
    IF v_id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid');
    END IF;
    IF v_outcome IS NULL OR v_outcome NOT IN ('succeeded', 'partial', 'held', 'failed', 'interrupted',
                                              'already_current', 'superseded') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid_outcome');
    END IF;

    UPDATE core.update_requests
       SET finished_at = now(),
           outcome     = v_outcome,
           stage       = CASE WHEN COALESCE(p->>'stage', '') ~ '^[a-z][a-z0-9_]{0,39}$' THEN p->>'stage' END,
           reason_code = CASE WHEN COALESCE(p->>'reason_code', '') ~ '^[a-z][a-z0-9_]{0,39}$' THEN p->>'reason_code' END,
           changed     = CASE p->'changed' WHEN 'true'::jsonb THEN true WHEN 'false'::jsonb THEN false END,
           detail      = NULLIF(left(btrim(COALESCE(p->>'detail', '')), 500), ''),
           report_state  = CASE WHEN jsonb_typeof(p->'report') = 'object' THEN 'due' END,
           report_params = CASE WHEN jsonb_typeof(p->'report') = 'object' THEN p->'report' END
     WHERE id = v_id AND claimed_at IS NOT NULL AND finished_at IS NULL
    RETURNING id INTO v_done;
    IF v_done IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_open');
    END IF;
    RETURN jsonb_build_object('ok', true, 'id', v_done, 'outcome', v_outcome);
END;
$$;
