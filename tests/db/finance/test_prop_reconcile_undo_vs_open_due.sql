-- tests/db/finance/test_prop_reconcile_undo_vs_open_due.sql
-- Eigenschafts-Test: Chat-Abgleich zuruecknehmen (fn_void_bank_statement, Skips ueber fn_reconciliation_release_skips)
-- gegen die lesende Seite der offenen Termine (fn_reconcile_open_due, Zahlungen und Zinsen).
--   R1 Zahl wieder offen = Zuwachs der offenen Termine: der Rueckgabewert von fn_reconciliation_release_skips ist genau
--      die Zahl der Termine, die fn_reconcile_open_due danach mehr liefert
--   R2 Ruecknahme(Abgleich(x)) = x je Konto: Abgleichsstand, Saldo und offene Termine wie vorher, in beiden
--      Reihenfolgen der Ruecknahme (mit Uebergabe des Transfer-Skips an das andere Konto und ohne)
-- Varianten: anderes Konto abgeglichen x Zinskonto x Differenz x Reihenfolge der Ruecknahme. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.snap(p_acct int, p_date date) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'balance', finance.fn_get_balance(p_acct),
    'reconciled', (SELECT jsonb_build_array(last_reconciled_at, last_reconciled_balance) FROM finance.accounts WHERE id = p_acct),
    'open', (SELECT COALESCE(jsonb_agg(jsonb_build_array(o.recurring_payment_id, o.due_date, o.interest_period_end)
                                       ORDER BY o.recurring_payment_id, o.due_date, o.interest_period_end), '[]'::jsonb)
             FROM finance.fn_reconcile_open_due(p_acct, p_date) o));
$f$;

CREATE FUNCTION pg_temp.n_open(p_acct int, p_date date) RETURNS int LANGUAGE sql AS $f$
  SELECT count(*)::int FROM finance.fn_reconcile_open_due(p_acct, p_date);
$f$;

DO $$
DECLARE
  d0 DATE := core.fn_today() - 100;
  dr DATE := core.fn_today() - 1;
  r RECORD; v_a INT; v_b INT; v_tr INT; v_res JSONB; v_ra JSONB; v_s0a JSONB; v_s0b JSONB;
  v_before INT; v_n INT; v_cases INT := 0;
BEGIN
  FOR r IN SELECT * FROM (VALUES (false), (true)) p(partner), (VALUES (false), (true)) z(interest),
                         (VALUES (0), (-20)) d(diff), (VALUES (true), (false)) o(a_first)
           WHERE partner OR a_first LOOP
    BEGIN
      v_a := (finance.fn_create_account(jsonb_build_object('name', '__t_pru_ziel__', 'account_type', 'cash',
                'opening_balance', '600', 'opening_balance_date', d0::text)
                || CASE WHEN r.interest THEN jsonb_build_object('interest_rate', 2, 'interest_credit_unit', 'month',
                          'interest_credit_day_of_month', -1, 'interest_valid_from', d0::text) ELSE '{}'::jsonb END)
              ->>'account_id')::int;
      v_b := (finance.fn_create_account(jsonb_build_object('name', '__t_pru_quelle__', 'account_type', 'cash',
                'opening_balance', '900', 'opening_balance_date', d0::text))->>'account_id')::int;
      PERFORM finance.fn_add_recurring_payment(v_a, -12, 'Abo Test', 1::smallint, 'month'::finance.schedule_unit, 5::smallint,
                d0, d0, NULL, NULL, NULL);
      v_tr := finance.fn_add_recurring_payment(v_b, -30, 'Umbuchung Test', 1::smallint, 'month'::finance.schedule_unit, 3::smallint,
                d0, d0, NULL, NULL, NULL);
      UPDATE finance.recurring_payments SET target_account_id = v_a WHERE id = v_tr;
      v_s0a := pg_temp.snap(v_a, dr);
      v_s0b := pg_temp.snap(v_b, dr);

      v_ra := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a,
                'confirmed_balance', finance.fn_get_balance_as_of(v_a, dr) + r.diff, 'reconciliation_date', dr::text));
      IF (v_ra->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(v_ra->'skipped') < 2 THEN
        RAISE EXCEPTION 'FAIL setup Abgleich A %: %', r, v_ra; END IF;
      IF r.partner THEN
        v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_b,
                  'confirmed_balance', finance.fn_get_balance_as_of(v_b, dr), 'reconciliation_date', dr::text));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup Abgleich B %: %', r, v_res; END IF;
      END IF;

      -- R1 (in eigenem Block zurueckgerollt, damit R2 vom selben Stand startet)
      BEGIN
        v_before := pg_temp.n_open(v_a, dr);
        v_n := finance.fn_reconciliation_release_skips(v_a, v_ra->'skipped');
        IF v_n IS DISTINCT FROM pg_temp.n_open(v_a, dr) - v_before THEN
          RAISE EXCEPTION 'FAIL R1 %: Rueckgabe % statt % neu offener Termine', r, v_n, pg_temp.n_open(v_a, dr) - v_before; END IF;
        RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback R1';
      EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL;
      END;

      -- R2
      IF r.a_first THEN
        v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL R2 A %: %', r, v_res; END IF;
      END IF;
      IF r.partner THEN
        v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_b));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL R2 B %: %', r, v_res; END IF;
      END IF;
      IF NOT r.a_first THEN
        v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL R2 A %: %', r, v_res; END IF;
      END IF;
      IF pg_temp.snap(v_a, dr) IS DISTINCT FROM v_s0a OR pg_temp.snap(v_b, dr) IS DISTINCT FROM v_s0b THEN
        RAISE EXCEPTION 'FAIL R2 %: A % statt %, B % statt %', r, pg_temp.snap(v_a, dr), v_s0a, pg_temp.snap(v_b, dr), v_s0b; END IF;
      v_cases := v_cases + 1;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;
  IF v_cases <> 12 THEN RAISE EXCEPTION 'FAIL: % statt 12 Varianten gelaufen', v_cases; END IF;
  RAISE NOTICE 'PASS prop Abgleich zuruecknehmen vs offene Termine [% Varianten, R1-R2]', v_cases;
END $$;

ROLLBACK;
