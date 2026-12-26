-- tests/db/finance/test_fn_get_account_close_blockers.sql
-- Testet fn_get_account_close_blockers: was das Schliessen eines Kontos verhindert (Guthaben, laufende Dauerauftraege,
--   Depot-Bestand, Kredit-Belastungskonto, offene Raten). Sonst verschwaende Geld aus dem Vermoegen bzw. ein
--   Dauerauftrag feuerte taeglich einen Closed-Konto-Alarm.
BEGIN;

DO $$
DECLARE
  v_res    JSONB;
  v_b      JSONB;
  v_clean  INT;
  v_money  INT;
  v_rp_acc INT;
  v_settle INT;
  v_depot  INT;
  v_giro   INT;
  v_cnt0   INT;
  v_cnt1   INT;
  v_rp     INT;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__test_cb_clean__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_clean;
  SELECT (finance.fn_create_account('{"name":"__test_cb_money__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_money;
  SELECT (finance.fn_create_account('{"name":"__test_cb_rp__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_rp_acc;
  SELECT (finance.fn_create_account('{"name":"__test_cb_settle__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_settle;
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_cb_depot__','account_type','stocks_depot',
    'currency','EUR','settlement_id',v_settle))->>'account_id')::int INTO v_depot;
  SELECT (finance.fn_create_account('{"name":"__test_cb_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_giro;

  -- TEST 1: leeres Konto ohne Bezuege -> nicht blockiert, read-only
  SELECT count(*) INTO v_cnt0 FROM finance.transactions;
  v_b := finance.fn_get_account_close_blockers(v_clean);
  SELECT count(*) INTO v_cnt1 FROM finance.transactions;
  IF (v_b->>'blocked')::boolean IS DISTINCT FROM false OR jsonb_array_length(v_b->'blockers') <> 0 OR v_cnt1 <> v_cnt0 THEN
    RAISE EXCEPTION 'FAIL blockers [sauber]: erwartet blocked=false, [] und kein Write, got %', v_b; END IF;
  RAISE NOTICE 'PASS blockers [leeres Konto -> nicht blockiert]';

  -- TEST 2: Saldo 3000 -> blockiert mit balance 3000
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_money, 3000, CURRENT_DATE, 'other');
  v_b := finance.fn_get_account_close_blockers(v_money);
  IF (v_b->>'blocked')::boolean IS DISTINCT FROM true
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_b->'blockers') e WHERE e->>'kind' = 'balance' AND (e->>'balance')::numeric = 3000) THEN
    RAISE EXCEPTION 'FAIL blockers [Saldo]: erwartet balance-Blocker 3000, got %', v_b; END IF;
  RAISE NOTICE 'PASS blockers [Saldo 3000 -> blockiert]';

  -- TEST 3: laufender (auch pausierter) Dauerauftrag als Quelle -> blockiert mit Namen
  SELECT (finance.fn_create_recurring_payment(jsonb_build_object('name','__test_cb_abo__','account_id',v_rp_acc,
    'direction','expense','amount',10,'schedule_unit','month','first_payment_date',(CURRENT_DATE + 3)::text))->>'recurring_payment_id')::int INTO v_rp;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_rp;
  v_b := finance.fn_get_account_close_blockers(v_rp_acc);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_b->'blockers') e
                 WHERE e->>'kind' = 'recurring_payments' AND e->'names' ? '__test_cb_abo__') THEN
    RAISE EXCEPTION 'FAIL blockers [Dauerauftrag]: erwartet recurring_payments mit __test_cb_abo__, got %', v_b; END IF;
  RAISE NOTICE 'PASS blockers [pausierter/kuenftiger Dauerauftrag -> blockiert]';

  -- TEST 4: Depot mit Bestand -> blockiert (Depot-Saldo ist immer 0, der Bestand zaehlt)
  PERFORM finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed',true,'depot_id',v_depot,'settlement_id',v_settle,'isin','IE00B4L5Y983',
    'symbol','IUSQ','name','W','shares',2,'price_per_share',100,'order_fee',0,'transaction_date',CURRENT_DATE::text));
  v_b := finance.fn_get_account_close_blockers(v_depot);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_b->'blockers') e WHERE e->>'kind' = 'depot_holdings') THEN
    RAISE EXCEPTION 'FAIL blockers [Depotbestand]: erwartet depot_holdings, got %', v_b; END IF;
  -- Verrechnungskonto eines aktiven Depots (bestehender Grund) bleibt erhalten
  v_b := finance.fn_get_account_close_blockers(v_settle);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_b->'blockers') e WHERE e->>'kind' = 'settlement_for_depot') THEN
    RAISE EXCEPTION 'FAIL blockers [Verrechnungskonto]: erwartet settlement_for_depot, got %', v_b; END IF;
  RAISE NOTICE 'PASS blockers [Depotbestand + Verrechnungskonto -> blockiert]';

  -- TEST 5: Belastungskonto eines aktiven Kredits -> blockiert
  PERFORM finance.fn_create_loan(jsonb_build_object('name','__test_cb_kredit__','lender','B','original_amount',1000,'current_balance',1000,'disbursement_date',CURRENT_DATE::text,'interest_rate',1,
    'monthly_annuity',100,'first_payment_date',(CURRENT_DATE + 10)::text,'debit_account_id',v_giro));
  v_b := finance.fn_get_account_close_blockers(v_giro);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_b->'blockers') e
                 WHERE e->>'kind' = 'loans' AND e->'names' ? '__test_cb_kredit__') THEN
    RAISE EXCEPTION 'FAIL blockers [Kredit]: erwartet loans mit __test_cb_kredit__, got %', v_b; END IF;
  RAISE NOTICE 'PASS blockers [Belastungskonto eines aktiven Kredits -> blockiert]';

  -- TEST 6: beendeter Dauerauftrag mit noch offener (ungebuchter) Rate im Erinnerungsfenster -> blockiert
  --   (sonst bietet die Erinnerung die Rate nach dem Schliessen an -> Closed-Konto-Trigger + Owner-Alarm)
  DECLARE v_end_acc INT; BEGIN
    SELECT (finance.fn_create_account('{"name":"__test_cb_ended__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_end_acc;
    PERFORM finance.fn_add_recurring_payment(v_end_acc, -20, '__test_cb_ended_rp__', 1::smallint, 'month'::finance.schedule_unit,
      NULL, CURRENT_DATE - 20, CURRENT_DATE - 20, CURRENT_DATE - 2, NULL, NULL);
    v_b := finance.fn_get_account_close_blockers(v_end_acc);
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_b->'blockers') e
                   WHERE e->>'kind' = 'recurring_payments' AND e->'names' ? '__test_cb_ended_rp__') THEN
      RAISE EXCEPTION 'FAIL blockers [beendet, Rate offen]: erwartet recurring_payments, got %', v_b; END IF;
    RAISE NOTICE 'PASS blockers [beendeter Dauerauftrag mit offener Rate -> blockiert]';
  END;
