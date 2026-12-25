-- ============================================================
-- fn_statement_returned (READ, STABLE, RAISE-frei) -- Ruecklastschrift: eine Zahlung ging ab und kam auf demselben Auszug zurueck
--   Ein Paar = Eingang ohne eigenen Treffer und die juengste gleich hohe Abbuchung hoechstens finance.returned_payment_days davor,
--   vom selben Gegenkonto (IBAN) oder mit dessen Namen im Text, und die Abbuchung (oder eine gleiche Zeile) traegt einen Dauerauftrag
--   ohne eigenes Zielkonto. Eingaenge eigener Konten sind Uebertraege und nie ein Paar.
--   Beide Zeilen heben sich auf und bekommen kind returned: keine Zuordnung, kein Alltag, kein Rest. Die Abbuchungszeile traegt dazu
--   returned {recurring_payment_id, due_date, amount, returned_on} fuer fn_statement_retried.
--   Ist die Zahlung schon gebucht (frueherer Auszug, Knopf, Chat), bleibt die Zeile, wie sie ist, und steht in earlier: storniert
--   wird nur auf Wunsch des Nutzers.
--   Eingabe: p_account, p_cut, p_period_end, p_lines (wie fn_statement_match).
--   RUECKGABE: {lines (p_lines, Paare markiert), returned [{line_idx, return_idx, recurring_payment_id, due_date, name, amount,
--   paid_on, returned_on, open (keine andere Zeile traegt den Termin)}], earlier [{name, amount, paid_on, returned_on}]}
--   Tests: tests/db/finance/test_fn_statement_returned.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_returned(p_account int, p_cut date, p_period_end date, p_lines jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_days   INT := core.fn_config_require('finance', 'finance', 'returned_payment_days')::int;
    v_match  JSONB;
    v_again  JSONB;
    v_lines  JSONB := p_lines;
    v_used   INT[] := '{}';
    v_pairs  JSONB := '[]'::jsonb;
    v_early  JSONB := '[]'::jsonb;
    r        RECORD;
    l        RECORD;
BEGIN
    -- die Zuordnung ist teuer: nur, wenn es zu einem Eingang ueberhaupt eine gleich hohe Abbuchung gibt
    IF NOT EXISTS (
        SELECT 1 FROM finance.fn_statement_lines(p_cut, p_lines) i
        WHERE i.amt > 0 AND (EXISTS (SELECT 1 FROM finance.fn_statement_lines(p_cut, p_lines) o
                                     WHERE o.amt = -i.amt AND i.real_d - o.real_d BETWEEN 0 AND v_days)
              OR EXISTS (SELECT 1 FROM finance.transactions t WHERE t.account_id = p_account AND t.amount = -i.amt
                         AND t.recurring_payment_id IS NOT NULL AND i.real_d - t.transaction_date BETWEEN 0 AND v_days))) THEN
        RETURN jsonb_build_object('lines', p_lines, 'returned', '[]'::jsonb, 'earlier', '[]'::jsonb);
    END IF;
    v_match := finance.fn_statement_match(p_account, p_cut, p_period_end, p_lines);

    FOR r IN SELECT o.idx, o.d, o.real_d, o.amt, o.iban,
                    ' ' || lower(concat_ws(' ', o.line->>'counterparty', o.line->>'purpose')) || ' ' AS txt
             FROM finance.fn_statement_lines(p_cut, p_lines) o
             WHERE o.amt > 0 AND COALESCE(o.kind, 'cash') = 'cash'
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_match->'matched') m WHERE (m->>'line_idx')::int = o.idx)
               AND NOT EXISTS (SELECT 1 FROM finance.accounts a WHERE a.account_number = o.iban)
             ORDER BY o.real_d, o.idx LOOP
        SELECT o.idx, o.real_d, m.e INTO l
        FROM finance.fn_statement_lines(p_cut, p_lines) o
        CROSS JOIN LATERAL (SELECT NULLIF(lower(btrim(o.line->>'counterparty')), '') AS cp) c
        CROSS JOIN LATERAL (
            -- nach einer Nachholung steht der Termin vielleicht an der anderen der beiden gleichen Zeilen
            SELECT x.e FROM jsonb_array_elements(v_match->'matched') x(e)
            JOIN finance.fn_statement_lines(p_cut, p_lines) s ON s.idx = (x.e->>'line_idx')::int
            JOIN finance.recurring_payments rp ON rp.id = (x.e->>'recurring_payment_id')::int AND rp.target_account_id IS NULL
            WHERE s.amt = o.amt AND s.iban IS NOT DISTINCT FROM o.iban
              AND NULLIF(lower(btrim(s.line->>'counterparty')), '') IS NOT DISTINCT FROM c.cp
            ORDER BY s.idx <> o.idx, s.idx LIMIT 1) m
        WHERE o.amt = -r.amt AND COALESCE(o.kind, 'cash') = 'cash' AND r.real_d - o.real_d BETWEEN 0 AND v_days AND o.idx <> ALL (v_used)
          AND (COALESCE(o.iban = r.iban, false) OR position(' ' || c.cp || ' ' IN r.txt) > 0)
        ORDER BY o.real_d DESC, o.idx DESC LIMIT 1;
        IF l.idx IS NOT NULL AND l.e->>'kind' <> 'booked' THEN
            v_used  := v_used || l.idx || r.idx;
            v_pairs := v_pairs || jsonb_build_object('line_idx', l.idx, 'return_idx', r.idx, 'name', l.e->>'name', 'amount', -r.amt,
                           'paid_on', l.real_d, 'returned_on', r.real_d,
                           'recurring_payment_id', l.e->'recurring_payment_id', 'due_date', l.e->'due_date');
        ELSE
            v_early := v_early || COALESCE((
                SELECT jsonb_build_object('name', rp.name, 'amount', t.amount, 'paid_on', t.transaction_date, 'returned_on', r.real_d)
                FROM finance.transactions t JOIN finance.recurring_payments rp ON rp.id = t.recurring_payment_id AND rp.target_account_id IS NULL
                WHERE t.account_id = p_account AND t.amount = -r.amt AND r.real_d - t.transaction_date BETWEEN 0 AND v_days
                  AND (t.id = (l.e->>'transaction_id')::int
                       OR EXISTS (SELECT 1 FROM finance.recurring_payment_keys k WHERE k.key_type = 'counterparty_iban' AND k.key_value = r.iban
                                    AND k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(rp.id)))
                       OR finance.fn_statement_names(rp.name, r.txt))
                ORDER BY t.transaction_date DESC, t.id DESC LIMIT 1), '[]'::jsonb);
        END IF;
    END LOOP;

    IF cardinality(v_used) > 0 THEN
        SELECT jsonb_agg(CASE WHEN o::int = ANY (v_used)
                              THEN e || '{"kind":"returned"}'::jsonb
                                   || COALESCE((SELECT jsonb_build_object('returned', p - ARRAY['line_idx', 'return_idx', 'name', 'paid_on'])
                                                FROM jsonb_array_elements(v_pairs) p WHERE (p->>'line_idx')::int = o::int), '{}'::jsonb)
                              ELSE e END ORDER BY o)
        INTO v_lines FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS x(e, o);
        v_again := finance.fn_statement_match(p_account, p_cut, p_period_end, v_lines);
        SELECT jsonb_agg(p.e || jsonb_build_object('open', NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_again->'matched') n
                   WHERE n->'recurring_payment_id' = p.e->'recurring_payment_id' AND n->'due_date' = p.e->'due_date')))
        INTO v_pairs FROM jsonb_array_elements(v_pairs) p(e);
    END IF;
    RETURN jsonb_build_object('lines', v_lines, 'returned', v_pairs, 'earlier', v_early);
