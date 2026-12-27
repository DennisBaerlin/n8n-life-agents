-- ============================================================
-- util_reset_user_data.sql — Werkszustand-Reset (Owner-Ops, destruktiv)
--   Leert alles, was die Installation nicht selbst geschrieben hat, in allen Paketen; auch die Einstellungen gehen auf ihren Standard
--   zurück. Was bleibt und was danach zu tun ist (geänderte Zeitpläne): Kopf von core.fn_reset_user_data.
--   Vorher Pflicht: Backup ziehen — `lifeagents backup export` (Restore via `lifeagents backup restore`).
--   Usage:   db_apply.ps1 -File packages\core\db\util\util_reset_user_data.sql
-- ============================================================
SELECT core.fn_reset_user_data('RESET');
