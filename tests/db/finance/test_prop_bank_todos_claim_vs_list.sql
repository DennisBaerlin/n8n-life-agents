-- tests/db/finance/test_prop_bank_todos_claim_vs_list.sql
-- Eigenschafts-Test: Bank-Nachrichten abholen (fn_bank_todo_morning, am Ende des Eintragens fn_bank_todo_claim) und Altbestand nachholen (fn_bank_todo_backfill) gegen
-- die Bank-Liste (fn_bank_todo_groups).
--   C1 die erste Nachricht je Empfaenger enthaelt genau das, was seine Liste zeigt; gestempelt (first_sent_at) ist danach
--      genau das Gesendete; am selben Tag kommt nichts ein zweites Mal
--   C2 ueber 30 Tage ist jeder Punkt je Empfaenger dreimal der Anlass (Start und zwei Nachfragen), eine Kuendigung einmal
--   C3 nach dem Nachholen waechst die Liste um genau die Ketten aus erledigten Vormerkungen ohne Buchung und ohne Punkt;
--      die Uebergabe-Nachricht enthaelt sie; ein zweiter Lauf aendert nichts
-- Werte erfunden, db_test ohne seed_data -> Registry self-seeden.
BEGIN;

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'bt', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pbc_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7821,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__pbc_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7822,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES
  ('remind_bank_todo', 'finance', 'household', TRUE), ('remind_bank_todo_person', 'finance', 'person', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = excluded.default_enabled;
INSERT INTO core.config (package, category, key, value) VALUES
  ('finance', 'cron_enable', 'remind_bank_todo', 'true'), ('finance', 'cron_enable', 'remind_bank_todo_person', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';

CREATE FUNCTION pg_temp.mk(p_name text, p_acct int, p_tgt int) RETURNS int LANGUAGE sql AS $f$
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
  VALUES (p_name, p_acct, p_tgt, -58.40, 'month', 7, core.fn_today() + 3, core.fn_today() + 3) RETURNING id;
$f$;
CREATE FUNCTION pg_temp.book(p_rp int) RETURNS void LANGUAGE sql AS $f$
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
  SELECT account_id, -58.40, core.fn_today(), 'transfer', id, core.fn_today(), gen_random_uuid() FROM finance.recurring_payments WHERE id = p_rp;
$f$;
CREATE FUNCTION pg_temp.listed(p_chat text) RETURNS int[] LANGUAGE sql AS $f$
  SELECT COALESCE(array_agg((i->>'id')::int ORDER BY (i->>'id')::int), '{}')
    FROM jsonb_array_elements(finance.fn_bank_todo_groups(p_chat)) g, jsonb_array_elements(g->'items') i;
$f$;
CREATE FUNCTION pg_temp.sent(r jsonb, p_recipient text) RETURNS int[] LANGUAGE sql AS $f$
  SELECT COALESCE(array_agg((i->>'id')::int ORDER BY (i->>'id')::int), '{}')
    FROM jsonb_array_elements(r) m, jsonb_array_elements(m->'groups') g, jsonb_array_elements(g->'items') i
   WHERE m->>'recipient' = p_recipient;
$f$;
-- Punkte, die der Anlass waren (die Nachricht zeigt dazu alles, was bei derselben Bank noch offen ist)
CREATE FUNCTION pg_temp.reminded(r jsonb, p_recipient text) RETURNS int[] LANGUAGE sql AS $f$
  SELECT COALESCE(array_agg(split_part(l->>'key', ':', 1)::int), '{}') FROM jsonb_array_elements(r) m, jsonb_array_elements(m->'latches') l WHERE m->>'recipient' = p_recipient;
$f$;
\ir ../../util/util_bank_todo_morning.sql

DO $$
DECLARE
  v_o int; v_o2 int; v_p int; v_t int; v_rp int; v_n int; r jsonb; v_own int[]; v_par int[]; v_day int;
  v_seen_o int[] := '{}'; v_seen_p int[] := '{}'; v_id int; v_expect int;
BEGIN
  DELETE FROM finance.bank_todos; DELETE FROM core.notification_state WHERE source = 'finance:bank_todo';
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__pbc_o__','cash','EUR','active','Beispielbank','__pbc_o__') RETURNING id INTO v_o;
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__pbc_o2__','cash','EUR','active','Zweitbank','__pbc_o__') RETURNING id INTO v_o2;
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__pbc_p__','cash','EUR','active','Beispielbank','__pbc_p__') RETURNING id INTO v_p;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__pbc_t__','cash','EUR','active') RETURNING id INTO v_t;

  PERFORM finance.fn_bank_note_recorded(pg_temp.mk('einrichten', v_o, v_t), 'bank_setup');
  PERFORM finance.fn_bank_note_recorded(pg_temp.mk('einrichten 2', v_o2, v_t), 'bank_setup');
  PERFORM finance.fn_bank_note_recorded(pg_temp.mk('einrichten Partner', v_p, v_t), 'bank_setup');
  v_rp := pg_temp.mk('aendern', v_o, v_t); PERFORM pg_temp.book(v_rp); PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_change');
  v_rp := pg_temp.mk('kuendigen', v_o2, v_t); PERFORM pg_temp.book(v_rp); PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_stop');
  -- zwei unsichtbare: schon gebuchtes Einrichten und pausierte Aenderung
  v_rp := pg_temp.mk('erledigt', v_o, v_t); PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_setup'); PERFORM pg_temp.book(v_rp);
  v_rp := pg_temp.mk('pausiert', v_p, v_t); PERFORM pg_temp.book(v_rp); PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_change');
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_rp;
  UPDATE finance.bank_todos SET created_at = now() - interval '100 hours';

  v_own := pg_temp.listed('7821'); v_par := pg_temp.listed('7822');
  IF cardinality(v_own) <> 5 OR cardinality(v_par) <> 1 THEN RAISE EXCEPTION 'FAIL setup: % / %', v_own, v_par; END IF;

  FOR v_day IN 0..30 LOOP
    r := pg_temp.morning(core.fn_today() + v_day);
    v_seen_o := v_seen_o || pg_temp.reminded(r, 'owner');
    v_seen_p := v_seen_p || pg_temp.reminded(r, '__pbc_p__');
    IF v_day = 0 THEN
      -- C1
      IF pg_temp.sent(r, 'owner') IS DISTINCT FROM v_own OR pg_temp.sent(r, '__pbc_p__') IS DISTINCT FROM v_par THEN
        RAISE EXCEPTION 'FAIL C1: gesendet %/% statt Liste %/%', pg_temp.sent(r, 'owner'), pg_temp.sent(r, '__pbc_p__'), v_own, v_par; END IF;
      IF (SELECT COALESCE(array_agg(id ORDER BY id), '{}') FROM finance.bank_todos WHERE first_sent_at IS NOT NULL) IS DISTINCT FROM v_own THEN
        RAISE EXCEPTION 'FAIL C1: Sende-Stempel passt nicht zum Gesendeten'; END IF;
      r := pg_temp.morning();
      IF r <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL C1 zweiter Lauf: %', r; END IF;
      r := finance.fn_bank_todo_morning('{"person_id": "__pbc_o__", "chat_id": "7821", "role": "owner"}');
      IF r <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL C1 zweiter Lauf, nur der Owner: %', r; END IF;
    END IF;
  END LOOP;
  -- C2
  FOREACH v_id IN ARRAY v_own LOOP
    v_expect := CASE (SELECT event FROM finance.bank_todos WHERE id = v_id) WHEN 'stop' THEN 1 ELSE 3 END;
    v_n := cardinality(array_positions(v_seen_o, v_id));
    IF v_n <> v_expect THEN RAISE EXCEPTION 'FAIL C2 Owner Punkt %: % Nachrichten statt %', v_id, v_n, v_expect; END IF;
    v_n := cardinality(array_positions(v_seen_p, v_id));
    IF v_n <> (CASE WHEN v_id = ANY (v_par) THEN 3 ELSE 0 END) THEN
      RAISE EXCEPTION 'FAIL C2 Mitglied Punkt %: % Nachrichten', v_id, v_n; END IF;
  END LOOP;
  IF cardinality(v_seen_o) <> 13 THEN RAISE EXCEPTION 'FAIL C2: % Nachrichten-Eintraege (Unsichtbares gesendet?)', cardinality(v_seen_o); END IF;
  RAISE NOTICE 'PASS prop bank todos claim vs list [C1-C2, 31 Tage]';
END $$;

DO $$
DECLARE
  v_o int; v_t int; r_a int; r_b int; r_booked int; r_known int; r_chat int; v_stamp timestamptz := now() - interval '2 days';
  v_before int[]; v_after int[]; v_heads int[]; r jsonb; v_rows int;
BEGIN
  DELETE FROM finance.bank_todos; DELETE FROM core.notification_state WHERE source = 'finance:bank_todo';
  DELETE FROM finance.transactions WHERE recurring_payment_id IN (SELECT id FROM finance.recurring_payments);
  DELETE FROM finance.recurring_payments;
  SELECT id INTO v_o FROM finance.accounts WHERE name = '__pbc_o__';
  SELECT id INTO v_t FROM finance.accounts WHERE name = '__pbc_t__';
  r_a := pg_temp.mk('nachholen 1', v_o, v_t); r_b := pg_temp.mk('nachholen 2', v_o, v_t);
  r_booked := pg_temp.mk('lief schon', v_o, v_t); r_known := pg_temp.mk('hat Punkt', v_o, v_t);
  r_chat := pg_temp.mk('aus dem Chat', v_o, v_t);
  UPDATE finance.recurring_payments SET created_at = v_stamp WHERE id IN (r_a, r_b, r_booked, r_known);
  PERFORM pg_temp.book(r_booked);
  INSERT INTO finance.bank_todos (head_id, event, status, closed_at) VALUES (r_known, 'setup', 'done', now());
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, claimed_at, closed_at)
  VALUES ('finance', 'finance', '__pbc_o__', 's', 'recurring_transfer', 't', 'done', v_stamp, v_stamp);

  v_before := pg_temp.listed('7821');
  PERFORM finance.fn_bank_todo_backfill();
  v_after := pg_temp.listed('7821');
  SELECT array_agg(head_id ORDER BY head_id) INTO v_heads FROM finance.bank_todos WHERE id = ANY (v_after);
  IF cardinality(v_before) <> 0 OR v_heads IS DISTINCT FROM ARRAY[LEAST(r_a, r_b), GREATEST(r_a, r_b)] THEN
    RAISE EXCEPTION 'FAIL C3: Liste % -> Ketten % (erwartet % und %)', v_before, v_heads, r_a, r_b; END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_after) i WHERE NOT finance.fn_bank_todo_in_handoff(i)) THEN
    RAISE EXCEPTION 'FAIL C3: nachgeholter Punkt gilt nicht als aus der Uebergabe'; END IF;
  SELECT count(*) INTO v_rows FROM finance.bank_todos;
  PERFORM finance.fn_bank_todo_backfill();
  IF (SELECT count(*) FROM finance.bank_todos) <> v_rows OR pg_temp.listed('7821') IS DISTINCT FROM v_after THEN
    RAISE EXCEPTION 'FAIL C3: zweiter Lauf aendert die Liste'; END IF;
  r := jsonb_build_array(finance.fn_bank_todo_claim() || '{"recipient": "owner"}');
  IF pg_temp.sent(r, 'owner') IS DISTINCT FROM v_after THEN
    RAISE EXCEPTION 'FAIL C3: Uebergabe-Nachricht % statt %', pg_temp.sent(r, 'owner'), v_after; END IF;
  RAISE NOTICE 'PASS prop bank todos backfill vs list [C3]';
END $$;

ROLLBACK;
