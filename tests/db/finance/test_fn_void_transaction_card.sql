-- tests/db/finance/test_fn_void_transaction_card.sql
-- Kartenzeilen von fn_void_transaction: der Satz "die Depot-Position bleibt" steht nur, wenn die Gruppe eine Position
-- beruehrt (Kauf/Verkauf); eine normale Buchung bekommt ihn nicht.
BEGIN;
DO $$
DECLARE
  v_res jsonb; v_cash int; v_settle int; v_depot int; v_hid int; v_tx int;
BEGIN
  v_cash := (finance.fn_create_account('{"name":"__test_voidcard_cash__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
  VALUES (v_cash, -12, CURRENT_DATE, 'other', 'Brot') RETURNING id INTO v_tx;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
  IF NOT (v_res->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL voidcard [cash ok]: %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'card_lines') l WHERE l->>'value' = 'finance.note.void_holding_stays') THEN
    RAISE EXCEPTION 'FAIL voidcard [normale Buchung nennt die Depot-Position]: %', v_res->'card_lines'; END IF;

  v_settle := (finance.fn_create_account('{"name":"__test_voidcard_settle__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name','__test_voidcard_depot__','account_type','stocks_depot','settlement_id',v_settle))->>'account_id')::int;
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name)
  VALUES (v_depot, 'IE00BK5BQT80', 'VWCE', 'Vanguard') RETURNING id INTO v_hid;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee, description)
  VALUES (v_settle, -1101, CURRENT_DATE, 'buy', v_hid, 10, 1, 'Kauf VWCE') RETURNING id INTO v_tx;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
  IF NOT (v_res->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL voidcard [buy ok]: %', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'card_lines') l
                 WHERE l->>'kind' = 'note' AND l->>'value' = 'finance.note.void_holding_stays' AND l->'params'->>'symbol' = 'VWCE') THEN
    RAISE EXCEPTION 'FAIL voidcard [Kauf ohne Positions-Satz]: %', v_res->'card_lines'; END IF;
END $$;
ROLLBACK;
