-- tests/db/finance/test_fn_book_savings_goal_transfer_free.sql
-- fn_book_savings_goal_transfer deposit: Geld, das dem Ziel schon gehoert, zaehlt nicht ein zweites Mal, auch wenn das Konto abgeleitet ist.
--   Von Hand: Girokonto 1200, davon 1000 dem Ziel zugeordnet -> 200 frei.
BEGIN;

DO $$
DECLARE v_giro int; v_pot int; v_goal int; r jsonb; v_from jsonb; v_n int;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__dfr_giro__","account_type":"cash","opening_balance":1200}')->>'account_id')::int;
  v_pot  := (finance.fn_create_account('{"name":"__dfr_topf__","account_type":"cash"}')->>'account_id')::int;
  v_goal := (finance.fn_create_savings_goal(jsonb_build_object('name', '__dfr Reise__', 'target_amount', 5000, 'target_date', core.fn_today() + 900, 'monthly_savings_rate', 50,
              'account_id', v_giro, 'reserve_account_id', v_pot, 'first_payment_date', core.fn_today() + 30))->>'goal_id')::int;
  r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_giro, 'amount', 1000));
  IF (SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_goal) IS DISTINCT FROM 1000 OR finance.fn_account_free_balance(v_giro) IS DISTINCT FROM 200 THEN
    RAISE EXCEPTION 'SETUP FAIL [frei 200]: % | %', r, finance.fn_account_free_balance(v_giro); END IF;
  SELECT count(*) INTO v_n FROM finance.transactions;

  -- 1000 und 200,01 sind zu viel, mit und ohne genanntes Konto: nichts gebucht, der freie Betrag steht dabei
  FOREACH v_from IN ARRAY ARRAY['{}'::jsonb, jsonb_build_object('from_account_id', v_giro)] LOOP
    FOREACH r IN ARRAY ARRAY['1000'::jsonb, '200.01'::jsonb] LOOP
      r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal, 'direction', 'deposit', 'amount', r) || v_from);
      IF r->>'code' IS DISTINCT FROM 'use_relocate' OR (r->>'available')::numeric IS DISTINCT FROM 200 OR position('200' IN r->>'reason') = 0
         OR (SELECT count(*) FROM finance.transactions) <> v_n THEN RAISE EXCEPTION 'FAIL deposit free [zu viel, %]: %', v_from, r; END IF;
    END LOOP;
  END LOOP;

  -- 150 ohne, dann genau die restlichen 50 mit genanntem Konto; danach ist nichts mehr frei
  r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal, 'direction', 'deposit', 'amount', 150));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'current_amount')::numeric IS DISTINCT FROM 1150 THEN RAISE EXCEPTION 'FAIL deposit free [150]: %', r; END IF;
  r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal, 'direction', 'deposit', 'amount', 50, 'from_account_id', v_giro));
  IF (r->>'current_amount')::numeric IS DISTINCT FROM 1200 OR (r->>'from_balance')::numeric IS DISTINCT FROM 1000 OR finance.fn_account_free_balance(v_giro) IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL deposit free [genau der Rest]: %', r; END IF;
  r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal, 'direction', 'deposit', 'amount', 1));
  IF (r->>'available')::numeric IS DISTINCT FROM 0 OR r->>'reason' ILIKE '%at most%' THEN RAISE EXCEPTION 'FAIL deposit free [nichts frei]: %', r; END IF;
  -- der genannte Ausweg geht: umschichten laesst den Zielstand gleich
  r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal, 'direction', 'relocate', 'amount', 300, 'from_account_id', v_giro, 'to_account_id', v_pot));
  IF (r->>'current_amount')::numeric IS DISTINCT FROM 1200 THEN RAISE EXCEPTION 'FAIL deposit free [umschichten]: %', r; END IF;
  RAISE NOTICE 'PASS deposit free [nur freies Geld, abgeleitet und genannt, Grenze, umschichten]';
END $$;

ROLLBACK;
