-- ============================================================
-- fn_in_reminder_window (READ)
--   Liegt der Zeitpunkt im Erinnerungs-Fenster? Nicht zeitkritische Erinnerungen kommen nur zwischen
--   general.reminders_from und general.reminders_until (volle Stunden, Haushalts-Zeitzone der DB-Sitzung wie
--   core.fn_today; Fenster [from, until)); Standard im core-Manifest.
--   Eingabe: p_at timestamptz (optional, Default now()).
--   Rueckgabe: boolean. Fehlende Zeile -> config_missing (P0002), from >= until -> config_invalid (22023): laut statt
--   still ein anderes Fenster.
--   Die Reminder-Crons sind ohnehin im Fenster terminiert (cron_toggle_lint prueft die Defaults); diese fn ist die
--   eine Adresse fuer Laufzeit-Entscheidungen, die stuendlich laufen (Waechter-Vorwarnungen/-Problemberichte in
--   agent.fn_monitor_evaluate / fn_monitor_due).
--   STABLE, INVOKER (liest ueber das DEFINER-Fenster core.fn_config_require), search_path gepinnt.
--   Tests: tests/db/core/test_fn_in_reminder_window.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_in_reminder_window(p_at timestamptz DEFAULT pg_catalog.now())
RETURNS boolean
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_from  int;
    v_until int;
    v_hour  int := extract(hour FROM (p_at AT TIME ZONE current_setting('TimeZone')))::int;
BEGIN
    v_from  := core.fn_config_require('core', 'general', 'reminders_from')::int;
    v_until := core.fn_config_require('core', 'general', 'reminders_until')::int;
    -- Die Grenzen je Wert prueft der Trigger auf core.config; die Kreuzregel kann er nicht (zwei Zeilen).
    IF v_from >= v_until THEN
        RAISE EXCEPTION 'config_invalid: core/general/reminders_from (%) must be smaller than reminders_until (%)', v_from, v_until
            USING ERRCODE = '22023', HINT = 'lifeagents config set general reminders_from <hour>';
    END IF;
    RETURN v_hour >= v_from AND v_hour < v_until;
END;
$$;
