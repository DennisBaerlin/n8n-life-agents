-- ============================================================
-- finance.fn_loan_runoff (READ, STABLE) -- wie ein Kredit auslaeuft: offene Raten, letzte Rate, was danach frei wird
--   Die eine Rechen-Adresse fuer die Kredit-Ende-Nachricht (fn_loan_end_morning) und den Berater-Knopf (fn_advisor_ask_data);
--   Workflow und Modell rechnen nichts. Liest die Simulation mit p_today (fn_loan_projection, fn_loan_projected_balance),
--   nicht loan_overview (die rechnet mit current_date).
--   Eingabe: p_loan_id, p_today (Stichtag, default heute).
--   Rueckgabe NULL ohne absehbares Ende (fn_loan_end_kind), bei unbekanntem Kredit oder ohne Raten-Kette, sonst {end_kind 'full'|'final', may_refinance, remaining
--   (offene Raten bis zur letzten), fields|null, filled|null (Kaestchen-Reihe: hoechstens finance.loan_end_max_fields Felder, bei mehr offenen Raten
--   beide NULL; erledigt = gebuchte Faelligkeiten der Kette, Skips zaehlen nicht, ein spaet eingetragener Kredit hat
--   eine kuerzere Reihe), field_dates|null (je Feld der Faelligkeitstag 'YYYY-MM-DD', aufsteigend: die juengsten `filled`
--   gebuchten Faelligkeiten, dann die offenen Termine laut Ratenplan (fn_recurring_due_open, derselbe Raster-Kern wie die
--   Simulation); das letzte Feld ist immer last_due; die Bildkarte zeigt darunter den Monat, ohne selbst zu rechnen), last_due (full: Tilgungstermin; final: Laufzeitende), last_amount (full: tilgende Rate aus der
--   Simulation; final: Restschuld zum Laufzeitende = Schlussrate wie im Untertitel der Mini-App), last_differs (full und
--   letzte Rate mindestens finance.loan_end_last_differs_pct Prozent unter dem Betrag je Termin), rate (Betrag je Termin
--   des am last_due gueltigen Glieds, positiv), monthly_freed (dessen Monats-Aequivalent, positiv), free_from ('YYYY-MM',
--   Monat nach last_due), currency, name (Kreditname), account_label (Kreditkonto mit Zeichen, fn_account_label; Titel der Bildkarte), lender|null, borrower_person_id|null; nur bei final zusaetzlich
--   free_eur (freies Geld heute laut fn_liquidity_snapshot: Cash ohne Sparziel-Verplanung und ohne Notgroschen, >= 0) und
--   final_missing_eur (Schlussrate in EUR minus free_eur, >= 0), beide NULL bei fehlendem Wechselkurs: die Nachricht sagt,
--   ob Geld fuer die grosse Zahlung bereitliegt}.
--   plpgsql: ruft weitere R__-fns (fn_loan_end_kind, fn_liquidity_snapshot); late-bound unabhaengig von der Reihenfolge.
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
    v_max    int;
    rc       finance.recurring_payments%ROWTYPE;
    v_pct    numeric;
    v_snap   jsonb;
    v_free   numeric;
    v_due_eur numeric;
    v_extra  jsonb := '{}'::jsonb;
    v_dates  date[];
BEGIN
    SELECT lo.*, la.currency, finance.fn_account_label(la.emoji, la.account_type, la.name) AS account_label
      INTO l
      FROM finance.loans lo JOIN finance.accounts la ON la.id = lo.loan_account_id
     WHERE lo.id = p_loan_id;
    IF NOT FOUND OR l.recurring_payment_id IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT * INTO v_pay FROM finance.fn_loan_projection(p_loan_id, finance.fn_loan_payoff_horizon(p_today), p_today);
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
    -- Kaestchen-Reihe: hoechstens finance.loan_end_max_fields Felder (eine Handy-Zeile)
    v_max := core.fn_config_require('finance', 'finance', 'loan_end_max_fields')::int;
    IF v_open IS NOT NULL AND v_open <= v_max THEN
        v_fields := LEAST(v_max, v_done + v_open);
        SELECT array_agg(d ORDER BY d) INTO v_dates FROM (
            (SELECT DISTINCT t.recurring_due_date AS d FROM finance.transactions t
              WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(l.recurring_payment_id))
                AND t.recurring_due_date IS NOT NULL
              ORDER BY 1 DESC LIMIT v_fields - v_open)
            UNION ALL
            (SELECT o.due_date FROM finance.fn_recurring_due_open(COALESCE(finance.fn_recurring_last_done(l.recurring_payment_id) + 1, DATE '1900-01-01'), v_due) o
              WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(l.recurring_payment_id))
              ORDER BY 1 LIMIT v_open)) x;
        -- das letzte Feld ist die letzte Rate (eine Schlussrate am Laufzeitende muss kein Raster-Termin sein)
        IF cardinality(v_dates) >= 1 THEN v_dates[cardinality(v_dates)] := v_due; END IF;
    END IF;
    v_pct := core.fn_config_require('finance', 'finance', 'loan_end_last_differs_pct')::numeric;
    IF v_kind.end_kind = 'final' THEN
        v_snap := finance.fn_liquidity_snapshot();
        v_due_eur := finance.fn_to_eur(v_amount, l.currency);
        IF NOT COALESCE((v_snap->>'has_fx_gap')::boolean, false) AND v_due_eur IS NOT NULL THEN
            v_free := GREATEST((v_snap->>'cash_eur')::numeric - (v_snap->>'emergency_eur')::numeric, 0);
            v_extra := jsonb_build_object('free_eur', v_free, 'final_missing_eur', GREATEST(v_due_eur - v_free, 0));
        ELSE
            v_extra := jsonb_build_object('free_eur', NULL, 'final_missing_eur', NULL);
        END IF;
    END IF;
    RETURN jsonb_build_object(
        'end_kind', v_kind.end_kind, 'may_refinance', v_kind.may_refinance,
        'remaining', v_open, 'fields', v_fields, 'filled', v_fields - v_open, 'field_dates', to_jsonb(v_dates),
        'last_due', v_due, 'last_amount', v_amount,
        'last_differs', v_kind.end_kind = 'full' AND v_amount IS NOT NULL AND rc.amount IS NOT NULL
                        AND v_amount <= abs(rc.amount) * (100 - v_pct) / 100,
        'rate', abs(rc.amount), 'monthly_freed', abs(rc.monthly_equivalent),
        'free_from', to_char(date_trunc('month', v_due) + interval '1 month', 'YYYY-MM'),
        'currency', l.currency, 'name', l.name, 'account_label', l.account_label, 'lender', NULLIF(btrim(l.lender), ''),
        'borrower_person_id', l.borrower_person_id) || v_extra;
END $$;
