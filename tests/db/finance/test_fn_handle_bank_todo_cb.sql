-- tests/db/finance/test_fn_handle_bank_todo_cb.sql
-- Knopf "bei dieser Bank erledigt": Rechte, Doppeltipp, von der ersten bis max-id, erster Punkt geloescht; Ausgangs-Zeile (edit).
-- Dazu „Noch nicht“ (later) und „Als Text zeigen“ (text).
BEGIN;
-- Katalog-Fixture: Text = Sprach-Marker + Key (+ {bank}), damit die Ausgangs-Zeile pruefbar ist.
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT k, l, upper(l) || ':' || k || CASE WHEN k LIKE '%_generic' THEN '' ELSE ':{bank}' END, 'finance'
  FROM unnest(ARRAY['finance.bank_todo.done_line', 'finance.bank_todo.done_line_generic']) k
 CROSS JOIN (VALUES ('de'), ('en'), ('ko')) ls(l)
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.bank_todo.later_line', 'de', 'Gut, ich frage am {date} noch einmal.', 'finance'), ('finance.bank_todo.later_last', 'de', 'Gut, ich frage nicht noch einmal. Du findest es weiter unter „Was ist offen?“.', 'finance'),
  ('finance.bank_todo.ask_setup', 'de', 'Schon bei {bank}{holder} eingerichtet?', 'finance'), ('core.prompt.show_text_done', 'de', 'Als Text gezeigt', 'core'),
  ('core.fmt.day_month', 'de', '{day}.{month}', 'core'), ('core.fmt.day_month_year', 'de', '{day}.{month}', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.ui_texts (key, lang, text, package) SELECT 'core.fmt.month_' || m, 'de', m::text, 'core' FROM generate_series(1, 12) m
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_bank_todo', 'finance', 'household', TRUE), ('remind_bank_todo_person', 'finance', 'person', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = excluded.default_enabled;
INSERT INTO core.config (package, category, key, value) VALUES
  ('finance', 'cron_enable', 'remind_bank_todo', 'true'), ('finance', 'cron_enable', 'remind_bank_todo_person', 'true'),
  ('finance', 'finance', 'bank_todo_nudge_days', '7,21'), ('finance', 'finance', 'bank_todo_lead_days', '2')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
CREATE FUNCTION pg_temp.mk(p_name text, p_acct int, p_tgt int) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v int; BEGIN
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES (p_name, p_acct, p_tgt, -100, 'month', 5, core.fn_today() + 10, core.fn_today() + 10) RETURNING id INTO v;
  PERFORM finance.fn_bank_note_recorded(v, 'bank_setup');
  RETURN (SELECT id FROM finance.bank_todos WHERE head_id = v AND status = 'open');
END $$;
CREATE FUNCTION pg_temp.cb(a int, b int, chat text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_handle_bank_todo_cb(jsonb_build_object('data', 'btodo:' || a || ':' || b, 'chat_id', chat, 'chat_type', 'private'));
$$;
CREATE FUNCTION pg_temp.cb(a int, b int, chat text, p_end text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_handle_bank_todo_cb(jsonb_build_object('data', 'btodo:' || a || ':' || b || ':' || p_end, 'chat_id', chat, 'chat_type', 'private'));
$$;
CREATE FUNCTION pg_temp.day(d date) RETURNS text LANGUAGE sql AS $$ SELECT extract(day FROM d)::int || '.' || extract(month FROM d)::int; $$;

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'bt', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__cb_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7601,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__cb_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7602,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__cb_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2012-01-01','telegram_user_id',7603,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;

DO $$
DECLARE v_o int; v_p int; v_o2 int; v_t int; v_nb int; a int; b int; c int; d int; e int; n int; r jsonb;
  v_ol text := upper(agent.fn_person_lang('__cb_o__')->>'lang');
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__cb_o__','cash','EUR','active','Musterbank','__cb_o__') RETURNING id INTO v_o;
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__cb_p__','cash','EUR','active','Musterbank','__cb_p__') RETURNING id INTO v_p;
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__cb_o2__','cash','EUR','active','Andere','__cb_o__') RETURNING id INTO v_o2;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__cb_t__','cash','EUR','active') RETURNING id INTO v_t;
  INSERT INTO finance.accounts (name, account_type, currency, status, owner_person_id) VALUES ('__cb_nb__','cash','EUR','active','__cb_o__') RETURNING id INTO v_nb;
  a := pg_temp.mk('a', v_o, v_t); b := pg_temp.mk('b', v_o, v_t); c := pg_temp.mk('c', v_o, v_t);
  d := pg_temp.mk('d', v_o2, v_t); e := pg_temp.mk('e', v_p, v_t);

  r := pg_temp.cb(a, a, '7603');
  IF (r->>'ok')::boolean OR r->>'reason' <> 'not_allowed' THEN RAISE EXCEPTION 'FAIL [Kind]: %', r; END IF;
  IF r ? 'edit' THEN RAISE EXCEPTION 'FAIL [Kind: Nachricht bleibt unveraendert]: %', r; END IF;
  r := pg_temp.cb(a, b, '7602');
  IF (r->>'ok')::boolean OR r->>'reason' <> 'not_allowed' THEN RAISE EXCEPTION 'FAIL [Partner fremd]: %', r; END IF;
  r := pg_temp.cb(e, e, '7602');
  IF NOT (r->>'ok')::boolean OR (r->>'closed')::int <> 1 THEN RAISE EXCEPTION 'FAIL [Partner eigen]: %', r; END IF;

  -- von der ersten id an: aeltere Punkte derselben Bank haben ihren eigenen Knopf
  r := pg_temp.cb(c, c, '7601');
  IF (r->>'closed')::int IS DISTINCT FROM 1 OR EXISTS (SELECT 1 FROM finance.bank_todos WHERE id IN (a, b) AND status <> 'open') THEN RAISE EXCEPTION 'FAIL [aeltere Punkte bleiben offen]: %', r; END IF;
  UPDATE finance.bank_todos SET status = 'open', closed_at = NULL WHERE id = c;

  -- bis max-id, nur gleiche Bank und Inhaber
  r := pg_temp.cb(a, b, '7601');
  IF NOT (r->>'ok')::boolean OR (r->>'closed')::int <> 2 THEN RAISE EXCEPTION 'FAIL [bis max-id]: %', r; END IF;
  -- Ausgangs-Zeile: alter Text bleibt, darunter die Zeile mit der Bank in der Sprache des Tippenden
  IF NOT COALESCE((r->'edit'->>'keep_text')::boolean, false) OR r->'edit'->>'append' IS DISTINCT FROM v_ol || ':finance.bank_todo.done_line:Musterbank' THEN
    RAISE EXCEPTION 'FAIL [Ausgangs-Zeile]: %', r; END IF;
  IF (SELECT status FROM finance.bank_todos WHERE id = c) <> 'open' OR (SELECT status FROM finance.bank_todos WHERE id = d) <> 'open' THEN RAISE EXCEPTION 'FAIL [c und d bleiben offen]'; END IF;

  -- Doppeltipp
  r := pg_temp.cb(a, b, '7601');
  IF (r->>'ok')::boolean OR r->>'reason' <> 'nothing_open' THEN RAISE EXCEPTION 'FAIL [Doppeltipp]: %', r; END IF;
  -- schon erledigt (Doppeltipp, alte Nachricht): Knopf weg, dieselbe Ausgangs-Zeile
  IF NOT COALESCE((r->'edit'->>'keep_text')::boolean, false) OR r->'edit'->>'append' IS DISTINCT FROM v_ol || ':finance.bank_todo.done_line:Musterbank' THEN
    RAISE EXCEPTION 'FAIL [Doppeltipp: Ausgangs-Zeile]: %', r; END IF;

  -- System hat den Punkt ersetzt (fn_bank_note_recorded: alter Punkt done, neuer offen fuer denselben Kopf):
  -- der Nutzer hat nichts erledigt -> Knopf weg, keine Erledigt-Zeile; der neue Punkt bleibt offen.
  DECLARE v_old int; v_new int; BEGIN
    INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__cb_x__','cash','EUR','active','Drittbank','__cb_o__') RETURNING id INTO v_new;
    v_old := pg_temp.mk('x', v_new, v_t);
    UPDATE finance.bank_todos SET status = 'done', closed_at = now() WHERE id = v_old;
    INSERT INTO finance.bank_todos (head_id, event) SELECT head_id, 'stop' FROM finance.bank_todos WHERE id = v_old RETURNING id INTO v_new;
    r := pg_temp.cb(v_old, v_old, '7601');
    IF (r->>'ok')::boolean OR r->>'reason' <> 'nothing_open' THEN RAISE EXCEPTION 'FAIL [ersetzt]: %', r; END IF;
    IF NOT COALESCE((r->'edit'->>'keep_text')::boolean, false) OR r->'edit' ? 'append' THEN RAISE EXCEPTION 'FAIL [ersetzt: nur Knopf weg]: %', r; END IF;
    IF (SELECT status FROM finance.bank_todos WHERE id = v_new) <> 'open' THEN RAISE EXCEPTION 'FAIL [ersetzt: neuer Punkt bleibt offen]'; END IF;
    -- Nutzer hat erledigt, spaeter kommt fuer denselben Dauerauftrag ein neuer Punkt: alte Nachricht zeigt weiter die Zeile.
    INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__cb_y__','cash','EUR','active','Viertbank','__cb_o__') RETURNING id INTO v_new;
    v_old := pg_temp.mk('y', v_new, v_t);
    r := pg_temp.cb(v_old, v_old, '7601');
    INSERT INTO finance.bank_todos (head_id, event, created_at) SELECT head_id, 'change', now() + interval '1 day' FROM finance.bank_todos WHERE id = v_old;
    r := pg_temp.cb(v_old, v_old, '7601');
    IF r->'edit'->>'append' IS DISTINCT FROM v_ol || ':finance.bank_todo.done_line:Viertbank' THEN RAISE EXCEPTION 'FAIL [spaeterer Punkt: Zeile bleibt]: %', r; END IF;
  END;

  -- erster Punkt geloescht
  DELETE FROM finance.bank_todos WHERE id = c;
  r := pg_temp.cb(c, c, '7601');
  IF (r->>'ok')::boolean OR r->>'reason' <> 'nothing_open' THEN RAISE EXCEPTION 'FAIL [geloescht]: %', r; END IF;
  -- Punkt weg: Knopf weg (wirkt nie mehr), aber keine Erledigt-Zeile
  IF NOT COALESCE((r->'edit'->>'keep_text')::boolean, false) OR r->'edit' ? 'append' THEN RAISE EXCEPTION 'FAIL [geloescht: nur Knopf weg]: %', r; END IF;

  -- Konto ohne Bank: allgemeine Zeile
  n := pg_temp.mk('n', v_nb, v_t);
  r := pg_temp.cb(n, n, '7601');
  IF NOT (r->>'ok')::boolean OR r->'edit'->>'append' IS DISTINCT FROM v_ol || ':finance.bank_todo.done_line_generic' THEN
    RAISE EXCEPTION 'FAIL [ohne Bank]: %', r; END IF;

  -- erster Punkt schon gebucht (unsichtbar), zweiter derselben Bank wird trotzdem erledigt
  DECLARE v_f int; v_s int; BEGIN
    v_f := pg_temp.mk('f', v_o, v_t); v_s := pg_temp.mk('s', v_o, v_t);
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
      SELECT r.account_id, -100, core.fn_today(), 'transfer', r.id, core.fn_today(), gen_random_uuid()
        FROM finance.recurring_payments r JOIN finance.bank_todos t ON t.head_id = r.id WHERE t.id = v_f;
    r := pg_temp.cb(v_f, v_s, '7601');
    IF NOT (r->>'ok')::boolean OR (r->>'closed')::int <> 1 OR (SELECT status FROM finance.bank_todos WHERE id = v_s) <> 'done' THEN
      RAISE EXCEPTION 'FAIL [erster schon gebucht]: %', r; END IF;
  END;

  -- „Noch nicht“ und „Als Text zeigen“ (gilt ab Tag 10, gerade gemeldet: gefragt wird an Tag 7 und Tag 21)
  DECLARE v_x int; v_acc int; t date := core.fn_today(); BEGIN
    INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__cb_l__','cash','EUR','active','Lindenbank','__cb_p__') RETURNING id INTO v_acc;
    v_x := pg_temp.mk('l', v_acc, v_t);
    PERFORM finance.fn_bank_todo_told((SELECT head_id FROM finance.bank_todos WHERE id = v_x), 'de', '__cb_p__');
    r := pg_temp.cb(v_x, v_x, '7601', 'later');
    IF (r->>'ok')::boolean IS NOT TRUE OR r->'edit' IS DISTINCT FROM jsonb_build_object('keep_text', true, 'append', 'Gut, ich frage am ' || pg_temp.day(t + 7) || ' noch einmal.') THEN RAISE EXCEPTION 'FAIL [Noch nicht]: %', r; END IF;
    IF (SELECT status FROM finance.bank_todos WHERE id = v_x) <> 'open' THEN RAISE EXCEPTION 'FAIL [Noch nicht speichert nichts]'; END IF;
    PERFORM core.fn_should_notify('finance:bank_todo', v_x || ':r1:owner');
    r := pg_temp.cb(v_x, v_x, '7601', 'later');
    IF r->'edit'->>'append' IS DISTINCT FROM 'Gut, ich frage am ' || pg_temp.day(t + 21) || ' noch einmal.' THEN RAISE EXCEPTION 'FAIL [Noch nicht, zweite Runde]: %', r; END IF;
    -- jeder Empfaenger hat seine eigenen Runden
    r := pg_temp.cb(v_x, v_x, '7602', 'later');
    IF r->'edit'->>'append' IS DISTINCT FROM 'Gut, ich frage am ' || pg_temp.day(t + 7) || ' noch einmal.' THEN RAISE EXCEPTION 'FAIL [Noch nicht, Mitglied]: %', r; END IF;
    PERFORM core.fn_should_notify('finance:bank_todo', v_x || ':r2:owner');
    r := pg_temp.cb(v_x, v_x, '7601', 'later');
    IF r->'edit'->>'append' IS DISTINCT FROM 'Gut, ich frage nicht noch einmal. Du findest es weiter unter „Was ist offen?“.' THEN RAISE EXCEPTION 'FAIL [Noch nicht, letzte]: %', r; END IF;
    -- Erinnerung aus: beide Saetze waeren falsch -> nur die Auswahl-Zeile des Diensts
    UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'remind_bank_todo';
    r := pg_temp.cb(v_x, v_x, '7601', 'later');
    IF (r->>'ok')::boolean IS NOT TRUE OR r->'edit' ? 'append' THEN RAISE EXCEPTION 'FAIL [Noch nicht, abgeschaltet]: %', r; END IF;
    UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'remind_bank_todo';

    r := pg_temp.cb(v_x, v_x, '7601', 'text');
    IF (r->>'ok')::boolean IS NOT TRUE OR r->'edit' IS DISTINCT FROM '{"keep_text": true, "mode": "replace", "append": "Als Text gezeigt"}'::jsonb OR r->'reply' ? 'picture'
       OR r->'reply'->>'text' NOT LIKE '%Schon bei Lindenbank (Petra) eingerichtet?' OR r->'reply'->'buttons'->0->1->>'data' IS DISTINCT FROM format('btodo:%1$s:%1$s:later', v_x) THEN RAISE EXCEPTION 'FAIL [Als Text]: %', r; END IF;
    -- fremd, unbekannte Endung, schon erledigt
    IF pg_temp.cb(v_x, v_x, '7603', 'text')->>'reason' IS DISTINCT FROM 'not_allowed' OR pg_temp.cb(n, n, '7602', 'later')->>'reason' IS DISTINCT FROM 'not_allowed'
       OR pg_temp.cb(v_x, v_x, '7601', 'x')->>'reason' IS DISTINCT FROM 'unknown' OR pg_temp.cb(v_x, v_x, '7601', 'later:text')->>'reason' IS DISTINCT FROM 'unknown' THEN RAISE EXCEPTION 'FAIL [Endung oder Recht]'; END IF;
    PERFORM pg_temp.cb(v_x, v_x, '7602');
    FOREACH r IN ARRAY ARRAY[pg_temp.cb(v_x, v_x, '7601', 'later'), pg_temp.cb(v_x, v_x, '7601', 'text')] LOOP
      IF r->>'reason' IS DISTINCT FROM 'nothing_open' OR r ? 'reply' OR r->'edit'->>'append' IS DISTINCT FROM v_ol || ':finance.bank_todo.done_line:Lindenbank' THEN RAISE EXCEPTION 'FAIL [schon erledigt]: %', r; END IF;
    END LOOP;
  END;

  -- kaputte Daten
  r := finance.fn_handle_bank_todo_cb('{"data":"btodo:x","chat_id":"7601"}'::jsonb);
  IF (r->>'ok')::boolean OR r ? 'edit' THEN RAISE EXCEPTION 'FAIL [kaputt]: %', r; END IF;
  RAISE NOTICE 'PASS Bank-Knopf';
END $$;
ROLLBACK;
