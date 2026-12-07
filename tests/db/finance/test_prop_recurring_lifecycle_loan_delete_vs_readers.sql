-- tests/db/finance/test_prop_recurring_lifecycle_loan_delete_vs_readers.sql
-- Eigenschafts-Test finance.fn_delete_loan: Kredit anlegen und loeschen heben sich fuer jede Lese-Seite auf.
--   R1 je Variante (frisch mit Auszahlung, laufend, ohne Rate, Raten-Kette nach Ratenaenderung): Kontoliste, Vermoegen,
--      Kreditsummen, Monatssummen, Faelligkeiten und die Zeilenzahlen sind exakt wie vor dem Anlegen
--   R2 mit gebuchter Rate: abgelehnt, kein Leser sieht eine Aenderung
-- Namen und Betraege erfunden, Daten relativ zu heute.
BEGIN;

CREATE FUNCTION pg_temp.world() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'accounts', (SELECT jsonb_agg(to_jsonb(o) - 'balance_updated_at' ORDER BY o.id) FROM finance.account_overview o),
    'networth', (SELECT jsonb_agg(to_jsonb(n) ORDER BY n.item_kind, n.item_id, n.asset_class) FROM finance.networth_items n),
    'loans', (SELECT to_jsonb(s) FROM finance.loan_summary s),
    'cashflow', (SELECT to_jsonb(c) FROM finance.monthly_cashflow_summary c),
    'due', (SELECT jsonb_agg(to_jsonb(d) ORDER BY d.recurring_payment_id, d.due_date)
              FROM finance.fn_recurring_due_open(current_date - 60, current_date + 200) d),
    'counts', jsonb_build_array((SELECT count(*) FROM finance.loans), (SELECT count(*) FROM finance.transactions),
              (SELECT count(*) FROM finance.recurring_payments), (SELECT count(*) FROM finance.accounts),
              (SELECT count(*) FROM finance.account_balances)));
$f$;

DO $$
DECLARE
  v_debit INT; v_r JSONB; v_before JSONB; v_case RECORD; v_loan INT; v_acc INT; v_n INT := 0; v_split BOOLEAN := FALSE;
BEGIN
  v_debit := (finance.fn_create_account('{"name":"Propkredit Giro","account_type":"cash","opening_balance":1486.92}'::jsonb)->>'account_id')::int;
  -- ein zweiter Kredit bleibt stehen, damit die Summen nicht nur gegen leer verglichen werden
  PERFORM finance.fn_create_loan(jsonb_build_object('name','Propkredit Bestand','lender','Beispielbank','current_balance','7315',
    'interest_rate','2.85','monthly_annuity','164.70','first_payment_date', current_date + 12, 'debit_account_id', v_debit));

  FOR v_case IN SELECT * FROM (VALUES
      ('Propkredit Frisch', jsonb_build_object('original_amount','4380','disbursement_date', current_date,
         'disbursement_account_id', v_debit, 'monthly_annuity','127.30','first_payment_date', current_date + 20), false),
      ('Propkredit Laufend', jsonb_build_object('original_amount','9150','current_balance','5240',
         'monthly_annuity','212.60','first_payment_date', current_date + 4), false),
      ('Propkredit Ruhend', jsonb_build_object('current_balance','1895'), false),
      ('Propkredit Kette', jsonb_build_object('current_balance','6470','monthly_annuity','143.20',
         'first_payment_date', current_date + 6), true)) c(name, extra, change_rate)
  LOOP
    v_before := pg_temp.world();
    v_r := finance.fn_create_loan(jsonb_build_object('name', v_case.name, 'lender', 'Musterkasse', 'interest_rate', '3.65',
             'debit_account_id', v_debit) || v_case.extra);
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R1 setup [%]: %', v_case.name, v_r; END IF;
    v_loan := (v_r->>'loan_id')::int;
    v_acc := (v_r->>'loan_account_id')::int;
    IF v_case.change_rate THEN
      v_r := finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'monthly_annuity', '171.90',
               'effective_from', ((current_date + 6) + interval '2 months')::date));
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R1 setup Ratenaenderung: %', v_r; END IF;
      v_split := (v_r->>'split')::boolean;
    END IF;
    IF pg_temp.world() = v_before THEN RAISE EXCEPTION 'FAIL R1 [%]: fuer keinen Leser sichtbar', v_case.name; END IF;

    v_r := finance.fn_delete_loan(jsonb_build_object('loan_name', v_case.name));
    IF NOT (v_r->>'ok')::boolean OR (v_r->>'loan_id')::int <> v_loan OR (v_r->>'loan_account_id')::int <> v_acc THEN
      RAISE EXCEPTION 'FAIL R1 delete [%]: %', v_case.name, v_r; END IF;
    IF pg_temp.world() IS DISTINCT FROM v_before THEN
      RAISE EXCEPTION 'FAIL R1 [%]: nach dem Loeschen % statt %', v_case.name, pg_temp.world(), v_before; END IF;
    v_n := v_n + 1;
  END LOOP;
  IF NOT v_split THEN RAISE EXCEPTION 'FAIL R1 [Kette]: die Ratenaenderung hat keine Kette gebildet'; END IF;

  -- R2
  v_r := finance.fn_create_loan(jsonb_build_object('name','Propkredit Bedient','lender','Musterkasse','current_balance','3525',
           'interest_rate','3.65','monthly_annuity','98.10','first_payment_date', current_date, 'debit_account_id', v_debit));
  IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R2 setup: %', v_r; END IF;
  v_r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_r->'loan_id', 'loan_account_id', v_r->'loan_account_id',
           'debit_account_id', v_debit, 'payment_amount', '98.10', 'payment_date', current_date));
  IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R2 setup Rate: %', v_r; END IF;
  v_before := pg_temp.world();
  v_r := finance.fn_delete_loan('{"loan_name":"Propkredit Bedient"}'::jsonb);
  IF (v_r->>'ok')::boolean OR pg_temp.world() IS DISTINCT FROM v_before THEN
    RAISE EXCEPTION 'FAIL R2 [bedient]: %', v_r; END IF;

  RAISE NOTICE 'PASS prop recurring lifecycle loan delete vs readers [R1: % Varianten, R2]', v_n;
END $$;

ROLLBACK;
