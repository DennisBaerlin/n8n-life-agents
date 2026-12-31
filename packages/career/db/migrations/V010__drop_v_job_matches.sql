-- ============================================================
-- V010 (career) — die View v_job_matches entfernen
--   Niemand liest sie: Der Berater bekommt seine Treffer ueber career.fn_read_job_matches. Die R__-Datei ist geloescht; ohne diesen
--   DROP bliebe die View in bestehenden Datenbanken stehen. Frische DB = no-op. Re-run-sicher.
-- ============================================================
DROP VIEW IF EXISTS career.v_job_matches;