END;
$$;

-- fn_recurring_kept_open (READ, STABLE): bleibt dieser Termin nach einer Ruecklastschrift offen? Nur finance.returned_payment_open_days
--   lang ab der Rueckgabe, gerechnet zum Stichtag p_date; danach gilt er wie jeder andere als erledigt (fn_reconcile_open_due).
CREATE OR REPLACE FUNCTION finance.fn_recurring_kept_open(p_recurring_payment_id int, p_due_date date, p_date date)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM finance.bank_statements s, jsonb_array_elements(s.returned) x
                   WHERE (x->>'recurring_payment_id')::int = p_recurring_payment_id AND (x->>'due_date')::date = p_due_date
                     AND p_date - (x->>'returned_on')::date <= core.fn_config_require('finance', 'finance', 'returned_payment_open_days')::int);
$$;

-- fn_statement_retried (READ, STABLE): Schritt von fn_statement_match: die Nachholung einer zurueckgegebenen Zahlung. Der Termin liegt
--   dann ausserhalb des Fensters der anderen Stufen. Kandidaten: offene Rueckgaben frueherer Auszuege (bank_statements.returned) und
--   desselben Auszugs (Zeilen mit returned), soweit der Termin noch offen und ohne Treffer ist. Treffer nur bei gleichem Betrag wie der
--   Termin oder die zurueckgegebene Abbuchung, ab dem Tag der Rueckgabe, und bekanntem Schluessel oder Namen.
--   RUECKGABE: p_matched samt neuer Treffer (stage R, kind recurring).
CREATE OR REPLACE FUNCTION finance.fn_statement_retried(p_account int, p_cut date, p_period_end date, p_lines jsonb, p_matched jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_new JSONB := '[]'::jsonb;
    o     RECORD;
    l     RECORD;
BEGIN
    FOR o IN SELECT rp.id, rp.name, x.due_date AS due, max(x.returned_on) AS back, min(x.amount) AS returned_amount,
                    round(COALESCE(finance.fn_recurring_occurrence_amount(rp.id, x.due_date), rp.amount), 2) AS expected
             FROM (SELECT e FROM finance.bank_statements s, jsonb_array_elements(s.returned) e WHERE s.account_id = p_account
                   UNION ALL
                   SELECT z.line->'returned' FROM finance.fn_statement_lines(p_cut, p_lines) z WHERE z.line ? 'returned') u
             CROSS JOIN LATERAL jsonb_to_record(u.e) AS x(recurring_payment_id int, due_date date, amount numeric, returned_on date)
             JOIN finance.recurring_payments rp ON rp.id = x.recurring_payment_id
             WHERE EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(x.due_date, x.due_date) d WHERE d.recurring_payment_id = rp.id)
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m
                               WHERE (m->>'recurring_payment_id')::int = rp.id AND (m->>'due_date')::date = x.due_date)
             GROUP BY rp.id, rp.name, rp.amount, x.due_date
             ORDER BY x.due_date, rp.id LOOP
        SELECT z.idx, z.d, z.amt INTO l FROM finance.fn_statement_lines(p_cut, p_lines) z
        WHERE COALESCE(z.kind, 'cash') = 'cash' AND z.amt IN (o.expected, o.returned_amount) AND z.real_d >= o.back
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched || v_new) m WHERE (m->>'line_idx')::int = z.idx)
          AND (EXISTS (SELECT 1 FROM finance.recurring_payment_keys k WHERE k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(o.id))
                         AND ((k.key_type = 'counterparty_iban' AND k.key_value = z.iban) OR (k.key_type = 'sepa_mandate' AND k.key_value = z.mkey)))
               OR finance.fn_statement_names(o.name, lower(concat_ws(' ', z.line->>'counterparty', z.line->>'purpose'))))
        ORDER BY z.d, z.idx LIMIT 1;
        IF l.idx IS NOT NULL THEN
            v_new := v_new || jsonb_build_object('line_idx', l.idx, 'stage', 'R', 'kind', 'recurring', 'recurring_payment_id', o.id,
                'due_date', o.due, 'line_date', l.d, 'amount', l.amt, 'expected', o.expected, 'name', o.name, 'side', 'source');
        END IF;
    END LOOP;
    RETURN p_matched || v_new;
END;
$$;
