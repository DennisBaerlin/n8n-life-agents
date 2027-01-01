-- tests/db/finance/test_prop_bank_todos_told_vs_morning.sql
-- Eigenschafts-Test: nach fn_bank_todo_told haengen die Tage der Nachfragen (fn_bank_todo_morning) nur am Ja und am Beginn, nicht an der
-- Vorgeschichte des Punkts (nie gemeldet, Meldung gerade unterwegs, alle Runden schon gemeldet), fuer Owner und Inhaber gleich.
-- Von Hand: Beginn in 14 Tagen -> Tag 7 und 21; Beginn in 20 Tagen -> Tag 13 (7 Tage vorher) und 21. Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'bt', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pt_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7921,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__pt_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7922,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES
  ('remind_bank_todo', 'finance', 'household', TRUE), ('remind_bank_todo_person', 'finance', 'person', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = excluded.default_enabled;
INSERT INTO core.config (package, category, key, value) VALUES
  ('finance', 'cron_enable', 'remind_bank_todo', 'true'), ('finance', 'cron_enable', 'remind_bank_todo_person', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';

DO $$
DECLARE
  v_a int; v_b int; v_rp int; v_id int; v_gap int; v_past text; v_ev text; v_who text; v_n int := 0; v_days text; v_expect text; d int; k text;
  -- first_sent_at::date rechnet in der Zone der Sitzung: kurz nach Mitternacht Ortszeit liegt das Datum einen Tag zurueck.
  v_off int := core.fn_today() - now()::date;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('__pt_a__', 'cash', 'EUR', 'active', 'Lindenbank', '__pt_p__') RETURNING id INTO v_a;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__pt_b__', 'cash', 'EUR', 'active') RETURNING id INTO v_b;
  FOREACH v_gap IN ARRAY ARRAY[14, 20] LOOP
    v_expect := CASE v_gap WHEN 14 THEN (7 - v_off)::text ELSE '13' END || ',' || (21 - v_off);
    FOREACH v_past IN ARRAY ARRAY['neu', 'unterwegs', 'alt'] LOOP FOREACH v_ev IN ARRAY ARRAY['setup', 'change'] LOOP
      FOREACH v_who IN ARRAY ARRAY['owner', '__pt_p__'] LOOP
        BEGIN
          INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
          SELECT 'Ausgleich', v_a, v_b, -140, 'month', 6, s, s FROM (SELECT core.fn_today() + CASE v_ev WHEN 'setup' THEN v_gap ELSE -60 END AS s) x RETURNING id INTO v_rp;
          IF v_ev = 'change' THEN
            INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
            VALUES (v_a, -140, core.fn_today() - 30, 'transfer', v_rp, core.fn_today() - 30, gen_random_uuid());
            v_rp := (finance.fn_split_recurring_payment(v_rp, core.fn_today() + v_gap, -155, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;
          END IF;
          PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_' || v_ev);
          SELECT id INTO v_id FROM finance.bank_todos WHERE head_id = v_rp AND status = 'open' AND event = v_ev;
          IF v_past = 'unterwegs' THEN
            PERFORM core.fn_morning_reserve('finance:bank_todo', v_id || ':r0:' || v_who);
          ELSIF v_past = 'alt' THEN
            UPDATE finance.bank_todos SET created_at = now() - interval '23 days', first_sent_at = now() - interval '22 days' WHERE id = v_id;
            FOREACH k IN ARRAY ARRAY['r0', 'r1', 'r2'] LOOP
              PERFORM core.fn_should_notify('finance:bank_todo', v_id || ':' || k || ':' || w) FROM unnest(ARRAY['owner', '__pt_p__']) w;
            END LOOP;
          END IF;
          IF (finance.fn_bank_todo_told(v_rp)->>'id')::int IS DISTINCT FROM v_id THEN RAISE EXCEPTION 'FAIL Punkt % % %', v_gap, v_past, v_ev; END IF;
          v_days := NULL;
          FOR d IN 0..24 LOOP
            IF finance.fn_bank_todo_morning(jsonb_build_object('person_id', CASE v_who WHEN 'owner' THEN '__pt_o__' ELSE v_who END,
                 'chat_id', CASE v_who WHEN 'owner' THEN '7921' ELSE '7922' END, 'role', CASE v_who WHEN 'owner' THEN 'owner' ELSE 'partner' END), core.fn_today() + d) <> '[]'::jsonb THEN
              v_days := concat_ws(',', v_days, d);
            END IF;
          END LOOP;
          IF v_days IS DISTINCT FROM v_expect THEN RAISE EXCEPTION 'FAIL Beginn in % Tagen, % % %: Tage % statt %', v_gap, v_past, v_ev, v_who, v_days, v_expect; END IF;
          v_n := v_n + 1;
          RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
        EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
        END;
      END LOOP;
    END LOOP; END LOOP;
  END LOOP;
  IF v_n <> 24 THEN RAISE EXCEPTION 'FAIL: % von 24 Faellen', v_n; END IF;
  RAISE NOTICE 'PASS prop bank todos told vs morning [% Faelle]', v_n;
END $$;
ROLLBACK;
