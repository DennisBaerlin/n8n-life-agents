-- tests/db/finance/test_fn_account_short_due.sql
-- finance.fn_account_short_due: „Konto wird knapp“ als eigene Meldung mit eigenem Schalter (remind_account_short).
--   Je Lauf hoechstens eine, das frueheste Problem zuerst; einmal je Lage, nach der Entwarnung wieder; busy -> nichts gemerkt;
--   abgeschaltet, „spaeter“ oder schon in der Antwort nach dem Kontoauszug gesagt -> nichts; der Plan-Waechter meldet sie nicht noch einmal.
--   Text und Knopf zu den Alltagsausgaben: geschaetzt, festgelegt, unbekannt.
-- Sollwerte von Hand. Erfundene Werte, BEGIN..ROLLBACK.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'as', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7611,'language','de','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.package_registry (package, version, status) VALUES ('finance','0.1.0','active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_account_short', 'finance', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_account_short', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('account_short', 'finance.fn_prompt_answer_account_short', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable) VALUES ('q', 'core.fn_answer_chat_prompt', 'core', TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE;
DELETE FROM core.advisors WHERE domain = 'finance';
INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, hints_fn)
VALUES ('finance', 'financial_planning', 'finance.fn_advisor_review', 'agent.finance_advisor', 'finance', 'finance.fn_advisor_hints');

CREATE FUNCTION pg_temp.fresh() RETURNS void LANGUAGE sql AS $$
    DELETE FROM agent.chat_prompts WHERE chat_id = '7611';
    DELETE FROM core.notification_state WHERE source IN ('finance:account_short', 'advisor_hint', 'advisor:finance');
    DELETE FROM core.proactive_budget;
$$;
CREATE FUNCTION pg_temp.balance(p_acc int, p_to numeric) RETURNS void LANGUAGE sql AS $$
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category)
    SELECT p_acc, p_to - sum(x.amount), core.fn_today(), 'other' FROM finance.transactions x WHERE x.account_id = p_acc;
$$;

DO $$
DECLARE
  t      date := core.fn_today();
  v_a    int; v_b int; r jsonb; v_id bigint; v_row agent.chat_prompts%ROWTYPE; v_pic jsonb; v_ev jsonb;
