-- tests/db/finance/test_fn_list_card_loans.sql
-- finance.fn_list_card_loans(p) + finance.fn_loan_fixed_rate_warn(d) — Liste „Kredite“ (Listen-Karte v1, §3.13).
--   0) fn_loan_fixed_rate_warn: [heute, heute + finance.fixed_rate_warn_months) -> true; genau die Grenze, vorbei, NULL -> false.
--   1) ausstehende Kredite (fn_loan_is_outstanding); Gruppen loans · paused · kids (Kreditnehmer role child); abgeloest fehlt.
--   2) Zeile: Zeichen des Kreditkontos, Wert = Restschuld positiv in Kontowaehrung; Marke „Bindung endet“ im Warnfenster;
--      Einzelheiten Bank, Rate, Zins.
--   3) Note „zusammen {sum} Restschuld (ohne Kinder)“ = Summe abs(current_remaining_debt_eur) ohne Kinder.
--   4) Kind -> forbidden.
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
\ir ../../util/util_app_household.sql
DO $$
DECLARE
  t date := CURRENT_DATE;
  v_owner text := (SELECT id FROM pg_temp.app_fx WHERE key = 'p_owner');
  v_giro int := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'acc_giro_jonas');
  v_home int := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'loan_home');
  v_kit  int := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'loan_kitchen');
  v_m int := COALESCE(NULLIF(core.fn_config_get('finance', 'finance', 'fixed_rate_warn_months'), '')::int, 12);
  v_kid int; v_old int; r jsonb; g jsonb; v_row jsonb; v_sum numeric;
BEGIN
  IF NOT finance.fn_loan_fixed_rate_warn(t) OR NOT finance.fn_loan_fixed_rate_warn((t + make_interval(months => v_m))::date - 1)
     OR finance.fn_loan_fixed_rate_warn((t + make_interval(months => v_m))::date) OR finance.fn_loan_fixed_rate_warn(t - 1)
     OR finance.fn_loan_fixed_rate_warn(NULL) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [0] Warnfenster';
  END IF;
  RAISE NOTICE 'PASS [0] Warnfenster';

  v_kid := (finance.fn_create_loan(jsonb_build_object('name', '__lcl_kind__', 'lender', 'Beispielbank', 'borrower_person_id',
             (SELECT id FROM pg_temp.app_fx WHERE key = 'p_lea'), 'current_balance', 500, 'interest_rate', 0, 'monthly_annuity', 50,
             'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  v_old := (finance.fn_create_loan(jsonb_build_object('name', '__lcl_alt__', 'lender', 'Beispielbank', 'current_balance', 100,
             'interest_rate', 1, 'monthly_annuity', 50, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  UPDATE finance.loans SET status = 'paid_off' WHERE id = v_old;
  UPDATE finance.loans SET status = 'paused' WHERE id = v_kit;

  r := finance.fn_list_card_loans(jsonb_build_object('person_id', v_owner));
  IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [0] %', r; END IF;
  IF (SELECT string_agg(x->>'key', ',' ORDER BY o) FROM jsonb_array_elements(r->'card'->'groups') WITH ORDINALITY AS a(x, o))
     IS DISTINCT FROM 'loans,paused,kids' THEN RAISE EXCEPTION 'FAIL [1] Gruppen: %', r->'card'->'groups'; END IF;
  IF r::text LIKE '%__lcl_alt__%' THEN RAISE EXCEPTION 'FAIL [1] abgeloester Kredit gezeigt'; END IF;
  SELECT gg INTO g FROM jsonb_array_elements(r->'card'->'groups') gg WHERE gg->>'key' = 'paused';
  IF g->'rows'->0->>'name' IS DISTINCT FROM (SELECT name FROM finance.loans WHERE id = v_kit) THEN RAISE EXCEPTION 'FAIL [1] paused: %', g; END IF;
  SELECT gg INTO g FROM jsonb_array_elements(r->'card'->'groups') gg WHERE gg->>'key' = 'kids';
  IF g->'rows'->0->>'name' IS DISTINCT FROM '__lcl_kind__' THEN RAISE EXCEPTION 'FAIL [1] kids: %', g; END IF;
  RAISE NOTICE 'PASS [1] Gruppen';

  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') gg, jsonb_array_elements(gg->'rows') x
   WHERE x->>'name' = (SELECT name FROM finance.loans WHERE id = v_home);
  IF (v_row->'value'->>'value')::numeric IS DISTINCT FROM (SELECT abs(current_remaining_debt) FROM finance.loan_overview WHERE id = v_home)
     OR v_row->>'symbol' IS DISTINCT FROM (SELECT finance.fn_account_emoji(a.emoji, a.account_type) FROM finance.loans l
                                             JOIN finance.accounts a ON a.id = l.loan_account_id WHERE l.id = v_home)
     OR v_row->'flag'->'text'->>'value' IS DISTINCT FROM 'finance.list.flag.fixed_rate_ends'
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_row->'detail') d WHERE d->>'value' = 'finance.list.detail.rate') THEN
    RAISE EXCEPTION 'FAIL [2] Zeile: %', v_row;
  END IF;
  RAISE NOTICE 'PASS [2] Zeile';

  SELECT sum(abs(lo.current_remaining_debt_eur)) INTO v_sum FROM finance.loan_overview lo
    LEFT JOIN core.fn_household_persons() hp ON hp.person_id = lo.borrower_person_id
   WHERE finance.fn_loan_is_outstanding(lo.status) AND hp.role IS DISTINCT FROM 'child';
  IF (r->'card'->'headline_note'->'params'->'note'->'params'->'sum'->>'value')::numeric IS DISTINCT FROM v_sum THEN
    RAISE EXCEPTION 'FAIL [3] Note % (erwartet %)', r->'card'->'headline_note', v_sum;
  END IF;
  RAISE NOTICE 'PASS [3] Note';

  IF finance.fn_list_card_loans(jsonb_build_object('person_id', (SELECT id FROM pg_temp.app_fx WHERE key = 'p_lea')))->>'code' IS DISTINCT FROM 'forbidden' THEN
    RAISE EXCEPTION 'FAIL [4] Kind';
  END IF;
  RAISE NOTICE 'PASS [4] Rolle';
END $$;
ROLLBACK;
