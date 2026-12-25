-- ============================================================
-- fn_config_eur_in_currency (READ, STABLE) -- EUR-Betrag aus core.config (Kategorie finance) in einer Kontowaehrung
--   Die eine Adresse der Regel „Euro-Einstellung -> Kontowaehrung“:
--   Wert = core.fn_config_require('finance', 'finance', p_key)::numeric (fehlend -> config_missing, kaputt -> Cast-Fehler;
--   Grenzen prueft der Trigger auf core.config); 0 bleibt 0 (z. B. Puffer 0). EUR -> unveraendert. Sonst Wert / EUR-Wert
--   einer Einheit zum Stichtag p_as_of (fn_to_eur_unrounded: juengster Kurs <= Stichtag, sonst juengster ueberhaupt),
--   ungerundet geteilt (1 CLP = 0.00069 EUR wurde mit Cent-Rundung 0.00 -> Betrag still wirkungslos), Ergebnis auf Cent.
--   Ohne Kurs NULL, nie der rohe EUR-Wert; der Konsument entscheidet die Rueckfallebene.
--   Konsumenten: fn_account_outlook (coverage_buffer_eur, ohne Kurs EUR-Wert), fn_statement_prepare und
--   fn_statement_expenses (everyday_oneoff_eur, everyday_list_eur; ohne Kurs keine Grenze).
--   Tests: tests/db/finance/test_fn_config_eur_in_currency.sql
-- ============================================================
-- Die Fassung mit Standard-Argument (p_default) bliebe sonst als Ueberladung stehen.
DROP FUNCTION IF EXISTS finance.fn_config_eur_in_currency(text, numeric, char(3), date);

CREATE OR REPLACE FUNCTION finance.fn_config_eur_in_currency(p_key text, p_currency char(3), p_as_of date)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_eur  NUMERIC := core.fn_config_require('finance', 'finance', p_key)::numeric;
    v_eur1 NUMERIC;
BEGIN
    IF p_currency = 'EUR' THEN RETURN v_eur; END IF;
    v_eur1 := finance.fn_to_eur_unrounded(1, p_currency, p_as_of);
    RETURN CASE WHEN v_eur1 > 0 THEN round(v_eur / v_eur1, 2) END;
END;
$$;
