-- ============================================================
-- V043 (core) — Spalte core.heartbeat_observer.runtime entfernen
--   Es gibt nur noch den Docker-Verbund (klassischer Weg entfernt): die Spalte hatte danach genau einen Wert und trug keine
--   Information mehr. Ein-Zeilen-Tabelle, fluechtiger Betriebs-Zustand, nicht in der Sicherung -> kein Umsetzen noetig.
--   core.fn_heartbeat_record nimmt den Schluessel runtime weiter an und ignoriert ihn (ein master vor V043 schickt ihn beim
--   Tausch noch). Das Init traegt den Endzustand (frische DB = no-op). Re-run-sicher.
--   Test: tests/db/core/test_fn_heartbeat_record.sql
-- ============================================================
ALTER TABLE core.heartbeat_observer DROP COLUMN IF EXISTS runtime;
