-- tests/db/finance/test_fn_balance_order_morning.sql
-- finance.fn_balance_order_morning, _changes, _item, _wait, _told, _open_item: wer wann welche Frage zum Dauerauftrag bekommt, und wann nicht.
--   Ausgangslage: Haushaltskonto mit 1.465,98 im Monat; mit 50 Puffer auf volle 50 sind das 1.550. Die Texte prueft test_fn_balance_order_card.sql.
--   Nie am selben Tag wie „Geld wird knapp“, in beiden Richtungen; die Warnung kommt aus einer einmaligen Abbuchung, die den Bedarf nicht aendert.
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
DELETE FROM core.advisors WHERE domain = 'finance';
INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, hints_fn)
VALUES ('finance', 'financial_planning', 'finance.fn_advisor_review', 'agent.finance_advisor', 'finance', 'finance.fn_advisor_hints');
-- Monatstag erst nach dieser Rechnung: kaeme der Auftrag vorher an (Monatsende), reichte das Geld bis zum naechsten Eingang
CREATE FUNCTION pg_temp.late() RETURNS int LANGUAGE sql AS $$ SELECT LEAST(28, extract(day FROM CURRENT_DATE + 10)::int) $$;
-- in zwei Tagen gehen einmal 3.000 ab: das Konto wird knapp; alle anderen haben genug
CREATE FUNCTION pg_temp.bill(p_acc int) RETURNS void LANGUAGE sql AS $$
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) SELECT a.id, 20000, CURRENT_DATE - 50, 'other' FROM finance.accounts a WHERE a.status = 'active' AND a.id <> p_acc;
  SELECT finance.fn_add_recurring_payment(p_acc, -3000, 'Rechnung', 1::smallint, 'month', NULL::smallint, CURRENT_DATE + 2, CURRENT_DATE + 2, CURRENT_DATE + 3, NULL, NULL) $$;

-- meldet der Plan-Waechter den Punkt jetzt? Danach gesendet
CREATE FUNCTION pg_temp.funding(p_key text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE a jsonb := (SELECT e FROM jsonb_array_elements(core.fn_advisor_review_evaluate('finance')->'alerts') e WHERE e->>'metric_key' = p_key);
BEGIN
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_advisor_funding_alerts()) e WHERE e->>'metric_key' = p_key) THEN RETURN 'kein Punkt'; END IF;
  PERFORM core.fn_morning_done(jsonb_build_object('sent', true, 'latches', a->'_latched')) WHERE a IS NOT NULL;
  RETURN CASE WHEN a IS NULL THEN 'still' ELSE 'gemeldet' END;
END $$;

