-- tests/db/finance/test_prop_balance_order_vs_fresh.sql
-- Eigenschafts-Test: fn_balance_order_findings nach dem Aendern gleich dem Ergebnis, als waere alles von Anfang an so angelegt.
--   Aendern, zurueckaendern, pausieren, fortsetzen, beenden, buchen und stornieren, ueber Auftrags-Tage und Betraege. Die Aenderung laeuft ueber die Schreib-fns
--   des Alltags (Glieder der Kette), die frische Fassung steht in einem Glied. Verglichen wird alles ausser den Zeilen-Nummern.
-- Werte erfunden.
BEGIN;
UPDATE finance.accounts SET status = 'closed';
CREATE FUNCTION pg_temp.item(p_acc int, p_today date) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT COALESCE((SELECT e - ARRAY['order_root_id', 'order_head_id'] FROM jsonb_array_elements(finance.fn_balance_order_findings(p_today)->'items') e WHERE (e->>'account_id')::int = p_acc), 'null') $f$;
CREATE FUNCTION pg_temp.ok(p_what text, r jsonb) RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [%]: %', p_what, r; END IF; RETURN r; END $f$;
CREATE FUNCTION pg_temp.setrp(p_id int, p jsonb) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT pg_temp.ok('setzen ' || p::text, finance.fn_set_recurring_payment(p || jsonb_build_object('recurring_payment_id', finance.fn_recurring_lineage_head(p_id)))) $f$;

