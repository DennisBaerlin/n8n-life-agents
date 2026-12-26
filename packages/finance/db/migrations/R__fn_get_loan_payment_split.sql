-- ============================================================
-- fn_loan_installments_open (READ HELPER, STABLE) -- offene Raten eines Kredits, auch die eines pausierten von vor der Pause
--   fn_recurring_due_open nennt nur laufende Glieder. Eine Rate, die vor dem Pausieren faellig war, ist weiter geschuldet; ohne sie wuerde eine Zahlung
--   darauf ohne Termin gebucht und die Rate nach dem Fortsetzen ein zweites Mal angeboten. Termine ab paused_since entfallen (fn_resume_recurring_chain).
--   Eingabe: p_loan_id, p_from, p_until. Rueckgabe: (recurring_payment_id, due_date, amount = geplante Rate, positiv).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_installments_open(p_loan_id int, p_from date, p_until date)
RETURNS TABLE(recurring_payment_id int, due_date date, amount numeric) LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN QUERY
    WITH link AS (
        SELECT r.*, l.status = 'paused' AND r.status = 'paused' AS held FROM finance.loans l
          JOIN finance.recurring_payments r ON r.id IN (SELECT finance.fn_recurring_lineage(l.recurring_payment_id)) WHERE l.id = p_loan_id
    )
    SELECT o.recurring_payment_id, o.due_date, abs(k.amount) FROM finance.fn_recurring_due_open(p_from, p_until) o JOIN link k ON k.id = o.recurring_payment_id
    UNION ALL
    SELECT k.id, o.d, abs(k.amount)
      FROM link k
     CROSS JOIN LATERAL finance.fn_schedule_occurrences(k.first_payment_date, k.schedule_interval, k.schedule_unit, k.schedule_day_of_month, k.schedule_days_of_month,
                   GREATEST(p_from, k.valid_from), LEAST(p_until, k.paused_since - 1, k.valid_to - 1)) AS o(d)
     WHERE k.held AND k.paused_since IS NOT NULL AND k.first_payment_date <= p_until
       AND NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_payment_id = k.id AND t.recurring_due_date = o.d)
       AND NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id = k.id AND s.due_date = o.d);
END;
$$;

