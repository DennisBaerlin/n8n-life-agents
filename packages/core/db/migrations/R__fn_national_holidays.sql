-- ============================================================
-- fn_national_holidays (rein, IMMUTABLE) -- die bundesweiten gesetzlichen Feiertage eines Jahres
--   Landes-Feiertage ergaenzt estate.fn_public_holidays. Eingabe: p_year. Rueckgabe: date[].
--   Tests: tests/db/core/test_fn_national_holidays.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_national_holidays(p_year int)
RETURNS date[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_easter DATE := core.fn_easter_sunday(p_year);
BEGIN
    RETURN ARRAY[
        make_date(p_year, 1, 1),       -- Neujahr
        v_easter - 2,                  -- Karfreitag
        v_easter + 1,                  -- Ostermontag
        make_date(p_year, 5, 1),       -- Tag der Arbeit
        v_easter + 39,                 -- Christi Himmelfahrt
        v_easter + 50,                 -- Pfingstmontag
        make_date(p_year, 10, 3),      -- Tag der Deutschen Einheit
        make_date(p_year, 12, 25),     -- 1. Weihnachtstag
        make_date(p_year, 12, 26)      -- 2. Weihnachtstag
    ];
END;
$$;

-- ============================================================
-- fn_easter_sunday (rein, IMMUTABLE) -- Ostersonntag eines Jahres
--   Gauss'sche Osterformel (Gregorianischer Kalender) mit den zwei Korrektur-Ausnahmen (z. B. 1954, 1981).
--   Eingabe: p_year. Rueckgabe: date.
--   Tests: tests/db/core/test_fn_national_holidays.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_easter_sunday(p_year int)
RETURNS date LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    a INT := p_year % 19;
    k INT := p_year / 100;
    m INT;
    n INT;
    d INT;
    e INT;
BEGIN
    m := (15 - (13 + 8 * k) / 25 + k - k / 4) % 30;
    n := (4 + k - k / 4) % 7;
    d := (19 * a + m) % 30;
    e := (2 * (p_year % 4) + 4 * (p_year % 7) + 6 * d + n) % 7;
    IF d = 29 AND e = 6 THEN
        RETURN make_date(p_year, 4, 19);
    ELSIF d = 28 AND e = 6 AND ((11 * m + 11) % 30) < 19 THEN
        RETURN make_date(p_year, 4, 18);
    END IF;
    RETURN make_date(p_year, 3, 22) + d + e;
END;
$$;

-- ============================================================
-- fn_next_workday (rein, IMMUTABLE) -- derselbe Tag, wenn er ein Werktag ist, sonst der naechste
--   Samstag, Sonntag und bundesweite Feiertage zaehlen nicht. Landes-Feiertage bleiben Werktage: eine Frist endet damit im
--   Zweifel frueher, nie zu spaet. Eingabe: p_date. Rueckgabe: date (NULL -> NULL).
--   Tests: tests/db/core/test_fn_national_holidays.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_next_workday(p_date date)
RETURNS date LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_d DATE := p_date;
BEGIN
    WHILE extract(isodow FROM v_d) >= 6 OR v_d = ANY (core.fn_national_holidays(extract(year FROM v_d)::int)) LOOP
        v_d := v_d + 1;
    END LOOP;
    RETURN v_d;
END;
$$;
