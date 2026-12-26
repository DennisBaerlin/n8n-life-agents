-- ============================================================
-- estate.fn_create_contact (ATOMIC WRITE)
--   Legt einen neuen Schluessel-Kontakt des Ereignis-/Vorsorgefalls an (Notar, Steuerberater,
--   Anwalt, Hausarzt, Bestatter, Arbeitgeber-HR, Vermieter, Vertrauensperson). Kein UNIQUE
--   auf role (mehrere trusted_person/physician legitim); Dubletten-Backstop (Name+Rolle+Person, leer = Haushalt;
--   fn_resolve_contact) in der fn und als Komfort im Tool vor dem Gate -> {ok:false, code:'duplicate', candidates}.
--   DB-Backstop: core.fn_check_write_permission('adults_only', chat_id) — Kind -> {ok:false}.
--   Eingabe jsonb: chat_id, owner_person_id (Slug, ''=Haushalts-Kontakt), role (Pflicht, geschlossene Liste:
--     notary|tax_advisor|lawyer|physician|undertaker|employer_hr|landlord|trusted_person), name (Pflicht),
--     organization, phone, email, address, notes.
--   Rueckgabe: {ok:true, contact_id} | {ok:false, reason} (korrigierbar, kein RAISE); reasons: 'Write rejected
--   (<perm>): …', 'name is required (non-empty).', 'invalid role "<r>" — valid: …'.
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_create_contact(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_dup_hits INT;
    v_dup_cand JSONB;
    v_perm TEXT;
    v_name TEXT := NULLIF(trim(COALESCE(p->>'name', '')), '');
    v_role TEXT := lower(NULLIF(trim(COALESCE(p->>'role', '')), ''));
    v_id   BIGINT;
BEGIN
    v_perm := core.fn_check_write_permission('adults_only', p->>'chat_id', NULL);
    IF v_perm IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Write rejected (' || v_perm || '): only adult household members (owner/partner) may write to the estate register.');
    END IF;

    IF v_name IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'name is required (non-empty).');
    END IF;
    IF v_role IS NULL OR v_role NOT IN
        ('notary', 'tax_advisor', 'lawyer', 'physician', 'undertaker', 'employer_hr', 'landlord', 'trusted_person') THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'invalid role "' || COALESCE(v_role, '') || '" — valid: notary | tax_advisor | lawyer | physician | undertaker | employer_hr | landlord | trusted_person.');
    END IF;

    -- Dubletten-Backstop in der fn (dieselbe Regel wie der Resolver des Werkzeugs; der Probelauf meldet ihn vor der Karte)
    -- clone-lint: ok je Register-Tabelle eigene Texte, die Regel selbst liegt im Resolver
    SELECT r.hit_count, r.candidates INTO v_dup_hits, v_dup_cand
      FROM estate.fn_resolve_contact(v_name, v_role, COALESCE(NULLIF(trim(COALESCE(p->>'owner_person_id', '')), ''), 'household')) r;
    IF v_dup_hits > 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'duplicate', 'candidates', v_dup_cand,
            'reason', 'A contact named "' || v_name || '" with this role already exists for the same person (or the household) - use tool_set_contact to change it, name the other household member it belongs to, or use a distinct name.');
    END IF;

    INSERT INTO estate.contacts (owner_person_id, role, name, organization, phone, email, address, notes)
    VALUES (NULLIF(trim(COALESCE(p->>'owner_person_id', '')), ''), v_role, v_name,
            NULLIF(trim(COALESCE(p->>'organization', '')), ''),
            NULLIF(trim(COALESCE(p->>'phone', '')), ''),
            NULLIF(trim(COALESCE(p->>'email', '')), ''),
            NULLIF(trim(COALESCE(p->>'address', '')), ''),
            NULLIF(trim(COALESCE(p->>'notes', '')), ''))
    RETURNING id INTO v_id;
    PERFORM estate.fn_sync_open_cases(p->>'owner_person_id');   -- offene Faelle ziehen nach

    RETURN jsonb_build_object('ok', true, 'contact_id', v_id);
END;
$$;