BEGIN
  UPDATE finance.accounts SET status = 'closed';
  DELETE FROM agent.advisor_plans WHERE domain = 'finance';
  PERFORM pg_temp.fresh();
  -- a: 100 da, in 5 Tagen gehen 500 ab; b: dasselbe in 2 Tagen -> b zuerst (jaehrlich: monatlich laegen Ende Januar zwei
  -- Termine in der Vorschau)
  v_a := (finance.fn_create_account('{"name":"__as_a__","account_type":"cash","currency":"EUR","opening_balance":100}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_add_recurring_payment(v_a, -500, '__as_a_miete__', 12::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 5, t + 5, NULL, NULL, NULL);
  v_b := (finance.fn_create_account('{"name":"__as_b__","account_type":"cash","currency":"EUR","opening_balance":100}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_add_recurring_payment(v_b, -500, '__as_b_miete__', 12::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 2, t + 2, NULL, NULL, NULL);

  -- (1) abgeschaltet -> nichts, nichts gemerkt
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'remind_account_short';
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 0 OR core.fn_notify_told('finance:account_short', 'account_coverage:' || v_b) THEN
    RAISE EXCEPTION 'FAIL [1 aus]: %', r; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'remind_account_short';

  -- (2) Chat beschaeftigt -> nichts, nichts gemerkt
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, options) VALUES ('7611', 'erika', 'agent.finance', 'choice', 'queued', '[]');
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 0 OR core.fn_notify_told('finance:account_short', 'account_coverage:' || v_b) THEN
    RAISE EXCEPTION 'FAIL [2 busy]: %', r; END IF;
  PERFORM pg_temp.fresh();

  -- (3) eine Meldung, mit Fusszeile der Text-Fassung, das fruehere Problem zuerst; die Pause der Erinnerungen haelt sie nicht auf
  INSERT INTO agent.reminder_pause (person_id, until_date) VALUES ('erika', t + 10) ON CONFLICT (person_id) DO UPDATE SET until_date = excluded.until_date;
  r := finance.fn_account_short_due('{"footer_key":"core.reminders.card_footer"}');
  IF jsonb_array_length(r->'items') <> 1 OR r->'items'->0->>'chat_id' <> '7611' THEN RAISE EXCEPTION 'FAIL [3 eine]: %', r; END IF;
  v_id := (r->'items'->0->>'prompt_id')::bigint;
  SELECT * INTO v_row FROM agent.chat_prompts WHERE id = v_id;
  IF v_row.kind <> 'account_short' OR (v_row.payload->>'account_id')::int <> v_b OR v_row.agent <> 'agent.finance_advisor'
     OR NOT core.fn_notify_told('finance:account_short', 'account_coverage:' || v_b)
     OR core.fn_notify_told('finance:account_short', 'account_coverage:' || v_a) THEN
    RAISE EXCEPTION 'FAIL [3 Auswahl]: %', to_jsonb(v_row); END IF;
  -- Knoepfe in der abgenommenen Reihenfolge, Abschalten zuletzt und mit dem eigenen Schalter
  r := core.fn_render_prompt(v_id);
  IF (SELECT array_agg(b->>'data' ORDER BY i, j) FROM jsonb_array_elements(r->'buttons') WITH ORDINALITY x(w, i), jsonb_array_elements(w) WITH ORDINALITY y(b, j))
     IS DISTINCT FROM ARRAY['plan:ask:finance:account_short:' || v_b, 'q:' || v_id || ':everyday', 'cron_off:remind_account_short'] THEN
    RAISE EXCEPTION 'FAIL [3 Knoepfe]: %', r->'buttons'; END IF;
  -- ohne Kontoauszug: der Text sagt, dass die Alltagsausgaben fehlen, im Bild und in der Text-Fassung
  IF v_row.card->'picture'->'caption'->'params'->'everyday'->>'value' IS DISTINCT FROM 'finance.account_short.everyday_missing'
     OR v_row.card->'lines'->1->>'key' IS DISTINCT FROM 'finance.account_short.everyday_missing'
     OR v_row.card->'lines'->2->>'key' IS DISTINCT FROM 'core.reminders.card_footer' THEN
    RAISE EXCEPTION 'FAIL [3 Alltag fehlt]: %', v_row.card; END IF;

  -- was noch fehlt, wird eingetragen, nicht geaendert
  IF v_row.options->0->>'label_key' IS DISTINCT FROM 'finance.account_short.btn_everyday_add' THEN RAISE EXCEPTION 'FAIL [3 Knopf eintragen]: %', v_row.options; END IF;

  -- (4) dieselbe Lage nie zweimal; das zweite Konto kommt, sobald der Chat frei ist
  UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'x', decided_at = now() WHERE id = v_id;
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 1
     OR (SELECT (payload->>'account_id')::int FROM agent.chat_prompts WHERE id = (r->'items'->0->>'prompt_id')::bigint) <> v_a THEN
    RAISE EXCEPTION 'FAIL [4 zweites Konto]: %', r; END IF;
  UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'x', decided_at = now() WHERE chat_id = '7611';
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [4 doppelt]: %', r; END IF;

  -- (5) Entwarnung, danach wieder knapp -> neue Meldung
  PERFORM pg_temp.balance(v_b, 9000);
  PERFORM finance.fn_account_short_due();
  IF core.fn_notify_told('finance:account_short', 'account_coverage:' || v_b) THEN RAISE EXCEPTION 'FAIL [5 Entwarnung]'; END IF;
  PERFORM pg_temp.balance(v_b, 100);
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 1 THEN RAISE EXCEPTION 'FAIL [5 wieder knapp]: %', r; END IF;

  -- (6) nie bestaetigtes Senden: die alte Frage wird abgeloest, die neue traegt die heutigen Zahlen; ist die Lage vorbei, kommt nichts
  v_id := (r->'items'->0->>'prompt_id')::bigint;
  UPDATE agent.chat_prompts SET status = 'open', created_at = now() - interval '1 day' WHERE id = v_id;
  PERFORM pg_temp.balance(v_b, 60);
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 1 OR (r->'items'->0->>'prompt_id')::bigint = v_id
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'superseded'
     OR (SELECT card->'picture'->'data'->'headline' FROM agent.chat_prompts WHERE id = (r->'items'->0->>'prompt_id')::bigint) IS DISTINCT FROM core.fn_ui_money(-440, 'EUR') THEN
    RAISE EXCEPTION 'FAIL [6 nachholen mit heutigen Zahlen]: %', r; END IF;
  UPDATE agent.chat_prompts SET created_at = now() - interval '1 day' WHERE chat_id = '7611' AND status = 'queued';
  PERFORM pg_temp.balance(v_b, 9000);
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 0 OR EXISTS (SELECT 1 FROM agent.chat_prompts WHERE chat_id = '7611' AND status IN ('open', 'queued')) THEN
    RAISE EXCEPTION 'FAIL [6 Lage vorbei, alte Warnung kommt trotzdem]: %', r; END IF;

  -- (6b) eine Meldung, die Telegram immer ablehnt, haelt das andere Konto nicht auf
  PERFORM pg_temp.fresh();
  PERFORM pg_temp.balance(v_b, 100);
  r := finance.fn_account_short_due();
  UPDATE agent.chat_prompts SET status = 'open', created_at = now() - interval '1 day' WHERE id = (r->'items'->0->>'prompt_id')::bigint;
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 1
     OR (SELECT (payload->>'account_id')::int FROM agent.chat_prompts WHERE id = (r->'items'->0->>'prompt_id')::bigint) <> v_a THEN
    RAISE EXCEPTION 'FAIL [6b anderes Konto zuerst]: %', r; END IF;

  -- (6c) der Merker verfaellt, wenn ihn 5 Tage kein Lauf verlaengert (Erinnerung abgeschaltet); jeder Lauf verlaengert ihn
  PERFORM pg_temp.fresh();
  PERFORM finance.fn_account_short_told(v_b, true);
  PERFORM finance.fn_account_short_told(v_a, true);
  UPDATE core.notification_state SET expires_at = now() + interval '1 hour' WHERE source = 'finance:account_short';
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 0
     OR (SELECT count(*) FROM core.notification_state WHERE source = 'finance:account_short' AND expires_at = now() + interval '5 days') <> 6 THEN
    RAISE EXCEPTION 'FAIL [6c verlaengern]: %', r; END IF;
  UPDATE core.notification_state SET expires_at = now() - interval '1 hour' WHERE source = 'finance:account_short';
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 1 THEN RAISE EXCEPTION 'FAIL [6c verfallen]: %', r; END IF;

  -- (6d) hat der Plan-Waechter frueher etwas zu diesem Konto gesagt, kommt die Warnung trotzdem, einmal
  UPDATE finance.accounts SET status = 'closed' WHERE id = v_a;
  PERFORM pg_temp.fresh();
  PERFORM core.fn_should_notify('advisor:finance', 'account_coverage:' || v_b);
  IF jsonb_array_length(finance.fn_account_short_due()->'items') <> 1 THEN RAISE EXCEPTION 'FAIL [6d alter Merker macht stumm]'; END IF;
  UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'x', decided_at = now() WHERE chat_id = '7611';
  IF jsonb_array_length(finance.fn_account_short_due()->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [6d doppelt]'; END IF;

  -- (7) „spaeter“ gesagt -> nichts
  PERFORM pg_temp.fresh();
  UPDATE finance.accounts SET status = 'closed' WHERE id = v_a;
  PERFORM core.fn_advisor_defer_hint_key('finance', 'account_coverage:' || v_b);
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [7 spaeter]: %', r; END IF;
  PERFORM pg_temp.fresh();

  -- (8) festgelegte Alltagsausgaben: 900 im Monat stehen im Text; der Knopf startet die Aenderung beim Buchhalter
  UPDATE finance.accounts SET everyday_monthly = 900 WHERE id = v_b;
  r := finance.fn_account_short_due();
  v_id := (r->'items'->0->>'prompt_id')::bigint;
  SELECT card->'picture'->'caption'->'params'->'everyday' INTO v_ev FROM agent.chat_prompts WHERE id = v_id;
  IF v_ev->>'value' IS DISTINCT FROM 'finance.account_short.everyday_account' OR v_ev->'params'->'per_month' IS DISTINCT FROM core.fn_ui_money(900, 'EUR') THEN
    RAISE EXCEPTION 'FAIL [8 festgelegt]: %', v_ev; END IF;
  IF (SELECT options->0->>'label_key' FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM 'finance.account_short.btn_everyday' THEN RAISE EXCEPTION 'FAIL [8 Knopf aendern]'; END IF;
  UPDATE agent.chat_prompts SET status = 'open', message_id = 8101, sent_at = now() WHERE id = v_id;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:everyday', v_id), 'chat_id', '7611', 'chat_type', 'private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'continue' OR r->'continue'->>'agent' <> 'agent.finance' OR r->'continue'->>'as' <> 'message'
     OR NULLIF(r->'continue'->>'text', '') IS NULL THEN
    RAISE EXCEPTION 'FAIL [8 Knopf]: %', r; END IF;
  -- die Zeile nach dem Tipp gehoert zum getippten Knopf
  IF r->'edit'->>'append' IS DISTINCT FROM core.fn_ui_text('finance.account_short.btn_everyday_done', 'de')
     OR finance.fn_prompt_answer_account_short(jsonb_build_object('key', 'everyday', 'lang', 'de', 'prompt', jsonb_build_object('payload', jsonb_build_object('account_id', v_b),
          'options', '[{"key":"everyday","label_key":"finance.account_short.btn_everyday_add"}]'::jsonb)))->>'append' IS DISTINCT FROM core.fn_ui_text('finance.account_short.btn_everyday_add_done', 'de') THEN
    RAISE EXCEPTION 'FAIL [8 Zeile nach dem Tipp]: %', r; END IF;

  -- (9) der Plan-Waechter meldet sie nicht (eigener Schalter), die Lage bleibt in seinem Ueberblick
  PERFORM pg_temp.fresh();
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in, prev_last_reconciled_at)
  VALUES (v_b, t - 34, t - 5, 100, 100, 'EUR', 1, 1, 0, 0, NULL);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_advisor_review('finance')->'alerts') a WHERE a->>'metric_key' = 'account_coverage:' || v_b) THEN
    RAISE EXCEPTION 'FAIL [9 Aufbau: Konto fehlt im Ueberblick]'; END IF;
  r := core.fn_advisor_review_evaluate('finance');
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'alerts') a WHERE a->>'metric_key' = 'account_coverage:' || v_b)
     OR core.fn_notify_told('advisor:finance', 'account_coverage:' || v_b) THEN
    RAISE EXCEPTION 'FAIL [9 doppelt ueber den Plan-Waechter]: %', r->'alerts'; END IF;
  RAISE NOTICE 'PASS [fn_account_short_due 1-9]';
