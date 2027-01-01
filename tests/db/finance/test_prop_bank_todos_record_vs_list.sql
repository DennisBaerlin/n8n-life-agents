-- tests/db/finance/test_prop_bank_todos_record_vs_list.sql
-- Eigenschafts-Test: Bank-Punkt schreiben (fn_bank_note_recorded) gegen die Bank-Liste (fn_bank_todo_groups).
--   B1 je Kette hoechstens ein offener Punkt, egal in welcher Reihenfolge die Ereignisse kommen
--   B2 seine Art folgt nur aus der Ereignis-Folge und daraus, ob die Kette schon lief
--   B3 die Liste zeigt genau den offenen Punkt (gleiche id, gleiche Art), wenn er sichtbar ist, sonst nichts
--      (gelaufen heisst eingerichtet: nach „einrichten“ ist dann jede Aenderung eine Aenderung und steht auf der Liste)
--   B4 ein schon gesendeter Punkt mit neuer Art oder neuen Werten (setup, change) und ein „einrichten“, dessen Kette schon lief, bekommt eine neue Zeile
--      ohne Sende-Stempel, sonst bleibt id und Stempel
-- Alle Folgen aus drei Ereignissen x nie gelaufen/gelaufen x nicht gesendet/gesendet. Werte erfunden.
BEGIN;

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'bt', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pbr_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7811,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;

CREATE FUNCTION pg_temp.listed() RETURNS text LANGUAGE sql AS $f$
  SELECT COALESCE(string_agg((i->>'id') || ':' || (i->>'event'), ',' ORDER BY (i->>'id')::int), '')
    FROM jsonb_array_elements(finance.fn_bank_todo_groups('7811')) g, jsonb_array_elements(g->'items') i;
$f$;

DO $$
DECLARE
  c_ev CONSTANT text[] := ARRAY['setup', 'change', 'stop'];
  v_a int; v_b int; v_rp int; v_n int := 0; v_seq text[]; i int; j int; k int; v_ran boolean; v_sent boolean;
  v_step int; v_expect text; v_old finance.bank_todos%ROWTYPE; v_new finance.bank_todos%ROWTYPE; v_note jsonb; v_list text; v_hist text[];
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id)
  VALUES ('__pbr_a__', 'cash', 'EUR', 'active', 'Beispielbank', '__pbr_o__') RETURNING id INTO v_a;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__pbr_b__', 'cash', 'EUR', 'active') RETURNING id INTO v_b;

  FOR i IN 1..3 LOOP FOR j IN 1..3 LOOP FOR k IN 1..3 LOOP
    FOREACH v_ran IN ARRAY ARRAY[false, true] LOOP
      FOREACH v_sent IN ARRAY ARRAY[false, true] LOOP
        BEGIN
          v_seq := ARRAY[c_ev[i], c_ev[j], c_ev[k]];
          INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
          VALUES ('Beispiel-Uebertrag', v_a, v_b, -47.30, 'month', 6, core.fn_today() + 6, core.fn_today() + 6) RETURNING id INTO v_rp;
          IF v_ran THEN
            INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
            VALUES (v_a, -47.30, core.fn_today(), 'transfer', v_rp, core.fn_today(), gen_random_uuid());
          END IF;
          v_hist := '{}';
          v_old := NULL;
          FOR v_step IN 1..3 LOOP
            v_hist := v_hist || v_seq[v_step];
            v_note := finance.fn_bank_note_recorded(v_rp, 'bank_' || v_seq[v_step]);
            IF jsonb_array_length(v_note) = 0 THEN RAISE EXCEPTION 'FAIL setup % ran %: keine Notiz', v_hist, v_ran; END IF;
            -- B1
            IF (SELECT count(*) FROM finance.bank_todos WHERE head_id = v_rp AND status = 'open') <> 1 THEN
              RAISE EXCEPTION 'FAIL B1 % ran %: nicht genau ein offener Punkt', v_hist, v_ran; END IF;
            SELECT * INTO v_new FROM finance.bank_todos WHERE head_id = v_rp AND status = 'open';
            -- B2
            v_expect := CASE
              WHEN NOT v_ran THEN CASE WHEN v_hist <@ ARRAY['stop'] THEN 'stop' ELSE 'setup' END
              WHEN v_hist[v_step] = 'stop' THEN 'stop'
              WHEN v_hist <@ ARRAY['setup'] THEN 'setup'
              ELSE 'change' END;
            IF v_new.event <> v_expect THEN
              RAISE EXCEPTION 'FAIL B2 % ran % gesendet %: % statt %', v_hist, v_ran, v_sent, v_new.event, v_expect; END IF;
            -- B3
            v_list := pg_temp.listed();
            IF v_list IS DISTINCT FROM (CASE WHEN finance.fn_bank_todo_visible(v_new.id) THEN v_new.id || ':' || v_new.event ELSE '' END) THEN
              RAISE EXCEPTION 'FAIL B3 % ran %: Liste [%], Punkt %', v_hist, v_ran, v_list, to_jsonb(v_new); END IF;
            -- B4
            IF v_old.id IS NOT NULL THEN
              IF (v_old.first_sent_at IS NOT NULL AND (v_old.event <> v_new.event OR v_seq[v_step] <> 'stop')) OR (v_old.event = 'setup' AND v_ran) THEN
                IF v_new.id = v_old.id OR v_new.first_sent_at IS NOT NULL
                   OR (SELECT status FROM finance.bank_todos WHERE id = v_old.id) <> 'done' THEN
                  RAISE EXCEPTION 'FAIL B4 % ran %: Punkt nicht ersetzt', v_hist, v_ran; END IF;
              ELSIF v_new.id <> v_old.id OR v_new.first_sent_at IS DISTINCT FROM v_old.first_sent_at THEN
                RAISE EXCEPTION 'FAIL B4 % ran %: Punkt unnoetig ersetzt', v_hist, v_ran;
              END IF;
            END IF;
            IF v_sent THEN
              UPDATE finance.bank_todos SET first_sent_at = now() WHERE id = v_new.id;
              v_new.first_sent_at := now();
            END IF;
            v_old := v_new;
          END LOOP;
          v_n := v_n + 1;
          RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
        EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
        END;
      END LOOP;
    END LOOP;
  END LOOP; END LOOP; END LOOP;
  IF v_n <> 108 THEN RAISE EXCEPTION 'FAIL: % von 108 Folgen', v_n; END IF;
  RAISE NOTICE 'PASS prop bank todos record vs list [% Ereignis-Folgen, B1-B4]', v_n;
END $$;

ROLLBACK;
