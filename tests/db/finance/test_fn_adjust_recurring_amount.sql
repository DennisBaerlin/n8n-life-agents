-- tests/db/finance/test_fn_adjust_recurring_amount.sql
-- finance.fn_adjust_recurring_amount: freie Kette -> Split ab Stichtag (neuer Kopf, alter bleibt bis zum Stichtag);
-- Versicherungs-Kette -> Besitzer-Weg fn_change_owned_recurring (Police zeigt auf den neuen Betrag). Erfundene Werte.
BEGIN;
DO $$
DECLARE
  t date := CURRENT_DATE;
  v_acc int; r_a int; v_res jsonb; v_ins jsonb; v_head int;
BEGIN
  v_acc := (finance.fn_create_account(jsonb_build_object('name', '__t_adj_giro__', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '1000', 'opening_balance_date', to_char(t - 200, 'YYYY-MM-DD')))->>'account_id')::int;

  -- (1) freie Kette: Split
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Beispiel-Streaming', v_acc, -9.99, 'month', 3, t - 120, t - 120) RETURNING id INTO r_a;
  v_res := finance.fn_adjust_recurring_amount(r_a, t + 1, -12.99);
  v_head := finance.fn_recurring_lineage_head(r_a);
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_head = r_a
     OR (SELECT amount FROM finance.recurring_payments WHERE id = v_head) <> -12.99
     OR (SELECT valid_from FROM finance.recurring_payments WHERE id = v_head) <> t + 1
     OR (SELECT amount FROM finance.recurring_payments WHERE id = r_a) <> -9.99 THEN
    RAISE EXCEPTION 'FAIL [1 Split]: %', v_res; END IF;

  -- (2) Versicherung: Besitzer-Weg
  v_ins := finance.fn_create_insurance(jsonb_build_object('name', '__t_adj_hausrat__', 'insurance_company', 'Beispiel AG',
             'premium_amount', 8, 'schedule_unit', 'month', 'first_payment_date', (t - 90)::text, 'debit_account_id', v_acc));
  IF (v_ins->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'SETUP [2]: %', v_ins; END IF;
  v_res := finance.fn_adjust_recurring_amount((v_ins->>'recurring_payment_id')::int, t + 1, -9);
  IF (v_res->>'ok')::boolean IS NOT TRUE
     OR (SELECT r.amount FROM finance.insurances i JOIN finance.recurring_payments r ON r.id = i.recurring_payment_id
          WHERE i.id = (v_ins->>'insurance_id')::int) <> -9 THEN
    RAISE EXCEPTION 'FAIL [2 Versicherung]: %', v_res; END IF;
  RAISE NOTICE 'PASS fn_adjust_recurring_amount [Split, Versicherung]';
END $$;
ROLLBACK;
