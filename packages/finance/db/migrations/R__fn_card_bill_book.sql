-- ============================================================
-- fn_card_bill_book (ATOMIC WRITE) -- geplante Zahlungen nachtraeglich in eine schon gebuchte Kreditkartenabrechnung legen
--   Der Nutzer hat gesagt, dass sie darin stecken (fn_prompt_answer_card_bill). Alle oder keine: Ihre Summe muss in den Rest der
--   Abrechnung passen, nicht in ihren vollen Betrag, denn der Rest ist, was noch niemandem gehoert.
--   Je Termin faellt ein Skip weg und entsteht die Buchung am Tag der Abrechnung mit der Herkunft des Auszugs; die Rest-Buchung des
--   Auszugs sinkt um dieselbe Summe (ohne Rest-Buchung, weil Einnahmen sie aufhoben, entsteht die Gegenbuchung), der Kontostand
--   bleibt also. Die gespeicherten Summen folgen: unmatched_out, oneoff_out, matched_count, card_bills und die Einzelausgabe.
--   Der Storno des Auszugs (fn_void_bank_statement) nimmt alles mit: Seine Liste uebersprungener Termine bleibt unveraendert, ein schon
--   entfernter Skip stoert sie nicht.
--   Eingabe: p_statement_id, p_bill (Platz in bank_statements.card_bills ab 0), p_terms [{recurring_payment_id, due_date}]
--   RUECKGABE: {ok:true, transaction_ids, rest (der Abrechnung danach), balance_after} | {ok:false, code gone|no_fit|booked, reason}
--   Tests: tests/db/finance/test_fn_card_bill_book.sql, tests/db/finance/test_prop_card_bill_vs_void.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_card_bill_book(p_statement_id int, p_bill int, p_terms jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s       finance.bank_statements%ROWTYPE;
    b       jsonb;
    t       record;
    v_r     jsonb;
    v_sum   numeric := 0;
    v_rest  numeric;
    v_new   numeric;
    v_added jsonb := '[]'::jsonb;
    v_ids   int[] := '{}';
    v_lump  int;
    v_exp   int;
BEGIN
    PERFORM 1 FROM finance.account_balances WHERE account_id = (SELECT account_id FROM finance.bank_statements WHERE id = p_statement_id) FOR UPDATE;
    SELECT * INTO s FROM finance.bank_statements WHERE id = p_statement_id;
    b := s.card_bills->p_bill;
    IF b IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'gone', 'reason', 'This statement or its credit card bill no longer exists.');
    END IF;
    v_rest := (b->>'rest')::numeric;

    FOR t IN SELECT DISTINCT r.id, (x->>'due_date')::date AS due, r.name, r.account_id,
                    abs(round(COALESCE(finance.fn_recurring_occurrence_amount(r.id, (x->>'due_date')::date), r.amount), 2)) AS amount
             FROM jsonb_array_elements(p_terms) x JOIN finance.recurring_payments r ON r.id = (x->>'recurring_payment_id')::int
             ORDER BY 2, 3, 1 LOOP
        IF t.account_id <> s.account_id OR EXISTS (SELECT 1 FROM finance.transactions x WHERE x.recurring_payment_id = t.id AND x.recurring_due_date = t.due) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'booked', 'reason', '"' || t.name || '" due ' || t.due || ' is already booked.');
        END IF;
        v_sum := v_sum + t.amount;
        v_added := v_added || jsonb_build_object('recurring_payment_id', t.id, 'due_date', t.due, 'name', t.name, 'amount', t.amount);
    END LOOP;
    IF v_sum = 0 OR v_sum > v_rest THEN
        RETURN jsonb_build_object('ok', false, 'code', 'no_fit', 'reason', 'These payments (' || v_sum || ') do not fit into the remaining ' || v_rest || ' of the credit card bill.');
    END IF;

    FOR t IN SELECT (x->>'recurring_payment_id')::int AS id, (x->>'due_date')::date AS due FROM jsonb_array_elements(v_added) x LOOP
        DELETE FROM finance.recurring_payment_skips k WHERE k.recurring_payment_id = t.id AND k.due_date = t.due;
        -- ueber die Buchungs-fn, damit Betrag, Text und Riegel dieselben sind; sie lehnt einen bestaetigten Tag ab, darum erst danach umdatiert
        v_r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', t.id, 'due_date', t.due,
                   'transaction_date', (SELECT (a.last_reconciled_at + 1)::text FROM finance.accounts a WHERE a.id = s.account_id)));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'card bill %: %', p_statement_id, v_r->>'reason';
        END IF;
        v_ids := v_ids || (v_r->>'transaction_id')::int;
    END LOOP;
    UPDATE finance.transactions x SET transaction_date = (b->>'booked_on')::date, bank_statement_id = s.id WHERE x.id = ANY (v_ids);

    SELECT x.id INTO v_lump FROM finance.transactions x
    WHERE x.bank_statement_id = s.id AND x.category = 'reconciliation' AND x.transaction_date = s.period_end ORDER BY x.id DESC LIMIT 1;
    IF v_lump IS NULL THEN
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description, bank_statement_id)
        VALUES (s.account_id, v_sum, s.period_end, 'reconciliation', 'Monats-Check ' || s.period_start || ' bis ' || s.period_end, s.id) RETURNING id INTO v_lump;
        UPDATE finance.reconciliations r SET reconciliation_tx_id = v_lump
        WHERE r.id = (SELECT max(q.id) FROM finance.reconciliations q WHERE q.bank_statement_id = s.id AND q.reconciled_at = s.period_end AND q.reconciliation_tx_id IS NULL);
    ELSIF (SELECT x.amount FROM finance.transactions x WHERE x.id = v_lump) = -v_sum THEN
        UPDATE finance.reconciliations r SET reconciliation_tx_id = NULL WHERE r.reconciliation_tx_id = v_lump;
        v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_lump));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'card bill %: %', p_statement_id, v_r->>'reason';
        END IF;
    ELSE
        UPDATE finance.transactions x SET amount = x.amount + v_sum WHERE x.id = v_lump;
    END IF;

    v_new := v_rest - v_sum;
    SELECT e.id INTO v_exp FROM finance.statement_expenses e WHERE e.statement_id = s.id AND e.amount = -v_rest
    ORDER BY abs(e.expense_date - (b->>'booked_on')::date), e.id LIMIT 1;
    IF v_new > 0 AND v_new >= s.expense_threshold THEN
        -- nur wer die Grenze jetzt unterschreitet, wird Alltag: darunter hat der Nutzer selbst „einmalig“ gesagt
        UPDATE finance.statement_expenses e SET amount = -v_new, is_oneoff = e.is_oneoff AND NOT (v_rest >= s.oneoff_threshold AND v_new < s.oneoff_threshold) WHERE e.id = v_exp;
    ELSE
        DELETE FROM finance.statement_expenses e WHERE e.id = v_exp;
    END IF;
    UPDATE finance.bank_statements x
    SET unmatched_out = x.unmatched_out + v_sum, matched_count = x.matched_count + cardinality(v_ids),
        oneoff_out = x.oneoff_out + CASE WHEN v_rest >= x.oneoff_threshold THEN v_rest - CASE WHEN v_new >= x.oneoff_threshold THEN v_new ELSE 0 END ELSE 0 END,
        card_bills = jsonb_set(x.card_bills, ARRAY[p_bill::text], b || jsonb_build_object('rest', v_new, 'payments', (b->'payments') || v_added,
            'low', (SELECT COALESCE(jsonb_agg(l ORDER BY o), '[]'::jsonb) FROM jsonb_array_elements(b->'low') WITH ORDINALITY q(l, o)
                    WHERE NOT v_added @> jsonb_build_array(jsonb_build_object('recurring_payment_id', l->'recurring_payment_id', 'due_date', l->'due_date')))))
    WHERE x.id = s.id;
    RETURN jsonb_build_object('ok', true, 'transaction_ids', to_jsonb(v_ids), 'rest', v_new,
                              'balance_after', (SELECT a.balance FROM finance.account_balances a WHERE a.account_id = s.account_id));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_book(int, int, jsonb) FROM public;
