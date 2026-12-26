-- ============================================================
-- estate.fn_resolve_provider_contract (read-only Resolver)
--   Loest einen Vertrag ueber den Anbieter-Namen (ohne Gross-/Kleinschreibung; exakt gewinnt nur je Person) + optional die
--   Kategorie und die Person auf (p_owner: person_id, 'household' = nur Haushalts-Eintraege, NULL/'' = nicht filtern)
--   (Muster: finance.fn_resolve_real_estate). Rueckgabe: Zeile (id, hit_count, candidates); id nur bei genau
--   einem Treffer, sonst NULL; bei hit_count <> 1 praesentiert das Tool die Kandidaten statt zu schreiben;
--   candidates = [{id,provider,category,customer_no,owner_person_id,owner_name}] (leer: []).
--   p_category NULL/'' = nicht filtern. Genutzt von tool_set_/delete_provider_contract
--   (Pre-Gate-Resolve) + als Dubletten-Backstop in tool_create_provider_contract.
-- ============================================================
DROP FUNCTION IF EXISTS estate.fn_resolve_provider_contract(text, text);   -- Signaturwechsel (p_owner), sonst zwei Ueberladungen
CREATE OR REPLACE FUNCTION estate.fn_resolve_provider_contract(
    p_provider text,
    p_category text DEFAULT NULL,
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
            'provider',        c.provider,
            'category',        c.category,
            'customer_no',     c.customer_no,
            'owner_person_id', c.owner_person_id,
            -- clone-lint: ok Name der Person fuer Karte und Rueckfrage, je Tabelle dieselbe Spalte
            'owner_name',      COALESCE((SELECT h.full_name FROM core.fn_household_persons() h WHERE h.person_id = c.owner_person_id), c.owner_person_id)
        ) ORDER BY c.id),
        COUNT(*),
        MIN(c.id)
    INTO v_candidates, v_count, v_id
    FROM estate.provider_contracts c
    WHERE core.fn_text_same(c.provider, p_provider)
      AND (c.provider = p_provider OR NOT EXISTS (
          SELECT 1 FROM estate.provider_contracts e
          WHERE e.provider = p_provider AND e.owner_person_id IS NOT DISTINCT FROM c.owner_person_id
            AND (p_category IS NULL OR p_category = '' OR e.category = p_category)))
      AND (p_category IS NULL OR p_category = '' OR c.category = p_category)
      -- clone-lint: ok Personen-Filter ueber die Spalten dieser Tabelle
      AND (NULLIF(p_owner, '') IS NULL OR c.owner_person_id = p_owner OR (p_owner = 'household' AND c.owner_person_id IS NULL));

    RETURN QUERY SELECT
        CASE WHEN v_count = 1 THEN v_id ELSE NULL END,
        COALESCE(v_count, 0),
        COALESCE(v_candidates, '[]'::jsonb);
END;
$$;
