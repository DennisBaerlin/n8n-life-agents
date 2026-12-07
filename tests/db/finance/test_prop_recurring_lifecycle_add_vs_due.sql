-- tests/db/finance/test_prop_recurring_lifecycle_add_vs_due.sql
-- Eigenschafts-Test finance.fn_add_recurring_payment: die neue Zeile liest sich auf jeder Lese-Seite wie ihr Raster.
--   A1 offene Faelligkeiten = Raster fn_schedule_occurrences ab Geltungsbeginn, vor dem exklusiven Ende; pausiert = keine
--   A2 in active_recurring_payments genau dann, wenn aktiv und heute gueltig
--   A3 die Monatssummen aendern sich genau um die Anteile ihrer Zeile in der Monatsrechnung
-- Jede Variante in einem eigenen Savepoint. Namen und Betraege erfunden, Daten relativ zu heute.
BEGIN;

DO $$
DECLARE
  v_acc INT; v_id INT; v_unit TEXT; v_int INT; v_dom INT; v_off INT; v_vf INT; v_vt INT; v_st TEXT; v_amt NUMERIC;
  v_first DATE; v_from DATE; v_to DATE; v_want DATE[]; v_got DATE[]; v_s0 RECORD; v_s1 RECORD; v_row RECORD;
  v_active BOOLEAN; v_n INT := 0; v_due INT := 0; v_counted INT := 0;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"Propraster Konto","account_type":"cash"}'::jsonb)->>'account_id')::int;

  FOR v_unit, v_int, v_dom IN SELECT * FROM (VALUES
      ('day', 10, NULL::int), ('week', 1, NULL), ('week', 2, NULL), ('month', NULL, NULL), ('month', 1, -1),
      ('month', 3, 15), ('month', 2, -2), ('year', 1, NULL)) r(u, i, d)
  LOOP
    FOR v_off IN SELECT unnest(ARRAY[-75, -4, 11, 140]) LOOP
      FOR v_vf, v_vt, v_st IN SELECT * FROM (VALUES
          (NULL::int, NULL::int, NULL::text), (20, NULL, 'active'), (NULL, 45, 'active'), (NULL, NULL, 'paused')) w(f, t, s)
      LOOP
        BEGIN
          v_first := current_date + v_off;
          v_from := v_first + v_vf;
          v_to := v_first + v_vt;
          v_amt := CASE WHEN v_off < 0 THEN -37.65 ELSE 1264.35 END;
          SELECT * INTO v_s0 FROM finance.monthly_cashflow_summary;

          v_id := finance.fn_add_recurring_payment(v_acc, v_amt, 'Propraster Zahlung', v_int::smallint,
                    v_unit::finance.schedule_unit, v_dom::smallint, v_first, v_from, v_to, v_st::finance.payment_status, NULL);

          SELECT COALESCE(array_agg(d ORDER BY d), '{}') INTO v_want
            FROM finance.fn_schedule_occurrences(v_first, COALESCE(v_int, 1), v_unit::finance.schedule_unit, v_dom::smallint,
                   NULL, GREATEST(current_date - 80, COALESCE(v_from, v_first)), current_date + 200) d
           WHERE (v_to IS NULL OR d < v_to) AND COALESCE(v_st, 'active') = 'active';
          SELECT COALESCE(array_agg(o.due_date ORDER BY o.due_date), '{}') INTO v_got
            FROM finance.fn_recurring_due_open(current_date - 80, current_date + 200) o WHERE o.recurring_payment_id = v_id;
          IF v_got IS DISTINCT FROM v_want THEN
            RAISE EXCEPTION 'FAIL A1 [% %/% erste % ab % bis % %]: offen % Raster %', v_unit, v_int, v_dom, v_first, v_from, v_to, v_st, v_got, v_want; END IF;
          v_due := v_due + cardinality(v_got);

          v_active := COALESCE(v_st, 'active') = 'active' AND COALESCE(v_from, v_first) <= current_date
                      AND (v_to IS NULL OR v_to > current_date);
          IF v_active IS DISTINCT FROM EXISTS (SELECT 1 FROM finance.active_recurring_payments a WHERE a.id = v_id) THEN
            RAISE EXCEPTION 'FAIL A2 [% erste % ab % bis % %]: laufend erwartet %', v_unit, v_first, v_from, v_to, v_st, v_active; END IF;

          SELECT * INTO v_s1 FROM finance.monthly_cashflow_summary;
          SELECT COALESCE(sum(m.income_eur), 0) AS inc, COALESCE(sum(m.consumption_eur), 0) AS cons, count(*) AS n
            INTO v_row FROM finance.monthly_cashflow_overview m WHERE m.id = v_id;
          IF v_s1.monthly_income - v_s0.monthly_income <> v_row.inc
             OR v_s1.monthly_consumption - v_s0.monthly_consumption <> v_row.cons THEN
            RAISE EXCEPTION 'FAIL A3 [% erste %]: Summen %/% Zeile %/%', v_unit, v_first,
              v_s1.monthly_income - v_s0.monthly_income, v_s1.monthly_consumption - v_s0.monthly_consumption, v_row.inc, v_row.cons; END IF;
          -- eine laufende, wiederkehrende Zahlung muss mit ihrem Monatsbetrag zaehlen
          IF v_active AND v_to IS NULL THEN
            IF v_row.n <> 1 OR v_row.inc + v_row.cons IS DISTINCT FROM
                 (SELECT finance.fn_to_eur(monthly_equivalent, 'EUR') FROM finance.recurring_payments WHERE id = v_id) THEN
              RAISE EXCEPTION 'FAIL A3 [% %/% erste %]: laufende Zahlung zaehlt %/% (% Zeilen)', v_unit, v_int, v_dom, v_first, v_row.inc, v_row.cons, v_row.n; END IF;
            v_counted := v_counted + 1;
          END IF;
          v_n := v_n + 1;
          RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
        EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
        END;
      END LOOP;
    END LOOP;
  END LOOP;

  IF v_due = 0 OR v_counted = 0 THEN RAISE EXCEPTION 'FAIL A [leer]: Faelligkeiten % gezaehlt %', v_due, v_counted; END IF;
  RAISE NOTICE 'PASS prop recurring lifecycle add vs due [% Varianten, % Faelligkeiten]', v_n, v_due;
END $$;

ROLLBACK;
