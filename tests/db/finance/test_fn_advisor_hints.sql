-- tests/db/finance/test_fn_advisor_hints.sql
-- Hinweise nur, wenn es brennt:
--   * finance.fn_advisor_hints: je Hinweis key + class: urgent (Problem in <= 30 Tagen), entry (eine offene Vormerkung
--     nennt das Konto), after_plan (spaeter), monthly_check (veralteter Kontoauszug, holt der Monats-Check ab);
--   * finance.fn_advisor_snapshot: ohne Entwurf alle ausser monthly_check, mit offenem Entwurf nur urgent + hints_held;
--     stillgelegte fehlen;
--   * agent.fn_advisor_defer_hint (Merker "spaeter", Latch advisor_hint) und die DB-eigene Frage der Art hint ueber
--     core.fn_next_chat_prompt: einmal je Gespraech, Spaeter -> Merker, Jetzt klaeren -> Auftrag an den Berater;
--   * eine offene Hinweis-Karte zeigt beim erneuten Senden und beim Tipp die heutigen Werte; geloest, stillgelegt oder
--     ruhendes Plan-Gespraech -> zurueckgezogen (Abschnitt 7).
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  t       date := core.fn_today();
  v       jsonb;
  r       jsonb;
  v_low   int;
  v_fund  int;
  v_hist  int;
  v_klow  text;
  v_kfund text;
  v_id    bigint;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.package_registry (package, version, status) VALUES ('finance','0.1.0','active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
  DELETE FROM core.advisors WHERE domain = 'finance';
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, hints_fn)
  VALUES ('finance', 'financial_planning', 'finance.fn_advisor_review', 'agent.finance_advisor', 'finance', 'finance.fn_advisor_hints');
  INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable)
  VALUES ('q', 'core.fn_answer_chat_prompt', 'core', true)
  ON CONFLICT (prefix) DO UPDATE SET handler_fn = EXCLUDED.handler_fn, member_permeable = true;
  INSERT INTO core.config (category, key, value, package, value_type, minimum, maximum)
  VALUES ('advisor', 'handoff_urgent_days', '30', 'finance', 'integer', 1, 365)
  ON CONFLICT (category, key) DO UPDATE SET value = '30';
  DELETE FROM agent.advisor_plans WHERE domain = 'finance';
  DELETE FROM agent.handoff_tasks;
  DELETE FROM agent.chat_prompts;
  DELETE FROM core.notification_state WHERE source = 'advisor_hint';

  -- Konto ins Minus in 3 Tagen (urgent), Sparplan zehrt ein Konto in einigen Wochen auf (after_plan), veralteter Auszug
  v_low := (finance.fn_create_account('{"name":"__hint_low__","account_type":"cash","currency":"EUR","opening_balance":100}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_add_recurring_payment(v_low, -500, '__hint_low_miete__', 1::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 3, t + 3, NULL, NULL, NULL);
  PERFORM finance.fn_add_recurring_payment(v_low, 2000, '__hint_low_gehalt__', 1::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 20, t + 20, NULL, NULL, NULL);
  v_fund := (finance.fn_create_account('{"name":"__hint_fund__","account_type":"cash","currency":"EUR","opening_balance":1000}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id, plan_execution_days)
    VALUES ('__hint_fund_depot__', 'stocks_depot', 'EUR', 'active', v_fund, '{}');
  PERFORM finance.fn_create_savings_plan(jsonb_build_object('name', '__hint_fund_plan__', 'depot_name', '__hint_fund_depot__', 'isin', 'HINT00000001',
            'symbol', 'HINTETF', 'security_name', 'Hint ETF', 'amount', 100, 'schedule_interval', 1, 'schedule_unit', 'week', 'first_payment_date', (t + 2)::text));
  v_hist := (finance.fn_create_account('{"name":"__hint_hist__","account_type":"cash","currency":"EUR","opening_balance":300}'::jsonb)->>'account_id')::int;
  UPDATE finance.accounts SET opening_balance_date = t - 160, min_balance = 1000, last_reconciled_at = t - 100 WHERE id = v_hist;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in, prev_last_reconciled_at)
  VALUES (v_hist, t - 130, t - 100, 600, 300, 'EUR', 5, 0, -300, 0, NULL);

  -- ---------- 1) Klassen ----------
  v := finance.fn_advisor_hints('finance');
  SELECT e->>'key' INTO v_klow FROM jsonb_array_elements(v) e WHERE e->>'account' = '__hint_low__';
  SELECT e->>'key' INTO v_kfund FROM jsonb_array_elements(v) e WHERE e->>'account' = '__hint_fund__';
  IF v_klow IS DISTINCT FROM 'account_coverage:' || v_low OR v_kfund IS DISTINCT FROM 'savings_funding:' || v_fund THEN
    RAISE EXCEPTION 'FAIL [1 keys]: %', v; END IF;
  IF NOT (v @> jsonb_build_array(jsonb_build_object('key', v_klow, 'class', 'urgent')))
     OR NOT (v @> jsonb_build_array(jsonb_build_object('key', v_kfund, 'class', 'after_plan')))
     OR NOT (v @> jsonb_build_array(jsonb_build_object('key', 'statement_stale:' || v_hist, 'class', 'monthly_check'))) THEN
    RAISE EXCEPTION 'FAIL [1 Klassen]: %', v; END IF;
  -- Bild fuer Konto knapp und Sparkonto-Deckung, keins fuer den veralteten Auszug
  IF (SELECT e->'picture'->>'template' FROM jsonb_array_elements(v) e WHERE e->>'key' = v_klow) IS DISTINCT FROM 'progress'
     OR (SELECT e->'picture'->'data'->'title'->>'value' FROM jsonb_array_elements(v) e WHERE e->>'key' = v_kfund) IS DISTINCT FROM 'finance.account_short.pic_title_funding'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v) e WHERE e->>'kind' = 'statement_stale' AND e ? 'picture') THEN
    RAISE EXCEPTION 'FAIL [1 Bild]: %', v; END IF;
  -- eine offene Vormerkung nennt das Konto -> der Hinweis gehoert zum Eintragen
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, payload, text)
  VALUES ('finance', 'finance', 'erika', 'wealth_building', 'savings_plan', '{"plan":"__hint_fund_plan__","account":"__hint_fund__"}', 'Sparplan anpassen');
  IF NOT (finance.fn_advisor_hints('finance') @> jsonb_build_array(jsonb_build_object('key', v_kfund, 'class', 'entry'))) THEN
    RAISE EXCEPTION 'FAIL [1 entry]: %', finance.fn_advisor_hints('finance'); END IF;
  RAISE NOTICE 'PASS [1 Klassen]';

  -- ---------- 2) Snapshot ohne und mit Entwurf ----------
  v := finance.fn_advisor_snapshot();
  IF NOT (v->'warnings' @> jsonb_build_array(jsonb_build_object('key', v_klow, 'class', 'urgent', 'kind', 'account_coverage')))
     OR NOT (v->'warnings' @> jsonb_build_array(jsonb_build_object('key', v_kfund, 'class', 'entry')))
     OR v->'warnings' @? '$[*] ? (@.class == "monthly_check")' OR v ? 'hints_held'
     OR v->'warnings' @? '$[*] ? (exists (@.picture))' THEN
    RAISE EXCEPTION 'FAIL [2 ohne Entwurf]: %', v->'warnings'; END IF;
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','finance','chat_id','111','section_key','household_basics',
         'topic','Haushalt','section_content','Haushalt laut Daten bestätigt.'));
  v := finance.fn_advisor_snapshot();
  IF jsonb_array_length(v->'warnings') <> 1 OR v->'warnings'->0->>'key' <> v_klow
     OR (v->'hints_held'->>'entry')::int <> 1 OR (v->'hints_held'->>'monthly_check')::int <> 1 OR (v->'hints_held'->>'after_plan')::int <> 0 THEN
    RAISE EXCEPTION 'FAIL [2 mit Entwurf]: %', v; END IF;
  RAISE NOTICE 'PASS [2 Snapshot]';

  -- ---------- 3) DB-eigene Frage der Art hint ----------
  -- pausierter Entwurf (aelter als 2 Stunden): kein Plan-Gespraech -> keine Hinweis-Karte in fremden Gespraechen
  ALTER TABLE agent.advisor_plans DISABLE TRIGGER trg_advisor_plans_touch;
  UPDATE agent.advisor_plans SET updated_at = now() - interval '3 hours' WHERE domain = 'finance' AND status = 'draft';
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [3 pausierter Entwurf]: %', r; END IF;
  -- dieselbe Regel im Snapshot: ein pausierter Entwurf haelt die nicht dringenden Hinweise nicht mehr zurueck
  IF (core.fn_advisor_hint_state('finance')->>'draft_open')::boolean IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [3 pausierter Entwurf gilt im Snapshot als offen]: %', core.fn_advisor_hint_state('finance'); END IF;
  UPDATE agent.advisor_plans SET updated_at = now() WHERE domain = 'finance' AND status = 'draft';
  ALTER TABLE agent.advisor_plans ENABLE TRIGGER trg_advisor_plans_touch;
  -- der Finanz-Entwurf ist frisch, aber gerade geht es um etwas anderes: keine Konto-Karte unter der Antwort eines anderen Beraters
  INSERT INTO core.advisors (domain, plan_context, review_fn, package, advisor_agent)
  VALUES ('__hint_other__', '__hint_other___planning', 'finance.fn_advisor_review', 'finance', 'agent.hint_other_advisor');
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.hint_other_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [3 Hinweis platzt zu einem anderen Berater]: %', r; END IF;
  -- ebenso nach einem Tipp auf dessen Karte (der Knopf-Arm kennt keinen Agenten)
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, answer_key, decided_at)
  VALUES ('111','erika','agent.hint_other_advisor','topic','answered','{"lines":[]}','[{"key":"accept","label":"Gilt so"}]','accept', clock_timestamp()) RETURNING id INTO v_id;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',false));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [3 Hinweis nach fremdem Tipp]: %', r; END IF;
  DELETE FROM agent.chat_prompts WHERE id = v_id;
  DELETE FROM core.advisors WHERE domain = '__hint_other__';
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT TRUE OR r->>'kind' <> 'hint' OR r->'card'->'lines'->0->>'kind' <> 'warning' THEN
    RAISE EXCEPTION 'FAIL [3 Hinweis-Karte]: %', r; END IF;
  v_id := (r->>'prompt_id')::bigint;
  IF (SELECT payload->>'key' FROM agent.chat_prompts WHERE id = v_id) <> v_klow THEN RAISE EXCEPTION 'FAIL [3 key]'; END IF;
  -- die Hinweis-Karte traegt das Bild; Unterschrift = die Warnzeile; dieselben Antwort-Knoepfe, kein Abschalt-Knopf
  IF r->'picture'->>'template' IS DISTINCT FROM 'progress' OR r->'picture'->>'caption' IS DISTINCT FROM r->'card'->'lines'->0->>'text'
     OR (r->'picture'->'buttons_extra')::text LIKE '%cron_off%' OR (SELECT count(*) FROM jsonb_array_elements(r->'buttons') x, jsonb_array_elements(x) b) <> 2 THEN
    RAISE EXCEPTION 'FAIL [3 Hinweis mit Bild]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:later', v_id), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'none' THEN RAISE EXCEPTION 'FAIL [3 spaeter]: %', r; END IF;
  IF finance.fn_advisor_snapshot()->'warnings' @? '$[*] ? (@.class == "urgent")' THEN
    RAISE EXCEPTION 'FAIL [3 stillgelegt fehlt im Snapshot]: %', finance.fn_advisor_snapshot()->'warnings'; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [3 kommt nicht wieder]: %', r; END IF;
  -- Jetzt klaeren: Auftrag an den Berater (Merker zurueck, neue Zeile fuer denselben Hinweis gibt es in diesem Gespraech nicht)
  DELETE FROM core.notification_state WHERE source = 'advisor_hint';
  DELETE FROM agent.chat_prompts WHERE kind = 'hint';
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:now', v_id), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'continue' OR r->'continue'->>'agent' <> 'agent.finance_advisor'
     OR r->'continue'->>'as' <> 'task' THEN
    RAISE EXCEPTION 'FAIL [3 jetzt klaeren]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [3 einmal je Gespraech]: %', r; END IF;
  RAISE NOTICE 'PASS [3 Frage der Art hint]';

  -- ---------- 4) defer per Werkzeug ----------
  r := agent.fn_advisor_defer_hint(jsonb_build_object('domain','finance','chat_id','111','key','account_coverage:999999'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' <> 'unknown_hint' THEN RAISE EXCEPTION 'FAIL [4 unknown_hint]: %', r; END IF;
  r := agent.fn_advisor_defer_hint(jsonb_build_object('domain','finance','chat_id','111','key', v_klow));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'key' <> v_klow THEN RAISE EXCEPTION 'FAIL [4 defer]: %', r; END IF;
  IF finance.fn_advisor_snapshot()->'warnings' @? '$[*] ? (@.class == "urgent")' THEN
    RAISE EXCEPTION 'FAIL [4 stillgelegt]'; END IF;
  RAISE NOTICE 'PASS [4 defer]';

  -- ---------- 5) brennt UND eine Vormerkung nennt das Konto -> urgent mit [Jetzt eintragen] ----------
  DELETE FROM core.notification_state WHERE source = 'advisor_hint';
  DELETE FROM agent.chat_prompts WHERE kind = 'hint';
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, payload, text)
  VALUES ('finance', 'finance', 'erika', 'goals_triggers', 'recurring_transfer', '{"account":"__hint_low__"}', 'Dauerauftrag einrichten');
  v := finance.fn_advisor_hints('finance');
  IF NOT (v @> jsonb_build_array(jsonb_build_object('key', v_klow, 'class', 'urgent', 'pending_entry', true))) THEN
    RAISE EXCEPTION 'FAIL [5 bald + Vormerkung bleibt urgent]: %', v; END IF;
  IF NOT (v @> jsonb_build_array(jsonb_build_object('key', v_kfund, 'class', 'entry'))) THEN
    RAISE EXCEPTION 'FAIL [5 nicht bald + Vormerkung bleibt still]: %', v; END IF;
  IF NOT (finance.fn_advisor_snapshot()->'warnings' @> jsonb_build_array(jsonb_build_object('key', v_klow, 'class', 'urgent'))) THEN
    RAISE EXCEPTION 'FAIL [5 Snapshot zeigt die Warnung]'; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT TRUE OR r->'buttons'->0->0->>'data' NOT LIKE 'q:%:enter' THEN
    RAISE EXCEPTION 'FAIL [5 Karte mit Jetzt eintragen]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', r->'buttons'->0->0->>'data', 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'continue' OR position('enter' IN r->'continue'->>'text') = 0 THEN
    RAISE EXCEPTION 'FAIL [5 Tipp Jetzt eintragen]: %', r; END IF;
  RAISE NOTICE 'PASS [5 brennt trotz Vormerkung]';

  -- ---------- 5b) die Vormerkung stammt aus dem Entwurf neben gueltigem Plan (planned): kein [Jetzt eintragen], das ins Leere fuehrt ----------
  DELETE FROM agent.chat_prompts WHERE kind = 'hint';
  DELETE FROM agent.handoff_tasks WHERE domain = 'finance';
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, payload, text, status)
  VALUES ('finance', 'finance', 'erika', 'goals_triggers', 'recurring_transfer', '{"account":"__hint_low__"}', 'Dauerauftrag im Entwurf', 'planned'),
         ('finance', 'finance', 'erika', 'wealth_building', 'savings_plan', '{"account":"__hint_fund__"}', 'Sparplan im Entwurf', 'planned');
  v := finance.fn_advisor_hints('finance');
  IF NOT (v @> jsonb_build_array(jsonb_build_object('key', v_klow, 'class', 'urgent', 'pending_entry', false, 'planned_entry', true)))
     OR NOT (v @> jsonb_build_array(jsonb_build_object('key', v_kfund, 'class', 'entry', 'pending_entry', false, 'planned_entry', true))) THEN
    RAISE EXCEPTION 'FAIL [5b planned ist nicht eintragbar, erklaert den Hinweis aber]: %', v; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT TRUE OR (r->'buttons'->0->0->>'data' LIKE 'q:%:now') IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [5b Karte mit Jetzt klaeren]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', r->'buttons'->0->0->>'data', 'chat_id','111','chat_type','private'));
  IF (r->>'then' = 'continue' AND position('only after publishing' IN r->'continue'->>'text') > 0) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [5b Auftrag nennt den vereinbarten Eintrag]: %', r; END IF;
  -- ein eintragbarer Eintrag daneben: [Jetzt eintragen] gilt wieder
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, payload, text)
  VALUES ('finance', 'finance', 'erika', 'goals_triggers', 'recurring_transfer', '{"account":"__hint_low__"}', 'Dauerauftrag im Plan');
  IF NOT (finance.fn_advisor_hints('finance') @> jsonb_build_array(jsonb_build_object('key', v_klow, 'pending_entry', true, 'planned_entry', false))) THEN
    RAISE EXCEPTION 'FAIL [5b eintragbar daneben]: %', finance.fn_advisor_hints('finance'); END IF;
  -- wie die Liste zaehlen: gerade beansprucht ist nicht eintragbar (und nicht "erst nach dem Veroeffentlichen"), ein abgelaufener Claim schon
  DELETE FROM agent.handoff_tasks WHERE text = 'Dauerauftrag im Entwurf';
  UPDATE agent.handoff_tasks SET status = 'working', claimed_at = now() WHERE text = 'Dauerauftrag im Plan';
  IF NOT (finance.fn_advisor_hints('finance') @> jsonb_build_array(jsonb_build_object('key', v_klow, 'pending_entry', false, 'planned_entry', false))) THEN
    RAISE EXCEPTION 'FAIL [5b laufender Claim]: %', finance.fn_advisor_hints('finance'); END IF;
  UPDATE agent.handoff_tasks SET claimed_at = now() - interval '3 hours' WHERE text = 'Dauerauftrag im Plan';
  IF NOT (finance.fn_advisor_hints('finance') @> jsonb_build_array(jsonb_build_object('key', v_klow, 'pending_entry', true, 'planned_entry', false))) THEN
    RAISE EXCEPTION 'FAIL [5b abgelaufener Claim]: %', finance.fn_advisor_hints('finance'); END IF;
  -- vom Entwurf ersetzt: es gilt der Ersatz, nicht die alte Vormerkung und nicht "nichts vereinbart"
  UPDATE agent.handoff_tasks SET status = 'open', replaced_by_plan_id = (SELECT id FROM agent.advisor_plans WHERE domain = 'finance' AND status = 'draft')
   WHERE text = 'Dauerauftrag im Plan';
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, payload, text, status)
  VALUES ('finance', 'finance', 'erika', 'goals_triggers', 'recurring_transfer', '{"account":"__hint_low__"}', 'Dauerauftrag im Entwurf', 'planned');
  IF NOT (finance.fn_advisor_hints('finance') @> jsonb_build_array(jsonb_build_object('key', v_klow, 'pending_entry', false, 'planned_entry', true))) THEN
    RAISE EXCEPTION 'FAIL [5b ersetzt]: %', finance.fn_advisor_hints('finance'); END IF;
  -- Karte steht offen, der Plan wird veroeffentlicht, dann der Tipp: der Auftrag folgt dem heutigen Stand
  DELETE FROM agent.chat_prompts WHERE kind = 'hint';
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->'buttons'->0->0->>'data' LIKE 'q:%:now') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [5b Karte vor dem Veroeffentlichen]: %', r; END IF;
  UPDATE agent.handoff_tasks SET status = 'open' WHERE text = 'Dauerauftrag im Entwurf';
  r := core.fn_dispatch_callback(jsonb_build_object('data', r->'buttons'->0->0->>'data', 'chat_id','111','chat_type','private'));
  IF (r->>'then' = 'continue' AND position('handoff overview' IN r->'continue'->>'text') > 0
      AND position('only after publishing' IN r->'continue'->>'text') = 0) IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [5b Tipp nach dem Veroeffentlichen]: %', r; END IF;
  RAISE NOTICE 'PASS [5b Vormerkung im Entwurf]';
