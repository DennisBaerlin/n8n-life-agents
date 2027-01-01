-- tests/db/finance/test_fn_open_items.sql
-- finance.fn_open_items ueber core.fn_open_items: je Art steht die Sache da und verschwindet, sobald sie erledigt ist, auch ohne Tipp auf
-- die Frage, oder sobald die Erinnerung aus ist. Der fehlende Auszug steht oben in der App nur einmal; Partner und Kind sehen
-- nichts vom Owner. Der Tipp schickt den Wortlaut der Erinnerung samt Knoepfen. Werte erfunden, BEGIN..ROLLBACK.
BEGIN;
UPDATE finance.accounts SET status = 'closed' WHERE status = 'active';
UPDATE finance.pension SET status = 'paused' WHERE status = 'active';
DELETE FROM finance.bank_todos;
DELETE FROM agent.chat_prompts;
DELETE FROM agent.handoff_tasks;
INSERT INTO core.package_registry (package, status) VALUES ('core', 'active'), ('finance', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__oi_o__', 'Olli Muster', 'owner'), ('__oi_p__', 'Petra Muster', 'partner'), ('__oi_k__', 'Kim Muster', 'child')
ON CONFLICT (person_id) DO NOTHING;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'oi', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__oi_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7941,'language','de','as_of','2026-01-01'),
    jsonb_build_object('person_id','__oi_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7942,'language','de','as_of','2026-01-01'),
    jsonb_build_object('person_id','__oi_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2014-01-01','telegram_user_id',7943,'language','de','as_of','2026-01-01')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled)
