-- ============================================================
-- fn_goal_reopen_cut (READ HELPER, STABLE) -- was von einem geschlossenen Ziel beim Wieder-Oeffnen noch da ist
--   Seit dem Schliessen kann das Geld woanders verplant oder ausgegeben sein. Je Konto gilt hoechstens das freie Geld
--   (fn_account_free_balance, das geschlossene Ziel zaehlt dort nicht mit), auf einem geschlossenen Konto nichts, nie
--   weniger als 0. Depot: kein freier Saldo, der Anteil bleibt (Deckung meldet depot_reserve_status), nur ein
--   negativer Rest wird 0. Schreibt nicht: fn_set_savings_goal bucht rows als manual-Zeilen, sobald nichts mehr ablehnt.
--   Eingabe: p_goal (Ziel, das gerade nicht aktiv ist). Rueckgabe: {before_eur, after_eur (Summe der positiven Anteile
--   vorher/nachher), delta_eur (Aenderung des Ziel-Stands), rows:[{account_id, delta, currency}]}.
--   Tests: tests/db/finance/test_savings_goal_reopen.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_goal_reopen_cut(p_goal int)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH s AS (
        SELECT s.account_id, x.ccy, x.share, round(GREATEST(CASE WHEN a.status <> 'active' THEN 0
                          WHEN s.share_native IS NULL THEN x.share
                          ELSE LEAST(x.share, COALESCE(finance.fn_account_free_balance(a.id), 0)) END, 0) - x.share, 2) AS delta
        FROM finance.savings_goal_account_share s
        JOIN finance.accounts a ON a.id = s.account_id
        CROSS JOIN LATERAL (SELECT COALESCE(s.share_native, s.share_eur, 0) AS share,
                                   CASE WHEN s.share_native IS NULL THEN 'EUR' ELSE a.currency END AS ccy) x
        WHERE s.goal_id = p_goal
    ), e AS (
        SELECT s.*, finance.fn_to_eur(s.share, s.ccy) AS share_eur, finance.fn_to_eur(s.delta, s.ccy) AS delta_eur FROM s
    )
    SELECT jsonb_build_object(
        'before_eur', round(COALESCE(sum(GREATEST(share_eur, 0)), 0), 2),
        'after_eur',  round(COALESCE(sum(GREATEST(share_eur + delta_eur, 0)), 0), 2),
        'delta_eur',  round(COALESCE(sum(delta_eur), 0), 2),
        'rows', COALESCE(jsonb_agg(jsonb_build_object('account_id', account_id, 'delta', delta, 'currency', ccy) ORDER BY account_id)
                         FILTER (WHERE delta <> 0), '[]'::jsonb))
    FROM e;
$$;
