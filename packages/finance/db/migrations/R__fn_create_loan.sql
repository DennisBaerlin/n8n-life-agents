-- ============================================================
-- fn_create_loan (ATOMIC WRITE)
--   Legt in einer Transaktion an: (1) Loan-Konto, (2) optional die Raten-Kette (recurring_payment, nur wenn
--   monthly_annuity gesetzt), (3) Loan-Stammdaten mit FK-Link, (4) Restschuld-Eroeffnung auf dem Loan-Konto
--   (-Restschuld), (5) optionale Auszahlungsbuchung (+original_amount) auf disbursement_account_id nur wenn dieses gesetzt
--   ist (Kreditsumme floss auf ein eigenes Konto); steckt sie schon im bestaetigten Stand, bleibt er (fn_offset_confirmed_trade). Eingabe als jsonb:
--     name, lender, borrower_person_id (Slug, NULL=Haushalt), original_amount, current_balance (aktuelle Restschuld),
--     disbursement_date, interest_rate, interest_rate_fixed_until, term_end_date (Laufzeitende = Termin der letzten Rate;
--     bei Schlussrate deren Termin, Betrag in notes), monthly_annuity, schedule_day_of_month (1-28 | -1 | -2),
--     first_payment_date (echtes erstes/naechstes Ratendatum; Pflicht, sobald monthly_annuity gesetzt ist), notes,
--     disbursement_account_id (vom Werkzeug aufgeloest; NULL = keine Auszahlungsbuchung),
--     debit_account_id (Rate; vom Werkzeug aufgeloest), real_estate_id (optional),
--     installment_count (optional, 1-999: Anzahl der Raten eines frischen Ratenkaufs mit original_amount; die fn setzt
--     term_end_date = n-ter Termin des Rasters fn_schedule_occurrences ab first_payment_date und monthly_annuity =
--     original_amount / Anzahl nur bei Zins 0 und glatter Teilung in Cent; eine genannte Rate gilt wie genannt, ohne Zins nur,
--     wenn sie zur Anzahl passt)
--   Eine Quelle: Rate, Rhythmus und Abbuchungstag stehen nur an der Raten-Kette; die Kredit-Zeile
--   traegt keine Kopie. Die "anfaengliche Tilgung" wird nicht erfasst (loan_overview.initial_principal_rate leitet
--   sie aus Kreditbetrag + erster Rate ab).
--   Ohne monthly_annuity entsteht der Kredit mit status 'paused' (CHECK aktiv <=> Raten-Kette).
--   Frisch vs. Eroeffnung zum Stichtag heute ("die Rate ist die Wahrheit"):
--     * frisch mit Auszahlungsbuchung bzw. mit genanntem Auszahlungsdatum: original_amount Pflicht; die Eroeffnung
--       (-original_amount) bucht zum disbursement_date; ein Auszahlungskonto braucht Betrag und Datum.
--     * Eroeffnung zum Stichtag heute (core.fn_today(), accounts.opening_balance_date wie fn_create_account): laufender
--       Kredit (current_balance kleiner original_amount oder ohne original_amount) oder frischer Kredit ohne Datum und
--       ohne eigenes Auszahlungskonto (Auszahlung an Dritte). Pflicht nur Restschuld, Zins, Abbuchungskonto (+ Rate mit
--       naechster Faelligkeit); original_amount / disbursement_date sind spaeter per fn_set_loan nachtragbar.
--       fn_get_balance_as_of vor heute = 0 -> ein Stichtags-Abgleich gegen einen alten Darlehensauszug sieht nicht schon
--       die heutige Restschuld. Bewusst kein waehlbarer Stichtag (Raten zwischen Stichtag und heute fielen sonst durch
--       das 90-Tage-Fenster -> Restschuld still zu hoch).
--   Die Raten-recurring_payment gilt fruehestens ab dem Eroeffnungssaldo-Stichtag des Abbuchungskontos und des
--   Kreditkontos (fn_recurring_valid_from, die eine Regel): fruehere Raten stecken schon im genannten Kontostand bzw.
--   in der Restschuld; first_payment_date bleibt Anker.
--   Kredit-Betraege sind EUR nach Modell (das Kredit-Konto traegt die Default-Waehrung) -> Abbuchungs- und
--   Auszahlungskonto in Fremdwaehrung werden abgelehnt.
--   Rueckgabe: {ok:true, loan_id, loan_account_id, debit_account_id, recurring_payment_id, remaining_debt (Restschuld
--   nach dem Saldo-Trigger, positiv), disbursement_balance (Saldo des Auszahlungskontos nach der Buchung, sonst NULL),
--   opening_balance_date (Stichtag einer Eroeffnung zu heute, sonst NULL), first_rate_interest / first_rate_principal
--   (DB-gerechnete Aufteilung der 1. Rate aus der Restschuld: fn_loan_monthly_interest, Tilgung = Rate - Zins; ohne
--   Rate NULL), initial_principal_rate, balance_at_fixed_until, balance_at_term_end (aus loan_overview: rechnerische
--   anfaengliche Tilgung; voraussichtliche Restschuld zum Zinsbindungs-/Laufzeitende bei gleichem Zins, ohne
--   Sondertilgung), card_lines, effective {aufgeloeste Datumsfelder + first_payment_date (Anker); mit installment_count
--   zusaetzlich installment_count, monthly_annuity, term_end_date}} | {ok:false, reason}
--   ohne Write (code invalid_date bei unaufloesbarem Datum; not_found bei unbekannter real_estate_id): unlesbare Zahl (fn_resolve_numeric_inputs), Buchungstag, Zinssatz fehlt/negativ/> 4 Nachkommastellen,
--   Restschuld fehlt/<= 0/> original_amount, Betrag <= 0,
--   Auszahlungsdatum in der Zukunft, Auszahlungskonto ohne Betrag/Datum oder bei laufendem Kredit, Laufzeitende vor
--   Auszahlung oder vor dem Zinsbindungsende, Rate <= 0, Rate ohne first_payment_date, Rate unter dem Monatszins der
--   Restschuld ({interest, payment}; jede Buchung scheiterte sonst an fn_get_loan_payment_split), Konto nicht EUR,
--   Abbuchungs-/Auszahlungskonto nicht buchbar (Depot/Kredit); installment_count ungueltig, bei laufendem Kredit oder ohne
--   original_amount, abweichendes term_end_date, genannte Rate passt ohne Zins nicht zur Anzahl; fehlen zur Anzahl erstes Ratendatum, Abbuchungskonto oder (nicht ableitbar)
--   die Rate -> eine gemeinsame Ablehnung {code: rate_needed | installment_inputs_missing, missing: [first_payment_date, debit_account,
--   disbursement_date (erste Rate vor heute), monthly_annuity]}. Frischer Kredit mit erster Rate vor heute: ohne Auszahlungsdatum -> code
--   payout_date_missing; Raten seitdem nicht mehr buchbar (aelter als das Scheduler-Fenster, bestaetigter Stand, Startbetrag) -> already_running. Namens-Regel fn_entity_name_report: Dublette derselben Art -> {ok:false, code:'duplicate_name', candidates, existing_names, suggested_name}; ein anderes Haushaltsmitglied hat denselben Eintrag mit Personen-Zusatz -> code name_needs_person + suggested_name.
--   ok:true traegt existing_names, similar_names.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_create_loan(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_loan_acc INT;
    v_loan_id  INT;
    v_rp_id    INT;
    v_amount   NUMERIC  := finance.fn_parse_numeric_or_null(p, 'original_amount', true);
    v_current  NUMERIC  := COALESCE(finance.fn_parse_numeric_or_null(p, 'current_balance', true), v_amount);
    v_disb     DATE;
    v_irate    NUMERIC  := finance.fn_parse_numeric_or_null(p, 'interest_rate', false);
    v_fixed    DATE;
    v_term_end DATE;
    v_annuity  NUMERIC  := finance.fn_parse_numeric_or_null(p, 'monthly_annuity', true);
    v_dom      SMALLINT := NULLIF(p->>'schedule_day_of_month', '')::smallint;
    v_first    DATE;
    v_debit    INT      := (p->>'debit_account_id')::int;
    v_disbursement_id INT := NULLIF(p->>'disbursement_account_id', '')::int;
    v_today     DATE    := core.fn_today();
    v_group     UUID    := gen_random_uuid();   -- Multi-Leg: Restschuld-Eroeffnung + Auszahlung teilen eine group_id
    v_running   BOOLEAN;                     -- laufender Kredit (Restschuld kleiner Kreditbetrag bzw. ohne Kreditbetrag)
    v_open_date DATE;                        -- Stichtag einer Eroeffnung zu heute, sonst NULL
    v_interest  NUMERIC;
    v_from      DATE;
    v_reason    TEXT;
    v_sim       TEXT;
    v_names     JSONB;   -- fn_entity_name_report
    v_reject    JSONB;
    v_ov        RECORD;
    v_dates     JSONB;
    v_count     INT;                         -- installment_count (Ratenkauf), sonst NULL
    v_missing   TEXT[];
    v_labels    TEXT[];
    v_inst_end  DATE;
    v_nums      JSONB;
    v_re_raw    TEXT    := NULLIF(btrim(p->>'real_estate_id', ' ''"'), '');   -- Anfuehrungszeichen weg wie bei der Karte (kern/tools/create_loan.ts)
    v_re_id     INT;
    v_pay_tx    INT;
    v_card      JSONB := '[]'::jsonb;
BEGIN
    v_nums := finance.fn_resolve_numeric_inputs(p,
                  ARRAY['original_amount', 'current_balance', 'monthly_annuity'], ARRAY['interest_rate']);
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;   -- clone-lint: ok Aufruf des gemeinsamen Lesers, die Ablehnung gibt jede fn selbst zurueck
    p := v_nums->'p';
    -- relative Datumsangaben ("in 2 weeks", "+10 years") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p,
                   ARRAY['disbursement_date', 'interest_rate_fixed_until', 'term_end_date', 'first_payment_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_disb     := NULLIF(p->>'disbursement_date', '')::date;
    v_fixed    := NULLIF(p->>'interest_rate_fixed_until', '')::date;
    v_term_end := NULLIF(p->>'term_end_date', '')::date;
    v_first    := NULLIF(p->>'first_payment_date', '')::date;
    IF finance.fn_schedule_dom_reason(v_dom) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(v_dom));
    END IF;
    -- Anker der Raten-Kette auf den ersten echten Termin (Datum passt nicht zum festen Monatstag -> naechster solche Tag);
    -- effective meldet ihn (Karte "Erste Rate" = gespeichert). Zins/Tilgung haengen nicht am Anker: fn_loan_simulate rechnet
    -- je Rastertermin mit fn_period_months, der Anker ist nur die Untergrenze des Rasters (test_fn_create_loan_anchor).
    v_first := finance.fn_schedule_first_occurrence(v_first, 1, 'month'::finance.schedule_unit, v_dom, NULL);
    -- Korrigierbare Input-Pruefungen -> {ok:false} (kein RAISE).
    IF v_re_raw IS NOT NULL THEN   -- als Text verglichen: eine unlesbare Nummer ist dieselbe Ablehnung, kein Cast-Fehler
        SELECT r.id INTO v_re_id FROM finance.real_estate r WHERE r.id::text = v_re_raw;
        IF v_re_id IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'not_found',
                'reason', 'No property with real_estate_id "' || v_re_raw || '" exists. Nothing was saved. Look up the id of the financed '
                       || 'property (finance.real_estate) and call again, or leave real_estate_id empty if it is not recorded.');
        END IF;
    END IF;
    IF v_irate IS NULL OR v_irate < 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The annual interest rate (interest_rate, in percent) is required and must not be negative'
                   || COALESCE(', got ' || v_irate, '') || '.');
    END IF;
    IF v_current IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The remaining debt is required: today''s remaining debt (current_balance) for a loan that is already '
                   || 'being repaid, or the loan amount (original_amount) for a new loan.');
    END IF;
    -- Restschuld-Grenzen vor der Frisch/Laufend-Unterscheidung (sonst verdeckte "Restschuld > Kreditbetrag" den Grund)
    IF v_current <= 0 OR v_current > v_amount THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The remaining debt (current_balance ' || v_current || ') must be greater than 0'
                   || COALESCE(' and not above the original amount (' || v_amount || ')', '') || '.');
    END IF;
    IF v_amount IS NOT NULL AND v_amount <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Loan amount (original_amount) must be a positive number, got ' || v_amount || '.');
    END IF;
    IF v_disb > v_today THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The payout date (disbursement_date ' || v_disb || ') lies in the future - record the loan once it has been paid out.');
    END IF;
    -- Ratenkauf mit Anzahl: vor den Laufzeit-, Raten- und Zins-Pruefungen, damit abgeleitete Werte sie durchlaufen wie genannte.
    -- Rate nur bei 0 % und glatter Teilung in Cent: eine abweichende (letzte) Rate steht im Vertrag, nicht in unseren Daten.
    IF NULLIF(btrim(p->>'installment_count'), '') IS NOT NULL THEN
        IF btrim(p->>'installment_count') !~ '^[1-9][0-9]{0,2}$' THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The number of rates (installment_count) must be a whole number from 1 to 999, got ' || (p->>'installment_count') || '.');
        END IF;
        v_count := btrim(p->>'installment_count')::int;
        IF v_amount IS NULL OR (NULLIF(p->>'current_balance', '') IS NOT NULL AND v_current < v_amount) THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The number of rates (installment_count) is only for a fresh installment purchase with its total (original_amount). '
                       || 'For a loan that is already being repaid, give today''s remaining debt, the rate and the next rate date instead.');
        END IF;
        v_missing := ARRAY[]::text[]; v_labels := ARRAY[]::text[];
        IF v_first IS NULL THEN
            v_missing := v_missing || 'first_payment_date'::text; v_labels := v_labels || 'the date of the first rate (first_payment_date)'::text;
        END IF;
        IF v_debit IS NULL THEN
            v_missing := v_missing || 'debit_account'::text; v_labels := v_labels || 'the account the rates are taken from (debit account)'::text;
        END IF;
        IF v_first < v_today AND v_disb IS NULL THEN
            v_missing := v_missing || 'disbursement_date'::text; v_labels := v_labels || 'the date of the purchase (disbursement_date)'::text;
        END IF;
        IF v_annuity IS NULL THEN
            IF v_irate = 0 AND v_amount * 100 = trunc(v_amount * 100) AND mod((v_amount * 100)::bigint, v_count) = 0 THEN
                v_annuity := round(v_amount / v_count, 2);
            ELSE
                v_missing := v_missing || 'monthly_annuity'::text;
                v_labels := v_labels || ('the monthly rate from the contract (monthly_annuity): '
                    || CASE WHEN v_irate = 0 THEN v_amount || ' does not split evenly into ' || v_count || ' rates'
                            ELSE 'with interest the rate is set by the contract' END)::text;
            END IF;
        END IF;
        IF cardinality(v_missing) > 0 THEN
            RETURN jsonb_build_object('ok', false,
                'code', CASE WHEN 'monthly_annuity' = ANY (v_missing) THEN 'rate_needed' ELSE 'installment_inputs_missing' END,
                'missing', to_jsonb(v_missing),
                'reason', 'Still missing for this installment purchase (ask for all of it in one question): ' || array_to_string(v_labels, '; ') || '.');
        END IF;
        -- Ohne Zins muss eine genannte Rate zur Anzahl passen (die letzte darf kleiner sein, nie groesser als eine Rate);
        -- sonst stimmte das Laufzeitende nicht mit dem Tilgungsplan ueberein. Mit Zins deckt das der Vertrag.
        IF v_irate = 0 AND (v_count * v_annuity < v_amount OR (v_count - 1) * v_annuity >= v_amount) THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The monthly rate (monthly_annuity ' || v_annuity || ') does not fit ' || v_count || ' rates for '
                       || v_amount || ' without interest - check the rate or the number of rates.');
        END IF;
        SELECT d INTO v_inst_end
          FROM finance.fn_schedule_occurrences(v_first, 1, 'month'::finance.schedule_unit, v_dom, NULL, v_first,
                                               (v_first + make_interval(months => v_count))::date) d
         ORDER BY d OFFSET v_count - 1 LIMIT 1;
        IF v_term_end IS NOT NULL AND v_term_end IS DISTINCT FROM v_inst_end THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The end of the term (term_end_date ' || v_term_end || ') does not match ' || v_count
                       || ' rates from the first rate date: the last rate falls on ' || v_inst_end
                       || '. Leave term_end_date empty or check the number of rates.');
        END IF;
        v_term_end := v_inst_end;
    END IF;
    v_running := NULLIF(p->>'current_balance', '') IS NOT NULL AND (v_amount IS NULL OR v_current < v_amount);
    -- Frisch, erste Rate aber vor heute: Die Raten seitdem muessen noch buchbar sein, sonst bliebe die Restschuld um sie zu hoch.
    IF NOT v_running AND v_annuity IS NOT NULL AND v_first < v_today THEN
        IF v_disb IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'payout_date_missing', 'reason',
                'The first rate date ' || v_first || ' lies in the past. Ask the user when the loan was paid out (disbursement_date). '
                || 'If rates have been paid already, today''s remaining debt (current_balance) with the next rate date works too.');
        END IF;
        -- eine genannte heutige Restschuld (auch in Hoehe der Kreditsumme) stimmt schon
        IF NULLIF(p->>'current_balance', '') IS NULL AND (v_first < v_today - 90 OR finance.fn_recurring_valid_from(v_debit, v_first) > v_first
           OR finance.fn_reconciled_reason(v_debit, v_first) IS NOT NULL) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'already_running', 'reason',
                'The first rate date ' || v_first || ' lies in the past, and the rates since then are already part of the account balance, '
                || 'so they cannot be booked any more. Record it as a loan that is already being repaid: ask the user for today''s remaining '
                || 'debt (current_balance) and give the monthly rate and the next rate date (first_payment_date); leave installment_count empty.');
        END IF;
    END IF;
    IF v_disbursement_id IS NOT NULL AND v_running THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'For a loan that is already being repaid, the payout happened in the past and is part of today''s account balance - leave the disbursement account empty.');
    END IF;
    IF v_disbursement_id IS NOT NULL AND (v_amount IS NULL OR v_disb IS NULL) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A payout into one of your own accounts needs the loan amount (original_amount) and the payout date (disbursement_date).');
    END IF;
    -- Eroeffnung zum Stichtag heute: laufend, oder frisch ohne Datum (Auszahlung an Dritte; Datum spaeter nachtragbar)
    IF v_running OR v_disb IS NULL THEN
        v_open_date := v_today;
    END IF;
    -- Laufzeit-Guards (Spiegel von CHECK finance_loans_term_end_chk)
    IF v_term_end IS NOT NULL AND (v_term_end < v_disb OR v_term_end < v_fixed) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The end of the term (term_end_date ' || v_term_end || ') must not be before the payout date'
                   || ' or the end of the fixed-interest period (interest_rate_fixed_until).');
    END IF;
    IF v_annuity IS NOT NULL AND v_annuity <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Monthly annuity must be a positive number when given, got ' || v_annuity || '.');
    END IF;
    IF v_annuity IS NOT NULL AND v_first IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The date of the first (for a running loan: the next) rate debit (first_payment_date) is required when a monthly rate is given.');
    END IF;
    IF EXISTS (SELECT 1 FROM finance.accounts WHERE id IN (v_debit, v_disbursement_id) AND currency <> 'EUR') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Loan amounts are kept in EUR - the debit and payout accounts must be EUR accounts.');
    END IF;
    v_reason := COALESCE(finance.fn_bookable_account_reason(v_debit), finance.fn_bookable_account_reason(v_disbursement_id),
                         -- numeric(6,4) kuerzte > 4 Nachkommastellen still
                         finance.fn_rate_precision_reason(v_irate, 'Interest rate'));
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    -- Die Rate muss den Monatszins der Restschuld decken (dieselbe Formel wie jede Buchung, fn_get_loan_payment_split).
    v_interest := finance.fn_loan_monthly_interest(v_current, v_irate);
    IF v_annuity IS NOT NULL AND v_annuity < v_interest THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The monthly rate ' || v_annuity || ' does not cover the monthly interest ' || v_interest
                   || ' on the remaining debt ' || v_current || ' - check the rate, the interest rate and the remaining debt.',
            'interest', v_interest, 'payment', v_annuity);
    END IF;

    v_names := finance.fn_entity_name_report('loan', p->>'name', p->>'borrower_person_id');
    v_reject := finance.fn_entity_name_reject(v_names, 'loan');
    IF v_reject IS NOT NULL THEN RETURN v_reject; END IF;

    -- 1. Loan-Konto (negativer Saldo = Restschuld; balance-Zeile via Trigger). Eroeffnung zu heute: Stichtag.
    INSERT INTO finance.accounts (name, account_type, bank, status, opening_balance_date)
    VALUES (left('Kredit ' || (p->>'name'), 100), 'loan', NULLIF(p->>'lender', ''), 'active', v_open_date)
    RETURNING id INTO v_loan_acc;

    -- Karten-Hinweis (hohe Schwelle): laufender Kredit (aktiv oder pausiert) bei derselben Bank mit gleichem
    -- Auszahlungsbetrag bzw. -- ohne Betrag -- gleicher aktueller Rate (aus der Raten-Kette)
    SELECT l.name INTO v_sim FROM finance.loans l
      LEFT JOIN finance.recurring_payments rc ON rc.id = finance.fn_recurring_current(l.recurring_payment_id, v_today)
     WHERE l.status IN ('active', 'paused') AND NULLIF(btrim(p->>'lender'), '') IS NOT NULL
       AND core.fn_text_same(l.lender, p->>'lender')
       AND (l.original_amount = v_amount OR (v_amount IS NULL AND abs(rc.amount) = v_annuity))
     ORDER BY l.id LIMIT 1;

    -- 2. Raten-Kette (nur bei vorhandener Rate) vor dem Kredit: CHECK "aktiv <=> Raten-Kette"
    IF v_annuity IS NOT NULL THEN
        -- Gueltig ab dem spaeteren Stichtag von Abbuchungs- und Kreditkonto (die eine Regel fn_recurring_valid_from).
        v_from := COALESCE(v_disb, v_today);
        v_from := GREATEST(finance.fn_recurring_valid_from(v_debit, v_from), finance.fn_recurring_valid_from(v_loan_acc, v_from));
        v_rp_id := finance.fn_add_recurring_payment(
            v_debit, -v_annuity, left('Kreditrate ' || (p->>'name'), 100),
            1::smallint, 'month'::finance.schedule_unit, v_dom, v_first, v_from, NULL, NULL, NULL);
    END IF;

    -- 3. Loan-Stammdaten
    INSERT INTO finance.loans
        (name, lender, borrower_person_id, original_amount, disbursement_date,
         interest_rate, interest_rate_fixed_until, term_end_date, status, notes,
         loan_account_id, debit_account_id, disbursement_account_id, real_estate_id, recurring_payment_id)
    VALUES (p->>'name', NULLIF(p->>'lender', ''), NULLIF(p->>'borrower_person_id', ''), v_amount, v_disb,   -- typisierter Kreditnehmer (Slug); NULL=Haushalt.
            v_irate, v_fixed, v_term_end,
            CASE WHEN v_annuity IS NOT NULL THEN 'active' ELSE 'paused' END::finance.loan_status,
            NULLIF(p->>'notes', ''),
            v_loan_acc, v_debit, v_disbursement_id, v_re_id, v_rp_id)
    RETURNING id INTO v_loan_id;

    -- 4. Restschuld-Eroeffnung auf dem Loan-Konto: frisch = -original_amount zum Auszahlungsdatum, sonst
    --    -Restschuld zum Stichtag heute. Saldo via Trigger.
    INSERT INTO finance.transactions
        (account_id, amount, transaction_date, category, loan_id, description, group_id)
    VALUES (v_loan_acc, -v_current, COALESCE(v_open_date, v_disb), 'disbursement', v_loan_id,
            CASE WHEN v_running THEN 'Restschuld ' || (p->>'name') || ' (bestehender Kredit)'
                 ELSE 'Kreditauszahlung ' || (p->>'name') END, v_group);

    -- 5. Auszahlungsbuchung auf das eigene Konto nur wenn disbursement_account_id gesetzt ist
    --    (Kreditsumme floss tatsaechlich auf ein eigenes Konto). NULL = an Dritte/Verkaeufer
    --    oder laufender Kredit -> keine Buchung.
    IF v_disbursement_id IS NOT NULL THEN
        PERFORM 1 FROM finance.account_balances WHERE account_id = v_disbursement_id FOR UPDATE;
        INSERT INTO finance.transactions
            (account_id, amount, transaction_date, category, loan_id, description, group_id)
        VALUES (v_disbursement_id, v_amount, v_disb, 'disbursement', v_loan_id, 'Kreditauszahlung ' || (p->>'name'), v_group)
        RETURNING id INTO v_pay_tx;
        v_card := COALESCE(finance.fn_offset_confirmed_trade(v_pay_tx), v_card);   -- schon im bestaetigten Kontostand
    END IF;

    SELECT initial_principal_rate, balance_at_fixed_until_projected, balance_at_term_end_projected
      INTO v_ov FROM finance.loan_overview WHERE id = v_loan_id;

    RETURN jsonb_build_object(
        'ok', true,
        'loan_id', v_loan_id,
        'card_lines', finance.fn_similar_note(COALESCE(v_sim, v_names->'similar'->>0)) || v_card,
        'existing_names', v_names->'existing_names', 'similar_names', v_names->'similar',
        'loan_account_id', v_loan_acc,
        'debit_account_id', v_debit,
        'recurring_payment_id', v_rp_id,
        'remaining_debt', (SELECT -balance FROM finance.account_balances WHERE account_id = v_loan_acc),
        'disbursement_balance', (SELECT balance FROM finance.account_balances WHERE account_id = v_disbursement_id),
        'opening_balance_date', v_open_date,
        'first_rate_interest', CASE WHEN v_annuity IS NOT NULL THEN v_interest END,
        'first_rate_principal', v_annuity - v_interest,
        'initial_principal_rate', v_ov.initial_principal_rate,
        'balance_at_fixed_until', v_ov.balance_at_fixed_until_projected,
        'balance_at_term_end', v_ov.balance_at_term_end_projected,
        'effective', (v_nums->'resolved') || COALESCE(v_dates->'resolved', '{}'::jsonb)
                     || CASE WHEN v_first IS NOT NULL
                             THEN jsonb_build_object('first_payment_date', to_char(v_first, 'YYYY-MM-DD'))
                             ELSE '{}'::jsonb END
                     || CASE WHEN v_count IS NOT NULL
                             THEN jsonb_build_object('installment_count', v_count, 'monthly_annuity', v_annuity,
                                                     'term_end_date', to_char(v_term_end, 'YYYY-MM-DD'))
                             ELSE '{}'::jsonb END
    );
END;
$$;
