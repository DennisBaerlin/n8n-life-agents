-- ============================================================
-- fn_set_loan (ATOMIC WRITE)
--   Aendert Konditionen/Status eines bestehenden Kredits. Partielles Update (leer = unveraendert; Leeren geht nicht).
--   Zins/Tilgung je Rate liefert finance.loan_overview live aus der Restschuld.
--   Rate / Abbuchungstag: stehen nur an der Raten-Kette. Eine Aenderung laeuft ueber
--   fn_change_owned_terms: Korrektur direkt nach der Anlage oder an einer geplanten Aenderung in place, sonst ein neues Glied ab effective_from
--   (Default: naechster noch nicht erledigter Termin) -- die alte Rate bleibt Historie (in place ueberschrieben
--   verschoebe ein neuer Tag das Raster gebuchter Termine). Aendern sich Termine, auch beim Fortsetzen, werden gebuchte Zahlungen neu
--   aufgeteilt (fn_loan_rescheduled, Zeilen in card_lines; kaeme der Kredit dadurch ins Guthaben: code overpaid). Kredit ohne Raten-Kette + Rate -> neue Kette ab
--   effective_from (Pflicht: Termin der ersten Rate); ohne genannten Status wird der Kredit dabei aktiv.
--   Ursprungswerte: original_amount / disbursement_date nur bei einem Kredit, der zum Stichtag eroeffnet wurde
--   (Kreditkonto mit opening_balance_date, ohne eigenes Auszahlungskonto) -- dort haengt keine Buchung daran. Bei einem
--   frischen Kredit stecken sie in der Eroeffnungs-/Auszahlungsbuchung -> {ok:false}. Guards: Datum nicht in der Zukunft
--   und nicht nach dem Eroeffnungs-Stichtag, Betrag nicht unter der Eroeffnungs-Restschuld.
--   Laufzeit: term_end_date (Laufzeitende), interest_rate_fixed_until; Spiegel von CHECK finance_loans_term_end_chk.
--   Namen: eine Umbenennung fuehrt 'Kreditrate <Name>' (Raten-Kette, fn_rename_owned_recurring) und das Kreditkonto
--   'Kredit <Name>' mit.
--   Status-Kaskade: paused/paid_off/refinanced -> alle noch laufenden Glieder der Kette 'paused'.
--   Wieder aktiv (Vorbild fn_set_insurance): erst laeuft die Raten-Kette ab heute wieder (fn_resume_owned_chain, mit neuem Tag
--   fn_resume_recurring_terms), dann gilt der Rest des Aufrufs. Raten der Pause werden uebersprungen, nicht nachgefordert; Zinsen, die
--   die Bank fuer die Pause berechnet, stehen nicht in der Restschuld. Eine Ablehnung rollt alles zurueck.
--   Zins mit Stichtag (effective_from): Steht noch eine Rate zum alten Zins im Weg (fn_loan_interest_switch), wird er abgelehnt (code
--   interest_not_yet); ohne Stichtag, mit unveraendertem Zins oder ohne solche Rate gilt er sofort. Er kommt immer allein: Zusammen mit
--   Rate, Tag oder Status verschoebe jede andere Ablehnung oder das Fortsetzen ab heute auch seinen Stichtag (code interest_alone).
--   Ausnahme: Ein Kredit ohne Rate braucht effective_from fuer die erste; liegt sie heute oder frueher, gilt der Zins mit ihr.
--   Umschuldung laeuft ueber fn_settle_loan: 'refinanced' mit Restschuld -> code use_replacement; ersetzter Kredit -> code loan_replaced.
--   Eingabe jsonb: loan_id (vom Werkzeug aufgeloest), name, lender, borrower_person_id (Slug; leer=unveraendert),
--   interest_rate, interest_rate_fixed_until, term_end_date, monthly_annuity, schedule_day_of_month, effective_from,
--   original_amount, disbursement_date, status, notes.
--   RUECKGABE: {ok:true, loan_id, recurring_payment_id (Kopf), split, previous_id (nur bei Split), effective_from (nur
--   bei Raten-/Tagesaenderung, ebenso previous_amount = bisherige Rate, previous_planned = true, wenn sie selbst erst geplant war,
--   earlier_planned, later_planned und card_lines aus fn_change_owned_terms; derselbe Abbuchungstag ist keine Aenderung), balance_at_fixed_until, balance_at_term_end (voraussichtliche Restschuld, loan_overview),
--   effective (aufgeloeste relative Daten); nach dem Fortsetzen next_due + next_due_amount (naechste Rate) und card_lines mit den
--   uebersprungenen Terminen}.
--   Korrigierbar (nicht aufloesbares Datum -> code invalid_date, unlesbare Zahl (fn_resolve_numeric_inputs), neg. Zins, Rate<=0, aktiv ohne Rate, Rate ohne ersten Termin, unbekannter status, paid_off mit Restschuld -> code use_settle_tool (tool_settle_loan bucht die Abloese), neue Rate unter
--   dem Monatszins der Restschuld -> {interest, payment}, neuer Zins, den eine offene oder geplante Rate nicht deckt (fn_loan_rate_uncovered), Ursprungswerte bei frischem Kredit / Datum in der Zukunft /
--   Betrag unter der Eroeffnungs-Restschuld, Laufzeit-Widerspruch, Split-Guards, planned_change/already_booked (fn_recurring_change_target), interest_rate mit zu vielen
--   Nachkommastellen oder zu gross (fn_rate_precision_reason), ungueltiger schedule_day_of_month (fn_schedule_dom_reason),
--   wieder aktiv ohne Restschuld (no_debt_left), mit Stichtag in der Pause (during_pause) oder erst ab einem spaeteren Tag (resumes_today),
--   Zins mit Stichtag neben Rate, Tag oder Status (interest_alone) oder vor einer Rate zum alten Zins (interest_not_yet + remind_on),
--   kein Wert weicht vom Bestand ab ->
--   {no_change:true}) -> {ok:false} ohne Write.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_loan(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id          INT      := (p->>'loan_id')::int;
    v_irate       NUMERIC  := finance.fn_parse_numeric_or_null(p, 'interest_rate', false);
    v_annuity     NUMERIC  := finance.fn_parse_numeric_or_null(p, 'monthly_annuity', true);
    v_dom         SMALLINT := NULLIF(p->>'schedule_day_of_month', '')::smallint;
    v_eff_from    DATE;
    v_amount      NUMERIC  := finance.fn_parse_numeric_or_null(p, 'original_amount', true);
    v_disb        DATE;
    v_status      finance.loan_status;   -- Cast erst nach dem Enum-Guard
    v_reason      TEXT     := finance.fn_enum_reason('finance.loan_status'::regtype, p->>'status', 'status');
    v_today       DATE     := core.fn_today();
    v_loan        finance.loans%ROWTYPE;
    v_cur_amount  NUMERIC;
    v_eff_status  finance.loan_status;
    v_eff_annuity NUMERIC;
    v_interest    NUMERIC;
    v_fixed       DATE;
    v_term_end    DATE;
    v_name        TEXT;
    v_rp          INT;
    v_chg         JSONB    := '{}'::jsonb;
    v_ov          RECORD;
    v_dates       JSONB;
    v_nums        JSONB;
    v_tgt         JSONB;
    v_resume      JSONB;
    v_res         JSONB;
    v_new_dom     SMALLINT;
    v_alone       JSONB;     -- gesetzt = neuer Zins mit Stichtag; die Antwort, falls der Aufruf auch Rate, Tag oder Status aendert
    v_later       JSONB;
    v_split       JSONB;     -- Aufteilung der Kredit-Zahlungen davor
BEGIN
    -- unlesbare Zahl -> {ok:false}; sonst bliebe der alte Wert still stehen (leer = unveraendert)
    v_nums := finance.fn_resolve_numeric_inputs(p, ARRAY['monthly_annuity', 'original_amount'], ARRAY['interest_rate']);
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
    p := v_nums->'p';
    -- relative Datumsangaben ("in 1 month", "+10 years") -> ISO; nicht aufloesbar -> {ok:false,
    -- code:'invalid_date'}. Vor der no_change-Pruefung: ein aufgeloestes Datum vergleicht wie ein ISO-Datum.
    v_dates := core.fn_resolve_input_dates(p,
                   ARRAY['effective_from', 'disbursement_date', 'interest_rate_fixed_until', 'term_end_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_eff_from := NULLIF(p->>'effective_from', '')::date;
    v_disb     := NULLIF(p->>'disbursement_date', '')::date;
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    v_status := NULLIF(p->>'status', '')::finance.loan_status;
    IF finance.fn_schedule_dom_reason(v_dom) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(v_dom));
    END IF;
    -- Saldo vor der Kredit-Zeile sperren, wie jede Kredit-Buchung; andersherum verklemmten sich beide
    PERFORM 1 FROM finance.account_balances b WHERE b.account_id = (SELECT loan_account_id FROM finance.loans WHERE id = v_id) FOR UPDATE;
    SELECT * INTO v_loan FROM finance.loans WHERE id = v_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Loan % not found.', v_id;
    END IF;
    v_rp := v_loan.recurring_payment_id;
    IF v_irate <> v_loan.interest_rate AND v_eff_from IS NOT NULL THEN
        v_alone := jsonb_build_object('ok', false, 'code', 'interest_alone', 'reason',
            'Nothing was changed. A new interest rate with a day goes in a call of its own. Do not ask the user about splitting it, make both calls: first '
            || 'again without interest_rate and interest_rate_fixed_until. When that is settled, only the loan, interest_rate ' || trim_scale(v_irate)
            || COALESCE(', interest_rate_fixed_until ' || NULLIF(p->>'interest_rate_fixed_until', ''), '') || ' and effective_from ' || v_eff_from
            || ' - this day stays, whatever day the first call ends up with. If it is not clear that the day is also meant for the interest, ask the user first '
            || 'from which day the new interest applies.');
    END IF;

    IF v_loan.replaced_by_loan_id IS NOT NULL AND v_status <> v_loan.status THEN
        RETURN jsonb_build_object('ok', false, 'code', 'loan_replaced', 'reason',
            'This loan was refinanced: "' || (SELECT name FROM finance.loans WHERE id = v_loan.replaced_by_loan_id) || '" carries its debt now. '
                   || 'Nothing was changed. If the refinancing was recorded by mistake, void its booking on the old loan account first (tool_void_transaction).');
    END IF;
    -- ohne Restschuld nie wieder aktiv, auch nicht ueber "pausiert" oder mit einer neuen Rate
    IF v_loan.status <> 'active' AND (v_status = 'active' OR (v_status IS NULL AND v_rp IS NULL AND v_annuity IS NOT NULL))
       AND COALESCE((SELECT b.balance FROM finance.account_balances b WHERE b.account_id = v_loan.loan_account_id), 0) >= 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'no_debt_left',
            'reason', 'This loan has no remaining debt, so there is no rate left to pay and it cannot be active again. Nothing was changed. '
                   || 'If the payoff was recorded by mistake, undo that booking first.');
    END IF;

    IF v_status = 'active' AND v_rp IS NOT NULL AND (v_loan.status <> 'active' OR EXISTS (
           SELECT 1 FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_rp))
              AND r.status = 'paused' AND (r.valid_to IS NULL OR r.valid_to > v_today))) THEN
        IF v_alone IS NOT NULL THEN RETURN v_alone; END IF;
        SELECT NULLIF(v_dom, COALESCE(r.schedule_day_of_month, extract(day FROM r.first_payment_date)::smallint)) INTO v_new_dom
          FROM finance.recurring_payments r WHERE r.id = finance.fn_recurring_current(v_rp, v_today);
        -- auch die Rate, die am Stichtag und am Tag davor ohnehin gilt, meint mit "ab 1. Maerz" den Beginn; eine geplante zu bestaetigen nicht
        IF v_eff_from > v_today AND (v_annuity IS NULL OR v_new_dom IS NOT NULL OR v_annuity = ALL (
               SELECT abs(r.amount) FROM finance.recurring_payments r
                WHERE r.id IN (finance.fn_recurring_current(v_rp, v_eff_from), finance.fn_recurring_current(v_rp, v_eff_from - 1)))) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'resumes_today',
                'reason', 'Setting the loan active resumes its rate from today, not from ' || v_eff_from || '. Nothing was changed. Ask the user: '
                       || 'resume it now (call again without effective_from), or stay paused and set it active on that day.');
        END IF;
        v_split := finance.fn_loan_split_state(ARRAY[v_id]);
        BEGIN
            PERFORM finance.fn_loan_reallocate(v_id, true);
            v_resume := CASE WHEN v_new_dom IS NOT NULL THEN finance.fn_resume_recurring_terms(v_rp, v_today, NULL, v_new_dom, NULL) END;
            v_resume := CASE WHEN v_resume IS NULL THEN finance.fn_resume_owned_chain(v_rp, false)
                             ELSE v_resume || '{"resumed":true}'::jsonb END;
            v_res := v_resume;
            IF (v_resume->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'rate could not be resumed';
            END IF;
            v_rp := (v_resume->>'recurring_payment_id')::int;
            IF v_eff_from < v_today AND (v_new_dom IS NOT NULL OR v_resume ? 'from' OR EXISTS (
                   SELECT 1 FROM finance.recurring_payment_skips s WHERE s.paused AND s.due_date >= v_eff_from
                      AND s.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp)))) THEN
                v_eff_from := GREATEST(v_today, finance.fn_recurring_last_done(v_rp) + 1);
                v_res := jsonb_build_object('ok', false, 'code', 'during_pause', 'earliest_from', v_eff_from,
                    'reason', 'This loan is ' || v_loan.status || ' and runs again only from today, so nothing can apply from '
                           || (p->>'effective_from') || '. Nothing was changed. The earliest day is ' || v_eff_from || ' - tell the user, then call again '
                           || 'without effective_from' || CASE WHEN v_annuity IS NOT NULL AND v_new_dom IS NULL THEN ' or with a later day they name.' ELSE '.' END);
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'effective date during the pause';
            END IF;
            UPDATE finance.loans SET status = 'active', recurring_payment_id = v_rp WHERE id = v_id;
            v_split := finance.fn_loan_rescheduled(v_id, v_split, 'resume');
            IF v_split ? 'reason' THEN
                v_res := v_split;
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'loan would be overpaid';
            END IF;
            IF v_new_dom IS NOT NULL THEN   -- das neue Glied kann erst im Folgemonat beginnen; es ist selbst keine geplante Aenderung
                v_resume := v_resume || jsonb_build_object('from', (SELECT r.valid_from FROM finance.recurring_payments r WHERE r.id = v_rp));
            END IF;
            v_res := finance.fn_set_loan(p - CASE WHEN v_new_dom IS NOT NULL   -- den Beginn mit dem neuen Tag hat das Fortsetzen bestimmt
                         THEN ARRAY['status', 'schedule_day_of_month', 'effective_from'] ELSE ARRAY['status'] END);
            IF (v_res->>'no_change')::boolean THEN   -- sonst aendert sich nichts, er laeuft nur wieder
                SELECT jsonb_build_object('ok', true, 'loan_id', v_id, 'recurring_payment_id', v_rp,
                                          'balance_at_fixed_until', o.balance_at_fixed_until_projected, 'balance_at_term_end', o.balance_at_term_end_projected)
                  INTO v_res FROM finance.loan_overview o WHERE o.id = v_id;
            END IF;
            IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'change refused';
            END IF;
        EXCEPTION WHEN SQLSTATE 'FN001' THEN
            RETURN v_res;
        END;
        IF v_new_dom IS NOT NULL THEN
            v_res := v_res - 'previous_planned';
        END IF;
        v_resume   := finance.fn_resumed_chain_fold(v_resume, v_res, false);
        v_resume   := v_resume || jsonb_build_object('card_lines', COALESCE(v_resume->'card_lines', v_res->'card_lines', '[]'::jsonb) || (v_split->'card_lines'));
        v_eff_from := (v_resume->>'first_due')::date;
        RETURN v_res || jsonb_strip_nulls(jsonb_build_object('next_due', v_eff_from, 'next_due_amount',   -- wie gebucht: die letzte Rate kann kleiner sein
                            abs(finance.fn_recurring_occurrence_amount(finance.fn_recurring_current((v_res->>'recurring_payment_id')::int, v_eff_from), v_eff_from))))
            || (v_resume - 'first_due' - 'first_due_amount') || jsonb_build_object('effective', (v_nums->'resolved') || (v_dates->'resolved'));
    END IF;

    -- Rate/Tag: verglichen wird mit dem Glied, das gemeint ist (auch eine geplante Aenderung)
    IF v_rp IS NOT NULL AND (v_annuity IS NOT NULL OR v_dom IS NOT NULL) THEN
        v_tgt := finance.fn_recurring_change_target(v_rp, v_eff_from);
        IF NOT (v_tgt->>'ok')::boolean THEN RETURN COALESCE(v_alone, v_tgt); END IF;
        v_dom := NULLIF(v_dom, (v_tgt->>'dom')::smallint);   -- derselbe Tag ist keine Aenderung
    END IF;
    SELECT abs(amount) INTO v_cur_amount FROM finance.recurring_payments
     WHERE id = COALESCE((v_tgt->>'id')::int, finance.fn_recurring_current(v_rp, COALESCE(v_eff_from, v_today)));

    -- Korrigierbare Guards
    -- "abbezahlt" mit offener Restschuld nur ueber fn_settle_loan: nur dort entsteht die Abloese-Buchung, die die
    -- Restschuld auf 0 bringt (sonst bliebe sie am Kreditkonto stehen, waehrend der Kredit als erledigt gilt)
    IF v_status = 'paid_off' AND v_loan.status <> 'paid_off'
       AND COALESCE((SELECT b.balance FROM finance.account_balances b WHERE b.account_id = v_loan.loan_account_id), 0) < 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'use_settle_tool',
            'reason', 'The loan still has a remaining debt - record the payoff with tool_settle_loan (it books the final payment and marks the loan paid off).');
    END IF;
    -- ebenso "umgeschuldet": Der Status allein liesse die alte Schuld neben der neuen stehen
    IF v_status = 'refinanced' AND EXISTS (SELECT 1 FROM finance.account_balances b WHERE b.account_id = v_loan.loan_account_id AND b.balance < 0) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'use_replacement', 'reason',
            'The status alone would leave the old debt standing next to the new one. Record the new loan first (tool_create_loan, if it is not there yet), '
                   || 'then call tool_settle_loan for this loan with new_loan_name = the new loan. No money left an account, so do not ask for one.');
    END IF;
    IF v_irate IS NOT NULL AND v_irate < 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'Interest rate must not be negative, got ' || v_irate || '.');
    END IF;
    -- numeric(6,4) kuerzte > 4 Nachkommastellen still bzw. warf ab 100 Overflow
    v_reason := finance.fn_rate_precision_reason(v_irate, 'Interest rate');
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    IF v_annuity IS NOT NULL AND v_annuity <= 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'Monthly annuity must be positive when given, got ' || v_annuity || '.');
    END IF;
    IF v_rp IS NULL AND v_annuity IS NULL AND v_dom IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'This loan has no rate yet - give the monthly rate and the date of its first debit (effective_from) together with the debit day.');
    END IF;
    IF v_rp IS NULL AND v_annuity IS NOT NULL AND v_eff_from IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'This loan has no rate yet - give the date of the first debit of the new rate (effective_from).');
    END IF;

    -- Zins mit Stichtag: allein, und nicht solange eine offene Rate den alten traegt
    IF v_alone IS NOT NULL THEN
        IF (v_rp IS NOT NULL OR v_eff_from > v_today) AND (v_status <> v_loan.status OR v_dom IS NOT NULL
               OR COALESCE(v_annuity <> v_cur_amount, v_annuity IS NOT NULL)) THEN
            RETURN v_alone;
        END IF;
        v_later := finance.fn_loan_interest_switch(v_id, v_rp, v_eff_from, v_irate,
                       NULLIF(NULLIF(p->>'interest_rate_fixed_until', '')::date, v_loan.interest_rate_fixed_until));
        IF v_later IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'interest_not_yet', 'remind_on', v_later->'remind_on',
                'reason', 'Nothing was changed; for anything else in this call, call again without interest_rate and interest_rate_fixed_until. ' || (v_later->>'text'));
        END IF;
    END IF;

    -- Ursprungswerte: nur bei einem zum Stichtag eroeffneten Kredit ohne eigenes Auszahlungskonto (keine Buchung haengt daran)
    v_res := finance.fn_loan_origin_refusal(v_id, v_amount, v_disb);
    IF v_res IS NOT NULL THEN RETURN v_res; END IF;

    -- Laufzeit (Spiegel CHECK finance_loans_term_end_chk)
    v_fixed    := COALESCE(NULLIF(p->>'interest_rate_fixed_until', '')::date, v_loan.interest_rate_fixed_until);
    v_term_end := COALESCE(NULLIF(p->>'term_end_date', '')::date, v_loan.term_end_date);
    IF v_term_end IS NOT NULL AND (v_term_end < v_fixed OR v_term_end < COALESCE(v_disb, v_loan.disbursement_date)) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The end of the term (' || v_term_end || ') must not be before the end of the fixed-interest period '
                   || 'or the payout date.');
    END IF;

    -- Korrigierbar: aktiver Kredit braucht eine Rate (CHECK finance_loans_active_needs_annuity: aktiv <=> Raten-Kette).
    v_eff_annuity := COALESCE(v_annuity, v_cur_amount);
    v_eff_status  := COALESCE(v_status,
                              CASE WHEN v_rp IS NULL AND v_annuity IS NOT NULL THEN 'active'::finance.loan_status END,
                              v_loan.status);
    IF v_eff_status = 'active' AND v_eff_annuity IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'An active loan needs a monthly annuity. Provide monthly_annuity (with effective_from) or set the loan to paused.');
    END IF;
    -- Korrigierbar: Die neue Rate muss den Monatszins der Restschuld je Raten-Periode decken (dieselbe Formel + derselbe
    -- Perioden-Faktor wie jede Buchung). Einen neuen Zins muessen alle offenen Raten decken: nach dem Schreiben, fn_loan_rate_uncovered.
    IF v_annuity IS NOT NULL THEN
        SELECT finance.fn_loan_monthly_interest(-balance, COALESCE(v_irate, v_loan.interest_rate),
                   finance.fn_loan_period_months(v_rp)) INTO v_interest
        FROM finance.account_balances WHERE account_id = v_loan.loan_account_id;
        IF v_annuity < v_interest THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The monthly rate ' || v_annuity || ' does not cover the monthly interest ' || v_interest
                       || ' on the remaining debt - check the rate and the interest rate.'
                       || CASE WHEN v_irate IS NULL THEN ' It is measured at the stored ' || trim_scale(v_loan.interest_rate) || '% interest. If a lower one '
                               || 'starts too, that goes first: once it can be saved, set it and then this rate (name both in a reminder).' ELSE '' END,
                'interest', v_interest, 'payment', v_annuity);
        END IF;
    END IF;

    -- Korrigierbar: nichts weicht vom Bestand ab -> {ok:false, no_change} ohne Write. Der
    -- Probelauf meldet das vor der Karte; ein wiederholter Aufruf mit denselben Werten zeigt keine zweite Karte.
    IF NOT (COALESCE(NULLIF(p->>'name', ''), v_loan.name) IS DISTINCT FROM v_loan.name
         OR COALESCE(NULLIF(p->>'lender', ''), v_loan.lender) IS DISTINCT FROM v_loan.lender
         OR COALESCE(NULLIF(p->>'borrower_person_id', ''), v_loan.borrower_person_id) IS DISTINCT FROM v_loan.borrower_person_id
         OR COALESCE(v_irate, v_loan.interest_rate) IS DISTINCT FROM v_loan.interest_rate
         OR v_fixed IS DISTINCT FROM v_loan.interest_rate_fixed_until
         OR v_term_end IS DISTINCT FROM v_loan.term_end_date
         OR COALESCE(v_amount, v_loan.original_amount) IS DISTINCT FROM v_loan.original_amount
         OR COALESCE(v_disb, v_loan.disbursement_date) IS DISTINCT FROM v_loan.disbursement_date
         OR v_eff_status IS DISTINCT FROM v_loan.status
         OR COALESCE(NULLIF(p->>'notes', ''), v_loan.notes) IS DISTINCT FROM v_loan.notes
         OR (v_annuity IS NOT NULL AND v_annuity IS DISTINCT FROM v_cur_amount)
         OR v_dom IS NOT NULL) THEN
        RETURN jsonb_build_object('ok', false, 'no_change', true,
            'reason', 'Nothing to change: the loan already has exactly these values - the earlier change is saved. '
                   || 'Do not call tool_set_loan again for it.');
    END IF;

    v_split := finance.fn_loan_split_state(ARRAY[v_id]);
    BEGIN
        PERFORM finance.fn_loan_reallocate(v_id, true);   -- vor einem neuen Zins: Altbestand wird am bisherigen erkannt
        -- Rate / Abbuchungstag: neue Kette bzw. Aenderung ueber die Kette (Historie)
        IF v_rp IS NULL AND v_annuity IS NOT NULL THEN
            v_rp := finance.fn_add_recurring_payment(
                v_loan.debit_account_id, -v_annuity, left('Kreditrate ' || COALESCE(NULLIF(p->>'name', ''), v_loan.name), 100),
                1::smallint, 'month'::finance.schedule_unit, v_dom, v_eff_from,
                GREATEST(finance.fn_recurring_valid_from(v_loan.debit_account_id, v_eff_from),
                         finance.fn_recurring_valid_from(v_loan.loan_account_id, v_eff_from)),
                NULL, NULL, NULL);
            v_chg := jsonb_build_object('split', false, 'effective_from', v_eff_from);
        ELSIF v_rp IS NOT NULL AND ((v_annuity IS NOT NULL AND v_annuity IS DISTINCT FROM v_cur_amount) OR v_dom IS NOT NULL) THEN
            v_chg := finance.fn_change_owned_terms(v_rp, v_eff_from, -v_annuity, NULL, NULL, v_dom);
            IF (v_chg->>'ok')::boolean IS DISTINCT FROM true THEN
                RETURN v_chg;
            END IF;
            v_rp := (v_chg->>'recurring_payment_id')::int;
        END IF;

        v_name := COALESCE(NULLIF(p->>'name', ''), v_loan.name);
        UPDATE finance.loans SET
            name                      = v_name,
            lender                    = COALESCE(NULLIF(p->>'lender', ''), lender),
            borrower_person_id        = COALESCE(NULLIF(p->>'borrower_person_id', ''), borrower_person_id),  -- Slug; leer=unveraendert
            interest_rate             = COALESCE(v_irate, interest_rate),
            interest_rate_fixed_until = v_fixed,
            term_end_date             = v_term_end,
            original_amount           = COALESCE(v_amount, original_amount),
            disbursement_date         = COALESCE(v_disb, disbursement_date),
            recurring_payment_id      = v_rp,
            status                    = v_eff_status,
            notes                     = COALESCE(NULLIF(p->>'notes', ''), notes)
        WHERE id = v_id;

        IF v_chg <> '{}'::jsonb THEN
            v_split := finance.fn_loan_rescheduled(v_id, v_split, CASE WHEN v_loan.recurring_payment_id IS NULL THEN 'first' ELSE 'change' END, (v_chg->>'effective_from')::date);
            IF v_split ? 'reason' THEN
                v_res := v_split;
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'loan would be overpaid';
            END IF;
            v_chg := v_chg || jsonb_build_object('card_lines', COALESCE(v_chg->'card_lines', '[]'::jsonb) || (v_split->'card_lines'));
        END IF;

        -- Namenskopien mitfuehren (Raten-Kette + Kreditkonto); Kreditgeber-Kopie am Kreditkonto (accounts.bank, Kuerzel der
        -- Mini-App) nur, solange sie noch die alte Kopie ist
        PERFORM finance.fn_rename_owned_recurring(v_rp, 'Kreditrate', v_loan.name, v_name);
        IF v_name IS DISTINCT FROM v_loan.name THEN
            UPDATE finance.accounts SET name = left('Kredit ' || v_name, 100)
             WHERE id = v_loan.loan_account_id AND name = 'Kredit ' || v_loan.name;
        END IF;
        IF NULLIF(p->>'lender', '') IS DISTINCT FROM v_loan.lender AND NULLIF(p->>'lender', '') IS NOT NULL THEN
            UPDATE finance.accounts SET bank = p->>'lender'
             WHERE id = v_loan.loan_account_id AND bank IS NOT DISTINCT FROM v_loan.lender;
        END IF;

        -- Status-Kaskade auf alle noch laufenden Glieder der Kette (auch eine eben angelegte Kette eines pausierten Kredits); eine pausierte
        -- Kette wieder aufnehmen: oben
        IF v_rp IS NOT NULL AND (v_status IS NOT NULL OR v_loan.recurring_payment_id IS NULL) THEN
            UPDATE finance.recurring_payments
               SET status = CASE WHEN v_eff_status = 'active' THEN 'active' ELSE 'paused' END::finance.payment_status
             WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))
               AND (valid_to IS NULL OR valid_to > v_today);
        END IF;

        IF v_irate <> v_loan.interest_rate THEN
            v_res := finance.fn_loan_rate_uncovered(v_id);
            IF v_res IS NOT NULL THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'an open rate does not cover the new interest';
            END IF;
        END IF;
    EXCEPTION WHEN SQLSTATE 'FN001' THEN
        RETURN v_res;
    END;

    SELECT balance_at_fixed_until_projected, balance_at_term_end_projected INTO v_ov
      FROM finance.loan_overview WHERE id = v_id;

    RETURN jsonb_build_object('ok', true, 'loan_id', v_id, 'recurring_payment_id', v_rp)
        || jsonb_strip_nulls(jsonb_build_object(
               'split', v_chg->'split', 'previous_id', v_chg->'previous_id', 'effective_from', v_chg->'effective_from',
               'previous_amount', CASE WHEN v_chg <> '{}'::jsonb THEN v_cur_amount END,
               'previous_planned', CASE WHEN v_chg <> '{}'::jsonb THEN v_tgt->'planned' END,
               'earlier_planned', v_chg->'earlier_planned', 'later_planned', v_chg->'later_planned', 'card_lines', v_chg->'card_lines'))
        || jsonb_build_object('balance_at_fixed_until', v_ov.balance_at_fixed_until_projected,
                              'balance_at_term_end', v_ov.balance_at_term_end_projected,
                              'effective', (v_nums->'resolved') || (v_dates->'resolved'));
END;
$$;
