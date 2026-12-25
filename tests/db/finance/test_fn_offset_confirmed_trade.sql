-- tests/db/finance/test_fn_offset_confirmed_trade.sql
-- Kauf/Verkauf, der schon im bestaetigten Kontostand oder im Startbetrag steckt: echte Buchung + Gegenbuchung
-- category 'balance_offset' (gleiche group_id) -> Stuecke und Einstand wie normal, Kontostand unveraendert.
--   [O1] Form der Gegenbuchung, Hinweis-Zeile, Stuecke/Einstand/Rendite wie ohne Abgleich
--   [O2] spaeterer Abgleich rechnet vom bestaetigten Stand; Tagessaldo rueckwirkend unveraendert
--   [O3] Loeschen ueber jede der beiden Zeilen aendert das Konto nicht; der Schutz "spaeterer Verkauf" greift
--   [O4] Startbetrag; greifen Startbetrag und Abgleich, nennt der Hinweis den spaeteren Tag
--   [O5] Betrag laut Abrechnung (Kurs in fremder Waehrung)
--   [O6] Bestandsuebernahme im bestaetigten Stand bleibt das eine Paar (keine zweite Gegenbuchung)
--   [O7] Sparplan: Termin erledigt, der naechste ist normal; Rueckgabe traegt Aenderung und Hinweis
--   [O8] Sparziel: Umschichtung bei Kauf, Verkauf und Storno wie gewohnt
--   [O9] CHECK finance_transactions_balance_offset_shape; [O10] Rolle finance_rw
-- Die Ruecknahme des Abgleichs (fn_release_trade_offsets) steht in test_reconcile_undo. Werte erfunden.
BEGIN;

CREATE TEMP TABLE c (k text PRIMARY KEY, v int);
GRANT SELECT ON c TO finance_rw;
CREATE FUNCTION pg_temp.g(t text) RETURNS int LANGUAGE sql AS 'SELECT v FROM c WHERE k = t';
CREATE FUNCTION pg_temp.konto(p_name text, p_start int) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM c;
  INSERT INTO c VALUES ('k', (finance.fn_create_account(jsonb_build_object('name', '__t_oct_k_' || p_name, 'account_type', 'cash',
    'currency', 'EUR', 'opening_balance', '3000', 'opening_balance_date', (core.fn_today() - p_start)::text))->>'account_id')::int);
  INSERT INTO c VALUES ('d', (finance.fn_create_account(jsonb_build_object('name', '__t_oct_d_' || p_name, 'account_type', 'stocks_depot',
    'currency', 'EUR', 'settlement_id', pg_temp.g('k')))->>'account_id')::int);
