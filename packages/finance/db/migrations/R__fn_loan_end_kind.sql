-- ============================================================
-- finance.fn_loan_end_kind (READ, IMMUTABLE) -- wie endet ein Kredit absehbar: Volltilgung, Schlussrate oder nicht absehbar
--   Die eine Adresse fuer den Ende-Typ der Kredit-Ende-Nachricht (Leser fn_loan_runoff). fn_app_screen_loans (payoff_ok/
--   final_rate) rechnet denselben Ausdruck in der Mini-App; test_fn_loan_end_kind [2] haelt beide gleich.
--   Eingabe: p_status, p_term_end (Laufzeitende), p_payoff (voraussichtliches Tilgungsende), p_balance_at_term_end
--   (voraussichtliche Restschuld zum Laufzeitende), p_fixed_until (Zinsbindungsende), p_today.
--   Rueckgabe (end_kind, may_refinance):
--     'full'  = Tilgungsende bekannt und Laufzeitende leer, vergangen oder nicht frueher (ein vergangenes Laufzeitende
--               begrenzt die Hochrechnung nicht mehr);
--     'final' = aktiv, Laufzeitende >= heute, zum Laufzeitende bleibt Restschuld (Schlussrate);
--     NULL    = kein absehbares Ende (pausiert, Rate <= Zins, ohne Rate); may_refinance dann ebenfalls NULL.
--     may_refinance = 'final' und Zinsbindung eingetragen und >= Laufzeitende: dann kann statt der Schlussrate eine
--     Anschlussfinanzierung folgen; die Daten unterscheiden beides nicht, darum keine Nachricht (lieber keine als eine falsche).
--     Ohne eingetragene Zinsbindung gilt die Schlussrate.
--   Tests: tests/db/finance/test_fn_loan_end_kind.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_end_kind(p_status finance.loan_status, p_term_end date, p_payoff date, p_balance_at_term_end numeric, p_fixed_until date, p_today date, OUT end_kind text, OUT may_refinance boolean)
RETURNS record
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    may_refinance := false;
    IF p_payoff IS NOT NULL AND (p_term_end IS NULL OR p_term_end < p_today OR p_payoff <= p_term_end) THEN
        end_kind := 'full';
    ELSIF p_status = 'active' AND p_term_end >= p_today AND p_balance_at_term_end IS NOT NULL
          AND abs(p_balance_at_term_end) > 0 AND (p_payoff IS NULL OR p_payoff > p_term_end) THEN
        end_kind := 'final';
        may_refinance := p_fixed_until IS NOT NULL AND p_fixed_until >= p_term_end;
    ELSE
        may_refinance := NULL;
    END IF;
END $$;
