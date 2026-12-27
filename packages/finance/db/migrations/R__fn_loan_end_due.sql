-- ============================================================
-- finance.fn_loan_end_due (READ, STABLE) -- laeuft dieser Kredit gerade im Meldefenster aus?
--   Die eine Faelligkeits-Regel fuer die Kredit-Ende-Nachricht (fn_loan_end_morning) und den Berater-Knopf
--   (fn_advisor_ask_data: ein alter Knopf bekommt nur dann Daten, wenn der Kredit noch auslaeuft).
--   Faellig: Kredit aktiv, Kreditnehmer kein Kind (Kinder-Kredite fuehren die Eltern, die Nachricht ginge an den Owner),
--   Ende-Typ (fn_loan_runoff) full oder final ohne may_refinance (kann Anschlussfinanzierung sein -> lieber keine
--   Nachricht als eine falsche ueber eine grosse Summe), letzte Rate in [p_on, p_on + finance.loan_end_notice_months];
--   eine Schlussrate am Stichtag selbst nicht (die Simulation liefert fuer Ziel = heute nichts).
--   Eingabe: p_loan_id, p_on (Stichtag, default heute). Rueckgabe: das fn_loan_runoff-Buendel oder NULL.
--   plpgsql: fn_loan_runoff sortiert als R__ alphabetisch spaeter.
--   Tests: tests/db/finance/test_fn_loan_end_morning.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_end_due(p_loan_id int, p_on date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_r   jsonb;
    v_due date;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM finance.loans l
                     LEFT JOIN core.fn_household_persons() hp ON hp.person_id = l.borrower_person_id
                    WHERE l.id = p_loan_id AND l.status = 'active' AND hp.role IS DISTINCT FROM 'child') THEN
        RETURN NULL;
    END IF;
    v_r := finance.fn_loan_runoff(p_loan_id, p_on);
    IF v_r IS NULL OR (v_r->>'may_refinance')::boolean THEN
        RETURN NULL;
    END IF;
    v_due := (v_r->>'last_due')::date;
    IF v_due IS NULL OR v_due < p_on OR (v_r->>'end_kind' = 'final' AND v_due <= p_on)
       OR v_due > (p_on + make_interval(months => core.fn_config_require('finance', 'finance', 'loan_end_notice_months')::int))::date THEN
        RETURN NULL;
    END IF;
    RETURN v_r;
END $$;