END $$;

-- ---------- 6) Dringlichkeit und Karten-Datum = erster Tag, an dem Geld fehlt (nicht der tiefste Stand); Betrag = groesste Luecke ----------
DO $$
DECLARE
  t       date := core.fn_today();
  v       jsonb;
  e       jsonb;
  v_week  int;
  v_buf   int;
BEGIN
  -- woechentliche Abbuchung: in 3 Tagen im Minus, jede weitere Woche tiefer (der tiefste Stand liegt weit hinten)
  v_week := (finance.fn_create_account('{"name":"__hint_week__","account_type":"cash","currency":"EUR","opening_balance":100}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_add_recurring_payment(v_week, -500, '__hint_week_rate__', 1::smallint, 'week'::finance.schedule_unit, NULL::smallint, t + 3, t + 3, NULL, NULL, NULL);
  -- mit Auszug und eigenem Puffer 80: nach der ersten Abbuchung (Stand 50) unter dem Puffer, nach der vierten bei -100 -> Luecke 180
  v_buf := (finance.fn_create_account('{"name":"__hint_buf__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_buf, 100, t - 40, 'other');
  UPDATE finance.accounts SET min_balance = 80 WHERE id = v_buf;
  PERFORM finance.fn_add_recurring_payment(v_buf, -50, '__hint_buf_rate__', 1::smallint, 'week'::finance.schedule_unit, NULL::smallint, t + 5, t + 5, NULL, NULL, NULL);
  PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_buf, 'confirmed_balance', 100, 'reconciliation_date', (t - 5)::text));
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in, prev_last_reconciled_at)
  VALUES (v_buf, t - 34, t - 5, 100, 100, 'EUR', 1, 1, 0, 0, NULL);

  v := finance.fn_advisor_hints('finance');
  SELECT x INTO e FROM jsonb_array_elements(v) x WHERE x->>'key' = 'account_coverage:' || v_week;
  IF e->>'class' IS DISTINCT FROM 'urgent' OR (e->>'due_soon')::boolean IS DISTINCT FROM true
     OR (e->>'runs_out_on')::date IS DISTINCT FROM t + 3 OR (e->>'lowest_on')::date <= t + 3
     OR (e->'params'->>'date')::date IS DISTINCT FROM t + 3
     -- groesste Luecke bis zum Horizont: 5 Abbuchungen (2400 im Minus) plus der Standard-Puffer, den die Vorschau ohne Auszug verlangt
     OR (e->'params'->>'amount')::numeric IS DISTINCT FROM 2400 + (finance.fn_account_outlook(v_week)->>'buffer')::numeric THEN
    RAISE EXCEPTION 'FAIL [6a woechentlich: ab dem ersten Fehltag dringend, Karte mit diesem Datum und der groessten Luecke]: %', e; END IF;
  SELECT x INTO e FROM jsonb_array_elements(v) x WHERE x->>'key' = 'account_coverage:' || v_buf;
  IF e->>'class' IS DISTINCT FROM 'urgent' OR (e->>'runs_out_on')::date IS DISTINCT FROM t + 5 OR (e->>'lowest_on')::date <= t + 5
     OR (e->'params'->>'date')::date IS DISTINCT FROM t + 5 OR (e->'params'->>'amount')::numeric IS DISTINCT FROM 180 THEN
    RAISE EXCEPTION 'FAIL [6b mit Auszug: erster Tag unter dem Puffer]: %', e; END IF;

  -- die Grenze misst am ersten Fehltag: mit 2 Tagen ist ein Fehlbetrag in 3 Tagen nicht mehr bald
  UPDATE core.config SET value = '2' WHERE category = 'advisor' AND key = 'handoff_urgent_days';
  SELECT x INTO e FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) x WHERE x->>'key' = 'account_coverage:' || v_week;
  IF (e->>'due_soon')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [6c Grenze 2 Tage]: %', e; END IF;
  RAISE NOTICE 'PASS [6 erster Fehltag]';
