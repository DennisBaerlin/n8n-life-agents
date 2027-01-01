-- tests/db/finance/test_fn_morning_due.sql
-- finance.fn_morning_due: was aus den Finanzen heute in die Morgen-Nachricht gehoert, je Quelle mit ihrem Takt und ihren Merkern. Festgeschrieben
-- oder zurueckgegeben wird wie im Betrieb (core.fn_morning_done). Alle Schluessel muss core.fn_open_items mit Text liefern koennen; Neuigkeiten
-- (bank_end, loan_end) stehen dort nur auf Nachfrage. Werte erfunden, BEGIN..ROLLBACK.
BEGIN;
UPDATE finance.accounts SET status = 'closed' WHERE status = 'active';
UPDATE finance.pension SET status = 'paused' WHERE status = 'active';
UPDATE finance.loans SET status = 'paid_off' WHERE status = 'active';
UPDATE finance.recurring_payments SET status = 'paused' WHERE status = 'active';
DELETE FROM finance.bank_todos; DELETE FROM finance.price_up_notices; DELETE FROM finance.debit_day_notices; DELETE FROM finance.balance_order_notices; DELETE FROM agent.chat_prompts; DELETE FROM agent.handoff_tasks;
DELETE FROM agent.advisor_plans; DELETE FROM core.notification_state; DELETE FROM core.proactive_budget; DELETE FROM agent.reminder_pause;
DELETE FROM agent.thinking_lease; DELETE FROM agent.hitl_pending;
UPDATE core.package_registry SET status = 'inactive' WHERE package NOT IN ('core', 'finance');
INSERT INTO core.package_registry (package, status) VALUES ('core', 'active'), ('finance', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__md_o__', 'Olli Muster', 'owner'), ('__md_p__', 'Petra Muster', 'partner'), ('__md_k__', 'Kim Muster', 'child')
ON CONFLICT (person_id) DO NOTHING;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'md', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__md_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7961,'language','de','as_of','2026-01-01'),
    jsonb_build_object('person_id','__md_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7962,'language','de','as_of','2026-01-01'),
    jsonb_build_object('person_id','__md_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2014-01-01','telegram_user_id',7963,'language','de','as_of','2026-01-01')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled)
