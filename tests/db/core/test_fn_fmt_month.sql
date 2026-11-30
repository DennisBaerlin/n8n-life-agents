-- tests/db/core/test_fn_fmt_month.sql
-- core.fn_fmt_month: Monat wie die month-Art der Render-Bibliothek (Intl) im Workflow.
--   [1] lang: de Februar 2027 / en February 2027 / ko 2027년 2월; Dezember; Maerz mit Umlaut.
--   [2] kurz: de 02.2027 / en 02/2027 / ko 2027. 02. (Datumsmuster der Sprache ohne Tag).
--   [3] NULL -> NULL, kein Monat -> unveraendert, unbekannte Sprache -> Fallback en.
--   [4] core.fn_ui_text rendert einen typisierten month-Wert ueber fn_fmt_month (style long und kurz).
-- Texte self-seeded (db_test hat kein seed_data). Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE r text;
BEGIN
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.fmt.month_year', 'de', '{month} {year}', 'core'), ('core.fmt.month_year', 'en', '{month} {year}', 'core'),
    ('core.fmt.month_year', 'ko', '{year}년 {month}', 'core'),
    ('core.fmt.month_2', 'de', 'Februar', 'core'), ('core.fmt.month_2', 'en', 'February', 'core'), ('core.fmt.month_2', 'ko', '2월', 'core'),
    ('core.fmt.month_3', 'de', 'März', 'core'), ('core.fmt.month_12', 'de', 'Dezember', 'core'),
    ('core.t.month_test', 'de', 'Ab {m} frei', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  INSERT INTO core.ui_languages (code, name, locale, date_pattern, ord) VALUES
    ('de', 'Deutsch', 'de-DE', 'DD.MM.YYYY', 1), ('en', 'English', 'en-GB', 'DD/MM/YYYY', 2), ('ko', '한국어', 'ko-KR', 'YYYY. MM. DD.', 3)
  ON CONFLICT (code) DO UPDATE SET date_pattern = EXCLUDED.date_pattern, locale = EXCLUDED.locale;

  IF core.fn_fmt_month('2027-02', 'de', true) IS DISTINCT FROM 'Februar 2027'
     OR core.fn_fmt_month('2027-02', 'en', true) IS DISTINCT FROM 'February 2027'
     OR core.fn_fmt_month('2027-02', 'ko', true) IS DISTINCT FROM '2027년 2월'
     OR core.fn_fmt_month('2026-12', 'de', true) IS DISTINCT FROM 'Dezember 2026'
     OR core.fn_fmt_month('2027-03', 'de', true) IS DISTINCT FROM 'März 2027' THEN
    RAISE EXCEPTION 'FAIL [1] lang: % / % / %', core.fn_fmt_month('2027-02', 'de', true), core.fn_fmt_month('2027-02', 'en', true),
      core.fn_fmt_month('2027-02', 'ko', true); END IF;
  IF core.fn_fmt_month('2027-02', 'de') IS DISTINCT FROM '02.2027' OR core.fn_fmt_month('2027-02', 'en') IS DISTINCT FROM '02/2027'
     OR core.fn_fmt_month('2027-02', 'ko') IS DISTINCT FROM '2027. 02.' THEN
    RAISE EXCEPTION 'FAIL [2] kurz: % / % / %', core.fn_fmt_month('2027-02', 'de'), core.fn_fmt_month('2027-02', 'en'), core.fn_fmt_month('2027-02', 'ko'); END IF;
  IF core.fn_fmt_month(NULL, 'de') IS NOT NULL OR core.fn_fmt_month('Februar', 'de') IS DISTINCT FROM 'Februar'
     OR core.fn_fmt_month('2027-13', 'de') IS DISTINCT FROM '2027-13' OR core.fn_fmt_month('2027-02', 'xx', true) IS DISTINCT FROM 'February 2027' THEN
    RAISE EXCEPTION 'FAIL [3] Randfaelle'; END IF;
  r := core.fn_ui_text('core.t.month_test', 'de', '{"m":{"kind":"month","value":"2027-02","style":"long"}}');
  IF r IS DISTINCT FROM 'Ab Februar 2027 frei' THEN RAISE EXCEPTION 'FAIL [4] fn_ui_text lang: %', r; END IF;
  r := core.fn_ui_text('core.t.month_test', 'de', '{"m":{"kind":"month","value":"2027-02"}}');
  IF r IS DISTINCT FROM 'Ab 02.2027 frei' THEN RAISE EXCEPTION 'FAIL [4] fn_ui_text kurz: %', r; END IF;
  RAISE NOTICE 'PASS test_fn_fmt_month';
END $$;
ROLLBACK;
