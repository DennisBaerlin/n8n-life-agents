-- ============================================================
-- fn_create_real_estate (ATOMIC WRITE)
--   Ein INSERT — als Function gefuehrt, weil jedes Write-Tool fn_* ruft.
--   Eingabe jsonb: name, current_value (Betrag, auch deutsch geschrieben: "350.000"), value_updated_at (leer bei Wert = heute),
--   owner_person_id (Slug, NULL=Haushalt),
--   status, notes, living_area_m2, year_built (beide optional, fuer die Instandhaltungsruecklage).
--   Rueckgabe: {ok:true, real_estate_id, card_lines (aehnlicher Eintrag + fn_maintenance_card_lines: Empfehlung nach
--   II. BV / "noch keine Ruecklage"), effective (gespeicherter Betrag current_value und value_updated_at, wenn ein Wert kam)}; unaufloesbares Datum -> code invalid_date.
--   Korrigierbar (Wert unlesbar, unbekannter status, Flaeche <= 0, Baujahr in der Zukunft oder
--   ausserhalb 1800-2200) -> {ok:false, reason}. Namens-Regel fn_entity_name_report: Dublette derselben Art -> {ok:false, code:'duplicate_name', candidates, existing_names, suggested_name}; ein anderes Haushaltsmitglied hat denselben Eintrag mit Personen-Zusatz -> code name_needs_person + suggested_name. ok:true traegt existing_names, similar_names.
--   Ungueltiger owner_person_id-Slug -> FK-Backstop (RAISE); der Normalfall ist im Tool-Resolve
--   (core.fn_resolve_person) vorvalidiert.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_create_real_estate(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id     INT;
    v_sim    TEXT;
    v_reason TEXT := finance.fn_enum_reason('finance.property_status'::regtype, p->>'status', 'status');
    v_dates  JSONB;
    v_cv     NUMERIC;
    v_names  JSONB;   -- fn_entity_name_report
    v_reject JSONB;
BEGIN
    -- relative Datumsangabe ("yesterday") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p, ARRAY['value_updated_at']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    -- freie Tool-Eingabe: "350.000" ist ein deutscher Tausender (der rohe Cast las 350); unlesbar -> korrigierbar
    v_cv := finance.fn_parse_numeric_or_null(p->>'current_value', true);
    IF v_cv IS NULL AND NULLIF(btrim(p->>'current_value'), '') IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Current value "' || (p->>'current_value') || '" is not a readable amount - give it as a plain number.');
    END IF;
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    v_reason := finance.fn_real_estate_facts_reason(p);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    v_names := finance.fn_entity_name_report('real_estate', p->>'name', p->>'owner_person_id');
    v_reject := finance.fn_entity_name_reject(v_names, 'property');
    IF v_reject IS NOT NULL THEN RETURN v_reject; END IF;
    -- Karten-Hinweis (hohe Schwelle): aktive Immobilie derselben Inhaberschaft mit gleichem Wert
    SELECT re.name INTO v_sim FROM finance.real_estate re
     WHERE re.status = 'active' AND v_cv IS NOT NULL
       AND re.current_value = v_cv
       AND re.owner_person_id IS NOT DISTINCT FROM NULLIF(p->>'owner_person_id', '')
     ORDER BY re.id LIMIT 1;
    INSERT INTO finance.real_estate
        (name, current_value, value_updated_at, owner_person_id, status, notes, living_area_m2, year_built)
    VALUES (p->>'name', v_cv,
            COALESCE(NULLIF(p->>'value_updated_at', '')::date, CASE WHEN v_cv IS NOT NULL THEN core.fn_today() END),
            NULLIF(p->>'owner_person_id', ''),   -- typisierter Eigentuemer (Slug, im Tool aufgeloest); NULL=Haushalt.
            COALESCE(NULLIF(p->>'status', ''), 'active')::finance.property_status,
            NULLIF(p->>'notes', ''),
            NULLIF(p->>'living_area_m2', '')::numeric, NULLIF(p->>'year_built', '')::smallint)
    RETURNING id INTO v_id;
    RETURN jsonb_build_object('ok', true, 'real_estate_id', v_id,
        'existing_names', v_names->'existing_names', 'similar_names', v_names->'similar',
        'card_lines', finance.fn_similar_note(COALESCE(v_sim, v_names->'similar'->>0)) || finance.fn_maintenance_card_lines(v_id),
        'effective', COALESCE(v_dates->'resolved', '{}'::jsonb)
               || CASE WHEN v_cv IS NOT NULL
                       THEN (SELECT jsonb_build_object('current_value', current_value, 'value_updated_at', value_updated_at) FROM finance.real_estate WHERE id = v_id)
                       ELSE '{}'::jsonb END);
END;
$$;
