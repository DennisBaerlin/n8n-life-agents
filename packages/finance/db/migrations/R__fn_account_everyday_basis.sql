-- ============================================================
-- fn_account_everyday_basis (READ, STABLE) -- Grundlage der geschaetzten Alltagsausgaben eines Kontos, je Kontoauszug
--   Die eine Adresse der Auswahl-Regel: der fruehste Auszug eines Kontos (Rang nach period_end, nicht
--   prev_last_reconciled_at IS NULL — ein Chat-Abgleich davor setzt das Feld) entsteht meist, bevor die Dauerauftraege
--   angelegt sind („Import zuerst“): Gehalt und Uebertraege bleiben ungematcht und landen im Alltag. Er zaehlt deshalb
--   nie (reason 'earliest'), auch wenn es nur ihn gibt. Gezaehlt werden von den uebrigen die juengsten, bis
--   finance.everyday_window_months x fn_everyday_month_days Tage voll sind (immer ganze Auszuege); aeltere entfallen.
--   Ein Fenster unter everyday_min_months zaehlt als everyday_min_months, sonst startete die Schaetzung nie.
--   days = Tage nach dem damaligen Schnitt (period_end - GREATEST(period_start - 1, prev_last_reconciled_at,
--   opening_balance_date)); unmatched_* zaehlt nur Zeilen danach (Schnitt wie fn_statement_prepare).
--   Sonderausgaben (oneoff_out <= 0, Teil von unmatched_out) zaehlen nicht zum Tageswert: Auszuege mit expense_threshold
--   nehmen die heutige Einordnung der Einzelausgaben (finance.statement_expenses.is_oneoff, der Nutzer kann sie aendern;
--   nie mehr als unmatched_out), aeltere ihren gespeicherten Stand bank_statements.oneoff_out.
--   oneoff_threshold = Grenze beim Einlesen in Kontowaehrung (NULL = Auszug ohne diese Regel bzw. ohne Kurs).
--   per_day = round((unmatched_out - oneoff_out) / days, 2) (nur Abgaenge) — Anzeige je Auszug.
--   Konsument: fn_account_everyday_per_day (Summe der gezaehlten, Start der Schaetzung).
--   Rueckgabe: (period_start, period_end, days, unmatched_out, unmatched_in, per_day, counted, reason, oneoff_out,
--   oneoff_threshold), juengster zuerst, die gezaehlten + der fruehste (nur solange das Fenster nicht voll ist); ohne
--   Auszug leer.
--   Eine Aenderung des Rueckgabetyps braucht ein DROP der alten Signatur in einer V-Migration, nie hier.
--   Familie: finance.fn_everyday_month_days() — Tage, ab denen ein Monat Kontoauszug als voll zaehlt (28, der kuerzeste
--   Kalendermonat; mit 30 fielen Januar + Februar unter zwei Monate).
--   Tests: tests/db/finance/test_fn_account_everyday_per_day.sql, tests/db/finance/test_fn_account_everyday_source.sql,
--          tests/db/finance/test_fn_set_statement_expense.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_everyday_month_days()
RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT 28 $$;

CREATE OR REPLACE FUNCTION finance.fn_account_everyday_basis(p_account_id int)
RETURNS TABLE(period_start date, period_end date, days int, unmatched_out numeric, unmatched_in numeric,
              per_day numeric, counted boolean, reason text, oneoff_out numeric, oneoff_threshold numeric)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_open   DATE;
    v_window INT := GREATEST(core.fn_config_require('finance', 'finance', 'everyday_window_months')::int,
                             core.fn_config_require('finance', 'finance', 'everyday_min_months')::int) * finance.fn_everyday_month_days();
BEGIN
    SELECT a.opening_balance_date INTO v_open FROM finance.accounts a WHERE a.id = p_account_id;
    RETURN QUERY
    WITH s AS (
        SELECT b.id, b.period_start AS ps, b.period_end AS pe,
               (b.period_end - GREATEST(b.period_start - 1, b.prev_last_reconciled_at, v_open))::int AS d,
               b.unmatched_out AS uo, b.unmatched_in AS ui, b.oneoff_threshold AS ot,
               CASE WHEN b.expense_threshold IS NULL THEN b.oneoff_out
                    ELSE GREATEST(b.unmatched_out, COALESCE((SELECT sum(e.amount) FROM finance.statement_expenses e
                                                             WHERE e.statement_id = b.id AND e.is_oneoff), 0)) END AS oo,
               row_number() OVER (ORDER BY b.period_end, b.id) = 1 AS earliest
        FROM finance.bank_statements b
        WHERE b.account_id = p_account_id
    ), c AS (
        -- newer = Tage der juengeren gezaehlten Auszuege
        SELECT s.*, COALESCE(sum(GREATEST(s.d, 0)) FILTER (WHERE NOT s.earliest)
                             OVER (ORDER BY s.pe DESC, s.id DESC ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS newer
        FROM s
    )
    SELECT c.ps, c.pe, c.d, c.uo, c.ui,
           round(COALESCE((c.uo - c.oo) / NULLIF(c.d, 0), 0), 2),
           NOT c.earliest,
           CASE WHEN c.earliest THEN 'earliest' END,
           c.oo, c.ot
    FROM c
    WHERE c.newer < v_window
    ORDER BY c.pe DESC, c.id DESC;
END;
$$;
