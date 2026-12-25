-- ============================================================
-- fn_household_everyday_month (READ, STABLE) -- Alltagsausgaben des Haushalts je Monat in EUR
--   Die eine Adresse fuer „Alltag“ in Fluss-Rechnungen (einrechnen statt nur kennzeichnen): die regelmaessigen
--   Zahlungen (monthly_cashflow_summary) kennen Einkauf/Karte/Bargeld nicht, ohne Alltag wirkten „bleibt frei“,
--   Notreserve-Ziel und Runway zu rosig. Quelle = finance.account_everyday_spending (je
--   Geld-Konto festgelegt oder geschaetzt, fn_account_everyday_per_day), Eltern-Blick wie fn_liquidity_snapshot: aktive
--   cash-Konten ohne kind-besessene (core.fn_household_persons). Konten ohne bekannten Wert fehlen (unbekannt, nicht 0) ->
--   accounts nennt, aus wie vielen Konten die Zahl stammt, fixed_accounts davon mit festgelegtem Betrag,
--   collecting_accounts die Ausgabenkonten, deren Alltag noch fehlt: Schaetzung nicht gestartet, oder kein Auszug und
--   Abgaenge (fn_account_has_expenses), sobald ein anderes Konto Auszuege oder einen Betrag hat. Keine Eingabe.
--   Konsumenten: fn_advisor_review (cashflow_coverage, savings_squeeze, Digest), fn_cashflow_coverage_fold,
--   fn_savings_squeeze_fold, fn_liquidity_snapshot (monthly_expenses_eur = Pflicht + Alltag -> Notreserve/Runway).
--   plpgsql: liest eine View aus einer alphabetisch spaeteren R__v_-Datei (late-bound).
--   Rueckgabe: (monthly_everyday <= 0 in EUR, accounts, provisional, has_fx_gap, fixed_accounts, collecting_accounts)
--   Eine Aenderung des Rueckgabetyps braucht ein DROP der alten Signatur in einer V-Migration, nie hier.
--   Tests: tests/db/finance/test_fn_household_everyday_month.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_household_everyday_month()
RETURNS TABLE(monthly_everyday numeric, accounts int, provisional boolean, has_fx_gap boolean,
              fixed_accounts int, collecting_accounts int)
LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN QUERY
    SELECT round(COALESCE(sum(finance.fn_to_eur(e.everyday_per_month, e.currency)), 0), 2),
           (count(*) FILTER (WHERE e.everyday_source IN ('account', 'estimate')))::int,
           COALESCE(bool_or(e.provisional), false),
           COALESCE(bool_or(e.everyday_per_month <> 0 AND finance.fn_to_eur(e.everyday_per_month, e.currency) IS NULL), false),
           (count(*) FILTER (WHERE e.everyday_source = 'account'))::int,
           (count(*) FILTER (WHERE e.everyday_source = 'collecting' AND e.everyday_spends IS DISTINCT FROM false)
            + CASE WHEN bool_or(e.everyday_source <> 'none')
                   THEN count(*) FILTER (WHERE e.everyday_source = 'none' AND finance.fn_account_has_expenses(e.account_id)) ELSE 0 END)::int
    FROM finance.account_everyday_spending e
    LEFT JOIN core.fn_household_persons() hp ON hp.person_id = e.owner_person_id
    WHERE hp.role IS DISTINCT FROM 'child';
END;
$$;
