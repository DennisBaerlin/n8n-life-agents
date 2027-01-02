-- tests/db/finance/test_prop_balance_order_chain.sql
-- Eigenschafts-Test, zweiter Teil: ueber Betraege, Tage und Richtungen gilt nach jedem Ja genau der genannte Betrag, und der Fund ist weg; ein Nein aendert keine Zahl.
-- Erster Teil, die ganze Kette: Auszug -> am Tag danach die Frage in der Morgen-Nachricht (core.fn_morning_claim) -> Ja -> geaenderter Dauerauftrag,
--   Satz, Bank-Knopf -> Tipp -> Punkt erledigt -> danach still. Und: bringt der naechste Auszug noch den alten Betrag, bleibt der Plan, mit und ohne IBAN.
--   1.465,98 im Monat, es kommen 1.400 an: 1.550. Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'bo', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__bo_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7711,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__bo_p__','first_name','Jonas','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7712,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__bo_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2012-01-01','telegram_user_id',7713,'language','de','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__bo_o__', 'Olli Muster', 'owner'), ('__bo_p__', 'Jonas Muster', 'partner'), ('__bo_k__', 'Kim Muster', 'child')
ON CONFLICT (person_id) DO NOTHING;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('balance_order', 'finance.fn_prompt_answer_balance_order', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;
UPDATE finance.accounts SET status = 'closed';
DELETE FROM agent.chat_prompts; DELETE FROM finance.bank_todos;
INSERT INTO core.package_registry (package, version, status) VALUES ('finance', '0.1.0', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_balance_order', 'finance', 'household', TRUE), ('remind_account_short', 'finance', 'household', TRUE), ('remind_bank_todo', 'finance', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_balance_order', 'true'), ('finance', 'cron_enable', 'remind_account_short', 'false'), ('finance', 'cron_enable', 'remind_bank_todo', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('account_short', 'finance.fn_prompt_answer_account_short', 'finance', 'supersede'), ('card_bill', 'finance.fn_prompt_answer_card_bill', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;
DELETE FROM agent.handoff_tasks; DELETE FROM agent.advisor_plans; DELETE FROM agent.tg_updates; DELETE FROM agent.thinking_lease; DELETE FROM agent.hitl_pending;
DELETE FROM core.proactive_budget; DELETE FROM core.notification_state; DELETE FROM core.app_screens; DELETE FROM core.advisors;
UPDATE agent.guide_onboarding_state SET status = 'completed', status_changed_at = now() - interval '90 days';
UPDATE core.package_registry SET status = 'inactive' WHERE package NOT IN ('core', 'finance');
INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24'), ('core', 'general', 'morning_quiet_minutes', '30'), ('core', 'general', 'morning_retry_minutes', '30'),
  ('core', 'general', 'proactive_daily_max', '2'), ('core', 'general', 'proactive_age_days', '3'), ('core', 'runtime', 'update_keep_days', '2')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed) VALUES ('open', 'core.fn_handle_open_cb', 'core', TRUE, TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE, app_allowed = TRUE;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.card.before', 'de', 'Vorher', 'finance'), ('finance.card.after', 'de', 'Nachher', 'finance'), ('core.list.stamp', 'de', 'Stand {date}', 'core'), ('core.list.show_text', 'de', 'Als Text zeigen', 'core'),
  ('core.list.picture_of', 'de', 'Bild {i} von {n}', 'core'), ('core.reminders.btn_off', 'de', '🔕 Solche Erinnerungen abschalten', 'core'), ('core.reminders.card_footer', 'de', 'Abschalten: /reminders', 'core'),
  ('core.fmt.on_last_day', 'de', 'am Monatsende', 'core'), ('core.fmt.day_month', 'de', '{day}. {month}', 'core'), ('core.fmt.day_month_year', 'de', '{day}. {month} {year}', 'core'),
  ('core.fmt.month_1', 'de', 'Januar', 'core'), ('core.fmt.month_2', 'de', 'Februar', 'core'), ('core.fmt.month_3', 'de', 'März', 'core'), ('core.fmt.month_4', 'de', 'April', 'core'),
  ('core.fmt.month_5', 'de', 'Mai', 'core'), ('core.fmt.month_6', 'de', 'Juni', 'core'), ('core.fmt.month_7', 'de', 'Juli', 'core'), ('core.fmt.month_8', 'de', 'August', 'core'),
  ('core.fmt.month_9', 'de', 'September', 'core'), ('core.fmt.month_10', 'de', 'Oktober', 'core'), ('core.fmt.month_11', 'de', 'November', 'core'), ('core.fmt.month_12', 'de', 'Dezember', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.balance_order.title_short', 'de', 'Dauerauftrag reicht nicht', 'finance'),
  ('finance.balance_order.title_tight', 'de', 'Dauerauftrag ist knapp', 'finance'),
  ('finance.balance_order.title_high', 'de', 'Dauerauftrag ist zu hoch', 'finance'),
  ('finance.balance_order.title_missing', 'de', 'Dauerauftrag fehlt', 'finance'),
  ('finance.balance_order.title_calc', 'de', 'Regelmäßige Zahlungen', 'finance'),
  ('finance.card.from_account', 'de', 'von {account}', 'finance'),
  ('finance.card.to_account', 'de', 'auf {account}', 'finance'),
  ('finance.card.amount', 'de', 'Betrag', 'finance'),
  ('finance.label.effective_from', 'de', 'Gilt ab', 'finance'),
  ('finance.card.when', 'de', 'Wann', 'finance'),
  ('finance.card.every_month_day', 'de', 'am {day}. jedes Monats', 'finance'),
  ('finance.balance_order.where_bank', 'de', 'bei {bank}', 'finance'),
  ('finance.balance_order.where_unknown', 'de', 'bei der Bank', 'finance'),
  ('finance.balance_order.out_konto', 'de', 'Vom {account}', 'finance'),
  ('finance.balance_order.out_account', 'de', 'Vom Konto {account}', 'finance'),
  ('finance.balance_order.on_konto', 'de', 'Auf dem {account}', 'finance'),
  ('finance.balance_order.on_account', 'de', 'Auf dem Konto {account}', 'finance'),
  ('finance.balance_order.onto_konto', 'de', 'auf das {account}', 'finance'),
  ('finance.balance_order.onto_account', 'de', 'auf das Konto {account}', 'finance'),
  ('finance.balance_order.hint_change', 'de', 'Ändere den Dauerauftrag {where} selbst.', 'finance'),
  ('finance.balance_order.hint_setup', 'de', 'Richte den Dauerauftrag {where} selbst ein.', 'finance'),
  ('finance.balance_order.warn', 'de', '{out} gehen dann jeden Monat {amount} mehr ab, als regelmäßig ankommen.', 'finance'),
  ('finance.balance_order.ask', 'de', '{reason} {ask}', 'finance'),
  ('finance.balance_order.reason_short', 'de', 'Der Dauerauftrag zum Ausgleich reicht nicht mehr: {out} gehen jeden Monat {outflow} ab, das sind {gap} mehr, als ankommen.', 'finance'),
  ('finance.balance_order.reason_tight', 'de', 'Der Dauerauftrag zum Ausgleich ist knapp: {on} bleiben jeden Monat nur {left} Puffer, geplant sind {buffer}.', 'finance'),
  ('finance.balance_order.reason_short_soon', 'de', 'Der Dauerauftrag zum Ausgleich reicht nicht mehr. {amount} reichen bald für die regelmäßigen Zahlungen, bis dahin kann noch Geld fehlen.', 'finance'),
  ('finance.balance_order.reason_tight_soon', 'de', 'Der Dauerauftrag zum Ausgleich ist knapp. {amount} reichen bald für die regelmäßigen Zahlungen, bis dahin kann noch Geld fehlen.', 'finance'),
  ('finance.balance_order.reason_missing_soon', 'de', 'Zum Ausgleich fehlt ein Dauerauftrag. {amount} reichen bald für die regelmäßigen Zahlungen, bis dahin kann noch Geld fehlen.', 'finance'),
  ('finance.balance_order.title_calc_from', 'de', 'Regelmäßige Zahlungen ab {day}', 'finance'),
  ('finance.balance_order.reason_high', 'de', 'Der Dauerauftrag zum Ausgleich ist zu hoch: {out} gehen jeden Monat {outflow} ab, es kommen {inflow} an.', 'finance'),
  ('finance.balance_order.reason_high_cause', 'de', 'Der Dauerauftrag zum Ausgleich ist bald zu hoch: Ab {month} fällt „{name}“ mit {amount} im Monat weg.', 'finance'),
  ('finance.balance_order.reason_missing', 'de', 'Zum Ausgleich fehlt ein Dauerauftrag: {out} gehen jeden Monat {outflow} ab, es kommt aber weniger an.', 'finance'),
  ('finance.balance_order.reason_missing_tight', 'de', 'Zum Ausgleich fehlt ein Dauerauftrag: {on} bleiben jeden Monat nur {left} Puffer, geplant sind {buffer}.', 'finance'),
  ('finance.balance_order.ask_change', 'de', 'Änderst du ihn selbst {where}?', 'finance'),
  ('finance.balance_order.ask_setup', 'de', 'Richtest du ihn selbst {where} ein?', 'finance'),
  ('finance.balance_order.ask_account', 'de', 'Von welchem Konto soll das Geld kommen?', 'finance'),
  ('finance.balance_order.calc_all', 'de', 'Dazu kommen {buffer} Puffer, aufgerundet auf volle {step} sind das {amount}.', 'finance'),
  ('finance.balance_order.calc_rest', 'de', 'Davon kommen {have} schon an, für den Rest und {buffer} Puffer reichen aufgerundet {amount}.', 'finance'),
  ('finance.balance_order.calc_ask_change', 'de', 'Änderst du den Dauerauftrag selbst {where}?', 'finance'),
  ('finance.balance_order.calc_ask_setup', 'de', 'Richtest du den Dauerauftrag selbst {where} ein?', 'finance'),
  ('finance.balance_order.total', 'de', 'insgesamt im Monat', 'finance'),
  ('finance.balance_order.per_year', 'de', '{amount} im Jahr', 'finance'),
  ('finance.balance_order.everyday', 'de', 'Alltag', 'finance'),
  ('finance.balance_order.section_income', 'de', 'KOMMT SCHON AN', 'finance'),
  ('finance.card.line_from', 'de', 'Von: {account}', 'finance'),
  ('finance.card.line_from_bank', 'de', 'Von: {account} ({bank})', 'finance'),
  ('finance.card.line_to', 'de', 'Auf: {account}', 'finance'),
  ('finance.card.line_to_bank', 'de', 'Auf: {account} ({bank})', 'finance'),
  ('finance.card.line_amount_change', 'de', 'Betrag: vorher {before}, nachher {after}', 'finance'),
  ('finance.card.line_amount', 'de', 'Betrag: {amount}', 'finance'),
  ('finance.card.line_effective', 'de', 'Gilt ab: {date}', 'finance'),
  ('finance.card.line_when', 'de', 'Wann: {when}', 'finance'),
  ('finance.balance_order.line_row', 'de', '{name}: {month} im Monat, {year} im Jahr', 'finance'),
  ('finance.balance_order.line_total', 'de', 'Insgesamt: {amount} im Monat', 'finance'),
  ('finance.balance_order.line_income', 'de', 'Kommt schon an:', 'finance'),
  ('finance.balance_order.btn_yes', 'de', 'Ja, mache ich', 'finance'),
  ('finance.balance_order.btn_yes_done', 'de', 'Bestätigt', 'finance'),
  ('finance.balance_order.btn_keep', 'de', 'Nein, so lassen', 'finance'),
  ('finance.balance_order.btn_keep_done', 'de', 'Dauerauftrag bleibt', 'finance'),
  ('finance.balance_order.btn_none', 'de', 'Nein, keinen', 'finance'),
  ('finance.balance_order.btn_none_done', 'de', 'Kein Dauerauftrag', 'finance'),
  ('finance.balance_order.btn_calc', 'de', 'So gerechnet', 'finance'),
  ('finance.balance_order.btn_calc_done', 'de', 'Rechnung gezeigt', 'finance'),
  ('finance.balance_order.btn_other', 'de', 'Anderes Konto', 'finance'),
  ('finance.balance_order.btn_other_done', 'de', 'Kontowahl gezeigt', 'finance'),
  ('finance.balance_order.order_name', 'de', 'Ausgleich {account}', 'finance'),
  ('finance.balance_order.append_yes', 'de', 'Gut, ich rechne ab {day} mit {amount}.', 'finance'),
  ('finance.balance_order.append_tap_change', 'de', 'Tippe hier, sobald der Dauerauftrag {where} geändert ist.', 'finance'),
  ('finance.balance_order.append_tap_setup', 'de', 'Tippe hier, sobald der Dauerauftrag {where} eingerichtet ist.', 'finance'),
  ('finance.balance_order.append_keep', 'de', 'Der Dauerauftrag bleibt, wie er ist. Zu diesem Betrag frage ich nicht noch einmal.', 'finance'),
  ('finance.balance_order.append_none', 'de', 'Gut, kein Dauerauftrag. Für dieses Konto frage ich nicht noch einmal.', 'finance'),
  ('finance.balance_order.toast_outdated', 'de', 'Die nächsten Zahlungen passen nicht mehr zu diesem Vorschlag. Passt der Dauerauftrag noch nicht, frage ich neu.', 'finance'),
  ('finance.balance_order.owner_notice', 'de', '{member} hat den Dauerauftrag {onto} bestätigt: Ab {day} rechne ich mit {amount}.', 'finance'),
  ('finance.balance_order.owner_notice_anon', 'de', 'Jemand aus dem Haushalt hat den Dauerauftrag {onto} bestätigt: Ab {day} rechne ich mit {amount}.', 'finance'),
  ('finance.open.balance_order_change', 'de', 'Dauerauftrag auf {amount} ändern?', 'finance'),
  ('finance.open.balance_order_setup', 'de', 'Dauerauftrag über {amount} einrichten?', 'finance'),
  ('finance.open.btn_balance_order', 'de', 'Dauerauftrag prüfen', 'finance'),
  ('finance.open.btn_balance_order_done', 'de', 'Die Frage zum Dauerauftrag kommt gleich.', 'finance')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.bank_todo.btn_done', 'de', 'Bei {bank} erledigt', 'finance'), ('finance.bank_todo.btn_done_generic', 'de', 'Bei der Bank erledigt', 'finance'), ('core.toast.owner_only', 'de', 'Nur Owner', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
CREATE FUNCTION pg_temp.acc(p_name text, p_bank text DEFAULT NULL, p_person text DEFAULT NULL) RETURNS int LANGUAGE sql AS $$
  INSERT INTO finance.accounts (name, account_type, currency, status, owner_person_id, bank) VALUES (p_name, 'cash', 'EUR', 'active', p_person, p_bank) RETURNING id $$;
CREATE FUNCTION pg_temp.pay(p_acc int, p_name text, p_amount numeric, p_dom int DEFAULT 1, p_target int DEFAULT NULL, p_n int DEFAULT 1, p_unit text DEFAULT 'month') RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int;
BEGIN
  v_id := finance.fn_add_recurring_payment(p_acc, p_amount, p_name, p_n::smallint, p_unit::finance.schedule_unit, p_dom::smallint, make_date(2020, 1, abs(p_dom)), '2020-01-01', NULL, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = p_target WHERE id = v_id AND p_target IS NOT NULL;
  RETURN v_id;
END $$;
-- Ausgabenkonto mit 1.465,98 im Monat und einem Auszug ohne Eingaenge, der nicht heute kam
CREATE FUNCTION pg_temp.haus(p_name text DEFAULT 'Haushaltskonto', p_bank text DEFAULT 'Musterbank', p_person text DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE h int := pg_temp.acc(p_name, p_bank, p_person);
BEGIN
  PERFORM pg_temp.pay(h, 'Miete', -1180), pg_temp.pay(h, 'Strom', -96, 5), pg_temp.pay(h, 'Kfz-Versicherung', -1020, 10, NULL, 1, 'year'),
          pg_temp.pay(h, 'Sportverein', -39.90, 15), pg_temp.pay(h, 'Internet', -39.10, 20), pg_temp.pay(h, 'Beispiel-Streaming', -14.99, 12), pg_temp.pay(h, 'Musik-Abo', -10.99, 28);
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in, created_at)
  VALUES (h, CURRENT_DATE - 40, CURRENT_DATE - 10, 0, 0, 'EUR', 1, 1, 0, 0, now() - interval '3 days');
  RETURN h;
END $$;
-- Quelle mit p_in Gehalt, 600 Zahlungen und 400 festgelegtem Alltag: von 2.800 bleiben nach 1.550 noch 250
CREATE FUNCTION pg_temp.giro(p_in numeric DEFAULT 2800, p_name text DEFAULT 'Girokonto', p_bank text DEFAULT 'Lindenbank', p_person text DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE g int := pg_temp.acc(p_name, p_bank, p_person);
BEGIN
  PERFORM pg_temp.pay(g, 'Gehalt', p_in, 27), pg_temp.pay(g, 'Ausgaben', -600, 3);
  UPDATE finance.accounts SET everyday_monthly = 400 WHERE id = g;
  RETURN g;
END $$;
-- laeuft schon: einmal gebucht, also bei der Bank eingerichtet
CREATE FUNCTION pg_temp.ord(p_from int, p_to int, p_amount numeric, p_dom int DEFAULT 1) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int := pg_temp.pay(p_from, 'Ausgleich', -p_amount, p_dom, p_to);
BEGIN
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
  VALUES (p_from, -p_amount, CURRENT_DATE - 40, 'transfer', v_id, CURRENT_DATE - 40, gen_random_uuid());
  RETURN v_id;
END $$;
-- naechster Monatserster ab heute + 3
CREATE FUNCTION pg_temp.first() RETURNS date LANGUAGE sql AS $$ SELECT (date_trunc('month', CURRENT_DATE + 2) + interval '1 month')::date $$;
-- „1. Februar“ wie auf der Karte
CREATE FUNCTION pg_temp.day(p_day date) RETURNS text LANGUAGE sql AS $$
  SELECT extract(day FROM p_day)::int || '. ' || (ARRAY['Januar', 'Februar', 'März', 'April', 'Mai', 'Juni', 'Juli', 'August', 'September', 'Oktober', 'November', 'Dezember'])[extract(month FROM p_day)::int]
         || CASE WHEN extract(year FROM p_day) <> extract(year FROM CURRENT_DATE) THEN ' ' || extract(year FROM p_day)::int ELSE '' END $$;
-- Morgen-Teil einer Person, danach gesendet; je Frage „Konto Richtung Betrag #Zaehler“
CREATE FUNCTION pg_temp.morning(p_pid text DEFAULT '__bo_o__', p_sent boolean DEFAULT TRUE) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r jsonb; l record;
BEGIN
  r := finance.fn_balance_order_morning(jsonb_build_object('person_id', p_pid, 'chat_id', core.fn_person_chat_id(p_pid)::text, 'role', (SELECT role FROM agent.persons WHERE person_id = p_pid)));
  PERFORM core.fn_morning_done(jsonb_build_object('sent', p_sent, 'latches', e->'latches')) FROM jsonb_array_elements(r) e;
  RETURN (SELECT string_agg(format('%s %s %s #%s', a.name, n.direction, trim_scale(n.new_amount), n.ask_count), ', ' ORDER BY o)
            FROM jsonb_array_elements(r) WITH ORDINALITY x(e, o) JOIN finance.balance_order_notices n ON 'balance_order:' || n.id = e->>'key' JOIN finance.accounts a ON a.id = n.account_id);
END $$;
-- p_n Tage sind vergangen
CREATE FUNCTION pg_temp.later(p_n int) RETURNS void LANGUAGE sql AS $$
  UPDATE finance.balance_order_notices SET asked_at = asked_at - make_interval(days => p_n), told_on = told_on - p_n, answered_at = answered_at - make_interval(days => p_n);
  UPDATE agent.chat_prompts SET created_at = created_at - make_interval(days => p_n), sent_at = sent_at - make_interval(days => p_n) $$;
CREATE FUNCTION pg_temp.sw(p_key text, p_on boolean) RETURNS void LANGUAGE sql AS $$ UPDATE core.config SET value = p_on::text WHERE category = 'cron_enable' AND key = p_key $$;
-- lebende Frage im Chat einer Person
CREATE FUNCTION pg_temp.q(p_chat text DEFAULT '7711') RETURNS agent.chat_prompts LANGUAGE sql AS $$
  SELECT c FROM agent.chat_prompts c WHERE c.chat_id = p_chat AND c.kind = 'balance_order' AND c.status IN ('open', 'queued') ORDER BY c.id DESC LIMIT 1 $$;
-- Tipp auf die lebende Frage, wie ihn der Dispatcher bekommt
CREATE FUNCTION pg_temp.tap(p_key text, p_chat text DEFAULT '7711') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_id bigint := (pg_temp.q(p_chat)).id;
BEGIN
  UPDATE agent.chat_prompts SET status = 'open', sent_at = now(), message_id = id WHERE id = v_id;
  RETURN replace(core.fn_answer_chat_prompt(jsonb_build_object('data', format('q:%s:%s', v_id, p_key), 'chat_id', p_chat, 'chat_type', 'private'))::text, chr(160), ' ')::jsonb;
END $$;
CREATE FUNCTION pg_temp.eq(p_got text, p_want text, p_what text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: % statt %', p_what, replace(p_got, E'\n', ' ¶ '), replace(p_want, E'\n', ' ¶ '); END IF; END $$;
CREATE FUNCTION pg_temp.back() RETURNS void LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback'; END $$;
-- p_n Tage spaeter; was die eine Morgen-Nachricht dann an den Owner enthaelt (abgeschickt)
CREATE FUNCTION pg_temp.day_after(p_n int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  PERFORM pg_temp.later(p_n);
  UPDATE finance.bank_statements SET created_at = created_at - make_interval(days => p_n);
  UPDATE finance.bank_todos SET created_at = created_at - make_interval(days => p_n), event_at = event_at - make_interval(days => p_n), first_sent_at = first_sent_at - make_interval(days => p_n);
  DELETE FROM core.notification_state WHERE source = 'morning';
  r := core.fn_morning_claim();
  IF r->'errors' <> '[]' THEN RAISE EXCEPTION 'FAIL Morgen-Nachricht: %', r->'errors'; END IF;
  PERFORM core.fn_morning_done(jsonb_build_object('sent', true, 'latches', e->'latches')) FROM jsonb_array_elements(r->'items') e;
  RETURN (SELECT string_agg(COALESCE(regexp_replace(e->>'key', ':.*', ''), replace(e->'message'->>'text', chr(160), ' ')), ', ') FROM jsonb_array_elements(r->'items') e);
END $$;
-- Auszug des Vormonats: alle Zahlungen wie geplant, dazu p_in vom eigenen Girokonto, mit oder ohne dessen IBAN
CREATE FUNCTION pg_temp.statement(h int, p_in numeric, p_iban boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE ps date := (date_trunc('month', CURRENT_DATE) - interval '1 month')::date; s jsonb; v jsonb;
BEGIN
  PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', h, 'confirmed_balance', 1000, 'reconciliation_date', ps - 1));
  SELECT jsonb_build_object('account_name', 'Haushaltskonto', 'currency', 'EUR', 'period_start', ps, 'period_end', date_trunc('month', CURRENT_DATE)::date - 1,
           'opening_balance', 1000, 'closing_balance', 1000 + sum(l.amount), 'lines', jsonb_agg(jsonb_strip_nulls(jsonb_build_object('date', l.d, 'amount', l.amount, 'counterparty', l.name, 'counterparty_iban', l.iban)) ORDER BY l.d))
    INTO s
    FROM (SELECT ps + r.schedule_day_of_month - 1 AS d, r.amount, r.name, NULL AS iban FROM finance.recurring_payments r
           WHERE r.account_id = h AND (r.schedule_unit = 'month' OR extract(month FROM ps) = 1)
          UNION ALL SELECT ps, p_in, 'Ausgleich', CASE WHEN p_iban THEN 'DE25000000000000000004' END) l;
  v := finance.fn_statement_prepare(s);
  v := finance.fn_apply_bank_statement(s || jsonb_build_object('fingerprint', v->>'fingerprint'));
  IF (v->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL Auszug: %', v; END IF;
END $$;

DO $$
DECLARE h int; g int; o int; r jsonb; v_iban boolean; f date := pg_temp.first(); v_old date := (date_trunc('month', CURRENT_DATE) - interval '1 month')::date;
BEGIN
  FOREACH v_iban IN ARRAY ARRAY[true, false] LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400);
      DELETE FROM finance.bank_statements; DELETE FROM finance.transactions WHERE recurring_payment_id <> o;
      UPDATE finance.transactions SET transaction_date = v_old - 31, recurring_due_date = v_old - 31 WHERE recurring_payment_id = o;
      UPDATE finance.accounts SET account_number = 'DE25000000000000000004' WHERE id = g;
      PERFORM pg_temp.statement(h, 1400, v_iban);
      PERFORM pg_temp.eq(pg_temp.day_after(0), NULL, 'Tag des Auszugs');
      PERFORM pg_temp.eq(pg_temp.day_after(1), 'balance_order', 'Tag danach');
      r := pg_temp.tap('yes');
      PERFORM pg_temp.eq(r->'edit'->>'append', 'Gut, ich rechne ab ' || pg_temp.day(f) || ' mit 1.550,00 €. Tippe hier, sobald der Dauerauftrag bei Lindenbank geändert ist.', 'Satz');
      PERFORM pg_temp.eq((SELECT string_agg(format('%s %s', trim_scale(-amount), valid_to), ', ' ORDER BY valid_from) FROM finance.recurring_payments WHERE target_account_id = h), '1400 ' || f || ', 1550 ', 'Plan');
      PERFORM pg_temp.eq(pg_temp.day_after(1), NULL, 'Morgen nach dem Ja');
      PERFORM pg_temp.eq(finance.fn_handle_bank_todo_cb(jsonb_build_object('data', r->'edit'->'buttons'->0->0->>'data', 'chat_id', '7711', 'chat_type', 'private'))->>'ok', 'true', 'Bank-Knopf');
      PERFORM pg_temp.eq((SELECT string_agg(status, ',') FROM finance.bank_todos WHERE head_id IN (SELECT finance.fn_recurring_lineage(o))), 'done', 'Punkt erledigt');
      PERFORM pg_temp.eq(pg_temp.day_after(1), NULL, 'Morgen nach dem Knopf');
      PERFORM pg_temp.eq(pg_temp.day_after(30), NULL, 'einen Monat spaeter');

      -- der neue Betrag galt schon im Vormonat, die Bank hat aber noch 1.400 ueberwiesen
      DELETE FROM finance.reconciliations; DELETE FROM finance.bank_statements; DELETE FROM finance.recurring_payment_skips; DELETE FROM finance.transactions WHERE transaction_date >= v_old;
      UPDATE finance.accounts SET last_reconciled_at = NULL, last_reconciled_balance = NULL WHERE id = h;
      UPDATE finance.recurring_payments SET valid_to = v_old WHERE id = o;
      UPDATE finance.recurring_payments SET valid_from = v_old WHERE predecessor_id = o;
      PERFORM pg_temp.statement(h, 1400, v_iban);
      PERFORM pg_temp.eq((SELECT string_agg(trim_scale(-amount)::text, ', ' ORDER BY valid_from) FROM finance.recurring_payments WHERE target_account_id = h), '1400, 1550', format('Plan nach altem Betrag, IBAN %s', v_iban));
      PERFORM pg_temp.eq(pg_temp.day_after(1), NULL, format('keine neue Frage, IBAN %s', v_iban));
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
END $$;

-- Der Bot hat den Auftrag selbst angelegt, „eingerichtet“ wurde nie getippt, er lief trotzdem. Spaeter reicht er nicht mehr (1.565,98 + 50 -> 1.650):
-- Nach dem Ja ist der Bank-Knopf da, der Punkt steht unter „Was ist offen?“, und nur der neue Knopf schliesst ihn.
CREATE FUNCTION pg_temp.bank_tap(p_data text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(x->>'reason', x->>'ok') FROM finance.fn_handle_bank_todo_cb(jsonb_build_object('data', p_data, 'chat_id', '7711', 'chat_type', 'private')) x $$;
CREATE FUNCTION pg_temp.open_bank() RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(i->>'key', ',') FROM jsonb_array_elements(core.fn_open_items('__bo_o__')->'items') i WHERE i->>'key' LIKE 'bank\_todo:%' $$;
DO $$
DECLARE h int; g int; o int; r jsonb; v_setup text; v_change text; v_id int; f date := pg_temp.first(); v_ran date := (pg_temp.first() - interval '2 months')::date;
BEGIN
  h := pg_temp.haus(); g := pg_temp.giro(3500);
  PERFORM pg_temp.eq(pg_temp.day_after(1), 'balance_order', 'fehlt: Frage');
  r := pg_temp.tap('yes'); v_setup := r->'edit'->'buttons'->0->0->>'data';
  PERFORM pg_temp.eq(split_part(r->'edit'->>'append', 'Tippe ', 2), 'hier, sobald der Dauerauftrag bei Lindenbank eingerichtet ist.', 'angelegt');
  SELECT id INTO o FROM finance.recurring_payments WHERE target_account_id = h;

  -- zwei Monate spaeter: am Ersten lief er, ein Auszug hat ihn gebucht
  UPDATE finance.recurring_payments SET first_payment_date = v_ran, valid_from = v_ran, created_at = created_at - interval '2 months' WHERE id = o;
  PERFORM pg_temp.eq(finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', o, 'due_date', v_ran, 'amount', 1550, 'transaction_date', v_ran))->>'ok', 'true', 'gelaufen');
  PERFORM pg_temp.eq(pg_temp.day_after(60), NULL, 'nach dem Lauf still');
  PERFORM pg_temp.eq(pg_temp.open_bank(), NULL, 'nach dem Lauf nichts offen');
  PERFORM pg_temp.pay(h, 'Kita', -100);
  PERFORM pg_temp.eq(pg_temp.day_after(1), 'balance_order', 'reicht nicht: Frage');
  r := pg_temp.tap('yes'); v_change := r->'edit'->'buttons'->0->0->>'data';
  PERFORM pg_temp.eq(r->'edit'->>'append', 'Gut, ich rechne ab ' || pg_temp.day(f) || ' mit 1.650,00 €. Tippe hier, sobald der Dauerauftrag bei Lindenbank geändert ist.', 'Satz nach dem zweiten Ja');
  SELECT id INTO v_id FROM finance.bank_todos WHERE status = 'open';
  PERFORM pg_temp.eq((r->'edit'->'buttons'->0->0->>'text') || ' ' || v_change, format('Bei Lindenbank erledigt btodo:%1$s:%1$s', v_id), 'Knopf');
  PERFORM pg_temp.eq(pg_temp.open_bank(), 'bank_todo:' || v_id, 'steht unter „Was ist offen?“');
  r := core.fn_open_items('__bo_o__', 'bank_todo:' || v_id)->'items'->0->'reply'->'picture'->'data'->'body'->0->'change';
  PERFORM pg_temp.eq(replace(concat_ws(' -> ', r->'before'->>'value', r->'after'->>'value'), chr(160), ' '), '1.550,00 € -> 1.650,00 €', 'Karte der Nachfrage');
  PERFORM pg_temp.eq(pg_temp.bank_tap(v_setup) || ' ' || pg_temp.open_bank(), 'nothing_open bank_todo:' || v_id, 'der alte Knopf erledigt die Aenderung nicht');
  PERFORM pg_temp.eq(pg_temp.bank_tap(v_change), 'true', 'Tipp');
  PERFORM pg_temp.eq(pg_temp.open_bank(), NULL, 'danach nichts offen');
  PERFORM pg_temp.back();
EXCEPTION WHEN SQLSTATE 'RS001' THEN RAISE NOTICE 'PASS nie abgehakt, gelaufen, geaendert';
END $$;

-- alter Betrag (NULL = kein Auftrag) gegen Tag und Antwort: fn_balance_order_need liest vorher und nachher
DO $$
DECLARE c record; h int; g int; o int; v_id int; f jsonb; n0 jsonb; n1 jsonb; r jsonb; v_cases int := 0;
BEGIN
  FOR c IN SELECT * FROM unnest(ARRAY[50, 1000, 1450, 1500, 1600, 2000, NULL]) amount CROSS JOIN unnest(ARRAY[1, 15, 28, -1]) dom CROSS JOIN unnest(ARRAY['yes', 'no']) key LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(6000); UPDATE finance.accounts SET everyday_monthly = 0 WHERE id = h;
      IF c.amount IS NOT NULL THEN o := pg_temp.ord(g, h, c.amount, c.dom); END IF;
      f := finance.fn_balance_order_findings(CURRENT_DATE, h)->'items'->0;
      PERFORM pg_temp.eq(f->>'new_amount' || ' ' || (f->>'direction'), '1550 ' || CASE WHEN c.amount IS NULL THEN 'new' WHEN c.amount > 1550 THEN 'down' ELSE 'up' END, format('Fund %s %s', c.amount, c.dom));
      n0 := finance.fn_balance_order_need(h, (f->>'on_date')::date);
      INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id, ask_count)
      VALUES (h, f->>'direction', 1550, g, '__bo_o__', 1) RETURNING id INTO v_id;
      r := finance.fn_prompt_answer_balance_order(jsonb_build_object('prompt', jsonb_build_object('id', 1, 'kind', 'balance_order', 'payload', jsonb_build_object('notice_id', v_id, 'item', f)), 'key', c.key, 'chat_id', '7711', 'lang', 'de'));
      PERFORM pg_temp.eq(r->>'ok', 'true', format('Antwort %s %s %s', c.amount, c.dom, c.key));
      n1 := finance.fn_balance_order_need(h, (f->>'on_date')::date);
      PERFORM pg_temp.eq(trim_scale((n1->>'order_total')::numeric)::text, CASE WHEN c.key = 'yes' THEN '1550' ELSE trim_scale((n0->>'order_total')::numeric)::text END, format('Auftraege %s %s %s', c.amount, c.dom, c.key));
      PERFORM pg_temp.eq((n1 - ARRAY['orders', 'order_total'])::text, (n0 - ARRAY['orders', 'order_total'])::text, format('sonst nichts %s %s %s', c.amount, c.dom, c.key));
      PERFORM pg_temp.eq(jsonb_array_length(finance.fn_balance_order_findings(CURRENT_DATE, h)->'items')::text, CASE c.key WHEN 'yes' THEN '0' ELSE '1' END, format('Fund danach %s %s %s', c.amount, c.dom, c.key));
      PERFORM pg_temp.eq(jsonb_array_length(finance.fn_balance_order_changes()->'items')::text, '0', format('fragt nicht wieder %s %s %s', c.amount, c.dom, c.key));
      v_cases := v_cases + 1;
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  PERFORM pg_temp.eq(v_cases::text, '56', 'Faelle');
  RAISE NOTICE 'PASS prop_balance_order_chain';
END $$;
ROLLBACK;
