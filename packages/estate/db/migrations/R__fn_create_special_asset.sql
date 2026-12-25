-- ============================================================
-- estate.fn_create_special_asset (ATOMIC WRITE)
--   Legt einen neuen Sonderfall-Stub an (erkennen + ehrlich verweisen).
--   Geschlossene asset_type-Liste ohne 'other' (jeder Typ mappt auf eine Ereignisfall-Checklisten-
--   Condition — ein offener Typ loeste still nichts aus; Tabellen-CHECK ist das Gesetz).
--   Dubletten-Backstop (Beschreibung + Art + Person, leer = Haushalt; fn_resolve_special_asset) in der fn und als Komfort im Tool vor dem
--   Gate -> {ok:false, code:'duplicate', candidates}.
--   DB-Backstop: core.fn_check_write_permission('adults_only', chat_id) — Kind -> {ok:false}.
--   Eingabe jsonb: chat_id, owner_person_id (Slug, ''=Haushalt),
--     asset_type (Pflicht: vehicle|business_interest|firearm|pet), description (Pflicht), notes.
--   Rueckgabe: {ok:true, special_asset_id} | {ok:false, reason} (korrigierbar, kein RAISE); reasons: 'Write rejected
--   (<perm>): …', 'description is required (non-empty).', 'invalid asset_type "<t>" — valid: …'.
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_create_special_asset(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_dup_hits INT;
    v_dup_cand JSONB;
    v_perm TEXT;
    v_type TEXT := lower(NULLIF(trim(COALESCE(p->>'asset_type', '')), ''));
    v_desc TEXT := NULLIF(trim(COALESCE(p->>'description', '')), '');
    v_id   BIGINT;
BEGIN
    v_perm := core.fn_check_write_permission('adults_only', p->>'chat_id', NULL);
    IF v_perm IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Write rejected (' || v_perm || '): only adult household members (owner/partner) may write to the estate register.');
    END IF;

    IF v_desc IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'description is required (non-empty).');
    END IF;
    IF v_type IS NULL OR v_type NOT IN ('vehicle', 'business_interest', 'firearm', 'pet') THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'invalid asset_type "' || COALESCE(v_type, '') || '" — valid: vehicle | business_interest | firearm | pet (deliberately no other: each type maps to an event-checklist condition).');
    END IF;

    -- Dubletten-Backstop in der fn (dieselbe Regel wie der Resolver des Werkzeugs; der Probelauf meldet ihn vor der Karte)
    -- clone-lint: ok je Register-Tabelle eigene Texte, die Regel selbst liegt im Resolver
    SELECT r.hit_count, r.candidates INTO v_dup_hits, v_dup_cand
      FROM estate.fn_resolve_special_asset(v_desc, v_type, COALESCE(NULLIF(trim(COALESCE(p->>'owner_person_id', '')), ''), 'household')) r;
    IF v_dup_hits > 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'duplicate', 'candidates', v_dup_cand,
            'reason', 'A special asset with this description already exists for the same person (or the household) - remove it with the delete tool if it no longer applies, or use a distinct description.');
    END IF;

    INSERT INTO estate.special_assets (owner_person_id, asset_type, description, notes)
    VALUES (NULLIF(trim(COALESCE(p->>'owner_person_id', '')), ''), v_type, v_desc,
            NULLIF(trim(COALESCE(p->>'notes', '')), ''))
    RETURNING id INTO v_id;
    PERFORM estate.fn_sync_open_cases(p->>'owner_person_id');   -- offene Faelle ziehen nach

    RETURN jsonb_build_object('ok', true, 'special_asset_id', v_id);
END;
$$;
