-- ============================================================
-- finance.fn_account_label_symbol(p_label, p_fallback) (READ, IMMUTABLE) — Zeichen eines Kontos aus seinem Label
--   Das Label aus finance.fn_account_label beginnt mit dem Konto-Zeichen und einem Leerzeichen; ist das erste Wort kein
--   Zeichen (Buchstaben oder Ziffern, z. B. ein Name mit Zeichen am Ende), kommt p_fallback. Fuer Bild-Zeilen, die ein Konto als
--   Symbol zeigen (Umbuchen-Zeile der Karte Konto knapp, Uebertrag in der Vorschlags-Liste).
--   RUECKGABE: text.
--   Tests: tests/db/finance/test_fn_advisor_alert_prompt.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_label_symbol(p_label text, p_fallback text)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN split_part(COALESCE(p_label, ''), ' ', 1) ~ '^[^[:alnum:][:space:]]+$'
                THEN split_part(p_label, ' ', 1) ELSE p_fallback END;
$$;
REVOKE ALL ON FUNCTION finance.fn_account_label_symbol(text, text) FROM public;
