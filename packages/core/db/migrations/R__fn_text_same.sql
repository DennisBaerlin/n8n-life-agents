-- ============================================================
-- fn_text_same (READ HELPER, IMMUTABLE) -- Textvergleich ohne Gross-/Kleinschreibung und Rand-Leerzeichen
--   Die eine Adresse fuer "ist das derselbe Name / dasselbe Thema": Dubletten-Pruefungen der create_*-fns, Themen und
--   offene Punkte der Berater-Plaene, Personen im Haushalts-Kontext; finance.fn_name_matches delegiert den unscharfen
--   Zweig. Kein Pattern: '_' und '%' sind normale Zeichen.
--   Zwei LANGUAGE-sql-Leser, deren Datei vor dieser geladen wird, vergleichen weiter inline mit derselben Formel
--   (fn_advisor_open_points, fn_advisor_record_check_findings).
--   Eingabe: p_a, p_b. Rueckgabe: boolean; NULL, wenn eine Seite NULL ist (wie der Vergleich selbst).
-- Tests: tests/db/core/test_fn_text_same.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_text_same(p_a text, p_b text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT lower(btrim(p_a)) = lower(btrim(p_b));
$$;
