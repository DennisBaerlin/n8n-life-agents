-- tests/db/finance/test_prop_price_up_answer_vs_chain.sql
-- Eigenschafts-Test: Antwort auf "Preis gestiegen" (fn_prompt_answer_price_up, fn_price_up_close_prompt) gegen die
-- Raten-Kette, die Liste der Erhoehungen (fn_price_increases) und den Tipp-Weg.
--   T1 take: die naechste Faelligkeit nennt den neuen Betrag, gebuchte Zahlungen und Saldo bleiben, die Erhoehung ist aus
--      der Liste, die anderen unveraendert
--   T2 wrong: die Kette bleibt Zeile fuer Zeile gleich, die Erhoehung kommt auch nach der Nachfrage-Frist nie wieder
--   T3 ein zweiter Tipp auf eine beantwortete Meldung aendert Kette und Merker nicht und schliesst nur diese Frage
--   T4 geschlossene Frage: nur sie wird superseded, ein zweites Schliessen laesst den Zeitpunkt stehen, ein Tipp darauf wirkt nicht
-- Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'pu', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__ppa_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7851,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('price_up', 'finance.fn_prompt_answer_price_up', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;

CREATE FUNCTION pg_temp.chain(p_rp int) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp));
$f$;
CREATE FUNCTION pg_temp.ask(p_item jsonb) RETURNS agent.chat_prompts LANGUAGE plpgsql AS $f$
DECLARE v_nid int; v_q agent.chat_prompts;
BEGIN
  INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
  VALUES ((p_item->>'root_id')::int, ((p_item->>'amount_new')::numeric * 100)::bigint, ((p_item->>'amount_old')::numeric * 100)::bigint,
          (p_item->>'due_date')::date, '__ppa_o__')
  RETURNING id INTO v_nid;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, sent_at, options, payload)
  VALUES ('7851', '__ppa_o__', 'agent.finance', 'price_up', 'open', now(), (finance.fn_price_up_card(p_item, NULL))->'options',
          jsonb_build_object('notice_id', v_nid, 'item', p_item))
  RETURNING * INTO v_q;
  RETURN v_q;
END $f$;