END $$;

-- (10) geschaetzt: 2 x 30 gezaehlte Tage mit zusammen 1800 Abgaengen = 30 je Tag; je Monat 30 x fn_days_per_month
DO $$
DECLARE t date := core.fn_today(); v_c int; r jsonb; v_ev jsonb; v_soll numeric := round(30 * finance.fn_days_per_month(), 2);
BEGIN
  UPDATE finance.accounts SET status = 'closed';
  PERFORM pg_temp.fresh();
  v_c := (finance.fn_create_account('{"name":"__as_c__","account_type":"cash","currency":"EUR","opening_balance":300}'::jsonb)->>'account_id')::int;
  UPDATE finance.accounts SET opening_balance_date = t - 200, min_balance = 200, last_reconciled_at = t - 1 WHERE id = v_c;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in, prev_last_reconciled_at)
  VALUES (v_c, t - 90, t - 61, 300, 300, 'EUR', 1, 1, -900, 0, NULL),
         (v_c, t - 60, t - 31, 300, 300, 'EUR', 1, 1, -900, 0, t - 61),
         (v_c, t - 30, t - 1, 300, 300, 'EUR', 1, 1, -900, 0, t - 31);
  r := finance.fn_account_short_due();
  SELECT card->'picture'->'caption'->'params'->'everyday' INTO v_ev FROM agent.chat_prompts WHERE id = (r->'items'->0->>'prompt_id')::bigint;
  IF v_ev->>'value' IS DISTINCT FROM 'finance.account_short.everyday_estimate' OR v_ev->'params'->'per_month' IS DISTINCT FROM core.fn_ui_money(v_soll, 'EUR', false, true) THEN
    RAISE EXCEPTION 'FAIL [10 geschaetzt, Soll %]: % / %', v_soll, v_ev, r; END IF;
  RAISE NOTICE 'PASS [10 geschaetzt]';
