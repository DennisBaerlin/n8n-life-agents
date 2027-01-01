-- tests/db/finance/test_prop_debit_day_answer_vs_chain.sql
-- Eigenschafts-Test: Antwort auf die Frage zum neuen Abbuchungstag (fn_prompt_answer_debit_day) gegen die Raten-Kette, ueber Plantage und neue Tage samt Monatsletztem.
--   T1 take: jeder Monat (jedes Quartal) im Jahr danach hat so viele Termine wie vorher, gebucht oder offen; ab dem Stichtag liegen sie auf dem neuen Tag,
--      davor unveraendert; Betrag, Buchungen und Saldo bleiben; keine Bank-Aufgabe; die Zahlung ist aus der Liste
--   T2 keep: die Kette bleibt Zeile fuer Zeile gleich, die Frage kommt auch nach der Nachfrage-Frist nie wieder
--   T3 ein zweiter Tipp auf eine beantwortete Frage aendert nichts und schliesst nur sie
-- Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'dd', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pda_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7871,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('debit_day', 'finance.fn_prompt_answer_debit_day', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;
-- am 31. ist ein Termin am 1. des Vormonats 61 Tage alt; die Altersgrenze prueft test_fn_debit_day_changes.sql
UPDATE core.config SET value = '100' WHERE category = 'finance' AND key = 'spending_price_max_age_days';

CREATE FUNCTION pg_temp.chain(p_rp int) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp));
$f$;
-- alle Termine der Kette, gebucht oder offen, im Jahr ab dem Vorvormonat
CREATE FUNCTION pg_temp.terms(p_rp int, p_m date) RETURNS date[] LANGUAGE sql AS $f$
  SELECT array_agg(x.d ORDER BY x.d) FROM (
    SELECT o.due_date AS d FROM finance.fn_recurring_due_open((p_m - interval '6 months')::date, (p_m + interval '12 months')::date - 1) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp))
    UNION ALL SELECT t.recurring_due_date FROM finance.transactions t WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp))) x;
$f$;
CREATE FUNCTION pg_temp.months(p_d date[]) RETURNS text[] LANGUAGE sql AS $f$ SELECT array_agg(to_char(d, 'YYYY-MM') ORDER BY d) FROM unnest(p_d) d $f$;