DO $$
DECLARE
  t date := current_date;
  v_acc int; v_stmt int; v_rp int; r record; it jsonb; v_all jsonb; v_rest jsonb; v_q agent.chat_prompts; v_res jsonb; v_key text;
  v_chain jsonb; v_tx jsonb; v_bal numeric; v_next date; v_head int; v_notice jsonb; v_other bigint; v_at timestamptz; v_n int := 0;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__ppa_o__', 'Olli Muster', 'owner') ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id = '7851';
  DELETE FROM finance.price_up_notices;
  v_acc := (finance.fn_create_account(jsonb_build_object('name', '__ppa_giro__', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '3900', 'opening_balance_date', to_char(t - 380, 'YYYY-MM-DD')))->>'account_id')::int;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_acc, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt;
  FOR r IN SELECT * FROM (VALUES ('Beispiel-Chor', 14.20, 17.80), ('Beispiel-Cloud', 6.45, 8.95), ('Beispiel-Kursraum', 51.00, 59.50)) x(name, old, new) LOOP
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES (r.name, v_acc, -r.old, 'month', t - 150, t - 150) RETURNING id INTO v_rp;
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 60));
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 30, 'amount', r.new));
    UPDATE finance.transactions SET bank_statement_id = v_stmt WHERE recurring_payment_id = v_rp;
  END LOOP;
  v_all := finance.fn_price_increases('{}'::jsonb)->'items';
  IF jsonb_array_length(v_all) <> 3 THEN RAISE EXCEPTION 'FAIL setup: %', v_all; END IF;

  FOR it IN SELECT e FROM jsonb_array_elements(v_all) e LOOP
    FOREACH v_key IN ARRAY ARRAY['take', 'wrong'] LOOP
      BEGIN
        v_rp := (it->>'root_id')::int;
        v_q := pg_temp.ask(it);
        SELECT COALESCE(jsonb_agg(e ORDER BY o), '[]'::jsonb) INTO v_rest
          FROM jsonb_array_elements(v_all) WITH ORDINALITY x(e, o) WHERE (e->>'root_id')::int <> v_rp;
        v_chain := pg_temp.chain(v_rp);
        SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) INTO v_tx FROM finance.transactions x WHERE x.account_id = v_acc;
        v_bal := finance.fn_get_balance(v_acc);
        v_next := finance.fn_recurring_next_due(v_rp, t + 1);
        v_res := finance.fn_prompt_answer_price_up(jsonb_build_object('prompt', to_jsonb(v_q), 'key', v_key, 'chat_id', '7851', 'lang', 'de'));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL % %: %', v_key, it->>'name', v_res; END IF;
        v_head := finance.fn_recurring_lineage_head(v_rp);
        IF v_key = 'take' THEN
          -- T1
          IF abs(finance.fn_recurring_occurrence_amount(v_head, finance.fn_recurring_next_due(v_head, t + 1))) IS DISTINCT FROM (it->>'amount_new')::numeric THEN
            RAISE EXCEPTION 'FAIL T1 %: naechste Faelligkeit % statt %', it->>'name',
              finance.fn_recurring_occurrence_amount(v_head, finance.fn_recurring_next_due(v_head, t + 1)), it->>'amount_new'; END IF;
          IF (SELECT amount FROM finance.recurring_payments WHERE id = v_head) IS DISTINCT FROM -(it->>'amount_new')::numeric
             OR finance.fn_recurring_next_due(v_head, t + 1) IS DISTINCT FROM v_next THEN
            RAISE EXCEPTION 'FAIL T1 %: Kette %', it->>'name', pg_temp.chain(v_rp); END IF;
        ELSE
          -- T2
          IF pg_temp.chain(v_rp) IS DISTINCT FROM v_chain THEN RAISE EXCEPTION 'FAIL T2 %: Kette veraendert', it->>'name'; END IF;
        END IF;
        IF finance.fn_get_balance(v_acc) IS DISTINCT FROM v_bal
           OR (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM finance.transactions x WHERE x.account_id = v_acc) IS DISTINCT FROM v_tx
           OR finance.fn_price_increases('{}'::jsonb)->'items' IS DISTINCT FROM v_rest THEN
          RAISE EXCEPTION 'FAIL T1/T2 % %: Buchungen oder Liste: % statt %', v_key, it->>'name',
            finance.fn_price_increases('{}'::jsonb)->'items', v_rest; END IF;
        UPDATE finance.price_up_notices SET asked_at = now() - interval '40 days';
        IF finance.fn_price_increases('{}'::jsonb)->'items' IS DISTINCT FROM v_rest THEN
          RAISE EXCEPTION 'FAIL T2 % %: Erhoehung kommt nach der Nachfrage-Frist wieder', v_key, it->>'name'; END IF;
        -- T3
        v_chain := pg_temp.chain(v_rp);
        SELECT jsonb_agg(to_jsonb(x)) INTO v_notice FROM finance.price_up_notices x;
        v_res := finance.fn_prompt_answer_price_up(jsonb_build_object('prompt', to_jsonb(v_q), 'key', 'take', 'chat_id', '7851', 'lang', 'de'));
        IF v_res->>'reason' IS DISTINCT FROM 'answered' OR pg_temp.chain(v_rp) IS DISTINCT FROM v_chain
           OR (SELECT jsonb_agg(to_jsonb(x)) FROM finance.price_up_notices x) IS DISTINCT FROM v_notice
           OR (SELECT status FROM agent.chat_prompts WHERE id = v_q.id) <> 'superseded' THEN
          RAISE EXCEPTION 'FAIL T3 % %: %', v_key, it->>'name', v_res; END IF;
        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;

  -- T4
  v_q := pg_temp.ask(v_all->0);
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, options)
  VALUES ('7851', '__ppa_o__', 'agent.finance', 'choice', 'queued', '[]') RETURNING id INTO v_other;
  PERFORM finance.fn_price_up_close_prompt(jsonb_build_object('prompt', to_jsonb(v_q)));
  SELECT decided_at INTO v_at FROM agent.chat_prompts WHERE id = v_q.id AND status = 'superseded';
  IF v_at IS NULL OR (SELECT status FROM agent.chat_prompts WHERE id = v_other) <> 'queued' THEN
    RAISE EXCEPTION 'FAIL T4: nicht nur diese Frage geschlossen'; END IF;
  PERFORM finance.fn_price_up_close_prompt(jsonb_build_object('prompt', to_jsonb(v_q)));
  IF (SELECT decided_at FROM agent.chat_prompts WHERE id = v_q.id) IS DISTINCT FROM v_at THEN
    RAISE EXCEPTION 'FAIL T4: zweites Schliessen aendert den Zeitpunkt'; END IF;
  v_chain := pg_temp.chain((v_all->0->>'root_id')::int);
  v_res := core.fn_answer_chat_prompt(jsonb_build_object('data', 'q:' || v_q.id || ':take', 'chat_id', '7851', 'chat_type', 'private'));
  IF v_res->>'reason' IS DISTINCT FROM 'outdated' OR pg_temp.chain((v_all->0->>'root_id')::int) IS DISTINCT FROM v_chain THEN
    RAISE EXCEPTION 'FAIL T4: Tipp auf geschlossene Frage wirkt: %', v_res; END IF;

  IF v_n <> 6 THEN RAISE EXCEPTION 'FAIL: % von 6 Antworten', v_n; END IF;
  RAISE NOTICE 'PASS prop price up answer vs chain [% Antworten, T1-T4]', v_n;
END $$;

ROLLBACK;
