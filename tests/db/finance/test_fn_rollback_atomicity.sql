-- tests/db/finance/test_fn_rollback_atomicity.sql
-- Testet atomare Rollback-Semantik: bei Fehler in fn_* darf kein Partial-State übrig bleiben.
-- Nutzt innere BEGIN/EXCEPTION-Blöcke (PL/pgSQL-Savepoints) um erwartete Fehler zu catchen,
-- ohne die äußere Transaktion abzubrechen.
BEGIN;

DO $$
DECLARE
  v_result       JSONB;
  v_debit_id     INT;
  v_loan_name    TEXT := '__test_loan_atomic__';
  v_count_before INT;
  v_count_after  INT;
  -- Der Fehlschlag wird außerhalb des fangenden Blocks geprüft: Ein RAISE darin fiele in denselben Handler.
  v_raised       BOOLEAN := false;
BEGIN

  -- Voraussetzung: ein gültiges Debit-Konto (für spätere positive Tests)
  SELECT finance.fn_create_account(
    '{"name":"__test_atomic_debit__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_debit_id := (v_result->>'account_id')::int;

  -- TEST 1: fn_create_loan mit ungültigem debit_account_id (FK-Verletzung)
  -- Erwartet: EXCEPTION → kein Loan-Konto angelegt (atomarer Rollback)
  SELECT COUNT(*) INTO v_count_before
  FROM finance.accounts WHERE name = 'Kredit ' || v_loan_name;

  BEGIN  -- innerer Block: Savepoint + Exception-Handler
    SELECT finance.fn_create_loan(
      jsonb_build_object(
        'name',                      v_loan_name,
        'lender',                    'TestBank',
        'original_amount',           '100000',
        'disbursement_date',         (CURRENT_DATE - 30)::text,
        'interest_rate',             '3.0',
        'interest_rate_fixed_until', '2034-01-01',
        'monthly_annuity',           '500',
        'first_payment_date',        finance.fn_schedule_first_occurrence(CURRENT_DATE, 1::smallint, 'month', 1::smallint, NULL)::text,
        'schedule_day_of_month',      '1',
        'debit_account_id',          999999   -- nicht existent → FK-Verletzung → Rollback
      )
    ) INTO v_result;
  EXCEPTION WHEN OTHERS THEN
    v_raised := true;  -- Savepoint rollt Partial-Inserts zurück
  END;
  IF NOT v_raised THEN
    RAISE EXCEPTION 'FAIL atomicity [1]: fn_create_loan hätte FK-Exception werfen sollen, got %', v_result;
  END IF;

  SELECT COUNT(*) INTO v_count_after
  FROM finance.accounts WHERE name = 'Kredit ' || v_loan_name;

  IF v_count_after <> v_count_before THEN
    RAISE EXCEPTION 'FAIL atomicity [1]: Partial-Data übrig geblieben! count vor=%, nach=%',
      v_count_before, v_count_after;
  END IF;

  RAISE NOTICE 'PASS fn_rollback_atomicity [1 FK-Verletzung]: kein Partial-State (count=% unverändert)', v_count_after;

  -- TEST 2: fn_book_transaction mit ungültiger direction → Ablehnung als Daten ({ok:false}), kein Write
  SELECT finance.fn_create_account(
    '{"name":"__test_atomic_acct__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  DECLARE
    v_acct_id INT := (v_result->>'account_id')::int;
    v_tx_count_before INT;
    v_tx_count_after  INT;
  BEGIN
    SELECT COUNT(*) INTO v_tx_count_before
    FROM finance.transactions WHERE account_id = v_acct_id;

    SELECT finance.fn_book_transaction(
      jsonb_build_object(
        'account_id',       v_acct_id,
        'amount',           '100',
        'direction',        'invalid_direction',
        'transaction_date', CURRENT_DATE::text
      )
    ) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL atomicity [2]: fn_book_transaction hätte ablehnen sollen, got %', v_result;
    END IF;

    SELECT COUNT(*) INTO v_tx_count_after
    FROM finance.transactions WHERE account_id = v_acct_id;

    IF v_tx_count_after <> v_tx_count_before THEN
      RAISE EXCEPTION 'FAIL atomicity [2]: Txn wurde trotz Fehler angelegt (vor=%, nach=%)',
        v_tx_count_before, v_tx_count_after;
    END IF;

    RAISE NOTICE 'PASS fn_rollback_atomicity [2 ungültige direction]: kein Txn angelegt';
  END;

END $$;

ROLLBACK;
