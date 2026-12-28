-- tests/db/finance/test_morning_message_markers_upgrade.sql
-- Update einer Bestands-Installation auf die Morgen-Nachricht (V049): was die alten Zeitplaene schon gemeldet haben, gilt als gemeldet.
--   * jede Preis-Meldung hat ihren Merker mit dem alten Zaehler und Zeitpunkt; ein zweiter Lauf aendert nichts;
--   * die vorbeien Runden dieses Monats (Auszug 3. und 17., Rente 5.) sind gemerkt, die von heute und die kommenden nicht;
--   * ohne Konto (frische Installation) kein Merker fuer Unterlagen;
--   * die alten Auswahl-fns und die Uhrzeiten der alten Zeitplaene sind weg, andere Uhrzeiten bleiben.
BEGIN;
DELETE FROM core.notification_state WHERE source IN ('finance:price_up', 'finance:docs');
DELETE FROM finance.price_up_notices;

SELECT set_config('session_replication_role', 'replica', TRUE);   -- leerer Bestand ohne die Loesch-Reihenfolge aller Tabellen
DELETE FROM finance.accounts;
SELECT set_config('session_replication_role', 'origin', TRUE);
\ir ../../../packages/finance/db/migrations/V049__morning_message_markers.sql
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source IN ('finance:price_up', 'finance:docs')) THEN RAISE EXCEPTION 'FAIL [frische Installation]'; END IF;
  RAISE NOTICE 'PASS [frische Installation]';
END $$;

INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__mu_giro__', 'cash', 'EUR', 'active');
WITH r AS (
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
  SELECT '__mu_abo__', id, -12.40, 'month', current_date - 90, current_date - 90 FROM finance.accounts WHERE name = '__mu_giro__' RETURNING id)
INSERT INTO finance.price_up_notices (root_id, person_id, due_date, amount_cents, amount_old_cents, ask_count, asked_at)
SELECT id, '__mu_o__', current_date - 20, 1240, 990, 2, now() - interval '9 days' FROM r;

INSERT INTO core.config (package, category, key, value) VALUES
  ('finance', 'schedule', 'remind_bank_end', '0 12 * * *'), ('finance', 'schedule', 'remind_interest', '0 12 * * *'),
  ('core', 'schedule', 'onboarding_nudge', '0 12 * * *'), ('core', 'schedule', 'plan_review', '0 12 * * *')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
CREATE FUNCTION finance.fn_price_up_due(jsonb) RETURNS jsonb LANGUAGE sql AS 'SELECT $1';
\ir ../../../packages/finance/db/migrations/V049__morning_message_markers.sql
\ir ../../../packages/finance/db/migrations/V049__morning_message_markers.sql
\ir ../../../packages/core/db/migrations/V046__drop_nudge_schedules.sql

DO $$
DECLARE
  d int := extract(day FROM current_date); m text := to_char(current_date, 'YYYYMM'); v_got text[]; v_want text[];
BEGIN
  IF ARRAY(SELECT key::text FROM core.config WHERE category = 'schedule' AND key IN ('remind_bank_end', 'remind_interest', 'onboarding_nudge', 'plan_review') ORDER BY key)
     IS DISTINCT FROM ARRAY['plan_review', 'remind_interest'] THEN RAISE EXCEPTION 'FAIL [Uhrzeiten]'; END IF;
  IF NOT EXISTS (SELECT 1 FROM core.notification_state s JOIN finance.price_up_notices n ON s.key = n.id || ':2'
                  WHERE s.source = 'finance:price_up' AND s.state = 'fired' AND s.expires_at IS NULL AND s.last_fired_at = n.asked_at)
     OR (SELECT count(*) FROM core.notification_state WHERE source = 'finance:price_up') <> 1 THEN RAISE EXCEPTION 'FAIL [Preis]'; END IF;
  v_got := ARRAY(SELECT key FROM core.notification_state WHERE source = 'finance:docs' ORDER BY key);
  v_want := CASE WHEN d <= 3 THEN '{}' WHEN d <= 5 THEN ARRAY['statements:' || m || ':1']
                 WHEN d <= 17 THEN ARRAY['pensions:' || m, 'statements:' || m || ':1']
                 ELSE ARRAY['pensions:' || m, 'statements:' || m || ':1', 'statements:' || m || ':2'] END;
  IF v_got IS DISTINCT FROM v_want THEN RAISE EXCEPTION 'FAIL [Unterlagen]: % statt %', v_got, v_want; END IF;
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'finance:docs' AND last_fired_at > now()) THEN RAISE EXCEPTION 'FAIL [Zeitpunkt]'; END IF;
  IF to_regprocedure('finance.fn_price_up_due(jsonb)') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [alte fn]'; END IF;
  RAISE NOTICE 'PASS [Merker nach dem Update]';
END $$;
ROLLBACK;