END $$;

-- ---------- 7) Offene Karte: heutige Werte statt der vom Anlegen; geloest/stillgelegt/ruhend -> zurueckgezogen ----------
-- bringt das Konto per Buchung auf den Stand p_to
CREATE FUNCTION pg_temp.hint_balance(p_acc int, p_to numeric) RETURNS void LANGUAGE sql AS $$
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category)
  SELECT p_acc, p_to - sum(x.amount), core.fn_today(), 'other' FROM finance.transactions x WHERE x.account_id = p_acc;
$$;
-- Unter einer Antwort kommt eine Frage nicht wieder (test_chat_prompts S15). Hier trat sie hinter eine andere Karte und ist nach deren Tipp dran.
CREATE FUNCTION pg_temp.turn(p_id bigint, p_since timestamptz) RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN
  UPDATE agent.chat_prompts SET status = 'queued', payload = payload - 'parked_at' WHERE id = p_id;
  RETURN core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',false,'agent','','run_started_at',p_since));
END $f$;

DO $$
DECLARE
  t      date := core.fn_today();
  v_acc  int;
  v_key  text;
  v_h    jsonb;
  r      jsonb;
  v_id   bigint;
  v_old  text;
  v_cap  text;
  v_amt  text;
  v_t0   timestamptz;
  v_plan int := (SELECT id FROM agent.advisor_plans WHERE domain = 'finance' AND status = 'draft');
