-- tests/db/core/test_fn_ui_day.sql
-- core.fn_ui_day („1. Februar“, das Jahr nur, wenn es nicht das laufende ist) und core.fn_ui_month_day („am 13.“, „am Monatsende“), gerendert in de/en/ko.
BEGIN;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.fmt.day_month', 'de', '{day}. {month}', 'core'), ('core.fmt.day_month', 'en', '{day} {month}', 'core'), ('core.fmt.day_month', 'ko', '{month} {day}일', 'core'),
  ('core.fmt.day_month_year', 'de', '{day}. {month} {year}', 'core'), ('core.fmt.day_month_year', 'en', '{day} {month} {year}', 'core'), ('core.fmt.day_month_year', 'ko', '{year}년 {month} {day}일', 'core'),
  ('core.fmt.month_2', 'de', 'Februar', 'core'), ('core.fmt.month_2', 'en', 'February', 'core'), ('core.fmt.month_2', 'ko', '2월', 'core'), ('core.fmt.month_12', 'de', 'Dezember', 'core'),
  ('core.fmt.on_day', 'de', 'am {day}.', 'core'), ('core.fmt.on_day', 'en', 'on day {day}', 'core'), ('core.fmt.on_day', 'ko', '{day}일', 'core'),
  ('core.fmt.on_last_day', 'de', 'am Monatsende', 'core'), ('core.fmt.on_second_last_day', 'de', 'am vorletzten Tag', 'core'), ('core.t.wrap', 'de', '{v}', 'core'), ('core.t.wrap', 'en', '{v}', 'core'), ('core.t.wrap', 'ko', '{v}', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      (core.fn_ui_day('2027-02-01', '2027-03-03'), 'de', '1. Februar'), (core.fn_ui_day('2027-02-01', '2027-03-03'), 'en', '1 February'), (core.fn_ui_day('2027-02-01', '2027-03-03'), 'ko', '2월 1일'),
      (core.fn_ui_day('2026-12-31', '2027-01-02'), 'de', '31. Dezember 2026'), (core.fn_ui_day('2026-02-01', '2027-01-02'), 'en', '1 February 2026'), (core.fn_ui_day('2026-02-01', '2027-01-02'), 'ko', '2026년 2월 1일'),
      (core.fn_ui_month_day(13), 'de', 'am 13.'), (core.fn_ui_month_day(1), 'en', 'on day 1'), (core.fn_ui_month_day(13), 'ko', '13일'),
      (core.fn_ui_month_day(-1), 'de', 'am Monatsende'), (core.fn_ui_month_day(31), 'de', 'am Monatsende'), (core.fn_ui_month_day(-2), 'de', 'am vorletzten Tag')) v(val, lang, want) LOOP
    IF core.fn_ui_text('core.t.wrap', r.lang, jsonb_build_object('v', r.val)) IS DISTINCT FROM r.want THEN
      RAISE EXCEPTION 'FAIL ui_day [%]: % statt %', r.lang, core.fn_ui_text('core.t.wrap', r.lang, jsonb_build_object('v', r.val)), r.want; END IF;
  END LOOP;
  -- ohne Stichtag zaehlt heute
  IF core.fn_ui_day(core.fn_today())->>'value' <> 'core.fmt.day_month' OR core.fn_ui_day((core.fn_today() - interval '1 year')::date)->>'value' <> 'core.fmt.day_month_year' THEN RAISE EXCEPTION 'FAIL ui_day [heute]'; END IF;
  IF core.fn_ui_day(NULL) IS NOT NULL OR core.fn_ui_month_day(NULL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL ui_day [NULL]'; END IF;
  RAISE NOTICE 'PASS fn_ui_day, fn_ui_month_day';
END $$;
ROLLBACK;
