-- tests/db/finance/test_prop_goal_reserve_switch_vs_funding.sql
-- Eigenschafts-Test: Der Topf eines Sparziels wechselt von Konto A nach Konto B (fn_set_savings_goal reserve_account_id
-- bzw. direkt finance.fn_apply_goal_reserve). Lesende Seite vorher/nachher:
--   W1 Spar-Deckung (fn_account_flows/fn_account_funding): A verliert genau die Rate der Ziel-Kette als Monats-Eingang,
--      B gewinnt sie; die Summe monthly_in ueber beide Konten bleibt gleich
--   W2 Tagesreihe (fn_account_projection, heute bis +24 Monate): Stand A + Stand B ist an jedem Tag gleich; B liegt am
--      Horizont-Ende um genau die Summe der offenen Ziel-Raten hoeher
--   W3 Vorschau (fn_upcoming_payments): dieselben Ziel-Termine mit demselben Betrag, nachher alle mit Ziel B
--   W4 Reserve-Sicht: savings_goal_account_share unveraendert (kein Geld bewegt), fn_goal_reserve_accounts fuehrt B als
--      Topf, A nur noch mit Anteil > 0; reserved (Ziel-Geld heute) beider Konten unveraendert
--   W5 abgelaufene Kettenglieder (valid_to <= heute) bleiben auf A, laufende und kommende Glieder zeigen auf B
-- Faelle: Rate mit einem Glied; Kette mit abgelaufenem Glied (Abschluss + Wiedereroeffnen); Kette mit laufendem
-- Vorgaenger (Raten-Aenderung nach einer gebuchten Rate). Jeder Fall ueber das Werkzeug und ueber den direkten Aufruf.
BEGIN;

DO $$
DECLARE
  v_t      DATE := current_date;
  v_until  DATE := (current_date + interval '24 months')::date;
  v_past   DATE := (date_trunc('month', current_date) - interval '2 months')::date + 14;
  v_share_a NUMERIC;
  v_case   TEXT; v_path TEXT;
  v_giro INT; v_a INT; v_b INT; v_goal INT; v_head INT;
  v_lin    INT[];
  v_res    JSONB;
  v_fa JSONB; v_fb JSONB; v_fa2 JSONB; v_fb2 JSONB;
  v_rate   NUMERIC; v_rate_b NUMERIC; v_rest_a NUMERIC; v_due_sum NUMERIC; v_delta_b NUMERIC; v_b_end NUMERIC;
  v_up_before TEXT; v_up_after TEXT; v_sh_before TEXT; v_sh_after TEXT; v_txt TEXT;
  v_proj   JSONB;
  v_n INT := 0;
