-- ============================================================
-- V049 (finance) — die Erinnerungen ziehen in die Morgen-Nachricht um (core.fn_morning_claim)
--   Entfernt die Auswahl-fns der eigenen Zeitplaene und schreibt die Merker, die finance.fn_morning_due braucht, fuer alles, was schon
--   gemeldet wurde: vorhandene Preis-Meldungen und die Runden dieses Monats fuer Auszug und Rente (Takt der alten Zeitplaene: 3. und 17. bzw.
--   5.). Am Tag selbst bleibt der Merker aus: ob der alte Lauf schon war, ist unbekannt, und eine Bitte fehlt nie. Ohne Konto (frische
--   Installation) kein Merker fuer Unterlagen. Die Uhrzeiten der alten Zeitplaene gehen mit (sonst nennt /reminders sie weiter).
--   Re-run-sicher.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_bank_end_claim(date);
DROP FUNCTION IF EXISTS finance.fn_loan_end_claim(date);
DROP FUNCTION IF EXISTS finance.fn_bank_todo_claim(date, text);
DROP FUNCTION IF EXISTS finance.fn_price_up_due(jsonb);

INSERT INTO core.notification_state (source, key, state, last_fired_at)
SELECT 'finance:price_up', n.id || ':' || n.ask_count, 'fired', n.asked_at FROM finance.price_up_notices n
ON CONFLICT (source, key) DO NOTHING;

INSERT INTO core.notification_state (source, key, state, last_fired_at)
SELECT 'finance:docs', d.prefix || to_char(current_date, 'YYYYMM') || d.suffix, 'fired', date_trunc('month', now()) + (d.tag - 1) * interval '1 day' + interval '10 hours'
  FROM (VALUES ('statements:', ':1', 3), ('statements:', ':2', 17), ('pensions:', '', 5)) AS d(prefix, suffix, tag)
 WHERE date_part('day', current_date) > d.tag AND EXISTS (SELECT 1 FROM finance.accounts)
ON CONFLICT (source, key) DO NOTHING;

DELETE FROM core.config
 WHERE package = 'finance' AND category = 'schedule'
   AND key IN ('reconcile_accounts', 'remind_pension_statement', 'remind_bank_end', 'remind_bank_todo', 'remind_loan_end', 'remind_price_up');