END $$;

-- TEST 7: fuer ein Ziel vorgemerktes Geld -> blockiert mit Namen, auch bei Saldo 0; nach Umzug oder Ende frei; Depot in EUR
DO $$
DECLARE v_a INT; v_b INT; v_g INT; v_g2 INT; v_dep INT; v_x JSONB;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_cb_topf__","account_type":"cash","opening_balance":800}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__test_cb_topf2__","account_type":"cash","opening_balance":900}'::jsonb)->>'account_id')::int;
  v_g := (finance.fn_create_savings_goal(jsonb_build_object('name','__test_cb_auto__','target_amount',800,'already_saved',800,'target_date',CURRENT_DATE + 300,'reserve_account_id',v_a))->>'goal_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, -800, CURRENT_DATE, 'other');
  v_x := finance.fn_get_account_close_blockers(v_a);
  IF (v_x->>'blocked')::boolean IS DISTINCT FROM true OR v_x->'blockers' IS DISTINCT FROM '[{"kind":"savings_goals","names":["__test_cb_auto__"]}]'::jsonb
     OR v_x->>'reason' NOT LIKE '%\_\_test\_cb\_auto\_\_%' OR v_x->>'reason' NOT LIKE '%reassign%' THEN RAISE EXCEPTION 'FAIL blockers [Sparziel]: %', v_x; END IF;
  IF (finance.fn_close_account(jsonb_build_object('account_id', v_a))->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL blockers [Sparziel, Schliessen]'; END IF;
  -- der genannte Weg geht: Zuordnung umziehen, danach frei
  v_x := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id',v_g,'direction','reassign','from_account_id',v_a,'to_account_id',v_b));
  IF (v_x->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [reassign]: %', v_x; END IF;
  IF (finance.fn_get_account_close_blockers(v_a)->>'blocked')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL blockers [nach dem Umzug]: %', finance.fn_get_account_close_blockers(v_a); END IF;
  -- ein beendetes Ziel haelt nichts mehr
  IF NOT finance.fn_get_account_close_blockers(v_b)->'blockers' @> '[{"kind":"savings_goals"}]' THEN RAISE EXCEPTION 'FAIL blockers [neuer Topf]'; END IF;
  UPDATE finance.savings_goals SET status = 'cancelled' WHERE id = v_g;
  IF finance.fn_get_account_close_blockers(v_b)->'blockers' @> '[{"kind":"savings_goals"}]' THEN RAISE EXCEPTION 'FAIL blockers [Ziel beendet]'; END IF;
  -- Depot: Anteil nur in EUR gefuehrt
  v_dep := (finance.fn_create_account(jsonb_build_object('name','__test_cb_zieldepot__','account_type','stocks_depot','settlement_id',v_b))->>'account_id')::int;
  INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('__test_cb_haus__', 9000, CURRENT_DATE + 900) RETURNING id INTO v_g2;
  INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_g2, v_dep, 400, 'manual');
  v_x := finance.fn_get_account_close_blockers(v_dep);
  IF NOT v_x->'blockers' @> '[{"kind":"savings_goals","names":["__test_cb_haus__"]}]' THEN RAISE EXCEPTION 'FAIL blockers [Depot-Anteil]: %', v_x; END IF;
  RAISE NOTICE 'PASS blockers [vorgemerktes Geld eines Sparziels]';
END $$;

ROLLBACK;
