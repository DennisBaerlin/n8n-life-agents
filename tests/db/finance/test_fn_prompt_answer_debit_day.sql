-- tests/db/finance/test_fn_prompt_answer_debit_day.sql
-- finance.fn_prompt_answer_debit_day ueber den echten Tipp-Weg (core.fn_answer_chat_prompt) und der Stichtag fn_debit_day_effective.
--   Tage liegen um den laufenden Monat m: Belege aus m-1 und m sind "Ja am 20.3.", Belege aus m-2 und m-1 sind "Ja am 5.4." (bis zum 13.) bzw.
--   "Ja am 20.4." (danach, der 13. ist offen). Die Beispieldaten selbst prueft [1] an fn_debit_day_effective. Werte erfunden, Sollwerte von Hand.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'dd', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__dda_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7631,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__dda_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7632,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__dda_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2012-01-01','telegram_user_id',7633,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('debit_day', 'finance.fn_prompt_answer_debit_day', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;

-- Tag p_d im Monat m + p_m (p_d = 0: letzter Tag)
CREATE FUNCTION pg_temp.d(p_m int, p_d int) RETURNS date LANGUAGE sql AS $$
  SELECT CASE WHEN p_d = 0 THEN (date_trunc('month', CURRENT_DATE) + make_interval(months => p_m + 1))::date - 1
              ELSE (date_trunc('month', CURRENT_DATE) + make_interval(months => p_m))::date + p_d - 1 END $$;
CREATE FUNCTION pg_temp.acct(p_owner text DEFAULT NULL) RETURNS int LANGUAGE sql AS $$
  SELECT (finance.fn_create_account(jsonb_strip_nulls(jsonb_build_object('name', '__dda_' || gen_random_uuid() || '__', 'account_type', 'cash', 'currency', 'EUR',
           'owner_person_id', p_owner)))->>'account_id')::int $$;
CREATE FUNCTION pg_temp.rp(p_acct int, p_first date, p_every int DEFAULT 1) RETURNS int LANGUAGE sql AS $$
  SELECT finance.fn_add_recurring_payment(p_acct, -39.90, 'Sportverein', p_every::smallint, 'month', extract(day FROM p_first)::smallint, p_first, p_first, NULL, NULL, NULL) $$;
CREATE FUNCTION pg_temp.book(p_rp int, p_due date, p_on date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_a int := (SELECT account_id FROM finance.recurring_payments WHERE id = p_rp); v_s int;
BEGIN
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_a, p_on, p_on, 0, 0, 'EUR', 1, 1, 0, 0)
    ON CONFLICT (account_id, period_end) DO UPDATE SET line_count = 1 RETURNING id INTO v_s;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, bank_statement_id)
  SELECT account_id, amount, p_on, 'other', id, p_due, v_s FROM finance.recurring_payments WHERE id = finance.fn_recurring_current(p_rp, p_due);
END $$;
-- Zahlung am 13. mit zwei Belegen am p_on (0 = Monatsletzter) der Monate p_m1 und p_m2
CREATE FUNCTION pg_temp.seed(p_acct int, p_m1 int, p_m2 int, p_on int DEFAULT 1) RETURNS int LANGUAGE plpgsql AS $$
DECLARE g int := pg_temp.rp(p_acct, pg_temp.d(p_m1, 13), p_m2 - p_m1);
BEGIN
  PERFORM pg_temp.book(g, pg_temp.d(p_m1, 13), pg_temp.d(p_m1, p_on)), pg_temp.book(g, pg_temp.d(p_m2, 13), pg_temp.d(p_m2, p_on));
  RETURN g;
END $$;
-- Frage wie am Morgen, aber ohne Schalter und Zaehler; dann der Tipp
CREATE FUNCTION pg_temp.ask(p_rp int, p_chat text DEFAULT '7631', p_person text DEFAULT '__dda_o__') RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE it jsonb; n int; v_id bigint;
BEGIN
  SELECT e INTO it FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e WHERE (e->>'root_id')::int = p_rp;
  IF it IS NULL THEN RAISE EXCEPTION 'FAIL: keine Frage zu %', p_rp; END IF;
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE chat_id = p_chat AND status = 'open';
  INSERT INTO finance.debit_day_notices (root_id, old_day, new_day, due_date, person_id)
  VALUES (p_rp, (it->>'old_day')::smallint, (it->>'new_day')::smallint, (it->>'due_date')::date, p_person)
  ON CONFLICT ON CONSTRAINT debit_day_notices_subject_key DO UPDATE SET status = 'asked', answered_at = NULL, due_date = excluded.due_date RETURNING id INTO n;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, sent_at, options, payload)
  VALUES (p_chat, p_person, 'agent.finance', 'debit_day', 'open', now(), finance.fn_debit_day_card(it, NULL)->'options', jsonb_build_object('notice_id', n, 'subject', n::text, 'item', it)) RETURNING id INTO v_id;
  RETURN v_id;
