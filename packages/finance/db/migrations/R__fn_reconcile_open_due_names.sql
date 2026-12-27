-- ============================================================
-- fn_reconcile_open_due_names (READ, STABLE) -- Namen der Zahlungen aus fn_reconcile_open_due fuer die Bestaetigungs-Karte
--   Ohne Namen kann niemand beantworten, ob eine davon noch nicht abgebucht ist. Jeder Name einmal, fruehester Termin zuerst,
--   hoechstens cards.list_max_rows Eintraege (der letzte dann '…'); die Anzahl traegt skip_count. Ein Zins-Vorkommen hat keinen Namen -> Textkatalog-Verweis.
--   Eingabe: p_account_id, p_date (Stichtag). Rueckgabe: jsonb-Array aus Text und {kind:'key'}, [] ohne offene Termine.
--   Aufrufer: fn_reconcile_accounts_preview, tool_reconcile_account. Tests: tests/db/finance/test_fn_reconcile_open_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_reconcile_open_due_names(p_account_id int, p_date date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$   -- plpgsql: spaete Bindung (die Repeatables laufen ohne feste Reihenfolge der beiden)
DECLARE
    v_max int := core.fn_config_require('core', 'cards', 'list_max_rows')::int;
BEGIN
    RETURN (
        WITH n AS (
            SELECT COALESCE(to_jsonb(r.name), '{"kind":"key","value":"finance.label.interest"}'::jsonb) AS name,
                   min(COALESCE(o.due_date, o.interest_period_end)) AS first_due
            FROM finance.fn_reconcile_open_due(p_account_id, p_date) o
            LEFT JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
            GROUP BY 1
        ), k AS (SELECT name, row_number() OVER (ORDER BY first_due, name::text) AS pos, count(*) OVER () AS total FROM n)
        SELECT COALESCE(jsonb_agg(CASE WHEN pos = v_max AND total > v_max THEN to_jsonb('…'::text) ELSE name END ORDER BY pos), '[]'::jsonb)
        FROM k WHERE pos <= v_max);
END;
$$;
