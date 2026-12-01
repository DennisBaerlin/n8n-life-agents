-- ============================================================
-- fn_account_label_of / fn_account_label_by_name (READ HELPER, STABLE — Anzeige eines Kontos aus Id bzw. Name)
--   Fuer Stellen, die nur Id oder Name eines Kontos in der Hand haben (z. B. ein jsonb einer anderen fn) und es Nutzern
--   oder dem Modell nennen: Anzeige = finance.fn_account_label (Zeichen + Name).
--   fn_account_label_of(p_account_id, p_fallback): Label des Kontos; ohne Konto p_fallback.
--   fn_account_label_by_name(p_name): Label des aktiven Kontos mit genau diesem Namen (bei Dubletten das aelteste);
--   ohne Treffer p_name unveraendert (ist p_name schon ein Label, bleibt es eins).
--   Tests: tests/db/finance/test_fn_account_label_of.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_label_of(p_account_id int, p_fallback text DEFAULT NULL)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT finance.fn_account_label(a.emoji, a.account_type, a.name)
                       FROM finance.accounts a WHERE a.id = p_account_id), p_fallback);
$$;

CREATE OR REPLACE FUNCTION finance.fn_account_label_by_name(p_name text)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT finance.fn_account_label(a.emoji, a.account_type, a.name)
                       FROM finance.accounts a WHERE a.status = 'active' AND a.name = p_name
                      ORDER BY a.id LIMIT 1), p_name);
$$;
