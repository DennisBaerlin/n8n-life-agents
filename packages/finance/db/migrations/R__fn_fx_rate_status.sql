-- fn_fx_rate_status (READ) -- Wechselkurs-Stand je aktiver Fremdwaehrung (eine Adresse fuer "fehlt ein Kurs?")
--   Ein Eintrag je Waehrung aus fn_active_currencies, also auch fuer die erst vom Kursabruf gelernte Waehrung.
--   Eingabe: keine; Grenze aus core.config finance.fx_stale_days (Default 7), fuer einen vom Nutzer genannten Kurs
--   (source = fn_manual_rate_source()) finance.manual_rate_stale_days.
--   Rueckgabe: code, last_as_of (juengster EUR-Kurs, NULL ohne Kurs), status missing | stale (Alter > Grenze) | ok,
--   source (Quelle des juengsten Kurses, NULL ohne Kurs).
--   Seiteneffekte: keine. Keine Fremdwaehrung -> keine Zeile; Aufrufer im Workflow aggregieren (0 Zeilen = kein Item).
-- Rueckgabe-Typ waechst (source): CREATE OR REPLACE kann ihn nicht aendern.
DROP FUNCTION IF EXISTS finance.fn_fx_rate_status();
CREATE OR REPLACE FUNCTION finance.fn_fx_rate_status()
RETURNS TABLE (code text, last_as_of date, status text, source text) LANGUAGE sql STABLE AS $$
  WITH last_rate AS (
    SELECT DISTINCT ON (ac.code) ac.code, fxr.as_of AS last_as_of, fxr.source::text AS source
    FROM finance.fn_active_currencies() ac
    LEFT JOIN finance.fx_rates fxr ON fxr.base_currency = 'EUR' AND fxr.quote_currency = ac.code
    ORDER BY ac.code, fxr.as_of DESC NULLS LAST
  )
  SELECT l.code, l.last_as_of,
         CASE WHEN l.last_as_of IS NULL THEN 'missing'
              WHEN current_date - l.last_as_of >
                   CASE WHEN l.source = finance.fn_manual_rate_source()
                        THEN core.fn_config_require('finance', 'finance', 'manual_rate_stale_days')::numeric
                        ELSE core.fn_config_require('finance', 'finance', 'fx_stale_days')::numeric END THEN 'stale'
              ELSE 'ok' END,
         l.source
  FROM last_rate l
$$;
