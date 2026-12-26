-- ============================================================
-- fn_statement_returned (READ, STABLE, RAISE-frei) -- Ruecklastschrift: eine Zahlung ging ab und kam auf demselben Konto zurueck
--   Anlass ist ein Eingang ohne eigenen Treffer; Eingaenge eigener Konten sind Uebertraege und nie einer. Infrage kommt jede gleich
--   hohe Zahlung ohne eigenes Zielkonto, hoechstens finance.returned_payment_days davor, ausser ihr Empfaenger ist nachweislich ein
--   anderer: Abbuchungen dieses Auszugs, gebuchte Zahlungen, einmalige Ausgaben und (stufe 2) vor dem Schnitt stornierte Buchungen.
--   Ein Ergebnis gibt es nur, wenn fuer einen Dauerauftrag darunter etwas spricht: Mandat, IBAN, Empfaenger oder ein ganzes Wort.
--   Jede Zahlung kommt hoechstens einmal zurueck. Von mehreren gilt die mit demselben Mandat (gegen alle, deren eigenes bekannt ist),
--   dann die, deren Name im Text steht, aber nur gegen Abbuchungen dieses Auszugs: Den Banktext gebuchter Zahlungen merkt sich
--   niemand, dort koennte dasselbe Wort gestanden haben. Dann gilt die stornierte, denn das Storno war die Antwort des Nutzers; von
--   zwei Terminen desselben Dauerauftrags der spaetere. Bleiben mehrere und gibt es genau so viele solche Eingaenge, kamen alle
--   zurueck. Sonst bleibt der Eingang ein Eingang und steht in unclear: lieber alle nennen als zum Storno der falschen raten. Eine
--   einmalige Zahlung als Ergebnis bleibt ohne Hinweis.
--   Ein Paar bekommt kind returned: keine Zuordnung, kein Alltag. Abbuchung und Eingang heben sich auf; beim offenen Termin gleicht
--   der Eingang die Abweichung aus, die das Storno am Schnitt hinterlaesst. Eine der Zeilen traegt dazu returned
--   {recurring_payment_id, due_date, amount, returned_on} fuer fn_statement_retried.
--   Ist die Zahlung schon gebucht (frueherer Auszug, Knopf, Chat), bleibt die Zeile, wie sie ist, und steht in earlier: storniert
--   wird nur auf Wunsch des Nutzers.
--   Eingabe: p_account, p_cut, p_period_end, p_lines (wie fn_statement_match).
--   RUECKGABE: {lines (p_lines, Paare markiert), returned [{line_idx (NULL = Abbuchung vor dem Schnitt), return_idx,
--   recurring_payment_id, due_date, name, amount, paid_on (NULL wie line_idx), returned_on, open (keine andere Zeile traegt den
--   Termin)}], earlier [{name, amount, paid_on, returned_on}], unclear [{names, amount, returned_on, voided (keine von
--   ihnen ist gebucht), booked (Namen derer, bei denen Storno und neues Einlesen hilft: gebucht vor dem Schnitt; sonst NULL)}]}
--   Tests: tests/db/finance/test_fn_statement_returned.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_returned(p_account int, p_cut date, p_period_end date, p_lines jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_days   INT := core.fn_config_require('finance', 'finance', 'returned_payment_days')::int;
    c_trenner CONSTANT TEXT := '[\s,.;:/()_+&-]+';   -- wie fn_statement_names
    v_match  JSONB;
    v_again  JSONB;
    v_lines  JSONB := p_lines;
    v_hits   JSONB := '[]'::jsonb;   -- Eingang samt Zahlung: {return_idx, returned_on, k, idx, tx, rp, due, d, name}; rp NULL = einmalige Zahlung
    v_new    JSONB;
    v_used   INT[];
    v_pairs  JSONB;
    v_early  JSONB;
    v_unsure JSONB;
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

    LOOP   -- wiederholt: ein Treffer nimmt den noch unklaren Eingaengen eine der moeglichen Zahlungen
    v_unsure := '[]'::jsonb;
    v_new := v_hits;
    FOR r IN SELECT o.idx, o.real_d, o.amt, o.iban, o.mkey, o.line->>'counterparty' AS cp,
                    ' ' || lower(concat_ws(' ', o.line->>'counterparty', o.line->>'purpose')) || ' ' AS txt
             FROM finance.fn_statement_lines(p_cut, p_lines) o
             WHERE o.amt > 0 AND COALESCE(o.kind, 'cash') = 'cash'
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_match->'matched') m WHERE (m->>'line_idx')::int = o.idx)
               AND NOT EXISTS (SELECT 1 FROM finance.accounts a WHERE a.account_number = o.iban)
               AND NOT v_hits @> jsonb_build_array(jsonb_build_object('return_idx', o.idx))
             ORDER BY o.real_d, o.idx LOOP
        WITH offen AS (   -- stornierte Buchungen vor dem Schnitt
            SELECT o.recurring_payment_id AS rp, o.due_date AS due FROM finance.fn_statement_returned_due(p_account, p_cut, r.real_d, r.amt, v_days) o
        ), zeile AS (   -- Abbuchungen dieses Auszugs, tx = schon gebucht, rp NULL = kein Dauerauftrag
            SELECT o.idx, (m.e->>'transaction_id')::int AS tx, (m.e->>'recurring_payment_id')::int AS rp, (m.e->>'due_date')::date AS due,
                   o.real_d AS d, o.mkey, COALESCE(NULLIF(btrim(o.line->>'counterparty'), ''), o.line->>'purpose') AS name,
                   -- traegt die Zeile den Termin einer stornierten Buchung, kann auch die gemeint sein, und deren Banktext fehlt
                   CASE WHEN NOT EXISTS (SELECT 1 FROM offen f WHERE f.rp = (m.e->>'recurring_payment_id')::int AND f.due = (m.e->>'due_date')::date)
                        THEN lower(concat_ws(' ', o.line->>'counterparty', o.line->>'purpose')) END AS txt,
                   COALESCE(o.iban = r.iban, false) OR COALESCE(position(' ' || c.cp || ' ' IN r.txt) > 0, false) AS fest
            FROM finance.fn_statement_lines(p_cut, p_lines) o
            CROSS JOIN LATERAL (SELECT NULLIF(lower(btrim(o.line->>'counterparty')), '') AS cp) c
            LEFT JOIN LATERAL (
                -- nach einer Nachholung steht der Termin vielleicht an der anderen der beiden gleichen Zeilen; dann liegt eine Rueckgabe
                -- dazwischen. Sonst sind es zwei Zahlungen, und die ohne Termin ist eine eigene.
                SELECT x.e FROM jsonb_array_elements(v_match->'matched') x(e)
                JOIN finance.fn_statement_lines(p_cut, p_lines) s ON s.idx = (x.e->>'line_idx')::int
                WHERE x.e->>'recurring_payment_id' IS NOT NULL AND s.amt = o.amt AND s.iban IS NOT DISTINCT FROM o.iban
                  AND NULLIF(lower(btrim(s.line->>'counterparty')), '') IS NOT DISTINCT FROM c.cp
                  AND (s.idx = o.idx OR EXISTS (SELECT 1 FROM finance.fn_statement_lines(p_cut, p_lines) i
                                                WHERE i.amt = r.amt AND i.real_d BETWEEN LEAST(s.real_d, o.real_d) AND GREATEST(s.real_d, o.real_d)))
                ORDER BY s.idx <> o.idx, s.idx LIMIT 1) m ON true
            WHERE o.amt = -r.amt AND COALESCE(o.kind, 'cash') = 'cash' AND r.real_d - o.real_d BETWEEN 0 AND v_days
              AND (COALESCE(o.iban = r.iban, false) OR position(' ' || c.cp || ' ' IN r.txt) > 0
                   OR ((o.iban IS NULL OR r.iban IS NULL) AND (c.cp IS NULL OR r.cp IS NULL)))   -- nichts zu vergleichen
              AND COALESCE(o.mkey = r.mkey, true)
        ), kand AS (
            SELECT 'l' || z.idx AS k, 1 AS stufe, z.idx, z.tx, z.rp, z.due, z.d, z.mkey, z.txt, z.name, z.fest
            FROM zeile z WHERE z.tx IS NULL
            UNION ALL
            SELECT 't' || t.id, 1, NULL, t.id, t.recurring_payment_id, t.recurring_due_date, t.transaction_date, z.mkey, z.txt,
                   t.description, COALESCE(z.fest, false)
            FROM finance.transactions t LEFT JOIN zeile z ON z.tx = t.id
            WHERE t.account_id = p_account AND t.amount = -r.amt AND r.real_d - t.transaction_date BETWEEN 0 AND v_days
              AND (t.recurring_payment_id IS NOT NULL
                   -- einmalige Zahlung von Hand (wie hand in fn_statement_match), deren Zeile nicht schon oben steht
                   OR (t.interest_period_end IS NULL AND t.holding_id IS NULL AND t.group_id IS NULL AND t.bank_statement_id IS NULL
                       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_match->'matched') m WHERE (m->>'transaction_id')::int = t.id)))
            UNION ALL
            SELECT 'a' || a.id, 2, NULL, NULL, NULL, NULL, t.transaction_date, NULL, NULL, t.description, false
            FROM finance.transaction_audit a
            CROSS JOIN LATERAL jsonb_to_record(a.payload) AS t(account_id int, amount numeric, transaction_date date, description text,
                recurring_payment_id int, interest_period_end date, holding_id int, group_id uuid, bank_statement_id int)
            WHERE t.account_id = p_account AND t.amount = -r.amt AND t.transaction_date BETWEEN r.real_d - v_days AND LEAST(r.real_d, p_cut)
              AND COALESCE(t.recurring_payment_id, t.holding_id, t.bank_statement_id) IS NULL AND t.interest_period_end IS NULL AND t.group_id IS NULL
            UNION ALL   -- groessere einmalige Ausgaben frueherer Auszuege stecken in deren Rest, gemerkt sind Empfaenger, Tag und Betrag
            SELECT 'e' || x.id, 1, NULL, NULL, NULL, NULL, x.expense_date, NULL, NULL, x.payee, false
            FROM finance.statement_expenses x JOIN finance.bank_statements s ON s.id = x.statement_id
            WHERE s.account_id = p_account AND x.amount = -r.amt AND r.real_d - x.expense_date BETWEEN 0 AND v_days
              AND (r.cp IS NULL OR position(' ' || lower(btrim(x.payee)) || ' ' IN r.txt) > 0)
            UNION ALL
            SELECT 'd' || o.rp || o.due, 2, NULL, NULL, o.rp, o.due, o.due, NULL, NULL, NULL, false
            FROM offen o WHERE NOT EXISTS (SELECT 1 FROM zeile z WHERE z.rp = o.rp AND z.due = o.due)
        ), gut AS (
            SELECT x.k, x.stufe, x.idx, x.tx, x.rp, x.due, x.d, COALESCE(rp.name, x.name) AS name, s.mandat, s.anderes, x.txt,
                   x.fest OR s.mandat OR s.konto OR EXISTS (SELECT 1 FROM regexp_split_to_table(lower(rp.name), c_trenner) w
                                                            WHERE finance.fn_statement_names(w, r.txt) AND w = ANY (regexp_split_to_array(r.txt, c_trenner))) AS beleg
            FROM kand x
            LEFT JOIN finance.recurring_payments rp ON rp.id = x.rp
            CROSS JOIN LATERAL (
                SELECT COALESCE(x.mkey = r.mkey, false) OR COALESCE(bool_or(q.key_type = 'sepa_mandate' AND q.key_value = r.mkey), false) AS mandat,
                       x.mkey IS NOT NULL OR COALESCE(bool_or(q.key_type = 'sepa_mandate'), false) AS anderes,
                       COALESCE(bool_or(q.key_type = 'counterparty_iban' AND q.key_value = r.iban), false) AS konto,
                       COALESCE(bool_or(q.key_type = 'counterparty_iban'), false) AND r.iban IS NOT NULL AS bekannt
                FROM finance.recurring_payment_keys q WHERE q.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(rp.id))) s
            WHERE rp.target_account_id IS NULL AND (x.fest OR s.mandat OR s.konto OR NOT s.bekannt)
              AND NOT v_new @> jsonb_build_array(jsonb_build_object('k', x.k))
        ), reihe AS (
            -- das Mandat schliesst nur aus, wessen eigenes bekannt ist: Zwei Zahlungen koennen sich eines teilen, gespeichert ist es bei einer
            SELECT g.*, dense_rank() OVER (ORDER BY NOT g.mandat AND g.anderes AND EXISTS (SELECT 1 FROM gut b WHERE b.mandat), (
                SELECT count(DISTINCT w) FROM regexp_split_to_table(lower(g.name), c_trenner) w
                WHERE finance.fn_statement_names(w, r.txt) AND w = ANY (regexp_split_to_array(r.txt, c_trenner))
                  AND NOT EXISTS (SELECT 1 FROM gut a WHERE a.k <> g.k AND (a.rp = g.rp) IS NOT TRUE   -- txt NULL = Banktext unbekannt
                                  AND COALESCE(w = ANY (regexp_split_to_array(a.txt, c_trenner)), true))) DESC, g.stufe DESC) AS rang
            FROM gut g WHERE EXISTS (SELECT 1 FROM gut b WHERE b.beleg AND b.rp IS NOT NULL)
        )
        SELECT count(DISTINCT COALESCE(g.rp::text, g.k)) FILTER (WHERE e.echt) AS n, bool_and(g.stufe = 2) AS voided,
               string_agg(DISTINCT g.name, ', ') AS names,
               string_agg(DISTINCT g.name, ', ') FILTER (WHERE g.tx IS NOT NULL AND g.d <= p_cut) AS booked,
               jsonb_agg(to_jsonb(g) - ARRAY['stufe', 'mandat', 'anderes', 'txt', 'rang', 'beleg']
                         ORDER BY g.d DESC, g.idx DESC NULLS LAST, g.tx DESC, g.rp) AS cand
        INTO k FROM reihe g CROSS JOIN (SELECT bool_or(b.rp IS NOT NULL) AS echt FROM reihe b WHERE b.rang = 1) e WHERE g.rang = 1;
        CONTINUE WHEN k.n = 0;
        IF k.n > 1 THEN
            v_unsure := v_unsure || jsonb_build_object('names', k.names, 'amount', r.amt, 'returned_on', r.real_d, 'return_idx', r.idx,
                                                       'cand', k.cand, 'voided', k.voided, 'booked', k.booked);
        ELSE
            v_new := v_new || (k.cand->0 || jsonb_build_object('return_idx', r.idx, 'returned_on', r.real_d, 'amount', -r.amt));
        END IF;
    END LOOP;
    IF v_new = v_hits THEN   -- nichts Neues: gleich viele Eingaenge wie moegliche Zahlungen gehoeren zusammen, der Reihe nach
        SELECT v_hits || jsonb_agg(z.zahlung || jsonb_build_object('return_idx', u.e->'return_idx', 'returned_on', u.e->'returned_on', 'amount', -(u.e->>'amount')::numeric))
        INTO v_new
        FROM (SELECT x.e->'cand' AS cand FROM jsonb_array_elements(v_unsure) x(e)
              GROUP BY 1 HAVING count(*) = jsonb_array_length(x.e->'cand') ORDER BY 1 LIMIT 1) s
        CROSS JOIN LATERAL (SELECT y.e, row_number() OVER (ORDER BY y.o DESC) AS nr FROM jsonb_array_elements(v_unsure) WITH ORDINALITY y(e, o)
                            WHERE y.e->'cand' = s.cand) u
        JOIN LATERAL jsonb_array_elements(s.cand) WITH ORDINALITY z(zahlung, nr) ON z.nr = u.nr;
    END IF;
    EXIT WHEN v_new IS NULL;
    v_hits := v_new;
    END LOOP;

    SELECT COALESCE(jsonb_agg(jsonb_build_object('name', h->'name', 'amount', h->'amount', 'paid_on', h->'d', 'returned_on', h->'returned_on') ORDER BY o)
                        FILTER (WHERE h->>'rp' IS NOT NULL AND h->>'tx' IS NOT NULL), '[]'::jsonb),
           COALESCE(jsonb_agg(jsonb_build_object('line_idx', h->'idx', 'return_idx', h->'return_idx', 'name', h->'name', 'amount', h->'amount',
                        'paid_on', CASE WHEN h->>'idx' IS NOT NULL THEN h->'d' END, 'returned_on', h->'returned_on',
                        'recurring_payment_id', h->'rp', 'due_date', h->'due') ORDER BY o) FILTER (WHERE h->>'rp' IS NOT NULL AND h->>'tx' IS NULL), '[]'::jsonb)
    INTO v_early, v_pairs FROM jsonb_array_elements(v_hits) WITH ORDINALITY AS x(h, o);
    v_used := ARRAY(SELECT i::int FROM jsonb_array_elements(v_pairs) p, unnest(ARRAY[p->>'line_idx', p->>'return_idx']) i WHERE i IS NOT NULL);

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
    RETURN jsonb_build_object('lines', v_lines, 'returned', v_pairs, 'earlier', v_early,
        'unclear', (SELECT COALESCE(jsonb_agg(u - ARRAY['return_idx', 'cand'] ORDER BY o), '[]'::jsonb) FROM jsonb_array_elements(v_unsure) WITH ORDINALITY AS x(u, o)));
