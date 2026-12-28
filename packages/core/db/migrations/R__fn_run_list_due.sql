-- ============================================================
-- agent.fn_run_list_due(p) (READ-ONLY) — wartende Läufe, die weitermachen können
--   Eingabe p: {token? (nur der Lauf dieser Karte), run_id? (nur dieser Lauf), limit?}.
--   Rückgabe {ok:true, runs:[{run_id (unterste Ebene), reason}]}, älteste zuerst. reason decided = Wahl vermerkt; expired = Karte
--   abgelaufen, geschlossen oder nicht mehr vorhanden. Die Wahl selbst liest nur agent.fn_run_claim_resume.
--   Tests: tests/db/core/test_fn_run_park.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_list_due(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN jsonb_build_object('ok', true, 'runs', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object('run_id', d.run_id, 'reason', d.reason) ORDER BY d.parked_at, d.run_id), '[]'::jsonb)
          FROM (SELECT r.run_id, r.parked_at, CASE WHEN c.status = 'decided' THEN 'decided' ELSE 'expired' END AS reason
                  FROM agent.runs r LEFT JOIN agent.hitl_cards c ON c.token = r.card_token
                 WHERE r.state = 'waiting' AND r.pending->>'kind' = 'write'
                   AND (c.token IS NULL OR c.status <> 'open' OR c.expires_at <= now())
                   AND (p->>'token' IS NULL OR r.card_token = p->>'token')
                   AND (p->>'run_id' IS NULL OR r.run_id = (p->>'run_id')::uuid)
                 ORDER BY r.parked_at, r.run_id
                 LIMIT (p->>'limit')::int) d));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_list_due(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_list_due(jsonb) FROM context_ro;
    END IF;
END $$;