DO $$
DECLARE h int; g int; x int; o int; c record; r jsonb; s int; v_root int; v_key text;
BEGIN
  -- (1) Schalter aus: nichts; an: eine Frage, nur beim Owner; am selben und naechsten Tag nicht noch einmal
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400);
    PERFORM pg_temp.sw('remind_balance_order', false);
    PERFORM pg_temp.eq(pg_temp.morning(), NULL, '1 aus');
    PERFORM pg_temp.eq((SELECT count(*)::text FROM finance.balance_order_notices), '0', '1 aus, keine Zeile');
    PERFORM pg_temp.sw('remind_balance_order', true);
    PERFORM pg_temp.eq(pg_temp.morning('__bo_p__'), NULL, '1 Partner');
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto up 1550 #1', '1 Frage');
    PERFORM pg_temp.eq((SELECT format('%s|%s|%s|%s', n.source_account_id = g, n.person_id, n.status, n.told_on = CURRENT_DATE) FROM finance.balance_order_notices n), 't|__bo_o__|asked|t', '1 Zeile');
    PERFORM pg_temp.eq((SELECT format('%s|%s|%s|%s|%s', q.kind, q.status, q.agent, q.payload->'item'->>'new_amount', q.card->'extra_buttons'->0->>'data') FROM pg_temp.q() q),
                       'balance_order|queued|agent.finance|1550|cron_off:remind_balance_order', '1 Karte');
    PERFORM pg_temp.eq(pg_temp.morning(), NULL, '1 zweimal');
    PERFORM pg_temp.later(1);
    PERFORM pg_temp.eq(pg_temp.morning(), NULL, '1 naechster Tag');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (2) ohne Antwort: zweite Frage nach 7 Tagen mit der ersten Karte, keine dritte. Die alte Nachricht zeigt noch das gewaehlte Konto: ihr Ja gilt nicht mehr,
  --     sonst ginge das Geld vom vorgeschlagenen ab
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(2500); x := pg_temp.giro(2800, 'Gehaltskonto');
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto new 1550 #1', '2 erste');
    PERFORM pg_temp.tap('other'); PERFORM pg_temp.tap('src_' || g); PERFORM pg_temp.tap('calc');
    PERFORM pg_temp.eq((SELECT format('%s %s', n.source_account_id = g, (SELECT q.payload->>'view' FROM pg_temp.q() q)) FROM finance.balance_order_notices n), 't calc', '2 gewaehlt');
    s := (pg_temp.q()).id; UPDATE agent.chat_prompts SET message_id = id WHERE id = s;
    PERFORM pg_temp.later(6);
    PERFORM pg_temp.eq(pg_temp.morning(), NULL, '2 nach 6 Tagen');
    PERFORM pg_temp.later(2);
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto new 1550 #2', '2 zweite');
    PERFORM pg_temp.eq((SELECT format('%s %s %s', n.source_account_id = x, (SELECT q.payload ? 'view' FROM pg_temp.q() q), (SELECT count(*) FROM agent.chat_prompts WHERE kind = 'balance_order' AND status IN ('open', 'queued')))
                          FROM finance.balance_order_notices n), 't f 1', '2 erste Karte');
    PERFORM pg_temp.eq(core.fn_answer_chat_prompt(jsonb_build_object('data', format('q:%s:yes', s), 'chat_id', '7711', 'chat_type', 'private'))->>'reason', 'outdated', '2 Ja auf der alten Karte');
    PERFORM pg_temp.eq((SELECT count(*)::text FROM finance.recurring_payments WHERE target_account_id = h), '0', '2 nichts geschrieben');
    PERFORM pg_temp.later(30);
    PERFORM pg_temp.eq(pg_temp.morning(), NULL, '2 keine dritte');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (3) Senden gescheitert: dieselbe Frage am selben Zaehler
  BEGIN
    o := pg_temp.ord(pg_temp.giro(), pg_temp.haus(), 1400);
    PERFORM pg_temp.eq(pg_temp.morning('__bo_o__', false), 'Haushaltskonto up 1550 #1', '3 gescheitert');
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto up 1550 #1', '3 wieder dran');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (4) anderer Betrag (100 mehr: 1.615,98 -> 1.650): die alte Zeile und ihre Frage sind weg, eine neue kommt
  BEGIN
    h := pg_temp.haus(); o := pg_temp.ord(pg_temp.giro(3500), h, 1400);
    PERFORM pg_temp.morning(); s := (pg_temp.q()).id;
    PERFORM pg_temp.pay(h, 'Kita', -100); PERFORM pg_temp.later(1);
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto up 1650 #1', '4 neuer Betrag');
    PERFORM pg_temp.eq((SELECT count(*) || ' ' || (SELECT status FROM agent.chat_prompts WHERE id = s) FROM finance.balance_order_notices), '1 superseded', '4 eine Zeile');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (5) Nein sperrt Richtung und Betrag, bei „fehlt“ das Konto; Ja nur denselben Auftrag und nur als juengste Antwort
  FOR c IN SELECT * FROM (VALUES ('up', 1550, 'kept', NULL), ('up', 1600, 'kept', 'Haushaltskonto up 1550 #1'), ('down', 1550, 'kept', 'Haushaltskonto up 1550 #1'),
                                 ('up', 1550, 'taken', NULL), ('up', 1550, 'taken, danach 1600', 'Haushaltskonto up 1550 #1'),
                                 ('up', 1550, 'taken, anderer Auftrag', 'Haushaltskonto up 1550 #1')) v(dir, amount, what, want) LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400);
      INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, order_root_id, person_id, status, answered_at)
      VALUES (h, c.dir, c.amount, g, CASE WHEN c.what LIKE '%anderer%' THEN pg_temp.pay(g, 'Miete', -1) ELSE o END, '__bo_o__', split_part(c.what, ',', 1), now() - interval '9 days');
      IF c.what LIKE '%danach%' THEN
        INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id, status, answered_at) VALUES (h, 'up', 1600, g, '__bo_o__', 'taken', now() - interval '5 days');
      END IF;
      PERFORM pg_temp.eq(pg_temp.morning(), c.want, format('5 %s %s %s', c.dir, c.amount, c.what));
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro();
    INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id, status, answered_at) VALUES (h, 'new', 1600, g, '__bo_o__', 'kept', now() - interval '90 days');
    PERFORM pg_temp.eq(pg_temp.morning(), NULL, '5 fehlt, ganzes Konto');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  -- Ja zu „fehlt“: still, solange der neue Auftrag laeuft; gibt es ihn nicht mehr, fehlt er wieder
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro();
    PERFORM pg_temp.morning(); PERFORM pg_temp.tap('yes'); PERFORM pg_temp.later(1);
    PERFORM pg_temp.eq((SELECT status FROM finance.balance_order_notices), 'taken', '5 fehlt, Ja');
    PERFORM pg_temp.eq(pg_temp.morning(), NULL, '5 fehlt, Ja, Auftrag laeuft');
    DELETE FROM finance.recurring_payments WHERE target_account_id = h;
    PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto new 1550 #1', '5 fehlt, Ja, Auftrag weg');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (6) Empfaenger: der Partner nur mit eigenem Quellkonto und Ziel im Haushalt oder eigenem; Kinder nie; er hat eine Fusszeile statt des Knopfs
  FOR c IN SELECT * FROM (VALUES ('__bo_p__', NULL, '__bo_p__'), ('__bo_p__', '__bo_p__', '__bo_p__'), ('__bo_p__', '__bo_o__', '__bo_o__'), ('__bo_p__', '__bo_k__', '__bo_o__'),
                                 (NULL, '__bo_p__', '__bo_o__'), ('__bo_o__', NULL, '__bo_o__')) v(src, target, want) LOOP
    BEGIN
      h := pg_temp.haus('Haushaltskonto', 'Musterbank', c.target); o := pg_temp.ord(pg_temp.giro(2800, 'Girokonto', 'Lindenbank', c.src), h, 1400);
      PERFORM pg_temp.eq(pg_temp.morning(c.want), 'Haushaltskonto up 1550 #1', format('6 %s -> %s', c.src, c.target));
      PERFORM pg_temp.eq(pg_temp.morning(CASE c.want WHEN '__bo_o__' THEN '__bo_p__' ELSE '__bo_o__' END), NULL, format('6 %s -> %s, der andere', c.src, c.target));
      PERFORM pg_temp.eq((SELECT bool_or(l->>'key' = 'core.reminders.card_footer')::text FROM jsonb_array_elements((pg_temp.q(core.fn_person_chat_id(c.want)::text)).card->'lines') l),
                         (c.want = '__bo_p__')::text, format('6 %s Fusszeile', c.want));
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  -- Partner ohne verbundenen Chat: die Frage geht an den Owner, auch bei „fehlt“; sein Ja gilt
  FOR c IN SELECT * FROM (VALUES (true, 'Haushaltskonto up 1550 #1'), (false, 'Haushaltskonto new 1550 #1')) v(has, want) LOOP
    BEGIN
      UPDATE agent.core_contexts SET metadata = metadata #- '{facts,persons,1,telegram_user_id}' WHERE name = 'family';
      IF core.fn_person_chat_id('__bo_p__') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [6 Aufbau: Partner hat einen Chat]'; END IF;
      h := pg_temp.haus(); g := pg_temp.giro(2800, 'Girokonto', 'Lindenbank', '__bo_p__'); IF c.has THEN PERFORM pg_temp.ord(g, h, 1400); END IF;
      PERFORM pg_temp.eq(pg_temp.morning(), c.want, '6 Partner ohne Chat');
      PERFORM pg_temp.eq(pg_temp.tap('yes')->>'ok', 'true', '6 Partner ohne Chat, Ja');
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  -- „fehlt“: dem Partner stehen nur eigene und Haushaltskonten zur Wahl
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(4000, 'Seins', NULL, '__bo_p__'); PERFORM pg_temp.giro(2800, 'Gemeinsam'), pg_temp.giro(2900, 'Ihres', NULL, '__bo_o__');
    PERFORM pg_temp.eq(pg_temp.morning('__bo_p__'), 'Haushaltskonto new 1550 #1', '6 Partner, fehlt');
    PERFORM pg_temp.eq((SELECT string_agg(a.name, ',' ORDER BY n) FROM jsonb_array_elements((pg_temp.q('7712')).payload->'item'->'sources') WITH ORDINALITY y(e, n) JOIN finance.accounts a ON a.id = (e->>'account_id')::int),
                       'Seins,Gemeinsam', '6 Partner, Wahl');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (7) warten: Auszug von heute; offene Frage zur Kreditkarte 14 Tage, auch in einem fremden Chat; am 15. Tag nicht mehr; anderes Konto stoert nicht
  FOR c IN SELECT * FROM (VALUES ('Auszug', 0, false), ('Kreditkarte', 14, false), ('Kreditkarte', 15, true), ('fremd', 0, true), ('beantwortet', 0, true), ('knapp heute', 0, false), ('knapp gestern', 1, true),
                                 ('Abbuchungstag', 14, false), ('Abbuchungstag', 15, true)) v(what, days, comes) LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400);
      SELECT id INTO s FROM finance.bank_statements WHERE account_id = h;
      IF c.what = 'Auszug' THEN
        UPDATE finance.bank_statements SET created_at = now() WHERE id = s;
      ELSIF c.what LIKE 'knapp%' THEN
        INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, answer_key, decided_at, options, payload, created_at)
        VALUES ('7711', '__bo_o__', 'agent.finance_advisor', 'account_short', 'answered', 'x', now(), '[]', jsonb_build_object('account_id', h), now() - make_interval(days => c.days));
      ELSIF c.what = 'Abbuchungstag' THEN
        v_root := (SELECT id FROM finance.recurring_payments WHERE account_id = h AND name = 'Strom');
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, bank_statement_id)
        SELECT h, -96, make_date(extract(year FROM CURRENT_DATE)::int - 1, m, 20), 'other', v_root, make_date(extract(year FROM CURRENT_DATE)::int - 1, m, 5), s FROM generate_series(2, 3) m;
        INSERT INTO finance.debit_day_notices (root_id, old_day, new_day, due_date, person_id, asked_at) VALUES (v_root, 5, 20, CURRENT_DATE - 60, '__bo_p__', now() - make_interval(days => c.days));
      ELSE
        UPDATE finance.bank_statements SET card_bills = jsonb_build_array(jsonb_build_object('booked_on', CURRENT_DATE - 12, 'amount', 200, 'rest', 200, 'status', 'ask', 'keys', jsonb_build_array('k1'))) WHERE id = s;
        INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, answer_key, decided_at, options, payload, created_at)
        VALUES ('7712', '__bo_p__', 'agent.finance', 'card_bill', CASE c.what WHEN 'beantwortet' THEN 'answered' ELSE 'open' END,
                CASE c.what WHEN 'beantwortet' THEN 'x' END, CASE c.what WHEN 'beantwortet' THEN now() END, '[]',
                jsonb_build_object('statement_id', s, 'account_id', CASE c.what WHEN 'fremd' THEN g ELSE h END, 'bill', 0, 'ask', 'bill'), now() - make_interval(days => c.days));
      END IF;
      PERFORM pg_temp.eq(pg_temp.morning(), CASE WHEN c.comes THEN 'Haushaltskonto up 1550 #1' END, format('7 %s %s', c.what, c.days));
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (8) „Geld wird knapp“ kann noch hinausgehen: nur sie. Schalter aus oder „spaeter“ gesagt: die Frage kommt
  FOR c IN SELECT * FROM (VALUES ('an', NULL), ('aus', 'Haushaltskonto up 1550 #1'), ('spaeter', 'Haushaltskonto up 1550 #1')) v(what, want) LOOP
    BEGIN
      h := pg_temp.haus(); o := pg_temp.ord(pg_temp.giro(), h, 1400, pg_temp.late()); PERFORM pg_temp.bill(h);
      PERFORM pg_temp.sw('remind_account_short', c.what <> 'aus');
      IF c.what = 'spaeter' THEN
        PERFORM core.fn_should_notify('advisor_hint', 'finance:' || (e->>'key'), interval '30 days') FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) e;
      END IF;
      PERFORM pg_temp.eq(pg_temp.morning(), c.want, '8 ' || c.what);
      IF c.what = 'an' THEN
        PERFORM pg_temp.eq(jsonb_array_length(finance.fn_account_short_due()->'items')::text, '1', '8 die Warnung kommt');
        PERFORM pg_temp.eq(pg_temp.morning(), NULL, '8 am selben Tag');
        PERFORM pg_temp.later(1);
        PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto up 1550 #1', '8 am naechsten Tag');
      END IF;
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (9) umgekehrt: nach der Frage kommt die Warnung erst morgen; ging die Frage nicht hinaus, sofort
  FOR c IN SELECT * FROM (VALUES (true), (false)) v(sent) LOOP
    BEGIN
      h := pg_temp.haus(); o := pg_temp.ord(pg_temp.giro(), h, 1400, pg_temp.late());
      PERFORM pg_temp.eq(pg_temp.morning('__bo_o__', c.sent), 'Haushaltskonto up 1550 #1', '9 Frage');
      PERFORM pg_temp.bill(h); PERFORM pg_temp.sw('remind_account_short', true);
      DELETE FROM agent.chat_prompts WHERE NOT c.sent;
      PERFORM pg_temp.eq(jsonb_array_length(finance.fn_account_short_due()->'items')::text, CASE WHEN c.sent THEN '0' ELSE '1' END, format('9 gesendet %s', c.sent));
      IF c.sent THEN
        PERFORM pg_temp.eq((finance.fn_balance_order_told(h) = (SELECT id || ':1' FROM finance.balance_order_notices))::text, 'true', '9 Merker');
        PERFORM pg_temp.later(1);
        PERFORM pg_temp.eq(jsonb_array_length(finance.fn_account_short_due()->'items')::text, '1', '9 morgen');
      END IF;
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;

  -- (10) offene Karten zeigen morgens die heutigen Daten; eine gesendete bleibt stehen, wenn auf der Quelle inzwischen Geld fehlt (2.500 - 600 - 400 - 1.550 = -50)
  BEGIN
    h := pg_temp.haus(); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1400);
    PERFORM pg_temp.morning();
    UPDATE agent.chat_prompts SET payload = jsonb_set(payload, '{item,on_date}', '"2020-01-01"'), message_id = 5, status = 'open', sent_at = now() WHERE kind = 'balance_order';
    PERFORM pg_temp.later(1); PERFORM pg_temp.morning();
    PERFORM pg_temp.eq((pg_temp.q()).payload->'item'->>'on_date', pg_temp.first()::text, '10 neuer Stichtag');
    UPDATE finance.recurring_payments SET amount = 2500 WHERE account_id = g AND name = 'Gehalt';
    PERFORM pg_temp.morning();
    PERFORM pg_temp.eq((pg_temp.q()).payload->'item'->>'source_short', NULL, '10 gesendet');
    UPDATE agent.chat_prompts SET message_id = NULL WHERE kind = 'balance_order';
    PERFORM pg_temp.morning();
    PERFORM pg_temp.eq((pg_temp.q()).payload->'item'->>'source_short', '50.00', '10 nie gesendet');
    -- „So gerechnet“ zeigt den Fehlbetrag nicht, darum bleibt dort der zuletzt gezeigte stehen
    UPDATE agent.chat_prompts SET payload = jsonb_set(payload, '{item,source_short}', 'null') || '{"view": "calc"}' WHERE kind = 'balance_order';
    PERFORM pg_temp.morning();
    PERFORM pg_temp.eq((pg_temp.q()).payload->'item'->>'source_short', NULL, '10 Rechnung');
    PERFORM pg_temp.back();
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;

  -- (11) Liste „Offen“: aendern oder einrichten, mit dem Zeichen des Zielkontos; weg, sobald der Betrag nicht mehr stimmt oder der Schalter aus ist
  FOR c IN SELECT * FROM (VALUES (true, 'finance.open.balance_order_change'), (false, 'finance.open.balance_order_setup')) v(has, want) LOOP
    BEGIN
      h := pg_temp.haus(); g := pg_temp.giro(); IF c.has THEN o := pg_temp.ord(g, h, 1400); END IF;
      PERFORM pg_temp.morning();
      r := jsonb_build_object('person_id', '__bo_o__', 'chat_id', '7711', 'role', 'owner', 'prompts', jsonb_build_array((SELECT jsonb_build_object('id', q.id, 'kind', q.kind, 'payload', q.payload) FROM pg_temp.q() q)));
      PERFORM pg_temp.eq((SELECT string_agg(format('%s %s %s %s', e->>'name', e->>'emoji' = finance.fn_card_account(h)->>'symbol', e->'text'->>'value', e->'text'->'params'->'amount'->>'value'), ',') FROM jsonb_array_elements(finance.fn_open_items(r)) e
                           WHERE e->>'key' LIKE 'balance_order:%' AND (e->>'prompt_id')::bigint = (pg_temp.q()).id), 'Haushaltskonto t ' || c.want || ' 1550.00', '11 Eintrag');
      PERFORM pg_temp.sw('remind_balance_order', false);
      PERFORM pg_temp.eq((SELECT count(*)::text FROM jsonb_array_elements(finance.fn_open_items(r)) e WHERE e->>'key' LIKE 'balance_order:%'), '0', '11 Schalter aus');
      PERFORM pg_temp.sw('remind_balance_order', true); PERFORM pg_temp.pay(h, 'Kita', -100);
      PERFORM pg_temp.eq((SELECT count(*)::text FROM jsonb_array_elements(finance.fn_open_items(r)) e WHERE e->>'key' LIKE 'balance_order:%'), '0', '11 anderer Betrag');
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  -- (12) Spar-Deckung desselben Kontos (1.200 da, am 1. gehen je 1.465,98 - 1.000 ab, leer am dritten Monatsersten): am Tag der Frage still, am Tag danach gemeldet;
  --      war sie schon gemeldet, kommt sie nicht noch einmal
  FOR c IN SELECT * FROM (VALUES (false), (true)) v(before) LOOP
    BEGIN
      h := pg_temp.acc('Haushaltskonto', 'Musterbank'); PERFORM pg_temp.pay(h, 'Miete', -1365.98); s := pg_temp.pay(h, 'Sparplan', -100); g := pg_temp.giro(); o := pg_temp.ord(g, h, 1000);
      INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('Beispieldepot', 'stocks_depot', 'EUR', 'active', h) RETURNING id INTO x;
      INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id) VALUES ('Sparplan', x, 'BSP', 'Welt ETF', s);
      INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (h, 1200, CURRENT_DATE - 50, 'other');
      UPDATE finance.accounts SET everyday_monthly = 0 WHERE id = h;  -- unbekannter Alltag meldet nicht
      DELETE FROM core.notification_state WHERE source LIKE 'advisor%';
      v_key := 'savings_funding:' || h;
      IF c.before THEN
        PERFORM pg_temp.eq(pg_temp.funding(v_key), 'gemeldet', '12 vor der Frage');
      END IF;
      PERFORM pg_temp.eq(pg_temp.morning(), 'Haushaltskonto up 1550 #1', '12 Frage');
      PERFORM pg_temp.eq(pg_temp.funding(v_key), 'still', format('12 am selben Tag, vorher %s', c.before));
      PERFORM pg_temp.tap('no'); PERFORM pg_temp.later(1);
      PERFORM pg_temp.eq(pg_temp.funding(v_key), CASE WHEN c.before THEN 'still' ELSE 'gemeldet' END, format('12 am Tag danach, vorher %s', c.before));
      PERFORM pg_temp.back();
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  RAISE NOTICE 'PASS fn_balance_order_morning [Schalter, Nachfrage, Senden, Betrag, Nein/Ja, Empfaenger, Warten, knapp in beide Richtungen, frische Karte, Offen-Liste, Spar-Deckung]';
END $$;
ROLLBACK;
