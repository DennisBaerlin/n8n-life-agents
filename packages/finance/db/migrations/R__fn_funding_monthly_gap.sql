-- ============================================================
-- fn_funding_monthly_gap (READ, IMMUTABLE) -- Fehlbetrag je Monat eines Deckungs-Kontos
--   Die eine Rechnung fuer Karten-Hinweis (fn_savings_funding_fold) und Berater-Punkt savings_funding
--   (fn_advisor_funding_alerts): aus einem fn_account_funding-Ergebnis. Alltagsausgaben zaehlen nur, wenn sie
--   geschaetzt ('estimated') oder festgelegt ('account') sind, sonst 0; der Monatswert kommt fertig aus fn_account_funding.
--   Eingabe: p_f jsonb (fn_account_funding: monthly_in, monthly_out (negativ), everyday, everyday_per_month).
--   Rueckgabe: {monthly_in, monthly_out (positiv), everyday (je Monat, positiv), drain (raus - rein + Alltag, kann negativ
--   sein), gap (drain, mindestens 0)}.
--   Tests: tests/db/finance/test_fn_funding_monthly_gap.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_funding_monthly_gap(p_f jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_in    numeric := COALESCE((p_f->>'monthly_in')::numeric, 0);
    v_out   numeric := -COALESCE((p_f->>'monthly_out')::numeric, 0);
    v_every numeric := CASE WHEN p_f->>'everyday' IN ('estimated', 'account')
                            THEN -COALESCE((p_f->>'everyday_per_month')::numeric, 0)
                            ELSE 0 END;
    v_drain numeric;
BEGIN
    v_drain := round(v_out - v_in + v_every, 2);
    RETURN jsonb_build_object('monthly_in', v_in, 'monthly_out', v_out, 'everyday', v_every,
                              'drain', v_drain, 'gap', GREATEST(v_drain, 0));
END;
$$;