SELECT k, CASE WHEN k = 'drift_check' THEN 'core' ELSE 'finance' END, CASE WHEN k LIKE '%\_person' THEN 'person' ELSE 'household' END, TRUE
FROM unnest(ARRAY['remind_price_up','remind_debit_day','remind_balance_order','reconcile_accounts','remind_bank_todo','remind_bank_todo_person','remind_pension_statement','drift_check']) k
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = TRUE;
INSERT INTO core.config (package, category, key, value)
SELECT CASE WHEN k = 'drift_check' THEN 'core' ELSE 'finance' END, 'cron_enable', k, 'true'
FROM unnest(ARRAY['remind_price_up','remind_debit_day','remind_balance_order','reconcile_accounts','remind_bank_todo','remind_bank_todo_person','remind_pension_statement','drift_check']) k
ON CONFLICT (category, key) DO UPDATE SET value = 'true';
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES
  ('price_up', 'finance.fn_prompt_answer_price_up', 'finance', 'supersede'), ('debit_day', 'finance.fn_prompt_answer_debit_day', 'finance', 'supersede'), ('card_bill', 'finance.fn_prompt_answer_card_bill', 'finance', 'supersede'), ('recurring_group', 'finance.fn_prompt_answer_recurring_group', 'finance', 'supersede'),
  ('plan_point', 'finance.fn_prompt_answer_account_short', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed) VALUES ('open', 'core.fn_handle_open_cb', 'core', TRUE, TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE, app_allowed = TRUE;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.bank_todo.intro','de','Bei {bank}{holder}:','finance'), ('finance.bank_todo.howto','de','Tippe danach.','finance'),
  ('finance.bank_todo.btn_done','de','{bank} fertig','finance'), ('core.reminders.btn_off','de','T:off','core'),
  ('finance.bank_todo.line_setup_standing_order','de','Einrichten {name} {amount}','finance'), ('finance.bank_todo.rhythm_month','de','am {day}.','finance'),
  ('finance.dialog.monthly_check_intro','de','Kopf {date}','finance')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE FUNCTION pg_temp.keys(p_pid text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r jsonb := core.fn_open_items(p_pid);
BEGIN
  IF (r->>'failed')::boolean THEN RETURN 'FAILED ' || r::text; END IF;
  RETURN COALESCE((SELECT string_agg(e->>'key', ',' ORDER BY o) FROM jsonb_array_elements(r->'items') WITH ORDINALITY x(e, o)), '');
END; $f$;
CREATE FUNCTION pg_temp.item(p_pid text, p_key text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT e FROM jsonb_array_elements(core.fn_open_items(p_pid)->'items') e WHERE e->>'key' = p_key;
$f$;
CREATE FUNCTION pg_temp.sw(p_key text, p_on boolean) RETURNS void LANGUAGE sql AS $f$
  UPDATE core.config SET value = p_on::text WHERE category = 'cron_enable' AND key = p_key;
$f$;
CREATE FUNCTION pg_temp.ask(p_kind text, p_payload jsonb) RETURNS bigint LANGUAGE sql AS $f$
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, sent_at, message_id, options, payload)
  VALUES ('7941', '__oi_o__', 'agent.finance', p_kind, 'queued', now(), 5, '[]', p_payload || jsonb_build_object('parked_at', now())) RETURNING id;
$f$;

DO $$
DECLARE
  t date := CURRENT_DATE; v_acc int; v_acc2 int; v_rp int; v_n int; v_q bigint; v_b uuid := gen_random_uuid(); v_s int; r jsonb; v_p1 int; v_p2 int;
BEGIN
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [0]: %', pg_temp.keys('__oi_o__'); END IF;

  -- [1] Preis gestiegen: da; Betrag selbst angepasst -> weg; Schalter aus -> weg; beantwortet -> weg
  v_acc := (finance.fn_create_account(jsonb_build_object('name', '__oi Bar', 'account_type', 'cash', 'currency', 'EUR'))->>'account_id')::int;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Beispielfit', v_acc, -29.90, 'month', 15, t - 150, t - 150) RETURNING id INTO v_rp;
  INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id) VALUES (v_rp, 3490, 2990, t - 20, '__oi_o__') RETURNING id INTO v_n;
  v_q := pg_temp.ask('price_up', jsonb_build_object('notice_id', v_n, 'item', jsonb_build_object('root_id', v_rp, 'head_id', v_rp, 'name', 'Beispielfit',
           'currency', 'EUR', 'amount_old', 29.90, 'amount_new', 34.90, 'per', 'month')));
  r := pg_temp.item('__oi_o__', 'price_up:' || v_n);
  IF r->>'name' IS DISTINCT FROM 'Beispielfit' OR (r->>'prompt_id')::bigint IS DISTINCT FROM v_q
     OR r->'text'->'params'->'new' IS DISTINCT FROM core.fn_ui_money(34.90, 'EUR') OR r->'text'->'params'->'old' IS DISTINCT FROM core.fn_ui_money(29.90, 'EUR') THEN
    RAISE EXCEPTION 'FAIL [1]: % / %', r, pg_temp.keys('__oi_o__'); END IF;
  IF pg_temp.keys('__oi_p__') IS DISTINCT FROM '' OR pg_temp.keys('__oi_k__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [1 andere]'; END IF;
  UPDATE finance.recurring_payments SET amount = -34.90 WHERE id = v_rp;
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [1 selbst angepasst]'; END IF;
  UPDATE finance.recurring_payments SET amount = -29.90 WHERE id = v_rp;
  PERFORM pg_temp.sw('remind_price_up', false);
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [1 aus]'; END IF;
  PERFORM pg_temp.sw('remind_price_up', true);
  UPDATE finance.price_up_notices SET status = 'wrong', answered_at = now() WHERE id = v_n;
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [1 beantwortet]'; END IF;
  RAISE NOTICE 'PASS [1] Preis';

  -- [1b] neuer Abbuchungstag: da; Plan selbst angepasst, Schalter aus, Belege zurueckgenommen oder beantwortet -> weg
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Sportverein', v_acc, -39.90, 'month', 13, make_date(extract(year FROM t)::int - 1, 2, 13), make_date(extract(year FROM t)::int - 1, 2, 13)) RETURNING id INTO v_rp;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (v_acc, make_date(extract(year FROM t)::int - 1, 2, 1), make_date(extract(year FROM t)::int - 1, 3, 31), 0, 0, 'EUR', 2, 2, 0, 0) RETURNING id INTO v_s;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, bank_statement_id)
    SELECT v_acc, -39.90, make_date(extract(year FROM t)::int - 1, g, 1), 'other', v_rp, make_date(extract(year FROM t)::int - 1, g, 13), v_s FROM generate_series(2, 3) g;
  INSERT INTO finance.debit_day_notices (root_id, old_day, new_day, due_date, person_id) VALUES (v_rp, 13, 1, make_date(extract(year FROM t)::int - 1, 3, 13), '__oi_o__') RETURNING id INTO v_n;
  v_q := pg_temp.ask('debit_day', jsonb_build_object('notice_id', v_n, 'item', jsonb_build_object('root_id', v_rp, 'head_id', v_rp, 'name', 'Sportverein', 'old_day', 13, 'new_day', 1)));
  r := pg_temp.item('__oi_o__', 'debit_day:' || v_n);
  IF r->>'name' IS DISTINCT FROM 'Sportverein' OR (r->>'prompt_id')::bigint IS DISTINCT FROM v_q OR r->>'emoji' IS DISTINCT FROM finance.fn_list_symbol('recurring', 'expense')
     OR r->'text' IS DISTINCT FROM core.fn_ui_tpl('finance.open.debit_day', jsonb_build_object('name', 'Sportverein', 'before', core.fn_ui_month_day(13), 'after', core.fn_ui_month_day(1)))
     OR r->'banner'->>'value' IS DISTINCT FROM 'finance.open.debit_day_banner' THEN RAISE EXCEPTION 'FAIL [1b]: % / %', r, pg_temp.keys('__oi_o__'); END IF;
  IF pg_temp.keys('__oi_p__') IS DISTINCT FROM '' OR pg_temp.keys('__oi_k__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [1b andere]'; END IF;
  UPDATE finance.recurring_payments SET schedule_day_of_month = 1 WHERE id = v_rp;
  IF pg_temp.item('__oi_o__', 'debit_day:' || v_n) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1b selbst angepasst]'; END IF;
  UPDATE finance.recurring_payments SET schedule_day_of_month = 13 WHERE id = v_rp;
  PERFORM pg_temp.sw('remind_debit_day', false);
  IF pg_temp.item('__oi_o__', 'debit_day:' || v_n) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1b aus]'; END IF;
  PERFORM pg_temp.sw('remind_debit_day', true);
  UPDATE finance.transactions SET bank_statement_id = NULL WHERE recurring_payment_id = v_rp AND extract(month FROM recurring_due_date) = 3;
  IF pg_temp.item('__oi_o__', 'debit_day:' || v_n) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1b Beleg weg]'; END IF;
  UPDATE finance.transactions SET bank_statement_id = v_s WHERE recurring_payment_id = v_rp;
  UPDATE finance.debit_day_notices SET status = 'kept', answered_at = now() WHERE id = v_n;
  IF pg_temp.item('__oi_o__', 'debit_day:' || v_n) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1b beantwortet]'; END IF;
  DELETE FROM finance.transactions WHERE recurring_payment_id = v_rp; DELETE FROM finance.recurring_payments WHERE id = v_rp; DELETE FROM finance.bank_statements WHERE id = v_s;
  RAISE NOTICE 'PASS [1b] Abbuchungstag';

  -- [1c] Kreditkarte: nur die neueste Frage zum Konto; beantwortet oder Auszug weg -> weg
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in, card_bills)
    VALUES (v_acc, t - 40, t - 10, 0, 0, 'EUR', 1, 0, 0, 0, jsonb_set('[{"status": "ask", "keys": ["name:musterbank"], "amount": 412.80, "rest": 412.80, "month": null, "payments": [], "low": []}]'::jsonb, '{0,booked_on}', to_jsonb(t - 20))) RETURNING id INTO v_s;
  PERFORM pg_temp.ask('card_bill', jsonb_build_object('statement_id', v_s, 'bill', 0, 'account_id', v_acc, 'subject', v_acc::text, 'ask', 'bill', 'items', '[]'::jsonb));
  v_q := pg_temp.ask('card_bill', jsonb_build_object('statement_id', v_s, 'bill', 0, 'account_id', v_acc, 'subject', v_acc::text, 'ask', 'bill', 'items', '[]'::jsonb));
  r := pg_temp.item('__oi_o__', 'card_bill:' || v_acc);
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM 'card_bill:' || v_acc OR (r->>'prompt_id')::bigint IS DISTINCT FROM v_q OR r->>'emoji' IS DISTINCT FROM '💳'
     OR r->'text' IS DISTINCT FROM core.fn_ui_tpl('finance.open.card_bill', jsonb_build_object('day', core.fn_ui_day(t - 20), 'n', NULL, 'name', NULL, 'names', NULL)) THEN RAISE EXCEPTION 'FAIL [1c]: % / %', r, pg_temp.keys('__oi_o__'); END IF;
  INSERT INTO finance.card_bill_senders (account_id, keys, status, answered_at) VALUES (v_acc, '{name:musterbank}', 'yes', now());
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [1c beantwortet]'; END IF;
  DELETE FROM finance.card_bill_senders;
  DELETE FROM finance.bank_statements WHERE id = v_s;
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [1c Auszug weg]: %', pg_temp.keys('__oi_o__'); END IF;
  DELETE FROM agent.chat_prompts WHERE kind = 'card_bill';
  RAISE NOTICE 'PASS [1c] Kreditkarte';

  -- [2] neue regelmaessige Buchungen: da, solange eine Zeile staged ist
  INSERT INTO finance.import_staging (batch_id, row_no, entity_type) VALUES (v_b, 1, 'recurring_payment') RETURNING id INTO v_s;
  v_q := pg_temp.ask('recurring_group', jsonb_build_object('items', jsonb_build_array(jsonb_build_object('id', v_s, 'version', 1))));
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM 'recurring_group:' || v_q THEN RAISE EXCEPTION 'FAIL [2]: %', pg_temp.keys('__oi_o__'); END IF;
  UPDATE finance.import_staging SET status = 'declined' WHERE id = v_s;
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [2 erledigt]'; END IF;
  -- nach „Einzeln“ (die Frage ist beantwortet, die Einzel-Nachrichten nicht): weiter offen, der Tipp bringt sie neu; abgelehnt -> weg
  INSERT INTO finance.import_staging (batch_id, row_no, entity_type, payload, status, source, origin, chat_id, version, sent_version, merged_at)
    SELECT gen_random_uuid(), 1, 'recurring_payment', jsonb_build_object('name', 'Abo Eins', 'series', 'Abo Eins', 'account_id', v_acc, 'account', 'Giro',
             'direction', 'expense', 'amount', 7, 'schedule_unit', 'month', 'schedule_interval', 1, 'schedule_day_of_month', 5,
             'first_payment_date', (date_trunc('month', t) + interval '1 month 4 days')::date, 'recurring_kind', 'subscription', 'rhythm_hint', 'monthly',
             'origin_kind', 'statement', 'occurrences', (SELECT jsonb_agg(jsonb_build_object('date', (date_trunc('month', t) - make_interval(months => g) + interval '4 days')::date,
                 'amount', -7, 'account_id', v_acc) ORDER BY g) FROM generate_series(0, 2) g)), 'staged', 'vision', 'recurring_suggestion', '7941', 1, 1, now()
    RETURNING id INTO v_s;
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM 'recurring_single' OR pg_temp.keys('__oi_p__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [2 einzeln]: %', pg_temp.keys('__oi_o__'); END IF;
  r := core.fn_dispatch_callback('{"data": "open:recurring_single", "chat_id": "7941", "chat_type": "private"}');
  IF jsonb_array_length(r->'reply') IS DISTINCT FROM 1 OR r->'reply'->0->'buttons'->0->0->>'data' IS DISTINCT FROM format('rsug:ok:%s:1', v_s) THEN RAISE EXCEPTION 'FAIL [2 einzeln Tipp]: %', r; END IF;
  r := core.fn_app_action('7941', '__oi_o__', 'open:recurring_single');
  IF r->'send'->'messages'->0->>'chat_id' IS DISTINCT FROM '7941' OR r->'send'->'messages'->0->'buttons'->0->1->>'data' IS DISTINCT FROM format('rsug:no:%s:1', v_s) THEN RAISE EXCEPTION 'FAIL [2 einzeln App]: %', r; END IF;
  -- noch nie geschickt: wartet nicht auf die Person
  UPDATE finance.import_staging SET sent_version = NULL WHERE id = v_s;
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [2 einzeln ungesendet]'; END IF;
  UPDATE finance.import_staging SET sent_version = 1 WHERE id = v_s;
  -- steht sie in einer wartenden Listen-Frage, zaehlt nur diese
  v_q := pg_temp.ask('recurring_group', jsonb_build_object('items', jsonb_build_array(jsonb_build_object('id', v_s, 'version', 1))));
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM 'recurring_group:' || v_q THEN RAISE EXCEPTION 'FAIL [2 einzeln doppelt]: %', pg_temp.keys('__oi_o__'); END IF;
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE id = v_q;
  UPDATE finance.import_staging SET merged_at = now() - interval '8 days', created_at = now() - interval '8 days' WHERE id = v_s;
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [2 einzeln abgelaufen]'; END IF;
  DELETE FROM finance.import_staging WHERE id = v_s;
  RAISE NOTICE 'PASS [2] Buchungen';

  -- [3] Plan-Luecken: da, solange der Plan Luecken hat; die Spar-Deckung kommt nie von hier
  DELETE FROM agent.advisor_plans WHERE domain = 'finance';
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version, interview_state, plan_md) VALUES ('finance', 'T', 'active', 1, '{"household_basics": {}}', 'p');
  v_q := pg_temp.ask('plan_point', '{"metric_key": "plan_gaps"}');
  PERFORM pg_temp.ask('plan_point', '{"metric_key": "savings_funding:3"}');
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM 'plan_gaps:' || v_q THEN RAISE EXCEPTION 'FAIL [3]: %', pg_temp.keys('__oi_o__'); END IF;
  PERFORM pg_temp.sw('drift_check', false);
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [3 aus]'; END IF;
  PERFORM pg_temp.sw('drift_check', true);
  DELETE FROM agent.advisor_plans WHERE domain = 'finance';
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [3 kein Plan]'; END IF;
  RAISE NOTICE 'PASS [3] Plan-Luecken';

  -- [3b] zwei bereitgelegte Fragen zur selben Luecke: nur die neueste steht da
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version, interview_state, plan_md) VALUES ('finance', 'T', 'active', 1, '{"household_basics": {}}', 'p');
  v_q := pg_temp.ask('plan_point', '{"metric_key": "plan_gaps"}');
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM 'plan_gaps:' || v_q THEN RAISE EXCEPTION 'FAIL [3b]: %', pg_temp.keys('__oi_o__'); END IF;
  DELETE FROM agent.advisor_plans WHERE domain = 'finance';

  -- [3c] Spar-Deckung: nur auf Nachfrage der Morgen-Nachricht, Konto als Name, Datum aus der frischen Rechnung (100 da, -200 am Tag t+10)
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__oi_sf__', 'cash', 'EUR', 'active') RETURNING id INTO v_acc2;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_acc2, 100, t - 40, 'other');
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from) VALUES ('__oi_sf_plan__', v_acc2, -200, 'month', t + 10, t + 10);
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('__oi_sf_dep__', 'stocks_depot', 'EUR', 'active', v_acc2);
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id)
  SELECT '__oi_sf_plan__', d.id, 'OISF', 'Welt ETF', q.id FROM finance.recurring_payments q,
         (SELECT id FROM finance.accounts WHERE name = '__oi_sf_dep__') d WHERE q.name = '__oi_sf_plan__';
  v_q := pg_temp.ask('plan_point', jsonb_build_object('metric_key', 'savings_funding:' || v_acc2, 'account_id', v_acc2));
  r := (SELECT e FROM jsonb_array_elements(core.fn_open_items('__oi_o__', NULL, ARRAY['plan_funding:' || v_q])->'items') e WHERE e->>'key' = 'plan_funding:' || v_q);
  IF pg_temp.item('__oi_o__', 'plan_funding:' || v_q) IS NOT NULL OR r IS NULL OR (r->>'prompt_id')::bigint <> v_q OR r->>'name' NOT LIKE '%__oi_sf__%'
     OR r->'text' IS DISTINCT FROM core.fn_ui_tpl('finance.open.plan_funding', jsonb_build_object('date', core.fn_ui_date(t + 10))) THEN RAISE EXCEPTION 'FAIL [3c]: %', r; END IF;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_acc2, 100000, t, 'other');
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(core.fn_open_items('__oi_o__', NULL, ARRAY['plan_funding:' || v_q])->'items') e WHERE e->>'key' = 'plan_funding:' || v_q) THEN
    RAISE EXCEPTION 'FAIL [3c wieder gedeckt]'; END IF;
  RAISE NOTICE 'PASS [3c] Spar-Deckung';

  -- [4] Kontoauszug: ein Eintrag, nur Owner; Tipp = Wortlaut der Erinnerung; zwei Konten = ein Eintrag; Schalter aus -> weg
  v_acc := (finance.fn_create_account(jsonb_build_object('name', 'Nordbank Giro', 'account_type', 'cash', 'currency', 'EUR', 'bank', 'Nordbank'))->>'account_id')::int;
  UPDATE finance.accounts SET opening_balance_date = NULL, last_reconciled_at = NULL, created_at = now() - interval '400 days' WHERE id = v_acc;
  r := pg_temp.item('__oi_o__', 'statements');
  IF r->>'name' IS DISTINCT FROM 'Nordbank Giro' OR r->'subjects' IS DISTINCT FROM jsonb_build_array('statement:' || v_acc) OR r ? 'reply' THEN RAISE EXCEPTION 'FAIL [4]: %', r; END IF;
  IF r->'text'->'params'->'month' IS DISTINCT FROM core.fn_ui_month((date_trunc('month', core.fn_today()) - interval '1 day')::date, true) THEN RAISE EXCEPTION 'FAIL [4 Monat]: %', r; END IF;
  IF pg_temp.keys('__oi_p__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [4 Partner]'; END IF;
  r := core.fn_dispatch_callback('{"data": "open:statements", "chat_id": "7941", "chat_type": "private"}');
  IF r->'reply'->>'text' NOT LIKE 'Kopf %' OR r->'reply'->'buttons'->0->0->>'data' IS DISTINCT FROM 'cron_off:reconcile_accounts' THEN RAISE EXCEPTION 'FAIL [4 Tipp]: %', r; END IF;
  v_acc2 := (finance.fn_create_account(jsonb_build_object('name', 'Suedbank Giro', 'account_type', 'cash', 'currency', 'EUR', 'bank', 'Suedbank'))->>'account_id')::int;
  UPDATE finance.accounts SET opening_balance_date = NULL, last_reconciled_at = NULL, created_at = now() - interval '400 days' WHERE id = v_acc2;
  r := pg_temp.item('__oi_o__', 'statements');
  IF r->'text'->'params'->>'n' IS DISTINCT FROM '2' OR jsonb_array_length(r->'subjects') IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'FAIL [4 zwei]: %', r; END IF;
  PERFORM pg_temp.sw('reconcile_accounts', false);
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [4 aus]'; END IF;
  RAISE NOTICE 'PASS [4] Kontoauszug';

  -- [5] Bank-Auftrag: wer einrichten muss, sieht ihn; Tipp = Liste mit Erledigt-Knopf; erledigt -> weg
  UPDATE finance.accounts SET owner_person_id = '__oi_p__' WHERE id = v_acc2;
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Topf', v_acc2, v_acc, -100, 'month', 5, core.fn_today() + 5, core.fn_today() + 5) RETURNING id INTO v_rp;
  INSERT INTO finance.bank_todos (head_id, event) VALUES (v_rp, 'setup') RETURNING id INTO v_n;
  IF pg_temp.keys('__oi_p__') IS DISTINCT FROM 'bank_todo:' || v_n OR pg_temp.keys('__oi_k__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [5]: %', pg_temp.keys('__oi_p__'); END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', 'open:bank_todo:' || v_n, 'chat_id', '7942', 'chat_type', 'private'));
  IF r->'reply'->>'text' NOT LIKE E'Bei Suedbank:\n\n1. Einrichten Topf %100%\n\nTippe danach.' OR r->'reply'->'buttons'->0->0->>'data' IS DISTINCT FROM format('btodo:%s:%s', v_n, v_n)
     OR r->'reply'->'buttons'->1->0->>'data' IS DISTINCT FROM 'rem:off:remind_bank_todo_person' THEN RAISE EXCEPTION 'FAIL [5 Tipp]: %', r; END IF;
  -- der Satz nennt auch den Rhythmus; der Owner sieht am fremden Auftrag den Namen, am eigenen nicht
  r := pg_temp.item('__oi_p__', 'bank_todo:' || v_n);
  IF r->'text'->>'value' IS DISTINCT FROM 'finance.open.bank_todo_rhythm' OR r->'text'->'params'->'rhythm'->>'value' IS DISTINCT FROM 'finance.bank_todo.rhythm_month' THEN RAISE EXCEPTION 'FAIL [5 Rhythmus]: %', r; END IF;
  IF pg_temp.item('__oi_o__', 'bank_todo:' || v_n)->>'name' NOT LIKE 'Suedbank (%)' THEN RAISE EXCEPTION 'FAIL [5 fremd]: %', pg_temp.item('__oi_o__', 'bank_todo:' || v_n); END IF;
  -- beenden: ohne Rhythmus, sonst laese sich der Satz, als solle man monatlich beenden
  UPDATE finance.bank_todos SET event = 'stop', event_at = now() WHERE id = v_n;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_rp;
  IF pg_temp.item('__oi_p__', 'bank_todo:' || v_n)->'text'->>'value' IS DISTINCT FROM 'finance.open.bank_todo_one' THEN RAISE EXCEPTION 'FAIL [5 beenden]: %', pg_temp.item('__oi_p__', 'bank_todo:' || v_n); END IF;
  UPDATE finance.recurring_payments SET status = 'active' WHERE id = v_rp;
  UPDATE finance.bank_todos SET event = 'setup' WHERE id = v_n;
  UPDATE finance.accounts SET owner_person_id = '__oi_o__' WHERE id = v_acc2;
  IF pg_temp.item('__oi_o__', 'bank_todo:' || v_n)->>'name' IS DISTINCT FROM 'Suedbank' THEN RAISE EXCEPTION 'FAIL [5 eigen]: %', pg_temp.item('__oi_o__', 'bank_todo:' || v_n); END IF;
  UPDATE finance.accounts SET owner_person_id = '__oi_p__' WHERE id = v_acc2;
  PERFORM pg_temp.sw('remind_bank_todo_person', false);
  IF pg_temp.keys('__oi_p__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [5 aus]'; END IF;
  PERFORM pg_temp.sw('remind_bank_todo_person', true);
  UPDATE finance.bank_todos SET status = 'done', closed_at = now() WHERE id = v_n;
  IF pg_temp.keys('__oi_p__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [5 erledigt]'; END IF;
  RAISE NOTICE 'PASS [5] Bank-Auftrag';

  -- [6] Renteninformation
  INSERT INTO finance.pension (name, pension_type) VALUES ('__oi Rente', 'statutory') RETURNING id INTO v_p1;
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM 'pensions' THEN RAISE EXCEPTION 'FAIL [6]: %', pg_temp.keys('__oi_o__'); END IF;
  IF pg_temp.keys('__oi_p__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [6 Partner]: %', pg_temp.keys('__oi_p__'); END IF;
  PERFORM pg_temp.sw('remind_pension_statement', false);
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [6 aus]'; END IF;
  PERFORM pg_temp.sw('remind_pension_statement', true);
  INSERT INTO finance.pension_statements (pension_id, statement_date) VALUES (v_p1, core.fn_today());
  IF pg_temp.keys('__oi_o__') IS DISTINCT FROM '' THEN RAISE EXCEPTION 'FAIL [6 erledigt]: %', pg_temp.keys('__oi_o__'); END IF;
  RAISE NOTICE 'PASS [6] Rente';
END $$;
ROLLBACK;

-- [7] Derselbe fehlende Auszug steht oben in der App einmal: als Eintrag „Im Chat“ statt des Hinweises der Konten-Seite; ohne Eintrag
--     (Erinnerung aus) bleibt der Hinweis der Konten-Seite. Fixture-Haushalt, Girokonto mit Vorschau und altem Auszug.
BEGIN;
\ir ../../util/util_app_household.sql
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
SELECT 'family', 'oi', NULL, 'lazy', 'x', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_agg(jsonb_build_object('person_id', person_id,
         'first_name', split_part(full_name, ' ', 1), 'last_name', 'Beispiel', 'role', role, 'birth_date', CASE role WHEN 'child' THEN '2015-01-01' ELSE '1980-01-01' END)
         || CASE role WHEN 'owner' THEN '{"telegram_user_id": 7951}'::jsonb ELSE '{}'::jsonb END)))
  FROM agent.persons WHERE person_id LIKE 'fxh%' AND role IN ('owner', 'partner', 'child')
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
DO $$
DECLARE b jsonb; v_id int := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'acc_giro_jonas'); v_pid text := 'fxh_jonas';
BEGIN
  INSERT INTO core.package_registry (package, status) VALUES ('core', 'active'), ('finance', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
  INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('reconcile_accounts', 'finance', 'household', true) ON CONFLICT (cron_key) DO UPDATE SET scope = 'household';
  INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'reconcile_accounts', 'true') ON CONFLICT (category, key) DO UPDATE SET value = 'true';
  UPDATE finance.accounts SET last_reconciled_at = core.fn_today() - 60, created_at = now() - interval '200 days', bank = 'Musterbank' WHERE id = v_id;
  UPDATE finance.bank_statements SET period_start = period_start - 90, period_end = period_end - 90 WHERE account_id = v_id;
  DELETE FROM core.app_screens;
  INSERT INTO core.app_screens (screen, package, handler_fn, ord, icon) VALUES ('accounts', 'finance', 'finance.fn_app_screen_accounts', 20, '💳');
  b := core.fn_app_nav(v_pid)->'banners';
  IF NOT b @> '[{"target": {"chat": "statements"}}]' OR b @> '[{"text": {"value": "finance.app.accounts.banner_stale"}}]' THEN RAISE EXCEPTION 'FAIL [7 doppelt]: %', b; END IF;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'reconcile_accounts';
  b := core.fn_app_nav(v_pid)->'banners';
  IF b @> '[{"target": {"chat": "statements"}}]' OR NOT b @> '[{"text": {"value": "finance.app.accounts.banner_stale"}}]' THEN RAISE EXCEPTION 'FAIL [7 ohne Eintrag]: %', b; END IF;
  RAISE NOTICE 'PASS [7] ein Auszug, ein Hinweis';
END $$;
ROLLBACK;
