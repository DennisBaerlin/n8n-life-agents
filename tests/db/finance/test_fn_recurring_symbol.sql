-- tests/db/finance/test_fn_recurring_symbol.sql
-- finance.fn_recurring_symbol: Zeichen der Versicherung, wenn die Zahlung an einer haengt, sonst das der Ausgabe. Werte erfunden.
BEGIN;
DO $$
DECLARE a int; g int; h int;
BEGIN
  a := (finance.fn_create_account('{"name": "__rs Haushalt", "account_type": "cash", "currency": "EUR"}')->>'account_id')::int;
  g := finance.fn_add_recurring_payment(a, -39.90, '__rs Verein', 1::smallint, 'month', 13::smallint, CURRENT_DATE, CURRENT_DATE, NULL, NULL, NULL);
  h := finance.fn_add_recurring_payment(a, -12.50, '__rs Haftpflicht', 1::smallint, 'month', 1::smallint, CURRENT_DATE, CURRENT_DATE, NULL, NULL, NULL);
  INSERT INTO finance.insurances (name, insurance_type, valid_from, recurring_payment_id) VALUES ('__rs Haftpflicht', 'liability', CURRENT_DATE, h);
  IF finance.fn_recurring_symbol(g) IS DISTINCT FROM '💸' OR finance.fn_recurring_symbol(h) IS DISTINCT FROM '🛡️' OR finance.fn_recurring_symbol(NULL) IS DISTINCT FROM '💸' THEN
    RAISE EXCEPTION 'FAIL: % %', finance.fn_recurring_symbol(g), finance.fn_recurring_symbol(h); END IF;
  IF has_function_privilege('public', 'finance.fn_recurring_symbol(int)', 'EXECUTE') THEN RAISE EXCEPTION 'FAIL [Rechte]'; END IF;
  RAISE NOTICE 'PASS fn_recurring_symbol';
END $$;
ROLLBACK;