SELECT k, 'finance', CASE WHEN k LIKE '%\_person' THEN 'person' ELSE 'household' END, TRUE
FROM unnest(ARRAY['remind_price_up','remind_debit_day','remind_balance_order','reconcile_accounts','remind_bank_todo','remind_bank_todo_person','remind_bank_end','remind_bank_end_person','remind_loan_end','remind_pension_statement']) k
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = TRUE;
INSERT INTO core.config (package, category, key, value)
SELECT 'finance', 'cron_enable', k, 'true'
FROM unnest(ARRAY['remind_price_up','remind_debit_day','remind_balance_order','reconcile_accounts','remind_bank_todo','remind_bank_todo_person','remind_bank_end','remind_bank_end_person','remind_loan_end','remind_pension_statement']) k
ON CONFLICT (category, key) DO UPDATE SET value = 'true';
INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24'), ('core', 'general', 'morning_quiet_minutes', '30'), ('core', 'runtime', 'update_keep_days', '2'),
  ('core', 'general', 'morning_retry_minutes', '30'), ('finance', 'finance', 'statement_ask_days', '3,17'), ('finance', 'finance', 'pension_ask_day', '5'),
  ('finance', 'finance', 'docs_ask_gap_days', '7'), ('finance', 'finance', 'bank_todo_nudge_days', '7,21'), ('finance', 'finance', 'loan_end_notice_months', '2')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES
  ('price_up', 'finance.fn_prompt_answer_price_up', 'finance', 'supersede'), ('debit_day', 'finance.fn_prompt_answer_debit_day', 'finance', 'supersede'), ('card_bill', 'finance.fn_prompt_answer_card_bill', 'finance', 'supersede'), ('balance_order', 'finance.fn_prompt_answer_balance_order', 'finance', 'supersede'), ('plan_point', 'finance.fn_prompt_answer_account_short', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;

-- due(Person, Tag): Schluessel in Reihenfolge; Merker liegen danach reserviert in pg_temp.l. done(sent) schliesst ab wie der Zeitplan.
CREATE TEMP TABLE l (latches jsonb) ON COMMIT DROP;
CREATE FUNCTION pg_temp.due(p_pid text, p_on date DEFAULT core.fn_today()) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r jsonb;
BEGIN
  r := finance.fn_morning_due(jsonb_build_object('person_id', p_pid, 'chat_id', core.fn_person_chat_id(p_pid)::text,
         'role', (SELECT role FROM agent.persons WHERE person_id = p_pid), 'on', p_on));
  INSERT INTO pg_temp.l SELECT e->'latches' FROM jsonb_array_elements(r) e;
  RETURN COALESCE((SELECT string_agg(e->>'key', ',' ORDER BY o) FROM jsonb_array_elements(r) WITH ORDINALITY x(e, o)), '');
END; $f$;
CREATE FUNCTION pg_temp.done(p_sent boolean DEFAULT TRUE) RETURNS void LANGUAGE sql AS $f$
  SELECT core.fn_morning_done(jsonb_build_object('sent', p_sent, 'latches', latches)) FROM pg_temp.l;
  DELETE FROM pg_temp.l;
$f$;
-- der Lauf ist gestorben: nichts abgeschlossen, die Frist ist abgelaufen
CREATE FUNCTION pg_temp.died() RETURNS void LANGUAGE sql AS $f$
  UPDATE core.notification_state SET expires_at = now() - interval '1 minute' WHERE expires_at IS NOT NULL;
  DELETE FROM pg_temp.l;
$f$;
CREATE FUNCTION pg_temp.is(p_got text, p_want text, p_what text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: % statt %', p_what, p_got, p_want; END IF; END; $f$;
CREATE FUNCTION pg_temp.sw(p_key text, p_on boolean) RETURNS void LANGUAGE sql AS $f$
  UPDATE core.config SET value = p_on::text WHERE category = 'cron_enable' AND key = p_key;
$f$;

DO $$
DECLARE
  t date := core.fn_today(); m date := date_trunc('month', core.fn_today())::date + 62;  -- ein Tag im uebernaechsten Monat
  v_a int; v_b int; v_rp int; v_rp2 int; v_1 int; v_2 int; v_l int; v_p int; v_n int; v_q bigint; v_stmt int; r jsonb;
BEGIN
  m := date_trunc('month', m)::date;
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[0] nichts da');
  v_a := (finance.fn_create_account('{"name":"Musterbank Giro","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"Topf","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  UPDATE finance.accounts SET owner_person_id = '__md_o__' WHERE id IN (v_a, v_b);

  -- [1] Bank-Auftraege, die schon gelten (sonst kaeme die erste Nachfrage vor „Gilt ab“: test_fn_bank_todo_nudge.sql): erst nach 20 Stunden; Senden gescheitert oder Lauf gestorben -> wieder dran; danach Tag 7 und Tag 21, nie dazwischen
  PERFORM pg_temp.sw('reconcile_accounts', false); PERFORM pg_temp.sw('remind_pension_statement', false);
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Sparen A', v_a, v_b, -100, 'month', 5, t - 40, t - 40) RETURNING id INTO v_rp;
  INSERT INTO finance.bank_todos (head_id, event) VALUES (v_rp, 'setup') RETURNING id INTO v_1;
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[1] unter 20 Stunden');
  UPDATE finance.bank_todos SET created_at = now() - interval '21 hours' WHERE id = v_1;
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'bank_todo:' || v_1, '[1] Runde 0');
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[1] schon unterwegs');
  PERFORM pg_temp.done(false);
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'bank_todo:' || v_1, '[1] nach gescheitertem Senden');
  PERFORM pg_temp.died();
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'bank_todo:' || v_1, '[1] nach gestorbenem Lauf');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 6), '', '[1] Tag 6');
  -- [2] ein zweiter Auftrag bei derselben Bank: eine Sache; er wird mitgezeigt und zaehlt damit als gemeldet (Runde 0 beider zusammen)
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Sparen B', v_a, v_b, -50, 'month', 6, t - 40, t - 40) RETURNING id INTO v_rp;
  INSERT INTO finance.bank_todos (head_id, event) VALUES (v_rp, 'setup') RETURNING id INTO v_2;
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 7), 'bank_todo:' || v_1, '[2] Runde 1 nennt die Gruppe');
  PERFORM pg_temp.done();
  UPDATE finance.bank_todos SET created_at = now() - interval '21 hours' WHERE id = v_2;
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 1), '', '[2] mitgezeigt ist gemeldet');
  IF (SELECT first_sent_at FROM finance.bank_todos WHERE id = v_2) IS NULL THEN RAISE EXCEPTION 'FAIL [2] first_sent_at'; END IF;
  -- wird der zweite spaeter faellig als der erste, nennt der Schluessel trotzdem die sichtbare Gruppe; aber nie frueher als 7 Tage nach der letzten Nachricht
  UPDATE finance.bank_todos SET first_sent_at = first_sent_at - interval '7 days' WHERE id = v_2;
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 1), '', '[2] zweiter faellig, Liste gerade gekommen');
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 7), 'bank_todo:' || v_1, '[2] zweiter faellig');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 21), 'bank_todo:' || v_1, '[2] Runde 2');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 60), '', '[2] danach Ruhe');
  -- [2b] neuer Auftrag an Tag 2 zeigt den alten mit: dieselbe Liste kommt fruehestens 7 Tage danach wieder (Tag 9 statt 7 und 9; Tag 21 statt 21 und 23)
  DELETE FROM core.notification_state WHERE source = 'finance:bank_todo' AND key NOT LIKE '\_%';
  UPDATE finance.bank_todos SET first_sent_at = NULL, created_at = now() - interval '21 hours';
  UPDATE finance.bank_todos SET created_at = now() WHERE id = v_2;
  UPDATE finance.bank_todos SET first_sent_at = now() - interval '2 days' WHERE id = v_1;
  PERFORM core.fn_should_notify('finance:bank_todo', v_1 || ':r0:owner');
  UPDATE finance.bank_todos SET created_at = now() - interval '21 hours' WHERE id = v_2;
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t), 'bank_todo:' || v_1, '[2b] Tag 2');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 5), '', '[2b] Tag 7');
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 7), 'bank_todo:' || v_1, '[2b] Tag 9');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 19), 'bank_todo:' || v_1, '[2b] Tag 21');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 21), '', '[2b] Tag 23');
  -- [2d] zurueckgehalten heisst verschoben, nicht gestrichen: erstes Senden scheitert an Tag 0 und gelingt an Tag 1 -> nachgefasst an Tag 8 (t = Tag 1)
  DELETE FROM core.notification_state WHERE source = 'finance:bank_todo' AND key NOT LIKE '\_%';
  UPDATE finance.bank_todos SET first_sent_at = now() - interval '1 day', created_at = now() - interval '2 days';
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t), 'bank_todo:' || v_1, '[2d] Tag 1');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 6), '', '[2d] Tag 7');
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 7), 'bank_todo:' || v_1, '[2d] Tag 8');
  PERFORM pg_temp.done();
  -- [2e] an Tag 2 kommt ein Auftrag zum Beenden dazu (fasst selbst nie nach): der erste meldet sich an Tag 9 wieder (t = Tag 2)
  DELETE FROM core.notification_state WHERE source = 'finance:bank_todo' AND key NOT LIKE '\_%';
  UPDATE finance.bank_todos SET first_sent_at = now() - interval '2 days', created_at = now() - interval '3 days' WHERE id = v_1;
  UPDATE finance.bank_todos SET event = 'stop', first_sent_at = NULL, created_at = now() - interval '21 hours' WHERE id = v_2;
  INSERT INTO core.notification_state (source, key, state, last_fired_at) VALUES ('finance:bank_todo', v_1 || ':r0:owner', 'fired', now() - interval '2 days');
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t), 'bank_todo:' || v_1, '[2e] Tag 2');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 5), '', '[2e] Tag 7');
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 7), 'bank_todo:' || v_1, '[2e] Tag 9');
  PERFORM pg_temp.done();
  UPDATE finance.bank_todos SET event = 'setup' WHERE id = v_2;
  -- [2c] der alte Knopf bleibt im Chat: ist der erste Auftrag erledigt, oeffnet er die uebrigen derselben Bank; ist alles erledigt, nichts
  UPDATE finance.bank_todos SET status = 'done', closed_at = now() WHERE id = v_1;
  r := core.fn_open_items('__md_o__', 'bank_todo:' || v_1, ARRAY['bank_todo:' || v_1])->'items'->0;
  IF r->>'key' IS DISTINCT FROM 'bank_todo:' || v_1 OR (r->'text')::text NOT LIKE '%Sparen B%' OR r->'reply'->>'text' IS NULL THEN RAISE EXCEPTION 'FAIL [2c]: %', r; END IF;
  IF core.fn_open_items('__md_o__')->'items'->0->>'key' IS DISTINCT FROM 'bank_todo:' || v_2 THEN RAISE EXCEPTION 'FAIL [2c] ohne Knopf'; END IF;
  IF core.fn_open_items('__md_p__', 'bank_todo:' || v_1, ARRAY['bank_todo:' || v_1])->'items' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [2c] Mitglied'; END IF;
  UPDATE finance.bank_todos SET status = 'done', closed_at = now() WHERE id = v_2;
  IF core.fn_open_items('__md_o__', 'bank_todo:' || v_1, ARRAY['bank_todo:' || v_1])->'items' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [2c] alles erledigt'; END IF;
  UPDATE finance.bank_todos SET status = 'open', closed_at = NULL;
  -- [3] das Mitglied bekommt nur seine eigenen; Schalter aus -> kein Merker; Kind nie
  UPDATE finance.accounts SET owner_person_id = '__md_p__' WHERE id = v_a;
  PERFORM pg_temp.sw('remind_bank_todo_person', false);
  PERFORM pg_temp.is(pg_temp.due('__md_p__', t + 1), '', '[3] aus');
  PERFORM pg_temp.sw('remind_bank_todo_person', true);
  PERFORM pg_temp.is(pg_temp.due('__md_p__', t + 1), 'bank_todo:' || v_1, '[3] Mitglied');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_k__', t + 1), '', '[3] Kind');
  UPDATE finance.accounts SET owner_person_id = '__md_o__' WHERE id = v_a;
  UPDATE finance.bank_todos SET status = 'done', closed_at = now();
  RAISE NOTICE 'PASS [1-3] Bank-Auftraege';

  -- [4] Dauerauftrag endet: genau einmal, nur als Neuigkeit in der Liste; hat die Karte es schon gesagt, nie
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, valid_to)
    VALUES ('Verein', v_a, v_b, -12, 'month', extract(day FROM t - 40)::int, t - 200, t - 200, t - 5) RETURNING id INTO v_rp;
  IF jsonb_array_length(finance.fn_bank_end_due(t)) <> 1 THEN RAISE EXCEPTION 'FAIL [4] Fixture: %', finance.fn_bank_end_due(t); END IF;
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'bank_end:' || v_rp, '[4] endet');
  IF core.fn_open_items('__md_o__')::text LIKE '%bank_end%' THEN RAISE EXCEPTION 'FAIL [4] ungefragt in der Liste'; END IF;
  r := core.fn_open_items('__md_o__', 'bank_end:' || v_rp, ARRAY['bank_end:' || v_rp])->'items'->0;
  -- wer den Auftrag ausfuehrt, steht nicht fest: die Zeile behauptet keinen Dauerauftrag
  IF (finance.fn_open_items_news(jsonb_build_object('role', 'owner', 'person_id', '__md_o__', 'news', jsonb_build_array('bank_end:' || v_rp)), 'de')->0->'text'->>'value')
     IS DISTINCT FROM (CASE WHEN finance.fn_transfer_executed_by(v_rp) = 'unknown' THEN 'finance.open.bank_end_unsure' ELSE 'finance.open.bank_end' END) THEN RAISE EXCEPTION 'FAIL [4] Text zu unklarem Auftrag'; END IF;
  IF r->>'name' IS DISTINCT FROM 'Verein' OR COALESCE(r->'reply'->>'text', '') = '' OR r->'reply'->'buttons'->0->0->>'data' IS DISTINCT FROM 'cron_off:remind_bank_end' THEN
    RAISE EXCEPTION 'FAIL [4] Eintrag: %', r; END IF;
  IF core.fn_open_items('__md_p__', NULL, ARRAY['bank_end:' || v_rp])::text LIKE '%bank_end%' OR core.fn_open_items('__md_k__', NULL, ARRAY['bank_end:' || v_rp])::text LIKE '%bank_end%' THEN
    RAISE EXCEPTION 'FAIL [4] fremder Auftrag'; END IF;
  PERFORM pg_temp.done(false);
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'bank_end:' || v_rp, '[4] Senden gescheitert');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 8), '', '[4] nur einmal');
  DELETE FROM core.notification_state WHERE source = 'finance:bank_end';
  PERFORM finance.fn_bank_stop_note_told(v_rp);
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[4] Karte hat es schon gesagt');
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_rp;
  RAISE NOTICE 'PASS [4] Bank-Ende';

  -- [5] Kredit laeuft aus: einmal, nur der Owner, Antwort wie die Erinnerung samt Notiz fuers Gedaechtnis
  v_l := (finance.fn_create_loan(jsonb_build_object('name', 'Autokredit', 'lender', 'Beispielbank', 'current_balance', 500, 'interest_rate', 0, 'monthly_annuity', 300,
            'first_payment_date', (t + 5)::text, 'debit_account_id', v_a))->>'loan_id')::int;
  UPDATE finance.bank_todos SET status = 'done', closed_at = now() WHERE status = 'open';
  PERFORM pg_temp.is(pg_temp.due('__md_p__'), '', '[5] Mitglied');
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'loan_end:' || v_l, '[5] Kredit');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', t + 8), '', '[5] nur einmal');
  IF core.fn_open_items('__md_o__')::text LIKE '%loan_end:%' THEN RAISE EXCEPTION 'FAIL [5] ungefragt'; END IF;
  r := core.fn_open_items('__md_o__', 'loan_end:' || v_l, ARRAY['loan_end:' || v_l])->'items'->0;
  IF r->'reply'->'buttons'->0->0->>'data' IS DISTINCT FROM 'plan:ask:finance:loan_end:' || v_l OR jsonb_typeof(r->'reply'->'note'->'msg') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'FAIL [5] Eintrag: %', r; END IF;
  UPDATE finance.loans SET status = 'paid_off' WHERE id = v_l;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE status = 'active';
  -- [5b] groessere letzte Rate: die Zeile sagt, ob das Geld reicht, mit dem Betrag der Karte; ohne Aussage darueber fordert sie zum Nachsehen auf
  v_l := (finance.fn_create_loan(jsonb_build_object('name', 'Kuechenkredit', 'current_balance', 8300, 'interest_rate', 0, 'monthly_annuity', 100,
            'first_payment_date', (t + 5)::text, 'term_end_date', (t + 5)::text, 'debit_account_id', v_a))->>'loan_id')::int;
  r := finance.fn_loan_runoff(v_l, t);
  IF r->>'end_kind' IS DISTINCT FROM 'final' OR COALESCE((r->>'final_missing_eur')::numeric, 0) <= 0 THEN RAISE EXCEPTION 'FAIL [5b] Fixture: %', r; END IF;
  -- von Hand: 8.300 Restschuld - 100 regulaere Rate = 8.200 letzte Rate, frei ist nichts -> 8.200 fehlen
  IF (r->>'final_missing_eur')::numeric IS DISTINCT FROM 8200 THEN RAISE EXCEPTION 'FAIL [5b] Fehlbetrag von Hand: %', r; END IF;
  IF finance.fn_open_items_news(jsonb_build_object('role', 'owner', 'person_id', '__md_o__', 'news', jsonb_build_array('loan_end:' || v_l)), 'de')->0->'text' IS DISTINCT FROM core.fn_ui_tpl('finance.open.loan_end_final_missing', jsonb_build_object('date', core.fn_ui_date((r->>'last_due')::date), 'missing', core.fn_ui_money((r->>'final_missing_eur')::numeric, 'EUR'))) THEN
    RAISE EXCEPTION 'FAIL [5b] Fehlbetrag: %', finance.fn_open_items_news(jsonb_build_object('role', 'owner', 'person_id', '__md_o__', 'news', jsonb_build_array('loan_end:' || v_l)), 'de')->0->'text'; END IF;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description, group_id)
    VALUES (v_a, 900000, t, 'transfer', 'Einzahlung', gen_random_uuid());
  IF finance.fn_open_items_news(jsonb_build_object('role', 'owner', 'person_id', '__md_o__', 'news', jsonb_build_array('loan_end:' || v_l)), 'de')->0->'text' IS DISTINCT FROM core.fn_ui_tpl('finance.open.loan_end_final_covered', jsonb_build_object('date', core.fn_ui_date((r->>'last_due')::date))) THEN
    RAISE EXCEPTION 'FAIL [5b] reicht: %', finance.fn_open_items_news(jsonb_build_object('role', 'owner', 'person_id', '__md_o__', 'news', jsonb_build_array('loan_end:' || v_l)), 'de')->0->'text'; END IF;
  DELETE FROM finance.transactions WHERE description = 'Einzahlung' AND amount = 900000;
  UPDATE finance.loans SET status = 'paid_off' WHERE id = v_l;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE status = 'active';
  RAISE NOTICE 'PASS [5] Kredit';

  -- [6] Auszuege ab dem 3. und ab dem 17., nachgeholt an jedem spaeteren Tag, mit mindestens 7 Tagen Abstand
  PERFORM pg_temp.sw('reconcile_accounts', true);
  UPDATE finance.accounts SET opening_balance_date = NULL, last_reconciled_at = NULL, created_at = now() - interval '400 days' WHERE id = v_a;
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 1), '', '[6] am 2.');
  PERFORM pg_temp.is(pg_temp.due('__md_p__', m + 2), '', '[6] Mitglied');
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 13), 'statements', '[6] am 14. nachgeholt');
  PERFORM pg_temp.done();
  UPDATE core.notification_state SET last_fired_at = (m + 13)::timestamp + interval '10 hours' WHERE source = 'finance:docs';
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 16), '', '[6] am 17. zu frueh nach dem 14.');
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 20), 'statements', '[6] am 21.');
  PERFORM pg_temp.done(false);
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 20), 'statements', '[6] Senden gescheitert');
  PERFORM pg_temp.died();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 20), 'statements', '[6] Lauf gestorben');
  PERFORM pg_temp.done();
  UPDATE core.notification_state SET last_fired_at = (m + 20)::timestamp + interval '10 hours' WHERE source = 'finance:docs';
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 26), '', '[6] in diesem Monat genug');

  -- [7] Rente ab dem 5., einmal im Monat, unabhaengig vom Auszug desselben Monats
  PERFORM pg_temp.sw('remind_pension_statement', true);
  DELETE FROM core.notification_state;
  INSERT INTO finance.pension (name, pension_type) VALUES ('Muster-Rente', 'statutory') RETURNING id INTO v_p;
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 2), 'statements', '[7] am 3. nur der Auszug');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 4), 'pensions', '[7] am 5. trotz Auszug am 3.');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__', m + 12), '', '[7] am 13.');
  UPDATE finance.pension SET status = 'paused' WHERE id = v_p;
  PERFORM pg_temp.sw('reconcile_accounts', false);
  -- [7b] eine kaputte Einstellung haelt nur ihre eigene Quelle auf
  PERFORM pg_temp.sw('reconcile_accounts', true); UPDATE finance.pension SET status = 'active' WHERE id = v_p; DELETE FROM core.notification_state WHERE source = 'finance:docs';
  UPDATE core.config SET value = '3;17' WHERE category = 'finance' AND key = 'statement_ask_days';
  r := finance.fn_morning_due(jsonb_build_object('person_id', '__md_o__', 'chat_id', '7961', 'role', 'owner', 'on', m + 20));
  IF r->0->>'source' IS DISTINCT FROM 'statements' OR COALESCE(r->0->>'error', '') = '' OR r->1->>'key' IS DISTINCT FROM 'pensions' OR jsonb_array_length(r) <> 2 THEN RAISE EXCEPTION 'FAIL [7b]: %', r; END IF;
  UPDATE core.config SET value = '3,17' WHERE category = 'finance' AND key = 'statement_ask_days';
  UPDATE finance.pension SET status = 'paused' WHERE id = v_p; PERFORM pg_temp.sw('reconcile_accounts', false);
  RAISE NOTICE 'PASS [6-7] Auszug und Rente';

  -- [8] Preis: Meldung und zurueckgetretene Frage; scheitert das Senden, bleibt der Zaehler; Nachfrage nach 7 Tagen einmal; dann Ruhe
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (v_a, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispielfit', v_a, -29.90, 'month', t - 150, t - 150) RETURNING id INTO v_rp;
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 60));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 30, 'amount', 34.90));
  UPDATE finance.transactions SET bank_statement_id = v_stmt WHERE recurring_payment_id = v_rp;
  PERFORM pg_temp.sw('remind_price_up', false);
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8] aus');
  IF EXISTS (SELECT 1 FROM finance.price_up_notices) THEN RAISE EXCEPTION 'FAIL [8] aus, aber Meldung'; END IF;
  PERFORM pg_temp.sw('remind_price_up', true);
  -- eine andere wartende Frage im Chat haelt sie nicht auf
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, options) VALUES ('7961', '__md_o__', 'agent.finance', 'plan_point', 'queued', '[]');
  r := to_jsonb(pg_temp.due('__md_o__'));
  SELECT id INTO v_n FROM finance.price_up_notices WHERE person_id = '__md_o__' AND amount_cents = 3490 AND amount_old_cents = 2990;
  PERFORM pg_temp.is(r #>> '{}', 'price_up:' || v_n, '[8] Preis');
  SELECT id INTO v_q FROM agent.chat_prompts WHERE kind = 'price_up' AND status = 'queued' AND payload ? 'parked_at' AND payload ? 'prepared' AND (payload->>'notice_id')::int = v_n;
  IF v_q IS NULL THEN RAISE EXCEPTION 'FAIL [8] Frage: %', (SELECT jsonb_agg(to_jsonb(c)) FROM agent.chat_prompts c); END IF;
  IF (core.fn_open_items('__md_o__')->'items'->0->>'prompt_id')::bigint IS DISTINCT FROM v_q THEN RAISE EXCEPTION 'FAIL [8] Eintrag'; END IF;
  -- die Meldung eines anderen Zeitplans nimmt die vorbereitete Frage nicht mit
  IF (core.fn_next_chat_prompt('{"chat_id":"7961","notice":true}')->>'prompt_id')::bigint IS NOT DISTINCT FROM v_q THEN RAISE EXCEPTION 'FAIL [8] unter fremder Meldung'; END IF;
  DELETE FROM agent.chat_prompts WHERE kind = 'plan_point';
  IF (core.fn_next_chat_prompt('{"chat_id":"7961","notice":true}')->>'send')::boolean THEN RAISE EXCEPTION 'FAIL [8] geht allein hinaus'; END IF;
  PERFORM pg_temp.done(false);
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'price_up:' || v_n, '[8] Senden gescheitert, Zaehler 1');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8] gemeldet');
  UPDATE finance.price_up_notices SET asked_at = now() - interval '8 days';
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'price_up:' || v_n, '[8] Nachfrage');
  PERFORM pg_temp.done(false);
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'price_up:' || v_n, '[8] Senden gescheitert, Zaehler 2');
  PERFORM pg_temp.done();
  IF (SELECT ask_count FROM finance.price_up_notices WHERE id = v_n) <> 2 OR (SELECT count(*) FROM agent.chat_prompts WHERE kind = 'price_up' AND status IN ('open', 'queued')) <> 1 THEN
    RAISE EXCEPTION 'FAIL [8] Zaehler oder doppelte Frage'; END IF;
  UPDATE finance.price_up_notices SET asked_at = now() - interval '30 days';
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8] zweimal genuegt');
  -- selbst angepasst, bevor die Meldung hinausging: nichts mehr zu melden
  DELETE FROM core.notification_state;
  UPDATE finance.recurring_payments SET amount = -34.90 WHERE id = v_rp;
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8] selbst angepasst');
  UPDATE finance.recurring_payments SET amount = -29.90 WHERE id = v_rp;
  RAISE NOTICE 'PASS [8] Preis';

  -- [8b] neuer Abbuchungstag: derselbe Rahmen (aus; Senden gescheitert; Nachfrage einmal; selbst angepasst). Geplant am 13., zweimal am 1. abgebucht
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Sportverein', v_a, -39.90, 'month', 13, (date_trunc('month', t) - interval '2 months')::date + 12, (date_trunc('month', t) - interval '2 months')::date + 12) RETURNING id INTO v_rp2;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, bank_statement_id)
    SELECT v_a, -39.90, (date_trunc('month', t) - make_interval(months => g))::date, 'other', v_rp2, (date_trunc('month', t) - make_interval(months => g))::date + 12, v_stmt FROM generate_series(1, 2) g;
  UPDATE finance.recurring_payments SET amount = -34.90 WHERE id = v_rp;   -- der Preis aus [8] ruht solange
  PERFORM pg_temp.sw('remind_debit_day', false);
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8b] aus');
  IF EXISTS (SELECT 1 FROM finance.debit_day_notices) THEN RAISE EXCEPTION 'FAIL [8b] aus, aber Meldung'; END IF;
  PERFORM pg_temp.sw('remind_debit_day', true);
  r := to_jsonb(pg_temp.due('__md_o__'));
  SELECT id INTO v_n FROM finance.debit_day_notices WHERE person_id = '__md_o__' AND root_id = v_rp2 AND old_day = 13 AND new_day = 1;
  PERFORM pg_temp.is(r #>> '{}', 'debit_day:' || v_n, '[8b] Tag');
  IF NOT core.fn_open_items('__md_o__')->'items' @> jsonb_build_array(jsonb_build_object('key', 'debit_day:' || v_n)) THEN RAISE EXCEPTION 'FAIL [8b] Eintrag'; END IF;
  PERFORM pg_temp.done(false);
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'debit_day:' || v_n, '[8b] Senden gescheitert');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8b] gemeldet');
  UPDATE finance.debit_day_notices SET asked_at = now() - interval '8 days';
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'debit_day:' || v_n, '[8b] Nachfrage');
  PERFORM pg_temp.done();
  UPDATE finance.debit_day_notices SET asked_at = now() - interval '30 days';
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8b] zweimal genuegt');
  IF (SELECT ask_count FROM finance.debit_day_notices WHERE id = v_n) <> 2 OR (SELECT count(*) FROM agent.chat_prompts WHERE kind = 'debit_day' AND status IN ('open', 'queued')) <> 1 THEN
    RAISE EXCEPTION 'FAIL [8b] Zaehler oder doppelte Frage'; END IF;
  DELETE FROM core.notification_state WHERE source = 'finance:debit_day';
  UPDATE finance.recurring_payments SET schedule_day_of_month = 1 WHERE id = v_rp2;
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8b] selbst angepasst');
  DELETE FROM agent.chat_prompts WHERE kind = 'debit_day';
  UPDATE finance.recurring_payments SET amount = -29.90 WHERE id = v_rp;
  RAISE NOTICE 'PASS [8b] Abbuchungstag';

  -- [8c] Kreditkarte: eine bereitgelegte Frage wird einmal gemeldet, eine laufende oder entschiedene nicht
  UPDATE finance.recurring_payments SET amount = -34.90 WHERE id = v_rp;
  UPDATE finance.bank_statements SET card_bills = jsonb_set('[{"status": "ask", "keys": ["name:musterbank"], "amount": 412.80, "rest": 412.80, "month": null, "payments": [], "low": []}]'::jsonb, '{0,booked_on}', to_jsonb(t - 20)) WHERE id = v_stmt;
  PERFORM finance.fn_queue_card_bill(jsonb_build_object('statement_id', v_stmt, 'chat_id', '1'));   -- geschickt hat den Auszug jemand anderes
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'card_bill:' || v_a, '[8c] Frage');
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8c] gemeldet');
  DELETE FROM core.notification_state WHERE source = 'finance:card_bill';
  UPDATE finance.card_bill_senders SET status = 'no', answered_at = now();
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8c] entschieden');
  DELETE FROM agent.chat_prompts WHERE kind = 'card_bill'; DELETE FROM finance.card_bill_senders;
  UPDATE finance.bank_statements SET card_bills = '[]' WHERE id = v_stmt;
  UPDATE finance.recurring_payments SET amount = -29.90 WHERE id = v_rp;
  RAISE NOTICE 'PASS [8c] Kreditkarte';

  -- [8d] Dauerauftrag zum Ausgleich (1.180 gehen ab, 1.000 kommen an): erst nach dem Tag des Auszugs, und hinter der Kreditkarten-Frage desselben Laufs
  UPDATE finance.recurring_payments SET amount = -34.90 WHERE id = v_rp;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('Haushaltskonto', 'cash', 'EUR', 'active') RETURNING id INTO v_1;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('Girokonto', 'cash', 'EUR', 'active') RETURNING id INTO v_2;
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Miete', v_1, NULL, -1180, 'month', 5, '2026-01-05', '2026-01-01'), ('Ausgleich', v_2, v_1, -1000, 'month', 1, '2026-01-01', '2026-01-01');
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in, card_bills)
    VALUES (v_1, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0, jsonb_set('[{"status": "ask", "keys": ["name:musterbank"], "amount": 412.80, "rest": 412.80, "month": null, "payments": [], "low": []}]'::jsonb, '{0,booked_on}', to_jsonb(t - 20))) RETURNING id INTO v_stmt;
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8d] Tag des Auszugs');
  UPDATE finance.bank_statements SET created_at = now() - interval '2 days' WHERE id = v_stmt;
  PERFORM finance.fn_queue_card_bill(jsonb_build_object('statement_id', v_stmt, 'chat_id', '1'));
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), 'card_bill:' || v_1, '[8d] Kreditkarte zuerst');
  PERFORM pg_temp.done();
  DELETE FROM agent.chat_prompts WHERE kind = 'card_bill'; DELETE FROM finance.card_bill_senders; UPDATE finance.bank_statements SET card_bills = '[]' WHERE id = v_stmt;
  r := to_jsonb(pg_temp.due('__md_o__'));
  SELECT id INTO v_n FROM finance.balance_order_notices WHERE account_id = v_1 AND direction = 'up' AND person_id = '__md_o__';
  PERFORM pg_temp.is(r #>> '{}', 'balance_order:' || v_n, '[8d] Frage');
  IF NOT core.fn_open_items('__md_o__')->'items' @> jsonb_build_array(jsonb_build_object('key', 'balance_order:' || v_n)) THEN RAISE EXCEPTION 'FAIL [8d] Eintrag'; END IF;
  PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due('__md_o__'), '', '[8d] gemeldet');
  DELETE FROM agent.chat_prompts WHERE kind = 'balance_order'; DELETE FROM finance.balance_order_notices;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE account_id IN (v_1, v_2);
  UPDATE finance.recurring_payments SET amount = -29.90 WHERE id = v_rp;
  RAISE NOTICE 'PASS [8d] Dauerauftrag';

  -- [9] durch den ganzen Weg: eine Sache, ihre Frage wird genau gesendet; danach ist fuer heute Schluss
  DELETE FROM core.notification_state; DELETE FROM core.proactive_budget; DELETE FROM agent.guide_onboarding_state;
  r := core.fn_morning_claim('{}');
  IF jsonb_array_length(r->'errors') <> 0 OR jsonb_array_length(r->'items') <> 1 OR (r->'items'->0->>'prompt_id')::bigint IS DISTINCT FROM v_q THEN RAISE EXCEPTION 'FAIL [9]: %', r; END IF;
  PERFORM core.fn_morning_done(jsonb_build_object('sent', true, 'latches', r->'items'->0->'latches'));
  IF jsonb_array_length(core.fn_morning_claim('{}')->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [9] zweimal'; END IF;
  RAISE NOTICE 'PASS [9] ganzer Weg';
END $$;
ROLLBACK;