DO $$
DECLARE
  t date := CURRENT_DATE; v_start date := (date_trunc('month', CURRENT_DATE) - interval '26 months')::date;
  h int; g int; c record; v_miete int; v_strom int; v_ord int; a jsonb; b jsonb; v_tx int; v_due date; v_n int := 0; v_ask int := 0; v_pass int; v_miete_eur numeric; v_ord_eur numeric;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, opening_balance_date) VALUES ('__prf_haus__', 'cash', 'EUR', 'active', v_start - 60) RETURNING id INTO h;
  INSERT INTO finance.accounts (name, account_type, currency, status, opening_balance_date) VALUES ('__prf_giro__', 'cash', 'EUR', 'active', v_start - 60) RETURNING id INTO g;
  PERFORM finance.fn_add_recurring_payment(g, 6000, 'Gehalt', 1::smallint, 'month', 27::smallint, v_start + 26, v_start, NULL, NULL, NULL);
  UPDATE finance.accounts SET everyday_monthly = 0 WHERE id = g;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (h, t - 200, t - 140, 0, 0, 'EUR', 1, 1, 0, 0), (h, t - 90, t - 10, 0, 0, 'EUR', 1, 1, 0, 0);
  FOR c IN SELECT * FROM (VALUES ('nichts'), ('Zahlung aendern'), ('Zahlung zurueckaendern'), ('Zahlung pausieren'), ('Zahlung pausieren und fortsetzen'), ('Zahlung beenden'),
                                 ('Auftrag aendern'), ('Auftrag pausieren und fortsetzen'), ('Auftrag buchen und stornieren'), ('Auszug zuruecknehmen')) o(op),
                         (VALUES (1), (15), (28), (-1)) d(dom), (VALUES (1100.00), (1250.00), (2000.00)) e(amt) LOOP
    -- v_pass 1 = geaendert, 2 = von Anfang an so
    FOR v_pass IN 1..2 LOOP
      BEGIN
        v_miete_eur := CASE WHEN c.op = 'Zahlung aendern' AND v_pass = 2 THEN 1234.56 ELSE 1100 END;
        v_ord_eur   := CASE WHEN c.op = 'Auftrag aendern' AND v_pass = 2 THEN 1400 ELSE c.amt END;
        v_miete := finance.fn_add_recurring_payment(h, -v_miete_eur, 'Miete', 1::smallint, 'month', c.dom::smallint, finance.fn_schedule_first_occurrence(v_start, 1, 'month', c.dom::smallint, NULL), v_start, NULL, NULL, NULL);
        IF NOT (v_pass = 2 AND c.op IN ('Zahlung pausieren', 'Zahlung beenden')) THEN
          v_strom := finance.fn_add_recurring_payment(h, -88.88, 'Strom', 1::smallint, 'month', 5::smallint, v_start + 4, v_start, NULL, NULL, NULL);
        END IF;
        v_ord := finance.fn_add_recurring_payment(g, -v_ord_eur, 'Ausgleich', 1::smallint, 'month', c.dom::smallint, finance.fn_schedule_first_occurrence(v_start, 1, 'month', c.dom::smallint, NULL), v_start, NULL, NULL, NULL);
        UPDATE finance.recurring_payments SET target_account_id = h WHERE id = v_ord;
        IF v_pass = 1 THEN
          CASE c.op
            WHEN 'nichts' THEN NULL;
            WHEN 'Zahlung aendern' THEN PERFORM pg_temp.setrp(v_miete, jsonb_build_object('amount', 1234.56, 'valid_from', t::text));
            WHEN 'Zahlung zurueckaendern' THEN
              PERFORM pg_temp.setrp(v_miete, jsonb_build_object('amount', 1234.56, 'valid_from', t::text));
              PERFORM pg_temp.setrp(v_miete, jsonb_build_object('amount', 1100, 'valid_from', t::text));
            WHEN 'Zahlung pausieren' THEN PERFORM pg_temp.setrp(v_strom, '{"status": "paused"}');
            WHEN 'Zahlung pausieren und fortsetzen' THEN
              PERFORM pg_temp.setrp(v_strom, '{"status": "paused"}');
              PERFORM pg_temp.setrp(v_strom, '{"status": "active"}');
            WHEN 'Zahlung beenden' THEN PERFORM pg_temp.setrp(v_strom, jsonb_build_object('valid_to', t::text));
            WHEN 'Auftrag aendern' THEN PERFORM pg_temp.setrp(v_ord, jsonb_build_object('amount', 1400, 'valid_from', t::text));
            WHEN 'Auftrag pausieren und fortsetzen' THEN
              PERFORM pg_temp.setrp(v_ord, '{"status": "paused"}');
              IF pg_temp.item(h, t) <> 'null' THEN RAISE EXCEPTION 'FAIL [pausierter Auftrag %]: %', c, pg_temp.item(h, t); END IF;
              PERFORM pg_temp.setrp(v_ord, '{"status": "active"}');
            WHEN 'Auftrag buchen und stornieren' THEN
              v_due := finance.fn_recurring_next_open(v_ord, t + 3);
              INSERT INTO finance.transactions (account_id, amount, transaction_date, category, group_id, recurring_payment_id, recurring_due_date)
              VALUES (g, -c.amt, t, 'transfer', gen_random_uuid(), v_ord, v_due) RETURNING id INTO v_tx;
              IF finance.fn_recurring_next_open(v_ord, t + 3) = v_due THEN RAISE EXCEPTION 'FAIL [Aufbau Buchung] %', c; END IF;
              IF pg_temp.item(h, t) <> 'null' AND (pg_temp.item(h, t)->>'on_date')::date <= v_due THEN RAISE EXCEPTION 'FAIL [gebuchter Termin %]: %', c, pg_temp.item(h, t); END IF;
              PERFORM pg_temp.ok('storno', finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)));
            WHEN 'Auszug zuruecknehmen' THEN
              -- ein frischer Auszug mit viel Alltag verbietet „zu hoch“; zurueckgenommen zaehlt er nicht mehr
              INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
              VALUES (h, t - 9, t, 0, 0, 'EUR', 1, 0, -5000, 0);
              UPDATE finance.accounts SET last_reconciled_at = t, last_reconciled_balance = 0 WHERE id = h;
              IF pg_temp.item(h, t)->>'direction' = 'down' THEN RAISE EXCEPTION 'FAIL [hoher Alltag %]: %', c, pg_temp.item(h, t); END IF;
              PERFORM pg_temp.ok('zuruecknehmen', finance.fn_void_bank_statement(jsonb_build_object('account_id', h)));
          END CASE;
          a := pg_temp.item(h, t);
        ELSE
          b := pg_temp.item(h, t);
        END IF;
        RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
    END LOOP;
    -- die Ursache („Strom endet“) kennt nur, wer das Ende erlebt hat
    IF c.op = 'Zahlung beenden' THEN a := CASE WHEN a = 'null' THEN a ELSE a || '{"cause": null}' END; END IF;
    IF a IS DISTINCT FROM b THEN RAISE EXCEPTION 'FAIL [%]: % statt %', c, a, b; END IF;
    v_n := v_n + 1; v_ask := v_ask + (a <> 'null')::int;
  END LOOP;
  IF v_n <> 120 OR v_ask < 60 THEN RAISE EXCEPTION 'FAIL [Umfang]: % Faelle, % Fragen', v_n, v_ask; END IF;
  RAISE NOTICE 'PASS [geaendert gleich frisch] % Faelle, % mit Frage', v_n, v_ask;
END $$;
ROLLBACK;
