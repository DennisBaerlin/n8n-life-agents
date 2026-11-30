-- ============================================================
-- finance.fn_loan_runoff (READ, STABLE) -- wie ein Kredit auslaeuft: offene Raten, letzte Rate, was danach frei wird
--   Die eine Rechen-Adresse fuer die Kredit-Ende-Nachricht (fn_loan_end_claim) und den Berater-Knopf (fn_advisor_ask_data);
--   Workflow und Modell rechnen nichts. Liest die Simulation mit p_today (fn_loan_projection, fn_loan_projected_balance),
--   nicht loan_overview (die rechnet mit current_date).
--   Eingabe: p_loan_id, p_today (Stichtag, default heute).
--   Rueckgabe NULL ohne absehbares Ende (fn_loan_end_kind), bei unbekanntem Kredit oder ohne Raten-Kette, sonst {end_kind 'full'|'final', may_refinance, remaining
--   (offene Raten bis zur letzten), fields|null, filled|null (Kaestchen-Reihe: hoechstens 8 Felder, bei mehr offenen Raten
--   beide NULL; erledigt = gebuchte Faelligkeiten der Kette, Skips zaehlen nicht, ein spaet eingetragener Kredit hat
--   eine kuerzere Reihe), last_due (full: Tilgungstermin; final: Laufzeitende), last_amount (full: tilgende Rate aus der
--   Simulation; final: Restschuld zum Laufzeitende = Schlussrate wie im Untertitel der Mini-App), last_differs (full und
--   letzte Rate mindestens finance.loan_end_last_differs_pct Prozent unter dem Betrag je Termin), rate (Betrag je Termin
--   des am last_due gueltigen Glieds, positiv), monthly_freed (dessen Monats-Aequivalent, positiv), free_from ('YYYY-MM',
--   Monat nach last_due), currency, name (Kreditname), lender|null, borrower_person_id|null}.
--   plpgsql: fn_loan_end_kind sortiert als R__ alphabetisch frueher, fn_config_require/Core-fns liegen im Core.
--   Tests: tests/db/finance/test_fn_loan_runoff.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_runoff(p_loan_id int, p_today date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    l        record;
    v_kind   record;
    v_pay    record;
    v_bal_te numeric;
    v_due    date;
    v_amount numeric;
    v_open   int;
    v_done   int;
    v_fields int;
    rc       finance.recurring_payments%ROWTYPE;
    v_pct    numeric;
BEGIN
    SELECT lo.*, la.currency
      INTO l
      FROM finance.loans lo JOIN finance.accounts la ON la.id = lo.loan_account_id
     WHERE lo.id = p_loan_id;
    IF NOT FOUND OR l.recurring_payment_id IS NULL THEN
        RETURN NULL;
    END IF;
    -- Horizont wie fn_loan_projected_payoff
    SELECT * INTO v_pay FROM finance.fn_loan_projection(p_loan_id, (p_today + interval '100 years')::date, p_today);
    v_bal_te := finance.fn_loan_projected_balance(p_loan_id, l.term_end_date, p_today);
    SELECT * INTO v_kind FROM finance.fn_loan_end_kind(l.status, l.term_end_date, v_pay.payoff_date, v_bal_te,
                                                       l.interest_rate_fixed_until, p_today);
    IF v_kind.end_kind IS NULL THEN
        RETURN NULL;
    END IF;
    IF v_kind.end_kind = 'full' THEN
        v_due    := v_pay.payoff_date;
        v_amount := v_pay.last_payment;
        v_open   := v_pay.remaining_count;
    ELSE
        v_due    := l.term_end_date;
        v_amount := abs(v_bal_te);
        v_open   := (finance.fn_loan_projection(p_loan_id, l.term_end_date, p_today)).remaining_count;
    END IF;
    SELECT * INTO rc FROM finance.recurring_payments WHERE id = finance.fn_recurring_current(l.recurring_payment_id, v_due);
    SELECT count(DISTINCT t.recurring_due_date) INTO v_done
      FROM finance.transactions t
     WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(l.recurring_payment_id))
       AND t.recurring_due_date IS NOT NULL;
    -- Kaestchen-Reihe: eine Handy-Zeile traegt hoechstens 8 Felder
    IF v_open IS NOT NULL AND v_open <= 8 THEN
        v_fields := LEAST(8, v_done + v_open);
    END IF;
    v_pct := core.fn_config_require('finance', 'finance', 'loan_end_last_differs_pct')::numeric;
    RETURN jsonb_build_object(
        'end_kind', v_kind.end_kind, 'may_refinance', v_kind.may_refinance,
        'remaining', v_open, 'fields', v_fields, 'filled', v_fields - v_open,
        'last_due', v_due, 'last_amount', v_amount,
        'last_differs', v_kind.end_kind = 'full' AND v_amount IS NOT NULL AND rc.amount IS NOT NULL
                        AND v_amount <= abs(rc.amount) * (100 - v_pct) / 100,
        'rate', abs(rc.amount), 'monthly_freed', abs(rc.monthly_equivalent),
        'free_from', to_char(date_trunc('month', v_due) + interval '1 month', 'YYYY-MM'),
        'currency', l.currency, 'name', l.name, 'lender', NULLIF(btrim(l.lender), ''),
        'borrower_person_id', l.borrower_person_id);
END $$;
