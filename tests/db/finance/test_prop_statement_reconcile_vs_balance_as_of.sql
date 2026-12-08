-- tests/db/finance/test_prop_statement_reconcile_vs_balance_as_of.sql
-- Eigenschafts-Test: Saldo-Abgleich (fn_reconcile_account) gegen Saldo zum Stichtag und offene Vorkommen.
--   R1 danach ist der Saldo zum Stichtag der (gerundete) bestaetigte Betrag, Differenz = bestaetigt - vorher, Buchungen
--      nach dem Stichtag bleiben erhalten, frueher liegende Salden unveraendert
--   R2 uebersprungen wird genau, was fn_reconcile_open_due davor nannte; diese Termine sind danach nicht mehr offen,
--      alle anderen unveraendert
--   R3 derselbe Abgleich ein zweites Mal schreibt nichts
-- Stichtage x Abweichungen in Schleifen. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.due(p_acct int) RETURNS text[] LANGUAGE sql AS $f$
  SELECT COALESCE(array_agg(x ORDER BY x), '{}') FROM (
    SELECT 'r:' || d.recurring_payment_id || ':' || d.due_date AS x
      FROM finance.fn_recurring_due_open(current_date - 90, current_date + 40) d
      JOIN finance.recurring_payments r ON r.id = d.recurring_payment_id
     WHERE r.account_id = p_acct OR r.target_account_id = p_acct
    UNION ALL
    SELECT 'i:' || d.period_end FROM finance.fn_interest_due_open(current_date) d WHERE d.account_id = p_acct) q;
$f$;

DO $$
DECLARE
  t date := current_date;
  v_a int; v_src int; v_res jsonb; v_d date; v_delta numeric; v_conf numeric; v_before numeric; v_total numeric;
  v_early numeric; v_pre text[]; v_post text[]; v_skip text[]; v_named text[]; v_n int := 0; v_txn int; v_skipped_total int := 0;
