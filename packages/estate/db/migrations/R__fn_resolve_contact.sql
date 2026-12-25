-- ============================================================
-- estate.fn_resolve_contact (read-only Resolver)
--   Loest einen Schluessel-Kontakt ueber den Namen (ohne Gross-/Kleinschreibung; exakt gewinnt nur je Person) + optional die
--   Rolle und die Person auf (p_owner: person_id, 'household' = nur Haushalts-Eintraege, NULL/'' = nicht filtern)
--   (Muster: finance.fn_resolve_real_estate). Eingabe: p_name, p_role (NULL/'' = nicht filtern).
--   Rueckgabe: Zeile (id, hit_count, candidates); id nur bei genau einem Treffer, sonst NULL;
--   candidates = [{id,name,role,organization,owner_person_id,owner_name}] (leer: []).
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
BEGIN
    -- clone-lint: ok je Register-Tabelle eigene Spalten; exakt gewinnt nur innerhalb derselben Person
    SELECT
        jsonb_agg(jsonb_build_object(
            'id',              c.id,
            'name',            c.name,
            'role',            c.role,
            'organization',    c.organization,
            'owner_person_id', c.owner_person_id,
            -- clone-lint: ok Name der Person fuer Karte und Rueckfrage, je Tabelle dieselbe Spalte
            'owner_name',      COALESCE((SELECT h.full_name FROM core.fn_household_persons() h WHERE h.person_id = c.owner_person_id), c.owner_person_id)
        ) ORDER BY c.id),
        COUNT(*),
        MIN(c.id)
    INTO v_candidates, v_count, v_id
    FROM estate.contacts c
    WHERE core.fn_text_same(c.name, p_name)
      AND (c.name = p_name OR NOT EXISTS (
          SELECT 1 FROM estate.contacts e
          WHERE e.name = p_name AND e.owner_person_id IS NOT DISTINCT FROM c.owner_person_id
            AND (p_role IS NULL OR p_role = '' OR e.role = p_role)))
      AND (p_role IS NULL OR p_role = '' OR c.role = p_role)
      -- clone-lint: ok Personen-Filter ueber die Spalten dieser Tabelle
      AND (NULLIF(p_owner, '') IS NULL OR c.owner_person_id = p_owner OR (p_owner = 'household' AND c.owner_person_id IS NULL));

    RETURN QUERY SELECT
        CASE WHEN v_count = 1 THEN v_id ELSE NULL END,
        COALESCE(v_count, 0),
        COALESCE(v_candidates, '[]'::jsonb);
END;
$$;
