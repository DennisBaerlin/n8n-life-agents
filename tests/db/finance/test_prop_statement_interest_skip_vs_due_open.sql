-- tests/db/finance/test_prop_statement_interest_skip_vs_due_open.sql
-- Eigenschafts-Test: ein Zins-Vorkommen ueberspringen (fn_skip_interest_occurrence) gegen die Zins-Vorschau.
--   S1 danach sind genau die Perioden bis einschliesslich der uebersprungenen nicht mehr offen; die spaeteren behalten
--      Beginn, Ende und Betrag (ersatzlos, kein Nachholen), Saldo und das zweite Konto bleiben unveraendert
--   S2 ein zweiter Aufruf aendert nichts
-- Jede offene Periode je Kadenz in einem eigenen Savepoint. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.open_sig(p_acct int, p_after date DEFAULT NULL) RETURNS text LANGUAGE sql AS $f$
  SELECT COALESCE(string_agg(d.period_start || '..' || d.period_end || '=' || finance.fn_interest_amount_due(p_acct, d.period_end), '|'
                             ORDER BY d.period_end), '')
    FROM finance.fn_interest_due_open(current_date) d
   WHERE d.account_id = p_acct AND (p_after IS NULL OR d.period_end > p_after);
$f$;

DO $$
DECLARE
  t date := current_date;
  v_a int; v_b int; v_res jsonb; r record; o record; v_expect text; v_other text; v_bal numeric; v_sig text; v_n int := 0;
BEGIN
  FOR r IN SELECT * FROM (VALUES (1.35, 'month', 1, -1), (2.15, 'month', 1, 11), (0.85, 'week', 2, NULL::int)) x(rate, unit, intv, dom) LOOP
    BEGIN
      v_a := (finance.fn_create_account('{"name":"__prop_isk_a__","account_type":"cash"}'::jsonb)->>'account_id')::int;
      v_b := (finance.fn_create_account('{"name":"__prop_isk_b__","account_type":"cash"}'::jsonb)->>'account_id')::int;
      INSERT INTO finance.transactions (account_id, amount, transaction_date, category)
      VALUES (v_a, 7420.00, t - 200, 'other'), (v_b, 2130.00, t - 200, 'other');
      FOREACH v_res IN ARRAY ARRAY[to_jsonb(v_a), to_jsonb(v_b)] LOOP
        v_res := finance.fn_set_account_interest(jsonb_build_object('account_id', (v_res #>> '{}')::int, 'annual_rate', r.rate,
                   'schedule_unit', r.unit, 'schedule_interval', r.intv, 'schedule_day_of_month', r.dom, 'valid_from', t - 150));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup %: %', r, v_res; END IF;
      END LOOP;
      IF (SELECT count(*) FROM finance.fn_interest_due_open(t) d WHERE d.account_id = v_a) < 2 THEN
        RAISE EXCEPTION 'FAIL setup %: weniger als zwei offene Perioden', r; END IF;
      v_other := pg_temp.open_sig(v_b);
      v_bal := finance.fn_get_balance(v_a);

      FOR o IN SELECT d.period_end FROM finance.fn_interest_due_open(t) d WHERE d.account_id = v_a ORDER BY d.period_end LOOP
        BEGIN
          v_expect := pg_temp.open_sig(v_a, o.period_end);
          v_res := finance.fn_skip_interest_occurrence(jsonb_build_object('account_id', v_a, 'period_end', o.period_end));
          v_sig := pg_temp.open_sig(v_a);
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_sig IS DISTINCT FROM v_expect THEN
            RAISE EXCEPTION 'FAIL S1 % bis %: [%] statt [%]', r, o.period_end, v_sig, v_expect; END IF;
          IF pg_temp.open_sig(v_b) IS DISTINCT FROM v_other OR finance.fn_get_balance(v_a) IS DISTINCT FROM v_bal THEN
            RAISE EXCEPTION 'FAIL S1 % bis %: zweites Konto oder Saldo veraendert', r, o.period_end; END IF;
          v_res := finance.fn_skip_interest_occurrence(jsonb_build_object('account_id', v_a, 'period_end', o.period_end));
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.open_sig(v_a) IS DISTINCT FROM v_expect
             OR (SELECT count(*) FROM finance.interest_skips WHERE account_id = v_a) <> 1 THEN
            RAISE EXCEPTION 'FAIL S2 % bis %: zweiter Aufruf wirkt', r, o.period_end; END IF;
          v_n := v_n + 1;
          RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
        EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
        END;
      END LOOP;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;
  IF v_n < 6 THEN RAISE EXCEPTION 'FAIL: nur % Perioden geprueft', v_n; END IF;
  RAISE NOTICE 'PASS prop statement interest skip vs due open [% uebersprungene Perioden, S1-S2]', v_n;
END $$;

ROLLBACK;
