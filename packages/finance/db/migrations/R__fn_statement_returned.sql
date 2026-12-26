-- ============================================================
-- fn_statement_returned (READ, STABLE, RAISE-frei) -- Ruecklastschrift: eine Zahlung ging ab und kam auf demselben Konto zurueck
--   Anlass ist ein Eingang ohne eigenen Treffer; Eingaenge eigener Konten sind Uebertraege und nie einer. Dazu passt eine gleich hohe
--   Zahlung eines Dauerauftrags ohne eigenes Zielkonto, hoechstens finance.returned_payment_days davor:
--     1. eine Abbuchung dieses Auszugs vom selben Gegenkonto (IBAN) oder mit dessen Namen im Text, oder eine schon gebuchte Zahlung
--        mit bekanntem Schluessel oder Namen im Text;
--     2. sonst ein offener Termin, dessen Abbuchung vor dem Schnitt lag: ihre Buchung ist storniert (der Weg aus earlier).
--   Von mehreren Terminen gilt der mit demselben Mandat, dann der, dessen Name am besten im Text steht. Passen danach noch
--   verschiedene gleich gut, bleibt der Eingang ein Eingang und steht in unclear: Raten truege den falschen Termin als offen ein.
--   Ein Paar bekommt kind returned: keine Zuordnung, kein Alltag. Abbuchung und Eingang heben sich auf; beim offenen Termin gleicht
--   der Eingang die Abweichung aus, die das Storno am Schnitt hinterlaesst. Eine der Zeilen traegt dazu returned
--   {recurring_payment_id, due_date, amount, returned_on} fuer fn_statement_retried.
--   Ist die Zahlung schon gebucht (frueherer Auszug, Knopf, Chat), bleibt die Zeile, wie sie ist, und steht in earlier: storniert
--   wird nur auf Wunsch des Nutzers.
--   Eingabe: p_account, p_cut, p_period_end, p_lines (wie fn_statement_match).
--   RUECKGABE: {lines (p_lines, Paare markiert), returned [{line_idx (NULL = Abbuchung vor dem Schnitt), return_idx,
--   recurring_payment_id, due_date, name, amount, paid_on (NULL wie line_idx), returned_on, open (keine andere Zeile traegt den
--   Termin)}], earlier [{name, amount, paid_on, returned_on}], unclear [{names, amount, returned_on}]}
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
    v_unsure JSONB := '[]'::jsonb;
    r        RECORD;
    k        RECORD;
