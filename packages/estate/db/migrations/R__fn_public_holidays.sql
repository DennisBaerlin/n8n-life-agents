-- ============================================================
-- estate.fn_public_holidays (Fristen-Engine — IMMUTABLE, reine Arithmetik)
--   Liefert die gesetzlichen Feiertage eines Jahres in einem Bundesland als date[] — die Basis der
--   Werktags-Berechnung (fn_add_business_days) fuer § 28 PStG (Sterbefallanzeige am 3. Werktag).
--   IMMUTABLE, weil keine Tabelle gelesen wird (sobald eine Fristen-fn eine Tabelle
--   liest -> STABLE): core.fn_national_holidays (bundesweit) + geschlossene 16-Laender-IF-Kette fuer die
--   landesspezifischen (Heilige Drei Koenige,
--   Frauentag, Fronleichnam, Mariae Himmelfahrt, Weltkindertag, Reformationstag, Allerheiligen,
--   Buss- und Bettag). Konservativ: nur landesweite Feiertage — kommunale (z. B. Mariae
--   Himmelfahrt in Teilen Bayerns) werden bewusst nicht gezaehlt (weniger Feiertage -> Werktage
--   akkumulieren schneller -> fruehere Frist = konservativ, wie der bewusste Verzicht auf § 193 BGB).
--   Unbekannter/leerer Bundesland-Slug -> nur die bundesweiten Feiertage (kein Wurf).
--   Eingabe: p_year int, p_bundesland text (16-Laender-Slug). Rueckgabe: date[].
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_public_holidays(p_year int, p_bundesland text)
RETURNS date[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_easter     DATE := core.fn_easter_sunday(p_year);
    v_bl         TEXT := lower(COALESCE(p_bundesland, ''));
    v_h          DATE[] := core.fn_national_holidays(p_year);
BEGIN
    -- Landesspezifische (nur landesweite) Feiertage.
    IF v_bl IN ('baden_wuerttemberg', 'bayern', 'sachsen_anhalt') THEN
        v_h := v_h || make_date(p_year, 1, 6);                        -- Heilige Drei Koenige
    END IF;
    IF v_bl IN ('berlin', 'mecklenburg_vorpommern') THEN
        v_h := v_h || make_date(p_year, 3, 8);                        -- Internationaler Frauentag
    END IF;
    IF v_bl IN ('baden_wuerttemberg', 'bayern', 'hessen', 'nordrhein_westfalen', 'rheinland_pfalz', 'saarland') THEN
        v_h := v_h || (v_easter + 60);                               -- Fronleichnam
    END IF;
    IF v_bl = 'saarland' THEN
        v_h := v_h || make_date(p_year, 8, 15);                       -- Mariae Himmelfahrt (landesweit nur SL)
    END IF;
    IF v_bl = 'thueringen' THEN
        v_h := v_h || make_date(p_year, 9, 20);                       -- Weltkindertag
    END IF;
    IF v_bl IN ('brandenburg', 'mecklenburg_vorpommern', 'sachsen', 'sachsen_anhalt', 'thueringen',
                'bremen', 'hamburg', 'niedersachsen', 'schleswig_holstein') THEN
        v_h := v_h || make_date(p_year, 10, 31);                      -- Reformationstag (5 oestl. + 4 noerdl. seit 2018)
    END IF;
    IF v_bl IN ('baden_wuerttemberg', 'bayern', 'nordrhein_westfalen', 'rheinland_pfalz', 'saarland') THEN
        v_h := v_h || make_date(p_year, 11, 1);                       -- Allerheiligen
    END IF;
    IF v_bl = 'sachsen' THEN
        -- Buss- und Bettag = Mittwoch (isodow 3) vor dem 23.11. -> im Fenster [16.11., 22.11.].
        v_h := v_h || (make_date(p_year, 11, 22)
                       - ((EXTRACT(isodow FROM make_date(p_year, 11, 22))::int - 3 + 7) % 7));
    END IF;

    RETURN v_h;
END;
$$;
