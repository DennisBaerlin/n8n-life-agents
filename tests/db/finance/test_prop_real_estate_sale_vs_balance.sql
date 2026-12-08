-- tests/db/finance/test_prop_real_estate_sale_vs_balance.sql
-- Eigenschafts-Test des Immobilien-Verkaufs gegen Kontostand und Vermoegen.
--   S1 fn_sell_real_estate: das Konto waechst um den Preis, die Immobilie verlaesst das Vermoegen, in Summe aendert es
--      sich um Preis minus alten Wert; die offenen Kredite der Rueckgabe sind die Restschuld der Uebersicht
--   S2 Storno der Verkaufsbuchung: Kontostand wie vorher, die Immobilie steht wieder mit dem Verkaufspreis im Vermoegen
-- Preis ueber, unter und gleich dem Wert, mit und ohne Kredit. Jeder Durchlauf im eigenen Savepoint. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.nw(p_bucket text) RETURNS numeric LANGUAGE sql AS $f$
  SELECT COALESCE(round(sum(value_eur), 2), 0) FROM finance.networth_items WHERE p_bucket IS NULL OR bucket = p_bucket;
$f$;

DO $$
DECLARE
  v_r JSONB; v_loan JSONB; v_id INT; v_acct INT; v_debit INT; v_val NUMERIC := 231800; v_price NUMERIC; v_with_loan BOOLEAN;
  v_bal NUMERIC; v_re NUMERIC; v_all NUMERIC; v_debt NUMERIC; v_row RECORD; v_n INT := 0;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__prop_sale_acct__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_debit := (finance.fn_create_account('{"name":"__prop_sale_debit__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;

  FOREACH v_price IN ARRAY ARRAY[274350, 231800, 198600]::numeric[] LOOP
    FOREACH v_with_loan IN ARRAY ARRAY[false, true] LOOP
      BEGIN
        v_id := (finance.fn_create_real_estate(jsonb_build_object('name','__prop_sale_re__','current_value',v_val::text))->>'real_estate_id')::int;
        IF v_with_loan THEN
          v_loan := finance.fn_create_loan(jsonb_build_object('name','__prop_sale_loan__','lender','Probebank','original_amount','86400',
            'current_balance','86400','disbursement_date',core.fn_today()::text,'interest_rate','3.1','monthly_annuity','520',
            'schedule_day_of_month','1','first_payment_date',core.fn_today()::text,'debit_account_id',v_debit,'real_estate_id',v_id));
          IF NOT (v_loan->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL setup Kredit: %', v_loan; END IF;
        END IF;
        v_bal := finance.fn_get_balance(v_acct); v_re := pg_temp.nw('real_estate'); v_all := pg_temp.nw(NULL);
        SELECT -associated_debt INTO v_debt FROM finance.real_estate_overview WHERE id = v_id;

        v_r := finance.fn_sell_real_estate(jsonb_build_object('real_estate_name','__prop_sale_re__','proceeds_account_id',v_acct,
          'sale_price',v_price::text));
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL S1 [% %]: %', v_price, v_with_loan, v_r; END IF;
        IF finance.fn_get_balance(v_acct) <> v_bal + v_price THEN
          RAISE EXCEPTION 'FAIL S1 [% %]: Konto % statt %', v_price, v_with_loan, finance.fn_get_balance(v_acct), v_bal + v_price; END IF;
        IF pg_temp.nw('real_estate') <> v_re - v_val OR pg_temp.nw(NULL) <> v_all + v_price - v_val THEN
          RAISE EXCEPTION 'FAIL S1 [% %]: Vermoegen % / %', v_price, v_with_loan, pg_temp.nw('real_estate'), pg_temp.nw(NULL); END IF;
        SELECT status::text AS status, current_value, value_updated_at INTO v_row FROM finance.real_estate_overview WHERE id = v_id;
        IF v_row.status <> 'sold' OR v_row.current_value <> v_price
           OR v_row.value_updated_at::text IS DISTINCT FROM v_r->'effective'->>'sale_date' THEN
          RAISE EXCEPTION 'FAIL S1 [% %]: Uebersicht %', v_price, v_with_loan, row_to_json(v_row); END IF;
        IF COALESCE((SELECT sum((l->>'remaining_debt')::numeric) FROM jsonb_array_elements(v_r->'linked_loans') l), 0) <> v_debt
           OR (v_r->>'linked_loan_count')::int <> v_with_loan::int THEN
          RAISE EXCEPTION 'FAIL S1 [% %]: Kredite % statt Restschuld %', v_price, v_with_loan, v_r->'linked_loans', v_debt; END IF;
        IF EXISTS (SELECT 1 FROM finance.maintenance_reserve_status WHERE real_estate_id = v_id) THEN
          RAISE EXCEPTION 'FAIL S1 [% %]: verkaufte Immobilie ohne Ruecklage bleibt in der Empfehlung', v_price, v_with_loan; END IF;

        v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id',(v_r->>'proceeds_tx_id')::int));
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL S2 [% %]: %', v_price, v_with_loan, v_r; END IF;
        IF finance.fn_get_balance(v_acct) <> v_bal OR pg_temp.nw('real_estate') <> v_re - v_val + v_price
           OR pg_temp.nw(NULL) <> v_all - v_val + v_price
           OR (SELECT status::text FROM finance.real_estate_overview WHERE id = v_id) <> 'active' THEN
          RAISE EXCEPTION 'FAIL S2 [% %]: Konto % Vermoegen %', v_price, v_with_loan, finance.fn_get_balance(v_acct), pg_temp.nw(NULL); END IF;
        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;

  RAISE NOTICE 'PASS prop real estate sale vs balance [% Verkaeufe]', v_n;
END $$;

ROLLBACK;
