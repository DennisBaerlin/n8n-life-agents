-- tests/db/finance/test_fn_interest_morning.sql
-- Zinsen in der Morgen-Nachricht: finance.fn_interest_morning legt die Frage bereit und meldet sie, finance.fn_open_items zeigt sie,
-- finance.fn_prompt_answer_interest beantwortet sie ueber den echten Tipp-Weg core.fn_answer_chat_prompt. Von Hand gerechnet:
-- 12.000 EUR zu 2,4 % sind 288 EUR im Jahr, 24,00 EUR je Monat (30E/360, vom 1. bis zum 1.); mit doppelter Einlage 48,00 EUR; die zweite
-- Periode nach gebuchten 24,00 EUR: 12.024 * 0,024 / 12 = 24,05 EUR. Werte erfunden, BEGIN..ROLLBACK.
BEGIN;
UPDATE finance.accounts SET status = 'closed' WHERE status = 'active';
DELETE FROM agent.chat_prompts; DELETE FROM core.notification_state; DELETE FROM agent.reminder_pause; DELETE FROM agent.thinking_lease; DELETE FROM agent.hitl_pending;
INSERT INTO core.package_registry (package, status) VALUES ('core', 'active'), ('finance', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__im_o__', 'Olli Muster', 'owner'), ('__im_p__', 'Petra Muster', 'partner') ON CONFLICT (person_id) DO NOTHING;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'im', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__im_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7971,'language','de','as_of','2026-01-01'),
    jsonb_build_object('person_id','__im_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7972,'language','de','as_of','2026-01-01')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_interest', 'finance', 'household', TRUE) ON CONFLICT (cron_key) DO UPDATE SET scope = 'household', default_enabled = TRUE;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_interest', 'true'), ('core', 'general', 'morning_retry_minutes', '30'),
  ('core', 'general', 'morning_note_quiet_days', '7') ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('interest', 'finance.fn_prompt_answer_interest', 'finance', 'supersede') ON CONFLICT (kind) DO NOTHING;

INSERT INTO core.ui_languages (code, name, locale, date_pattern, ord) VALUES ('de', 'Deutsch', 'de-DE', 'DD.MM.YYYY', 1) ON CONFLICT (code) DO UPDATE SET date_pattern = excluded.date_pattern;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.open.interest', 'de', '{amount} offen', 'finance'), ('finance.interest.ask', 'de', '{amount} auf {account} bis {period_end}, gutgeschrieben {value_date}', 'finance'),
  ('finance.interest.append_other', 'de', 'schreib {amount} auf {account}', 'finance'), ('finance.interest.append_book', 'de', '{amount} eingetragen', 'finance')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE TEMP TABLE l (latches jsonb) ON COMMIT DROP;
CREATE FUNCTION pg_temp.due(p_pid text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r jsonb;
BEGIN
  r := finance.fn_morning_due(jsonb_build_object('person_id', p_pid, 'chat_id', core.fn_person_chat_id(p_pid)::text, 'role', (SELECT role FROM agent.persons WHERE person_id = p_pid)));
  INSERT INTO pg_temp.l SELECT e->'latches' FROM jsonb_array_elements(r) e WHERE e ? 'latches';
  IF r::text LIKE '%"error"%' THEN RAISE EXCEPTION 'FAIL Quelle wirft: %', r; END IF;
  RETURN COALESCE((SELECT string_agg(e->>'key', ',' ORDER BY o) FROM jsonb_array_elements(r) WITH ORDINALITY x(e, o) WHERE e->>'key' LIKE 'interest:%'), '');
END; $f$;
CREATE FUNCTION pg_temp.done(p_sent boolean DEFAULT TRUE) RETURNS void LANGUAGE sql AS $f$
  SELECT core.fn_morning_done(jsonb_build_object('sent', p_sent, 'latches', latches)) FROM pg_temp.l;
  DELETE FROM pg_temp.l;
$f$;
CREATE FUNCTION pg_temp.tap(p_id bigint, p_key text, p_chat text DEFAULT '7971') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_answer_chat_prompt(jsonb_build_object('data', 'q:' || p_id || ':' || p_key, 'chat_id', p_chat, 'chat_type', 'private'));
$f$;
CREATE FUNCTION pg_temp.is(p_got text, p_want text, p_what text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: % statt %', p_what, p_got, p_want; END IF; END; $f$;
CREATE FUNCTION pg_temp.item(p_pid text) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE r jsonb := core.fn_open_items(p_pid);
BEGIN
  IF (r->>'failed')::boolean THEN RAISE EXCEPTION 'FAIL fn_open_items failed: %', r; END IF;
  RETURN (SELECT e FROM jsonb_array_elements(r->'items') e WHERE e->>'key' LIKE 'interest:%');
END; $f$;
CREATE FUNCTION pg_temp.booked(p_acct int) RETURNS text LANGUAGE sql AS $f$
  SELECT COALESCE(string_agg(amount::text, ',' ORDER BY interest_period_end), '') FROM finance.transactions WHERE account_id = p_acct AND category = 'interest';
$f$;

DO $$
DECLARE
  m0 date := date_trunc('month', core.fn_today())::date; m1 date; m2 date;
  v_a int; v_b int; v_c int; v_key text; v_key2 text; q bigint; q2 bigint; r jsonb; v_txt text;
BEGIN
  m1 := (m0 - interval '1 month')::date; m2 := (m0 - interval '2 months')::date;
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), '', '[0] nichts faellig');
  v_a := (finance.fn_create_account('{"name":"Musterbank Tagesgeld","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 12000, m2, 'other');
  INSERT INTO finance.account_interest_rates (account_id, annual_rate, schedule_interval, schedule_unit, schedule_day_of_month, day_count_convention, auto_post, valid_from)
  VALUES (v_a, 2.4, 1, 'month', 1, '30E/360', false, m2);
  v_key := 'interest:' || v_a || ':' || to_char(m1, 'YYYYMMDD'); v_key2 := 'interest:' || v_a || ':' || to_char(m0, 'YYYYMMDD');

  -- [1] nur der Owner, nur die aelteste Periode; ohne Senden wieder dran, gesendet erst nach sieben Tagen
  PERFORM pg_temp.is(pg_temp.due('__im_p__'), '', '[1] Partner');
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), v_key, '[1] aelteste Periode');
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), '', '[1] schon unterwegs');
  PERFORM pg_temp.done(false);
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), v_key, '[1] Senden gescheitert');
  PERFORM pg_temp.done();
  UPDATE core.notification_state SET last_fired_at = now() - interval '6 days' WHERE source = 'finance:interest';
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), '', '[1] nach sechs Tagen');
  UPDATE core.notification_state SET last_fired_at = now() - interval '7 days' WHERE source = 'finance:interest';
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), v_key, '[1] nach sieben Tagen');
  PERFORM pg_temp.done();
  SELECT count(*), max(id) INTO v_c, q FROM agent.chat_prompts WHERE kind = 'interest' AND status IN ('open', 'queued');
  PERFORM pg_temp.is(v_c::text, '1', '[1] genau eine Frage');

  -- [2] Eintrag und Frage nennen Konto, Betrag und Zeitraum; der Partner sieht nichts
  r := pg_temp.item('__im_o__');
  PERFORM pg_temp.is(r->>'key', v_key, '[2] Eintrag'); PERFORM pg_temp.is(r->>'prompt_id', q::text, '[2] seine Frage');
  PERFORM pg_temp.is(r->>'name', finance.fn_account_label_of(v_a), '[2] Name');
  v_txt := core.fn_ui_render_values(r->'text', 'de') #>> '{}';
  IF v_txt IS NULL OR v_txt NOT LIKE '%24,00%' THEN RAISE EXCEPTION 'FAIL [2 Betrag]: %', v_txt; END IF;
  IF pg_temp.item('__im_p__') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [2 Partner sieht Zinsen]'; END IF;
  r := core.fn_render_prompt(q); v_txt := r::text;
  IF v_txt NOT LIKE '%24,00%' OR v_txt NOT LIKE '%Musterbank Tagesgeld%' OR v_txt NOT LIKE '%' || to_char(m1, 'DD.MM.YYYY') || '%'
     OR v_txt NOT LIKE '%q:' || q || ':book%' OR v_txt NOT LIKE '%q:' || q || ':other%' OR v_txt NOT LIKE '%q:' || q || ':skip%' THEN RAISE EXCEPTION 'FAIL [2 Frage]: %', v_txt; END IF;

  -- [3] Anderer Betrag: nichts gebucht, die Frage bleibt; der Hinweis sagt, was zu schreiben ist
  r := pg_temp.tap(q, 'other');
  IF (r->>'ok')::boolean IS NOT TRUE OR COALESCE(r->'edit'->>'append', '') NOT LIKE '%Musterbank Tagesgeld%' THEN RAISE EXCEPTION 'FAIL [3 anderer Betrag]: %', r; END IF;
  PERFORM pg_temp.is(pg_temp.booked(v_a), '', '[3] nichts gebucht');
  PERFORM pg_temp.is(pg_temp.item('__im_o__')->>'key', v_key, '[3] wartet weiter');

  -- [4] Einlage nachgetragen: der Tipp bucht nicht den alten Betrag, sondern fragt mit dem neuen (24.000 EUR -> 48,00 EUR)
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 12000, m2, 'other');
  r := pg_temp.tap(q, 'book');
  PERFORM pg_temp.is(pg_temp.booked(v_a), '', '[4] alter Betrag nicht gebucht');
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'next' OR r->'edit'->>'append' IS NULL THEN RAISE EXCEPTION 'FAIL [4 Antwort]: %', r; END IF;
  SELECT max(id) INTO q2 FROM agent.chat_prompts WHERE kind = 'interest' AND status = 'open';
  IF q2 IS NULL OR q2 = q OR core.fn_render_prompt(q2)::text NOT LIKE '%48,00%' THEN RAISE EXCEPTION 'FAIL [4 neue Frage]: % %', q2, core.fn_render_prompt(q2); END IF;
  -- die neue Frage geht mit demselben Tipp hinaus und nur einmal
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', (SELECT c.chat_id FROM agent.chat_prompts c WHERE c.id = q2), 'replied', false));
  IF (r->>'send')::boolean IS NOT TRUE OR (r->>'prompt_id')::bigint IS DISTINCT FROM q2 THEN RAISE EXCEPTION 'FAIL [4 neue Frage gesendet]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', (SELECT c.chat_id FROM agent.chat_prompts c WHERE c.id = q2), 'replied', false));
  IF (r->>'send')::boolean THEN RAISE EXCEPTION 'FAIL [4 zweimal gesendet]: %', r; END IF;
  -- [5] wieder storniert, erneut gefragt, dann gebucht: genau einmal, auch bei zweitem Tipp
  DELETE FROM finance.transactions WHERE id = (SELECT max(id) FROM finance.transactions WHERE account_id = v_a);
  r := pg_temp.tap(q2, 'book');
  SELECT max(id) INTO q FROM agent.chat_prompts WHERE kind = 'interest' AND status = 'open';
  UPDATE agent.chat_prompts SET sent_at = now() - interval '5 days', created_at = now() - interval '5 days' WHERE id = q;
  r := pg_temp.tap(q, 'book');
  IF (r->>'ok')::boolean IS NOT TRUE OR r->'edit'->>'append' NOT LIKE '%24,00%' THEN RAISE EXCEPTION 'FAIL [5 gebucht]: %', r; END IF;
  PERFORM pg_temp.is(pg_temp.booked(v_a), '24.00', '[5] einmal gebucht');
  PERFORM pg_temp.is((SELECT transaction_date::text FROM finance.transactions WHERE account_id = v_a AND category = 'interest'), m1::text, '[5] Tag der Gutschrift');
  PERFORM pg_temp.is(pg_temp.tap(q, 'book')->>'reason', 'outdated', '[5] zweiter Tipp');
  PERFORM pg_temp.is(pg_temp.booked(v_a), '24.00', '[5] bleibt bei einmal');

  -- [6] die naechste Periode rechnet mit der gebuchten; im Chat selbst gebucht -> alte Frage erledigt sich
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), v_key2, '[6] naechste Periode'); PERFORM pg_temp.done();
  SELECT max(id) INTO q FROM agent.chat_prompts WHERE kind = 'interest';
  IF core.fn_render_prompt(q)::text NOT LIKE '%24,05%' THEN RAISE EXCEPTION 'FAIL [6 Zinseszins]: %', core.fn_render_prompt(q); END IF;
  r := finance.fn_book_interest_occurrence(jsonb_build_object('account_id', v_a, 'value_date', m0, 'period_end', m0, 'amount', 25));
  IF pg_temp.item('__im_o__') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [6 Eintrag nach Buchung im Chat]'; END IF;
  r := pg_temp.tap(q, 'book');
  PERFORM pg_temp.is(r->>'reason', 'gone', '[6] Tipp nach Buchung im Chat');
  PERFORM pg_temp.is(pg_temp.booked(v_a), '24.00,25.00', '[6] nicht doppelt');
  PERFORM pg_temp.is((SELECT status FROM agent.chat_prompts WHERE id = q), 'superseded', '[6] Frage zu');
  -- [7] die Buchung wieder storniert: die Zinsen sind wieder offen
  DELETE FROM finance.transactions WHERE account_id = v_a AND interest_period_end = m0;
  DELETE FROM core.notification_state WHERE source = 'finance:interest';
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), v_key2, '[7] nach Storno'); PERFORM pg_temp.done();
  SELECT max(id) INTO q FROM agent.chat_prompts WHERE kind = 'interest';
  -- [8] nie eintragen: nichts gebucht, kommt nicht wieder
  r := pg_temp.tap(q, 'skip');
  IF (r->>'ok')::boolean IS NOT TRUE OR r->'edit'->>'append' IS NULL THEN RAISE EXCEPTION 'FAIL [8 nie]: %', r; END IF;
  DELETE FROM core.notification_state WHERE source = 'finance:interest';
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), '', '[8] kommt nicht wieder'); PERFORM pg_temp.is(pg_temp.booked(v_a), '24.00', '[8] nichts gebucht');

  -- [9] selbst buchende Konten fragt niemand; ausgeschaltet kommt nichts und der Eintrag verschwindet
  v_b := (finance.fn_create_account('{"name":"Automatik","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_b, 12000, m1, 'other');
  INSERT INTO finance.account_interest_rates (account_id, annual_rate, schedule_interval, schedule_unit, schedule_day_of_month, day_count_convention, auto_post, valid_from)
  VALUES (v_b, 2.4, 1, 'month', 1, '30E/360', true, m1);
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), '', '[9] bucht selbst');
  UPDATE finance.account_interest_rates SET auto_post = false WHERE account_id = v_b;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'remind_interest';
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), '', '[9] ausgeschaltet');
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'remind_interest';
  PERFORM pg_temp.is(pg_temp.due('__im_o__'), 'interest:' || v_b || ':' || to_char(m0, 'YYYYMMDD'), '[9] eingeschaltet'); PERFORM pg_temp.done();
  SELECT max(id) INTO q FROM agent.chat_prompts WHERE kind = 'interest';
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'remind_interest';
  IF pg_temp.item('__im_o__') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [9 Eintrag trotz aus]'; END IF;
  -- [10] ein fremder Chat bucht nichts
  r := pg_temp.tap(q, 'book', '7972');
  PERFORM pg_temp.is(r->>'reason', 'not_yours', '[10] fremder Chat'); PERFORM pg_temp.is(pg_temp.booked(v_b), '', '[10] nichts gebucht');
END $$;
ROLLBACK;