END;
$$;

-- fn_statement_returned_due (READ, STABLE): offene Termine, deren Buchung ueber p_amount storniert ist. Ihr Tag liegt hoechstens p_days
--   vor der Rueckgabe p_back und nicht nach dem Schnitt: eine spaetere Abbuchung steht auf diesem Auszug. Ein offener Termin allein
--   reicht nicht (ein Guthaben desselben Empfaengers waere sonst eine Rueckgabe), und eine Buchung, deren Rueckgabe ein frueherer
--   Auszug schon gemerkt hat, zaehlt nicht noch einmal.
CREATE OR REPLACE FUNCTION finance.fn_statement_returned_due(p_account int, p_cut date, p_back date, p_amount numeric, p_days int)
RETURNS TABLE(recurring_payment_id int, due_date date) LANGUAGE sql STABLE AS $$
    SELECT DISTINCT d.recurring_payment_id, d.due_date
    FROM finance.transaction_audit a
    CROSS JOIN LATERAL jsonb_to_record(a.payload) AS t(account_id int, amount numeric, transaction_date date, recurring_payment_id int, recurring_due_date date)
    CROSS JOIN LATERAL finance.fn_recurring_due_open(t.recurring_due_date, t.recurring_due_date) d
    WHERE t.account_id = p_account AND t.amount = -p_amount AND t.transaction_date BETWEEN p_back - p_days AND LEAST(p_back, p_cut)
      AND d.recurring_payment_id = t.recurring_payment_id
      AND NOT EXISTS (SELECT 1 FROM finance.bank_statements s, jsonb_array_elements(s.returned) x
                      WHERE s.account_id = p_account AND (x->>'recurring_payment_id')::int = d.recurring_payment_id
                        AND (x->>'due_date')::date = d.due_date AND (x->>'returned_on')::date >= t.transaction_date);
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