BEGIN
  FOREACH v_d IN ARRAY ARRAY[t, t - 4, t - 17, t - 48] LOOP
    FOREACH v_delta IN ARRAY ARRAY[0, 36.45, -128.7, 0.005]::numeric[] LOOP
      BEGIN
        v_a := (finance.fn_create_account('{"name":"__prop_rec_a__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
        v_src := (finance.fn_create_account('{"name":"__prop_rec_b__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category)
        VALUES (v_a, 3187.40, t - 80, 'other'), (v_a, -212.30, t - 30, 'other'), (v_a, 64.90, t - 10, 'other'), (v_a, -19.55, t - 1, 'other');
        PERFORM finance.fn_add_recurring_payment(v_a, -53.10, 'Beispiel-Verein', 1::smallint, 'week'::finance.schedule_unit, NULL,
                  t - 75, t - 75, NULL, NULL, NULL);
        PERFORM finance.fn_add_recurring_payment(v_a, 420.00, 'Beispiel-Eingang', 1::smallint, 'month'::finance.schedule_unit, 8::smallint,
                  t - 75, t - 75, NULL, NULL, NULL);
        UPDATE finance.recurring_payments SET target_account_id = v_a
         WHERE id = finance.fn_add_recurring_payment(v_src, -75.00, 'Beispiel-Uebertrag', 1::smallint, 'month'::finance.schedule_unit, 19::smallint,
                      t - 75, t - 75, NULL, NULL, NULL);
        v_res := finance.fn_set_account_interest(jsonb_build_object('account_id', v_a, 'annual_rate', 1.35, 'schedule_unit', 'month',
                   'schedule_interval', 1, 'schedule_day_of_month', -1, 'valid_from', t - 85));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup Zins: %', v_res; END IF;

        v_before := finance.fn_get_balance_as_of(v_a, v_d);
        v_total := finance.fn_get_balance(v_a);
        v_early := finance.fn_get_balance_as_of(v_a, v_d - 1);
        v_pre := pg_temp.due(v_a);
        SELECT COALESCE(array_agg(CASE WHEN o.recurring_payment_id IS NOT NULL THEN 'r:' || o.recurring_payment_id || ':' || o.due_date
                                       ELSE 'i:' || o.interest_period_end END ORDER BY 1), '{}')
          INTO v_named FROM finance.fn_reconcile_open_due(v_a, v_d) o;
        v_conf := v_before + v_delta;
        v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', v_conf, 'reconciliation_date', v_d::text));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL R1 [% %]: %', v_d, v_delta, v_res; END IF;

        -- R1
        IF finance.fn_get_balance_as_of(v_a, v_d) IS DISTINCT FROM round(v_conf, 2)
           OR (v_res->>'confirmed_balance')::numeric IS DISTINCT FROM round(v_conf, 2)
           OR (v_res->>'db_balance_before')::numeric IS DISTINCT FROM v_before
           OR (v_res->>'difference')::numeric IS DISTINCT FROM round(v_conf, 2) - v_before
           OR finance.fn_get_balance(v_a) IS DISTINCT FROM round(v_conf, 2) + (v_total - v_before)
           OR (v_res->>'balance_after')::numeric IS DISTINCT FROM finance.fn_get_balance(v_a)
           OR finance.fn_get_balance_as_of(v_a, v_d - 1) IS DISTINCT FROM v_early THEN
          RAISE EXCEPTION 'FAIL R1 [Stichtag % Abweichung %]: % (vorher %, gesamt %)', v_d, v_delta, v_res, v_before, v_total; END IF;
        -- R2
        SELECT COALESCE(array_agg(CASE WHEN e ? 'recurring_payment_id' THEN 'r:' || (e->>'recurring_payment_id') || ':' || (e->>'due_date')
                                       ELSE 'i:' || (e->>'interest_period_end') END ORDER BY 1), '{}')
          INTO v_skip FROM jsonb_array_elements(v_res->'skipped') e;
        IF v_skip IS DISTINCT FROM v_named OR (v_res->>'skipped_occurrences')::int IS DISTINCT FROM cardinality(v_named) THEN
          RAISE EXCEPTION 'FAIL R2 [%]: uebersprungen % statt genannt %', v_d, v_skip, v_named; END IF;
        v_post := pg_temp.due(v_a);
        IF v_post && v_skip THEN RAISE EXCEPTION 'FAIL R2 [%]: uebersprungene noch offen %', v_d, v_post; END IF;
        -- Zinsperioden vor der juengsten uebersprungenen fallen mit weg (nie hinter die juengste erledigte Periode)
        IF EXISTS (SELECT 1 FROM unnest(v_pre) x WHERE x LIKE 'r:%' AND x <> ALL (v_skip) AND x <> ALL (v_post))
           OR EXISTS (SELECT 1 FROM unnest(v_post) x WHERE x <> ALL (v_pre)) THEN
          RAISE EXCEPTION 'FAIL R2 [%]: andere offene Termine veraendert: % -> %', v_d, v_pre, v_post; END IF;
        v_skipped_total := v_skipped_total + cardinality(v_skip);
        -- R3
        SELECT count(*) INTO v_txn FROM finance.transactions WHERE account_id = v_a;
        v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', v_conf, 'reconciliation_date', v_d::text));
        IF (v_res->>'difference')::numeric IS DISTINCT FROM 0 OR v_res->>'reconciliation_tx_id' IS NOT NULL
           OR (v_res->>'skipped_occurrences')::int IS DISTINCT FROM 0
           OR (SELECT count(*) FROM finance.transactions WHERE account_id = v_a) IS DISTINCT FROM v_txn THEN
          RAISE EXCEPTION 'FAIL R3 [% %]: %', v_d, v_delta, v_res; END IF;
        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;
  IF v_n <> 16 OR v_skipped_total = 0 THEN RAISE EXCEPTION 'FAIL: % Varianten, % uebersprungene Vorkommen', v_n, v_skipped_total; END IF;
  RAISE NOTICE 'PASS prop statement reconcile vs balance as of [% Varianten, R1-R3]', v_n;
END $$;

ROLLBACK;
