-- tests/db/finance/test_prop_adjust_recurring_amount.sql
-- Eigenschafts-Test: neuer Betrag ab Stichtag (finance.fn_adjust_recurring_amount; Plan-Anpassung des Monats-Checks und
-- "Preis gestiegen") fuer freie Ketten und Versicherungs-Ketten in mehreren Rhythmen.
--   A1 Termine der Kette unveraendert (fn_upcoming_payments vor und nach der Aenderung)
--   A2 Betrag wechselt genau am Stichtag, Vorzeichen bleibt
--   A3 heute zeigen Monatsrechnung (monthly_cashflow_overview) bzw. Vertrags-View (active_insurances) noch den alten Betrag
-- Start 40 Tage vor heute (laufende Kette); jeder Fall in einem eigenen Savepoint. Erfundene Werte.
BEGIN;

DO $$
DECLARE
  v_t DATE := current_date;
  v_first DATE := current_date - 40;
  v_giro INT; v_rp INT; v_ins INT; v_res JSONB; v_next DATE; v_eff DATE; v_d0 DATE[]; v_d1 DATE[];
  r RECORD; v_n INT := 0;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__prop_adj_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_giro;
  FOR r IN SELECT * FROM (VALUES
      ('free', 29.90, 'month', 1), ('free', 89.90, 'month', 3), ('free', 60.00, 'year', 1), ('free', 4.50, 'week', 1),
      ('ins',  30.00, 'month', 1), ('ins', 480.00, 'year', 1)) x(kind, amt, unit, intv) LOOP
    BEGIN
      IF r.kind = 'free' THEN
        INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_interval, first_payment_date, valid_from)
          VALUES ('__prop_adj_rp__', v_giro, -r.amt, r.unit::finance.schedule_unit, r.intv, v_first, v_first) RETURNING id INTO v_rp;
      ELSE
        v_res := finance.fn_create_insurance(jsonb_build_object('name', '__prop_adj_ins__', 'premium_amount', r.amt,
                   'schedule_unit', r.unit, 'schedule_interval', r.intv, 'first_payment_date', v_first, 'debit_account_id', v_giro));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup %: %', r, v_res; END IF;
        v_ins := (v_res->>'insurance_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
      END IF;
      SELECT min(u.due_date) INTO v_next FROM finance.fn_upcoming_payments(v_t, v_t + 800) u WHERE u.recurring_payment_id = v_rp;
      v_eff := v_next + 100;
      SELECT array_agg(u.due_date ORDER BY u.due_date) INTO v_d0 FROM finance.fn_upcoming_payments(v_t, v_t + 1200) u
        WHERE u.recurring_payment_id = v_rp;
      v_res := finance.fn_adjust_recurring_amount(v_rp, v_eff, -(r.amt + 5));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL %: %', r, v_res; END IF;
      SELECT array_agg(u.due_date ORDER BY u.due_date) INTO v_d1 FROM finance.fn_upcoming_payments(v_t, v_t + 1200) u
        WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
      -- A1
      IF v_d1 IS DISTINCT FROM v_d0 THEN RAISE EXCEPTION 'FAIL A1 % stichtag %: Termine vorher % nachher %', r, v_eff, v_d0, v_d1; END IF;
      -- A2
      IF EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 1200) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))
                   AND u.amount IS DISTINCT FROM CASE WHEN u.due_date < v_eff THEN -r.amt ELSE -(r.amt + 5) END) THEN
        RAISE EXCEPTION 'FAIL A2 % stichtag %: Betrag wechselt nicht am Stichtag', r, v_eff; END IF;
      -- A3
      IF r.kind = 'free' AND (SELECT c.amount FROM finance.monthly_cashflow_overview c
                                WHERE c.id IN (SELECT finance.fn_recurring_lineage(v_rp))) IS DISTINCT FROM -r.amt THEN
        RAISE EXCEPTION 'FAIL A3 %: Monatsrechnung zeigt vor dem Stichtag nicht den alten Betrag', r; END IF;
      IF r.kind = 'ins' AND (SELECT premium_amount FROM finance.active_insurances WHERE id = v_ins) IS DISTINCT FROM r.amt THEN
        RAISE EXCEPTION 'FAIL A3 %: Vertrags-View zeigt vor dem Stichtag schon den neuen Beitrag', r; END IF;
      v_n := v_n + 1;
      RAISE EXCEPTION USING ERRCODE = 'P0099', MESSAGE = 'rollback case';
    EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL;
    END;
  END LOOP;
  IF v_n <> 6 THEN RAISE EXCEPTION 'FAIL: % von 6 Faellen gelaufen', v_n; END IF;
  RAISE NOTICE 'PASS prop adjust_recurring_amount [A1 Termine, A2 Stichtag, A3 heute alt] x6';
END $$;
ROLLBACK;
