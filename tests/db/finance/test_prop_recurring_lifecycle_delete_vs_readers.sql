-- tests/db/finance/test_prop_recurring_lifecycle_delete_vs_readers.sql
-- Eigenschafts-Test finance.fn_delete_recurring_payment: Anlegen und Loeschen heben sich fuer jede Lese-Seite auf.
--   L1 je Variante (laufend, ueberfaellig mit Skip, kuenftig, pausiert): nach dem Loeschen zeigen Faelligkeiten,
--      Listen, Monatssummen, Kontovorschau und Skips exakt den Stand vor dem Anlegen
--   L2 gebucht oder einem Kredit gehoerend: abgelehnt, kein Leser sieht eine Aenderung
-- Namen und Betraege erfunden, Daten relativ zu heute.
BEGIN;

CREATE FUNCTION pg_temp.world(p_acc int) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'due', (SELECT jsonb_agg(to_jsonb(d) ORDER BY d.recurring_payment_id, d.due_date)
              FROM finance.fn_recurring_due_open(current_date - 60, current_date + 120) d),
    'active', (SELECT jsonb_agg(a.id ORDER BY a.id) FROM finance.active_recurring_payments a),
    'upcoming', (SELECT jsonb_agg(u.id ORDER BY u.id) FROM finance.upcoming_recurring_payments u),
    'cashflow', (SELECT to_jsonb(c) FROM finance.monthly_cashflow_summary c),
    'outlook', finance.fn_account_outlook(p_acc),
    'skips', (SELECT count(*) FROM finance.recurring_payment_skips),
    'rows', (SELECT count(*) FROM finance.recurring_payments));
$f$;

DO $$
DECLARE
  v_acc INT; v_id INT; v_r JSONB; v_before JSONB; v_case RECORD; v_hits INT; v_name TEXT; v_n INT := 0; v_m INT := 0;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"Proploesch Konto","account_type":"cash","opening_balance":742.38,"opening_balance_date":"-70 days"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_add_recurring_payment(v_acc, -12.90, 'Dauerhaft Zeitung', 1::smallint, 'month'::finance.schedule_unit,
    NULL::smallint, current_date + 8, NULL, NULL, NULL, NULL);

  FOR v_case IN SELECT * FROM (VALUES
      ('Verein Quartal', -58.25, 2, 'active', false),
      ('Leihgebuehr Buecherei', -46.10, -35, 'active', true),
      ('Zuschuss Zukunft', 133.70, 50, 'active', false),
      ('Streaming Pause', -9.45, -10, 'paused', false)) c(name, amt, off, st, skip)
  LOOP
    v_before := pg_temp.world(v_acc);
    v_id := finance.fn_add_recurring_payment(v_acc, v_case.amt, v_case.name, 1::smallint, 'month'::finance.schedule_unit,
              NULL::smallint, current_date + v_case.off, NULL, NULL, v_case.st::finance.payment_status, NULL);
    IF v_case.skip THEN
      INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_id, current_date + v_case.off);
    END IF;
    IF pg_temp.world(v_acc) = v_before THEN RAISE EXCEPTION 'FAIL L1 [%]: fuer keinen Leser sichtbar', v_case.name; END IF;
    v_r := finance.fn_delete_recurring_payment(jsonb_build_object('recurring_payment_name', v_case.name));
    IF NOT (v_r->>'ok')::boolean OR (v_r->>'recurring_payment_id')::int <> v_id THEN
      RAISE EXCEPTION 'FAIL L1 delete [%]: %', v_case.name, v_r; END IF;
    IF pg_temp.world(v_acc) IS DISTINCT FROM v_before THEN
      RAISE EXCEPTION 'FAIL L1 [%]: nach dem Loeschen % statt %', v_case.name, pg_temp.world(v_acc), v_before; END IF;
    SELECT r.hit_count INTO v_hits FROM finance.fn_resolve_recurring_payment(v_case.name, FALSE) r;
    IF v_hits <> 0 THEN RAISE EXCEPTION 'FAIL L1 [%]: Name noch aufloesbar', v_case.name; END IF;
    v_n := v_n + 1;
  END LOOP;

  -- L2: gebuchtes Vorkommen
  v_id := finance.fn_add_recurring_payment(v_acc, -27.55, 'Gebuchter Beitrag', 1::smallint, 'month'::finance.schedule_unit,
            NULL::smallint, current_date - 3, NULL, NULL, NULL, NULL);
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description, recurring_payment_id, recurring_due_date)
  VALUES (v_acc, -27.55, current_date - 3, 'other', 'Beitrag abgebucht', v_id, current_date - 3);
  -- L2: Rate eines Kredits
  v_r := finance.fn_create_loan(jsonb_build_object('name','Proploesch Raeder','lender','Beispielbank','current_balance','2630',
           'interest_rate','4.15','monthly_annuity','118.40','first_payment_date', current_date + 9, 'debit_account_id', v_acc));
  IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L2 setup Kredit: %', v_r; END IF;

  FOREACH v_name IN ARRAY ARRAY['Gebuchter Beitrag', 'Kreditrate Proploesch Raeder'] LOOP
    v_before := pg_temp.world(v_acc);
    v_r := finance.fn_delete_recurring_payment(jsonb_build_object('recurring_payment_name', v_name));
    IF (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL L2 [%]: geloescht %', v_name, v_r; END IF;
    IF pg_temp.world(v_acc) IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL L2 [%]: Ablehnung hat geschrieben', v_name; END IF;
    v_m := v_m + 1;
  END LOOP;

  RAISE NOTICE 'PASS prop recurring lifecycle delete vs readers [L1: % Varianten, L2: % Ablehnungen]', v_n, v_m;
END $$;

ROLLBACK;
