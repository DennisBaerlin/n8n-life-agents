-- ============================================================
-- fn_loan_interest_due_date (READ HELPER, STABLE) -- zu welcher Rate gehoert der Zins einer Zahlung an diesem Tag?
--   Der juengste Termin der Raten-Kette in den p_months Monaten bis p_on, sonst der naechste in der Periode danach. Gefragt wird der
--   Rhythmus, nicht der Zustand: Auch ein uebersprungener (Kontoabgleich, Pause) oder pausierter Termin zaehlt, sonst wechselte eine
--   Zahlung nachtraeglich zum naechsten Termin und dessen Zins entfiele. So finden Zahlung, Rate und Storno dieselbe Antwort.
--   Eingabe: p_loan_id, p_on, p_months (Monate je Raten-Periode). Rueckgabe: date, NULL ohne Termin in der Naehe.
--   Tests: tests/db/finance/test_fn_get_loan_payment_split.sql (Z1-Z12)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_interest_due_date(p_loan_id int, p_on date, p_months numeric)
RETURNS date LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (WITH chain AS (
        SELECT finance.fn_recurring_lineage(l.recurring_payment_id) AS id FROM finance.loans l WHERE l.id = p_loan_id
    ), span AS (
        SELECT (p_on - p_months * interval '1 month')::date AS after, (p_on + p_months * interval '1 month')::date AS until
    ), occ AS (
        SELECT o.d AS due_date
          FROM span, finance.recurring_payments r
         CROSS JOIN LATERAL finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month,
                       r.schedule_days_of_month, GREATEST(span.after + 1, r.valid_from), LEAST(span.until, r.valid_to - 1)) AS o(d)
         WHERE r.id IN (SELECT id FROM chain) AND r.first_payment_date <= span.until
        UNION
        SELECT t.recurring_due_date FROM span, finance.transactions t
         WHERE t.recurring_payment_id IN (SELECT id FROM chain) AND t.recurring_due_date > span.after AND t.recurring_due_date <= span.until
    )
    SELECT COALESCE(max(due_date) FILTER (WHERE due_date <= p_on), min(due_date) FILTER (WHERE due_date > p_on)) FROM occ);
END;
$$;

-- ============================================================
-- fn_loan_interest_due (READ HELPER, STABLE) -- der Zins, den die Rate dieses Termins noch traegt
--   Basis ist die Restschuld am Termin: heutige Restschuld + alles, was seitdem getilgt wurde (eine Rate zaehlt mit ihrem Termin, nicht
--   mit dem Tag der Abbuchung). Davon ab geht Zins, den eine Zahlung ohne Termin fuer diese Rate schon gezahlt hat.
--   Eingabe: p_loan_id, p_due, p_months (Monate je Raten-Periode). Rueckgabe: numeric >= 0.
--   Tests: tests/db/finance/test_fn_get_loan_payment_split.sql (Z1-Z7, letzte Rate)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_interest_due(p_loan_id int, p_due date, p_months numeric)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT GREATEST(0, finance.fn_loan_monthly_interest(GREATEST(-b.balance, 0) + repaid.amount, l.interest_rate, p_months) - paid.amount)
      FROM finance.loans l
      JOIN finance.account_balances b ON b.account_id = l.loan_account_id
     CROSS JOIN LATERAL (
        SELECT COALESCE(sum(t.amount), 0) AS amount
          FROM finance.transactions t
          LEFT JOIN finance.transactions pay ON pay.group_id = t.group_id AND pay.category = 'loan_payment' AND pay.loan_id = l.id
         WHERE t.account_id = l.loan_account_id AND t.amount > 0 AND t.category IN ('principal', 'settlement')
           AND COALESCE(pay.recurring_due_date, t.transaction_date) >= p_due) repaid
     CROSS JOIN LATERAL (
        SELECT COALESCE(sum(-pay.amount - COALESCE(leg.amount, 0)), 0) AS amount
          FROM finance.transactions pay
          LEFT JOIN finance.transactions leg ON leg.group_id = pay.group_id AND leg.account_id = l.loan_account_id
         WHERE pay.loan_id = l.id AND pay.category = 'loan_payment' AND pay.recurring_due_date IS NULL AND pay.group_id IS NOT NULL
           AND -pay.amount > COALESCE(leg.amount, 0)
           AND finance.fn_loan_interest_due_date(l.id, pay.transaction_date, p_months) = p_due) paid
     WHERE l.id = p_loan_id);
