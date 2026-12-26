-- ============================================================
-- fn_ui_money (READ-ONLY, IMMUTABLE — typisierter Wert fester Texte)
--   Eingabe: p_value numeric, p_currency text (Default 'EUR'), p_sign boolean, p_whole boolean, p_unit boolean.
--   Betrag als typisierter Rohwert {kind:'money', value, currency} fuer core.fn_ui_tpl-Parameter; der Workflow
--   formatiert per Intl im Locale des Empfaengers (nie to_char: das Format hinge an lc_numeric der Session).
--   value auf 2 Stellen gerundet (Anzeige-Wert; gerechnet ist vorher), NULL -> null (Renderer: '—').
--   p_sign = true -> zusaetzlich sign:true (Renderer setzt '+' vor positive Betraege, z. B. Gewinn seit Kauf); der
--   Schluessel fehlt sonst, damit bestehende Werte unveraendert bleiben.
--   p_whole = true -> zusaetzlich digits:0: der Renderer zeigt ganze Einheiten (Schaetzwerte).
--   Der Wert bleibt genau (2 Stellen): card_lines stehen auch im Tool-Ergebnis, das Modell darf dort keinen
--   gerundeten Wert lesen. Wer nie ueber einer Grenze anzeigen darf ("hoechstens …"), rundet vorher selbst ab.
--   p_unit = true -> Preis je Stueck: unter 1 bleibt der Wert ungerundet und traegt unit:true, der Renderer zeigt drei zaehlende
--   Stellen (0,00412 € statt 0,00 €); ab 1 wie jeder Betrag.
--   Name und Verhalten stabil halten (Karten-Texte und Uebersicht nutzen sie).
--   Rueckgabe: {kind:'money', value, currency[, sign:true][, digits:0][, unit:true]}
--   Tests: tests/db/core/test_fn_ui_values.sql
-- ============================================================
-- Alte Signaturen muessen weg, sonst waeren Aufrufe mehrdeutig.
DROP FUNCTION IF EXISTS core.fn_ui_money(numeric, text);
DROP FUNCTION IF EXISTS core.fn_ui_money(numeric, text, boolean);
DROP FUNCTION IF EXISTS core.fn_ui_money(numeric, text, boolean, boolean);
CREATE OR REPLACE FUNCTION core.fn_ui_money(p_value numeric, p_currency text DEFAULT 'EUR', p_sign boolean DEFAULT FALSE,
                                            p_whole boolean DEFAULT FALSE, p_unit boolean DEFAULT FALSE)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('kind', 'money', 'value', round(p_value, CASE WHEN u.small THEN 8 ELSE 2 END), 'currency', COALESCE(p_currency, 'EUR'))
           || CASE WHEN p_sign THEN '{"sign":true}'::jsonb ELSE '{}'::jsonb END
           || CASE WHEN p_whole THEN '{"digits":0}'::jsonb ELSE '{}'::jsonb END
           || CASE WHEN u.small THEN '{"unit":true}'::jsonb ELSE '{}'::jsonb END
      FROM (SELECT p_unit AND p_value <> 0 AND abs(p_value) < 1 AS small) u;
$$;
