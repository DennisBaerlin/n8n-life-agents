-- ============================================================
-- fn_statement_missing_card (READ, STABLE, RAISE-frei) -- Kartenzeilen fuer erwartete Zahlungen ohne Zeile im Auszug
--   Vor dem Zeitraum faellige stehen getrennt: dieser Auszug koennte sie gar nicht zeigen.
--   Steckt ihr Geld genau in der Abweichung vor dem Zeitraum (eine einzelne oder alle bis zum Schnitt zusammen), sagt die Zeile das
--   statt „fehlt": die Bank hat dann abgebucht, nur der vorige Endstand kannte es noch nicht. Passen mehrere einzeln, ist offen,
--   welche es war -> keine Behauptung.
--   Eingabe: p_missing [{recurring_payment_id, name, due_date, amount (aus Sicht dieses Kontos), never_seen?}], p_period_start,
--   p_cut (bestaetigt bis), p_drift (Abweichung am Schnitt), p_currency.
--   Rueckgabe: Kartenzeilen als Array, [] ohne fehlende Zahlung.
--   Tests: tests/db/finance/test_fn_statement_missing_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_missing_card(p_missing jsonb, p_period_start date, p_cut date, p_drift numeric, p_currency text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH m AS (
        SELECT x->>'name' AS name, (x->>'due_date')::date AS due, (x->>'amount')::numeric AS amt,
               (x->>'due_date')::date < p_period_start AS before, (x->>'due_date')::date <= p_cut AS cut
        FROM jsonb_array_elements(p_missing) x
    ), d AS (
        SELECT COALESCE(sum(amt) FILTER (WHERE cut) = p_drift, false) AS all_in,
               count(*) FILTER (WHERE cut AND amt = p_drift) AS single
        FROM m
    ), z AS (
        SELECT m.*, jsonb_build_object('kind', 'raw', 'value', core.fn_ui_tpl(
                   CASE WHEN m.cut AND (d.all_in OR (d.single = 1 AND m.amt = p_drift))
                        THEN 'finance.tpl.statement_missing_in_drift_row' ELSE 'finance.tpl.statement_missing_row' END,
                   jsonb_build_object('name', m.name, 'amount', core.fn_ui_money(abs(m.amt), p_currency), 'date', core.fn_ui_date(m.due)))) AS line
        FROM m CROSS JOIN d
    )
    SELECT COALESCE((SELECT jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_missing'))
                            || jsonb_agg(line ORDER BY due, name) FROM z WHERE NOT before HAVING count(*) > 0), '[]'::jsonb)
        || COALESCE((SELECT jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_missing_before'))
                            || jsonb_agg(line ORDER BY due, name) FROM z WHERE before HAVING count(*) > 0), '[]'::jsonb)
        -- je nie gesehener Kette ein Hinweis (mehrere Termine derselben Kette: einmal)
        || COALESCE((SELECT jsonb_agg(n ORDER BY h.first_due, h.head)
                     FROM (SELECT finance.fn_recurring_lineage_head((x->>'recurring_payment_id')::int) AS head,
                                  min((x->>'due_date')::date) AS first_due, min(x->>'name') AS name
                             FROM jsonb_array_elements(p_missing) x WHERE (x->>'never_seen')::boolean
                            GROUP BY 1) h
                     CROSS JOIN LATERAL jsonb_array_elements(finance.fn_bank_setup_note(h.head,
                         'statement_never_seen', jsonb_build_object('name', h.name))) n), '[]'::jsonb);
$$;