END $$;

-- (11) dasselbe Konto traegt Miete und Sparplan: zwei Hinweise, eine Meldung, auch im naechsten Lauf und beim Plan-Waechter
DO $$
DECLARE t date := core.fn_today(); v_d int; r jsonb; v_all jsonb; v_days text;
BEGIN
  UPDATE finance.accounts SET status = 'closed';
  PERFORM pg_temp.fresh();
  v_d := (finance.fn_create_account('{"name":"__as_d__","account_type":"cash","currency":"EUR","opening_balance":100}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_add_recurring_payment(v_d, -500, '__as_d_miete__', 1::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 3, t + 3, NULL, NULL, NULL);
  -- ohne bekannte Alltagsausgaben bleibt die Spar-Deckung neutral und es gaebe nur einen Hinweis
  UPDATE finance.accounts SET everyday_monthly = 300 WHERE id = v_d;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id, plan_execution_days)
    VALUES ('__as_d_depot__', 'stocks_depot', 'EUR', 'active', v_d, '{}');
  r := finance.fn_create_savings_plan(jsonb_build_object('name', '__as_d_plan__', 'depot_name', '__as_d_depot__', 'isin', 'SHORT0000001',
            'symbol', 'SHORTETF', 'security_name', 'Short ETF', 'amount', 100, 'schedule_interval', 1, 'schedule_unit', 'week', 'first_payment_date', (t + 2)::text));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [11 Aufbau Sparplan]: %', r; END IF;
  v_all := finance.fn_advisor_hints('finance');
  IF NOT v_all @> jsonb_build_array(jsonb_build_object('key', 'account_coverage:' || v_d, 'class', 'urgent'), jsonb_build_object('key', 'savings_funding:' || v_d, 'class', 'urgent')) THEN
    RAISE EXCEPTION 'FAIL [11 Aufbau: beide Hinweise am selben Konto]: %', v_all; END IF;
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 1
     OR (SELECT payload->>'subject' FROM agent.chat_prompts WHERE id = (r->'items'->0->>'prompt_id')::bigint) <> 'account_coverage:' || v_d THEN
    RAISE EXCEPTION 'FAIL [11 eine Meldung]: %', r; END IF;
  UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'x', decided_at = now() WHERE chat_id = '7611';
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [11 zweite Meldung zum selben Konto]: %', r; END IF;
  r := core.fn_advisor_review_evaluate('finance');
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'alerts') a WHERE a->>'metric_key' = 'savings_funding:' || v_d) THEN
    RAISE EXCEPTION 'FAIL [11 Plan-Waechter meldet es noch einmal]: %', r->'alerts'; END IF;
  -- (11b) Wochen vorher meldete der Plan-Waechter nur die Sparplaene, oder der Nutzer sagte dazu „spaeter“: die Warnung kommt trotzdem
  PERFORM pg_temp.fresh();
  PERFORM core.fn_should_notify('advisor:finance', 'savings_funding:' || v_d || '#' || (SELECT e->>'runs_out_on' FROM jsonb_array_elements(v_all) e WHERE e->>'key' = 'savings_funding:' || v_d));
  PERFORM core.fn_advisor_defer_hint_key('finance', 'savings_funding:' || v_d);
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 1
     OR (SELECT payload->>'subject' FROM agent.chat_prompts WHERE id = (r->'items'->0->>'prompt_id')::bigint) <> 'account_coverage:' || v_d THEN
    RAISE EXCEPTION 'FAIL [11b fruehere Sparplan-Meldung macht stumm]: %', r; END IF;
  -- (11c) „spaeter“ zur Kontowarnung gilt fuer das ganze Konto: die mildere Sparplan-Sicht rueckt nicht nach
  PERFORM pg_temp.fresh();
  PERFORM core.fn_advisor_defer_hint_key('finance', 'account_coverage:' || v_d);
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [11c rueckt nach]: %', r; END IF;
  -- (11d) laeuft der Plan-Waechter zuerst, ueberlaesst er die dringende Sparplan-Lage der Warnung
  PERFORM pg_temp.fresh();
  r := core.fn_advisor_review_evaluate('finance');
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'alerts') a WHERE a->>'metric_key' = 'savings_funding:' || v_d) THEN
    RAISE EXCEPTION 'FAIL [11d dringend auch ueber den Plan-Waechter]: %', r->'alerts'; END IF;
  -- (11e) die Lage pendelt um die Dringend-Grenze: gewarnt, milder, wieder dringend -> keine zweite Warnung
  PERFORM pg_temp.fresh();
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 1 THEN RAISE EXCEPTION 'FAIL [11e Aufbau]: %', r; END IF;
  UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'x', decided_at = now() WHERE chat_id = '7611';
  SELECT value INTO v_days FROM core.config WHERE key = 'handoff_urgent_days';
  UPDATE core.config SET value = '1' WHERE key = 'handoff_urgent_days';
  IF finance.fn_advisor_hints('finance') @> '[{"class":"urgent"}]'::jsonb OR NOT finance.fn_advisor_hints('finance') @> jsonb_build_array(jsonb_build_object('key', 'savings_funding:' || v_d)) THEN
    RAISE EXCEPTION 'FAIL [11e Aufbau milder]: %', finance.fn_advisor_hints('finance'); END IF;
  r := finance.fn_account_short_due();
  UPDATE core.config SET value = v_days WHERE key = 'handoff_urgent_days';
  r := finance.fn_account_short_due();
  IF jsonb_array_length(r->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [11e zweite Warnung nach dem Pendeln]: %', r; END IF;
  -- blieb sie laenger milde, ist der Merker abgelaufen: die naechste dringende Lage meldet sich
  UPDATE core.config SET value = '1' WHERE key = 'handoff_urgent_days';
  UPDATE core.notification_state SET expires_at = now() + interval '1 hour' WHERE source = 'finance:account_short';
  r := finance.fn_account_short_due();
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'finance:account_short' AND expires_at > now() + interval '1 hour') THEN
    RAISE EXCEPTION 'FAIL [11e milde Lage verlaengert den Merker]'; END IF;
  UPDATE core.config SET value = v_days WHERE key = 'handoff_urgent_days';
  RAISE NOTICE 'PASS [11 ein Konto, eine Meldung]';
