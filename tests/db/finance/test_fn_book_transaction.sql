-- tests/db/finance/test_fn_book_transaction.sql
-- Testet fn_book_transaction: Einzel-Txn gegen externe Gegenseite (inflow + outflow)
BEGIN;

DO $$
DECLARE
  v_result  JSONB;
  v_acct_id INT;
  v_tx_id   INT;
  v_balance NUMERIC;
  v_rb_acct INT;
  v_rb_goal INT;
BEGIN

  -- Voraussetzung: ein Cash-Konto
  SELECT finance.fn_create_account(
    '{"name":"__test_btx_acct__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_acct_id := (v_result->>'account_id')::int;

  -- TEST 1: inflow 1000 EUR (z.B. Gehalt)
  SELECT finance.fn_book_transaction(
    jsonb_build_object(
      'account_id',       v_acct_id,
      'amount',           '1000',
      'direction',        'inflow',
      'category',         'other',
      'description',      'Testgehalt',
      'transaction_date', CURRENT_DATE::text
    )
  ) INTO v_result;

  IF NOT (v_result ? 'tx_id') THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [1]: kein tx_id, got %', v_result;
  END IF;
  IF (v_result->>'amount')::numeric IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [1]: amount sollte 1000, got %', v_result->>'amount';
  END IF;

  SELECT finance.fn_get_balance(v_acct_id) INTO v_balance;
  IF v_balance IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [1]: Balance nach inflow sollte 1000, got %', v_balance;
  END IF;
  IF (v_result->>'account_balance')::numeric IS DISTINCT FROM v_balance THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [1 return account_balance]: erwartet %, got %', v_balance, v_result->>'account_balance';
  END IF;

  RAISE NOTICE 'PASS fn_book_transaction [1 inflow]: balance=%', v_balance;

  -- TEST 2: outflow 350 EUR (z.B. Miete)
  SELECT finance.fn_book_transaction(
    jsonb_build_object(
      'account_id',       v_acct_id,
      'amount',           '350',
      'direction',        'outflow',
      'description',      'Testmiete',
      'transaction_date', CURRENT_DATE::text
    )
  ) INTO v_result;

  IF (v_result->>'amount')::numeric IS DISTINCT FROM -350 THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [2]: amount sollte -350, got %', v_result->>'amount';
  END IF;

  SELECT finance.fn_get_balance(v_acct_id) INTO v_balance;
  IF v_balance IS DISTINCT FROM 650 THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [2]: Balance nach outflow sollte 650, got %', v_balance;
  END IF;
  IF (v_result->>'account_balance')::numeric IS DISTINCT FROM v_balance THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [2 return account_balance]: erwartet %, got %', v_balance, v_result->>'account_balance';
  END IF;

  RAISE NOTICE 'PASS fn_book_transaction [2 outflow]: balance=%', v_balance;

  -- TEST 3: category=fee (muss outflow sein, wird vom fn geprüft)
  SELECT finance.fn_book_transaction(
    jsonb_build_object(
      'account_id',       v_acct_id,
      'amount',           '10',
      'direction',        'outflow',
      'category',         'fee',
      'description',      'Kontogebuehr',
      'transaction_date', CURRENT_DATE::text
    )
  ) INTO v_result;

  IF NOT EXISTS (
    SELECT 1 FROM finance.transactions
    WHERE id = (v_result->>'tx_id')::int AND category = 'fee' AND amount = -10
  ) THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [3]: fee-Txn nicht korrekt';
  END IF;

  RAISE NOTICE 'PASS fn_book_transaction [3 fee]: tx_id=%', v_result->>'tx_id';

  -- TEST 4: ungueltige direction -> {ok:false} (korrigierbar, kein RAISE)
  SELECT finance.fn_book_transaction(jsonb_build_object(
    'account_id', v_acct_id, 'amount', '50', 'direction', 'sideways',
    'transaction_date', CURRENT_DATE::text
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [bad direction]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_book_transaction [bad direction -> ok:false]';

  -- TEST 4b: direction fehlt -> {ok:false}, keine Buchung (NULL NOT IN griffe sonst nicht, das Vorzeichen fiele still auf Zufluss)
  SELECT finance.fn_book_transaction(jsonb_build_object(
    'account_id', v_acct_id, 'amount', '50', 'description', 'Ohne Richtung',
    'transaction_date', CURRENT_DATE::text
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false
     OR EXISTS (SELECT 1 FROM finance.transactions WHERE account_id = v_acct_id AND description = 'Ohne Richtung') THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [missing direction]: erwartet ok=false ohne Buchung, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_book_transaction [missing direction -> ok:false]';

  -- TEST 5: amount <= 0 -> {ok:false}
  SELECT finance.fn_book_transaction(jsonb_build_object(
    'account_id', v_acct_id, 'amount', '0', 'direction', 'inflow',
    'transaction_date', CURRENT_DATE::text
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [amount<=0]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_book_transaction [amount<=0 -> ok:false]';

  -- TEST 6: category=fee mit inflow -> {ok:false}
  SELECT finance.fn_book_transaction(jsonb_build_object(
    'account_id', v_acct_id, 'amount', '10', 'direction', 'inflow', 'category', 'fee',
    'transaction_date', CURRENT_DATE::text
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [fee inflow]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_book_transaction [fee inflow -> ok:false]';

  -- TEST 7 (Reserve-Waechter): un-getaggte Belastung drueckt Saldo unter die getaggte Reserve ->
  -- die fn faltet reserve_breach in {ok:true,...} (nur bei Outflow; Inflow nie).
  SELECT finance.fn_create_account('{"name":"__btx_rb__","account_type":"cash"}'::jsonb) INTO v_result;
  v_rb_acct := (v_result->>'account_id')::int;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('__btx_rb_goal__', 5000, current_date + 365, 'active') RETURNING id INTO v_rb_goal;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id, group_id)
    VALUES (v_rb_acct, 500, current_date - 10, 'transfer', v_rb_goal, gen_random_uuid());   -- Reserve-Zufluss (getaggt) -> Saldo 500, reserviert 500

  -- (a) Outflow 400 -> Saldo 100 < reserviert 500 -> reserve_breach gesetzt, shortfall 400.
  SELECT finance.fn_book_transaction(jsonb_build_object(
    'account_id', v_rb_acct, 'amount', '400', 'direction', 'outflow', 'transaction_date', CURRENT_DATE::text)) INTO v_result;
  IF NOT (v_result ? 'reserve_breach') OR (v_result->'reserve_breach'->>'shortfall')::numeric IS DISTINCT FROM 400 THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [reserve_breach]: erwartet reserve_breach mit shortfall 400, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_book_transaction [7a: Outflow unter Reserve -> reserve_breach shortfall 400]';

  -- (b) Inflow 50 -> kein reserve_breach (eine Gutschrift kann nie breachen; trotz Restunterdeckung kein „du hast eingegriffen").
  SELECT finance.fn_book_transaction(jsonb_build_object(
    'account_id', v_rb_acct, 'amount', '50', 'direction', 'inflow', 'transaction_date', CURRENT_DATE::text)) INTO v_result;
  IF v_result ? 'reserve_breach' THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [reserve_breach inflow]: eine Gutschrift darf kein reserve_breach falten, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_book_transaction [7b: Inflow faltet kein reserve_breach]';

  -- (c) Outflow auf einem Konto ohne Reserve -> kein reserve_breach.
  SELECT finance.fn_create_account('{"name":"__btx_norb__","account_type":"cash"}'::jsonb) INTO v_result;
  v_acct_id := (v_result->>'account_id')::int;
  SELECT finance.fn_book_transaction(jsonb_build_object(
    'account_id', v_acct_id, 'amount', '100', 'direction', 'outflow', 'transaction_date', CURRENT_DATE::text)) INTO v_result;
  IF v_result ? 'reserve_breach' THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [reserve_breach no-reserve]: ohne Reserve kein Breach, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_book_transaction [7c: Outflow ohne Reserve -> kein reserve_breach]';

  -- TEST 8: Betrag wird vor dem Buchen auf die Waehrungseinheit gerundet -> Rueckgabe =
  -- gespeicherter Wert (nicht 10.005 zurueck bei 10.01 gespeichert); 0.004 rundet auf 0 -> ok:false.
  SELECT finance.fn_book_transaction(jsonb_build_object(
    'account_id', v_acct_id, 'amount', 10.005, 'direction', 'outflow', 'transaction_date', CURRENT_DATE::text)) INTO v_result;
  IF (v_result->>'amount')::numeric IS DISTINCT FROM -10.01
     OR (SELECT amount FROM finance.transactions WHERE id = (v_result->>'tx_id')::int) IS DISTINCT FROM -10.01 THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [Rundung]: Rueckgabe/gespeichert erwartet -10.01, got %', v_result; END IF;
  SELECT finance.fn_book_transaction(jsonb_build_object(
    'account_id', v_acct_id, 'amount', '0.004', 'direction', 'outflow', 'transaction_date', CURRENT_DATE::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_book_transaction [0.004]: erwartet ok=false, got %', v_result; END IF;
  RAISE NOTICE 'PASS fn_book_transaction [8: 10.005 -> 10.01 in Rueckgabe und Speicher, 0.004 -> ok:false]';

  -- TEST 9: strukturelle Kategorien (Kauf/Verkauf/Kredit/Abgleich) und "transfer"
  -- (einbeinig) -> ok:false statt CHECK-RAISE + Owner-Alarm bzw. stiller Halb-Buchung.
  DECLARE v_cat TEXT; v_cnt0 INT; BEGIN
    SELECT count(*) INTO v_cnt0 FROM finance.transactions;
    FOREACH v_cat IN ARRAY ARRAY['buy','sell','dividend','principal','loan_payment','disbursement','settlement',
                                 'reconciliation','transfer'] LOOP
      SELECT finance.fn_book_transaction(jsonb_build_object('account_id', v_acct_id, 'amount', '20',
        'direction', 'inflow', 'category', v_cat, 'transaction_date', CURRENT_DATE::text)) INTO v_result;
      IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'FAIL fn_book_transaction [Kategorie %]: erwartet ok=false, got %', v_cat, v_result; END IF;
    END LOOP;
    IF (SELECT count(*) FROM finance.transactions) <> v_cnt0 THEN
      RAISE EXCEPTION 'FAIL fn_book_transaction [Kategorien]: trotz ok:false gebucht'; END IF;
    -- erlaubt bleiben other/fee/interest
    SELECT finance.fn_book_transaction(jsonb_build_object('account_id', v_acct_id, 'amount', '3',
      'direction', 'inflow', 'category', 'interest', 'transaction_date', CURRENT_DATE::text)) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'FAIL fn_book_transaction [interest erlaubt]: %', v_result; END IF;
  END;
  RAISE NOTICE 'PASS fn_book_transaction [9: strukturelle Kategorien + transfer -> ok:false, interest erlaubt]';

END $$;

-- Strafzins/Verwahrentgelt ist category='fee' -> interest + outflow ueber das Tool -> {ok:false}.
-- Die interne Zinskorrektur des Kontoauszug-Abgleichs (Flag interest_correction, nicht im Tool-Payload) bleibt erlaubt.
DO $$
DECLARE v_res JSONB; v_a INT;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__test_bt_negint__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_a;
  v_res := finance.fn_book_transaction(jsonb_build_object('account_id',v_a,'amount','4.20','direction','outflow','category','interest'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%fee%' THEN
    RAISE EXCEPTION 'FAIL book_transaction [interest+outflow]: erwartet ok=false mit Hinweis auf fee, got %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM finance.transactions WHERE account_id = v_a) THEN
    RAISE EXCEPTION 'FAIL book_transaction [interest+outflow]: trotzdem gebucht'; END IF;
  v_res := finance.fn_book_transaction(jsonb_build_object('account_id',v_a,'amount','4.20','direction','inflow','category','interest'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL book_transaction [interest+inflow]: erwartet ok=true, got %', v_res; END IF;
  v_res := finance.fn_book_transaction(jsonb_build_object('account_id',v_a,'amount','1.10','direction','outflow',
    'category','interest','interest_correction',true));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'amount')::numeric IS DISTINCT FROM -1.10 THEN
    RAISE EXCEPTION 'FAIL book_transaction [Zinskorrektur negativ]: erwartet ok=true -1.10, got %', v_res; END IF;
  RAISE NOTICE 'PASS book_transaction [interest+outflow -> ok:false (fee); inflow + interne Zinskorrektur ok]';
END $$;

-- Abgleich-Sperre: eine Handbuchung mit Datum bis zum letzten Abgleich zaehlte doppelt -> {ok:false, code:'reconciled'}.
DO $$
DECLARE
  T       DATE := core.fn_today();
  v_a     INT;
  v_free  INT;
  v_res   JSONB;
  v_case  JSONB;
  v_bal   NUMERIC;
  v_cnt   INT;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_bt_recon__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id', v_a, 'amount', '738.40', 'direction', 'inflow',
    'transaction_date', (T - 10)::text));
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 738.40,
    'reconciliation_date', (T - 3)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP reconcile: %', v_res; END IF;
  v_bal := finance.fn_get_balance(v_a);
  SELECT count(*) INTO v_cnt FROM finance.transactions WHERE account_id = v_a;

  FOR v_case IN SELECT e FROM jsonb_array_elements(jsonb_build_array(
      jsonb_build_object('amount', '23.15', 'direction', 'outflow', 'transaction_date', (T - 4)::text),
      jsonb_build_object('amount', '23.15', 'direction', 'outflow', 'transaction_date', (T - 3)::text),   -- Stichtag selbst
      jsonb_build_object('amount', '1.87', 'direction', 'inflow', 'category', 'interest', 'transaction_date', (T - 5)::text),
      jsonb_build_object('amount', '6.45', 'direction', 'outflow', 'category', 'fee', 'transaction_date', (T - 5)::text),
      jsonb_build_object('amount', '3.28', 'direction', 'outflow', 'category', 'interest', 'interest_correction', true,
                         'transaction_date', (T - 5)::text))) AS x(e) LOOP
    v_res := finance.fn_book_transaction(v_case || jsonb_build_object('account_id', v_a));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciled' THEN
      RAISE EXCEPTION 'FAIL book_transaction [abgeglichen %]: erwartet ok=false code=reconciled, got %', v_case, v_res; END IF;
    -- Probelauf vor der Karte lehnt identisch ab
    v_res := core.fn_dry_run('finance.fn_book_transaction(jsonb)'::regprocedure, v_case || jsonb_build_object('account_id', v_a));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciled' THEN
      RAISE EXCEPTION 'FAIL book_transaction [Probelauf %]: erwartet ok=false code=reconciled, got %', v_case, v_res; END IF;
  END LOOP;
  IF finance.fn_get_balance(v_a) <> v_bal OR (SELECT count(*) FROM finance.transactions WHERE account_id = v_a) <> v_cnt THEN
    RAISE EXCEPTION 'FAIL book_transaction [abgeglichen]: trotz ok:false gebucht'; END IF;

  v_res := finance.fn_book_transaction(jsonb_build_object('account_id', v_a, 'amount', '31.60', 'direction', 'outflow',
    'transaction_date', (T - 2)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'account_balance')::numeric IS DISTINCT FROM v_bal - 31.60 THEN
    RAISE EXCEPTION 'FAIL book_transaction [nach dem Abgleich]: %', v_res; END IF;

  -- Abgleich heute: eine Buchung ohne Datum (= heute) steckt schon im bestaetigten Stand
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', v_bal - 31.60,
    'reconciliation_date', T::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP reconcile heute: %', v_res; END IF;
  v_res := finance.fn_book_transaction(jsonb_build_object('account_id', v_a, 'amount', '17.90', 'direction', 'outflow'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciled' THEN
    RAISE EXCEPTION 'FAIL book_transaction [heute abgeglichen, ohne Datum]: %', v_res; END IF;

  -- nie abgeglichenes Konto ohne Startbetrag: Nachtragen bleibt frei
  v_free := (finance.fn_create_account('{"name":"__test_bt_unrec__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_res := finance.fn_book_transaction(jsonb_build_object('account_id', v_free, 'amount', '46.75', 'direction', 'outflow',
    'transaction_date', (T - 400)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL book_transaction [nie abgeglichen, altes Datum]: %', v_res; END IF;
  RAISE NOTICE 'PASS book_transaction [Abgleich-Sperre: bis Stichtag code=reconciled, danach frei]';
END $$;

-- Startbetrag: eine Handbuchung, die der beim Anlegen genannte Saldo schon enthaelt -> {ok:false, code:'before_opening'}.
DO $$
DECLARE
  T       DATE := core.fn_today();
  v_a     INT;
  v_new   INT;
  v_res   JSONB;
  v_d     DATE;
  v_cnt   INT;
BEGIN
  v_res := finance.fn_create_account(jsonb_build_object('name', '__test_bt_floor__', 'account_type', 'cash', 'currency', 'EUR',
    'opening_balance', 4000, 'opening_balance_date', (T - 20)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP account: %', v_res; END IF;
  v_a := (v_res->>'account_id')::int;
  SELECT count(*) INTO v_cnt FROM finance.transactions WHERE account_id = v_a;
  FOREACH v_d IN ARRAY ARRAY[T - 21, T - 20] LOOP
    v_res := finance.fn_book_transaction(jsonb_build_object('account_id', v_a, 'amount', '60', 'direction', 'outflow',
      'transaction_date', v_d::text));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'before_opening' THEN
      RAISE EXCEPTION 'FAIL book_transaction [Startbetrag %]: erwartet ok=false code=before_opening, got %', v_d, v_res; END IF;
  END LOOP;
  IF finance.fn_get_balance(v_a) <> 4000 OR (SELECT count(*) FROM finance.transactions WHERE account_id = v_a) <> v_cnt THEN
    RAISE EXCEPTION 'FAIL book_transaction [Startbetrag]: trotz ok:false gebucht'; END IF;
  v_res := finance.fn_book_transaction(jsonb_build_object('account_id', v_a, 'amount', '60', 'direction', 'outflow',
    'transaction_date', (T - 19)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'account_balance')::numeric IS DISTINCT FROM 3940 THEN
    RAISE EXCEPTION 'FAIL book_transaction [nach dem Startdatum]: %', v_res; END IF;

  -- heute mit Saldo angelegt: der Saldo gilt als "morgens", eine Ausgabe von heute ist buchbar
  v_new := (finance.fn_create_account('{"name":"__test_bt_floor_fresh__","account_type":"cash","currency":"EUR","opening_balance":900}'::jsonb)->>'account_id')::int;
  v_res := finance.fn_book_transaction(jsonb_build_object('account_id', v_new, 'amount', '25', 'direction', 'outflow'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'account_balance')::numeric IS DISTINCT FROM 875 THEN
    RAISE EXCEPTION 'FAIL book_transaction [Anlagetag]: %', v_res; END IF;
  RAISE NOTICE 'PASS book_transaction [Startbetrag: bis Startdatum code=before_opening, danach und am Anlagetag frei]';
END $$;

-- ============================================================
-- Tag in der Zukunft: {ok:false, code:'future_date'}, nichts gebucht, der Kontostand bleibt; heute und gestern gehen.
--   Ausweg aus der Meldung: derselbe Aufruf mit dem Tag ein Jahr frueher bucht.
-- ============================================================
DO $$
DECLARE
  T DATE := core.fn_today(); a INT; b INT; r JSONB; n INT; bal NUMERIC;
BEGIN
  a := (finance.fn_create_account(jsonb_build_object('name', '__fut_a__', 'account_type', 'cash', 'opening_balance', '100', 'opening_balance_date', (T - 800)::text))->>'account_id')::int;
  b := (finance.fn_create_account(jsonb_build_object('name', '__fut_b__', 'account_type', 'cash', 'opening_balance', '0', 'opening_balance_date', (T - 800)::text))->>'account_id')::int;
  SELECT count(*) INTO n FROM finance.transactions;
  r := finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', '10', 'direction', 'outflow', 'transaction_date', (T + 1)::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'future_date' THEN RAISE EXCEPTION 'FAIL future_date [morgen]: %', r; END IF;
  bal := finance.fn_get_balance(a);
  IF (SELECT count(*) FROM finance.transactions) <> n OR bal <> 100 THEN RAISE EXCEPTION 'FAIL future_date [Stand unveraendert]: % / %', n, bal; END IF;
  r := finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', '10', 'direction', 'outflow', 'transaction_date', T::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL future_date [heute]: %', r; END IF;
  r := finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', '10', 'direction', 'outflow', 'transaction_date', ((T + 1) - interval '1 year')::date::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL future_date [Vorjahr]: %', r; END IF;
  bal := finance.fn_get_balance(a);
  IF bal <> 80 THEN RAISE EXCEPTION 'FAIL future_date [heute und Vorjahr: 100 - 10 - 10 = 80]: %', bal; END IF;
  RAISE NOTICE 'PASS future_date';
END $$;

ROLLBACK;
