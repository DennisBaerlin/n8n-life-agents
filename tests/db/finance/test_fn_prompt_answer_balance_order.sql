-- tests/db/finance/test_fn_prompt_answer_balance_order.sql
-- finance.fn_prompt_answer_balance_order: jeder Knopf der Frage zum Dauerauftrag, getippt wie im Chat (core.fn_answer_chat_prompt).
--   Haushaltskonto 1.465,98 im Monat -> 1.550; Girokonto 2.800 - 600 Zahlungen - 400 Alltag.
-- Werte erfunden.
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
-- Plan der Auftraege auf ein Konto: „Betrag ab Tag“, je Glied
CREATE FUNCTION pg_temp.plan(p_acc int) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(format('%s ab %s', trim_scale(-amount), CASE WHEN valid_from < '2021-01-01' THEN 'frueher' ELSE valid_from::text END), ', ' ORDER BY valid_from, id) FROM finance.recurring_payments WHERE target_account_id = p_acc $$;
CREATE FUNCTION pg_temp.notice() RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(format('%s %s %s', direction, trim_scale(new_amount), status), ', ' ORDER BY id) FROM finance.balance_order_notices $$;

DO $$
DECLARE h int; g int; k int; o int; x int; c record; r jsonb; f date := pg_temp.first(); d text := pg_temp.day(pg_temp.first()); v_next date; v_near date; v_dom int; v_id bigint;
BEGIN
  -- (1) Ja: 1.550 ab dem Stichtag, ein Bank-Punkt, Satz statt Frage, ein Knopf; am naechsten Morgen weder Frage noch Bank-Punkt
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400); PERFORM pg_temp.morning();
    v_id := (pg_temp.q()).id;
    r := pg_temp.tap('yes');
    PERFORM pg_temp.eq(r->'edit'->>'append', 'Gut, ich rechne ab ' || d || ' mit 1.550,00 €. Tippe hier, sobald der Dauerauftrag bei Lindenbank geändert ist.', '1 Satz');
    PERFORM pg_temp.eq(format('%s %s %s', r->>'then', r->'edit'->>'mode', r ? 'owner_notice'), 'none replace f', '1 Antwort');
    PERFORM pg_temp.eq((SELECT format('%s %s', jsonb_array_length(r->'edit'->'buttons'), r->'edit'->'buttons'->0->0->>'text') || ' ' || (r->'edit'->'buttons'->0->0->>'data' = format('btodo:%s:%s', t.id, t.id)) || ' ' || t.event FROM finance.bank_todos t WHERE t.status = 'open'),
                       '1 Bei Lindenbank erledigt true change', '1 Knopf');
    PERFORM pg_temp.eq(pg_temp.plan(h), '1400 ab frueher, 1550 ab ' || f, '1 Plan');
    PERFORM pg_temp.eq(pg_temp.notice() || ' ' || (SELECT answered_by FROM finance.balance_order_notices), 'up 1550 taken __bo_o__', '1 Merker');
    PERFORM pg_temp.eq(pg_temp.morning(), NULL, '1 naechster Morgen');
    PERFORM pg_temp.eq(finance.fn_bank_todo_morning('{"person_id": "__bo_o__", "chat_id": "7711", "role": "owner"}', CURRENT_DATE + 1)::text, '[]', '1 kein Bank-Punkt am Morgen');
    PERFORM pg_temp.eq(core.fn_answer_chat_prompt(jsonb_build_object('data', format('q:%s:yes', v_id), 'chat_id', '7711', 'chat_type', 'private'))->>'reason', 'outdated', '1 zweiter Tipp');
    PERFORM pg_temp.eq(pg_temp.plan(h), '1400 ab frueher, 1550 ab ' || f, '1 einmal geschrieben');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (1b) laeuft laut Angabe schon bei der Bank, gebucht ist noch nichts: derselbe Knopf
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.pay(g, 'Ausgleich', -1400, 1, h); UPDATE finance.recurring_payments SET executed_by = 'bank' WHERE id = o;
    PERFORM pg_temp.morning();
    r := pg_temp.tap('yes');
    PERFORM pg_temp.eq(r->'edit'->>'append', 'Gut, ich rechne ab ' || d || ' mit 1.550,00 €. Tippe hier, sobald der Dauerauftrag bei Lindenbank geändert ist.', '1b Satz');
    PERFORM pg_temp.eq(format('%s %s', r->'edit'->'buttons'->0->0->>'text', (SELECT string_agg(event, ',') FROM finance.bank_todos WHERE status = 'open')), 'Bei Lindenbank erledigt change', '1b Knopf');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  -- (1c) nach der Frage kommt ein Nebenjob dazu, mit ihm reichen 1.250. Schon an der dritten Ausfuehrung (ihr Fenster reicht bis zum Ersten danach): Das Ja wird
  --      abgelehnt, sonst kaeme bald die Gegenfrage. Erst dahinter: Es gilt
  FOR c IN SELECT * FROM (VALUES (1, '1400 ab frueher'), (2, '1400 ab frueher'), (3, '1400 ab frueher'), (4, '1400 ab frueher, 1550 ab ' || f)) v(months, want) LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400); PERFORM pg_temp.morning(); x := pg_temp.pay(h, 'Nebenjob', 300);
      UPDATE finance.recurring_payments SET first_payment_date = (f + make_interval(months => c.months))::date, valid_from = (f + make_interval(months => c.months))::date WHERE id = x;
      r := pg_temp.tap('yes');
      PERFORM pg_temp.eq(pg_temp.plan(h), c.want, format('1c Ja, Nebenjob nach %s Monaten', c.months));
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (1d) zwei Auftraege, zweimal derselbe neue Betrag: das Ja zum ersten sperrt die Frage zum zweiten nicht.
  --      1.815,98 - 1.050 = 765,98 -> 1.200 auf 800; ohne den Kurs (250) 1.565,98 - 800 = 765,98 -> 1.050 auf 800
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(6000); UPDATE finance.accounts SET everyday_monthly = 0 WHERE id = h;
    PERFORM pg_temp.pay(h, 'Zusatz', -50); x := pg_temp.pay(h, 'Kurs', -250); o := pg_temp.ord(g, h, 1200); k := pg_temp.ord(g, h, 1050, 5);
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto down 800 #1', '1d erste Frage'); PERFORM pg_temp.tap('yes');
    DELETE FROM finance.recurring_payments WHERE id = x; PERFORM pg_temp.later(1);
    PERFORM pg_temp.eq(finance.fn_balance_order_findings()->'items'->0->>'order_root_id', k::text, '1d der andere Auftrag');
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto down 800 #1', '1d zweite Frage'); PERFORM pg_temp.tap('yes');
    PERFORM pg_temp.eq(pg_temp.notice(), 'down 800 taken, down 800 taken', '1d Merker');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (1e) neben dem grossen laufen ein befristeter Auftrag ueber 20 und ein befristeter Eingang von 20: 1.515,98 - 40 = 1.475,98. „So gerechnet“ zeigt beide,
  --      geaendert wird nur der grosse
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(); k := pg_temp.ord(g, h, 20); o := pg_temp.ord(g, h, 1400); x := pg_temp.pay(h, 'Kindergeld', 20, 15);
    UPDATE finance.recurring_payments SET valid_to = (f + interval '2 years')::date WHERE id IN (k, x);
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto up 1500 #1', '1e Frage');
    PERFORM pg_temp.tap('calc');
    PERFORM pg_temp.eq((SELECT string_agg(l->'params'->>'name', ', ' ORDER BY l->'params'->>'name') FROM jsonb_array_elements((pg_temp.q()).card->'lines') l WHERE l->>'key' = 'finance.balance_order.line_row' AND l->'params'->>'name' IN ('Ausgleich', 'Kindergeld')),
                       'Ausgleich, Kindergeld', '1e Zeilen');
    PERFORM pg_temp.eq((replace(core.fn_render_prompt((pg_temp.q()).id)->'picture'->>'caption', chr(160), ' ') LIKE '%Davon kommen 40,00 € schon an, für den Rest und 50,00 € Puffer reichen aufgerundet 1.500,00 €.%')::text, 'true', '1e So gerechnet');
    PERFORM pg_temp.tap('yes');
    PERFORM pg_temp.eq(pg_temp.plan(h) || ' ' || pg_temp.notice(), '20 ab frueher, 1400 ab frueher, 1500 ab ' || f || ' up 1500 taken', '1e Plan');
    PERFORM pg_temp.eq((SELECT string_agg(format('%s %s', t.event, t.head_id IN (SELECT finance.fn_recurring_lineage(o))), ',') FROM finance.bank_todos t WHERE t.status = 'open'), 'change t', '1e Bank-Punkt');
    PERFORM pg_temp.eq(pg_temp.morning(), NULL, '1e naechster Morgen');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (2) der naechste Termin ist zu nah (weniger als drei Tage), noch offen oder schon gebucht: er behaelt den alten Betrag, das Ja gilt ab dem danach
  v_near := (SELECT min(x1::date) FROM generate_series(CURRENT_DATE, CURRENT_DATE + 2, interval '1 day') x1 WHERE extract(day FROM x1) <= 28 OR extract(day FROM x1 + interval '1 day') = 1);
  v_dom := CASE WHEN extract(day FROM v_near) <= 28 THEN extract(day FROM v_near) ELSE -1 END;
  v_next := CASE WHEN v_dom = -1 THEN (date_trunc('month', v_near) + interval '2 months')::date - 1 ELSE (v_near + interval '1 month')::date END;
  FOR c IN SELECT * FROM (VALUES (false), (true)) v(booked) LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400, v_dom);
      IF c.booked THEN
        PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', o, 'due_date', v_near, 'amount', 1400, 'transaction_date', CURRENT_DATE));
      END IF;
      PERFORM pg_temp.morning();
      PERFORM pg_temp.eq(split_part(pg_temp.tap('yes')->'edit'->>'append', ' mit ', 1), 'Gut, ich rechne ab ' || pg_temp.day(v_next), format('2 Satz %s', c.booked));
      PERFORM pg_temp.eq((SELECT format('%s %s', -(SELECT amount FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(o)) AND valid_from <= v_near AND (valid_to IS NULL OR valid_to > v_near)),
                                 -(SELECT amount FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(o)) AND valid_from <= v_next AND (valid_to IS NULL OR valid_to > v_next)))),
                         '1400.00 1550.00', format('2 Plan %s', c.booked));
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (3) „fehlt“, Ja: genau ein neuer Auftrag am Monatsersten; der Name traegt eine Nummer, wenn es ihn schon gibt
  FOR c IN SELECT * FROM (VALUES (false, 'Ausgleich Haushaltskonto'), (true, 'Ausgleich Haushaltskonto 2')) v(twin, want) LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(2900);
      IF c.twin THEN PERFORM pg_temp.pay(g, 'Ausgleich Haushaltskonto', -1); END IF;
      PERFORM pg_temp.morning();
      r := pg_temp.tap('yes');
      PERFORM pg_temp.eq(r->'edit'->>'append', 'Gut, ich rechne ab ' || d || ' mit 1.550,00 €. Tippe hier, sobald der Dauerauftrag bei Lindenbank eingerichtet ist.', '3 Satz');
      PERFORM pg_temp.eq((SELECT string_agg(format('%s|%s|%s|%s|%s|%s', name, trim_scale(amount), account_id = g, schedule_day_of_month, first_payment_date, executed_by), ',') FROM finance.recurring_payments WHERE target_account_id = h),
                         c.want || '|-1550|t|1|' || f || '|', '3 Auftrag');
      PERFORM pg_temp.eq((SELECT string_agg(event, ',') FROM finance.bank_todos WHERE status = 'open') || ' ' || pg_temp.notice(), 'setup new 1550 taken', '3 Punkt und Merker');
      PERFORM pg_temp.eq(pg_temp.morning(), NULL, '3 danach still, auch zur Quelle');
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  -- ohne Bank heisst es „bei der Bank“, auch am Knopf
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(2800, 'Girokonto', NULL); o := pg_temp.ord(g, h, 1400); PERFORM pg_temp.morning();
    r := pg_temp.tap('yes');
    PERFORM pg_temp.eq(split_part(r->'edit'->>'append', '. Tippe ', 2) || ' ' || (r->'edit'->'buttons'->0->0->>'text'), 'hier, sobald der Dauerauftrag bei der Bank geändert ist. Bei der Bank erledigt', '3 ohne Bank');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (4) Nein: nichts geschrieben, kein Knopf, nie wieder; gilt auch, wenn der Betrag inzwischen ein anderer ist
  FOR c IN SELECT * FROM (VALUES (true, false, 'Der Dauerauftrag bleibt, wie er ist. Zu diesem Betrag frage ich nicht noch einmal.', 'Haushaltskonto up 1650 #1'),
                                 (false, false, 'Gut, kein Dauerauftrag. Für dieses Konto frage ich nicht noch einmal.', NULL),
                                 (true, true, 'Der Dauerauftrag bleibt, wie er ist. Zu diesem Betrag frage ich nicht noch einmal.', 'Haushaltskonto up 1650 #1')) v(has, moved, want, later) LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(3500); IF c.has THEN o := pg_temp.ord(g, h, 1400); END IF;
      PERFORM pg_temp.morning();
      IF c.moved THEN PERFORM pg_temp.pay(h, 'Kita', -100); END IF;
      r := pg_temp.tap('no');
      PERFORM pg_temp.eq(r->'edit'->>'append', c.want, '4 Satz');
      PERFORM pg_temp.eq(format('%s %s %s', r->'edit' ? 'buttons', (SELECT count(*) FROM finance.bank_todos), pg_temp.plan(h)), 'f 0 ' || COALESCE(CASE WHEN c.has THEN '1400 ab frueher' END, ''), '4 nichts geschrieben');
      PERFORM pg_temp.later(40);
      IF NOT c.moved THEN PERFORM pg_temp.eq(pg_temp.morning(), NULL, '4 still'); PERFORM pg_temp.pay(h, 'Kita', -100); END IF;
      PERFORM pg_temp.eq(pg_temp.morning(), c.later, '4 neuer Betrag');
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (5) „So gerechnet“: Folgefrage derselben Meldung mit Ja und Nein, die vorige Karte ist beantwortet; ihr Ja wirkt wie das der ersten
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400); PERFORM pg_temp.morning(); v_id := (pg_temp.q()).id;
    r := pg_temp.tap('calc');
    PERFORM pg_temp.eq(format('%s %s', r->>'then', r->'edit' ? 'append'), 'next f', '5 Antwort');
    PERFORM pg_temp.eq((SELECT format('%s %s %s %s %s', q.status, q.payload->>'view', q.payload->>'asked_from' = v_id::text, q.payload ? 'prepared', (SELECT string_agg(y->>'key', ',') FROM jsonb_array_elements(q.options) y)) FROM pg_temp.q() q),
                       'open calc t f yes,no', '5 Folgefrage');
    PERFORM pg_temp.eq((SELECT status || ' ' || answer_key FROM agent.chat_prompts WHERE id = v_id), 'answered calc', '5 vorige');
    PERFORM pg_temp.tap('yes');
    PERFORM pg_temp.eq(pg_temp.plan(h) || ' ' || pg_temp.notice(), '1400 ab frueher, 1550 ab ' || f || ' up 1550 taken', '5 Ja');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (6) Betrag geaendert oder schon erledigt, bevor Ja kommt: abgelehnt, Frage zu, nichts geschrieben; die neue kommt am naechsten Morgen
  FOR c IN SELECT * FROM (VALUES (-100, 'Haushaltskonto up 1650 #1'), (150, NULL)) v(amount, want) LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(3500); o := pg_temp.ord(g, h, 1400); PERFORM pg_temp.morning(); v_id := (pg_temp.q()).id;
      PERFORM pg_temp.pay(h, 'Anderes', c.amount, 2);
      r := pg_temp.tap('yes');
      PERFORM pg_temp.eq((r->>'reason') || ': ' || (r->>'toast'), 'stale: Die nächsten Zahlungen passen nicht mehr zu diesem Vorschlag. Passt der Dauerauftrag noch nicht, frage ich neu.', '6 Ablehnung');
      PERFORM pg_temp.eq((SELECT status FROM agent.chat_prompts WHERE id = v_id) || ' ' || pg_temp.plan(h) || ' ' || (SELECT count(*) FROM finance.bank_todos), 'superseded 1400 ab frueher 0', '6 nichts geschrieben');
      PERFORM pg_temp.later(1);
      PERFORM pg_temp.eq(pg_temp.morning(), c.want, '6 naechster Morgen');
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (7) Partner: Ja am eigenen Quellkonto, der Owner erfaehrt es; fremdes Quell- oder Zielkonto und Kinder: abgelehnt, nichts geschrieben
  FOR c IN SELECT * FROM (VALUES ('Jonas Muster', 'Haushaltskonto', 'Jonas hat den Dauerauftrag auf das Haushaltskonto bestätigt: Ab ' || d || ' rechne ich mit 1.550,00 €.'),
                                 ('', 'Reisekasse', 'Jemand aus dem Haushalt hat den Dauerauftrag auf das Konto Reisekasse bestätigt: Ab ' || d || ' rechne ich mit 1.550,00 €.')) v(who, acct, want) LOOP
    BEGIN
      UPDATE agent.persons SET full_name = c.who WHERE person_id = '__bo_p__';
      h := pg_temp.haus(c.acct); g := pg_temp.giro(2800, 'Girokonto', 'Lindenbank', '__bo_p__'); o := pg_temp.ord(g, h, 1400); PERFORM pg_temp.morning('__bo_p__');
      r := pg_temp.tap('yes', '7712');
      PERFORM pg_temp.eq(r->>'owner_notice', c.want, '7 Owner erfaehrt es');
      PERFORM pg_temp.eq(pg_temp.plan(h), '1400 ab frueher, 1550 ab ' || f, '7 Plan');
      PERFORM pg_temp.eq(finance.fn_bank_todo_morning('{"person_id": "__bo_o__", "chat_id": "7711", "role": "owner"}', CURRENT_DATE + 1)::text, '[]', '7 Owner am Morgen');
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  FOR c IN SELECT * FROM (VALUES ('__bo_o__', NULL, '7712', true), (NULL, NULL, '7712', true), ('__bo_p__', '__bo_o__', '7712', true), ('__bo_p__', '__bo_k__', '7712', true), ('__bo_k__', NULL, '7713', true),
                                 (NULL, NULL, '7712', false), ('__bo_p__', '__bo_o__', '7712', false), ('__bo_k__', '__bo_k__', '7713', NULL)) v(src, target, chat, has) LOOP
    BEGIN
      h := pg_temp.haus('Haushaltskonto', 'Musterbank', c.target); g := pg_temp.giro(2800, 'Girokonto', 'Lindenbank', c.src); IF c.has IS NOT FALSE THEN o := pg_temp.ord(g, h, 1400); END IF;
      PERFORM pg_temp.morning(finance.fn_balance_order_recipient(g, h));
      -- die Frage liegt im falschen Chat
      UPDATE agent.chat_prompts SET chat_id = c.chat, person_id = CASE c.chat WHEN '7712' THEN '__bo_p__' ELSE '__bo_k__' END WHERE kind = 'balance_order';
      r := pg_temp.tap('yes', c.chat);
      PERFORM pg_temp.eq(COALESCE(r->>'reason', 'ok'), CASE WHEN c.has IS FALSE AND c.target IS NULL THEN 'ok' ELSE 'not_allowed' END, format('7 %s -> %s im Chat %s, Auftrag %s', c.src, c.target, c.chat, c.has));
      IF r->>'reason' = 'not_allowed' THEN PERFORM pg_temp.eq(format('%s %s', pg_temp.notice() LIKE '% asked', (SELECT count(*) FROM finance.bank_todos)), 't 0', '7 nichts geschrieben'); END IF;
      IF c.chat = '7713' THEN PERFORM pg_temp.eq(pg_temp.tap('no', c.chat)->>'reason', 'not_allowed', '7 Kind, Nein'); END IF;
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (8) zwei Konten, eine Quelle: 2.800 - 600 - 400 - 1.550 - 400 = -150. Beim zweiten Ja kommt erst die Karte mit dem Betrag, dann gilt es; ebenso nach dem
  --     Umweg ueber „So gerechnet“, das den Betrag nicht zeigt
  FOR c IN SELECT * FROM (VALUES (false), (true)) v(calc) LOOP
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(); k := pg_temp.acc('Kinderkasse', 'Musterbank'); PERFORM pg_temp.pay(k, 'Kita', -350);
    INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in, created_at)
    VALUES (k, CURRENT_DATE - 40, CURRENT_DATE - 10, 0, 0, 'EUR', 1, 1, 0, 0, now() - interval '3 days');
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto new 1550 #1, Kinderkasse new 400 #1', '8 beide');
    PERFORM pg_temp.eq(pg_temp.tap('yes')->>'then', 'none', '8 erstes Ja (Kinderkasse)');
    PERFORM pg_temp.eq(pg_temp.plan(k), '400 ab ' || f, '8 Kinderkasse');
    IF c.calc THEN PERFORM pg_temp.eq(pg_temp.tap('calc')->>'then', 'next', '8 Rechnung'); END IF;
    r := pg_temp.tap('yes');
    PERFORM pg_temp.eq(format('%s %s %s', r->>'then', pg_temp.plan(h), (pg_temp.q()).payload->'item'->>'source_short'), 'next  150.00', '8 erst die Karte');
    PERFORM pg_temp.eq(replace(core.fn_render_prompt((pg_temp.q()).id)->'picture'->'data'->>'warn', chr(160), ' '), 'Vom Girokonto gehen dann jeden Monat 150,00 € mehr ab, als regelmäßig ankommen.', '8 gelber Streifen');
    PERFORM pg_temp.eq(pg_temp.tap('yes')->>'then' || ' ' || pg_temp.plan(h), 'none 1550 ab ' || f, '8 zweites Ja');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (9) Kontowahl: keine Quelle reicht; waehlen, anderes Konto, waehlen, Ja: genau ein Auftrag vom zuletzt gewaehlten, eine Merkzeile, „Nein, keinen“ bleibt
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(2500); x := pg_temp.giro(2400, 'Zweitkonto', 'Ahornbank'); PERFORM pg_temp.morning();
    PERFORM pg_temp.eq((SELECT string_agg(y->>'key', ',') FROM jsonb_array_elements((pg_temp.q()).options) y), format('src_%s,src_%s,no', g, x), '9 Wahl');
    PERFORM pg_temp.eq(pg_temp.tap('src_' || g)->>'then', 'next', '9 gewaehlt');
    PERFORM pg_temp.eq((SELECT format('%s %s %s', (q.payload->'item'->>'source_account_id')::int = g, q.payload->'item'->>'source_short', (SELECT string_agg(y->>'key', ',') FROM jsonb_array_elements(q.options) y)) FROM pg_temp.q() q), 't 50.00 yes,no,other,calc', '9 Karte');
    PERFORM pg_temp.tap('other');
    PERFORM pg_temp.eq((SELECT string_agg(y->>'key', ',') FROM jsonb_array_elements((pg_temp.q()).options) y), format('src_%s,no', x), '9 ohne das gezeigte');
    PERFORM pg_temp.eq(pg_temp.tap('src_' || g)->>'reason', 'unknown_option', '9 nicht angeboten');
    PERFORM pg_temp.tap('src_' || x);
    r := pg_temp.tap('yes');
    PERFORM pg_temp.eq(split_part(r->'edit'->>'append', 'Tippe ', 2), 'hier, sobald der Dauerauftrag bei Ahornbank eingerichtet ist.', '9 Bank der Wahl');
    PERFORM pg_temp.eq((SELECT format('%s %s', count(*), bool_and(account_id = x)) FROM finance.recurring_payments WHERE target_account_id = h) || ' ' || pg_temp.notice(), '1 t new 1550 taken', '9 genau einer');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  -- das gewaehlte Konto ist inzwischen geschlossen: statt des Schreibens wieder die Wahl
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(2500); x := pg_temp.giro(2400, 'Zweitkonto'); PERFORM pg_temp.morning(); PERFORM pg_temp.tap('src_' || g);
    UPDATE finance.accounts SET status = 'closed' WHERE id = g;
    r := pg_temp.tap('yes');
    PERFORM pg_temp.eq(format('%s %s %s', r->>'then', COALESCE(pg_temp.plan(h), '-'), (SELECT string_agg(y->>'key', ',') FROM jsonb_array_elements((pg_temp.q()).options) y)), 'next - src_' || x || ',no', '9 Quelle weg');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (10) das Schreiben scheitert: nichts bleibt zurueck, die Frage bleibt tippbar
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400); PERFORM pg_temp.morning();
    ALTER TABLE finance.bank_todos ADD CONSTRAINT bo_boom CHECK (head_id < 0) NOT VALID;
    PERFORM pg_temp.eq(pg_temp.tap('yes')->>'reason', 'set_failed', '10 gescheitert');
    PERFORM pg_temp.eq(pg_temp.plan(h) || ' ' || pg_temp.notice() || ' ' || ((pg_temp.q()).id IS NOT NULL), '1400 ab frueher up 1550 asked true', '10 nichts geschrieben');
    ALTER TABLE finance.bank_todos DROP CONSTRAINT bo_boom;
    PERFORM pg_temp.eq(pg_temp.tap('yes')->>'ok' || ' ' || pg_temp.notice(), 'true up 1550 taken', '10 zweiter Versuch');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  RAISE NOTICE 'PASS fn_prompt_answer_balance_order [Ja, naher Termin, fehlt, Nein, So gerechnet, veraltet, Partner und Kind, eine Quelle fuer zwei, Kontowahl, Fehler]';
END $$;
ROLLBACK;
