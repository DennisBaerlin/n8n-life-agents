-- tests/db/finance/test_fn_price_gap_morning.sql
-- Fehlende Kurse in der Morgen-Nachricht, der ganze Weg: finance.fn_price_gap_morning meldet, core.fn_open_items zeigt, der Tipp (core.fn_handle_open_cb)
-- startet die Suche, finance.fn_price_search_result macht aus dem Treffer eine Frage, der Tipp darauf (core.fn_answer_chat_prompt) stellt die
-- Kursquelle um. Der Netz-Teil (Yahoo, Websuche) laeuft hier nicht. Werte erfunden, BEGIN..ROLLBACK.
BEGIN;
UPDATE finance.accounts SET status = 'closed' WHERE status = 'active';
UPDATE finance.depot_holdings SET shares = 0 WHERE shares > 0;
DELETE FROM finance.market_prices; DELETE FROM agent.chat_prompts; DELETE FROM core.notification_state; DELETE FROM agent.reminder_pause; DELETE FROM agent.thinking_lease; DELETE FROM agent.hitl_pending;
INSERT INTO core.package_registry (package, status) VALUES ('core', 'active'), ('finance', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__gm_o__', 'Olli Muster', 'owner'), ('__gm_p__', 'Petra Muster', 'partner') ON CONFLICT (person_id) DO NOTHING;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'gm', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__gm_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7981,'language','de','as_of','2026-01-01'),
    jsonb_build_object('person_id','__gm_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7982,'language','de','as_of','2026-01-01')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_missing_prices', 'finance', 'household', TRUE) ON CONFLICT (cron_key) DO UPDATE SET scope = 'household', default_enabled = TRUE;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_missing_prices', 'true'), ('finance', 'cron_enable', 'refresh_fx_rates', 'false'),
  ('finance', 'finance', 'fx_feed_alert_days', '2'), ('core', 'general', 'morning_retry_minutes', '30'), ('core', 'general', 'morning_note_quiet_days', '7'),
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24') ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('price_symbol', 'finance.fn_prompt_answer_price_symbol', 'finance', 'supersede') ON CONFLICT (kind) DO NOTHING;
INSERT INTO core.ui_languages (code, name, locale, date_pattern, ord) VALUES ('de', 'Deutsch', 'de-DE', 'DD.MM.YYYY', 1) ON CONFLICT (code) DO UPDATE SET date_pattern = excluded.date_pattern;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.open.price_gap_stale', 'de', 'seit {date}', 'finance'), ('finance.price_search.running', 'de', 'suche {name}', 'finance'),
  ('finance.price_search.found', 'de', '{name}: {price}, {listing}', 'finance'), ('finance.price_search.applied', 'de', '{name} jetzt {price} vom {date}', 'finance'),
  ('finance.dialog.price_gap_stale_manual', 'de', '{name} vom {date}, {days} Tage', 'finance'), ('finance.dialog.price_gap_none', 'de', 'nichts zu {name}', 'finance'), ('finance.dialog.price_gap_ways', 'de', 'Wege {name}', 'finance'),
  ('finance.price_search.maybe', 'de', 'vielleicht {symbol} {price}', 'finance'), ('core.open.run_failed', 'de', 'hat nicht geklappt', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE TEMP TABLE l (latches jsonb) ON COMMIT DROP;
CREATE FUNCTION pg_temp.due(p_pid text DEFAULT '__gm_o__') RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r jsonb;
BEGIN
  r := finance.fn_morning_due(jsonb_build_object('person_id', p_pid, 'chat_id', core.fn_person_chat_id(p_pid)::text, 'role', (SELECT role FROM agent.persons WHERE person_id = p_pid)));
  IF r::text LIKE '%"error"%' THEN RAISE EXCEPTION 'FAIL Quelle wirft: %', r; END IF;
  INSERT INTO pg_temp.l SELECT e->'latches' FROM jsonb_array_elements(r) e WHERE e->>'key' ~ '^(price_gap|price_feed|fx_feed)';
  RETURN COALESCE((SELECT string_agg(e->>'key', ',' ORDER BY o) FROM jsonb_array_elements(r) WITH ORDINALITY x(e, o) WHERE e->>'key' ~ '^(price_gap|price_feed|fx_feed)'), '');
END; $f$;
CREATE FUNCTION pg_temp.done(p_sent boolean DEFAULT TRUE) RETURNS void LANGUAGE sql AS $f$
  SELECT core.fn_morning_done(jsonb_build_object('sent', p_sent, 'latches', latches)) FROM pg_temp.l;
  DELETE FROM pg_temp.l;
$f$;
CREATE FUNCTION pg_temp.is(p_got text, p_want text, p_what text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: % statt %', p_what, p_got, p_want; END IF; END; $f$;
CREATE FUNCTION pg_temp.item(p_key text, p_pid text DEFAULT '__gm_o__') RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE r jsonb := core.fn_open_items(p_pid, p_key, ARRAY[p_key]);
BEGIN
  IF (r->>'failed')::boolean THEN RAISE EXCEPTION 'FAIL fn_open_items failed: %', r; END IF;
  RETURN (SELECT e FROM jsonb_array_elements(r->'items') e WHERE e->>'key' = p_key);
END; $f$;
CREATE FUNCTION pg_temp.open(p_key text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_handle_open_cb(jsonb_build_object('data', 'open:m:' || p_key, 'chat_id', '7981', 'chat_type', 'private'));
$f$;
CREATE FUNCTION pg_temp.say(p_res jsonb) RETURNS text LANGUAGE sql AS $f$
  SELECT core.fn_tap_result(jsonb_build_object('chat_id', '7981', 'result', p_res))->'messages'->0->>'text';
$f$;

DO $$
DECLARE
  v_days int := core.fn_config_require('core', 'advisor', 'price_stale_days')::int;
  v_man  int := core.fn_config_require('finance', 'finance', 'manual_rate_stale_days')::int;
  v_cash int; v_depot int; a int; b int; c int; k text; q bigint; r jsonb; v_cand jsonb;
BEGIN
  v_cash := (finance.fn_create_account('{"name":"Musterbank Konto","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('Musterdepot', 'stocks_depot', 'EUR', 'active', v_cash) RETURNING id INTO v_depot;
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency) VALUES (v_depot, 'IE00TESTGM01', 'GMA', 'Fonds A', 2, 50, 'EUR') RETURNING id INTO a;
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency) VALUES (v_depot, 'IE00TESTGM02', 'GMB', 'Fonds B', 3, 40, 'EUR') RETURNING id INTO b;
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency) VALUES (v_depot, 'IE00TESTGM03', 'GMC', 'Fonds C', 1, 10, 'EUR') RETURNING id INTO c;
  INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES ('GMA', 52, 'EUR', current_date), ('GMB', 44, 'EUR', current_date - v_days - 2), ('GMC', 10, 'EUR', current_date);
  k := 'price_gap:' || b;

  -- [1] nur der Owner; ohne Senden wieder dran, gesendet erst nach sieben Tagen
  PERFORM pg_temp.is(pg_temp.due('__gm_p__'), '', '[1] Partner');
  PERFORM pg_temp.is(pg_temp.due(), k, '[1] alte Kurse'); PERFORM pg_temp.is(pg_temp.due(), '', '[1] schon unterwegs');
  PERFORM pg_temp.done(false); PERFORM pg_temp.is(pg_temp.due(), k, '[1] Senden gescheitert'); PERFORM pg_temp.done();
  UPDATE core.notification_state SET last_fired_at = now() - interval '6 days' WHERE source = 'finance:prices';
  PERFORM pg_temp.is(pg_temp.due(), '', '[1] nach sechs Tagen');
  UPDATE core.notification_state SET last_fired_at = now() - interval '7 days' WHERE source = 'finance:prices';
  PERFORM pg_temp.is(pg_temp.due(), k, '[1] nach sieben Tagen'); PERFORM pg_temp.done();
  -- [2] eine zweite Luecke kommt am naechsten Morgen, je Tag nur eine; Behobenes verliert seinen Merker
  UPDATE finance.market_prices SET as_of = current_date - v_days - 3 WHERE symbol = 'GMC';
  PERFORM pg_temp.is(pg_temp.due(), 'price_gap:' || c, '[2] die andere'); PERFORM pg_temp.done();
  UPDATE finance.market_prices SET as_of = current_date WHERE symbol = 'GMC';
  PERFORM pg_temp.is(pg_temp.due(), '', '[2] nichts Neues');
  UPDATE finance.market_prices SET as_of = current_date - v_days - 3 WHERE symbol = 'GMC';
  PERFORM pg_temp.is(pg_temp.due(), 'price_gap:' || c, '[2] neue Luecke sofort'); PERFORM pg_temp.done();
  UPDATE finance.market_prices SET as_of = current_date WHERE symbol = 'GMC';

  -- [3] der Eintrag nennt den Tag, nur auf Nachfrage, nie dem Partner; allein kommt er als Zeile mit Knopf, nicht als „ich suche“
  r := pg_temp.item(k);
  PERFORM pg_temp.is(core.fn_ui_render_values(r->'text', 'de') #>> '{}', 'seit ' || to_char(current_date - v_days - 2, 'DD.MM.YYYY'), '[3] Text');
  IF core.fn_open_items('__gm_o__')::text LIKE '%price_gap%' OR pg_temp.item(k, '__gm_p__') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [3 Sichtbarkeit]'; END IF;
  DELETE FROM core.notification_state;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key IN ('reconcile_accounts', 'remind_pension_statement', 'remind_interest', 'onboarding_nudge', 'advisor_resume');
  r := core.fn_morning_claim('{}'::jsonb);
  SELECT e INTO r FROM jsonb_array_elements(r->'items') e WHERE e->>'person_id' = '__gm_o__';
  IF r IS NULL OR r->'message'->>'text' LIKE '%suche%' OR r::text NOT LIKE '%open:m:' || k || '%' THEN RAISE EXCEPTION 'FAIL [3 allein]: %', r; END IF;

  -- [4] der Tipp startet die Suche genau einmal, bis sie geantwortet hat
  r := pg_temp.open(k);
  PERFORM pg_temp.is(r->'reply'->>'text', 'suche Fonds B', '[4] angesagt');
  PERFORM pg_temp.is(r->'run'->>'service', 'finance:search_price', '[4] Dienst'); PERFORM pg_temp.is(r->'run'->'args'->>'holding_id', b::text, '[4] Position');
  r := pg_temp.open(k);
  IF r ? 'run' OR r->>'reason' IS DISTINCT FROM 'soon' THEN RAISE EXCEPTION 'FAIL [4 zweiter Tipp]: %', r; END IF;
  PERFORM core.fn_tap_result(jsonb_build_object('chat_id', '7981', 'tap', k, 'result', '{"ok": false}'::jsonb));
  IF NOT pg_temp.open(k) ? 'run' THEN RAISE EXCEPTION 'FAIL [4 nach der Antwort wieder]'; END IF;

  -- [5] Treffer: unsicher -> Websuche, danach Hinweis; sicher -> Frage
  v_cand := '{"provider_symbol": "gmb.de", "currency": "EUR", "market_price": 45.5, "adoptable": false, "name": "Fonds B Notiz", "exchange": "Musterboerse"}';
  r := finance.fn_price_search_result(jsonb_build_object('chat_id', '7981', 'holding_id', b, 'step', 'search', 'candidate', v_cand));
  PERFORM pg_temp.is(r->>'try_web', 'true', '[5] Websuche');
  r := finance.fn_price_search_result(jsonb_build_object('chat_id', '7981', 'holding_id', b, 'step', 'web', 'candidate', v_cand));
  PERFORM pg_temp.is(replace(pg_temp.say(r), U&'\00A0', ' '), E'vielleicht GMB.DE 45,50 €\n\nWege Fonds B', '[5] kein sicherer Treffer');
  r := finance.fn_price_search_result(jsonb_build_object('chat_id', '7981', 'holding_id', b, 'step', 'web', 'candidate', '{}'::jsonb));
  PERFORM pg_temp.is(pg_temp.say(r), E'nichts zu Fonds B\n\nWege Fonds B', '[5] kein Treffer');
  -- dasselbe Symbol wie heute ist kein Fund
  r := finance.fn_price_search_result(jsonb_build_object('chat_id', '7981', 'holding_id', b, 'step', 'web', 'candidate', v_cand || '{"provider_symbol": "GMB", "adoptable": true}'));
  PERFORM pg_temp.is(pg_temp.say(r), E'nichts zu Fonds B\n\nWege Fonds B', '[5] dieselbe Quelle');
  r := finance.fn_price_search_result(jsonb_build_object('chat_id', '7981', 'holding_id', b, 'step', 'search', 'candidate', v_cand || '{"adoptable": true}'));
  q := (r->>'prompt_id')::bigint;
  PERFORM pg_temp.is(core.fn_tap_result(jsonb_build_object('chat_id', '7981', 'result', r))->>'question', 'true', '[5] Frage kommt');
  IF replace(core.fn_render_prompt(q)::text, U&'\00A0', ' ') NOT LIKE '%Fonds B: 45,50 €, Musterboerse%' THEN RAISE EXCEPTION 'FAIL [5 Frage]: %', core.fn_render_prompt(q); END IF;
  -- eine Frage aus einem anderen Chat geht nie hinaus
  PERFORM pg_temp.is(core.fn_tap_result(jsonb_build_object('chat_id', '7982', 'result', r))->>'question', 'false', '[5] fremder Chat');

  -- [6] Uebernehmen stellt um und holt den Kurs; ein zweiter Tipp tut nichts
  r := core.fn_answer_chat_prompt(jsonb_build_object('data', 'q:' || q || ':use', 'chat_id', '7981', 'chat_type', 'private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->'run'->'args'->>'step' <> 'applied' THEN RAISE EXCEPTION 'FAIL [6 uebernommen]: %', r; END IF;
  PERFORM pg_temp.is((SELECT provider_symbol || ' ' || quote_currency FROM finance.depot_holdings WHERE id = b), 'GMB.DE EUR', '[6] Kursquelle');
  PERFORM pg_temp.is(core.fn_answer_chat_prompt(jsonb_build_object('data', 'q:' || q || ':use', 'chat_id', '7981', 'chat_type', 'private'))->>'reason', 'outdated', '[6] zweiter Tipp');
  INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES ('GMB', 45.5, 'EUR', current_date);
  r := finance.fn_price_search_result(jsonb_build_object('chat_id', '7981', 'holding_id', b, 'step', 'applied'));
  PERFORM pg_temp.is(replace(pg_temp.say(r), U&'\00A0', ' '), 'Fonds B jetzt 45,50 € vom ' || to_char(current_date, 'DD.MM.YYYY'), '[6] Ergebnis');
  -- inzwischen gibt es einen Kurs: alter Knopf und alte Suche aendern nichts
  PERFORM pg_temp.is(pg_temp.open(k)->>'reason', 'gone', '[6] alter Knopf');
  r := finance.fn_price_search_result(jsonb_build_object('chat_id', '7981', 'holding_id', b, 'step', 'search', 'candidate', v_cand || '{"adoptable": true}'));
  IF r ? 'prompt_id' THEN RAISE EXCEPTION 'FAIL [6 Suche nach Behebung]: %', r; END IF;

  -- [7] Kurs von Hand, zu alt: keine Suche, der Tipp nennt Datum und Alter
  INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('GMC', 9, 'EUR', current_date - v_man - 1, finance.fn_manual_rate_source());
  DELETE FROM finance.market_prices WHERE symbol = 'GMC' AND as_of = current_date;
  r := pg_temp.open('price_gap:' || c);
  IF r ? 'run' THEN RAISE EXCEPTION 'FAIL [7 sucht]'; END IF;
  PERFORM pg_temp.is(r->'reply'->>'text', 'Fonds C vom ' || to_char(current_date - v_man - 1, 'DD.MM.YYYY') || ', ' || (v_man + 1) || ' Tage', '[7] Kurs von Hand');

  -- [8] Dienst aus: eine Sache statt einer je Position; Wechselkurse fuer sich
  DELETE FROM finance.market_prices; DELETE FROM core.notification_state; DELETE FROM finance.fx_rates;
  INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES ('GMA', 52, 'EUR', current_date - v_days - 2), ('GMC', 10, 'EUR', current_date - v_days - 2);
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'refresh_fx_rates';
  UPDATE core.package_registry SET installed_at = now() - interval '9 days' WHERE package = 'finance';
  PERFORM pg_temp.is(pg_temp.due(), 'price_feed,fx_feed', '[8] beide Dienste aus'); PERFORM pg_temp.done();
  PERFORM pg_temp.is(pg_temp.due(), '', '[8] keine einzelnen Positionen');
  IF pg_temp.item('price_feed')->'reply'->>'text' IS NULL OR pg_temp.item('fx_feed')->'reply'->>'text' IS NULL THEN RAISE EXCEPTION 'FAIL [8 Antwort]'; END IF;
  -- [9] abgeschaltet
  DELETE FROM core.notification_state; UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'remind_missing_prices';
  PERFORM pg_temp.is(pg_temp.due(), '', '[9] abgeschaltet'); IF pg_temp.item('price_feed') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [9 Eintrag]'; END IF;
  RAISE NOTICE 'PASS test_fn_price_gap_morning';
END $$;
ROLLBACK;
