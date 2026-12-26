-- ============================================================
-- estate.fn_resolve_special_asset (read-only Resolver)
--   Loest einen Sonderfall-Stub ueber die Beschreibung (ohne Gross-/Kleinschreibung; exakt gewinnt nur je Person) + optional
--   den Typ und die Person auf (p_owner: person_id, 'household' = nur Haushalts-Eintraege, NULL/'' = nicht filtern)
--   (Muster: finance.fn_resolve_real_estate). Die Beschreibung ist der einzige Frei-Identifikator
--   der Stubs — der Agent liest sie vorher exakt aus dem Register (Register-first-Vertrag der Instructions).
--   Eingabe: p_description, p_asset_type (NULL/'' = nicht filtern). Rueckgabe: Zeile (id, hit_count,
--   candidates); id nur bei genau einem Treffer, sonst NULL; candidates =
--   [{id,asset_type,description,owner_person_id,owner_name}] (leer: []).
--   Genutzt von tool_delete_special_asset (Pre-Gate-Resolve) + als Dubletten-Backstop
--   in tool_create_special_asset.
-- ============================================================
DROP FUNCTION IF EXISTS estate.fn_resolve_special_asset(text, text);   -- Signaturwechsel (p_owner), sonst zwei Ueberladungen
CREATE OR REPLACE FUNCTION estate.fn_resolve_special_asset(
    p_description text,
    p_asset_type  text DEFAULT NULL,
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
            'id',              s.id,
            'asset_type',      s.asset_type,
            'description',     s.description,
            'owner_person_id', s.owner_person_id,
            -- clone-lint: ok Name der Person fuer Karte und Rueckfrage, je Tabelle dieselbe Spalte
            'owner_name',      COALESCE((SELECT h.full_name FROM core.fn_household_persons() h WHERE h.person_id = s.owner_person_id), s.owner_person_id)
        ) ORDER BY s.id),
        COUNT(*),
        MIN(s.id)
    INTO v_candidates, v_count, v_id
    FROM estate.special_assets s
    WHERE core.fn_text_same(s.description, p_description)
      AND (s.description = p_description OR NOT EXISTS (
          SELECT 1 FROM estate.special_assets e
          WHERE e.description = p_description AND e.owner_person_id IS NOT DISTINCT FROM s.owner_person_id
            AND (p_asset_type IS NULL OR p_asset_type = '' OR e.asset_type = p_asset_type)))
      AND (p_asset_type IS NULL OR p_asset_type = '' OR s.asset_type = p_asset_type)
      -- clone-lint: ok Personen-Filter ueber die Spalten dieser Tabelle
      AND (NULLIF(p_owner, '') IS NULL OR s.owner_person_id = p_owner OR (p_owner = 'household' AND s.owner_person_id IS NULL));

    RETURN QUERY SELECT
        CASE WHEN v_count = 1 THEN v_id ELSE NULL END,
        COALESCE(v_count, 0),
        COALESCE(v_candidates, '[]'::jsonb);
END;
$$;
