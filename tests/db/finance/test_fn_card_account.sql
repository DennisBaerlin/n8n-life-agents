-- tests/db/finance/test_fn_card_account.sql
-- finance.fn_card_account: Konto fuer Karten {symbol, name, detail}; ohne Bank keine Zeile dafuer. Werte erfunden.
BEGIN;
DO $$
DECLARE a int; b int; c int;
BEGIN
  a := (finance.fn_create_account('{"name": "__ca Haushalt", "account_type": "cash", "currency": "EUR", "bank": "Musterbank"}')->>'account_id')::int;
  b := (finance.fn_create_account('{"name": "__ca Bar", "account_type": "cash", "currency": "EUR"}')->>'account_id')::int;
  c := (finance.fn_create_account('{"name": "__ca Spar", "account_type": "wallet", "currency": "EUR", "bank": "Lindenbank"}')->>'account_id')::int;
  UPDATE finance.accounts SET emoji = '🏠' WHERE id = a;
  UPDATE finance.accounts SET emoji = NULL, bank = '  ' WHERE id = b;
  UPDATE finance.accounts SET name = '🐷 __ca Spar' WHERE id = c;
  IF finance.fn_card_account(a) IS DISTINCT FROM '{"symbol": "🏠", "name": "__ca Haushalt", "detail": "Musterbank"}'::jsonb THEN RAISE EXCEPTION 'FAIL [Bank]: %', finance.fn_card_account(a); END IF;
  IF finance.fn_card_account(b) IS DISTINCT FROM jsonb_build_object('symbol', finance.fn_account_emoji(NULL, 'cash'), 'name', '__ca Bar') THEN RAISE EXCEPTION 'FAIL [ohne Bank]: %', finance.fn_card_account(b); END IF;
  -- ein Zeichen vorn im Namen ist das Zeichen des Kontos und steht nicht zweimal da
  IF finance.fn_card_account(c) IS DISTINCT FROM '{"symbol": "🐷", "name": "__ca Spar", "detail": "Lindenbank"}'::jsonb THEN RAISE EXCEPTION 'FAIL [Zeichen im Namen]: %', finance.fn_card_account(c); END IF;
  IF finance.fn_card_account(-1) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [unbekannt]'; END IF;
  -- der 31. ist der Monatsletzte, wie ihn die Terminrechnung nimmt
  IF (SELECT array_agg(finance.fn_card_month_day(d)->>'value' ORDER BY d) FROM unnest(ARRAY[-2, -1, 1, 30, 31]) d)
     IS DISTINCT FROM ARRAY['core.fmt.on_second_last_day', 'core.fmt.on_last_day', 'finance.card.every_month_day', 'finance.card.every_month_day', 'core.fmt.on_last_day']
     OR finance.fn_card_month_day(15)->'params'->>'day' IS DISTINCT FROM '15' OR finance.fn_card_month_day(NULL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [Monatstag]'; END IF;
  RAISE NOTICE 'PASS fn_card_account';
END $$;
ROLLBACK;
