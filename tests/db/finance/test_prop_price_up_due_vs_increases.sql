-- tests/db/finance/test_prop_price_up_due_vs_increases.sql
-- Eigenschafts-Test: Meldungen "Preis gestiegen" verschicken (fn_price_up_due) gegen die Liste der Erhoehungen
-- (fn_price_increases).
--   P1 je Empfaenger geht genau die oberste Erhoehung seiner Liste raus; Merker und Frage tragen deren Betraege
--   P2 danach fehlt genau diese in der Liste, die anderen stehen unveraendert da
--   P3 am selben Tag kommt nichts Zweites; ueber die Folgetage wird jede Erhoehung genau einmal gemeldet
-- Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'pu', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__ppd_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7841,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__ppd_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7842,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_price_up', 'finance', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_price_up', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('price_up', 'finance.fn_prompt_answer_price_up', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;

DO $$
DECLARE
  t date := current_date;
  v_o int; v_p int; v_stmt_o int; v_stmt_p int; v_rp int; r record; v_res jsonb; v_pre jsonb; v_post jsonb; it jsonb; top jsonb;
  v_total int; v_asked int := 0; v_day int; n finance.price_up_notices%ROWTYPE; v_q agent.chat_prompts%ROWTYPE;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__ppd_o__', 'Olli Muster', 'owner'), ('__ppd_p__', 'Petra Muster', 'partner')
  ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7841', '7842');
  DELETE FROM finance.price_up_notices;
  v_o := (finance.fn_create_account(jsonb_build_object('name', '__ppd_giro__', 'account_type', 'cash', 'currency', 'EUR',
            'opening_balance', '4600', 'opening_balance_date', to_char(t - 380, 'YYYY-MM-DD')))->>'account_id')::int;
  v_p := (finance.fn_create_account(jsonb_build_object('name', '__ppd_petra__', 'account_type', 'cash', 'currency', 'EUR',
            'owner_person_id', '__ppd_p__', 'opening_balance', '730', 'opening_balance_date', to_char(t - 380, 'YYYY-MM-DD')))->>'account_id')::int;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_o, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt_o;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_p, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt_p;
  FOR r IN SELECT * FROM (VALUES ('Beispiel-Chor', v_o, v_stmt_o, 14.20, 17.80), ('Beispiel-Cloud', v_o, v_stmt_o, 6.45, 8.95),
                                 ('Beispiel-Kursraum', v_o, v_stmt_o, 51.00, 59.50), ('Beispiel-Garten', v_p, v_stmt_p, 22.30, 24.90),
                                 ('Beispiel-Magazin', v_p, v_stmt_p, 7.60, 11.10)) x(name, acct, stmt, old, new) LOOP
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES (r.name, r.acct, -r.old, 'month', t - 150, t - 150) RETURNING id INTO v_rp;
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 60));
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 30, 'amount', r.new));
    UPDATE finance.transactions SET bank_statement_id = r.stmt WHERE recurring_payment_id = v_rp;
  END LOOP;
  v_total := jsonb_array_length(finance.fn_price_increases('{}'::jsonb)->'items');
  IF v_total <> 5 THEN RAISE EXCEPTION 'FAIL setup: % Erhoehungen', finance.fn_price_increases('{}'::jsonb); END IF;

  FOR v_day IN 1..4 LOOP
    DELETE FROM core.proactive_budget; DELETE FROM core.proactive_deferred;
    v_pre := finance.fn_price_increases('{}'::jsonb)->'items';
    v_res := finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
    v_post := finance.fn_price_increases('{}'::jsonb)->'items';
    -- P1: ein Eintrag je Empfaenger mit offener Erhoehung
    IF jsonb_array_length(v_res->'items') IS DISTINCT FROM (SELECT count(DISTINCT e->>'recipient_person_id') FROM jsonb_array_elements(v_pre) e) THEN
      RAISE EXCEPTION 'FAIL P1 Tag %: % Meldungen zu %', v_day, v_res, v_pre; END IF;
    FOR it IN SELECT e FROM jsonb_array_elements(v_res->'items') e LOOP
      SELECT e INTO top FROM jsonb_array_elements(v_pre) WITH ORDINALITY x(e, o)
       WHERE e->>'recipient_person_id' = it->>'person_id' ORDER BY o LIMIT 1;
      SELECT * INTO n FROM finance.price_up_notices WHERE id = (it->>'notice_id')::int;
      SELECT * INTO v_q FROM agent.chat_prompts WHERE id = (it->>'prompt_id')::bigint;
      IF n.root_id IS DISTINCT FROM (top->>'root_id')::int
         OR n.amount_cents IS DISTINCT FROM ((top->>'amount_new')::numeric * 100)::bigint
         OR n.amount_old_cents IS DISTINCT FROM ((top->>'amount_old')::numeric * 100)::bigint
         OR n.due_date IS DISTINCT FROM (top->>'due_date')::date OR n.person_id IS DISTINCT FROM it->>'person_id'
         OR v_q.payload->'item' IS DISTINCT FROM top OR v_q.chat_id IS DISTINCT FROM it->>'chat_id' THEN
        RAISE EXCEPTION 'FAIL P1 Tag %: Merker % / Frage % statt %', v_day, to_jsonb(n), v_q.payload, top; END IF;
      v_asked := v_asked + 1;
    END LOOP;
    -- P2
    IF v_post IS DISTINCT FROM (SELECT COALESCE(jsonb_agg(e ORDER BY o), '[]'::jsonb) FROM jsonb_array_elements(v_pre) WITH ORDINALITY x(e, o)
                                 WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'items') s
                                                     JOIN finance.price_up_notices pn ON pn.id = (s->>'notice_id')::int
                                                    WHERE pn.root_id = (e->>'root_id')::int)) THEN
      RAISE EXCEPTION 'FAIL P2 Tag %: % nach % aus %', v_day, v_post, v_res, v_pre; END IF;
    -- P3 gleicher Tag: auch mit beantworteter Frage und freiem Budget nichts Zweites
    UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'wrong', decided_at = now() WHERE chat_id IN ('7841', '7842');
    DELETE FROM core.proactive_budget;
    v_res := finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
    IF jsonb_array_length(v_res->'items') <> 0 THEN RAISE EXCEPTION 'FAIL P3 Tag %: zweite Meldung %', v_day, v_res; END IF;
    UPDATE finance.price_up_notices SET asked_at = asked_at - interval '1 day';   -- Folgetag
  END LOOP;
  IF v_asked <> v_total OR (SELECT count(*) FROM finance.price_up_notices WHERE ask_count = 1) <> v_total THEN
    RAISE EXCEPTION 'FAIL P3: % Meldungen fuer % Erhoehungen', v_asked, v_total; END IF;
  RAISE NOTICE 'PASS prop price up due vs increases [% Erhoehungen, P1-P3]', v_total;
END $$;

ROLLBACK;
