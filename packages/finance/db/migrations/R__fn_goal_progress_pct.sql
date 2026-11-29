-- ============================================================
-- finance.fn_goal_progress_pct(p_goal_id int) (READ, STABLE) — Fuellstand des Balkens eines Sparziels (0..100)
--   Die eine Formel fuer den Balken: auf eine Stelle gerundet und auf 0..100 begrenzt; erreicht (fn_savings_goal_pace)
--   = 100. Notreserve: Deckung zum Ziel aus finance.fn_emergency_reserve_status (gedeckt = 100). Kein Balken (NULL) ohne
--   Zielbetrag (ui.md Regel 8), ohne messbaren Fortschritt, ohne bestimmbares Notreserve-Ziel, fuer unbekannte oder nicht
--   aktive Ziele.
--   Verbraucher: finance.fn_list_card_goals (rows[].progress der Bild-Karte). finance.fn_app_screen_goals rechnet den Balken
--   inline (Abschnitte Sparziele und Notreserve); test_fn_goal_progress_pct prueft die Gleichheit, bis die Uebersicht diese
--   Funktion nutzt.
--   RUECKGABE: numeric | NULL
--   Tests: tests/db/finance/test_fn_goal_progress_pct.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_goal_progress_pct(p_goal_id int)
RETURNS numeric
LANGUAGE plpgsql STABLE   -- plpgsql: fn_savings_goal_pace liegt alphabetisch spaeter (late-bound)
AS $$
DECLARE
    v_kind   text;
    v_target numeric;
    v_pct    numeric;
    v_es     jsonb;
BEGIN
    SELECT sg.kind::text, sp.target_amount, sp.progress_percent INTO v_kind, v_target, v_pct
      FROM finance.savings_goal_progress sp
      JOIN finance.savings_goals sg ON sg.id = sp.id
     WHERE sp.id = p_goal_id AND sp.status = 'active';
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF v_kind = 'emergency_reserve' THEN
        v_es := finance.fn_emergency_reserve_status();
        IF (v_es->>'goal_id')::int IS DISTINCT FROM p_goal_id THEN
            RETURN NULL;
        ELSIF v_es->>'state' = 'ok' THEN
            RETURN 100;
        ELSIF (v_es->>'target_eur')::numeric > 0 THEN
            RETURN round(LEAST(100 * (v_es->>'covered_eur')::numeric / (v_es->>'target_eur')::numeric, 100), 1);
        END IF;
        RETURN NULL;
    END IF;
    IF v_target IS NULL THEN
        RETURN NULL;
    ELSIF finance.fn_savings_goal_pace(p_goal_id) = 'reached' THEN
        RETURN 100;
    ELSIF v_pct IS NULL THEN
        RETURN NULL;   -- nicht messbar (z. B. Rate ohne Topf); GREATEST ignoriert NULL und gaebe sonst 0
    END IF;
    RETURN round(LEAST(GREATEST(v_pct, 0), 100), 1);
END;
$$;
