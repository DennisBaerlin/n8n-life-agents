-- tests/db/finance/test_fn_handle_docs_text_cb.sql
-- Knopf „Als Text zeigen“ unter den Bildern Monats-Check und Renten-Check (docs:text:statements|pensions): der Text kommt
-- frisch aus finance.fn_docs_due_message als result.reply mit dem Abschalt-Knopf der Erinnerung; nichts mehr faellig ->
-- Einblendung und die Knoepfe verschwinden (edit); Gruppenchat, Paket aus, kaputte Daten -> nur ein Toast, nie RAISE.
-- Werte erfunden.
BEGIN;
UPDATE finance.accounts SET status = 'closed' WHERE status = 'active';
UPDATE finance.pension SET status = 'paused' WHERE status = 'active';
-- Paket aktiv (die Test-DB fuehrt die Registry nicht immer); Fall [5] schaltet es aus
INSERT INTO core.package_registry (package, status) VALUES ('finance', 'active')
ON CONFLICT (package) DO UPDATE SET status = 'active';
CREATE FUNCTION pg_temp.cb(d text, chat text, ct text DEFAULT 'private') RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_handle_docs_text_cb(jsonb_build_object('data', d, 'chat_id', chat, 'chat_type', ct));
$$;
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__dt_o__', 'Olli Muster', 'owner')
ON CONFLICT (person_id) DO UPDATE SET full_name = excluded.full_name, role = excluded.role;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'dt', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__dt_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7921,'language','de','as_of','2026-01-01')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
-- Texte (die Test-DB seedet den Katalog nicht): Marker je Sprache, Zeilen mit Platzhaltern
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT v.k, 'de', v.t, split_part(v.k, '.', 1) FROM (VALUES
    ('finance.dialog.docs_text_toast', 'T:toast'), ('finance.dialog.docs_text_inactive', 'T:inactive'),
    ('finance.dialog.monthly_check_text_gone', 'T:gone_m'), ('finance.dialog.pension_statement_text_gone', 'T:gone_p'),
    ('finance.dialog.loan_end_text_private', 'T:private'), ('core.orch.toast_action_unavailable', 'T:unavailable'),
    ('core.reminders.btn_off', 'T:off'), ('finance.dialog.monthly_check_intro', 'Kopf {date}'),
    ('finance.dialog.monthly_check_line', '* {name} ({date})'), ('finance.dialog.monthly_check_howto', 'Anleitung'),
    ('finance.dialog.monthly_check_never', 'nie')) v(k, t)
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

DO $$
DECLARE
  v_id int; r jsonb; d text;
BEGIN
  -- [1] nichts faellig: Einblendung, Knoepfe weg (edit), kein Text
  r := pg_temp.cb('docs:text:statements', '7921');
  IF (r->>'ok')::boolean OR r->>'reason' <> 'nothing_due' OR NOT r ? 'edit' OR r ? 'reply' OR r->>'toast' <> 'T:gone_m' THEN
    RAISE EXCEPTION 'FAIL [1 nichts faellig]: %', r; END IF;
  r := pg_temp.cb('docs:text:pensions', '7921');
  IF r->>'toast' <> 'T:gone_p' OR NOT r ? 'edit' THEN RAISE EXCEPTION 'FAIL [1 Renten nichts faellig]: %', r; END IF;

  -- [2] ein faelliges Konto: Text = Bloecke aus fn_docs_due_message, Abschalt-Knopf der Erinnerung
  v_id := (finance.fn_create_account(jsonb_build_object('name', '__dt Giro', 'account_type', 'cash', 'currency', 'EUR', 'bank', 'Lindenbank'))->>'account_id')::int;
  UPDATE finance.accounts SET opening_balance_date = NULL, last_reconciled_at = NULL, created_at = now() - interval '400 days' WHERE id = v_id;
  r := pg_temp.cb('docs:text:statements', '7921');
  IF NOT (r->>'ok')::boolean OR r->>'toast' <> 'T:toast' THEN RAISE EXCEPTION 'FAIL [2 ok]: %', r; END IF;
  IF r->'reply'->>'text' NOT LIKE 'Kopf %' || E'\n\n' || '* 🏦 __dt Giro (nie)' || E'\n\n' || 'Anleitung' THEN
    RAISE EXCEPTION 'FAIL [2 Text]: %', r->'reply'->>'text'; END IF;
  IF r->'reply'->'buttons' IS DISTINCT FROM '[[{"text":"T:off","data":"cron_off:reconcile_accounts"}]]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [2 Abschalt-Knopf]: %', r->'reply'->'buttons'; END IF;

  -- [3] Gruppenchat: kein Text, Toast
  r := pg_temp.cb('docs:text:statements', '7921', 'group');
  IF (r->>'ok')::boolean OR r ? 'reply' OR r ? 'edit' OR r->>'toast' <> 'T:private' THEN RAISE EXCEPTION 'FAIL [3 Gruppe]: %', r; END IF;

  -- [4] kaputte Daten: Toast, Knoepfe bleiben (kein edit), nie RAISE
  FOREACH d IN ARRAY ARRAY['docs:text:', 'docs:text:x', 'docs:edit:statements', 'docs:text:statements:1', 'docs'] LOOP
    r := pg_temp.cb(d, '7921');
    IF (r->>'ok')::boolean OR r ? 'reply' OR r ? 'edit' OR r->>'toast' <> 'T:unavailable' THEN RAISE EXCEPTION 'FAIL [4 kaputt %]: %', d, r; END IF;
  END LOOP;

  -- [5] Paket aus: Einblendung, Knoepfe bleiben
  UPDATE core.package_registry SET status = 'inactive' WHERE package = 'finance';
  r := pg_temp.cb('docs:text:statements', '7921');
  IF (r->>'ok')::boolean OR r ? 'reply' OR r ? 'edit' OR r->>'toast' <> 'T:inactive' THEN RAISE EXCEPTION 'FAIL [5 Paket aus]: %', r; END IF;
  RAISE NOTICE 'OK test_fn_handle_docs_text_cb';
END $$;
ROLLBACK;
