-- tests/db/finance/test_fn_close_account.sql
-- Testet fn_close_account: Status-Wechsel, Trigger blockiert neue TX, Guards
BEGIN;

DO $$
DECLARE
  v_result      JSONB;
  v_acct_id     INT;
  v_status      TEXT;
  v_settle_id2  INT;
  v_depot_id2   INT;
BEGIN

  -- Setup: Konto anlegen
  SELECT finance.fn_create_account(
    '{"name":"__test_close_acct__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_acct_id := (v_result->>'account_id')::int;

  -- TEST 1: Konto schliessen
  SELECT finance.fn_close_account(jsonb_build_object(
    'account_id',   v_acct_id,
    'closure_date', CURRENT_DATE::text,
    'notes',        'Test-Schliessung'
  )) INTO v_result;

  IF (v_result->>'account_id')::int IS DISTINCT FROM v_acct_id THEN
    RAISE EXCEPTION 'FAIL fn_close_account: falsches account_id im Result, got %', v_result;
  END IF;
  IF v_result->>'status' IS DISTINCT FROM 'closed' THEN
    RAISE EXCEPTION 'FAIL fn_close_account: status != closed, got %', v_result->>'status';
  END IF;
  RAISE NOTICE 'PASS fn_close_account [status=closed im Result]';

  -- Assert: DB-Status wirklich 'closed'
  SELECT status::text INTO v_status FROM finance.accounts WHERE id = v_acct_id;
  IF v_status IS DISTINCT FROM 'closed' THEN
    RAISE EXCEPTION 'FAIL fn_close_account [DB-Status]: erwartet closed, got %', v_status;
  END IF;
  RAISE NOTICE 'PASS fn_close_account [DB status=closed]';

  -- TEST 2: Trigger blockiert INSERT auf geschlossenem Konto
  BEGIN
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
    VALUES (v_acct_id, 100, CURRENT_DATE, 'other', 'Post-Close-TX');
    RAISE EXCEPTION 'FAIL fn_close_account [insert_guard]: INSERT auf closed-Konto haette fehlschlagen muessen';
  EXCEPTION
    WHEN others THEN
      IF SQLERRM LIKE '%closed%' THEN
        RAISE NOTICE 'PASS fn_close_account [insert_guard]: Trigger blockiert (%).', SQLERRM;
      ELSE
        RAISE EXCEPTION 'FAIL fn_close_account [insert_guard]: falscher Fehler: %', SQLERRM;
      END IF;
  END;

  -- TEST 3: Guard - bereits geschlossenes Konto erneut schliessen
  BEGIN
    SELECT finance.fn_close_account(jsonb_build_object(
      'account_id',   v_acct_id,
      'closure_date', CURRENT_DATE::text,
      'notes',        ''
    )) INTO v_result;
    RAISE EXCEPTION 'FAIL fn_close_account [double_close_guard]: Guard haette ablehnen muessen';
  EXCEPTION
    WHEN others THEN
      IF SQLERRM LIKE '%already closed%' THEN
        RAISE NOTICE 'PASS fn_close_account [double_close_guard]: %.', SQLERRM;
      ELSE
        RAISE EXCEPTION 'FAIL fn_close_account [double_close_guard]: falscher Fehler: %', SQLERRM;
      END IF;
  END;

  -- TEST 4: Guard - nicht existierendes Konto
  BEGIN
    SELECT finance.fn_close_account(jsonb_build_object(
      'account_id',   99999999,
      'closure_date', CURRENT_DATE::text,
      'notes',        ''
    )) INTO v_result;
    RAISE EXCEPTION 'FAIL fn_close_account [not_found_guard]: Guard haette ablehnen muessen';
  EXCEPTION
    WHEN others THEN
      IF SQLERRM LIKE '%not found%' THEN
        RAISE NOTICE 'PASS fn_close_account [not_found_guard]: %.', SQLERRM;
      ELSE
        RAISE EXCEPTION 'FAIL fn_close_account [not_found_guard]: falscher Fehler: %', SQLERRM;
      END IF;
  END;

  -- TEST 5: Verrechnungskonto eines aktiven Depots -> {ok:false} (korrigierbar, kein RAISE)
  SELECT finance.fn_create_account(
    '{"name":"__test_close_settle__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_settle_id2 := (v_result->>'account_id')::int;
  SELECT finance.fn_create_account(jsonb_build_object(
    'name', '__test_close_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_settle_id2
  )) INTO v_result;
  v_depot_id2 := (v_result->>'account_id')::int;

  SELECT finance.fn_close_account(jsonb_build_object(
    'account_id', v_settle_id2, 'closure_date', CURRENT_DATE::text, 'notes', ''
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_close_account [settlement_dep]: erwartet ok=false, got %', v_result;
  END IF;
  IF (v_result->>'depot_count')::int IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL fn_close_account [settlement_dep]: depot_count erwartet 1, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_close_account [settlement_dep -> ok:false, depot_count=%]', v_result->>'depot_count';

  -- TEST 6: Konto mit Guthaben -> {ok:false} + blockers, Konto bleibt aktiv (sonst verschwaenden 3.000 EUR
  --   still aus dem Vermoegen). Details der Blocker-Arten -> test_fn_get_account_close_blockers.sql.
  DECLARE v_money INT; BEGIN
    SELECT (finance.fn_create_account('{"name":"__test_close_money__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_money;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_money, 3000, CURRENT_DATE, 'other');
    SELECT finance.fn_close_account(jsonb_build_object('account_id', v_money, 'closure_date', CURRENT_DATE::text, 'notes', '')) INTO v_result;
    SELECT status::text INTO v_status FROM finance.accounts WHERE id = v_money;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR v_status IS DISTINCT FROM 'active'
       OR (v_result->'blockers'->0->>'balance')::numeric IS DISTINCT FROM 3000 THEN
      RAISE EXCEPTION 'FAIL fn_close_account [Guthaben]: erwartet ok=false, active, balance-Blocker 3000, got % / %', v_result, v_status; END IF;
    RAISE NOTICE 'PASS fn_close_account [Guthaben 3000 -> ok:false, Konto bleibt aktiv]';
  END;

END $$;

-- Gebuehr des Kontos (fee_recurring_payment_id) sperrt das Schliessen nicht: sie endet mit dem Schliess-Tag
-- (valid_to = Schliess-Tag, halboffen), auch die eines Depots auf dem Verrechnungskonto. Erste Rate fest ab morgen:
-- eine heute faellige Rate ist offen und sperrt (eigener Fall unten), sonst haengt der Test am Tag (db_test -Date mid/first).
DO $$
DECLARE v_r JSONB; v_a INT; v_s INT; v_d INT; v_fee INT; v_blk JSONB;
BEGIN
  v_r := finance.fn_create_account(jsonb_build_object('name', '__test_close_fee__', 'account_type', 'cash',
      'fee_amount', 3, 'fee_unit', 'month', 'fee_day_of_month', 15, 'fee_first_date', (core.fn_today() + 1)::text));
  v_a := (v_r->>'account_id')::int; v_fee := (v_r->>'fee_recurring_payment_id')::int;
  v_blk := finance.fn_get_account_close_blockers(v_a);
  IF (v_blk->>'blocked')::boolean OR (v_blk->'fee_ends'->>'recurring_payment_id')::int IS DISTINCT FROM v_fee
     OR v_blk->'fee_ends'->'name' IS DISTINCT FROM core.fn_ui_tpl('finance.recurring_name.account_fee', jsonb_build_object('name',
          (SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) FROM finance.accounts a WHERE a.name = '__test_close_fee__'))) THEN
    RAISE EXCEPTION 'FAIL fn_close_account [Gebuehr: kein Blocker, fee_ends]: %', v_blk; END IF;
  v_r := finance.fn_close_account(jsonb_build_object('account_id', v_a, 'closure_date', (core.fn_today() + 40)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT valid_to FROM finance.recurring_payments WHERE id = v_fee) IS DISTINCT FROM core.fn_today() + 40 OR (SELECT status FROM finance.recurring_payments WHERE id = v_fee)::text IS DISTINCT FROM 'paused'
     OR (v_r->'fee_ended'->>'recurring_payment_id')::int IS DISTINCT FROM v_fee
     OR (v_r->'fee_ended'->>'valid_to')::date IS DISTINCT FROM core.fn_today() + 40 THEN
    RAISE EXCEPTION 'FAIL fn_close_account [Gebuehr endet mit dem Konto]: %', v_r; END IF;

  -- Depot-Gebuehr auf dem Verrechnungskonto: endet beim Schliessen des Depots, das Verrechnungskonto bleibt
  v_s := (finance.fn_create_account('{"name":"__test_close_fee_verr__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_r := finance.fn_create_account(jsonb_build_object('name', '__test_close_fee_depot__', 'account_type', 'stocks_depot', 'settlement_id', v_s,
      'fee_amount', 20, 'fee_unit', 'year', 'fee_day_of_month', 1, 'fee_first_date', (core.fn_today() + 1)::text));
  v_d := (v_r->>'account_id')::int; v_fee := (v_r->>'fee_recurring_payment_id')::int;
  v_r := finance.fn_close_account(jsonb_build_object('account_id', v_d));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT valid_to FROM finance.recurring_payments WHERE id = v_fee) IS DISTINCT FROM (SELECT GREATEST(valid_from, core.fn_today()) FROM finance.recurring_payments WHERE id = v_fee) THEN   -- startet erst spaeter -> leeres Glied
    RAISE EXCEPTION 'FAIL fn_close_account [Depot-Gebuehr endet]: %', v_r; END IF;
  -- Die beendete Depot-Gebuehr sperrt das Verrechnungskonto nicht mehr (laeuft nicht mehr)
  IF (finance.fn_get_account_close_blockers(v_s)->>'blocked')::boolean THEN
    RAISE EXCEPTION 'FAIL fn_close_account [Verrechnungskonto nach Depot-Schliessung frei]: %', finance.fn_get_account_close_blockers(v_s); END IF;

  -- Eine fremde laufende Zahlung vom Konto sperrt weiter (nur die eigene Gebuehr ist ausgenommen)
  v_r := finance.fn_create_account(jsonb_build_object('name', '__test_close_fee2__', 'account_type', 'cash',
      'fee_amount', 3, 'fee_unit', 'month', 'fee_day_of_month', 15, 'fee_first_date', (core.fn_today() + 1)::text));
  v_a := (v_r->>'account_id')::int;
  PERFORM finance.fn_add_recurring_payment(v_a, -9.99, '__test_abo__', 1::smallint, 'month', 3::smallint, core.fn_today(), core.fn_today(), NULL, NULL, NULL);
  v_blk := finance.fn_get_account_close_blockers(v_a);
  IF NOT (v_blk->>'blocked')::boolean OR v_blk->'blockers'->0->'names' IS DISTINCT FROM '["__test_abo__"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL fn_close_account [fremde Zahlung sperrt weiter, Gebuehr nicht in names]: %', v_blk; END IF;

  -- Heute faellige Gebuehren-Rate ist offen: sperrt wie jede Zahlung, kein fee_ends
  v_r := finance.fn_create_account(jsonb_build_object('name', '__test_close_fee3__', 'account_type', 'cash',
      'fee_amount', 1, 'fee_unit', 'day', 'fee_first_date', core.fn_today()::text));
  v_a := (v_r->>'account_id')::int; v_fee := (v_r->>'fee_recurring_payment_id')::int;
  v_blk := finance.fn_get_account_close_blockers(v_a);
  IF NOT (v_blk->>'blocked')::boolean OR v_blk ? 'fee_ends'
     OR v_blk->'blockers'->0->'names' IS DISTINCT FROM jsonb_build_array((SELECT finance.fn_account_label(a.emoji, a.account_type, a.name)
                                                           FROM finance.accounts a WHERE a.id = v_a) || ' (account fee)') THEN
    RAISE EXCEPTION 'FAIL fn_close_account [offene Gebuehren-Rate sperrt]: %', v_blk; END IF;
  RAISE NOTICE 'PASS fn_close_account [Gebuehr endet mit dem Konto]';
END $$;

ROLLBACK;
