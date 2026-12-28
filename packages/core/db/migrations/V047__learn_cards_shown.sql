-- ============================================================
-- V047 (core) — Merk-Vorschlaege in der Morgen-Nachricht: offene Merk-Vorschlaege, die schon als Karte im Chat stehen, gelten als gezeigt
--   Merk-Vorschlaege kommen jetzt in der Morgen-Nachricht (core.fn_learn_due); ohne Merker zeigte sie die schon verschickten noch einmal.
--   Der Lauf heisst im Zeitplan jetzt learn_scan: Er sendet nichts mehr, und /reminders nennte sonst seine Uhrzeit statt der der Nachricht.
--   Re-run-sicher.
-- ============================================================
INSERT INTO core.notification_state (source, key, state, last_fired_at)
SELECT 'learn', c.id::text, 'fired', c.proposed_at FROM agent.guide_learn_candidates c WHERE c.status = 'pending'
ON CONFLICT (source, key) DO NOTHING;
DELETE FROM core.config WHERE package = 'core' AND category = 'schedule' AND key = 'learn_context';
