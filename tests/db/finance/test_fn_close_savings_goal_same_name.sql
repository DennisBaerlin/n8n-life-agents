-- tests/db/finance/test_fn_close_savings_goal_same_name.sql
-- fn_close_savings_goal: Heisst ein altes, abgeschlossenes Ziel gleich, ist das laufende gemeint; das alte bleibt unveraendert.
BEGIN;

DO $$
DECLARE v_acc int; v_giro int; v_old int; v_new int; r jsonb;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__csn_giro__","account_type":"cash","opening_balance":5000}')->>'account_id')::int;
  v_acc := (finance.fn_create_account('{"name":"__csn_konto__","account_type":"cash","opening_balance":5000}')->>'account_id')::int;
  v_old := (finance.fn_create_savings_goal(jsonb_build_object('name', '__csn Urlaub__', 'target_amount', 1000, 'target_date', core.fn_today() + 300, 'monthly_savings_rate', 50, 'account_id', v_giro, 'reserve_account_id', v_acc, 'first_payment_date', core.fn_today() + 30))->>'goal_id')::int;
  UPDATE finance.savings_goals SET status = 'completed' WHERE id = v_old;
  v_new := (finance.fn_create_savings_goal(jsonb_build_object('name', '__csn Urlaub__', 'target_amount', 2000, 'target_date', core.fn_today() + 600, 'monthly_savings_rate', 50, 'account_id', v_giro, 'reserve_account_id', v_acc, 'first_payment_date', core.fn_today() + 30))->>'goal_id')::int;
  IF v_new IS NULL OR v_new = v_old THEN RAISE EXCEPTION 'SETUP FAIL [zweites Ziel]: % %', v_old, v_new; END IF;
  r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_new, 'account_id', v_acc, 'amount', 100));

  r := finance.fn_close_savings_goal('{"savings_goal_name":"__csn Urlaub__","outcome":"completed","force":"true"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT status::text FROM finance.savings_goals WHERE id = v_new) IS DISTINCT FROM 'completed'
     OR (SELECT target_amount FROM finance.savings_goals WHERE id = v_old AND status = 'completed') IS DISTINCT FROM 1000 THEN RAISE EXCEPTION 'FAIL close goal [laufendes gemeint]: %', r; END IF;

  -- beide abgeschlossen oder beide laufend: nicht eindeutig, nichts geaendert
  r := finance.fn_close_savings_goal('{"savings_goal_name":"__csn Urlaub__"}');
  IF r->>'code' IS DISTINCT FROM 'ambiguous' OR jsonb_array_length(r->'candidates') <> 2 THEN RAISE EXCEPTION 'FAIL close goal [beide alt]: %', r; END IF;
  UPDATE finance.savings_goals SET status = 'active' WHERE id IN (v_old, v_new);
  r := finance.fn_close_savings_goal('{"savings_goal_name":"__csn Urlaub__"}');
  IF r->>'code' IS DISTINCT FROM 'ambiguous' OR (SELECT count(*) FROM finance.savings_goals WHERE id IN (v_old, v_new) AND status = 'active') <> 2 THEN RAISE EXCEPTION 'FAIL close goal [beide laufend]: %', r; END IF;
  RAISE NOTICE 'PASS close goal [gleicher Name: laufendes zuerst, sonst Rueckfrage]';
END $$;

ROLLBACK;