END $$;

-- (12) Kontoauszug: hat der Owner die Warnung schon als Antwort gelesen, kommt sie nicht noch einmal; las sie ein Mitglied, kommt sie
DO $$
DECLARE
  t date := core.fn_today(); v_acc int; v_p jsonb; v_prep jsonb; r jsonb; v_who text;
  v_hdr jsonb := '["Booking Date","Value Date","Partner Name","Partner Iban","Type","Payment Reference","Account Name","Amount (EUR)","Original Amount","Original Currency","Exchange Rate"]';
BEGIN
  FOREACH v_who IN ARRAY ARRAY['7611', '7612'] LOOP
    UPDATE finance.accounts SET status = 'closed';
    PERFORM pg_temp.fresh();
    v_acc := (finance.fn_create_account(jsonb_build_object('name', '__as_n26_' || v_who, 'account_type', 'cash', 'currency', 'EUR', 'bank', 'N26',
                 'opening_balance', 1000, 'opening_balance_date', (t - 20)::text))->>'account_id')::int;
    PERFORM finance.fn_add_recurring_payment(v_acc, -5000, '__as_n26_miete_' || v_who, 1::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 3, t + 3, NULL, NULL, NULL);
    v_p := jsonb_build_object('source', 'file', 'account_name', '__as_n26_' || v_who, 'closing_balance', '970,00', 'table', jsonb_build_object('rows',
             jsonb_build_array(v_hdr, jsonb_build_array((t - 10)::text, (t - 10)::text, 'Baeckerei Test', '', 'Presentment', '', 'Hauptkonto', '-30.00', '', '', ''))));
    v_prep := finance.fn_statement_prepare(v_p);
    r := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v_prep->>'fingerprint', 'chat_id', v_who));
    IF (r->>'ok')::boolean IS NOT TRUE OR r->>'report' NOT LIKE '%statement_below_zero%' THEN RAISE EXCEPTION 'FAIL [12 Aufbau]: % / %', r, v_prep; END IF;
    r := finance.fn_account_short_due();
    IF jsonb_array_length(r->'items') <> (CASE v_who WHEN '7611' THEN 0 ELSE 1 END) THEN RAISE EXCEPTION 'FAIL [12 Auszug von %]: %', v_who, r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [12 Kontoauszug]';