DO $$
DECLARE
  m date := date_trunc('month', CURRENT_DATE)::date;
  v_acc int; v_stmt int; v_rp int; r record; it jsonb; v_q agent.chat_prompts; v_res jsonb; v_key text; v_nid int; v_chain jsonb; v_tx jsonb; v_bal numeric;
  v_old date[]; v_new date[]; v_from date; v_n int := 0; v_first date; v_second date;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__pda_o__', 'Olli Muster', 'owner') ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id = '7871';
  DELETE FROM finance.bank_todos;
  v_acc := (finance.fn_create_account('{"name": "__pda_giro__", "account_type": "cash", "currency": "EUR"}')->>'account_id')::int;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_acc, (m - interval '5 months')::date, (m + interval '1 month')::date - 1, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt;
  FOR r IN SELECT p.plan, n.paid, e.every, l.last, a.changed FROM (VALUES (1), (13), (28), (-1)) p(plan), (VALUES (1), (15), (-1)) n(paid), (VALUES (1), (3)) e(every),
                  (VALUES (0), (1)) l(last), (VALUES (false), (true)) a(changed) LOOP
    FOREACH v_key IN ARRAY ARRAY['take', 'keep'] LOOP
      BEGIN
        -- letzter Beleg im laufenden Monat oder einen davor; changed: dazu ein neuer Betrag ab dem Monat danach
        v_second := (m - make_interval(months => r.last))::date;
        v_first := (v_second - make_interval(months => r.every))::date;
        v_rp := finance.fn_add_recurring_payment(v_acc, -12.50, 'Chor', r.every::smallint, 'month', r.plan::smallint,
                  finance.fn_schedule_first_occurrence(v_first, 1, 'month', r.plan::smallint, NULL), v_first, NULL, NULL, NULL);
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, bank_statement_id)
        SELECT v_acc, -12.50, finance.fn_schedule_first_occurrence(d, 1, 'month', r.paid::smallint, NULL), 'other', v_rp,
               finance.fn_schedule_first_occurrence(d, 1, 'month', r.plan::smallint, NULL), v_stmt FROM unnest(ARRAY[v_first, v_second]) d;
        IF r.changed THEN PERFORM finance.fn_split_recurring_payment(v_rp, (v_second + interval '1 month')::date, -14, NULL, NULL, NULL, NULL, NULL, NULL); END IF;
        SELECT e INTO it FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e WHERE (e->>'root_id')::int = v_rp;
        IF it IS NULL THEN RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'keine Frage'; END IF;
        INSERT INTO finance.debit_day_notices (root_id, old_day, new_day, due_date, person_id)
        VALUES (v_rp, (it->>'old_day')::smallint, (it->>'new_day')::smallint, (it->>'due_date')::date, '__pda_o__') RETURNING id INTO v_nid;
        INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, sent_at, options, payload)
        VALUES ('7871', '__pda_o__', 'agent.finance', 'debit_day', 'open', now(), finance.fn_debit_day_card(it, NULL)->'options', jsonb_build_object('notice_id', v_nid, 'item', it)) RETURNING * INTO v_q;
        v_old := pg_temp.terms(v_rp, m);
        v_chain := pg_temp.chain(v_rp);
        SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) INTO v_tx FROM finance.transactions x WHERE x.account_id = v_acc;
        v_bal := finance.fn_get_balance(v_acc);
        v_from := finance.fn_debit_day_effective(finance.fn_recurring_lineage_head(v_rp), CURRENT_DATE);
        v_res := finance.fn_prompt_answer_debit_day(jsonb_build_object('prompt', to_jsonb(v_q), 'key', v_key, 'chat_id', '7871', 'lang', 'de'));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL % %: %', v_key, r, v_res; END IF;
        v_new := pg_temp.terms(v_rp, m);
        IF v_key = 'take' THEN
          -- T1
          IF pg_temp.months(v_new) IS DISTINCT FROM pg_temp.months(v_old)
             OR (SELECT array_agg(CASE WHEN o.d < v_from THEN o.d ELSE finance.fn_schedule_first_occurrence(date_trunc('month', o.d)::date, 1, 'month', (it->>'new_day')::smallint, NULL) END ORDER BY o.d)
                   FROM unnest(v_old) o(d)) IS DISTINCT FROM v_new THEN RAISE EXCEPTION 'FAIL T1 %: % statt % (ab %)', r, v_new, v_old, v_from; END IF;
          IF (SELECT amount FROM finance.recurring_payments WHERE id = finance.fn_recurring_lineage_head(v_rp)) <> (CASE WHEN r.changed THEN -14 ELSE -12.50 END)
             OR EXISTS (SELECT 1 FROM finance.bank_todos) THEN RAISE EXCEPTION 'FAIL T1 %: Betrag oder Bank-Aufgabe: %', r, pg_temp.chain(v_rp); END IF;
        -- T2
        ELSIF pg_temp.chain(v_rp) IS DISTINCT FROM v_chain THEN RAISE EXCEPTION 'FAIL T2 %: Kette veraendert', r; END IF;
        UPDATE finance.debit_day_notices SET asked_at = now() - interval '40 days';
        IF finance.fn_get_balance(v_acc) IS DISTINCT FROM v_bal
           OR (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM finance.transactions x WHERE x.account_id = v_acc) IS DISTINCT FROM v_tx
           OR EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e WHERE (e->>'root_id')::int = v_rp) THEN
          RAISE EXCEPTION 'FAIL T1/T2 % %: Buchungen oder Liste', v_key, r; END IF;
        -- T3
        v_chain := pg_temp.chain(v_rp);
        v_res := finance.fn_prompt_answer_debit_day(jsonb_build_object('prompt', to_jsonb(v_q), 'key', 'take', 'chat_id', '7871', 'lang', 'de'));
        IF v_res->>'reason' IS DISTINCT FROM 'answered' OR pg_temp.chain(v_rp) IS DISTINCT FROM v_chain
           OR (SELECT status FROM finance.debit_day_notices WHERE id = v_nid) IS DISTINCT FROM (CASE v_key WHEN 'take' THEN 'taken' ELSE 'kept' END)
           OR (SELECT status FROM agent.chat_prompts WHERE id = v_q.id) <> 'superseded' THEN RAISE EXCEPTION 'FAIL T3 % %: %', v_key, r, v_res; END IF;
        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;
  -- von 4 x 3 Paaren liegen acht mehr als 3 Tage auseinander, je 8 Lagen und 2 Antworten
  IF v_n <> 128 THEN RAISE EXCEPTION 'FAIL: % von 128 Antworten', v_n; END IF;
  RAISE NOTICE 'PASS prop debit day answer vs chain [% Antworten, T1-T3]', v_n;
END $$;
ROLLBACK;
