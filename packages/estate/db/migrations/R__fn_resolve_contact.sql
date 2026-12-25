-- ============================================================
-- estate.fn_resolve_contact (read-only Resolver)
--   Loest einen Schluessel-Kontakt ueber den Namen (erst exakt, bei 0 Treffern ohne Gross-/Kleinschreibung) + optional die
--   Rolle und die Person auf (p_owner: person_id, 'household' = nur Haushalts-Eintraege, NULL/'' = nicht filtern)
--   (Muster: finance.fn_resolve_real_estate). Eingabe: p_name, p_role (NULL/'' = nicht filtern).
--   Rueckgabe: Zeile (id, hit_count, candidates); id nur bei genau einem Treffer, sonst NULL;
--   candidates = [{id,name,role,organization,owner_person_id}] (leer: []).
--   Genutzt von tool_set_/delete_contact (Pre-Gate-Resolve) + als Dubletten-Backstop
--   in tool_create_contact.
-- ============================================================
DROP FUNCTION IF EXISTS estate.fn_resolve_contact(text, text);   -- Signaturwechsel (p_owner), sonst zwei Ueberladungen
CREATE OR REPLACE FUNCTION estate.fn_resolve_contact(
    p_name text,
    p_role text DEFAULT NULL,
    p_owner text DEFAULT NULL
) RETURNS TABLE (
    id         bigint,
    hit_count  int,
    candidates jsonb
) LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_candidates JSONB;
    v_count      INT;
    v_id         BIGINT;
    v_exact      BOOLEAN;
BEGIN
    -- clone-lint: ok dieselbe Regel je Register-Tabelle, wie die Resolver in finance
    FOREACH v_exact IN ARRAY ARRAY[TRUE, FALSE] LOOP
        SELECT
            jsonb_agg(jsonb_build_object(
                'id',              c.id,
                'name',            c.name,
                'role',            c.role,
                'organization',    c.organization,
                'owner_person_id', c.owner_person_id
            ) ORDER BY c.id),
            COUNT(*),
            MIN(c.id)
        INTO v_candidates, v_count, v_id
        FROM estate.contacts c
        WHERE CASE WHEN v_exact THEN c.name = p_name ELSE core.fn_text_same(c.name, p_name) END
          AND (p_role IS NULL OR p_role = '' OR c.role = p_role)
          AND (NULLIF(p_owner, '') IS NULL OR c.owner_person_id = p_owner OR (p_owner = 'household' AND c.owner_person_id IS NULL));
        EXIT WHEN v_count > 0;
    END LOOP;

    RETURN QUERY SELECT
        CASE WHEN v_count = 1 THEN v_id ELSE NULL END,
        COALESCE(v_count, 0),
        COALESCE(v_candidates, '[]'::jsonb);
END;
$$;