END $$;
CREATE FUNCTION pg_temp.tap(p_id bigint, p_key text, p_chat text DEFAULT '7631') RETURNS jsonb LANGUAGE sql AS $$
  SELECT core.fn_answer_chat_prompt(jsonb_build_object('data', 'q:' || p_id || ':' || p_key, 'chat_id', p_chat, 'chat_type', 'private')) $$;
CREATE FUNCTION pg_temp.status(p_id bigint) RETURNS text LANGUAGE sql AS $$
  SELECT n.status || '/' || c.status FROM agent.chat_prompts c JOIN finance.debit_day_notices n ON n.id = (c.payload->>'notice_id')::int WHERE c.id = p_id $$;
-- offene Termine der Kette von m-2 bis m+3
CREATE FUNCTION pg_temp.terms(p_rp int) RETURNS date[] LANGUAGE sql AS $$
  SELECT array_agg(o.due_date ORDER BY o.due_date) FROM finance.fn_recurring_due_open(pg_temp.d(-2, 1), pg_temp.d(3, 0)) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp)) $$;
CREATE FUNCTION pg_temp.chain(p_rp int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp)) $$;
CREATE FUNCTION pg_temp.yes(p_rp int, p_want date[], p_case text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE q bigint := pg_temp.ask(p_rp); r jsonb := pg_temp.tap(q, 'take');
BEGIN
  IF (r->>'ok')::boolean IS NOT TRUE OR pg_temp.terms(p_rp) IS DISTINCT FROM p_want OR pg_temp.status(q) IS DISTINCT FROM 'taken/answered' OR r ? 'owner_notice'
     OR EXISTS (SELECT 1 FROM finance.bank_todos) OR EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e WHERE (e->>'root_id')::int = p_rp) THEN
    RAISE EXCEPTION 'FAIL %: % statt %, % %', p_case, pg_temp.terms(p_rp), p_want, r, pg_temp.status(q); END IF;
END $$;

