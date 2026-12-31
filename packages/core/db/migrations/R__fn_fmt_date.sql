-- ============================================================
-- core.fn_fmt_date (READ, Datum fuer SQL-gerenderte Dokumente)
--   Formatiert ein Datum im Muster der Sprache (core.ui_languages.date_pattern, Quelle: Core-Manifest
--   languages.list[].date_pattern). Die Muster liefern dieselbe Ausgabe wie die Renderer mit Intl (card_text.ts, ui_render.js)
--   (de 31.12.2026, en-GB 31/12/2026, ko 2026. 12. 31.). Bei uns anders: PostgreSQL hat kein Intl; der Dienst
--   formatiert immer per Intl, nur Texte, die eine DB-fn fertig baut (Notfallmappe, core.fn_ui_text mit typisiertem
--   date-Parameter), nutzen diese fn.
--   Fehlt das Muster oder die Sprache -> ISO 'YYYY-MM-DD'. NULL -> NULL.
--   Kein eigener Grant: liest core.ui_languages; wer sie unter einer Paket-Rolle ruft, braucht dort SELECT
--   (Aufrufer heute: SECURITY-DEFINER-fns wie estate.fn_render_emergency_binder und das Haupt-Credential).
--   Tests: tests/db/core/test_fn_fmt_date.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_fmt_date(p_date date, p_lang text)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN p_date IS NULL THEN NULL
                ELSE to_char(p_date, COALESCE(
                    (SELECT l.date_pattern FROM core.ui_languages l WHERE l.code = p_lang), 'YYYY-MM-DD'))
           END;
$$;
