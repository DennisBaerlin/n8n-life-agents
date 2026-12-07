-- tests/db/finance/test_prop_statement_apply_vs_balance.sql
-- Eigenschafts-Test: Kontoauszug buchen (fn_apply_bank_statement) gegen Salden, offene Termine und die Vorschau; Ruecknahme
-- (fn_void_bank_statement) gegen den Stand davor.
--   A1 Karte = Buchung: drift, Rest, Trefferzahl und die nicht zugeordneten Summen sind die der Vorschau
--   A2 der Saldo zum Auszugsende und der Abgleichsstand sind der Endsaldo des Auszugs, zugeordnete und uebersprungene
--      Termine sind nicht mehr offen, derselbe Auszug gilt danach als schon abgedeckt
--   V1 Ruecknahme(Buchen(x)) = x: Salden, Buchungen, Skips, Schluessel, Abgleichsstand, offene Termine und Vorschau
--   V2 nach der Ruecknahme ergibt erneutes Buchen denselben Stand wie das erste Mal
-- Varianten: Abweichung vor dem Zeitraum x fehlende Zahlung x spaete Abbuchung x ungeplante Zeile. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.snap(p_acct int, p_ps date, p_pe date, p_stmt jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'balance', finance.fn_get_balance(p_acct),
    'as_of', jsonb_build_array(finance.fn_get_balance_as_of(p_acct, p_ps - 1), finance.fn_get_balance_as_of(p_acct, p_ps + 12),
                               finance.fn_get_balance_as_of(p_acct, p_pe)),
    'account', (SELECT jsonb_build_array(last_reconciled_balance, last_reconciled_at) FROM finance.accounts WHERE id = p_acct),
    'tx', (SELECT jsonb_agg(jsonb_build_array(amount, transaction_date, category, recurring_payment_id, recurring_due_date)
                            ORDER BY transaction_date, amount, category, recurring_payment_id)
             FROM finance.transactions WHERE account_id = p_acct),
    'skips', (SELECT jsonb_agg(jsonb_build_array(s.recurring_payment_id, s.due_date) ORDER BY s.recurring_payment_id, s.due_date)
                FROM finance.recurring_payment_skips s JOIN finance.recurring_payments r ON r.id = s.recurring_payment_id
               WHERE r.account_id = p_acct),
    'interest_skips', (SELECT jsonb_agg(period_end ORDER BY period_end) FROM finance.interest_skips WHERE account_id = p_acct),
    'keys', (SELECT jsonb_agg(jsonb_build_array(k.recurring_payment_id, k.key_type, k.key_value) ORDER BY k.recurring_payment_id, k.key_value)
               FROM finance.recurring_payment_keys k JOIN finance.recurring_payments r ON r.id = k.recurring_payment_id
              WHERE r.account_id = p_acct),
    'due', (SELECT jsonb_agg(jsonb_build_array(d.recurring_payment_id, d.due_date) ORDER BY d.due_date, d.recurring_payment_id)
              FROM finance.fn_recurring_due_open(p_ps - 62, p_pe) d JOIN finance.recurring_payments r ON r.id = d.recurring_payment_id
             WHERE r.account_id = p_acct),
    'interest_due', (SELECT jsonb_agg(d.period_end ORDER BY d.period_end) FROM finance.fn_interest_due_open(current_date) d
                      WHERE d.account_id = p_acct),
    'statements', (SELECT count(*) FROM finance.bank_statements WHERE account_id = p_acct),
    'preview', finance.fn_statement_prepare(p_stmt) - 'card_lines' - 'fingerprint');
$f$;

DO $$
DECLARE
  ps date := date_trunc('month', current_date - 70)::date;
  pe date := (date_trunc('month', current_date - 70) + interval '1 month - 1 day')::date;
  v_a int; r_gym int; r_net int; r_pay int; v_res jsonb; v_prep jsonb; v_prep2 jsonb; v_stmt jsonb; v_lines jsonb;
  v_before jsonb; v_after jsonb; v_again jsonb; v_start numeric := 4318.65; v_open numeric; v_close numeric;
  v_drift numeric; v_missing boolean; v_late int; v_extra numeric; v_n int := 0; m jsonb;