DO $$
DECLARE
  late CONSTANT boolean := extract(day FROM CURRENT_DATE) > 13;   -- der 13. dieses Monats ist verstrichen
  a int; g int; h int; n int; q bigint; r jsonb; c jsonb; x record; v_case text;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__dda_o__', 'Olli Muster', 'owner'), ('__dda_p__', 'Petra Muster', 'partner'), ('__dda_k__', 'Kim Muster', 'child')
  ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7631', '7632', '7633');
  DELETE FROM finance.bank_todos;
  a := pg_temp.acct();

  -- [1] Stichtag mit den Beispieldaten: 13.2. und 13.3. erledigt; ohne und mit neuem Betrag ab 1.4.
  g := pg_temp.rp(a, '2027-02-13');
  PERFORM pg_temp.book(g, '2027-02-13', '2027-02-01'), pg_temp.book(g, '2027-03-13', '2027-03-01');
  h := pg_temp.rp(a, '2027-02-13');
  PERFORM pg_temp.book(h, '2027-02-13', '2027-02-01'), pg_temp.book(h, '2027-03-13', '2027-03-01');
  h := (finance.fn_split_recurring_payment(h, '2027-04-01', -45, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;
  FOR x IN SELECT * FROM (VALUES (g, date '2027-03-20', date '2027-03-14'), (g, '2027-04-05', '2027-03-14'), (g, '2027-04-13', '2027-03-14'), (g, '2027-04-20', '2027-05-01'),
                                 (h, '2027-03-20', '2027-04-01'), (h, '2027-04-05', '2027-04-01'), (h, '2027-04-20', '2027-05-01'), (h, '2027-05-20', '2027-06-01')) v(rp, today, want) LOOP
    IF finance.fn_debit_day_effective(x.rp, x.today) IS DISTINCT FROM x.want THEN
      RAISE EXCEPTION 'FAIL [1 % am %]: % statt %', CASE x.rp WHEN g THEN 'ohne' ELSE 'mit neuem Betrag' END, x.today, finance.fn_debit_day_effective(x.rp, x.today), x.want; END IF;
  END LOOP;
  DELETE FROM finance.transactions WHERE account_id = a; DELETE FROM finance.recurring_payments WHERE account_id = a;
  RAISE NOTICE 'PASS [1] Stichtag';

  -- [2] Ja: jeder Monat behaelt genau einen Termin
  g := pg_temp.seed(a, -1, 0);
  PERFORM pg_temp.yes(g, ARRAY[pg_temp.d(1, 1), pg_temp.d(2, 1), pg_temp.d(3, 1)], '[2 wie Ja am 20.3.]');
  g := pg_temp.seed(a, -2, -1);
  PERFORM pg_temp.yes(g, ARRAY[pg_temp.d(0, CASE WHEN late THEN 13 ELSE 1 END), pg_temp.d(1, 1), pg_temp.d(2, 1), pg_temp.d(3, 1)], '[2 wie Ja am 5.4. oder 20.4.]');
  -- neuer Betrag ab dem laufenden Monat, dann ab dem naechsten (Ja, bevor er gilt)
  g := pg_temp.seed(a, -2, -1);
  PERFORM finance.fn_split_recurring_payment(g, pg_temp.d(0, 1), -45, NULL, NULL, NULL, NULL, NULL, NULL);
  PERFORM pg_temp.yes(g, ARRAY[pg_temp.d(0, CASE WHEN late THEN 13 ELSE 1 END), pg_temp.d(1, 1), pg_temp.d(2, 1), pg_temp.d(3, 1)], '[2 neuer Betrag ab m]');
  IF (SELECT amount FROM finance.recurring_payments WHERE id = finance.fn_recurring_lineage_head(g)) <> -45 THEN RAISE EXCEPTION 'FAIL [2 neuer Betrag verloren]'; END IF;
  g := pg_temp.seed(a, -1, 0);
  PERFORM finance.fn_split_recurring_payment(g, pg_temp.d(1, 1), -45, NULL, NULL, NULL, NULL, NULL, NULL);
  PERFORM pg_temp.yes(g, ARRAY[pg_temp.d(1, 1), pg_temp.d(2, 1), pg_temp.d(3, 1)], '[2 neuer Betrag ab m+1]');
  -- Quartal; Monatsende
  g := pg_temp.seed(a, -4, -1);
  PERFORM pg_temp.yes(g, ARRAY[pg_temp.d(2, 1)], '[2 Quartal]');
  g := pg_temp.seed(a, -2, -1, 0);
  PERFORM pg_temp.yes(g, ARRAY[pg_temp.d(0, CASE WHEN late THEN 13 ELSE 0 END), pg_temp.d(1, 0), pg_temp.d(2, 0), pg_temp.d(3, 0)], '[2 Monatsende]');
  IF (SELECT schedule_day_of_month FROM finance.recurring_payments WHERE id = finance.fn_recurring_lineage_head(g)) <> -1 THEN RAISE EXCEPTION 'FAIL [2 Monatsende gespeichert]'; END IF;
  RAISE NOTICE 'PASS [2] Ja';

  -- [3] hin und zurueck: 13 -> 1 -> 15, dann wieder zweimal am 1.: dieselbe Zeile fragt neu
  g := pg_temp.seed(a, -1, 0);
  PERFORM pg_temp.yes(g, ARRAY[pg_temp.d(1, 1), pg_temp.d(2, 1), pg_temp.d(3, 1)], '[3 auf den 1.]');
  PERFORM pg_temp.book(g, pg_temp.d(1, 1), pg_temp.d(1, 15)), pg_temp.book(g, pg_temp.d(2, 1), pg_temp.d(2, 15));
  PERFORM pg_temp.yes(g, ARRAY[pg_temp.d(3, 15)], '[3 auf den 15.]');
  PERFORM pg_temp.book(g, pg_temp.d(3, 15), pg_temp.d(3, 1)), pg_temp.book(g, pg_temp.d(4, 15), pg_temp.d(4, 1));
  q := pg_temp.ask(g);
  IF (SELECT payload->'item'->>'old_day' || '>' || (payload->'item'->>'new_day') FROM agent.chat_prompts WHERE id = q) IS DISTINCT FROM '15>1'
     OR (SELECT count(*) FROM finance.debit_day_notices WHERE root_id = g) <> 2 THEN RAISE EXCEPTION 'FAIL [3 neue Frage]'; END IF;
  -- [4] Nein: nichts geschrieben, zu diesem Tag nie wieder, zu einem anderen schon
  g := pg_temp.seed(a, -1, 0);
  c := pg_temp.chain(g);
  q := pg_temp.ask(g);
  r := pg_temp.tap(q, 'keep');
  PERFORM pg_temp.book(g, pg_temp.d(1, 13), pg_temp.d(1, 1));
  IF (r->>'ok')::boolean IS NOT TRUE OR pg_temp.status(q) <> 'kept/answered' OR pg_temp.chain(g) IS DISTINCT FROM c
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e WHERE (e->>'root_id')::int = g) THEN RAISE EXCEPTION 'FAIL [4 Nein]: % %', r, pg_temp.status(q); END IF;
  r := pg_temp.tap(q, 'take');
  IF r->>'reason' IS DISTINCT FROM 'outdated' OR pg_temp.chain(g) IS DISTINCT FROM c THEN RAISE EXCEPTION 'FAIL [4 zweiter Tipp]: %', r; END IF;
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 5)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 5));
  q := pg_temp.ask(g);
  IF (SELECT payload->'item'->>'new_day' FROM agent.chat_prompts WHERE id = q) <> '5' THEN RAISE EXCEPTION 'FAIL [4 dann am 5.]'; END IF;
  RAISE NOTICE 'PASS [3-4] hin und zurueck, Nein';

  -- [4a] Nein auf eine alte Frage: Die Antwort nennt den Tag, der jetzt im Plan steht, nicht den der Frage; eine beendete Zahlung hat keinen mehr
  FOR x IN SELECT * FROM (VALUES (13::smallint, 'append_keep', 13), (1::smallint, 'append_already', 1), (20::smallint, 'append_keep', 20)) v(now_day, line, want) LOOP
    g := pg_temp.seed(a, -2, -1);
    q := pg_temp.ask(g);
    IF x.now_day <> 13 THEN PERFORM finance.fn_change_owned_recurring(finance.fn_recurring_lineage_head(g), pg_temp.d(1, 1), NULL, NULL, NULL, x.now_day); END IF;
    r := pg_temp.tap(q, 'keep');
    IF r->'edit'->>'append' IS DISTINCT FROM core.fn_ui_text('finance.debit_day.' || x.line, 'de', jsonb_build_object('name', 'Sportverein', 'before', 'am ' || x.want || '.', 'after', 'am 1.'))
       OR pg_temp.status(q) <> 'kept/answered' THEN RAISE EXCEPTION 'FAIL [4a Nein, im Plan steht der %]: % %', x.now_day, r, pg_temp.status(q); END IF;
  END LOOP;
  -- beendet, pausiert oder ohne festen Monatstag: kein Tag in der Antwort, das Nein gilt trotzdem auf Dauer
  FOREACH v_case IN ARRAY ARRAY['valid_to = CURRENT_DATE', 'status = ''paused''', 'schedule_unit = ''week'', schedule_day_of_month = NULL', 'schedule_days_of_month = ''{1,15}'', schedule_day_of_month = NULL'] LOOP
    g := pg_temp.seed(a, -2, -1);
    q := pg_temp.ask(g);
    EXECUTE format('UPDATE finance.recurring_payments SET %s WHERE id = %s', v_case, g);
    r := pg_temp.tap(q, 'keep');
    IF r->>'reason' IS DISTINCT FROM 'gone' OR pg_temp.status(q) <> 'kept/superseded' THEN RAISE EXCEPTION 'FAIL [4a Nein bei %]: % %', v_case, r, pg_temp.status(q); END IF;
  END LOOP;
  RAISE NOTICE 'PASS [4a] Nein auf eine alte Frage';

  -- [4b] zwischen Frage und Ja kam der naechste Auszug: Das Ja gilt auch fuer ihn. Zurueckgestellt auf den 13. wird erst nach einer neuen Abbuchung gefragt
  g := pg_temp.seed(a, -2, -1);
  q := pg_temp.ask(g);
  PERFORM pg_temp.book(g, pg_temp.d(0, 13), pg_temp.d(0, 1));
  r := pg_temp.tap(q, 'take');
  IF (r->>'ok')::boolean IS NOT TRUE OR (SELECT due_date FROM finance.debit_day_notices WHERE root_id = g) <> pg_temp.d(0, 13) THEN
    RAISE EXCEPTION 'FAIL [4b Merker]: % / %', r, (SELECT due_date FROM finance.debit_day_notices WHERE root_id = g); END IF;
  r := finance.fn_change_owned_recurring(finance.fn_recurring_lineage_head(g), pg_temp.d(1, 1), NULL, NULL, NULL, 13::smallint);
  IF pg_temp.terms(g) IS DISTINCT FROM ARRAY[pg_temp.d(1, 13), pg_temp.d(2, 13), pg_temp.d(3, 13)] THEN RAISE EXCEPTION 'FAIL [4b zurueck]: % / %', r, pg_temp.terms(g); END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e WHERE (e->>'root_id')::int = g) THEN RAISE EXCEPTION 'FAIL [4b derselbe Anlass]'; END IF;
  PERFORM pg_temp.book(g, pg_temp.d(1, 13), pg_temp.d(1, 1));
  q := pg_temp.ask(g);
  RAISE NOTICE 'PASS [4b] Auszug zwischen Frage und Ja';

  -- [5] der Tag steht schon so drin: freundliche Zeile, kein zweiter Schnitt
  g := pg_temp.seed(a, -1, 0);
  q := pg_temp.ask(g);
  PERFORM finance.fn_split_recurring_payment(g, pg_temp.d(1, 1), NULL, NULL, NULL, 1::smallint, NULL, NULL, NULL);
  c := pg_temp.chain(g);
  r := pg_temp.tap(q, 'take');
  IF (r->>'ok')::boolean IS NOT TRUE OR position('finance.debit_day.append_already' IN r->'edit'->>'append') = 0 OR pg_temp.status(q) <> 'taken/answered' OR pg_temp.chain(g) IS DISTINCT FROM c
     OR (SELECT due_date FROM finance.debit_day_notices WHERE root_id = g) <> pg_temp.d(0, 13) THEN RAISE EXCEPTION 'FAIL [5]: %', r; END IF;
  -- [6] schon beantwortet; beendet: nichts geschrieben, die Frage schliesst selbst
  g := pg_temp.seed(a, -1, 0);
  q := pg_temp.ask(g);
  UPDATE finance.debit_day_notices SET status = 'kept', answered_at = now() WHERE root_id = g;
  c := pg_temp.chain(g);
  r := pg_temp.tap(q, 'take');
  IF r->>'reason' IS DISTINCT FROM 'answered' OR pg_temp.status(q) <> 'kept/superseded' OR pg_temp.chain(g) IS DISTINCT FROM c THEN RAISE EXCEPTION 'FAIL [6 beantwortet]: %', r; END IF;
  g := pg_temp.seed(a, -1, 0);
  q := pg_temp.ask(g);
  UPDATE finance.recurring_payments SET valid_to = CURRENT_DATE WHERE id = g;
  c := pg_temp.chain(g);
  r := pg_temp.tap(q, 'take');
  IF r->>'reason' IS DISTINCT FROM 'gone' OR pg_temp.status(q) <> 'asked/superseded' OR pg_temp.chain(g) IS DISTINCT FROM c THEN RAISE EXCEPTION 'FAIL [6 beendet]: %', r; END IF;
  RAISE NOTICE 'PASS [5-6] schon so, beantwortet, beendet';

  -- [7] Rechte: Mitglied am eigenen Konto ja, mit Hinweis an den Owner; am fremden Konto und am Kinderkonto nein
  g := pg_temp.seed(pg_temp.acct('__dda_p__'), -1, 0);
  q := pg_temp.ask(g, '7632', '__dda_p__');
  r := pg_temp.tap(q, 'take', '7632');
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'owner_notice' IS DISTINCT FROM core.fn_ui_text('finance.debit_day.owner_notice_taken', agent.fn_person_lang(agent.fn_owner_person_id())->>'lang',
       jsonb_build_object('name', 'Sportverein', 'before', core.fn_ui_month_day(13), 'after', core.fn_ui_month_day(1), 'member', 'Petra')) THEN RAISE EXCEPTION 'FAIL [7 eigenes Konto]: %', r; END IF;
  UPDATE agent.persons SET full_name = '' WHERE person_id = '__dda_p__';
  q := pg_temp.ask(pg_temp.seed(pg_temp.acct('__dda_p__'), -1, 0), '7632', '__dda_p__');
  r := pg_temp.tap(q, 'take', '7632');
  IF r->>'owner_notice' IS DISTINCT FROM core.fn_ui_text('finance.debit_day.owner_notice_taken_anon', agent.fn_person_lang(agent.fn_owner_person_id())->>'lang',
       jsonb_build_object('name', 'Sportverein', 'before', core.fn_ui_month_day(13), 'after', core.fn_ui_month_day(1))) THEN RAISE EXCEPTION 'FAIL [7 ohne Vornamen]: %', r; END IF;
  FOR x IN SELECT * FROM (VALUES (NULL, '7632', '__dda_p__', 'Partner, Haushaltskonto'), ('__dda_k__', '7632', '__dda_p__', 'Partner, Kinderkonto'), ('__dda_k__', '7633', '__dda_k__', 'Kind, eigenes Konto')) v(acct_owner, chat, person, label) LOOP
    g := pg_temp.seed(pg_temp.acct(x.acct_owner), -1, 0);
    c := pg_temp.chain(g);
    q := pg_temp.ask(g, x.chat, x.person);
    r := pg_temp.tap(q, 'take', x.chat);
    IF r->>'reason' IS DISTINCT FROM 'not_allowed' OR pg_temp.chain(g) IS DISTINCT FROM c OR (SELECT status FROM finance.debit_day_notices WHERE root_id = g) <> 'asked' THEN RAISE EXCEPTION 'FAIL [7 %]: %', x.label, r; END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM finance.bank_todos) THEN RAISE EXCEPTION 'FAIL [7 Bank-Aufgabe]'; END IF;
  RAISE NOTICE 'PASS [7] Rechte';
