-- ============================================================
-- estate.fn_record_directive (ATOMIC UPSERT — Verb record_ wie career.fn_record_job_match)
--   Die eine Schreib-fn des Vorsorge-Dokumente-Registers estate.directives: UPSERT auf den
--   UNIQUE NULLS NOT DISTINCT (owner_person_id, doc_type)-Key — genau ein Registereintrag je
--   (Person|Haushalt, Dokumenttyp); ein Re-Record aktualisiert (idempotent, kein Duplikat,
--   darum record_ statt create_: der create_-Vertrag "legt nur Neues an" widerspraeche dem
--   UPSERT strukturell). owner_person_id NULL/leer = gemeinschaftliche Haushalts-Urkunde
--   (Berliner Testament, Erbvertrag beider Partner).
--   "Entfernen" eines Eintrags = doc_status 'does_not_exist' (bewusst erfasster, ehrlicher
--   Gap) — es gibt kein delete_directive (Register-Semantik).
--   DB-Backstop: core.fn_check_write_permission('adults_only', chat_id) in jeder estate-Write-fn
--   (Kind -> {ok:false} ohne Write). Nur Metadaten, nie Dokument-Inhalte/Geheimnisse
--   (Inhalt haerten Tool-Description + Prompt).
--   UPDATE-Semantik: doc_status wird immer uebernommen (Kern-Aussage des Eintrags); alle
--   anderen Felder partiell (COALESCE: nicht gesendet = unveraendert). Ausnahme Fundort: storage_place_name und
--   location_note gelten zusammen, ein neuer Wert in einem der beiden ersetzt beide.
--   Eingabe jsonb: chat_id, owner_person_id (Slug, ''=Haushalt), doc_type (Pflicht, estate.directive_types),
--     doc_status (Pflicht: exists|does_not_exist|planned), form (privat|notariell|amtlich), registry
--     (ztr|zvr), storage_place_name (-> in-fn Resolve, 0/>1 -> {ok:false}), location_note,
--     authorized_person (Freitext, darf haushalts-extern sein), notes.
--   Rueckgabe: {ok:true, directive_id, created, doc_status} | {ok:false, reason} (korrigierbar,
--     kein RAISE -> kein Owner-Alert); reasons: 'Write rejected (<perm>): …', 'unknown doc_type "<t>" — valid: …',
--     'doc_status is required: …', 'invalid form …', 'invalid registry …', 'storage place "<n>" not found …',
--     'storage place "<n>" is ambiguous …'. updated_at pflegt der Touch-Trigger.
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_record_directive(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_perm     TEXT;
    v_person   TEXT := NULLIF(trim(COALESCE(p->>'owner_person_id', '')), '');
    v_doc_type TEXT := NULLIF(trim(COALESCE(p->>'doc_type', '')), '');
    v_status   TEXT := NULLIF(trim(COALESCE(p->>'doc_status', '')), '');
    v_form     TEXT := NULLIF(trim(COALESCE(p->>'form', '')), '');
    v_registry TEXT := lower(NULLIF(trim(COALESCE(p->>'registry', '')), ''));
    v_sp_name  TEXT := NULLIF(trim(COALESCE(p->>'storage_place_name', '')), '');
    v_sp       RECORD;
    v_sp_id    BIGINT;
    v_existing BIGINT;
    v_id       BIGINT;
BEGIN
    v_perm := core.fn_check_write_permission('adults_only', p->>'chat_id', NULL);
    IF v_perm IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Write rejected (' || v_perm || '): only adult household members (owner/partner) may write to the estate register.');
    END IF;

    -- Korrigierbare Validierung vor dem Write (die CHECKs/FKs sind der strukturelle Backstop):
    IF v_doc_type IS NULL OR NOT EXISTS (SELECT 1 FROM estate.directive_types dt WHERE dt.doc_type = v_doc_type) THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'unknown doc_type "' || COALESCE(v_doc_type, '') || '" — valid: '
            || (SELECT string_agg(dt.doc_type, ', ' ORDER BY dt.ord) FROM estate.directive_types dt));
    END IF;
    IF v_status IS NULL OR v_status NOT IN ('exists', 'does_not_exist', 'planned') THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'doc_status is required: exists | does_not_exist | planned (got "' || COALESCE(v_status, '') || '").');
    END IF;
    IF v_form IS NOT NULL AND v_form NOT IN ('privat', 'notariell', 'amtlich') THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'invalid form "' || v_form || '" — valid: privat | notariell | amtlich.');
    END IF;
    IF v_registry IS NOT NULL AND v_registry NOT IN ('ztr', 'zvr') THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'invalid registry "' || v_registry || '" — valid: ztr | zvr (or omit when not registered).');
    END IF;

    -- Optionale Fundstellen-Aufloesung in-fn ({ok:false} statt RAISE — korrigierbar):
    IF v_sp_name IS NOT NULL THEN
        SELECT r.id, r.hit_count INTO v_sp FROM estate.fn_resolve_storage_place(v_sp_name) r;
        IF v_sp.hit_count = 0 THEN
            RETURN jsonb_build_object('ok', false, 'reason',
                'storage place "' || v_sp_name || '" not found — create it first (create_storage_place) or use location_note for a free-text location.');
        END IF;
        IF v_sp.hit_count > 1 THEN
            RETURN jsonb_build_object('ok', false, 'reason',
                'storage place "' || v_sp_name || '" is ambiguous (' || v_sp.hit_count || ' matches) — ask the user which one.');
        END IF;
        v_sp_id := v_sp.id;
    END IF;

    -- created-Flag: existiert der (Person|Haushalt, Typ)-Eintrag schon? (NULLS NOT DISTINCT-Key)
    SELECT d.id INTO v_existing FROM estate.directives d
    WHERE d.owner_person_id IS NOT DISTINCT FROM v_person AND d.doc_type = v_doc_type;

    INSERT INTO estate.directives (owner_person_id, doc_type, doc_status, form, registry,
                                   storage_place_id, location_note, authorized_person, notes)
    VALUES (v_person, v_doc_type, v_status, v_form, v_registry, v_sp_id,
            NULLIF(trim(COALESCE(p->>'location_note', '')), ''),
            NULLIF(trim(COALESCE(p->>'authorized_person', '')), ''),
            NULLIF(trim(COALESCE(p->>'notes', '')), ''))
    ON CONFLICT (owner_person_id, doc_type) DO UPDATE SET
        doc_status        = EXCLUDED.doc_status,   -- Kern-Aussage: immer uebernehmen
        form              = COALESCE(EXCLUDED.form, estate.directives.form),
        registry          = COALESCE(EXCLUDED.registry, estate.directives.registry),
        -- Ein neu genannter Fundort loest den alten ganz ab (Ablageort wie Freitext); ohne Angabe bleiben beide
        storage_place_id  = CASE WHEN EXCLUDED.location_note IS NOT NULL OR EXCLUDED.storage_place_id IS NOT NULL
                                 THEN EXCLUDED.storage_place_id ELSE estate.directives.storage_place_id END,
        location_note     = CASE WHEN EXCLUDED.location_note IS NOT NULL OR EXCLUDED.storage_place_id IS NOT NULL
                                 THEN EXCLUDED.location_note ELSE estate.directives.location_note END,
        authorized_person = COALESCE(EXCLUDED.authorized_person, estate.directives.authorized_person),
        notes             = COALESCE(EXCLUDED.notes, estate.directives.notes)
    RETURNING id INTO v_id;
    PERFORM estate.fn_sync_open_cases(v_person);   -- offene Faelle ziehen nach

    RETURN jsonb_build_object('ok', true, 'directive_id', v_id,
                              'created', (v_existing IS NULL), 'doc_status', v_status);
END;
$$;
