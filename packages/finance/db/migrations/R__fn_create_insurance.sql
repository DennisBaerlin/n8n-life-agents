-- ============================================================
-- fn_create_insurance (ATOMIC WRITE)
--   Legt die Beitrags-Kette (recurring_payment, negativer Betrag je Abbuchung) + insurance an und verknuepft sie
--   (recurring_payment_id), beides in einer Transaktion. Eingabe als jsonb:
--     name, insurance_company, policy_number, policyholder_person_id (Slug, NULL=Haushalt), notes,
--     premium_amount (Betrag je Abbuchung; dann schedule_unit Pflicht) oder annual_premium (Jahresbeitrag; Rhythmus-Default
--     jaehrlich), schedule_interval (-> 1), schedule_unit, schedule_day_of_month, valid_from (Vertragsbeginn),
--     first_payment_date, debit_account_id (im Tool bzw. Import aufgeloest),
--     insurance_type/beneficiary/coverage_amount/claim_deadline_hours (optionale Nachlass-
--     Felder, geschlossene insurance_type-Liste per CHECK; leer=NULL)
--   Ohne Beitrag (Beitrag unbekannt; der Agent fragt einmal nach, sonst ohne): keine Beitrags-Kette
--     (recurring_payment_id NULL = "Beitrag fehlt noch", der Monats-Check nennt die Police), Konto/erste Abbuchung/
--     Rhythmus entfallen, valid_from ohne Angabe = heute. Nachtragen per fn_set_insurance (Beitrag + effective_from +
--     Konto). Ein Platzhalter-Betrag ist fuer die DB ein normaler Beitrag; das Verbot steht in der Tool-Description.
--   Eine Quelle: Beitrag, Rhythmus, Tag, Vertragsende und Konto stehen nur an der
--   Beitrags-Kette; die Police traegt keine Kopie. Rohwerte liest + prueft fn_insurance_fields (dieselbe fn speist die
--   Karten-Vorschau); den Jahres-/Monatswert leitet active_insurances ab -- das LLM rechnet nie um.
--   first_payment_date = echtes erstes Abbuchungsdatum (Anker fuer den Faelligkeits-Scheduler; traegt bei
--   jaehrlich/quartalsweise den Monat+Tag). Pflicht mit Beitrag (wie Import und Kredit);
--   valid_from faellt auf first_payment_date zurueck, nicht umgekehrt. Dass kein Beginn genannt war, merkt sich valid_from_defaulted
--   (fn_set_insurance: Kuendigung vor der ersten Abbuchung); effective traegt es, denn der Write bekommt valid_from vom Probelauf.
--   Beitrag/Versicherungssumme sind EUR nach Modell -> ein Abbuchungskonto in Fremdwaehrung wird abgelehnt (sonst liefe
--   eine EUR-Rate still als Fremdwaehrungs-Betrag).
--   Rueckgabe: {ok:true, insurance_id, recurring_payment_id, premium_amount, annual_premium, monthly_equivalent (positiv,
--   aus der Beitrags-Zeile; alle drei NULL ohne Beitrag), premium_missing, card_lines, effective} | {ok:false, reason}
--   (Buchungstag, Rhythmus/insurance_type unbekannt, Beitrag <= 0 oder unstimmig, Betrag unlesbar, Beitrag ohne Rhythmus
--   oder ohne Konto, Versicherungssumme < 0, Meldefrist keine positive ganze Zahl, erste Abbuchung fehlt, Konto nicht EUR
--   oder nicht buchbar [Depot/Kredit]; code invalid_date bei unaufloesbarem Datum) ohne Write.
--   Namens-Regel fn_entity_name_report: Dublette derselben Art -> {ok:false, code:'duplicate_name', candidates, existing_names, suggested_name}; ein anderes Haushaltsmitglied hat denselben Eintrag mit Personen-Zusatz -> code name_needs_person + suggested_name. ok:true traegt existing_names, similar_names; aehnlicher Name -> Kartenzeile similar_entry.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_create_insurance(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_rp_id    INT;
    v_ins_id   INT;
    v_dom      SMALLINT := NULLIF(p->>'schedule_day_of_month', '')::smallint;
    v_first    DATE;   -- Pflicht mit Beitrag (kein Rueckfall auf valid_from)
    v_from     DATE;
    v_open     BOOLEAN;   -- kein Vertragsbeginn genannt
    v_acct     INT := NULLIF(p->>'debit_account_id', '')::int;
    v_per      NUMERIC;
    v_annual   NUMERIC;
    v_interval SMALLINT;
    v_unit     finance.schedule_unit;
    v_sim      TEXT;
    v_fields   JSONB;
    v_reason   TEXT;
    v_acct_ccy CHAR(3);
    v_dates    JSONB;
    v_names    JSONB;   -- fn_entity_name_report
    v_reject   JSONB;
BEGIN
    -- relative Datumsangaben ("in 2 weeks") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p, ARRAY['first_payment_date', 'valid_from']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_first := NULLIF(p->>'first_payment_date', '')::date;
    -- Rohwerte lesen + pruefen: eine Adresse mit fn_set_insurance und der Karten-Vorschau (fn_insurance_fields).
    v_fields := finance.fn_insurance_fields(p);
    IF (v_fields->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN v_fields;
    END IF;
    v_per      := (v_fields->>'premium_amount')::numeric;
    v_annual   := (v_fields->>'annual_premium')::numeric;
    v_interval := (v_fields->>'schedule_interval')::smallint;
    v_unit     := (v_fields->>'schedule_unit')::finance.schedule_unit;
    IF finance.fn_schedule_dom_reason(v_dom) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(v_dom));
    END IF;
    -- Anker auf den ersten echten Termin (Datum passt nicht zum festen Monatstag -> naechster solche Tag); ohne
    -- Vertragsbeginn folgt valid_from ihm. effective meldet beide wie gespeichert (Karte = Write).
    v_first := finance.fn_schedule_first_occurrence(v_first, v_interval, v_unit, v_dom, NULL);
    v_open := NULLIF(p->>'valid_from', '') IS NULL OR COALESCE((p->>'valid_from_defaulted')::boolean, false);
    v_from := COALESCE(NULLIF(p->>'valid_from', '')::date, v_first, core.fn_today());

    IF v_per IS NOT NULL AND v_acct IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A premium was given but no debit account to book it from. Provide the debit account, or leave the premium empty if it is not known.');
    END IF;
    IF v_per IS NOT NULL AND v_first IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The date of the first debit (first_payment_date) is required - ask the user when the premium is first debited (the policy start alone is not enough).');
    END IF;
    -- Ohne Beitrag wird kein Konto geschrieben -> ein mitgegebenes bleibt ungeprueft (sonst lehnte ein Fremdwaehrungs-
    -- oder Depotkonto eine gueltige Police ohne Beitrag ab).
    IF v_per IS NULL THEN
        v_acct := NULL;
    END IF;
    SELECT currency INTO v_acct_ccy FROM finance.accounts WHERE id = v_acct;
    IF v_acct_ccy IS NOT NULL AND v_acct_ccy <> 'EUR' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Insurance premiums are kept in EUR, but the debit account is in ' || v_acct_ccy
                   || '. Choose a EUR account for the debit.');
    END IF;
    -- Belastungskonto muss buchbar sein (Depot/Kredit tragen kein Geld; die Faelligkeit bliebe sonst ewig offen).
    v_reason := finance.fn_bookable_account_reason(v_acct);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;

    v_names := finance.fn_entity_name_report('insurance', p->>'name', p->>'policyholder_person_id');
    v_reject := finance.fn_entity_name_reject(v_names, 'insurance');
    IF v_reject IS NOT NULL THEN RETURN v_reject; END IF;

    -- Beitrags-Kette via gemeinsamen Helper (eine Quelle fuer den Insert); Betrag je Abbuchung roh.
    IF v_per IS NOT NULL THEN
        v_rp_id := finance.fn_add_recurring_payment(
            v_acct, -v_per, left('Versicherung ' || (p->>'name'), 100),
            v_interval, v_unit, v_dom, v_first, finance.fn_recurring_valid_from(v_acct, v_from), NULL, NULL, NULL);
    END IF;

    -- Karten-Hinweis (hohe Schwelle): aktive Versicherung bei derselben Gesellschaft mit gleichem Jahresbeitrag
    SELECT i.name INTO v_sim FROM finance.active_insurances i
     WHERE NULLIF(btrim(p->>'insurance_company'), '') IS NOT NULL
       AND core.fn_text_same(i.insurance_company, p->>'insurance_company')
       AND i.annual_premium = v_annual
     ORDER BY i.id LIMIT 1;

    INSERT INTO finance.insurances
        (name, insurance_company, policy_number, policyholder_person_id, valid_from, valid_from_defaulted, recurring_payment_id, status,
         insurance_type, beneficiary, coverage_amount, claim_deadline_hours, notes)  -- estate-Nachlass-Felder
    VALUES (p->>'name', NULLIF(p->>'insurance_company', ''), NULLIF(p->>'policy_number', ''),
            NULLIF(p->>'policyholder_person_id', ''),   -- typisierter Versicherungsnehmer (Slug); NULL=Haushalt.
            v_from, v_open, v_rp_id, 'active',
            NULLIF(p->>'insurance_type', ''), NULLIF(p->>'beneficiary', ''),
            (v_fields->>'coverage_amount')::numeric, (v_fields->>'claim_deadline_hours')::int, NULLIF(btrim(p->>'notes'), ''))
    RETURNING id INTO v_ins_id;

    RETURN jsonb_build_object(
        'ok', true,
        'insurance_id', v_ins_id,
        'card_lines', finance.fn_similar_note(COALESCE(v_sim, v_names->'similar'->>0)),
        'existing_names', v_names->'existing_names',
        'similar_names', v_names->'similar',
        'recurring_payment_id', v_rp_id,
        'premium_amount', v_per,
        'annual_premium', v_annual,
        'monthly_equivalent', (SELECT -monthly_equivalent FROM finance.recurring_payments WHERE id = v_rp_id),
        'premium_missing', v_rp_id IS NULL,
        'effective', COALESCE(v_dates->'resolved', '{}'::jsonb)
                     || jsonb_build_object('first_payment_date', to_char(v_first, 'YYYY-MM-DD'),
                                           'valid_from', to_char(v_from, 'YYYY-MM-DD'), 'valid_from_defaulted', v_open)
                     -- wie gespeichert: die Karte zeigt die Summe aus dem Probelauf, nicht die Schreibweise der Eingabe
                     || (SELECT jsonb_strip_nulls(jsonb_build_object('coverage_amount', coverage_amount)) FROM finance.insurances WHERE id = v_ins_id)
    );
END;
$$;
