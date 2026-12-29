-- ============================================================
-- fn_create_pension (ATOMIC WRITE)
--   Erfasst eine Altersvorsorge als Net-Worth-Asset (gesetzlich/bAV/Riester/Ruerup/privat).
--   Optional Beitrag -> recurring_payment (expense) via fn_add_recurring_payment + FK. Beitrag je Abbuchung roh +
--   Rhythmus (schedule_interval/schedule_unit, Default 1 x Monat; das LLM rechnet nie in einen Monatswert um --
--   pension_overview.monthly_contribution leitet ihn aus rp.monthly_equivalent ab).
--   Eingabe jsonb: name, pension_type, provider, contract_number, owner_person_id (Slug, NULL=Haushalt), current_value (opt;
--   Rueckkaufswert/Deckungskapital), value_updated_at (opt; leer bei Wert = heute), guaranteed_monthly_pension (opt),
--   retirement_start_date (opt), contribution_amount (opt, positiv, je Abbuchung), schedule_interval/schedule_unit (opt),
--   debit_account_id (opt, vom Werkzeug
--   aufgeloest; Pflicht wenn contribution gesetzt), schedule_day_of_month (opt), first_payment_date
--   (opt bei monatlichem Beitrag, sonst Pflicht), notes.
--   Rueckgabe: Erfolg -> {ok:true, pension_id, recurring_payment_id, effective {aufgeloeste Datumsfelder +
--   first_payment_date bei Beitrag + gespeichertes value_updated_at bei current_value}}; unaufloesbares Datum -> code invalid_date. Korrigierbar (unbekannter
--   pension_type/Rhythmus, Buchungstag, unlesbare Zahl (fn_resolve_numeric_inputs), current_value<0, contribution<0, contribution ohne bzw. auf nicht buchbares
--   debit_account [Depot/Kredit], nicht-monatlicher Beitrag ohne first_payment_date [code missing_required], gesetzliche Rente mit Monatsrente/Wert oder als zweite aktive der Person)
--   -> {ok:false, reason}. Namens-Regel fn_entity_name_report: Dublette derselben Art -> {ok:false, code:'duplicate_name', candidates, existing_names, suggested_name}; ein anderes Haushaltsmitglied hat denselben Eintrag mit Personen-Zusatz -> code name_needs_person + suggested_name.
--   ok:true traegt zusaetzlich existing_names, similar_names und card_lines (aehnlicher Name -> finance.note.similar_entry).
--   handoff_task_id (optional): Eintrag einer vereinbarten Plan-Aufgabe -> finance.fn_with_handoff (Pruefung, Abschluss
--   im selben Write, Kartenzeile core.hitl.handoff_note).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_create_pension(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_type       finance.pension_type;   -- Cast erst nach dem Enum-Guard
    v_reason     TEXT;
    v_current    NUMERIC  := finance.fn_parse_numeric_or_null(p, 'current_value', true);
    v_contrib    NUMERIC  := finance.fn_parse_numeric_or_null(p, 'contribution_amount', true);
    v_debit      INT      := NULLIF(p->>'debit_account_id','')::int;
    v_dom        SMALLINT := NULLIF(p->>'schedule_day_of_month','')::smallint;
    v_first      DATE;
    v_interval   SMALLINT;
    v_unit       finance.schedule_unit;
    v_pension_id INT;
    v_rp_id      INT;
    v_dates      JSONB;
    v_names      JSONB;   -- fn_entity_name_report
    v_reject     JSONB;
    v_nums       JSONB;
BEGIN
    -- Vereinbarte Plan-Aufgabe (Uebergabe Berater -> Buchhalter): pruefen, schreiben, abschliessen in einer Transaktion
    IF NULLIF(btrim(COALESCE(p->>'handoff_task_id', '')), '') IS NOT NULL THEN
        RETURN finance.fn_with_handoff('finance.fn_create_pension(jsonb)'::regprocedure, p);
    END IF;
    v_nums := finance.fn_resolve_numeric_inputs(p, ARRAY['current_value', 'contribution_amount', 'guaranteed_monthly_pension']);
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
    p := v_nums->'p';
    -- relative Datumsangaben ("in 2 weeks") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p, ARRAY['first_payment_date', 'value_updated_at', 'retirement_start_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_first := NULLIF(p->>'first_payment_date','')::date;
    v_reason := COALESCE(finance.fn_enum_reason('finance.pension_type'::regtype, p->>'pension_type', 'pension_type'),
                         finance.fn_enum_reason('finance.schedule_unit'::regtype, p->>'schedule_unit', 'schedule_unit'));
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    v_type := (p->>'pension_type')::finance.pension_type;
    v_unit := COALESCE(NULLIF(p->>'schedule_unit','')::finance.schedule_unit, 'month');
    -- Rhythmus-Intervall: ganze Zahl >= 1 (Text wie 'quarterly' -> {ok:false} statt Cast-Fehler mit Owner-Alarm)
    IF (CASE WHEN COALESCE(NULLIF(btrim(p->>'schedule_interval'), ''), '1') ~ '^[0-9]{1,3}$'
             THEN COALESCE(NULLIF(btrim(p->>'schedule_interval'), ''), '1')::int < 1 ELSE true END) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The payment interval (schedule_interval) must be a whole number of at least 1, got "' || (p->>'schedule_interval') || '".');
    END IF;
    v_interval := COALESCE(NULLIF(btrim(p->>'schedule_interval'), ''), '1')::smallint;
    IF finance.fn_schedule_dom_reason(v_dom) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(v_dom));
    END IF;
    -- Korrigierbare Pruefungen -> {ok:false}.
    IF v_current IS NOT NULL AND v_current < 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Current value must not be negative, got ' || v_current || '.');
    END IF;
    -- Gesetzliche Rente (Spiegel CHECK finance_pension_statutory_no_amounts + UNIQUE finance_pension_statutory_uq):
    -- Monatsrente/Wert stehen in der Renteninformation; je Person hoechstens eine aktive.
    IF v_type = 'statutory' AND (v_current IS NOT NULL OR NULLIF(p->>'guaranteed_monthly_pension','') IS NOT NULL) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A statutory pension stores no monthly pension or value of its own - those figures belong to its '
                   || 'Renteninformation (send the statement as a PDF, or leave both fields empty).');
    END IF;
    IF v_type = 'statutory' THEN
        SELECT name INTO v_reason FROM finance.pension
         WHERE pension_type = 'statutory' AND status = 'active'
           AND owner_person_id IS NOT DISTINCT FROM NULLIF(p->>'owner_person_id','');
        IF FOUND THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'This person already has an active statutory pension ("' || v_reason
                       || '") - add the new Renteninformation to it instead of creating a second one.');
        END IF;
    END IF;
    v_names := finance.fn_entity_name_report('pension', p->>'name', p->>'owner_person_id');
    v_reject := finance.fn_entity_name_reject(v_names, 'pension');
    IF v_reject IS NOT NULL THEN RETURN v_reject; END IF;
    IF v_contrib IS NOT NULL AND v_contrib < 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Contribution amount must not be negative, got ' || v_contrib || '.');
    END IF;
    IF v_contrib IS NOT NULL AND v_contrib > 0 AND v_debit IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A monthly contribution was given but no debit account to book it from. Provide the debit account or omit the contribution.');
    END IF;
    -- Ohne Startdatum ankerte die Kette an heute: ein Jahres-/Quartalsbeitrag waere dann jedes Jahr am Anlegetag faellig.
    IF v_contrib IS NOT NULL AND v_contrib > 0 AND v_first IS NULL AND NOT (v_unit = 'month' AND v_interval = 1) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'missing_required',
            'reason', 'A contribution that is not paid monthly needs the date of its first (or next) payment (first_payment_date) - ask the user for it.');
    END IF;
    -- Beitrag nur von einem buchbaren Konto (Depot/Kredit tragen kein Geld; die Faelligkeit bliebe sonst ewig offen).
    IF v_contrib IS NOT NULL AND v_contrib > 0 THEN
        v_reason := finance.fn_bookable_account_reason(v_debit);
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_reason);
        END IF;
    END IF;

    -- Optional: Beitrag je Abbuchung als recurring_payment (expense) via Helper.
    -- Anker auf den ersten echten Termin (Datum passt nicht zum festen Monatstag -> naechster solche Tag); effective
    -- meldet ihn wie gespeichert (Karte = Write).
    IF v_contrib IS NOT NULL AND v_contrib > 0 THEN
        v_first := finance.fn_schedule_first_occurrence(COALESCE(v_first, core.fn_today()), v_interval, v_unit, v_dom, NULL);
        v_rp_id := finance.fn_add_recurring_payment(
            v_debit, -v_contrib, left('AV-Beitrag ' || (p->>'name'), 100),
            v_interval, v_unit, v_dom,
            v_first,
            finance.fn_recurring_valid_from(v_debit, v_first), NULL, NULL, NULL);
    END IF;

    INSERT INTO finance.pension
        (name, pension_type, provider, contract_number, owner_person_id, current_value, value_updated_at,
         guaranteed_monthly_pension, retirement_start_date, recurring_payment_id, status, notes)
    VALUES (
        p->>'name',
        v_type,
        NULLIF(p->>'provider',''),
        NULLIF(p->>'contract_number',''),
        NULLIF(p->>'owner_person_id',''),   -- typisierter Eigentuemer (Slug, im Tool aufgeloest); NULL=Haushalt.
        v_current,
        COALESCE(NULLIF(p->>'value_updated_at','')::date, CASE WHEN v_current IS NOT NULL THEN core.fn_today() END),
        finance.fn_parse_numeric_or_null(p, 'guaranteed_monthly_pension', true),
        NULLIF(p->>'retirement_start_date','')::date,
        v_rp_id,
        'active',
        NULLIF(p->>'notes','')
    )
    RETURNING id INTO v_pension_id;

    RETURN jsonb_build_object('ok', true, 'pension_id', v_pension_id, 'recurring_payment_id', v_rp_id,
        'existing_names', v_names->'existing_names', 'similar_names', v_names->'similar',
        'card_lines', finance.fn_similar_note(v_names->'similar'->>0),
        'effective', (v_nums->'resolved') || COALESCE(v_dates->'resolved', '{}'::jsonb)
                     || CASE WHEN v_rp_id IS NOT NULL
                             THEN jsonb_build_object('first_payment_date', to_char(v_first, 'YYYY-MM-DD'))
                             ELSE '{}'::jsonb END
                     || CASE WHEN v_current IS NOT NULL
                             THEN jsonb_build_object('value_updated_at', (SELECT value_updated_at FROM finance.pension WHERE id = v_pension_id))
                             ELSE '{}'::jsonb END);
END;
$$;
