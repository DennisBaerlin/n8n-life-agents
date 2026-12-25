-- ============================================================
-- estate.fn_delete_contact (ATOMIC WRITE — Hard-DELETE)
--   Loescht einen Schluessel-Kontakt aus dem Register (obsolet/Fehlanlage; Muster
--   finance.fn_delete_real_estate: Name-Re-Resolve, 0/>1 Treffer -> {ok:false, code, candidates} (Probelauf vor der Karte) — das Tool
--   loest vor dem Gate auf). Keine FK-Referenzen -> reines Delete.
--   DB-Backstop: core.fn_check_write_permission('adults_only', chat_id) — Kind -> {ok:false}.
--   Eingabe jsonb: chat_id, name (Schreibweise wie im Resolver), role und owner_person_id (optionale Filter; 'household' = nur
--     Haushalts-Eintraege).
--   Rueckgabe: {ok:true, action:'deleted', contact_id} | {ok:false, reason, code?, candidates?}; code 'not_found'
--   (candidates []) oder 'ambiguous' (candidates = Treffer).
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_delete_contact(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_perm    TEXT;
    v_name    TEXT := NULLIF(trim(COALESCE(p->>'name', '')), '');
    v_resolve RECORD;
BEGIN
    v_perm := core.fn_check_write_permission('adults_only', p->>'chat_id', NULL);
    IF v_perm IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Write rejected (' || v_perm || '): only adult household members (owner/partner) may write to the estate register.');
    END IF;

    -- clone-lint: ok je Register-Tabelle eigene Texte, die Regel selbst liegt im Resolver
    SELECT r.id, r.hit_count, r.candidates INTO v_resolve
    FROM estate.fn_resolve_contact(v_name, NULLIF(trim(COALESCE(p->>'role', '')), ''),
        NULLIF(trim(COALESCE(p->>'owner_person_id', '')), '')) r;
    IF v_resolve.hit_count = 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'not_found',
            'reason', 'Contact "' || COALESCE(v_name, '') || '" not found - ask the user for the exact name.', 'candidates', '[]'::jsonb);
    END IF;
    IF v_resolve.hit_count > 1 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'ambiguous',
            'reason', 'Multiple contacts match "' || v_name || '" - ask the user which one, e.g. whose it is (candidates).', 'candidates', v_resolve.candidates);
    END IF;

    DELETE FROM estate.contacts WHERE id = v_resolve.id;
    PERFORM estate.fn_sync_open_cases(v_resolve.candidates->0->>'owner_person_id');   -- offene Faelle ziehen nach

    RETURN jsonb_build_object('ok', true, 'action', 'deleted', 'contact_id', v_resolve.id);
END;
$$;
