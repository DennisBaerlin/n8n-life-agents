-- ============================================================
-- fn_name_matches (READ HELPER, IMMUTABLE — Namensvergleich der Resolver)
--   Die eine Vergleichsregel aller fn_resolve_*-Namensaufloesungen ("erst exakt, nur bei 0 Treffern ohne
--   Gross-/Kleinschreibung"). Eingabe: p_candidate, p_name, p_exact. Rueckgabe: boolean.
--     p_exact = TRUE  -> p_candidate = p_name
--     p_exact = FALSE -> core.fn_text_same (lower(btrim()) beider Seiten gleich; kein Pattern: '_'/'%' sind normale Zeichen)
--   Die Resolver rufen erst mit TRUE und nur bei 0 Treffern mit FALSE -> Bestandspaare, die sich nur in der
--   Schreibweise unterscheiden, bleiben bei exakter Eingabe eindeutig.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_name_matches(p_candidate text, p_name text, p_exact boolean)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE WHEN p_exact THEN p_candidate = p_name
                ELSE core.fn_text_same(p_candidate, p_name) END;
$$;
