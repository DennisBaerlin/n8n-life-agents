-- tests/db/finance/test_fn_book_dividend.sql
-- Testet fn_book_dividend: Dividende auf Settlement-Konto + holding_id gesetzt + shares=NULL (CHECK)
BEGIN;

DO $$
DECLARE
  v_result     JSONB;
  v_settle_id  INT;
  v_depot_id   INT;
  v_holding_id INT;
  v_tx_id      INT;
  v_balance    NUMERIC;
  v_div_amount NUMERIC := 42.50;
  v_cnt        INT;
  v_open_id    INT;
BEGIN

  -- Voraussetzungen: Settlement + Depot + Holding (via Kauf)
  SELECT finance.fn_create_account(
    '{"name":"__test_div_settle__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_settle_id := (v_result->>'account_id')::int;

  SELECT finance.fn_create_account(
    jsonb_build_object(
      'name',           '__test_div_depot__',
      'account_type',   'stocks_depot',
      'currency',       'EUR',
      'settlement_id',  v_settle_id
    )
  ) INTO v_result;
  v_depot_id := (v_result->>'account_id')::int;

  -- Holding über Kauf anlegen (fn_book_stock_buy legt Holding an falls nicht vorhanden)
  SELECT finance.fn_book_stock_buy(
    jsonb_build_object('price_currency_confirmed',true,
      'depot_id',        v_depot_id,
      'settlement_id',   v_settle_id,
      'isin',            'US1234567890',
      'symbol',          'DIV',
      'name',            'DivTest Corp',
      'shares',          '100',
      'price_per_share', '10',
      'order_fee',       '0',
      'transaction_date', CURRENT_DATE::text
    )
  ) INTO v_result;
  v_holding_id := (v_result->>'holding_id')::int;

  -- Dividende buchen (auf Settlement-Konto, nicht auf Depot-Konto)
  SELECT finance.fn_book_dividend(
    jsonb_build_object(
      'account_id',       v_settle_id,
      'amount',           v_div_amount,
      'transaction_date', CURRENT_DATE::text,
      'holding_id',       v_holding_id,
      'description',      'Dividende DivTest Corp Q2/2024'
    )
  ) INTO v_result;

  IF NOT (v_result ? 'transaction_id') THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend: kein transaction_id, got %', v_result;
  END IF;
  v_tx_id := (v_result->>'transaction_id')::int;

  -- Assert: Txn mit category=dividend, amount positiv, holding_id gesetzt, shares=NULL
  IF NOT EXISTS (
    SELECT 1 FROM finance.transactions
    WHERE id = v_tx_id
      AND category = 'dividend'
      AND amount = v_div_amount
      AND holding_id = v_holding_id
      AND shares IS NULL  -- CHECK-Invariante: dividend darf kein shares-Feld haben
  ) THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend: Txn-Felder nicht korrekt (id=%)', v_tx_id;
  END IF;

  -- Assert: Settlement-Balance hat die Dividende gutgeschrieben
  -- (nach Kauf: -1000; nach Dividende: -1000 + 42.50 = -957.50)
  SELECT finance.fn_get_balance(v_settle_id) INTO v_balance;
  IF v_balance IS DISTINCT FROM (-1000 + v_div_amount) THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend: Balance sollte %, got %', (-1000 + v_div_amount), v_balance;
  END IF;

  -- Assert: Post-State-Vertrag — account_balance im Return
  IF (v_result->>'account_balance')::numeric IS DISTINCT FROM v_balance THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [return account_balance]: erwartet %, got %', v_balance, v_result->>'account_balance';
  END IF;

  RAISE NOTICE 'PASS fn_book_dividend: tx_id=%, amount=%, settle_bal=%',
    v_tx_id, v_div_amount, v_balance;

  -- Korrigierbar: amount <= 0 -> {ok:false} (kein RAISE)
  SELECT finance.fn_book_dividend(jsonb_build_object(
    'account_id', v_settle_id, 'amount', 0, 'transaction_date', CURRENT_DATE::text,
    'holding_id', v_holding_id, 'description', 'Nulldividende'
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [amount<=0]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_book_dividend [amount<=0 -> ok:false]';

  -- Korrigierbare Ablehnungen ohne Schreibvorgang: je Fall ok=false und keine neue Dividenden-Zeile.
  SELECT count(*) INTO v_cnt FROM finance.transactions WHERE category = 'dividend';
  SELECT finance.fn_book_dividend(jsonb_build_object('account_id', v_depot_id, 'amount', v_div_amount, 'holding_id', v_holding_id)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR COALESCE(v_result->>'reason', '') = '' THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [Depot-Konto]: erwartet ok=false mit reason, got %', v_result; END IF;
  SELECT finance.fn_book_dividend(jsonb_build_object('account_id', v_settle_id, 'amount', 'zwoelf', 'holding_id', v_holding_id)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [Betrag unlesbar]: erwartet ok=false, got %', v_result; END IF;
  SELECT finance.fn_book_dividend(jsonb_build_object('account_id', 'kein-konto', 'amount', v_div_amount, 'holding_id', v_holding_id)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [account_id unlesbar]: erwartet ok=false, got %', v_result; END IF;
  SELECT finance.fn_book_dividend(jsonb_build_object('account_id', v_settle_id, 'amount', v_div_amount, 'holding_id', 'keine-position')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [holding_id unlesbar]: erwartet ok=false, got %', v_result; END IF;
  UPDATE finance.accounts SET last_reconciled_at = CURRENT_DATE - 3 WHERE id = v_settle_id;
  SELECT finance.fn_book_dividend(jsonb_build_object('account_id', v_settle_id, 'amount', v_div_amount, 'holding_id', v_holding_id,
           'transaction_date', (CURRENT_DATE - 4)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR v_result->>'code' IS DISTINCT FROM 'reconciled' THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [vor Abgleich]: erwartet ok=false code=reconciled, got %', v_result; END IF;
  v_open_id := (finance.fn_create_account(jsonb_build_object('name', '__test_div_open__', 'account_type', 'cash', 'currency', 'EUR',
                  'opening_balance', 4000, 'opening_balance_date', (CURRENT_DATE - 20)::text))->>'account_id')::int;
  SELECT finance.fn_book_dividend(jsonb_build_object('account_id', v_open_id, 'amount', v_div_amount, 'holding_id', v_holding_id,
           'transaction_date', (CURRENT_DATE - 21)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR v_result->>'code' IS DISTINCT FROM 'before_opening' THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [im Startbetrag]: erwartet ok=false code=before_opening, got %', v_result; END IF;
  IF (SELECT count(*) FROM finance.transactions WHERE category = 'dividend') <> v_cnt THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [Ablehnungen]: trotz ok=false wurde gebucht'; END IF;
  -- nach dem Abgleich-Stichtag bleibt die Buchung frei
  SELECT finance.fn_book_dividend(jsonb_build_object('account_id', v_settle_id, 'amount', v_div_amount, 'holding_id', v_holding_id,
           'transaction_date', (CURRENT_DATE - 2)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [nach Abgleich]: erwartet ok=true, got %', v_result; END IF;
  RAISE NOTICE 'PASS fn_book_dividend [Kontotyp, unlesbare Eingaben, Abgleich, Startbetrag -> ok:false ohne Buchung]';

  -- Geld als Text: der Punkt vor genau drei Ziffern ist ein Tausenderpunkt ("1.200" = 1200). Eine JSON-Zahl behaelt ihren Wert.
  SELECT finance.fn_book_dividend(jsonb_build_object('account_id', v_settle_id, 'amount', 10.005, 'holding_id', v_holding_id,
           'transaction_date', (CURRENT_DATE - 2)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT t.amount FROM finance.transactions t WHERE t.id = (v_result->>'transaction_id')::int) NOT BETWEEN 10 AND 10.01 THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend [drei Nachkommastellen]: erwartet rund 10, got %', v_result; END IF;
  RAISE NOTICE 'PASS fn_book_dividend [JSON 10.005 bleibt rund 10]';
  SELECT finance.fn_book_dividend(jsonb_build_object('account_id', v_settle_id, 'amount', '1.200', 'holding_id', v_holding_id,
           'transaction_date', (CURRENT_DATE - 2)::text)) INTO v_result;
  IF (SELECT t.amount FROM finance.transactions t WHERE t.id = (v_result->>'transaction_id')::int) IS DISTINCT FROM 1200 THEN
    RAISE EXCEPTION 'FAIL fn_book_dividend ["1.200"]: erwartet 1200, got %', v_result; END IF;

END $$;

-- Dividende mit einem Tag in der Zukunft: {ok:false, code:'future_date'}, Stand bleibt; heute geht.
DO $$
DECLARE T DATE := core.fn_today(); v_s INT; v_d INT; v_h INT; r JSONB;
BEGIN
  v_s := (finance.fn_create_account(jsonb_build_object('name','__fut_div_s__','account_type','cash','currency','EUR','opening_balance','100','opening_balance_date',(T - 30)::text))->>'account_id')::int;
  v_d := (finance.fn_create_account(jsonb_build_object('name','__fut_div_d__','account_type','stocks_depot','currency','EUR','settlement_id',v_s))->>'account_id')::int;
  INSERT INTO finance.depot_holdings (account_id, symbol, name, shares, currency) VALUES (v_d, 'FUTDIV', 'Welt ETF', 0, 'EUR') RETURNING id INTO v_h;
  r := finance.fn_book_dividend(jsonb_build_object('account_id', v_s, 'holding_id', v_h, 'amount', 5, 'transaction_date', (T + 1)::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'future_date' OR finance.fn_get_balance(v_s) <> 100 THEN
    RAISE EXCEPTION 'FAIL dividend [morgen]: %', r; END IF;
  r := finance.fn_book_dividend(jsonb_build_object('account_id', v_s, 'holding_id', v_h, 'amount', 5, 'transaction_date', T::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_s) <> 105 THEN RAISE EXCEPTION 'FAIL dividend [heute]: %', r; END IF;
  RAISE NOTICE 'PASS dividend [future_date]';
END $$;

ROLLBACK;