END $$;

-- (13) erst nur unter dem Puffer, spaeter im Minus: genau eine zweite Warnung. Pendeln innerhalb einer Stufe und um die Null bleibt still.
DO $$
DECLARE t date := core.fn_today(); v_e int; r jsonb; c record; v_first bigint;
BEGIN
  FOR c IN SELECT * FROM (VALUES (false), (true)) v(by_statement) LOOP
    UPDATE finance.accounts SET status = 'closed';
    PERFORM pg_temp.fresh();
    v_e := (finance.fn_create_account(jsonb_build_object('name', '__as_e_' || c.by_statement, 'account_type', 'cash', 'currency', 'EUR', 'opening_balance', 530))->>'account_id')::int;
    UPDATE finance.accounts SET everyday_monthly = 0, min_balance = 250, last_reconciled_at = t - 1 WHERE id = v_e;
    INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (v_e, t - 30, t - 1, 530, 530, 'EUR', 1, 1, 0, 0);
    PERFORM finance.fn_add_recurring_payment(v_e, -500, '__as_e_miete_' || c.by_statement, 12::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 5, t + 5, NULL, NULL, NULL);
    -- Tief 30: gemeldet als eigene Warnung oder als Antwort auf den Auszug
    IF c.by_statement THEN
      PERFORM finance.fn_account_short_told(v_e, false);
    ELSE
      r := finance.fn_account_short_due();
      v_first := (r->'items'->0->>'prompt_id')::bigint;
      IF jsonb_array_length(r->'items') <> 1 OR (SELECT card->'picture'->'data'->'headline' FROM agent.chat_prompts WHERE id = v_first) IS DISTINCT FROM core.fn_ui_money(30, 'EUR') THEN RAISE EXCEPTION 'FAIL [13 Aufbau, Tief 30]: %', r; END IF;
      UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'x', decided_at = now() WHERE chat_id = '7611';
    END IF;
    PERFORM pg_temp.balance(v_e, 510);
    IF jsonb_array_length(finance.fn_account_short_due()->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [13 Tief 10, dieselbe Stufe]'; END IF;
    -- „spaeter“ zur milden Warnung haelt die vor dem Minus nicht auf
    PERFORM core.fn_should_notify('advisor_hint', 'finance:account_coverage:' || v_e);
    IF jsonb_array_length(finance.fn_account_short_due()->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [13 spaeter, dieselbe Stufe]'; END IF;
    -- 510 - 500 - 604 = -594; die Frage zum Dauerauftrag wartet an dem Tag
    PERFORM finance.fn_add_recurring_payment(v_e, -604, '__as_e_rate_' || c.by_statement, 12::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 8, t + 8, NULL, NULL, NULL);
    IF NOT finance.fn_account_short_pending() @> jsonb_build_array(jsonb_build_object('acc', v_e)) THEN RAISE EXCEPTION 'FAIL [13 Minus steht nicht an]: %', finance.fn_account_short_pending(); END IF;
    r := finance.fn_account_short_due();
    IF jsonb_array_length(r->'items') <> 1
       OR (SELECT card->'picture'->'data'->'headline' FROM agent.chat_prompts WHERE id = (r->'items'->0->>'prompt_id')::bigint) IS DISTINCT FROM core.fn_ui_money(-594, 'EUR') THEN
      RAISE EXCEPTION 'FAIL [13 Minus nach milder Warnung, Auszug %]: %', c.by_statement, r; END IF;
    UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'x', decided_at = now() WHERE chat_id = '7611';
    -- tiefer, knapp ueber null, wieder ins Minus
    FOREACH v_first IN ARRAY ARRAY[300, 1120, 900] LOOP
      PERFORM pg_temp.balance(v_e, v_first);
      IF jsonb_array_length(finance.fn_account_short_due()->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [13 dritte Warnung bei %]', v_first; END IF;
    END LOOP;
    -- Entwarnung loest beide Stufen, danach genuegt eine Warnung
    PERFORM pg_temp.balance(v_e, 9000); PERFORM finance.fn_account_short_due();
    IF EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'finance:account_short' AND key LIKE '%:' || v_e AND state = 'fired') THEN RAISE EXCEPTION 'FAIL [13 Entwarnung]'; END IF;
    PERFORM pg_temp.balance(v_e, 300);
    IF jsonb_array_length(finance.fn_account_short_due()->'items') <> 1 THEN RAISE EXCEPTION 'FAIL [13 gleich im Minus]'; END IF;
    UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'x', decided_at = now() WHERE chat_id = '7611';
    IF jsonb_array_length(finance.fn_account_short_due()->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [13 gleich im Minus, doppelt]'; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [13 unter Puffer, dann Minus]';
END $$;
ROLLBACK;