-- ============================================================
-- fn_get_loan_payment_split (READ) -- die eine Zins/Tilgungs-Formel einer Kreditrate
--   Gerufen von der HITL-Vorschau in tool_book_loan_payment (read-only, Tool-Cred finance_rw; auch unter
--   finance_ro lesbar), von fn_book_loan_payment (Buchung) und von fn_recurring_occurrence_amount (Erinnerung)
--   -> Karte, Erinnerung und Buchung zeigen garantiert dieselben Zahlen. Den Zins entscheidet fn_loan_allocate (ein
--   Monatszins je Termin mal Monate der Raten-Periode, auf die Restschuld an diesem Termin, genau einmal).
--   Tilgung = Rate - Zins; mit explizitem principal_amount: Zins = Rate - Tilgung.
--   Faelligkeits-Zuordnung: eine regulaere Rate (Betrag = geplante Rate eines Glieds der Raten-Kette, oder
--   die letzte Rate, die den Kredit genau abloest, oder Betrag einer geloeschten Buchung dieses Termins)
--   schliesst das naechstgelegene offene Vorkommen im Fenster payment_date - 1 Monat < due_date <= payment_date
--   + 14 Tage (auch ein paar Tage zu frueh bezahlt; gebucht wird auf dessen due_date, wie
--   fn_book_savings_plan_execution). Explizites due_date (Scheduler-Pfad) gewinnt; gestempelt wird die mitgegebene
--   recurring_payment_id (das Glied, dessen Vorkommen gebucht wird; Default = Kopf), "schon gebucht" gilt ueber
--   die ganze Vorgaenger-Kette und unabhaengig vom Belastungskonto. Aeltere offene Raten werden
--   nie still rueckdatiert; abweichende Betraege (Sondertilgung) bleiben ungestempelt. Offen ist auch eine Rate von vor einer Pause
--   (fn_loan_installments_open).
--   Ist principal_amount die ganze Zahlung und kostet der Kredit Zins, ist es nie die Rate, auch nicht bei gleichem Betrag.
--   Ohne Betrag (weniger Rueckfragen): payment_amount leer = die faellige Rate -- der Betrag
--   des naechstgelegenen offenen Vorkommens der Raten-Kette im selben Fenster (bzw. am expliziten due_date), bei der
--   letzten Rate der Abloesebetrag (Restschuld + Zins), wenn die volle Rate ueberzahlen wuerde. Ohne Raten-Kette oder
--   ohne offenes Vorkommen -> {ok:false} (Betrag nennen).
--   Eingabe jsonb: loan_id (Pflicht), payment_amount (opt), payment_date (ISO oder relativ, leer = heute),
--   principal_amount (opt), due_date (opt), recurring_payment_id (opt, Scheduler-Stempel), transaction_date (opt, ISO, Tag der Buchung;
--   nur von fn_book_loan_payment, dort schon aufgeloest).
--   Rueckgabe: {ok:true, payment_amount (gegeben oder abgeleitet), remaining_debt (vor der Rate), interest_portion,
--   principal_amount, matched_due_date, booking_date, interest_rate (NULL = Aufteilung genannt), recurring_payment_id (nur bei Zuordnung)} | korrigierbar
--   {ok:false, reason, ...betraege: payment/interest/principal = payment_amount/interest_portion/principal_amount,
--   remaining_debt} (Rate <= 0, unlesbare payment_amount/principal_amount (fn_resolve_numeric_inputs), keine faellige Rate, Tilgung < 0 oder > Rate, Unterzahlung,
--   Ueberzahlung inkl. payoff_amount = hoechster moeglicher Betrag, auch wenn erst die uebrigen Zahlungen den Kredit ins Guthaben braechten,
--   code 'payoff_first' (eine Abloesung deckt die Zahlung schon ab: erst sie zuruecknehmen), code 'already_booked', code 'invalid_date'). RAISE nur bei not-found.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_get_loan_payment_split(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_loan_id    INT     := (p->>'loan_id')::int;
    v_payment    NUMERIC := finance.fn_parse_numeric_or_null(p->>'payment_amount', false);
    v_date       DATE;
    v_principal  NUMERIC := finance.fn_parse_numeric_or_null(p->>'principal_amount', false);
    v_due        DATE;
    v_stamp_rp   INT     := NULLIF(p->>'recurring_payment_id', '')::int;
    v_loan       finance.loans%ROWTYPE;
    v_restschuld NUMERIC;
    v_interest   NUMERIC;
    v_match      DATE;      -- der Termin, dessen Rate diese Zahlung ist
    v_link       INT;       -- das Glied dieses Termins
    v_dates      JSONB;
    v_extra      BOOLEAN := false;
    v_payoff     INT;       -- Buchung der Abloesung, die noch steht
    v_add        JSONB;     -- diese Zahlung fuer fn_loan_try
    v_try        JSONB;
    v_max        NUMERIC;
    v_nums       JSONB;
BEGIN
    -- unlesbare Rate/Tilgung -> {ok:false}; die HITL-Vorschau ruft diese fn direkt mit der Tool-Eingabe
    v_nums := finance.fn_resolve_numeric_inputs(p, ARRAY['payment_amount', 'principal_amount']);
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
    p := v_nums->'p';
    -- relative Datumsangaben ("yesterday", "-3 days") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p, ARRAY['payment_date', 'due_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_date := COALESCE(NULLIF(p->>'payment_date', '')::date, core.fn_today());
    v_due  := NULLIF(p->>'due_date', '')::date;
    SELECT * INTO v_loan FROM finance.loans WHERE id = v_loan_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Loan % not found.', v_loan_id;
    END IF;

    SELECT GREATEST(-balance, 0) INTO v_restschuld
    FROM finance.account_balances WHERE account_id = v_loan.loan_account_id;
    SELECT min(y.id) INTO v_payoff FROM finance.transactions x JOIN finance.transactions y ON y.id = x.id OR y.group_id = x.group_id
     WHERE x.id = (SELECT max(t.id) FROM finance.transactions t WHERE t.account_id = v_loan.loan_account_id AND t.category = 'settlement' AND t.amount > 0);

    -- Genannte Faelligkeit schon gebucht? Unabhaengig vom Belastungskonto und vom Glied der Kette (der Unique-Index greift
    -- nur bei gleichem account_id + rp) -> laeuft in fn_book_loan_payment nach dem Lock.
    IF v_loan.recurring_payment_id IS NOT NULL AND v_due IS NOT NULL
       AND EXISTS (SELECT 1 FROM finance.transactions
                   WHERE recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_loan.recurring_payment_id))
                     AND recurring_due_date = v_due) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_booked',
            'reason', 'The loan installment due on ' || v_due || ' is already booked.');
    END IF;

    -- Ohne Betrag: die faellige Rate (eigener Zweig; kein Aufruf von fn_recurring_occurrence_amount, die ihrerseits
    -- diese fn ruft).
    IF v_payment IS NULL THEN
        IF v_loan.recurring_payment_id IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'This loan has no regular rate - ask the user for the payment amount.');
        END IF;
        SELECT o.recurring_payment_id, o.amount, o.due_date INTO v_link, v_payment, v_match
        FROM finance.fn_loan_installments_open(v_loan_id, COALESCE(v_due, (v_date - interval '1 month')::date + 1), COALESCE(v_due, v_date + 14)) o
        ORDER BY abs(o.due_date - v_date), o.due_date
        LIMIT 1;
        IF v_payment IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'No open installment of this loan is due around ' || v_date
                       || ' - ask the user for the payment amount (or whether it is already booked).');
        END IF;
        v_stamp_rp := COALESCE(v_stamp_rp, v_link);
        v_add := jsonb_build_object('amount', v_payment, 'due_date', v_match, 'recurring_payment_id', v_link);
        IF v_payoff IS NULL AND (finance.fn_loan_try(v_loan_id, v_add)->>'debt')::numeric < 0 THEN
            v_payment := COALESCE(finance.fn_loan_max_payment(v_loan_id, v_add), v_payment);   -- letzte Rate = Abloesebetrag
        END IF;
    END IF;

    IF v_payment <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Payment amount must be a positive number, got ' || v_payment || '.');
    END IF;
    -- Tilgung negativ oder groesser als die Rate -> Zins waere negativ.
    IF v_principal IS NOT NULL AND (v_principal < 0 OR v_principal > v_payment) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The principal portion ' || v_principal || ' must be between 0 and the payment amount '
                   || v_payment || ' (the rest is interest).',
            'principal', v_principal, 'payment', v_payment);
    END IF;

    -- Nur Tilgung, ausdruecklich: Eine Rate traegt bei einem verzinsten Kredit immer Zins, also ist es eine Sondertilgung. Die volle
    -- Abloese bleibt der letzten Rate zugeordnet.
    v_extra := v_match IS NULL AND v_due IS NULL AND v_principal IS NOT NULL AND v_principal = v_payment AND v_payment < v_restschuld
               AND finance.fn_loan_monthly_interest(v_restschuld, v_loan.interest_rate) > 0;

    -- Welche Rate ist es? Genannte Faelligkeit (Scheduler), sonst das naechstgelegene offene Vorkommen eines Ketten-Glieds mit genau
    -- dieser Rate: bis 1 Monat zurueck oder bis 14 Tage voraus (frueh bezahlt).
    IF v_loan.recurring_payment_id IS NOT NULL AND v_due IS NOT NULL THEN
        v_match    := v_due;
        v_stamp_rp := COALESCE(v_stamp_rp, v_loan.recurring_payment_id);
    ELSIF v_loan.recurring_payment_id IS NOT NULL AND v_match IS NULL AND NOT v_extra THEN
        SELECT o.due_date, o.recurring_payment_id INTO v_match, v_link
        FROM finance.fn_loan_installments_open(v_loan_id, (v_date - interval '1 month')::date + 1, v_date + 14) o
        WHERE CASE WHEN ROUND(v_payment, 2) = ROUND(o.amount, 2) THEN true
                   -- eine Rate mit abweichendem Betrag wurde geloescht und wird neu gebucht
                   WHEN EXISTS (SELECT 1 FROM finance.transaction_audit a WHERE (a.payload->>'loan_id')::int = v_loan_id AND a.payload->>'category' = 'loan_payment'
                                   AND (a.payload->>'recurring_due_date')::date = o.due_date AND -(a.payload->>'amount')::numeric = ROUND(v_payment, 2)) THEN true
                   -- letzte, kleinere Rate: loest die Zahlung den Kredit genau ab, ist sie die faellige Rate (dieselbe Regel wie
                   -- fn_recurring_occurrence_amount; sonst bliebe das Vorkommen offen)
                   ELSE v_restschuld > 0 AND (finance.fn_loan_try(v_loan_id, jsonb_build_object('amount', ROUND(v_payment, 2), 'principal', v_principal, 'due_date', o.due_date,
                                                  'recurring_payment_id', o.recurring_payment_id))->>'debt')::numeric = 0 END
        ORDER BY abs(o.due_date - v_date), o.due_date
        LIMIT 1;
        v_stamp_rp := COALESCE(v_link, v_stamp_rp);
    END IF;

    v_add := jsonb_build_object('amount', ROUND(v_payment, 2), 'principal', ROUND(v_principal, 2), 'due_date', v_match, 'recurring_payment_id', v_stamp_rp,
                                'date', COALESCE(NULLIF(p->>'transaction_date', '')::date, v_due, v_date));
    v_try := finance.fn_loan_try(v_loan_id, v_add);
    v_interest := CASE WHEN v_principal IS NULL THEN (v_try->>'interest_due')::numeric ELSE ROUND(v_payment - v_principal, 2) END;

    -- Unterzahlung: Rate deckt die Zinsen nicht.
    IF v_interest > v_payment THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Payment of ' || v_payment || ' does not cover the interest portion ('
                   || v_interest || '). Ask the user for a higher payment.',
            'interest', v_interest,
            'payment', v_payment);
    END IF;

    -- Ueberzahlung: der Kredit kaeme ins Guthaben, durch diese Zahlung allein oder weil sie die spaeteren mehr tilgen laesst.
    IF (v_try->>'debt')::numeric < 0 THEN
        IF v_payoff IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'payoff_first', 'remaining_debt', v_restschuld,
                'reason', 'This loan was paid off early (transaction id ' || v_payoff || '), and that payoff already covers the debt this payment would repay. '
                       || 'Void the payoff first, then book this payment, then book the payoff again. Tell the user all steps before you start.');
        END IF;
        v_max := finance.fn_loan_max_payment(v_loan_id, v_add);
        v_interest := CASE WHEN v_principal IS NULL THEN COALESCE((finance.fn_loan_try(v_loan_id, v_add || jsonb_build_object('amount', v_max))->>'interest')::numeric, 0) ELSE v_interest END;
        RETURN jsonb_build_object('ok', false,
            'reason', 'Payment would overpay the loan by ' || -(v_try->>'debt')::numeric || ': the remaining debt is ' || v_restschuld || '. '
                   || CASE WHEN v_max IS NULL THEN 'No amount fits here - ask the user whether this payment is already booked.'
                           ELSE 'The payoff amount is ' || v_max || ' (including interest ' || v_interest || '). Ask the user whether to book the payoff instead.' END,
            'remaining_debt', v_restschuld,
            'interest', v_interest)
            || CASE WHEN v_max IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('payoff_amount', v_max) END;
    END IF;

    RETURN jsonb_build_object('ok', true,
        'payment_amount',       v_payment,
        'remaining_debt',       v_restschuld,
        'interest_portion',     v_interest,
        'principal_amount',     v_payment - v_interest,
        'interest_rate',        v_try->'rate_pct',
        'matched_due_date',     COALESCE(v_match, v_due),
        'booking_date',         COALESCE(v_match, v_due, v_date),
        'recurring_payment_id', CASE WHEN v_match IS NOT NULL OR v_due IS NOT NULL THEN v_stamp_rp END);
END;
$$;
