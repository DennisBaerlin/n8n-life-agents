-- ============================================================
-- estate.fn_resolve_special_asset (read-only Resolver)
--   Loest einen Sonderfall-Stub ueber die Beschreibung (erst exakt, bei 0 Treffern ohne Gross-/Kleinschreibung) + optional
--   den Typ und die Person auf (p_owner: person_id, 'household' = nur Haushalts-Eintraege, NULL/'' = nicht filtern)
--   (Muster: finance.fn_resolve_real_estate). Die Beschreibung ist der einzige Frei-Identifikator
--   der Stubs — der Agent liest sie vorher exakt aus dem Register (Register-first-Vertrag der Instructions).
--   Eingabe: p_description, p_asset_type (NULL/'' = nicht filtern). Rueckgabe: Zeile (id, hit_count,
--   candidates); id nur bei genau einem Treffer, sonst NULL; candidates =
--   [{id,asset_type,description,owner_person_id}] (leer: []).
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
    v_exact      BOOLEAN;
BEGIN
    -- clone-lint: ok dieselbe Regel je Register-Tabelle, wie die Resolver in finance
    FOREACH v_exact IN ARRAY ARRAY[TRUE, FALSE] LOOP
        SELECT
            jsonb_agg(jsonb_build_object(
                'id',              s.id,
                'asset_type',      s.asset_type,
                'description',     s.description,
                'owner_person_id', s.owner_person_id
            ) ORDER BY s.id),
            COUNT(*),
            MIN(s.id)
        INTO v_candidates, v_count, v_id
        FROM estate.special_assets s
        WHERE CASE WHEN v_exact THEN s.description = p_description ELSE core.fn_text_same(s.description, p_description) END
          AND (p_asset_type IS NULL OR p_asset_type = '' OR s.asset_type = p_asset_type)
          AND (NULLIF(p_owner, '') IS NULL OR s.owner_person_id = p_owner OR (p_owner = 'household' AND s.owner_person_id IS NULL));
        EXIT WHEN v_count > 0;
    END LOOP;

    RETURN QUERY SELECT
        CASE WHEN v_count = 1 THEN v_id ELSE NULL END,
        COALESCE(v_count, 0),
        COALESCE(v_candidates, '[]'::jsonb);
END;
$$;
