-- tests/db/core/test_fn_in_reminder_window.sql
-- core.fn_in_reminder_window: Fenster [reminders_from, reminders_until) in der Haushalts-Zeitzone der Sitzung,
-- Manifest-Standard 10/20, fehlende Zeile -> config_missing, from >= until -> config_invalid. BEGIN..ROLLBACK.
BEGIN;
SET LOCAL TimeZone = 'Europe/Berlin';

DO $$
BEGIN
  UPDATE core.config SET value = default_value WHERE category = 'general' AND key IN ('reminders_from', 'reminders_until');
  IF core.fn_in_reminder_window('2026-10-23 09:59:00+02') THEN RAISE EXCEPTION 'FAIL [09:59 ausserhalb]'; END IF;
  IF NOT core.fn_in_reminder_window('2026-10-23 10:00:00+02') THEN RAISE EXCEPTION 'FAIL [10:00 innerhalb]'; END IF;
  IF NOT core.fn_in_reminder_window('2026-10-23 19:59:00+02') THEN RAISE EXCEPTION 'FAIL [19:59 innerhalb]'; END IF;
  IF core.fn_in_reminder_window('2026-10-23 20:00:00+02') THEN RAISE EXCEPTION 'FAIL [20:00 ausserhalb]'; END IF;
  -- Zeitzone: 08:30 UTC = 10:30 Berlin (Sommerzeit) -> innerhalb
  IF NOT core.fn_in_reminder_window('2026-07-01 08:30:00+00') THEN RAISE EXCEPTION 'FAIL [Haushalts-Zeitzone]'; END IF;

  UPDATE core.config SET value = '8' WHERE category = 'general' AND key = 'reminders_from';
  UPDATE core.config SET value = '22' WHERE category = 'general' AND key = 'reminders_until';
  IF NOT core.fn_in_reminder_window('2026-10-23 08:00:00+02') THEN RAISE EXCEPTION 'FAIL [Owner-Wert 8 gilt]'; END IF;
  IF NOT core.fn_in_reminder_window('2026-10-23 21:30:00+02') THEN RAISE EXCEPTION 'FAIL [Owner-Wert 22 gilt]'; END IF;

  UPDATE core.config SET value = '23' WHERE category = 'general' AND key = 'reminders_from';  -- from >= until
  BEGIN
    PERFORM core.fn_in_reminder_window('2026-10-23 09:00:00+02');
    RAISE EXCEPTION 'FAIL [kaputtes Fenster -> kein Fehler]';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  DELETE FROM core.config WHERE category = 'general' AND key = 'reminders_until';
  BEGIN
    PERFORM core.fn_in_reminder_window('2026-10-23 09:00:00+02');
    RAISE EXCEPTION 'FAIL [fehlende Zeile -> kein Fehler]';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
  RAISE NOTICE 'PASS test_fn_in_reminder_window';
END $$;

ROLLBACK;
