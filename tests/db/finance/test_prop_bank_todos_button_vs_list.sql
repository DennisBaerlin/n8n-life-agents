-- tests/db/finance/test_prop_bank_todos_button_vs_list.sql
-- Eigenschafts-Test: Knopf "bei dieser Bank erledigt" (fn_handle_bank_todo_cb) gegen die Bank-Liste (fn_bank_todo_groups)
-- und die naechste Nachricht.
--   K1 nach dem Tipp fehlen in der Liste genau die Punkte der getippten Gruppe (Bank + Inhaber), alle anderen bleiben
--   K2 die naechste Nachricht enthaelt keinen erledigten Punkt
--   K3 ein zweiter Tipp aendert die Liste nicht
-- Jede Gruppe, die der Owner bzw. das Mitglied sieht, in einem eigenen Savepoint. Werte erfunden.
BEGIN;

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'bt', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pbk_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7831,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__pbk_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7832,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES
  ('remind_bank_todo', 'finance', 'household', TRUE), ('remind_bank_todo_person', 'finance', 'person', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = excluded.default_enabled;
INSERT INTO core.config (package, category, key, value) VALUES
  ('finance', 'cron_enable', 'remind_bank_todo', 'true'), ('finance', 'cron_enable', 'remind_bank_todo_person', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';

CREATE FUNCTION pg_temp.mk(p_name text, p_acct int, p_tgt int) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v int;
BEGIN
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
  VALUES (p_name, p_acct, p_tgt, -36.70, 'month', 9, core.fn_today() + 4, core.fn_today() + 4) RETURNING id INTO v;
  PERFORM finance.fn_bank_note_recorded(v, 'bank_setup');
END $f$;
CREATE FUNCTION pg_temp.listed(p_chat text) RETURNS int[] LANGUAGE sql AS $f$
  SELECT COALESCE(array_agg((i->>'id')::int ORDER BY (i->>'id')::int), '{}')
    FROM jsonb_array_elements(finance.fn_bank_todo_groups(p_chat)) g, jsonb_array_elements(g->'items') i;
$f$;

DO $$
DECLARE
  v_o int; v_o2 int; v_onb int; v_p int; v_t int; v_chat text; g jsonb; v_all int[]; v_mine int[]; v_grp int[]; v_res jsonb; r jsonb;
  v_n int := 0;
BEGIN
  DELETE FROM finance.bank_todos; DELETE FROM core.notification_state WHERE source = 'finance:bank_todo';
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__pbk_o__','cash','EUR','active','Beispielbank','__pbk_o__') RETURNING id INTO v_o;
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__pbk_o2__','cash','EUR','active','Zweitbank','__pbk_o__') RETURNING id INTO v_o2;
  INSERT INTO finance.accounts (name, account_type, currency, status, owner_person_id) VALUES ('__pbk_onb__','cash','EUR','active','__pbk_o__') RETURNING id INTO v_onb;
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__pbk_p__','cash','EUR','active','Beispielbank','__pbk_p__') RETURNING id INTO v_p;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__pbk_t__','cash','EUR','active') RETURNING id INTO v_t;
  -- abwechselnd angelegt, damit die id-Bereiche der Gruppen sich ueberlappen
  PERFORM pg_temp.mk('a1', v_o, v_t);  PERFORM pg_temp.mk('p1', v_p, v_t);  PERFORM pg_temp.mk('b1', v_o2, v_t);
  PERFORM pg_temp.mk('n1', v_onb, v_t); PERFORM pg_temp.mk('a2', v_o, v_t); PERFORM pg_temp.mk('p2', v_p, v_t);
  PERFORM pg_temp.mk('b2', v_o2, v_t);
  UPDATE finance.bank_todos SET created_at = now() - interval '100 hours';

  FOREACH v_chat IN ARRAY ARRAY['7831', '7832'] LOOP
    v_mine := pg_temp.listed(v_chat);
    FOR g IN SELECT e FROM jsonb_array_elements(finance.fn_bank_todo_groups(v_chat)) e LOOP
      BEGIN
        v_all := pg_temp.listed('7831');
        SELECT array_agg((i->>'id')::int ORDER BY (i->>'id')::int) INTO v_grp FROM jsonb_array_elements(g->'items') i;
        v_res := finance.fn_handle_bank_todo_cb(jsonb_build_object('data', 'btodo:' || (g->>'first_id') || ':' || (g->>'max_id'),
                   'chat_id', v_chat, 'chat_type', 'private'));
        -- K1
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'closed')::int IS DISTINCT FROM cardinality(v_grp)
           OR pg_temp.listed('7831') IS DISTINCT FROM (SELECT COALESCE(array_agg(x ORDER BY x), '{}') FROM unnest(v_all) x WHERE x <> ALL (v_grp))
           OR pg_temp.listed(v_chat) IS DISTINCT FROM (SELECT COALESCE(array_agg(x ORDER BY x), '{}') FROM unnest(v_mine) x WHERE x <> ALL (v_grp)) THEN
          RAISE EXCEPTION 'FAIL K1 chat % Gruppe %: % Liste % vorher %', v_chat, v_grp, v_res, pg_temp.listed('7831'), v_all; END IF;
        -- K2
        DELETE FROM core.proactive_budget; DELETE FROM core.proactive_deferred;
        r := finance.fn_bank_todo_claim();
        IF EXISTS (SELECT 1 FROM jsonb_array_elements(r) m, jsonb_array_elements(m->'groups') mg, jsonb_array_elements(mg->'items') i
                    WHERE (i->>'id')::int = ANY (v_grp)) THEN
          RAISE EXCEPTION 'FAIL K2 Gruppe %: erledigter Punkt in der Nachricht %', v_grp, r; END IF;
        -- K3
        v_all := pg_temp.listed('7831');
        v_res := finance.fn_handle_bank_todo_cb(jsonb_build_object('data', 'btodo:' || (g->>'first_id') || ':' || (g->>'max_id'),
                   'chat_id', v_chat, 'chat_type', 'private'));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' <> 'nothing_open' OR pg_temp.listed('7831') IS DISTINCT FROM v_all THEN
          RAISE EXCEPTION 'FAIL K3 Gruppe %: %', v_grp, v_res; END IF;
        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;
  IF v_n <> 5 THEN RAISE EXCEPTION 'FAIL: % Gruppen statt 5 (Owner 4, Mitglied 1)', v_n; END IF;
  RAISE NOTICE 'PASS prop bank todos button vs list [% Gruppen, K1-K3]', v_n;
END $$;

ROLLBACK;
