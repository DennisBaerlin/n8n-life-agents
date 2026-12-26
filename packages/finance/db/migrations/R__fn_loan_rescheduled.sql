-- ============================================================
-- fn_loan_rescheduled (ATOMIC WRITE) -- nach jeder Aenderung an der Raten-Kette: gebuchte Zahlungen neu aufteilen
--   Neue Termine ordnen Zahlungen neu zu; gehoeren mehrere jetzt zu einem, traegt er seinen Zins nur einmal. Kaeme der Kredit dadurch ins Guthaben:
--   Ablehnung mit dem Tag, ab dem es geht; der Aufrufer rollt zurueck. Ein Termin zieht Zahlungen bis eine Raten-Periode davor an (fn_loan_interest_term).
--   Eingabe: p_loan_id, p_before (fn_loan_split_state vor der Aenderung), p_kind: 'resume' (laeuft ab heute wieder) | 'first' (erste Kette) | 'change' (neue
--   Rate oder neuer Tag), p_start (nur change: erster Termin des neuen Glieds). Eine Kette, die noch nicht begonnen hat, behaelt dabei ihren Startmonat,
--   deshalb nennt change dann fruehestens den Monat danach; liegt p_start zurueck, haben die Zahlungen ihren Termin schon, dann genuegt heute.
--   Rueckgabe: {card_lines} oder {ok:false, code:'overpaid', reason, earliest_from (fehlt, wenn heute genuegt)}. Gerufen von fn_set_loan.
--   Tests: tests/db/finance/test_fn_loan_reallocate.sql (E6, E7, F1-F4)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_rescheduled(p_loan_id int, p_before jsonb, p_kind text, p_start date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_split JSONB;
    v_day   DATE;
BEGIN
    PERFORM finance.fn_loan_reallocate(p_loan_id);
    v_split := finance.fn_loan_resplit(p_before, ARRAY[p_loan_id]);
    IF (v_split->>'count')::int = 0 OR finance.fn_get_balance((SELECT l.loan_account_id FROM finance.loans l WHERE l.id = p_loan_id)) < 0 THEN
        RETURN jsonb_build_object('card_lines', v_split->'card_lines');
    END IF;
    SELECT (max(t.transaction_date) + finance.fn_loan_period_months(max(l.recurring_payment_id)) * interval '1 month')::date + 1 INTO v_day
      FROM finance.transactions t JOIN finance.loans l ON l.id = t.loan_id WHERE t.loan_id = p_loan_id AND t.category = 'loan_payment';
    v_day := CASE WHEN p_kind <> 'change' THEN v_day WHEN p_start >= core.fn_today() THEN GREATEST(v_day, (date_trunc('month', p_start) + interval '1 month')::date) END;
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', false, 'code', 'overpaid', 'earliest_from', v_day,
        'reason', 'Nothing was changed: ' || CASE WHEN p_kind = 'resume' THEN 'if the rate ran again from today' ELSE 'from this day on' END
               || ', payments already booked would carry less interest and pay off more than the remaining debt. '
               || CASE WHEN p_kind = 'resume' THEN 'The loan can be set active from ' || v_day || ' on: offer a reminder for that day.'
                       WHEN p_kind = 'first' THEN 'The first debit (effective_from) can be ' || v_day || ' or later.'
                       ELSE 'Use a later start day (effective_from), ' || COALESCE(v_day || ' or later.', 'at the latest today.') END
               || CASE WHEN v_day IS NULL THEN '' ELSE ' Or the user pays off the remaining debt now (tool_settle_loan).' END));
END;
$$;