BEGIN
  UPDATE core.config SET value = '30' WHERE category = 'advisor' AND key = 'handoff_urgent_days';
  DELETE FROM agent.chat_prompts;
  DELETE FROM agent.handoff_tasks;
  DELETE FROM core.notification_state WHERE source = 'advisor_hint';
  -- nur ein Konto brennt
  UPDATE finance.accounts SET status = 'closed' WHERE name LIKE '\_\_hint\_%' AND account_type = 'cash';
  v_acc := (finance.fn_create_account('{"name":"__hint_live__","account_type":"cash","currency":"EUR","opening_balance":100}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_add_recurring_payment(v_acc, -500, '__hint_live_miete__', 1::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 3, t + 3, NULL, NULL, NULL);
  PERFORM finance.fn_add_recurring_payment(v_acc, 2000, '__hint_live_gehalt__', 1::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 20, t + 20, NULL, NULL, NULL);
  v_key := 'account_coverage:' || v_acc;
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('finance.hint.account_short', 'de', 'Es fehlen {amount}', 'finance')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;

  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  v_old := r->'picture'->'data'->>'headline';
  v_cap := r->'picture'->>'caption';
  IF (SELECT payload->>'key' FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM v_key THEN RAISE EXCEPTION 'FAIL [7 Aufbau]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7001, 'photo', true));

  -- a) der Stand aendert sich, sie ist wieder dran: dieselbe Frage kommt mit den heutigen Werten (Karte, Bild, Auftrag)
  PERFORM pg_temp.hint_balance(v_acc, 40);
  SELECT x INTO v_h FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) x WHERE x->>'key' = v_key;
  v_amt := core.fn_fmt_money((v_h->'params'->>'amount')::numeric, 'EUR', 'de');
  v_t0 := clock_timestamp();
  r := pg_temp.turn(v_id, v_t0);
  IF (r->>'send')::boolean IS NOT TRUE OR (r->>'prompt_id')::bigint IS DISTINCT FROM v_id OR (r->>'resend')::boolean IS NOT TRUE
     OR r->'picture'->'data'->>'headline' IS NOT DISTINCT FROM v_old
     OR (SELECT card->'lines'->0->'params'->>'amount' FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM v_amt THEN
    RAISE EXCEPTION 'FAIL [7a Karte mit heutigem Betrag %]: %', v_amt, r; END IF;
  -- unter dem alten Bild bleibt der alte Text stehen
  IF r->'stale'->0->>'caption' IS DISTINCT FROM v_cap OR r->'picture'->>'caption' IS NOT DISTINCT FROM v_cap THEN
    RAISE EXCEPTION 'FAIL [7a Text der alten Nachricht]: %', r; END IF;
  IF r->'picture'->>'caption' IS DISTINCT FROM r->'card'->'lines'->0->>'text'
     OR (SELECT card->'picture'->'data' FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM v_h->'picture'->'data'
     OR (SELECT position(v_h->'params'->>'amount' IN payload->>'summary') FROM agent.chat_prompts WHERE id = v_id) = 0
     OR (SELECT payload->>'photo' FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'FAIL [7a Bild, Auftrag, Foto-Merker]: %', (SELECT to_jsonb(c) FROM agent.chat_prompts c WHERE id = v_id); END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7002, 'photo', true));

  -- e) Als Text zeigen: heutige Werte, danach bleibt es Text
  PERFORM pg_temp.hint_balance(v_acc, 30);
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:text', v_id), 'chat_id','111','chat_type','private'));
  IF r->>'then' IS DISTINCT FROM 'text' THEN RAISE EXCEPTION 'FAIL [7e Tipp]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','text_only',true));
  SELECT x INTO v_h FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) x WHERE x->>'key' = v_key;
  IF (r->>'send')::boolean IS NOT TRUE OR r ? 'picture'
     OR (SELECT card->'lines'->0->'params'->>'amount' FROM agent.chat_prompts WHERE id = v_id)
        IS DISTINCT FROM core.fn_fmt_money((v_h->'params'->>'amount')::numeric, 'EUR', 'de') THEN
    RAISE EXCEPTION 'FAIL [7e Text mit heutigen Werten]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7003, 'photo', false));
  r := pg_temp.turn(v_id, clock_timestamp());
  IF (r->>'send')::boolean IS NOT TRUE OR r ? 'picture' THEN RAISE EXCEPTION 'FAIL [7e bleibt Text]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7004, 'photo', false));

  -- b) geloest: die Karte kommt nicht wieder, die alte Nachricht verliert ihre Knoepfe; brennt es wieder, kommt sie neu
  PERFORM pg_temp.hint_balance(v_acc, 9000);
  v_t0 := clock_timestamp();
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor','run_started_at',v_t0));
  IF (r->>'send')::boolean IS NOT FALSE OR r->'stale_message_ids' IS DISTINCT FROM '[7004]'::jsonb
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM 'superseded' THEN
    RAISE EXCEPTION 'FAIL [7b geloest]: %', r; END IF;
  PERFORM pg_temp.hint_balance(v_acc, 100);
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT TRUE OR (r->>'prompt_id')::bigint IS NOT DISTINCT FROM v_id THEN
    RAISE EXCEPTION 'FAIL [7b brennt wieder]: %', r; END IF;
  v_id := (r->>'prompt_id')::bigint;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7005, 'photo', true));

  -- c) das Plan-Gespraech ruht: keine Karte in anderen Gespraechen; geht es weiter, kommt sie mit heutigen Werten
  ALTER TABLE agent.advisor_plans DISABLE TRIGGER trg_advisor_plans_touch;
  UPDATE agent.advisor_plans SET updated_at = now() - interval '3 hours' WHERE id = v_plan;
  v_t0 := clock_timestamp();
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor','run_started_at',v_t0));
  IF (r->>'send')::boolean IS NOT FALSE OR r->'stale_message_ids' IS DISTINCT FROM '[7005]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [7c ruht]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [7c ruht weiter]: %', r; END IF;
  PERFORM pg_temp.hint_balance(v_acc, 60);
  UPDATE agent.advisor_plans SET updated_at = now() WHERE id = v_plan;
  ALTER TABLE agent.advisor_plans ENABLE TRIGGER trg_advisor_plans_touch;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  SELECT x INTO v_h FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) x WHERE x->>'key' = v_key;
  IF (r->>'send')::boolean IS NOT TRUE
     OR (SELECT card->'lines'->0->'params'->>'amount' FROM agent.chat_prompts WHERE id = v_id)
        IS DISTINCT FROM core.fn_fmt_money((v_h->'params'->>'amount')::numeric, 'EUR', 'de') THEN
    RAISE EXCEPTION 'FAIL [7c geht weiter]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7006, 'photo', true));

  -- d) Tipp auf eine alte Karte: der Auftrag nennt den heutigen Betrag; ist es geloest, ist die Frage veraltet
  PERFORM pg_temp.hint_balance(v_acc, 9000);
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:now', v_id), 'chat_id','111','chat_type','private'));
  IF r->>'reason' IS DISTINCT FROM 'outdated' OR r->>'then' IS DISTINCT FROM 'next' OR (r->'edit'->>'keep_text')::boolean IS NOT TRUE
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM 'superseded' THEN
    RAISE EXCEPTION 'FAIL [7d geloest]: %', r; END IF;
  PERFORM pg_temp.hint_balance(v_acc, 100);
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7007, 'photo', true));
  PERFORM pg_temp.hint_balance(v_acc, 20);
  SELECT x INTO v_h FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) x WHERE x->>'key' = v_key;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:now', v_id), 'chat_id','111','chat_type','private'));
  IF r->>'then' IS DISTINCT FROM 'continue' OR position(v_h->'params'->>'amount' IN r->'continue'->>'text') = 0 THEN
    RAISE EXCEPTION 'FAIL [7d Auftrag mit heutigem Betrag]: %', r; END IF;

  -- f) per Werkzeug stillgelegt, waehrend die Karte offen ist: kommt nicht wieder
  DELETE FROM agent.chat_prompts;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7008, 'photo', true));
  r := agent.fn_advisor_defer_hint(jsonb_build_object('domain','finance','chat_id','111','key', v_key));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [7f stilllegen]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [7f stillgelegt]: %', r; END IF;

  -- g) eine Auswahl des Beraters stellt die Karte zurueck in die Schlange: auch von dort kommt sie nur mit heutigen Werten,
  --    die fruehere Nachricht verliert ihre Knoepfe; inzwischen geloest -> zurueckgezogen
  DELETE FROM core.notification_state WHERE source = 'advisor_hint';
  DELETE FROM agent.chat_prompts;
  PERFORM pg_temp.hint_balance(v_acc, 100);
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7010, 'photo', true));
  v_cap := r->'picture'->>'caption';
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options','["Ja","Nein"]'));
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', r->>'prompt_id', 'message_id', 7011));
  PERFORM pg_temp.hint_balance(v_acc, 50);
  SELECT x INTO v_h FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) x WHERE x->>'key' = v_key;
  v_t0 := clock_timestamp();
  UPDATE agent.chat_prompts SET sent_at = v_t0 - interval '1 second' WHERE message_id = 7011;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor','run_started_at',v_t0));
  IF (r->>'send')::boolean IS NOT FALSE OR r->'stale_message_ids' IS DISTINCT FROM '[7011]'::jsonb THEN RAISE EXCEPTION 'FAIL [7g unter der Antwort]: %', r; END IF;
  v_t0 := clock_timestamp();
  r := pg_temp.turn(v_id, v_t0);
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_id OR r->'stale_message_ids' IS DISTINCT FROM '[7010]'::jsonb
     OR r->'stale'->0->>'caption' IS DISTINCT FROM v_cap
     OR (SELECT card->'lines'->0->'params'->>'amount' FROM agent.chat_prompts WHERE id = v_id)
        IS DISTINCT FROM core.fn_fmt_money((v_h->'params'->>'amount')::numeric, 'EUR', 'de') THEN
    RAISE EXCEPTION 'FAIL [7g aus der Schlange]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7012, 'photo', true));
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options','["Ja","Nein"]'));
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', r->>'prompt_id', 'message_id', 7013));
  -- dahinter wartet eine andere Frage: sie ist dran, sobald die geloeste Karte zurueckgezogen ist
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, ord, card, options, payload)
  VALUES ('111','erika','agent.finance_advisor','hint','queued', 9, '{"lines":[{"kind":"text","text":"Wartet"}]}', '[{"key":"now","label":"A"}]', '{"label":"wartet"}');
  UPDATE agent.chat_prompts SET batch_id = (SELECT batch_id FROM agent.chat_prompts WHERE id = v_id) WHERE payload->>'label' = 'wartet';
  PERFORM pg_temp.hint_balance(v_acc, 9000);
  v_t0 := clock_timestamp();
  UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'o1', decided_at = clock_timestamp() WHERE message_id = 7013;
  r := pg_temp.turn(v_id, v_t0);
  IF r->'card'->'lines'->0->>'text' IS DISTINCT FROM 'Wartet' OR r->'stale_message_ids' IS DISTINCT FROM '[7012]'::jsonb
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM 'superseded' THEN
    RAISE EXCEPTION 'FAIL [7g geloest in der Schlange]: %', r; END IF;

  -- h) ein Tipp laesst die Knoepfe der Nachricht gelten, auch wenn inzwischen ein anderer Knopf auf die Karte gehoerte
  DELETE FROM agent.chat_prompts;
  PERFORM pg_temp.hint_balance(v_acc, 100);
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7020, 'photo', true));
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, payload, text)
  VALUES ('finance', 'finance', 'erika', 'goals_triggers', 'recurring_transfer', '{"account":"__hint_live__"}', 'Dauerauftrag einrichten');
  PERFORM core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:text', v_id), 'chat_id','111','chat_type','private'));
  IF (SELECT options->0->>'key' FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM 'now' THEN
    RAISE EXCEPTION 'FAIL [7h Knoepfe nach dem Tipp]: %', (SELECT options FROM agent.chat_prompts WHERE id = v_id); END IF;
  DELETE FROM agent.handoff_tasks;

  -- i) Plan eben veroeffentlicht, Warnung unbeantwortet: die Karte bleibt; ruht das Gespraech danach, geht sie
  UPDATE agent.advisor_plans SET status = 'active' WHERE id = v_plan;
  r := pg_temp.turn(v_id, clock_timestamp());
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_id THEN RAISE EXCEPTION 'FAIL [7i eben veroeffentlicht]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7021));
  ALTER TABLE agent.advisor_plans DISABLE TRIGGER trg_advisor_plans_touch;
  UPDATE agent.advisor_plans SET updated_at = now() - interval '3 hours' WHERE id = v_plan;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [7i spaeter]: %', r; END IF;
  UPDATE agent.advisor_plans SET updated_at = now(), status = 'draft' WHERE id = v_plan;
  ALTER TABLE agent.advisor_plans ENABLE TRIGGER trg_advisor_plans_touch;

  -- j) ein unlesbarer Hinweis zieht nur die Karte zurueck und haelt die Schlange nicht an
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7022));
  EXECUTE format($f$CREATE FUNCTION finance.fn_test_bad_hints(p text) RETURNS jsonb LANGUAGE sql AS
    $b$ SELECT '[{"key":"%s","class":"urgent","params":{"amount":"kaputt"}}]'::jsonb $b$ $f$, v_key);
  UPDATE core.advisors SET hints_fn = 'finance.fn_test_bad_hints' WHERE domain = 'finance';
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'ok')::boolean IS NOT TRUE OR (r->>'send')::boolean IS NOT FALSE
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) IS DISTINCT FROM 'superseded' THEN
    RAISE EXCEPTION 'FAIL [7j unlesbar]: %', r; END IF;
  UPDATE core.advisors SET hints_fn = 'finance.fn_advisor_hints' WHERE domain = 'finance';

  -- k) wer den Plan nicht mehr schreiben darf, bekommt die Karte nicht wieder (sie traegt Kontostaende)
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  IF v_id IS NULL THEN RAISE EXCEPTION 'FAIL [7k Aufbau]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7023));
  UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,0,role}', '"child"') WHERE name = 'family';
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [7k Recht entzogen]: %', r; END IF;
  UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,0,role}', '"owner"') WHERE name = 'family';

  -- l) ein Tipp, der die Frage offen laesst, aendert die gespeicherte Karte nicht: die Nachricht im Chat traegt noch den alten Text
  DELETE FROM agent.chat_prompts;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','replied',true,'agent','agent.finance_advisor'));
  v_id := (r->>'prompt_id')::bigint;
  v_cap := r->'picture'->>'caption';
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 7030, 'photo', true));
  PERFORM pg_temp.hint_balance(v_acc, 10);
  UPDATE core.prompt_kinds SET answer_fn = 'finance.fn_test_missing' WHERE kind = 'hint';
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:now', v_id), 'chat_id','111','chat_type','private'));
  UPDATE core.prompt_kinds SET answer_fn = 'core.fn_prompt_answer_hint' WHERE kind = 'hint';
  v_t0 := clock_timestamp();
  r := pg_temp.turn(v_id, v_t0);
  IF r->'stale'->0->>'caption' IS DISTINCT FROM v_cap OR r->'picture'->>'caption' IS NOT DISTINCT FROM v_cap THEN
    RAISE EXCEPTION 'FAIL [7l alte Nachricht nach fehlgeschlagenem Tipp]: %', r; END IF;

  -- m) hinter der letzten Themen-Karte wartet nur ein Hinweis: der Berater macht weiter (der Hinweis kann wegfallen)
  UPDATE agent.chat_prompts SET status = 'queued' WHERE id = v_id;
  r := agent.fn_prompt_answer_topic(jsonb_build_object('key','accept','chat_id','111','lang','de',
         'prompt', jsonb_build_object('id', 0, 'agent', 'agent.finance_advisor', 'payload', '{"section_key":"household_basics","topics":[]}'::jsonb)));
  IF r->>'then' IS DISTINCT FROM 'continue' THEN RAISE EXCEPTION 'FAIL [7m Gespraech geht weiter]: %', r; END IF;
  RAISE NOTICE 'PASS [7 offene Karte bleibt aktuell]';
END $$;

ROLLBACK;
