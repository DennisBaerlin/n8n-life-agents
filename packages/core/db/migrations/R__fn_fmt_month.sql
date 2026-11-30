-- ============================================================
-- core.fn_fmt_month (READ, Monat fuer SQL-gerenderte Texte)
--   Formatiert einen Monat 'YYYY-MM' in der Sprache so wie die month-Art der Render-Bibliothek im Workflow (Intl):
--   p_long = false -> Datumsmuster der Sprache ohne den Tag (core.ui_languages.date_pattern: de 02.2027, en-GB 02/2027,
--   ko 2027. 02.); p_long = true -> Monatsname und Jahr aus dem Textkatalog (core.fmt.month_<n>, Reihenfolge
--   core.fmt.month_year: de Februar 2027, en February 2027, ko 2027년 2월). Bei uns anders: PostgreSQL hat kein Intl;
--   Workflows formatieren per Intl, nur Texte, die eine DB-fn fertig baut (core.fn_ui_text mit typisiertem month-Wert),
--   nutzen diese fn. Kein Kurz-Fenster ohne Jahr: der Chat zeigt Monate immer mit Jahr.
--   Eingabe: p_value 'YYYY-MM' (anderes -> unveraendert, NULL -> NULL), p_lang, p_long (Default false).
--   Rueckgabe: text
--   Tests: tests/db/core/test_fn_fmt_month.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_fmt_month(p_value text, p_lang text, p_long boolean DEFAULT FALSE)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_d   date;
    v_pat text;
BEGIN
    IF p_value IS NULL OR p_value !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' THEN
        RETURN p_value;
    END IF;
    v_d := (p_value || '-01')::date;
    IF p_long THEN
        RETURN core.fn_ui_text('core.fmt.month_year', p_lang, jsonb_build_object(
            'month', core.fn_ui_text((ARRAY['core.fmt.month_1', 'core.fmt.month_2', 'core.fmt.month_3', 'core.fmt.month_4', 'core.fmt.month_5', 'core.fmt.month_6', 'core.fmt.month_7', 'core.fmt.month_8', 'core.fmt.month_9', 'core.fmt.month_10', 'core.fmt.month_11', 'core.fmt.month_12'])[extract(month FROM v_d)::int], p_lang),
            'year', to_char(v_d, 'YYYY')));
    END IF;
    v_pat := COALESCE((SELECT l.date_pattern FROM core.ui_languages l WHERE l.code = p_lang), 'YYYY-MM-DD');
    -- der Tag faellt mit seinem Trenner weg: vorn (DD.MM.YYYY, DD/MM/YYYY) oder hinten (YYYY. MM. DD.)
    RETURN to_char(v_d, regexp_replace(v_pat, '^DD[^A-Za-z]*|\s*DD[^A-Za-z ]*$', ''));
END $$;
