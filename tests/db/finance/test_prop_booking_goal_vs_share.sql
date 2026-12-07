-- tests/db/finance/test_prop_booking_goal_vs_share.sql
-- Eigenschafts-Test: fn_book_savings_goal_transfer gegen den Ziel-Anteil je Konto und den Fortschritt.
--   G1 Einzahlen: Fortschritt +Betrag; Entnehmen: -Betrag; Umschichten: 0
--   G2 savings_goal_account_share je Konto bewegt sich genau mit der Richtung (Reserve-Beine, nie das fremde Konto)
--   G3 die Rueckgabe current_amount ist der Wert der Fortschritts-Sicht; die Salden bewegen sich wie eine Umbuchung
--   G4 nie liegt mehr Ziel-Geld auf einem Konto als sein Saldo hergibt, fn_account_free_balance = Saldo - Anteil
-- Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.share(p_goal int, p_acct int) RETURNS numeric LANGUAGE sql AS $f$
  SELECT coalesce(sum(share_native), 0) FROM finance.savings_goal_account_share WHERE goal_id = p_goal AND account_id = p_acct;
$f$;

DO $$
DECLARE
  v_giro INT; v_p1 INT; v_p2 INT; v_res JSONB; v_goal INT; r RECORD; v_from INT; v_to INT;
  v_s1 NUMERIC; v_s2 NUMERIC; v_sg NUMERIC; v_c0 NUMERIC; v_c NUMERIC; v_b1 NUMERIC; v_b2 NUMERIC; v_bg NUMERIC;
  d1 NUMERIC; d2 NUMERIC; a INT;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__prop_sg_giro__","account_type":"cash","opening_balance":9000}'::jsonb)->>'account_id')::int;
  v_p1 := (finance.fn_create_account('{"name":"__prop_sg_pot1__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_p2 := (finance.fn_create_account('{"name":"__prop_sg_pot2__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_res := finance.fn_create_savings_goal(jsonb_build_object('name','__prop_sg_goal__','target_amount',6400,
    'target_date',current_date + 400,'monthly_savings_rate',90,'account_id',v_giro,'reserve_account_id',v_p1,
    'schedule_day_of_month',1,'first_payment_date',current_date + 5));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL G setup: %', v_res; END IF;
  v_goal := (v_res->>'goal_id')::int;

  FOR r IN SELECT * FROM (VALUES
      (1, 'deposit',    'giro', 'p1', 740.20), (2, 'deposit',    'giro', 'p1', 0.01),   (3, 'withdrawal', 'p1', 'giro', 115.33),
      (4, 'relocate',   'p1',   'p2', 200.00), (5, 'withdrawal', 'p2',   'giro', 50.50), (6, 'deposit',    'giro', 'p1', 318.90),
      (7, 'relocate',   'p2',   'p1', 149.50), (8, 'withdrawal', 'p1',   'giro', 9.99)
    ) x(n, dir, src, dst, amt) ORDER BY n LOOP
    v_from := CASE r.src WHEN 'giro' THEN v_giro WHEN 'p1' THEN v_p1 ELSE v_p2 END;
    v_to   := CASE r.dst WHEN 'giro' THEN v_giro WHEN 'p1' THEN v_p1 ELSE v_p2 END;
    v_s1 := pg_temp.share(v_goal, v_p1); v_s2 := pg_temp.share(v_goal, v_p2); v_sg := pg_temp.share(v_goal, v_giro);
    SELECT current_amount INTO v_c0 FROM finance.savings_goal_progress WHERE id = v_goal;
    v_bg := finance.fn_get_balance(v_giro); v_b1 := coalesce(finance.fn_get_balance(v_p1), 0); v_b2 := coalesce(finance.fn_get_balance(v_p2), 0);

    v_res := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id',v_goal,'direction',r.dir,
      'amount',r.amt,'from_account_id',v_from,'to_account_id',v_to));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL G Schritt %: %', r.n, v_res; END IF;

    SELECT current_amount INTO v_c FROM finance.savings_goal_progress WHERE id = v_goal;
    IF v_c - v_c0 <> (CASE r.dir WHEN 'deposit' THEN r.amt WHEN 'withdrawal' THEN -r.amt ELSE 0 END) THEN
      RAISE EXCEPTION 'FAIL G1 Schritt % %: % -> % bei %', r.n, r.dir, v_c0, v_c, r.amt; END IF;
    IF (v_res->>'current_amount')::numeric IS DISTINCT FROM v_c THEN RAISE EXCEPTION 'FAIL G3 Schritt %: % / %', r.n, v_res->>'current_amount', v_c; END IF;
    d1 := CASE WHEN v_to = v_p1 AND r.dir IN ('deposit', 'relocate') THEN r.amt WHEN v_from = v_p1 AND r.dir <> 'deposit' THEN -r.amt ELSE 0 END;
    d2 := CASE WHEN v_to = v_p2 AND r.dir IN ('deposit', 'relocate') THEN r.amt WHEN v_from = v_p2 AND r.dir <> 'deposit' THEN -r.amt ELSE 0 END;
    IF pg_temp.share(v_goal, v_p1) - v_s1 <> d1 OR pg_temp.share(v_goal, v_p2) - v_s2 <> d2 OR pg_temp.share(v_goal, v_giro) <> v_sg THEN
      RAISE EXCEPTION 'FAIL G2 Schritt %: p1 % (soll %), p2 % (soll %), giro %', r.n, pg_temp.share(v_goal, v_p1) - v_s1, d1,
        pg_temp.share(v_goal, v_p2) - v_s2, d2, pg_temp.share(v_goal, v_giro); END IF;
    IF finance.fn_get_balance(v_giro) - v_bg <> (CASE WHEN v_to = v_giro THEN r.amt WHEN v_from = v_giro THEN -r.amt ELSE 0 END)
       OR coalesce(finance.fn_get_balance(v_p1), 0) - v_b1 <> (CASE WHEN v_to = v_p1 THEN r.amt WHEN v_from = v_p1 THEN -r.amt ELSE 0 END)
       OR coalesce(finance.fn_get_balance(v_p2), 0) - v_b2 <> (CASE WHEN v_to = v_p2 THEN r.amt WHEN v_from = v_p2 THEN -r.amt ELSE 0 END) THEN
      RAISE EXCEPTION 'FAIL G3 Salden Schritt %', r.n; END IF;
    FOREACH a IN ARRAY ARRAY[v_p1, v_p2] LOOP
      IF pg_temp.share(v_goal, a) > coalesce(finance.fn_get_balance(a), 0)
         OR finance.fn_account_free_balance(a) <> coalesce(finance.fn_get_balance(a), 0) - pg_temp.share(v_goal, a) THEN
        RAISE EXCEPTION 'FAIL G4 Schritt % Konto %: Anteil %, Saldo %, frei %', r.n, a, pg_temp.share(v_goal, a),
          finance.fn_get_balance(a), finance.fn_account_free_balance(a); END IF;
    END LOOP;
  END LOOP;

  RAISE NOTICE 'PASS prop booking goal vs share [8 Bewegungen]';
END $$;

ROLLBACK;