BEGIN
    -- die Zuordnung ist teuer: nur, wenn es zu einem Eingang ueberhaupt eine gleich hohe Zahlung gibt
    IF NOT EXISTS (
        SELECT 1 FROM finance.fn_statement_lines(p_cut, p_lines) i
        WHERE i.amt > 0 AND (EXISTS (SELECT 1 FROM finance.fn_statement_lines(p_cut, p_lines) o
                                     WHERE o.amt = -i.amt AND i.real_d - o.real_d BETWEEN 0 AND v_days)
              OR EXISTS (SELECT 1 FROM finance.transactions t WHERE t.account_id = p_account AND t.amount = -i.amt
                         AND t.recurring_payment_id IS NOT NULL AND i.real_d - t.transaction_date BETWEEN 0 AND v_days)
              OR EXISTS (SELECT 1 FROM finance.fn_statement_returned_due(p_account, p_cut, i.real_d, i.amt, v_days)))) THEN
        RETURN jsonb_build_object('lines', p_lines, 'returned', '[]'::jsonb, 'earlier', '[]'::jsonb, 'unclear', '[]'::jsonb);
    END IF;
    v_match := finance.fn_statement_match(p_account, p_cut, p_period_end, p_lines);

    FOR r IN SELECT o.idx, o.real_d, o.amt, o.iban, o.mkey,
                    ' ' || lower(concat_ws(' ', o.line->>'counterparty', o.line->>'purpose')) || ' ' AS txt
             FROM finance.fn_statement_lines(p_cut, p_lines) o
             WHERE o.amt > 0 AND COALESCE(o.kind, 'cash') = 'cash'
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_match->'matched') m WHERE (m->>'line_idx')::int = o.idx)
               AND NOT EXISTS (SELECT 1 FROM finance.accounts a WHERE a.account_number = o.iban)
             ORDER BY o.real_d, o.idx LOOP
        WITH zeile AS (   -- Abbuchungen dieses Auszugs, tx = schon gebucht
            SELECT o.idx, (m.e->>'transaction_id')::int AS tx, (m.e->>'recurring_payment_id')::int AS rp, (m.e->>'due_date')::date AS due,
                   o.real_d AS d, o.mkey
            FROM finance.fn_statement_lines(p_cut, p_lines) o
            CROSS JOIN LATERAL (SELECT NULLIF(lower(btrim(o.line->>'counterparty')), '') AS cp) c
            CROSS JOIN LATERAL (
                -- nach einer Nachholung steht der Termin vielleicht an der anderen der beiden gleichen Zeilen
                SELECT x.e FROM jsonb_array_elements(v_match->'matched') x(e)
                JOIN finance.fn_statement_lines(p_cut, p_lines) s ON s.idx = (x.e->>'line_idx')::int
                WHERE x.e->>'recurring_payment_id' IS NOT NULL AND s.amt = o.amt AND s.iban IS NOT DISTINCT FROM o.iban
                  AND NULLIF(lower(btrim(s.line->>'counterparty')), '') IS NOT DISTINCT FROM c.cp
                ORDER BY s.idx <> o.idx, s.idx LIMIT 1) m
            WHERE o.amt = -r.amt AND COALESCE(o.kind, 'cash') = 'cash' AND r.real_d - o.real_d BETWEEN 0 AND v_days AND o.idx <> ALL (v_used)
              AND (COALESCE(o.iban = r.iban, false) OR position(' ' || c.cp || ' ' IN r.txt) > 0)
              AND COALESCE(o.mkey = r.mkey, true)
        ), kand AS (
            SELECT 1 AS stufe, z.idx, z.tx, z.rp, z.due, z.d, z.mkey, true AS fest FROM zeile z WHERE z.tx IS NULL
            UNION ALL
            SELECT 1, NULL, t.id, t.recurring_payment_id, t.recurring_due_date, t.transaction_date, z.mkey, z.tx IS NOT NULL
            FROM finance.transactions t LEFT JOIN zeile z ON z.tx = t.id
            WHERE t.account_id = p_account AND t.amount = -r.amt AND t.recurring_payment_id IS NOT NULL
              AND r.real_d - t.transaction_date BETWEEN 0 AND v_days
            UNION ALL
            SELECT 2, NULL, NULL, o.recurring_payment_id, o.due_date, o.due_date, NULL, false
            FROM finance.fn_statement_returned_due(p_account, p_cut, r.real_d, r.amt, v_days) o
            WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_match->'matched') m
                              WHERE (m->>'recurring_payment_id')::int = o.recurring_payment_id AND (m->>'due_date')::date = o.due_date)
        ), gut AS (
            SELECT x.*, rp.name, dense_rank() OVER (ORDER BY x.stufe, NOT s.mandat, s.woerter DESC) AS rang
            FROM kand x
            JOIN finance.recurring_payments rp ON rp.id = x.rp AND rp.target_account_id IS NULL
            CROSS JOIN LATERAL (
                SELECT COALESCE(x.mkey = r.mkey, false) OR COALESCE(bool_or(q.key_type = 'sepa_mandate' AND q.key_value = r.mkey), false) AS mandat,
                       COALESCE(bool_or(q.key_type = 'counterparty_iban' AND q.key_value = r.iban), false) AS konto,
                       (SELECT count(*) FROM regexp_split_to_table(rp.name, '\s+') w WHERE finance.fn_statement_names(w, r.txt)) AS woerter
                FROM finance.recurring_payment_keys q WHERE q.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(rp.id))) s
            WHERE x.fest OR s.mandat OR s.konto OR s.woerter > 0
        )
        SELECT count(DISTINCT (g.rp, g.due)) AS n, string_agg(DISTINCT g.name, ', ') AS names,
               (array_agg(to_jsonb(g) ORDER BY g.d DESC, g.idx DESC NULLS LAST, g.tx DESC))[1] AS e
        INTO k FROM gut g WHERE g.rang = 1;
        CONTINUE WHEN k.n = 0;
        IF k.n > 1 THEN
            v_unsure := v_unsure || jsonb_build_object('names', k.names, 'amount', r.amt, 'returned_on', r.real_d);
        ELSIF k.e->>'tx' IS NOT NULL THEN
            v_early := v_early || jsonb_build_object('name', k.e->'name', 'amount', -r.amt, 'paid_on', k.e->'d', 'returned_on', r.real_d);
        ELSE
            v_used  := v_used || array_remove(ARRAY[r.idx, (k.e->>'idx')::int], NULL);
            v_pairs := v_pairs || jsonb_build_object('line_idx', k.e->'idx', 'return_idx', r.idx, 'name', k.e->'name', 'amount', -r.amt,
                           'paid_on', CASE WHEN k.e->>'idx' IS NOT NULL THEN k.e->'d' END, 'returned_on', r.real_d,
                           'recurring_payment_id', k.e->'rp', 'due_date', k.e->'due');
        END IF;
    END LOOP;

    IF jsonb_array_length(v_pairs) > 0 THEN
        SELECT jsonb_agg(CASE WHEN o::int = ANY (v_used)
                              THEN e || '{"kind":"returned"}'::jsonb
                                   || COALESCE((SELECT jsonb_build_object('returned', p - ARRAY['line_idx', 'return_idx', 'name', 'paid_on'])
                                                FROM jsonb_array_elements(v_pairs) p WHERE COALESCE(p->>'line_idx', p->>'return_idx')::int = o::int), '{}'::jsonb)
                              ELSE e END ORDER BY o)
        INTO v_lines FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS x(e, o);
        v_again := finance.fn_statement_match(p_account, p_cut, p_period_end, v_lines);
        SELECT jsonb_agg(p.e || jsonb_build_object('open', NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_again->'matched') n
                   WHERE n->'recurring_payment_id' = p.e->'recurring_payment_id' AND n->'due_date' = p.e->'due_date')))
        INTO v_pairs FROM jsonb_array_elements(v_pairs) p(e);
    END IF;
    RETURN jsonb_build_object('lines', v_lines, 'returned', v_pairs, 'earlier', v_early, 'unclear', v_unsure);
END;
$$;

-- fn_statement_returned_due (READ, STABLE): offene Termine dieses Kontos ueber p_amount, faellig hoechstens p_days vor der Rueckgabe
--   p_back und bis zum Schnitt: die Abbuchung eines spaeteren laege in diesem Auszug.
CREATE OR REPLACE FUNCTION finance.fn_statement_returned_due(p_account int, p_cut date, p_back date, p_amount numeric, p_days int)
RETURNS TABLE(recurring_payment_id int, due_date date) LANGUAGE sql STABLE AS $$
    SELECT d.recurring_payment_id, d.due_date
    FROM finance.fn_recurring_due_open(p_back - p_days, p_back) d
    JOIN finance.recurring_payments r ON r.id = d.recurring_payment_id
    WHERE r.account_id = p_account AND r.target_account_id IS NULL AND d.due_date <= p_cut
      AND round(COALESCE(finance.fn_recurring_occurrence_amount(r.id, d.due_date), r.amount), 2) = -p_amount;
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
