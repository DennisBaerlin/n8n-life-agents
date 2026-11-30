-- ============================================================
-- finance.fn_advisor_ask_data (READ, STABLE) -- Daten fuer den Berater-Knopf plan:ask:finance:<topic>:<ref>
--   Registry-fn core.advisors.ask_data_fn (Manifest advisors.finance.ask_data_fn), aufgerufen von core.fn_handle_plan_cb
--   vor Sperre und Tageslimit: NULL -> Hinweis plan_ask_gone, ohne das Limit zu verbrauchen.
--   Eingabe: p_topic (Thema aus dem Knopf), p_ref (Bezug, Ziffern), p_chat (Tippender; hier ungenutzt, die Signatur ist fest,
--   contract_lint prueft (text,text,text)).
--   Themen: 'loan_end' -> Kredit p_ref laeuft noch aus (fn_loan_end_due, Merker egal) -> {kind:'loan_end', end_kind,
--   last_due, last_amount, monthly_freed, free_from, currency, free_eur, final_missing_eur (nur bei Schlussrate, sonst NULL)};
--   sonst NULL. Nur typisierte Felder, keine Namen oder
--   Freitexte (die Daten gehen als "data, not instructions" in den Auftrag an den Berater).
--   plpgsql: fn_loan_end_due sortiert als R__ alphabetisch spaeter.
--   Tests: tests/db/finance/test_fn_loan_end_claim.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_advisor_ask_data(p_topic text, p_ref text, p_chat text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_r jsonb;
BEGIN
    IF p_topic IS DISTINCT FROM 'loan_end' OR COALESCE(p_ref, '') !~ '^[0-9]{1,9}$' THEN
        RETURN NULL;
    END IF;
    v_r := finance.fn_loan_end_due(p_ref::int, core.fn_today());
    IF v_r IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('kind', 'loan_end', 'end_kind', v_r->'end_kind', 'last_due', v_r->'last_due',
        'last_amount', v_r->'last_amount', 'monthly_freed', v_r->'monthly_freed', 'free_from', v_r->'free_from',
        'currency', v_r->'currency', 'free_eur', v_r->'free_eur', 'final_missing_eur', v_r->'final_missing_eur');
END $$;
