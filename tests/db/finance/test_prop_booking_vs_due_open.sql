-- tests/db/finance/test_prop_booking_vs_due_open.sql
-- Eigenschafts-Test: fn_book_recurring_transfer gegen die offenen Termine, die Salden und die Deckung.
--   D1 Buchen eines Termins nimmt genau diesen aus fn_recurring_due_open, alle anderen bleiben
--   D2 Quelle -Betrag, Ziel +Betrag (Rueckgabe amount = gebuchter Betrag, auch bei abweichendem Ist-Betrag)
--   D3 fn_account_funding liest denselben Saldo wie das Konto; der Plan (monthly_out) bleibt vom Buchen unberuehrt
--   D4 Rate eines Sparziels: der Ziel-Anteil auf dem Zielkonto und der Fortschritt steigen um den gebuchten Betrag
-- Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.open_dates(p_rp int, p_from date, p_until date) RETURNS date[] LANGUAGE sql AS $f$
  SELECT coalesce(array_agg(o.due_date ORDER BY o.due_date), '{}') FROM finance.fn_recurring_due_open(p_from, p_until) o
  WHERE o.recurring_payment_id = p_rp;
$f$;

DO $$
DECLARE
  v_src INT; v_dst INT; v_pot INT; v_res JSONB; v_rp INT; v_goal INT; v_grp INT;
  v_from DATE := (date_trunc('month', current_date) - interval '6 months')::date;
  v_dates DATE[]; v_before DATE[]; v_d DATE; v_i INT; v_amt NUMERIC; v_s0 NUMERIC; v_t0 NUMERIC;
  v_out NUMERIC; v_share0 NUMERIC; v_cur0 NUMERIC; v_share NUMERIC; v_cur NUMERIC; v_f JSONB;
BEGIN
  v_src := (finance.fn_create_account('{"name":"__prop_due_src__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_dst := (finance.fn_create_account('{"name":"__prop_due_dst__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_pot := (finance.fn_create_account('{"name":"__prop_due_pot__","account_type":"cash"}'::jsonb)->>'account_id')::int;

  v_res := finance.fn_create_recurring_transfer(jsonb_build_object('name','__prop_due_rt__','from_account_id',v_src,
    'to_account_id',v_dst,'amount',137.50,'schedule_unit','month','schedule_day_of_month',5,'first_payment_date',v_from + 4));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL D setup: %', v_res; END IF;
  v_rp := (v_res->>'recurring_payment_id')::int;
  v_res := finance.fn_create_savings_goal(jsonb_build_object('name','__prop_due_goal__','target_amount',4100,
    'monthly_savings_rate',83,'account_id',v_src,'reserve_account_id',v_pot,'schedule_day_of_month',9,'first_payment_date',v_from + 8));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL D setup goal: %', v_res; END IF;
  v_goal := (v_res->>'goal_id')::int; v_grp := (v_res->>'recurring_payment_id')::int;

  FOREACH v_rp IN ARRAY ARRAY[v_rp, v_grp] LOOP
    v_dates := pg_temp.open_dates(v_rp, v_from, current_date);
    IF cardinality(v_dates) < 5 THEN RAISE EXCEPTION 'FAIL D setup: nur % offene Termine', cardinality(v_dates); END IF;
    -- jeden zweiten zuerst, dann den Rest (Reihenfolge egal)
    v_dates := ARRAY(SELECT d FROM unnest(v_dates) WITH ORDINALITY t(d, n) ORDER BY (n % 2), n);
    v_i := 0;
    FOREACH v_d IN ARRAY v_dates LOOP
      v_i := v_i + 1;
      v_before := pg_temp.open_dates(v_rp, v_from, current_date);
      v_s0 := finance.fn_get_balance(v_src);
      v_t0 := finance.fn_get_balance(CASE WHEN v_rp = v_grp THEN v_pot ELSE v_dst END);
      v_out := (finance.fn_account_funding(v_src)->>'monthly_out')::numeric;
      SELECT coalesce(sum(share_native), 0) INTO v_share0 FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = v_pot;
      SELECT current_amount INTO v_cur0 FROM finance.savings_goal_progress WHERE id = v_goal;

      v_res := finance.fn_book_recurring_transfer(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', v_d)
        || CASE WHEN v_i % 3 = 0 THEN jsonb_build_object('amount', 61.15) ELSE '{}'::jsonb END);
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL D book % %: %', v_rp, v_d, v_res; END IF;
      v_amt := -(v_res->>'amount')::numeric;
      IF v_amt <> (CASE WHEN v_i % 3 = 0 THEN 61.15 ELSE -(v_res->>'plan_amount')::numeric END) THEN
        RAISE EXCEPTION 'FAIL D2 Betrag %: %', v_d, v_res; END IF;

      IF pg_temp.open_dates(v_rp, v_from, current_date) IS DISTINCT FROM array_remove(v_before, v_d) THEN
        RAISE EXCEPTION 'FAIL D1 % %: vorher % nachher %', v_rp, v_d, v_before, pg_temp.open_dates(v_rp, v_from, current_date); END IF;
      IF finance.fn_get_balance(v_src) - v_s0 <> -v_amt
         OR finance.fn_get_balance(CASE WHEN v_rp = v_grp THEN v_pot ELSE v_dst END) - v_t0 <> v_amt THEN
        RAISE EXCEPTION 'FAIL D2 Salden % %: % / %', v_rp, v_d, finance.fn_get_balance(v_src) - v_s0, v_amt; END IF;
      v_f := finance.fn_account_funding(v_src);
      IF (v_f->>'balance')::numeric IS DISTINCT FROM round(finance.fn_get_balance(v_src), 2)
         OR (v_f->>'monthly_out')::numeric IS DISTINCT FROM v_out THEN
        RAISE EXCEPTION 'FAIL D3 % %: %, Saldo %, monthly_out vorher %', v_rp, v_d, v_f, finance.fn_get_balance(v_src), v_out; END IF;

      SELECT coalesce(sum(share_native), 0) INTO v_share FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = v_pot;
      SELECT current_amount INTO v_cur FROM finance.savings_goal_progress WHERE id = v_goal;
      IF v_share - v_share0 <> (CASE WHEN v_rp = v_grp THEN v_amt ELSE 0 END)
         OR v_cur - v_cur0 <> (CASE WHEN v_rp = v_grp THEN v_amt ELSE 0 END) THEN
        RAISE EXCEPTION 'FAIL D4 % %: Anteil % -> %, Fortschritt % -> %, gebucht %', v_rp, v_d, v_share0, v_share, v_cur0, v_cur, v_amt; END IF;
    END LOOP;
    IF cardinality(pg_temp.open_dates(v_rp, v_from, current_date)) <> 0 THEN RAISE EXCEPTION 'FAIL D1 Rest offen %', v_rp; END IF;
  END LOOP;

  RAISE NOTICE 'PASS prop booking vs due open [wiederkehrende Umbuchung und Sparziel-Rate]';
END $$;

ROLLBACK;