END;
$$;

-- ============================================================
-- fn_get_loan_payment_split (READ) -- die eine Zins/Tilgungs-Formel einer Kreditrate
--   Gerufen von der HITL-Vorschau in tool_book_loan_payment (read-only, Tool-Cred finance_rw; auch unter
--   finance_ro lesbar), von fn_book_loan_payment (Buchung) und von fn_recurring_occurrence_amount (Erinnerung)
--   -> Karte, Erinnerung und Buchung zeigen garantiert dieselben Zahlen. Zins = fn_loan_monthly_interest (die eine
--   Zinsformel) * Monate je Raten-Periode (eine Quartalsrate
--   traegt drei Monatszinsen; Periode aus Kadenz der Kredit-rp ueber fn_loan_period_months, ohne rp = 1 Monat);
--   bei einer Zahlung, die zu einem Termin gehoert, auf die Restschuld an diesem Termin (fn_loan_interest_due).
--   Tilgung = Rate - Zins; mit explizitem principal_amount: Zins = Rate - Tilgung.
--   Faelligkeits-Zuordnung: eine regulaere Rate (Betrag = geplante Rate eines Glieds der Raten-Kette, oder
--   die letzte Rate, die den Kredit genau abloest)
--   schliesst das naechstgelegene offene Vorkommen im Fenster payment_date - 1 Monat < due_date <= payment_date
--   + 14 Tage (auch ein paar Tage zu frueh bezahlt; gebucht wird auf dessen due_date, wie
--   fn_book_savings_plan_execution). Explizites due_date (Scheduler-Pfad) gewinnt; gestempelt wird die mitgegebene
--   recurring_payment_id (das Glied, dessen Vorkommen gebucht wird; Default = Kopf), "schon gebucht" gilt ueber
--   die ganze Vorgaenger-Kette und unabhaengig vom Belastungskonto. Aeltere offene Raten werden
--   nie still rueckdatiert; abweichende Betraege (Sondertilgung) bleiben ungestempelt.
--   Sondertilgung: ohne principal_amount und ohne passendes offenes Vorkommen, waehrend die Rate der laufenden Periode
--   (Faelligkeit in payment_date - Periode .. payment_date + 14) schon gebucht oder beim Kontoabgleich
--   erledigt ist -> Zins 0, Tilgung = Zahlung. Ebenso, wenn principal_amount die ganze Zahlung ist und der Kredit Zins kostet: Das ist nie die Rate, auch nicht bei gleichem Betrag.
--   Ohne Betrag (weniger Rueckfragen): payment_amount leer = die faellige Rate -- der Betrag
--   des naechstgelegenen offenen Vorkommens der Raten-Kette im selben Fenster (bzw. am expliziten due_date), bei der
--   letzten Rate der Abloesebetrag (Restschuld + Zins), wenn die volle Rate ueberzahlen wuerde. Ohne Raten-Kette oder
--   ohne offenes Vorkommen -> {ok:false} (Betrag nennen).
--   Eingabe jsonb: loan_id (Pflicht), payment_amount (opt), payment_date (ISO oder relativ, leer = heute),
--   principal_amount (opt), due_date (opt), recurring_payment_id (opt, Scheduler-Stempel).
--   Rueckgabe: {ok:true, payment_amount (gegeben oder abgeleitet), remaining_debt (vor der Rate), interest_portion,
--   principal_amount, matched_due_date, booking_date, recurring_payment_id (nur bei Zuordnung)} | korrigierbar
--   {ok:false, reason, ...betraege: payment/interest/principal = payment_amount/interest_portion/principal_amount,
--   remaining_debt} (Rate <= 0, unlesbare payment_amount/principal_amount (fn_resolve_numeric_inputs), keine faellige Rate, Tilgung < 0 oder > Rate, Unterzahlung,
--   Ueberzahlung inkl. payoff_amount, code 'already_booked', code 'invalid_date'). RAISE nur bei not-found.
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
    v_months     NUMERIC := 1;
    v_restschuld NUMERIC;
    v_interest   NUMERIC;
    v_match      DATE;      -- der Termin, dessen Rate diese Zahlung ist
    v_link       INT;       -- das Glied dieses Termins
    v_dates      JSONB;
    v_extra      BOOLEAN := false;
    v_booked     BOOLEAN := false;   -- die Rate der laufenden Periode ist schon gebucht oder im bestaetigten Kontostand enthalten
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

    -- Ohne Betrag: die faellige Rate (eigener Zweig; kein Aufruf von fn_recurring_occurrence_amount, die ihrerseits
    -- diese fn ruft). Zins mit dem Perioden-Faktor des gefundenen Glieds.
    IF v_payment IS NULL THEN
        IF v_loan.recurring_payment_id IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'This loan has no regular rate - ask the user for the payment amount.');
        END IF;
        SELECT o.recurring_payment_id, abs(r.amount), o.due_date INTO v_link, v_payment, v_match
        FROM finance.fn_recurring_due_open(COALESCE(v_due, (v_date - interval '1 month')::date),
                                           COALESCE(v_due, v_date + 14)) o
        JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
        WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_loan.recurring_payment_id))
          AND (v_due IS NULL OR o.due_date = v_due)
          AND (v_due IS NOT NULL OR o.due_date > (v_date - interval '1 month')::date)
        ORDER BY abs(o.due_date - v_date), o.due_date
        LIMIT 1;
        IF v_payment IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'No open installment of this loan is due around ' || v_date
                       || ' - ask the user for the payment amount (or whether it is already booked).');
        END IF;
        v_stamp_rp := COALESCE(v_stamp_rp, v_link);
        v_interest := finance.fn_loan_interest_due(v_loan_id, v_match, finance.fn_loan_period_months(v_link));
        IF v_payment - v_interest > v_restschuld THEN
            v_payment := ROUND(v_restschuld + v_interest, 2);   -- letzte Rate = Abloesebetrag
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
        FROM finance.fn_recurring_due_open(v_date + 14) o
        JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
        WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_loan.recurring_payment_id))
          AND (ROUND(v_payment, 2) = ROUND(abs(r.amount), 2)
               -- letzte, kleinere Rate: zahlt die Zahlung den Kredit genau ab (Tilgung = Restschuld), ist sie die
               -- faellige Rate (dieselbe Regel wie fn_recurring_occurrence_amount; sonst bliebe das Vorkommen offen)
               OR (v_restschuld > 0 AND v_restschuld = COALESCE(v_principal, ROUND(v_payment, 2)
                       - finance.fn_loan_interest_due(v_loan_id, o.due_date, finance.fn_loan_period_months(r.id)))))
          AND o.due_date > (v_date - interval '1 month')::date
        ORDER BY abs(o.due_date - v_date), o.due_date
        LIMIT 1;
        v_stamp_rp := COALESCE(v_link, v_stamp_rp);
    END IF;

    -- Monate je Raten-Periode aus der Kadenz des Glieds, dessen Vorkommen gebucht wird, sonst des Kopfs der Kette: ein in
    -- die Zukunft datierter Kadenzwechsel darf die laufende alte Monatsrate nicht mit drei Monatszinsen belasten.
    IF v_loan.recurring_payment_id IS NOT NULL THEN
        v_months := finance.fn_loan_period_months(COALESCE(v_stamp_rp, v_loan.recurring_payment_id));
    END IF;

    -- Sondertilgung nach gebuchter Rate: ist die Rate der laufenden Periode schon gebucht und passt die Zahlung zu
    -- keinem offenen Vorkommen, hat die Rate den Periodenzins bezahlt -> die Zusatzzahlung ist reine Tilgung (sonst
    -- zaehlte der Zins doppelt und eine kleine Sondertilgung galte als Unterzahlung).
    IF v_principal IS NULL AND v_match IS NULL AND v_loan.recurring_payment_id IS NOT NULL THEN
        v_booked := EXISTS (
                SELECT 1 FROM finance.transactions t
                WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_loan.recurring_payment_id))
                  AND t.recurring_due_date > (v_date - v_months * interval '1 month')::date
                  AND t.recurring_due_date <= v_date + 14)
            OR EXISTS (
                SELECT 1 FROM finance.recurring_payment_skips s
                WHERE s.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_loan.recurring_payment_id)) AND NOT s.paused
                  AND s.due_date > (v_date - v_months * interval '1 month')::date
                  AND s.due_date <= v_date + 14);
        v_extra := v_booked
            -- die Abloese-Zahlung (Restschuld + Periodenzins) bleibt die letzte Rate mit Zins
            AND v_payment < COALESCE(v_restschuld, 0)
                            + finance.fn_loan_monthly_interest(v_restschuld, v_loan.interest_rate, v_months);
    END IF;

    IF v_extra THEN
        v_principal := v_payment;
        v_interest  := 0;
    ELSIF v_principal IS NULL THEN
        -- ohne Rate: der Zins der offenen Periode; ist sie schon gezahlt (Abloese), ein Monatszins auf die Restschuld
        v_interest  := CASE WHEN v_booked THEN finance.fn_loan_monthly_interest(v_restschuld, v_loan.interest_rate, v_months)
            ELSE finance.fn_loan_interest_due(v_loan_id,
                     COALESCE(v_match, finance.fn_loan_interest_due_date(v_loan_id, v_date, v_months)), v_months) END;
        v_principal := v_payment - v_interest;
    ELSE
        v_interest := ROUND(v_payment - v_principal, 2);
    END IF;

    -- Unterzahlung: Rate deckt die Zinsen nicht.
    IF v_principal < 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Payment of ' || v_payment || ' does not cover the interest portion ('
                   || v_interest || '). Ask the user for a higher payment.',
            'interest', v_interest,
            'payment', v_payment);
    END IF;

    -- Ueberzahlung: Tilgung uebersteigt die Restschuld (Abloese anbieten).
    IF v_restschuld IS NOT NULL AND v_principal > v_restschuld THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Payment would overpay the loan: the principal portion ' || v_principal
                   || ' exceeds the remaining debt ' || v_restschuld || '. The payoff amount is '
                   || ROUND(v_restschuld + v_interest, 2) || ' (remaining debt + interest ' || v_interest
                   || '). Ask the user whether to book the payoff instead.',
            'remaining_debt', v_restschuld,
            'interest', v_interest,
            'payoff_amount', ROUND(v_restschuld + v_interest, 2));
    END IF;

    -- Genannte Faelligkeit schon gebucht? Unabhaengig vom Belastungskonto und vom Glied der Kette (der Unique-Index greift
    -- nur bei gleichem account_id + rp) -> laeuft in fn_book_loan_payment nach dem Lock.
    IF v_loan.recurring_payment_id IS NOT NULL AND v_due IS NOT NULL
       AND EXISTS (SELECT 1 FROM finance.transactions
                   WHERE recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_loan.recurring_payment_id))
                     AND recurring_due_date = v_due) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_booked',
            'reason', 'The loan installment due on ' || v_due || ' is already booked.');
    END IF;

    RETURN jsonb_build_object('ok', true,
        'payment_amount',       v_payment,
        'remaining_debt',       v_restschuld,
        'interest_portion',     v_interest,
        'principal_amount',     v_principal,
        'matched_due_date',     COALESCE(v_match, v_due),
        'booking_date',         COALESCE(v_match, v_due, v_date),
        'recurring_payment_id', CASE WHEN v_match IS NOT NULL OR v_due IS NOT NULL THEN v_stamp_rp END);
END;
$$;