END $$;
CREATE FUNCTION pg_temp.kauf(p_tag int, p_x jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_book_stock_buy(jsonb_build_object('depot_id', pg_temp.g('d'), 'settlement_id', pg_temp.g('k'), 'isin', 'IE00B4L5Y983',
    'symbol', 'EUNL', 'name', 'Welt', 'shares', '4', 'price_per_share', '90', 'order_fee', '2,50', 'quote_currency', 'EUR',
    'transaction_date', (core.fn_today() - p_tag)::text) || p_x) $$;
CREATE FUNCTION pg_temp.verk(p_tag int, p_x jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_book_stock_sell(jsonb_build_object('settlement_id', pg_temp.g('k'),
    'holding_id', (SELECT id FROM finance.depot_holdings WHERE account_id = pg_temp.g('d')), 'shares', '1', 'price_per_share', '95',
    'order_fee', '1', 'symbol', 'EUNL', 'quote_currency', 'EUR', 'transaction_date', (core.fn_today() - p_tag)::text) || p_x) $$;
CREATE FUNCTION pg_temp.abgl(p_tag int, p_bal numeric) RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_reconcile_account(jsonb_build_object('account_id', pg_temp.g('k'), 'confirmed_balance', p_bal,
    'reconciliation_date', (core.fn_today() - p_tag)::text)) $$;
CREATE FUNCTION pg_temp.saldo() RETURNS numeric LANGUAGE sql AS $$ SELECT finance.fn_get_balance(pg_temp.g('k')) $$;
CREATE FUNCTION pg_temp.rendite() RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws('/', e->>'return_since_start_pct', e->>'value_eur', e->>'start_date', e->>'takeover_start_date')
  FROM jsonb_array_elements(finance.fn_depot_performance()->'rows') e WHERE (e->>'account_id')::int = pg_temp.g('d') $$;
INSERT INTO finance.market_prices (symbol, as_of, price, currency)
SELECT 'EUNL', core.fn_today() - g, 100, 'EUR' FROM generate_series(0, 10) g ON CONFLICT DO NOTHING;

DO $$
DECLARE
  T DATE := core.fn_today();
  v_r JSONB; v_s JSONB; v_buy INT; v_n INT; v_perf TEXT; v_avg NUMERIC; v_goal INT; v_x NUMERIC; v_tx finance.transactions%ROWTYPE;
BEGIN
  -- Vergleich: dieselben Buchungen ohne Abgleich
  PERFORM pg_temp.konto('normal', 20);
  v_r := pg_temp.kauf(7); v_s := pg_temp.verk(6);
  IF pg_temp.saldo() IS DISTINCT FROM 2731.50 OR v_r ? 'card_lines' OR v_s ? 'card_lines'
     OR (v_s->>'settlement_change')::numeric IS DISTINCT FROM 94 THEN
    RAISE EXCEPTION 'FAIL [O1 normal]: % / %', v_r, v_s; END IF;
  v_perf := pg_temp.rendite();
  SELECT average_purchase_price INTO v_avg FROM finance.depot_holdings WHERE account_id = pg_temp.g('d');

  -- ---------- [O1] ----------
  PERFORM pg_temp.konto('o1', 20);
  PERFORM pg_temp.abgl(5, 3000);
  v_r := pg_temp.kauf(7); v_buy := (v_r->>'buy_tx_id')::int;
  IF pg_temp.saldo() IS DISTINCT FROM 3000 OR (v_r->>'settlement_change')::numeric IS DISTINCT FROM 0
     OR (v_r->>'settlement_balance')::numeric IS DISTINCT FROM 3000 THEN RAISE EXCEPTION 'FAIL [O1 Kauf]: %', v_r; END IF;
  SELECT o.* INTO v_tx FROM finance.transactions t JOIN finance.transactions o ON o.group_id = t.group_id AND o.id <> t.id WHERE t.id = v_buy;
  IF v_tx.category::text IS DISTINCT FROM 'balance_offset' OR v_tx.amount IS DISTINCT FROM 362.50 OR v_tx.transaction_date IS DISTINCT FROM T - 7
     OR v_tx.account_id IS DISTINCT FROM pg_temp.g('k') OR v_tx.holding_id IS NOT NULL OR v_tx.shares IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [O1 Gegenbuchung]: %', to_jsonb(v_tx); END IF;
  IF v_r->'card_lines' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.trade_in_confirmed_balance',
       'params', jsonb_build_object('date', core.fn_ui_date(T - 5), 'balance', core.fn_ui_money(3000, 'EUR')))) THEN
    RAISE EXCEPTION 'FAIL [O1 Hinweis]: %', v_r->'card_lines'; END IF;
  v_s := pg_temp.verk(6);
  IF pg_temp.saldo() IS DISTINCT FROM 3000 OR (v_s->>'settlement_change')::numeric IS DISTINCT FROM 0 OR (v_s->>'proceeds')::numeric IS DISTINCT FROM 94
     OR (v_s->>'remaining_shares')::numeric IS DISTINCT FROM 3 OR v_s->'card_lines'->0->>'value' IS DISTINCT FROM 'finance.note.trade_in_confirmed_balance' THEN
    RAISE EXCEPTION 'FAIL [O1 Verkauf]: %', v_s; END IF;
  IF pg_temp.rendite() IS DISTINCT FROM v_perf OR v_perf IS NULL
     OR (SELECT average_purchase_price FROM finance.depot_holdings WHERE account_id = pg_temp.g('d')) IS DISTINCT FROM v_avg THEN
    RAISE EXCEPTION 'FAIL [O1 Rendite/Einstand wie normal]: % statt %', pg_temp.rendite(), v_perf; END IF;
  RAISE NOTICE 'PASS [O1]';

  -- ---------- [O2] ----------
  IF finance.fn_get_balance_as_of(pg_temp.g('k'), T - 8) IS DISTINCT FROM 3000 OR finance.fn_get_balance_as_of(pg_temp.g('k'), T - 6) IS DISTINCT FROM 3000 THEN
    RAISE EXCEPTION 'FAIL [O2 Tagessaldo]'; END IF;
  -- ---------- [O3] ----------
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_buy));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'resulting_shares' IS NULL THEN RAISE EXCEPTION 'FAIL [O3 Oversell-Schutz]: %', v_r; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_s->>'sell_tx_id'));
  IF (v_r->>'deleted_count')::int IS DISTINCT FROM 2 OR (v_r->'accounts'->0->>'change')::numeric IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL [O3 Verkauf]: %', v_r; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx.id));
  IF (v_r->>'deleted_count')::int IS DISTINCT FROM 2 OR (v_r->'accounts'->0->>'change')::numeric IS DISTINCT FROM 0
     OR EXISTS (SELECT 1 FROM finance.transactions WHERE id = v_buy) THEN RAISE EXCEPTION 'FAIL [O3 ueber die Gegenbuchung]: %', v_r; END IF;
  PERFORM pg_temp.kauf(7);
  v_r := pg_temp.abgl(0, 2900);
  IF (v_r->>'difference')::numeric IS DISTINCT FROM -100 OR pg_temp.saldo() IS DISTINCT FROM 2900 THEN RAISE EXCEPTION 'FAIL [O2 spaeterer Abgleich]: %', v_r; END IF;
  RAISE NOTICE 'PASS [O2, O3]';

  -- ---------- [O4] ----------
  PERFORM pg_temp.konto('o4', 10);
  v_r := pg_temp.kauf(15);
  IF pg_temp.saldo() IS DISTINCT FROM 3000 OR v_r->'card_lines'->0->'params'->'date' IS DISTINCT FROM core.fn_ui_date(T - 10) THEN
    RAISE EXCEPTION 'FAIL [O4 Startbetrag]: %', v_r; END IF;
  PERFORM pg_temp.abgl(5, 3000);
  v_r := pg_temp.verk(12);
  IF pg_temp.saldo() IS DISTINCT FROM 3000 OR v_r->'card_lines'->0->'params'->'date' IS DISTINCT FROM core.fn_ui_date(T - 5) THEN
    RAISE EXCEPTION 'FAIL [O4 beide Grenzen: spaeterer Tag]: %', v_r; END IF;
  RAISE NOTICE 'PASS [O4]';

  -- ---------- [O5] ----------
  PERFORM pg_temp.konto('o5', 20);
  PERFORM pg_temp.abgl(5, 3000);
  v_r := pg_temp.kauf(7, '{"quote_currency":"USD","price_per_share":"","cost_basis_total":"340,10"}');
  IF pg_temp.saldo() IS DISTINCT FROM 3000 OR (SELECT amount FROM finance.transactions WHERE id = (v_r->>'buy_tx_id')::int) IS DISTINCT FROM -340.10 THEN
    RAISE EXCEPTION 'FAIL [O5 Kauf]: %', v_r; END IF;
  v_r := pg_temp.verk(6, '{"quote_currency":"USD","price_per_share":"","total_credited":"77,77"}');
  IF pg_temp.saldo() IS DISTINCT FROM 3000 OR (v_r->>'proceeds')::numeric IS DISTINCT FROM 77.77 THEN RAISE EXCEPTION 'FAIL [O5 Verkauf]: %', v_r; END IF;
  RAISE NOTICE 'PASS [O5]';

  -- ---------- [O6] ----------
  PERFORM pg_temp.konto('o6', 20);
  PERFORM pg_temp.abgl(5, 3000);
  v_r := pg_temp.kauf(7, '{"existing_position":"true","order_fee":""}');
  SELECT count(*) INTO v_n FROM finance.transactions WHERE group_id = (v_r->>'group_id')::uuid;
  IF pg_temp.saldo() IS DISTINCT FROM 3000 OR v_n <> 2 OR v_r ? 'card_lines'
     OR EXISTS (SELECT 1 FROM finance.transactions WHERE account_id = pg_temp.g('k') AND category::text = 'balance_offset') THEN
    RAISE EXCEPTION 'FAIL [O6 Uebernahme]: % (% Zeilen)', v_r, v_n; END IF;
  RAISE NOTICE 'PASS [O6]';

  -- ---------- [O7] woechentlich T-14, T-7, T0; Abgleich T-2 ----------
  PERFORM pg_temp.konto('o7', 20);
  v_r := finance.fn_create_savings_plan(jsonb_build_object('name', '__t_oct_plan__', 'depot_name', '__t_oct_d_o7', 'isin', 'IE00B4L5Y983',
    'symbol', 'EUNL', 'security_name', 'Welt', 'amount', 90, 'schedule_interval', 1, 'schedule_unit', 'week', 'depot_execution_days', 'none',
    'first_payment_date', (T - 14)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Plan: %', v_r; END IF;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('__t_oct_ziel__', 9000, current_date + 900, 'active') RETURNING id INTO v_goal;
  v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', pg_temp.g('k'), 'amount', 1000));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Zuordnung: %', v_r; END IF;
  v_r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_goal, 'link_savings_plan_name', '__t_oct_plan__'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Verknuepfung: %', v_r; END IF;
  PERFORM pg_temp.abgl(2, 3000);
  v_r := finance.fn_book_savings_plan_execution('{"savings_plan_name":"__t_oct_plan__","shares":"1","price_per_share":"90"}');
  IF (v_r->>'due_date')::date IS DISTINCT FROM T - 7 OR (v_r->>'settlement_change')::numeric IS DISTINCT FROM 0
     OR (v_r->>'settlement_balance')::numeric IS DISTINCT FROM 3000
     OR v_r->'card_lines'->0->>'value' IS DISTINCT FROM 'finance.note.trade_in_confirmed_balance' THEN RAISE EXCEPTION 'FAIL [O7 T-7]: %', v_r; END IF;
  -- ---------- [O8] ----------
  SELECT string_agg(share_eur::numeric(12,2)::text, ',' ORDER BY share_eur DESC) || '/' || count(*) INTO v_perf
  FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND share_eur <> 0;
  IF v_perf IS DISTINCT FROM '910.00,90.00/2' THEN RAISE EXCEPTION 'FAIL [O8 Kauf]: %', v_perf; END IF;
  v_s := pg_temp.verk(6, '{"savings_goal_name":"__t_oct_ziel__","order_fee":"0","price_per_share":"60"}');
  SELECT share_eur INTO v_x FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = pg_temp.g('k');
  IF (v_s->>'settlement_change')::numeric IS DISTINCT FROM 0 OR (v_s->>'derisk_amount')::numeric IS DISTINCT FROM 60 OR v_x IS DISTINCT FROM 970 THEN
    RAISE EXCEPTION 'FAIL [O8 Verkauf]: % / %', v_x, v_s; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_s->>'sell_tx_id'));
  SELECT share_eur INTO v_x FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = pg_temp.g('k');
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_x IS DISTINCT FROM 910 OR pg_temp.saldo() IS DISTINCT FROM 3000 THEN
    RAISE EXCEPTION 'FAIL [O8 Storno]: % / %', v_x, v_r; END IF;
  v_r := finance.fn_book_savings_plan_execution('{"savings_plan_name":"__t_oct_plan__","shares":"1","price_per_share":"90"}');
  IF (v_r->>'due_date')::date IS DISTINCT FROM T OR (v_r->>'settlement_change')::numeric IS DISTINCT FROM -90 OR v_r ? 'card_lines' THEN
    RAISE EXCEPTION 'FAIL [O7 T0 normal]: %', v_r; END IF;
  RAISE NOTICE 'PASS [O7, O8]';

  -- ---------- [O9] ----------
  FOR v_r IN SELECT * FROM jsonb_array_elements('[{"amount":0,"g":true},{"amount":5,"g":false},{"amount":5,"g":true,"h":true}]') LOOP
    BEGIN
      EXECUTE 'INSERT INTO finance.transactions (account_id, amount, transaction_date, category, group_id, holding_id) '
           || 'VALUES ($1, $2, $3, ''balance_offset'', $4, $5)'
      USING pg_temp.g('k'), (v_r->>'amount')::numeric, T, CASE WHEN (v_r->>'g')::boolean THEN gen_random_uuid() END,
            CASE WHEN v_r ? 'h' THEN (SELECT id FROM finance.depot_holdings WHERE account_id = pg_temp.g('d')) END;
      RAISE EXCEPTION 'FAIL [O9 CHECK]: % angenommen', v_r;
    EXCEPTION WHEN check_violation THEN
      IF SQLERRM NOT LIKE '%balance_offset_shape%' THEN RAISE; END IF;
    END;
  END LOOP;
  RAISE NOTICE 'PASS [O9]';

  PERFORM pg_temp.konto('o10', 20);
  PERFORM pg_temp.abgl(5, 3000);
END $$;

-- ---------- [O10] ----------
SET LOCAL ROLE finance_rw;
DO $$
DECLARE v_r JSONB;
BEGIN
  v_r := pg_temp.kauf(7);
  IF (v_r->>'settlement_change')::numeric IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL [O10 Kauf]: %', v_r; END IF;
  v_r := pg_temp.verk(6);
  IF (v_r->>'settlement_change')::numeric IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL [O10 Verkauf]: %', v_r; END IF;
  v_r := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.g('k')));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.saldo() IS DISTINCT FROM 2731.50 THEN RAISE EXCEPTION 'FAIL [O10 Ruecknahme]: %', v_r; END IF;
  RAISE NOTICE 'PASS [O10]';
END $$;
RESET ROLE;

ROLLBACK;
