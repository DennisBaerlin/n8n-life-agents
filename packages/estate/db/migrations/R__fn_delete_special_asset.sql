-- ============================================================
-- estate.fn_delete_special_asset (ATOMIC WRITE — Hard-DELETE)
--   Loescht einen Sonderfall-Stub (verkauft/abgegeben/Fehlanlage — special_assets haben
--   keinen Lifecycle-Status; ein verkauftes Fahrzeug muss raus, sonst instanziiert der
--   Ereignisfall falsche Checklisten-Tasks). Muster finance.fn_delete_real_estate:
--   Beschreibungs-Re-Resolve, 0/>1 Treffer -> {ok:false, code, candidates} (Probelauf vor der Karte) — das Tool loest vor dem Gate auf.
--   DB-Backstop: core.fn_check_write_permission('adults_only', chat_id) — Kind -> {ok:false}.
--   Eingabe jsonb: chat_id, description (Schreibweise wie im Resolver), asset_type und owner_person_id (optionale Filter; 'household' = nur
--     Haushalts-Eintraege).
--   Seiteneffekt: offene case_tasks mit subject_ref 'asset:<id>' -> not_applicable (derselbe Tx).
--   Rueckgabe: {ok:true, action:'deleted', special_asset_id, tasks_closed} | {ok:false, reason, code?, candidates?};
--   code 'not_found' (candidates []) oder 'ambiguous' (candidates = Treffer).
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_delete_special_asset(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_perm    TEXT;
    v_desc    TEXT := NULLIF(trim(COALESCE(p->>'description', '')), '');
    v_resolve RECORD;
    v_closed  INT;
BEGIN
    v_perm := core.fn_check_write_permission('adults_only', p->>'chat_id', NULL);
    IF v_perm IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Write rejected (' || v_perm || '): only adult household members (owner/partner) may write to the estate register.');
    END IF;

    -- clone-lint: ok je Register-Tabelle eigene Texte, die Regel selbst liegt im Resolver
    SELECT r.id, r.hit_count, r.candidates INTO v_resolve
    FROM estate.fn_resolve_special_asset(v_desc, NULLIF(trim(COALESCE(p->>'asset_type', '')), ''),
        NULLIF(trim(COALESCE(p->>'owner_person_id', '')), '')) r;
    IF v_resolve.hit_count = 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'not_found',
            'reason', 'Special asset "' || COALESCE(v_desc, '') || '" not found - ask the user for the exact name.', 'candidates', '[]'::jsonb);
    END IF;
    IF v_resolve.hit_count > 1 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'ambiguous',
            'reason', 'Multiple special assets match "' || v_desc || '" - ask the user which one, e.g. whose it is (candidates).', 'candidates', v_resolve.candidates);
    END IF;

    DELETE FROM estate.special_assets WHERE id = v_resolve.id;

    -- Offene Fall-Aufgaben dieses Stubs (subject_ref 'asset:<id>', auch vom Nutzer wieder geoeffnete) haben keinen
    -- Gegenstand mehr: n.a. in derselben Tx, sonst bliebe z. B. "Waffe melden" offen und der Fall schlosse nie ab
    -- (der Autocomplete-Trigger schliesst den Fall, wenn dies die letzte offene Aufgabe war).
    UPDATE estate.case_tasks SET status = 'not_applicable'
     WHERE subject_ref = 'asset:' || v_resolve.id AND status = 'open';
    GET DIAGNOSTICS v_closed = ROW_COUNT;
    PERFORM estate.fn_sync_open_cases(v_resolve.candidates->0->>'owner_person_id');   -- offene Faelle ziehen nach

    RETURN jsonb_build_object('ok', true, 'action', 'deleted', 'special_asset_id', v_resolve.id, 'tasks_closed', v_closed);
END;
$$;
