-- fn_statement_match_corrected (READ, STABLE): Zuordnung samt Korrekturen des Nutzers ("Anpassen" auf der Karte des Monats-Checks).
--   Eingabe p: payment_corrections = "Name = Betrag" je Zahlung, getrennt mit ";", optional "Name | JJJJ-MM-TT = Betrag" (Datum der
--   Zahlung laut Karte). Betrag 0 = steckt nicht in der Zahlung; > 0 = Anteil an der Zahlung (ganze Zahlung: nur diese). Leer -> fn_statement_match.
--   source file mit closing_balance (Export ohne gedruckten Stand): reason erbittet in derselben Frage den Stand neu.
--   Jede Korrektur gilt fuer genau eine Zeile: die bisher zugeordnete, sonst die einzige moegliche (bei mehreren die Zeile einer
--   anderen genannten Zahlung mit genug Rest, dann die offene mit genau diesem Betrag). Eine offene Zeile laesst sich auf alle genannten aufteilen. Ein Uebertrag kann nur mit 0 geloest werden.
--   Haengt der einzige passende Termin an einer anderen Zeile, wird er dort geloest.
--   RUECKGABE: wie fn_statement_match oder {ok:false, code, reason, candidates[Namen], payment_dates[]}: correction_unknown (Name, Betrag
--   oder Datum unlesbar bzw. mehrere Zahlungen passen: Datum noetig), correction_not_possible (die Anteile ergeben die Zahlung nicht).
CREATE OR REPLACE FUNCTION finance.fn_statement_match_corrected(p_account_id int, p_cut date, p_period_end date, p_lines jsonb, p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_match  JSONB := finance.fn_statement_match(p_account_id, p_cut, p_period_end, p_lines);
    v_text   TEXT  := NULLIF(btrim(p->>'payment_corrections'), '');
    v_corr   JSONB := '[]'::jsonb;
    v_occ    JSONB;
    v_names  JSONB;
    v_dates  JSONB;
    v_entry  TEXT;
    v_left   TEXT;
    v_name   TEXT;
    v_date   DATE;
    v_amount NUMERIC;
    v_heads  INT[];
    v_pairs  JSONB;                  -- [{idx, head}] moegliche Zeilen der Korrektur
    v_todo   JSONB := '[]'::jsonb;
    v_t      JSONB;
    v_total  NUMERIC := 0;
    v_done   JSONB := '[]'::jsonb;   -- erledigte Korrekturen mit ihrer Zeile
    v_code   TEXT;
    v_why    TEXT;
BEGIN
    IF v_text IS NULL THEN RETURN v_match; END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('name', r.name, 'head', COALESCE(finance.fn_recurring_lineage_head(r.id), r.id), 'due', o.due_date,
               'transfer', r.target_account_id IS NOT NULL, 'sign', sign(r.amount), 'rare', finance.fn_period_months(r.schedule_interval, r.schedule_unit) > 1)), '[]'::jsonb)
    INTO v_occ
    FROM finance.fn_recurring_due_open(p_cut - 40, p_period_end + 45) o
    JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
    WHERE p_account_id IN (r.account_id, r.target_account_id);
    SELECT COALESCE(jsonb_agg(DISTINCT x->'name'), '[]'::jsonb) INTO v_names FROM jsonb_array_elements(v_occ) x;

    FOR v_entry IN SELECT e FROM regexp_split_to_table(v_text, ';') e WHERE btrim(e) <> '' LOOP
        v_left   := btrim(left(v_entry, length(v_entry) - position('=' IN reverse(v_entry))));
        v_amount := round(finance.fn_parse_numeric_or_null(regexp_replace(right(v_entry, position('=' IN reverse(v_entry)) - 1), '€|eur', '', 'gi'), true), 2);
        v_name   := btrim(split_part(v_left, '|', 1));
        v_date   := core.fn_resolve_date(split_part(v_left, '|', 2));
        v_heads  := ARRAY(SELECT DISTINCT (x->>'head')::int FROM jsonb_array_elements(v_occ) x WHERE finance.fn_name_matches(x->>'name', v_name, true));
        IF cardinality(v_heads) = 0 THEN   -- unscharf nur, wenn ein einziger Name passt
            SELECT CASE WHEN count(DISTINCT x->>'name') = 1 THEN array_agg(DISTINCT (x->>'head')::int) ELSE '{}' END INTO v_heads
            FROM jsonb_array_elements(v_occ) x WHERE finance.fn_name_matches(x->>'name', v_name, false);
        END IF;
        IF position('=' IN v_entry) = 0 OR cardinality(v_heads) = 0 OR v_amount IS NULL OR v_amount < 0
           OR (position('|' IN v_left) > 0 AND v_date IS NULL) THEN
            v_code := 'correction_unknown';
            v_why  := 'cannot read the correction "' || btrim(v_entry) || '": it needs the exact name of one expected payment of this account (candidates) and an amount of 0 or more';
            EXIT;
        END IF;
        v_todo  := v_todo || jsonb_build_object('name', v_name, 'date', v_date, 'amount', v_amount, 'heads', to_jsonb(v_heads), 'n', jsonb_array_length(v_todo));
        v_total := v_total + v_amount;
    END LOOP;

    -- Eine nach der anderen, eindeutig zugeordnete zuerst: ihre Zeile entscheidet, wenn eine weitere genannte Zahlung zu mehreren
    -- Zeilen passt. Nach jeder 0 neu zuordnen, weil auf die freie Zeile die naechste genannte Zahlung nachruecken kann.
    WHILE v_code IS NULL AND v_todo <> '[]'::jsonb LOOP
        SELECT t, d.pairs INTO v_t, v_pairs
        FROM jsonb_array_elements(v_todo) t
        CROSS JOIN LATERAL (
            SELECT COALESCE(jsonb_agg(DISTINCT jsonb_build_object('idx', m->'line_idx', 'head', h.id)), '[]'::jsonb) AS pairs
            FROM jsonb_array_elements(v_match->'matched') m
            CROSS JOIN LATERAL (SELECT finance.fn_recurring_lineage_head((m->>'recurring_payment_id')::int) AS id) h
            WHERE m->>'kind' = 'recurring' AND t->'heads' @> to_jsonb(h.id)
              AND abs((p_lines->((m->>'line_idx')::int - 1)->>'amount')::numeric) >= (t->>'amount')::numeric
              AND (t->>'date' IS NULL OR (t->>'date')::date IN ((m->>'line_date')::date, (p_lines->((m->>'line_idx')::int - 1)->>'booking_date')::date))) d
        ORDER BY jsonb_array_length(d.pairs) <> 1, d.pairs = '[]'::jsonb AND (t->>'amount')::numeric = 0, (t->>'n')::int LIMIT 1;
        v_todo   := (SELECT COALESCE(jsonb_agg(t), '[]'::jsonb) FROM jsonb_array_elements(v_todo) t WHERE t->'n' <> v_t->'n');
        v_dates  := '[]'::jsonb;
        v_name   := v_t->>'name';
        v_date   := (v_t->>'date')::date;
        v_amount := (v_t->>'amount')::numeric;
        IF v_pairs = '[]'::jsonb AND v_amount = 0 THEN
            -- nicht zugeordnet, also nichts zu loesen; ein genanntes Datum ohne Bezug zu einer Korrektur ist ein Irrtum
            CONTINUE WHEN v_date IS NULL OR EXISTS (
                SELECT 1 FROM jsonb_array_elements(v_corr) c CROSS JOIN LATERAL (SELECT p_lines->((c->>'line_idx')::int - 1) AS l) q
                WHERE v_date IN ((q.l->>'date')::date, (q.l->>'booking_date')::date));
            v_code := 'correction_unknown';
            v_why  := '"' || v_name || '" was not recognised in a payment on ' || v_date;
            EXIT;
        END IF;
        IF v_pairs = '[]'::jsonb THEN
            SELECT COALESCE(jsonb_agg(DISTINCT jsonb_build_object('idx', q.idx, 'head', x->'head')), '[]'::jsonb) INTO v_pairs
            FROM (SELECT (o.ord)::int AS idx, (o.l->>'date')::date AS d, COALESCE((o.l->>'booking_date')::date, (o.l->>'date')::date) AS real_d,
                         round((o.l->>'amount')::numeric, 2) AS amt,
                         (SELECT m FROM jsonb_array_elements(v_match->'matched') m WHERE (m->>'line_idx')::int = o.ord LIMIT 1) AS m
                  FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS o(l, ord)
                  WHERE COALESCE(NULLIF(o.l->>'kind', ''), 'cash') = 'cash') q
            JOIN jsonb_array_elements(v_occ) x ON v_t->'heads' @> (x->'head') AND NOT (x->>'transfer')::boolean AND (x->>'sign')::numeric = sign(q.amt)
             AND (abs(q.real_d - (x->>'due')::date) <= 10
                  OR ((x->>'rare')::boolean AND date_trunc('month', (x->>'due')::date) = date_trunc('month', COALESCE((q.m->>'due_date')::date, q.real_d))))
            WHERE q.d > p_cut AND (v_date IS NULL OR v_date IN (q.d, q.real_d))
              -- offene Zeile: diese Zahlung allein oder alle genannten zusammen ergeben sie
              AND ((q.m IS NULL AND abs(q.amt) IN (v_amount, v_total))
                   OR (q.m->>'kind' = 'recurring' AND q.m->>'other_account_id' IS NULL AND abs(q.amt) >= v_amount));
        END IF;
        IF jsonb_array_length(v_pairs) > 1 THEN
            -- zuerst die Zeile einer anderen genannten Zahlung, in der noch genug uebrig ist; dann die offene mit genau diesem Betrag
            SELECT COALESCE(jsonb_agg(y.p) FILTER (WHERE y.rank = y.best), v_pairs) INTO v_pairs
            FROM (SELECT q.p, q.rank, min(q.rank) OVER () AS best
                  FROM (SELECT p.p, CASE WHEN t.part > 0 AND t.amt - t.part >= v_amount THEN 1
                                         WHEN t.is_open AND t.amt = v_amount THEN 2
                                         WHEN t.part = 0 THEN 3 ELSE 4 END AS rank
                        FROM jsonb_array_elements(v_pairs) AS p(p)
                        CROSS JOIN LATERAL (
                            SELECT abs(round((p_lines->((p.p->>'idx')::int - 1)->>'amount')::numeric, 2)) AS amt,
                                   (SELECT sum((c->>'amount')::numeric) FROM jsonb_array_elements(v_corr) c WHERE c->'line_idx' = p.p->'idx') AS part,
                                   NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_match->'matched') m WHERE m->'line_idx' = p.p->'idx') AS is_open) t) q) y;
        END IF;
        IF jsonb_array_length(v_pairs) <> 1 THEN
            SELECT COALESCE(jsonb_agg(DISTINCT COALESCE(p_lines->((y->>'idx')::int - 1)->>'booking_date', p_lines->((y->>'idx')::int - 1)->>'date')), '[]'::jsonb)
            INTO v_dates FROM jsonb_array_elements(v_pairs) y;
            v_code := CASE WHEN v_pairs = '[]'::jsonb THEN 'correction_not_possible' ELSE 'correction_unknown' END;
            v_why  := CASE WHEN v_pairs = '[]'::jsonb THEN 'no payment on this statement can contain "' || v_name || '" with ' || v_amount
                           ELSE 'several payments fit "' || v_name || '" (payment_dates): name the date of the payment as "' || v_name || ' | YYYY-MM-DD = amount"' END;
            EXIT;
        END IF;
        v_corr := v_corr || jsonb_build_object('line_idx', v_pairs->0->'idx', 'head', v_pairs->0->'head', 'amount', v_amount);
        IF v_amount = 0 THEN
            v_match := finance.fn_statement_match(p_account_id, p_cut, p_period_end, p_lines,
                           (SELECT jsonb_agg(c) FROM jsonb_array_elements(v_corr) c WHERE (c->>'amount')::numeric = 0));
        ELSE
            -- der einzige passende Termin haengt an einer anderen Zeile: dort loesen
            v_corr := v_corr || COALESCE((
                SELECT jsonb_agg(jsonb_build_object('line_idx', q.idx, 'head', v_pairs->0->'head', 'amount', 0))
                FROM (SELECT m->'line_idx' AS idx, count(*) FILTER (WHERE m IS NULL) OVER () AS free
                      FROM jsonb_array_elements(v_occ) x
                      CROSS JOIN LATERAL (SELECT p_lines->((v_pairs->0->>'idx')::int - 1) AS l) t
                      LEFT JOIN jsonb_array_elements(v_match->'matched') m ON m->>'kind' = 'recurring' AND m->'due_date' = x->'due'
                           AND to_jsonb(finance.fn_recurring_lineage_head((m->>'recurring_payment_id')::int)) = x->'head'
                      WHERE x->'head' = v_pairs->0->'head'
                        AND abs(COALESCE((t.l->>'booking_date')::date, (t.l->>'date')::date) - (x->>'due')::date) <= 10) q
                WHERE q.free = 0 AND q.idx <> v_pairs->0->'idx'
                  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_match->'matched') o
                                  WHERE o->'line_idx' = v_pairs->0->'idx' AND o->>'kind' = 'recurring'
                                    AND to_jsonb(finance.fn_recurring_lineage_head((o->>'recurring_payment_id')::int)) = v_pairs->0->'head')), '[]'::jsonb);
        END IF;
        v_done := v_done || (v_t || jsonb_build_object('idx', v_pairs->0->'idx'));
    END LOOP;

    IF v_code IS NULL THEN
        v_match := finance.fn_statement_match(p_account_id, p_cut, p_period_end, p_lines, v_corr);
        IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_corr) c
                   WHERE (c->>'amount')::numeric IS DISTINCT FROM (
                       SELECT COALESCE(sum(abs((m->>'amount')::numeric)), 0) FROM jsonb_array_elements(v_match->'matched') m
                       WHERE m->'line_idx' = c->'line_idx' AND m->>'kind' = 'recurring'
                         AND finance.fn_recurring_lineage_head((m->>'recurring_payment_id')::int) = (c->>'head')::int)) THEN
            v_code := 'correction_not_possible';
            v_why  := 'the corrected amounts do not add up to the payment (name every part, each above 0, together exactly the payment)';
        END IF;
    END IF;
    -- 0 ohne Datum hat eine Zeile geloest, dieselbe Zahlung steht aber noch an einer anderen genannten: welche war gemeint?
    IF v_code IS NULL THEN
        SELECT d->>'name', jsonb_agg(DISTINCT COALESCE(l->>'booking_date', l->>'date')) INTO v_name, v_dates
        FROM jsonb_array_elements(v_done) d
        JOIN jsonb_array_elements(v_match->'matched') m ON m->>'kind' = 'recurring' AND m->'line_idx' <> d->'idx'
             AND d->'heads' @> to_jsonb(finance.fn_recurring_lineage_head((m->>'recurring_payment_id')::int))
        CROSS JOIN LATERAL (VALUES (p_lines->((d->>'idx')::int - 1)), (p_lines->((m->>'line_idx')::int - 1))) v(l)
        WHERE (d->>'amount')::numeric = 0 AND d->>'date' IS NULL
          AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_corr) c WHERE c->'line_idx' = m->'line_idx')
        GROUP BY d->>'name' LIMIT 1;
        IF FOUND THEN
            v_code := 'correction_unknown';
            v_why  := 'several payments fit "' || v_name || '" (payment_dates): name the date of the payment as "' || v_name || ' | YYYY-MM-DD = amount"';
        END IF;
    END IF;
    IF v_code IS NULL THEN RETURN v_match; END IF;
    RETURN jsonb_build_object('ok', false, 'code', v_code, 'candidates', v_names, 'payment_dates', COALESCE(v_dates, '[]'::jsonb),
        'reason', 'Nothing was booked: ' || v_why || ' - ask the user what is meant'
               || CASE WHEN p->>'source' = 'file' AND NULLIF(btrim(p->>'closing_balance'), '') IS NOT NULL
                       THEN ' and, in the same question, for the current balance exactly as the bank app shows it, because each new message must state it again' ELSE '' END
               || ', then call again with all corrections.');
END;
$$;
