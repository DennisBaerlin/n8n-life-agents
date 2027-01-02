-- tests/db/finance/test_fn_bank_todo_told.sql
-- Bank-Punkt nach einem Ja im Chat als gesagt: Merker beider Empfaenger, Neustart der Nachfragen, Knopf in der Form der Antwort-fn. Werte erfunden.
BEGIN;
-- Die Test-Datenbank enthaelt keine Katalogtexte: Kopien aus packages/finance/locales.
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.bank_todo.btn_done', 'de', 'Bei {bank} erledigt', 'finance'), ('finance.bank_todo.btn_done', 'en', 'Done at {bank}', 'finance'),
  ('finance.bank_todo.btn_done_generic', 'de', 'Bei der Bank erledigt', 'finance'), ('finance.bank_todo.btn_done_generic', 'en', 'Done at the bank', 'finance')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'bt', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__tt_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7911,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__tt_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7912,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES
  ('remind_bank_todo', 'finance', 'household', TRUE), ('remind_bank_todo_person', 'finance', 'person', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = excluded.default_enabled;
INSERT INTO core.config (package, category, key, value) VALUES
  ('finance', 'cron_enable', 'remind_bank_todo', 'true'), ('finance', 'cron_enable', 'remind_bank_todo_person', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';
\ir ../../util/util_bank_todo_morning.sql

CREATE FUNCTION pg_temp.mk(p_name text, p_acct int, p_tgt int, p_from date) RETURNS int LANGUAGE sql AS $$
    INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES (p_name, p_acct, p_tgt, -100, 'month', 5, p_from, p_from) RETURNING id;
$$;
CREATE FUNCTION pg_temp.marks(p_id int) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(split_part(key, ':', 2) || ':' || split_part(key, ':', 3) || CASE WHEN expires_at IS NULL THEN '' ELSE ' mit Frist' END, ',' ORDER BY key)
      FROM core.notification_state WHERE source = 'finance:bank_todo' AND key LIKE p_id || ':r%' AND state = 'fired';
$$;

DO $$
DECLARE v_p int; v_h int; v_t int; v_old int; v_head int; v_id int; v_rp int; v_sib int; r jsonb; m jsonb; k text; v_n int;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__tt_p__','cash','EUR','active','Lindenbank','__tt_p__') RETURNING id INTO v_p;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__tt_h__','cash','EUR','active') RETURNING id INTO v_h;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__tt_t__','cash','EUR','active') RETURNING id INTO v_t;

  -- Ohne offenen Punkt: NULL, kein Merker.
  v_old := pg_temp.mk('Ausgleich', v_p, v_t, core.fn_today() - 60);
  v_n := (SELECT count(*) FROM core.notification_state);
  IF finance.fn_bank_todo_told(v_old, 'de') IS NOT NULL OR finance.fn_bank_todo_told(-1, 'de') IS NOT NULL
     OR (SELECT count(*) FROM core.notification_state) <> v_n THEN RAISE EXCEPTION 'FAIL [ohne Punkt]'; END IF;

  -- Alter Punkt (vor 22 Tagen gesendet, alle Runden gemeldet), gerade geaendert; gefragt wird mit dem alten Glied.
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
  VALUES (v_p, -100, core.fn_today() - 30, 'transfer', v_old, core.fn_today() - 30, gen_random_uuid());
  v_head := (finance.fn_split_recurring_payment(v_old, core.fn_today() + 14, -150, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;
  PERFORM finance.fn_bank_note_recorded(v_head, 'bank_change');
  SELECT id INTO v_id FROM finance.bank_todos WHERE head_id = v_head AND status = 'open';
  UPDATE finance.bank_todos SET created_at = now() - interval '23 days', first_sent_at = now() - interval '22 days' WHERE id = v_id;
  FOREACH k IN ARRAY ARRAY['r0:owner', 'r1:owner', 'r2:owner', 'r0:__tt_p__', 'r1:__tt_p__', 'r2:__tt_p__'] LOOP
    PERFORM core.fn_should_notify('finance:bank_todo', v_id || ':' || k);
  END LOOP;
  UPDATE core.notification_state SET last_fired_at = now() - interval '22 days' WHERE source = 'finance:bank_todo';
  r := finance.fn_bank_todo_told(v_old, 'de', '__tt_p__');
  IF r IS DISTINCT FROM jsonb_build_object('id', v_id, 'event', 'change', 'bank', 'Lindenbank',
       'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object('text', 'Bei Lindenbank erledigt', 'data', 'btodo:' || v_id || ':' || v_id)))) THEN
    RAISE EXCEPTION 'FAIL [Rueckgabe]: %', r; END IF;
  IF (SELECT first_sent_at FROM finance.bank_todos WHERE id = v_id) IS DISTINCT FROM now() THEN RAISE EXCEPTION 'FAIL [first_sent_at neu]'; END IF;
  IF pg_temp.marks(v_id) IS DISTINCT FROM 'r0:__tt_p__,r0:owner' THEN RAISE EXCEPTION 'FAIL [Merker]: %', pg_temp.marks(v_id); END IF;
  -- Der Abstand zur letzten Nachricht zaehlt ab jetzt, nicht ab der alten Meldung.
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'finance:bank_todo' AND key LIKE v_id || ':r0:%' AND last_fired_at IS DISTINCT FROM now()) THEN
    RAISE EXCEPTION 'FAIL [Meldezeit neu]'; END IF;
  m := pg_temp.morning(core.fn_today() + 1);
  IF m <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [naechster Morgen, beide still]: %', m; END IF;
  m := pg_temp.morning(core.fn_today() + 7);
  IF NOT m @> jsonb_build_array(jsonb_build_object('recipient', 'owner', 'latches', jsonb_build_array(jsonb_build_object('key', v_id || ':r1:owner'))),
                                jsonb_build_object('recipient', '__tt_p__', 'latches', jsonb_build_array(jsonb_build_object('key', v_id || ':r1:__tt_p__')))) THEN
    RAISE EXCEPTION 'FAIL [Nachfrage beginnt neu]: %', m; END IF;

  -- Der Owner hat getippt, das Konto gehoert der Partnerin: Sie hoert davon am naechsten Morgen, er nicht noch einmal.
  PERFORM finance.fn_bank_todo_told(v_old, 'de', '__tt_o__');
  IF pg_temp.marks(v_id) IS DISTINCT FROM 'r0:owner' THEN RAISE EXCEPTION 'FAIL [Owner hat getippt]: %', pg_temp.marks(v_id); END IF;
  m := pg_temp.morning(core.fn_today() + 1);
  IF jsonb_array_length(m) <> 1 OR NOT m @> jsonb_build_array(jsonb_build_object('recipient', '__tt_p__', 'latches', jsonb_build_array(jsonb_build_object('key', v_id || ':r0:__tt_p__')))) THEN
    RAISE EXCEPTION 'FAIL [Partnerin erfaehrt es am naechsten Morgen]: %', m; END IF;

  -- Haushaltskonto ohne Bank: nur der Owner, allgemeiner Knopf; eine angefangene Meldung wird fest; der Nachbar-Punkt bleibt unberuehrt.
  v_rp := pg_temp.mk('Ausgleich neu', v_h, v_t, core.fn_today() + 14);
  PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_setup');
  v_sib := pg_temp.mk('Anderer', v_h, v_t, core.fn_today() + 14);
  PERFORM finance.fn_bank_note_recorded(v_sib, 'bank_setup');
  SELECT id INTO v_id FROM finance.bank_todos WHERE head_id = v_rp AND status = 'open';
  SELECT id INTO v_sib FROM finance.bank_todos WHERE head_id = v_sib AND status = 'open';
  PERFORM core.fn_morning_reserve('finance:bank_todo', v_id || ':r0:owner');
  r := finance.fn_bank_todo_told(v_rp, 'en');
  IF r->>'event' <> 'setup' OR NOT r ? 'bank' OR r->>'bank' IS NOT NULL OR r->'buttons'->0->0->>'text' <> 'Done at the bank' THEN RAISE EXCEPTION 'FAIL [ohne Bank, en]: %', r; END IF;
  IF pg_temp.marks(v_id) IS DISTINCT FROM 'r0:owner' THEN RAISE EXCEPTION 'FAIL [nur Owner, ohne Frist]: %', pg_temp.marks(v_id); END IF;
  IF finance.fn_bank_todo_told(v_rp) IS DISTINCT FROM finance.fn_bank_todo_told(v_rp, agent.fn_person_lang(NULL)->>'lang') THEN RAISE EXCEPTION 'FAIL [Sprache des Owners]'; END IF;
  IF pg_temp.marks(v_sib) IS NOT NULL OR (SELECT first_sent_at FROM finance.bank_todos WHERE id = v_sib) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [Nachbar-Punkt]'; END IF;

  -- Pausiert: Der Punkt ist unsichtbar, sein Knopf faende nichts -> wie kein Punkt.
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_rp;
  IF finance.fn_bank_todo_told(v_rp, 'de') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [unsichtbar]'; END IF;
  UPDATE finance.recurring_payments SET status = 'active' WHERE id = v_rp;

  -- Der Knopf erledigt den Punkt, danach gibt es keinen mehr.
  r := finance.fn_handle_bank_todo_cb(jsonb_build_object('data', r->'buttons'->0->0->>'data', 'chat_id', '7911', 'chat_type', 'private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR (SELECT status FROM finance.bank_todos WHERE id = v_id) <> 'done' THEN RAISE EXCEPTION 'FAIL [Knopf]: %', r; END IF;
  IF finance.fn_bank_todo_told(v_rp, 'de') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [schon erledigt]'; END IF;
  RAISE NOTICE 'PASS fn_bank_todo_told';
END $$;
ROLLBACK;
