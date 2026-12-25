-- ============================================================
-- test_fn_statement_missing_card -- Kartenzeilen fuer Zahlungen ohne Zeile im Auszug
--   M1 im Zeitraum wie bisher; M2 davor faellig eigene Ueberschrift; M3 am Vortag faellig und genau die Abweichung -> steckt darin;
--   M4 beide zusammen die Abweichung; M5 zwei gleiche, einer davon passt -> keine Behauptung; M6 andere Richtung -> keine;
--   M7 nichts fehlt; M8 Weg ueber fn_statement_prepare
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.k(p_missing jsonb, p_drift numeric) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(CASE WHEN l->>'kind' = 'heading' THEN '#' || replace(l->>'label', 'finance.label.statement_missing', '')
                           ELSE replace(replace(l->'value'->>'value', 'finance.tpl.statement_missing_', ''), '_row', '') || ':' || (l->'value'->'params'->>'name') END, ' ' ORDER BY o)
    FROM jsonb_array_elements(finance.fn_statement_missing_card(p_missing, '2026-10-01', '2026-09-30', p_drift, 'EUR')) WITH ORDINALITY x(l, o) $$;
CREATE FUNCTION pg_temp.m(p_name text, p_due text, p_amt numeric) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object('recurring_payment_id', 0, 'name', p_name, 'due_date', p_due, 'amount', p_amt) $$;
CREATE FUNCTION pg_temp.eq(p_t text, p_is text, p_soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_is IS DISTINCT FROM p_soll THEN RAISE EXCEPTION 'FAIL [%]: % statt %', p_t, p_is, p_soll; END IF; END $$;
DO $$
DECLARE a jsonb := pg_temp.m('Strom', '2026-10-05', -80); b jsonb := pg_temp.m('Verein', '2026-08-05', -20); c jsonb := pg_temp.m('Miete', '2026-09-30', -700);
        v_acct int; v_rp int; v jsonb; v_m0 date := (date_trunc('month', core.fn_today()) - interval '1 month')::date;
BEGIN
    PERFORM pg_temp.eq('M1', pg_temp.k(jsonb_build_array(a), 0), '# row:Strom');
    PERFORM pg_temp.eq('M2', pg_temp.k(jsonb_build_array(b, a), 0), '# row:Strom #_before row:Verein');
    PERFORM pg_temp.eq('M3', pg_temp.k(jsonb_build_array(b, c), -700), '#_before row:Verein in_drift:Miete');
    PERFORM pg_temp.eq('M4', pg_temp.k(jsonb_build_array(b, c, a), -720), '# row:Strom #_before in_drift:Verein in_drift:Miete');
    PERFORM pg_temp.eq('M5', pg_temp.k(jsonb_build_array(c, pg_temp.m('Garage', '2026-09-30', -700)), -700), '#_before row:Garage row:Miete');
    PERFORM pg_temp.eq('M6', pg_temp.k(jsonb_build_array(c), 700), '#_before row:Miete');
    PERFORM pg_temp.eq('M7', finance.fn_statement_missing_card('[]', '2026-10-01', '2026-09-30', 0, 'EUR')::text, '[]');

    -- M8: Miete am letzten Tag des vorigen Auszugs, die Bank hat sie erst nach dessen Endstand gezeigt
    v_acct := (finance.fn_create_account(jsonb_build_object('name', '__t_mc__', 'account_type', 'cash', 'currency', 'EUR', 'account_number', 'DE89370400440532013000',
                 'opening_balance', 2000, 'opening_balance_date', (v_m0 - 40)::text))->>'account_id')::int;
    v_rp := (finance.fn_create_recurring_payment(jsonb_build_object('name', 'Miete', 'account_id', v_acct, 'direction', 'expense', 'amount', 700,
                 'schedule_unit', 'month', 'schedule_day_of_month', -1, 'first_payment_date', (v_m0 - 1)::text))->>'recurring_payment_id')::int;
    IF v_rp IS NULL THEN RAISE EXCEPTION 'SETUP Miete'; END IF;
    UPDATE finance.recurring_payments SET valid_from = v_m0 - 1 WHERE id = v_rp;
    UPDATE finance.accounts SET last_reconciled_at = v_m0 - 1, last_reconciled_balance = 2000 WHERE id = v_acct;
    v := finance.fn_statement_prepare(jsonb_build_object('account_number', 'DE89370400440532013000', 'currency', 'EUR', 'period_start', v_m0::text,
             'period_end', (v_m0 + 20)::text, 'opening_balance', 1300, 'closing_balance', 1290, 'lines', jsonb_build_array(jsonb_build_object(
             'date', (v_m0 + 3)::text, 'amount', -10, 'counterparty', 'Laden Test', 'counterparty_iban', '', 'creditor_id', '', 'mandate_ref', '', 'purpose', 'Einkauf'))));
    IF (v->>'drift')::numeric IS DISTINCT FROM -700 OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v->'card_lines') l
            WHERE l->'value'->>'value' = 'finance.tpl.statement_missing_in_drift_row' AND l->'value'->'params'->>'name' = 'Miete')
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'label' = 'finance.label.statement_missing') THEN
        RAISE EXCEPTION 'FAIL [M8 Karte]: %', v; END IF;
    RAISE NOTICE 'PASS [M1-M8] fehlende Zahlungen auf der Karte';
END $$;
ROLLBACK;
