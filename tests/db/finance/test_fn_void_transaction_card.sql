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

-- Umzug eines Ziels geloescht: das Geld kommt zurueck, die Rate fliesst aber weiter auf den neuen Topf -> die Karte sagt es
DO $$
DECLARE T DATE := core.fn_today(); v_giro INT; v_a INT; v_b INT; v_g INT; r JSONB; v_note JSONB;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__vgr_giro__","account_type":"cash","opening_balance":900}'::jsonb)->>'account_id')::int;
  v_a := (finance.fn_create_account('{"name":"__vgr_a__","account_type":"cash","opening_balance":50}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__vgr_b__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_g := (finance.fn_create_savings_goal(jsonb_build_object('name','__vgr_ziel__','target_amount',900,'already_saved',50,'target_date',T + 300,'account_id',v_giro,'reserve_account_id',v_a))->>'goal_id')::int;
  r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id',v_g,'direction','relocate','from_account_id',v_a,'to_account_id',v_b,'amount',50));
  r := finance.fn_void_transaction(jsonb_build_object('transaction_id', (r->>'debit_tx_id')::int));
  SELECT l INTO v_note FROM jsonb_array_elements(r->'card_lines') l WHERE l->>'value' = 'finance.note.rate_continues';
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR v_note->>'kind' IS DISTINCT FROM 'note' OR v_note->'params'->>'pot' IS DISTINCT FROM finance.fn_account_label_of(v_b) THEN
    RAISE EXCEPTION 'FAIL void [Umzug, Rate fliesst weiter]: %', r; END IF;
  -- Einzahlung geloescht: nur ein Bein gehoert zum Ziel, der Topf hat sich nicht geaendert -> kein Hinweis
  r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id',v_g,'direction','deposit','from_account_id',v_giro,'amount',20));
  r := finance.fn_void_transaction(jsonb_build_object('transaction_id', (r->>'credit_tx_id')::int));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR r->'card_lines' @> '[{"value":"finance.note.rate_continues"}]' THEN RAISE EXCEPTION 'FAIL void [Einzahlung ohne Hinweis]: %', r; END IF;
  -- dazwischen abgebrochen und wieder geoeffnet (die Buchung traegt das Ziel nicht mehr, nur ihre Journal-Zeile): derselbe Hinweis
  r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id',v_g,'direction','relocate','from_account_id',v_a,'to_account_id',v_b,'amount',50));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [zweiter Umzug]: %', r; END IF;
  v_note := finance.fn_close_savings_goal('{"savings_goal_name":"__vgr_ziel__"}'::jsonb);
  v_note := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_g, 'status', 'active'));
  IF (v_note->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [oeffnen]: %', v_note; END IF;
  r := finance.fn_void_transaction(jsonb_build_object('transaction_id', (r->>'debit_tx_id')::int));
  SELECT l INTO v_note FROM jsonb_array_elements(r->'card_lines') l WHERE l->>'value' = 'finance.note.rate_continues';
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR v_note->'params'->>'pot' IS DISTINCT FROM finance.fn_account_label_of(v_b) THEN
    RAISE EXCEPTION 'FAIL void [Umzug nach Abbrechen und Oeffnen]: %', r; END IF;
  RAISE NOTICE 'PASS void [Umzug eines Ziels: Rate fliesst weiter]';
END $$;

ROLLBACK;