BEGIN
  FOREACH v_case IN ARRAY ARRAY['ein_glied','abgelaufenes_glied','laufender_vorgaenger'] LOOP
    FOREACH v_path IN ARRAY ARRAY['werkzeug','direkt'] LOOP
      BEGIN
        SELECT (finance.fn_create_account('{"name":"__prop_grs_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_giro;
        SELECT (finance.fn_create_account('{"name":"__prop_grs_topf_a__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_a;
        SELECT (finance.fn_create_account('{"name":"__prop_grs_topf_b__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_b;
        PERFORM finance.fn_book_transaction(jsonb_build_object('account_id',v_giro,'amount',5000,'direction','inflow',
                  'category','other','description','__prop_grs_start__','transaction_date',v_t::text));
        -- abgelaufenes Glied: die Rate lief schon (erste Rate vor zwei Monaten, beide gebucht)
        v_res := finance.fn_create_savings_goal(jsonb_build_object('name','__prop_grs_ziel__','target_amount',20000,
                   'monthly_savings_rate',100,'account_id',v_giro,'reserve_account_id',v_a,'schedule_day_of_month',15,
                   'first_payment_date',CASE WHEN v_case = 'abgelaufenes_glied' THEN v_past::text ELSE '' END));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'recurring_payment_id' IS NULL THEN
          RAISE EXCEPTION 'FAIL [setup %] Ziel: %', v_case, v_res; END IF;
        v_goal := (v_res->>'goal_id')::int;

        IF v_case = 'abgelaufenes_glied' THEN
          SELECT recurring_payment_id INTO v_head FROM finance.savings_goals WHERE id = v_goal;
          FOR i IN 0..1 LOOP
            v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_head,
                       'due_date',(v_past + make_interval(months => i))::date));
            IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [setup %] Buchung: %', v_case, v_res; END IF;
          END LOOP;
          -- Abschluss (Rate endet heute) und Wiedereroeffnen (Folge-Glied ab heute): das alte Glied ist abgelaufen
          v_res := finance.fn_close_savings_goal(jsonb_build_object('savings_goal_name','__prop_grs_ziel__',
                     'outcome','completed','force',true));
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'action' IS DISTINCT FROM 'closed' THEN
            RAISE EXCEPTION 'FAIL [setup %] Abschluss: %', v_case, v_res; END IF;
          v_res := finance.fn_set_savings_goal(jsonb_build_object('goal_id',v_goal,'status','active'));
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [setup %] Wiedereroeffnen: %', v_case, v_res; END IF;
        ELSIF v_case = 'laufender_vorgaenger' THEN
          -- erste Rate vorab gebucht, dann neue Rate: Split am naechsten offenen Termin, der Vorgaenger laeuft bis dahin
          SELECT recurring_payment_id INTO v_head FROM finance.savings_goals WHERE id = v_goal;
          v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_head,
                     'due_date',(SELECT first_payment_date FROM finance.recurring_payments WHERE id = v_head),
                     'transaction_date',v_t::text));
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [setup %] Buchung: %', v_case, v_res; END IF;
          v_res := finance.fn_set_savings_goal(jsonb_build_object('goal_id',v_goal,'target_amount',25000));
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [setup %] Raten-Aenderung: %', v_case, v_res; END IF;
        END IF;

        SELECT recurring_payment_id INTO v_head FROM finance.savings_goals WHERE id = v_goal;
        v_lin := ARRAY(SELECT finance.fn_recurring_lineage(v_head));
        IF (v_case = 'ein_glied' AND cardinality(v_lin) <> 1)
           OR (v_case = 'abgelaufenes_glied' AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments
                                                             WHERE id = ANY (v_lin) AND valid_to <= v_t))
           OR (v_case = 'laufender_vorgaenger' AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments
                                                               WHERE id = ANY (v_lin) AND id <> v_head AND valid_to > v_t)) THEN
          RAISE EXCEPTION 'FAIL [setup %] Kette nicht wie geplant: %', v_case,
            (SELECT json_agg(row_to_json(r)) FROM finance.recurring_payments r WHERE r.id = ANY (v_lin)); END IF;

        -- vorher
        SELECT COALESCE(sum(f.monthly), 0) INTO v_rate FROM finance.fn_account_flows(v_a) f
         WHERE f.rp_id = ANY (v_lin) AND f.side = 'in';
        IF v_rate <= 0 THEN RAISE EXCEPTION 'FAIL [setup %] Ziel-Rate zaehlt nicht als Eingang von A', v_case; END IF;
        v_fa := finance.fn_account_funding(v_a); v_fb := finance.fn_account_funding(v_b);
        SELECT string_agg(u.due_date || '/' || u.account_id || '/' || u.amount, ', ' ORDER BY u.due_date)
          INTO v_up_before FROM finance.fn_upcoming_payments(v_t, v_until) u WHERE u.recurring_payment_id = ANY (v_lin);
        SELECT string_agg(s.account_id || '=' || s.share_native, ', ' ORDER BY s.account_id)
          INTO v_sh_before FROM finance.savings_goal_account_share s WHERE s.goal_id = v_goal;
        SELECT s.share_native INTO v_share_a FROM finance.savings_goal_account_share s WHERE s.goal_id = v_goal AND s.account_id = v_a;
        IF v_case <> 'ein_glied' AND COALESCE(v_share_a, 0) <= 0 THEN
          RAISE EXCEPTION 'FAIL [setup %] gebuchte Raten ohne Anteil auf A', v_case; END IF;
        SELECT jsonb_object_agg(pa.day::text, pa.bal + pb.bal) INTO v_proj
          FROM finance.fn_account_projection(v_a, v_t, v_until, 0) pa
          JOIN finance.fn_account_projection(v_b, v_t, v_until, 0) pb ON pb.day = pa.day;
        SELECT pb.bal INTO v_b_end FROM finance.fn_account_projection(v_b, v_t, v_until, 0) pb WHERE pb.day = v_until;
        IF EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_until) u
                    WHERE u.recurring_payment_id = ANY (v_lin) AND u.target_account_id IS DISTINCT FROM v_a) THEN
          RAISE EXCEPTION 'FAIL [setup %] Ziel-Termine nicht auf A', v_case; END IF;

        -- Topf-Wechsel
        IF v_path = 'werkzeug' THEN
          v_res := finance.fn_set_savings_goal(jsonb_build_object('goal_id',v_goal,'reserve_account_id',v_b));
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'FAIL [% / %] Topf-Wechsel abgelehnt: %', v_case, v_path, v_res - 'card_lines'; END IF;
        ELSE
          PERFORM finance.fn_apply_goal_reserve(v_goal, v_b);
        END IF;

        -- W1
        v_fa2 := finance.fn_account_funding(v_a); v_fb2 := finance.fn_account_funding(v_b);
        SELECT COALESCE(sum(f.monthly), 0) INTO v_rest_a FROM finance.fn_account_flows(v_a) f WHERE f.rp_id = ANY (v_lin);
        SELECT COALESCE(sum(f.monthly), 0) INTO v_rate_b FROM finance.fn_account_flows(v_b) f
         WHERE f.rp_id = ANY (v_lin) AND f.side = 'in';
        IF v_rest_a <> 0 OR v_rate_b <> v_rate
           OR (v_fa->>'monthly_in')::numeric - (v_fa2->>'monthly_in')::numeric <> v_rate
           OR (v_fb2->>'monthly_in')::numeric - (v_fb->>'monthly_in')::numeric <> v_rate
           OR (v_fa->>'monthly_in')::numeric + (v_fb->>'monthly_in')::numeric
              <> (v_fa2->>'monthly_in')::numeric + (v_fb2->>'monthly_in')::numeric THEN
          RAISE EXCEPTION 'FAIL [W1 % / %] Spar-Deckung: Rate % | A in %->% (Rest Kette %) | B in %->% (Kette %)', v_case, v_path,
            v_rate, v_fa->>'monthly_in', v_fa2->>'monthly_in', v_rest_a, v_fb->>'monthly_in', v_fb2->>'monthly_in', v_rate_b; END IF;

        -- W2
        SELECT string_agg(pa.day || ': ' || (v_proj->>pa.day::text) || ' -> ' || (pa.bal + pb.bal), ', ') INTO v_txt
          FROM finance.fn_account_projection(v_a, v_t, v_until, 0) pa
          JOIN finance.fn_account_projection(v_b, v_t, v_until, 0) pb ON pb.day = pa.day
         WHERE (v_proj->>pa.day::text)::numeric IS DISTINCT FROM pa.bal + pb.bal;
        SELECT -sum(u.amount) INTO v_due_sum FROM finance.fn_upcoming_payments(v_t, v_until) u
         WHERE u.recurring_payment_id = ANY (v_lin);
        SELECT pb.bal - v_b_end INTO v_delta_b FROM finance.fn_account_projection(v_b, v_t, v_until, 0) pb WHERE pb.day = v_until;
        IF v_txt IS NOT NULL THEN
          RAISE EXCEPTION 'FAIL [W2 % / %] Summe A+B je Tag veraendert: %', v_case, v_path, v_txt; END IF;
        IF COALESCE(v_due_sum, 0) <= 0 OR v_delta_b IS DISTINCT FROM v_due_sum THEN
          RAISE EXCEPTION 'FAIL [W2 % / %] B steigt am Horizont-Ende um %, offene Ziel-Raten %', v_case, v_path, v_delta_b, v_due_sum; END IF;

        -- W3
        SELECT string_agg(u.due_date || '/' || u.account_id || '/' || u.amount, ', ' ORDER BY u.due_date)
          INTO v_up_after FROM finance.fn_upcoming_payments(v_t, v_until) u WHERE u.recurring_payment_id = ANY (v_lin);
        IF v_up_after IS DISTINCT FROM v_up_before
           OR EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_until) u
                       WHERE u.recurring_payment_id = ANY (v_lin) AND u.target_account_id IS DISTINCT FROM v_b) THEN
          RAISE EXCEPTION 'FAIL [W3 % / %] Ziel-Termine: vorher % | nachher %', v_case, v_path, v_up_before, v_up_after; END IF;

        -- W4
        SELECT string_agg(s.account_id || '=' || s.share_native, ', ' ORDER BY s.account_id)
          INTO v_sh_after FROM finance.savings_goal_account_share s WHERE s.goal_id = v_goal;
        IF v_sh_after IS DISTINCT FROM v_sh_before
           OR NOT EXISTS (SELECT 1 FROM finance.fn_goal_reserve_accounts(v_goal) r WHERE r.account_id = v_b AND r.is_pot)
           OR EXISTS (SELECT 1 FROM finance.fn_goal_reserve_accounts(v_goal) r WHERE r.account_id = v_a AND (r.is_pot OR r.share <= 0))
           OR (COALESCE(v_share_a, 0) > 0) <> EXISTS (SELECT 1 FROM finance.fn_goal_reserve_accounts(v_goal) r WHERE r.account_id = v_a)
           OR (v_fa->>'reserved')::numeric <> (v_fa2->>'reserved')::numeric
           OR (v_fb->>'reserved')::numeric <> (v_fb2->>'reserved')::numeric THEN
          RAISE EXCEPTION 'FAIL [W4 % / %] Reserve-Sicht: Anteile % -> %, Konten %, reserved A %->% B %->%', v_case, v_path,
            v_sh_before, v_sh_after, (SELECT json_agg(row_to_json(r)) FROM finance.fn_goal_reserve_accounts(v_goal) r),
            v_fa->>'reserved', v_fa2->>'reserved', v_fb->>'reserved', v_fb2->>'reserved'; END IF;

        -- W5
        IF EXISTS (SELECT 1 FROM finance.recurring_payments r WHERE r.id = ANY (v_lin)
                    AND r.target_account_id IS DISTINCT FROM
                        CASE WHEN r.id <> v_head AND r.valid_to IS NOT NULL AND r.valid_to <= v_t THEN v_a ELSE v_b END) THEN
          RAISE EXCEPTION 'FAIL [W5 % / %] Kettenglieder falsch umgehaengt: %', v_case, v_path,
            (SELECT json_agg(json_build_object('id', r.id, 'valid_to', r.valid_to, 'target', r.target_account_id))
               FROM finance.recurring_payments r WHERE r.id = ANY (v_lin)); END IF;

        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;
  IF v_n <> 6 THEN RAISE EXCEPTION 'FAIL [Faelle] nur % von 6 Faellen gelaufen', v_n; END IF;
  RAISE NOTICE 'PASS [W1-W5] prop goal reserve switch vs funding (% Faelle)', v_n;
END $$;

ROLLBACK;