BEGIN
  FOREACH v_drift IN ARRAY ARRAY[0, -17.35, 23.15]::numeric[] LOOP
    FOREACH v_missing IN ARRAY ARRAY[false, true] LOOP
      FOREACH v_late IN ARRAY ARRAY[0, 2] LOOP
        FOREACH v_extra IN ARRAY ARRAY[0, -63.40, 118.25]::numeric[] LOOP
          BEGIN
            v_a := (finance.fn_create_account('{"name":"__prop_stmt_a__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
            r_gym := finance.fn_add_recurring_payment(v_a, -41.20, 'Beispiel-Sportverein', 1::smallint, 'month'::finance.schedule_unit, 4::smallint,
                       (ps - interval '2 months')::date, (ps - interval '2 months')::date, NULL, NULL, NULL);
            r_net := finance.fn_add_recurring_payment(v_a, -37.85, 'Beispiel-Internet', 1::smallint, 'month'::finance.schedule_unit, 13::smallint,
                       (ps - interval '2 months')::date, (ps - interval '2 months')::date, NULL, NULL, NULL);
            r_pay := finance.fn_add_recurring_payment(v_a, 2765.00, 'Beispiel-Lohn', 1::smallint, 'month'::finance.schedule_unit, 22::smallint,
                       (ps - interval '2 months')::date, (ps - interval '2 months')::date, NULL, NULL, NULL);
            INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, v_start, ps - 75, 'other');
            v_res := finance.fn_set_account_interest(jsonb_build_object('account_id', v_a, 'annual_rate', 1.35, 'schedule_unit', 'month',
                       'schedule_interval', 1, 'schedule_day_of_month', -1, 'valid_from', ps - 70));
            IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup Zins: %', v_res; END IF;
            v_open := v_start + v_drift;   -- der Auszug nennt einen anderen Anfangsstand als das System
            v_lines := jsonb_build_array(
              jsonb_build_object('date', ps + 3 + v_late, 'amount', -41.20, 'counterparty', 'Beispiel-Sportverein',
                                 'creditor_id', 'DE00ZZZ00000000000', 'mandate_ref', 'SPORT-TEST'),
              jsonb_build_object('date', ps + 21 + v_late, 'amount', 2765.00, 'counterparty', 'Beispiel-Lohn'));
            IF NOT v_missing THEN
              v_lines := v_lines || jsonb_build_object('date', ps + 12 + v_late, 'amount', -37.85, 'counterparty', 'Beispiel-Internet');
            END IF;
            IF v_extra <> 0 THEN
              v_lines := v_lines || jsonb_build_object('date', ps + 17, 'amount', v_extra, 'counterparty', 'Beispiel-Laden');
            END IF;
            SELECT v_open + sum((l->>'amount')::numeric) INTO v_close FROM jsonb_array_elements(v_lines) l;
            v_stmt := jsonb_build_object('account_name', '__prop_stmt_a__', 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
                        'opening_balance', v_open, 'closing_balance', v_close, 'lines', v_lines);

            v_before := pg_temp.snap(v_a, ps, pe, v_stmt);
            v_prep := finance.fn_statement_prepare(v_stmt);
            IF (v_prep->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup prepare: %', v_prep; END IF;
            IF jsonb_array_length(v_prep->'matched') IS DISTINCT FROM (CASE WHEN v_missing THEN 2 ELSE 3 END) THEN
              RAISE EXCEPTION 'FAIL setup [fehlt % spaet %]: Treffer %', v_missing, v_late, v_prep->'matched'; END IF;
            v_res := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
            IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A1 apply: %', v_res; END IF;

            -- A1
            IF (v_res->>'drift_amount')::numeric IS DISTINCT FROM (v_prep->>'drift')::numeric
               OR (v_res->>'drift_amount')::numeric IS DISTINCT FROM v_drift
               OR (v_res->>'lump_amount')::numeric IS DISTINCT FROM (v_prep->>'lump')::numeric
               OR (v_res->>'booked_count')::int IS DISTINCT FROM jsonb_array_length(v_prep->'matched')
               OR NOT EXISTS (SELECT 1 FROM finance.bank_statements b WHERE b.id = (v_res->>'statement_id')::int
                                AND b.closing_balance = v_close AND b.unmatched_in = (v_prep->>'unmatched_in')::numeric
                                AND b.unmatched_out = (v_prep->>'unmatched_out')::numeric
                                AND b.matched_count = (v_prep->>'matched_count')::int) THEN
              RAISE EXCEPTION 'FAIL A1 [drift % fehlt % spaet % extra %]: Vorschau % Buchung %', v_drift, v_missing, v_late, v_extra, v_prep, v_res; END IF;
            -- A2
            IF finance.fn_get_balance_as_of(v_a, pe) IS DISTINCT FROM v_close
               OR finance.fn_get_balance(v_a) IS DISTINCT FROM (v_res->>'balance_after')::numeric
               OR (SELECT sum(amount) FROM finance.transactions WHERE account_id = v_a AND transaction_date <= pe) IS DISTINCT FROM v_close
               OR NOT EXISTS (SELECT 1 FROM finance.accounts WHERE id = v_a AND last_reconciled_balance = v_close AND last_reconciled_at = pe) THEN
              RAISE EXCEPTION 'FAIL A2 [drift % fehlt % spaet % extra %]: Saldo % statt %', v_drift, v_missing, v_late, v_extra,
                finance.fn_get_balance_as_of(v_a, pe), v_close; END IF;
            FOR m IN SELECT e FROM jsonb_array_elements(v_prep->'matched') e LOOP
              IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(ps - 62, pe) d
                          WHERE d.recurring_payment_id = (m->>'recurring_payment_id')::int AND d.due_date = (m->>'due_date')::date) THEN
                RAISE EXCEPTION 'FAIL A2: zugeordneter Termin noch offen: %', m; END IF;
            END LOOP;
            IF EXISTS (SELECT 1 FROM finance.fn_reconcile_open_due(v_a, pe)) THEN
              RAISE EXCEPTION 'FAIL A2: nach dem Abgleich noch offene Vorkommen bis Stichtag-10'; END IF;
            v_prep2 := finance.fn_statement_prepare(v_stmt);
            IF v_prep2->>'code' IS DISTINCT FROM 'already_covered' OR (v_prep2->>'covered_until')::date IS DISTINCT FROM pe THEN
              RAISE EXCEPTION 'FAIL A2: derselbe Auszug nicht abgedeckt: %', v_prep2; END IF;
            v_after := pg_temp.snap(v_a, ps, pe, v_stmt);
            -- sonst hätte die Ruecknahme keine Skips und Schluessel, die sie zurueckholen muss
            IF v_after->'interest_skips' = 'null'::jsonb OR v_after->'skips' = 'null'::jsonb OR v_after->'keys' = 'null'::jsonb THEN
              RAISE EXCEPTION 'FAIL setup: der Auszug setzt keine Skips oder lernt nichts: %', v_after; END IF;

            -- V1
            v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
            IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL V1 void: %', v_res; END IF;
            v_again := pg_temp.snap(v_a, ps, pe, v_stmt);
            IF v_again IS DISTINCT FROM v_before THEN
              RAISE EXCEPTION 'FAIL V1 [drift % fehlt % spaet % extra %]: Ruecknahme % statt %', v_drift, v_missing, v_late, v_extra, v_again, v_before; END IF;
            -- V2
            v_prep2 := finance.fn_statement_prepare(v_stmt);
            v_res := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep2->>'fingerprint'));
            v_again := pg_temp.snap(v_a, ps, pe, v_stmt);
            IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_again IS DISTINCT FROM v_after THEN
              RAISE EXCEPTION 'FAIL V2 [drift % fehlt % spaet % extra %]: % -> % statt %', v_drift, v_missing, v_late, v_extra, v_res, v_again, v_after; END IF;
            v_n := v_n + 1;
            RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
          EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
          END;
        END LOOP;
      END LOOP;
    END LOOP;
  END LOOP;
  IF v_n <> 36 THEN RAISE EXCEPTION 'FAIL: nur % von 36 Varianten gelaufen', v_n; END IF;
  RAISE NOTICE 'PASS prop statement apply/void vs balance [% Varianten, A1-A2, V1-V2]', v_n;
END $$;

ROLLBACK;