END $$;

-- [8] der zweite Auszug wird zurueckgenommen, bevor die Antwort kommt: Ja geht nicht mehr, der Plan bleibt am 13.
DO $$
DECLARE a int; g int; q bigint; r jsonb; s jsonb; k int; c jsonb;
BEGIN
  a := (finance.fn_create_account(jsonb_build_object('name', '__dda_storno__', 'account_type', 'cash', 'currency', 'EUR', 'opening_balance', 500,
         'opening_balance_date', (pg_temp.d(-2, 1) - 1)::text))->>'account_id')::int;
  g := finance.fn_add_recurring_payment(a, -39.90, 'Beitrag Turnverein', 1::smallint, 'month', 13::smallint, pg_temp.d(-2, 13), pg_temp.d(-2, 13), NULL, NULL, NULL);
  FOR k IN 1..2 LOOP
    s := jsonb_build_object('account_name', '__dda_storno__', 'currency', 'EUR', 'period_start', pg_temp.d(k - 3, 1), 'period_end', pg_temp.d(k - 3, 0),
           'opening_balance', 500 - 39.90 * (k - 1), 'closing_balance', 500 - 39.90 * k, 'lines', jsonb_build_array(jsonb_build_object('date', pg_temp.d(k - 3, 1), 'amount', -39.90, 'counterparty', 'Turnverein')));
    r := finance.fn_apply_bank_statement(s || jsonb_build_object('fingerprint', finance.fn_statement_prepare(s)->>'fingerprint'));
    IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [8 Auszug %]: %', k, r; END IF;
  END LOOP;
  q := pg_temp.ask(g);
  c := pg_temp.chain(g);
  r := finance.fn_void_bank_statement(jsonb_build_object('account_id', a));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [8 Storno]: %', r; END IF;
  r := pg_temp.tap(q, 'take');
  IF r->>'reason' IS DISTINCT FROM 'gone' OR pg_temp.status(q) <> 'asked/superseded' OR pg_temp.chain(g) IS DISTINCT FROM c
     OR (SELECT schedule_day_of_month FROM finance.recurring_payments WHERE id = g) <> 13 THEN RAISE EXCEPTION 'FAIL [8]: % / %', r, pg_temp.status(q); END IF;
  RAISE NOTICE 'PASS [8] Storno';
END $$;
ROLLBACK;
