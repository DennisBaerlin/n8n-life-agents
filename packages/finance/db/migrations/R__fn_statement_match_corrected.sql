-- fn_statement_match_corrected (READ, STABLE): Zuordnung samt Korrekturen des Nutzers ("Anpassen" auf der Karte des Monats-Checks).
--   Eingabe p: payment_corrections = "Name = Betrag" je Zahlung, getrennt mit ";", optional "Name | JJJJ-MM-TT = Betrag" (Datum der
--   Zahlung laut Karte). Betrag 0 = steckt nicht in der Zahlung; > 0 = Anteil an der Zahlung. Leer -> fn_statement_match.
--   source file mit closing_balance (Export ohne gedruckten Stand): reason erbittet in derselben Frage den Stand neu.
--   Eine Korrektur aendert nur die Zeilen der genannten Zahlungen; alles andere bleibt, wie es auf der Karte stand, und auf eine
--   geloeste Zeile rueckt nichts nach (so auch YNAB, Xero, QuickBooks: Verbindung loesen oder setzen, kein neuer Suchlauf).
--   Zeile einer genannten Zahlung: die, an der sie erkannt ist; sonst eine mit genannte Zeile mit genug Rest oder eine offene Zeile mit
--   genau dem Betrag, sonst eine mit der Summe der uebrigen genannten. Kommen Zeilen verschiedener Tage in Frage, wird nach dem Datum
--   gefragt, nie gewaehlt; am selben Tag geht die mit genannte Zeile vor, wenn der Betrag genau hineinpasst. Umhaengen heisst: 0 an der
--   alten Zeile und Betrag an der neuen.
--   Anteile: nicht genannte Teile der Zeile behalten ihren Betrag, den Rest traegt der einzige bzw. die Hauptzahlung; ein Betrag ueber
--   die ganze Zeile gilt allein; ist die Hauptzahlung geloest, sind es auch ihre nicht genannten Teile. Uebertrag, Sparplan und
--   Kredit werden nie geteilt oder neu gesetzt, nur geloest. Korrigierte Treffer tragen combined (keine Plan-Anpassung).
--   RUECKGABE: wie fn_statement_match oder {ok:false, code, reason, candidates[Namen], payment_dates[]}: correction_unknown (Name, Betrag
--   oder Datum unlesbar, nicht erkannt oder mehrdeutig: Datum noetig), correction_not_possible (Anteile ergeben die Zahlung nicht, keine
--   passende Zahlung, oder der Termin haengt noch an einer anderen).
CREATE OR REPLACE FUNCTION finance.fn_statement_match_corrected(p_account_id int, p_cut date, p_period_end date, p_lines jsonb, p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_match   JSONB := finance.fn_statement_match(p_account_id, p_cut, p_period_end, p_lines);
    v_matched JSONB := '[]'::jsonb;  -- Treffer der Karte mit head
    v_text    TEXT  := NULLIF(btrim(p->>'payment_corrections'), '');
    v_lines   JSONB;
    v_occ     JSONB;
    v_names   JSONB;
    v_todo    JSONB := '[]'::jsonb;
    v_open    JSONB := '[]'::jsonb;  -- genannte Zahlungen ohne Zeile auf der Karte
    v_named   JSONB := '[]'::jsonb;  -- [{idx, head, amount, occ (nur neu gesetzte)}]
    v_dates   JSONB := '[]'::jsonb;
    v_hits    JSONB;
    v_keep    JSONB;
    v_parts   JSONB;
    v_l       JSONB;
    v_t       JSONB;
    v_entry   TEXT;
    v_left    TEXT;
    v_name    TEXT;
    v_date    DATE;
    v_amount  NUMERIC;
    v_sum     NUMERIC;
    v_heads   INT[];
    v_code    TEXT;
    v_why     TEXT;
    v_last    BOOLEAN;
BEGIN
    IF v_text IS NULL THEN RETURN v_match; END IF;
    SELECT COALESCE(jsonb_agg(m || jsonb_build_object('head', finance.fn_recurring_lineage_head((m->>'recurring_payment_id')::int)) ORDER BY n), '[]'::jsonb)
    INTO v_matched FROM jsonb_array_elements(v_match->'matched') WITH ORDINALITY AS x(m, n);
    SELECT COALESCE(jsonb_agg(jsonb_build_object('idx', o.ord, 'd', o.l->>'date', 'real', COALESCE(o.l->>'booking_date', o.l->>'date'),
               'amt', round((o.l->>'amount')::numeric, 2), 'iban', finance.fn_normalize_account_number(o.l->>'counterparty_iban'),
               'cash', COALESCE(NULLIF(o.l->>'kind', ''), 'cash') = 'cash')), '[]'::jsonb)
    INTO v_lines FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS o(l, ord) WHERE (o.l->>'date')::date > p_cut;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('rp', r.id, 'head', h.id, 'due', o.due_date, 'name', r.name,
               'exp', round(COALESCE(finance.fn_recurring_occurrence_amount(r.id, o.due_date), r.amount), 2),
               'rare', finance.fn_period_months(r.schedule_interval, r.schedule_unit) > 1,
               'solo', r.target_account_id IS NOT NULL OR EXISTS (SELECT 1 FROM finance.savings_plans s WHERE s.recurring_payment_id = h.id)
                       OR EXISTS (SELECT 1 FROM finance.loans n WHERE n.recurring_payment_id = h.id),
               'ibans', COALESCE((SELECT jsonb_agg(k.key_value) FROM finance.recurring_payment_keys k WHERE k.key_type = 'counterparty_iban'
                                    AND k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(r.id))), '[]'::jsonb))), '[]'::jsonb)
    INTO v_occ
    FROM finance.fn_recurring_due_open(p_cut - 40, p_period_end + 45) o
    JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
    CROSS JOIN LATERAL (SELECT COALESCE(finance.fn_recurring_lineage_head(r.id), r.id) AS id) h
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
        v_todo := v_todo || jsonb_build_object('name', v_name, 'date', v_date, 'amount', v_amount, 'heads', to_jsonb(v_heads), 'n', jsonb_array_length(v_todo));
    END LOOP;

    -- 1. Zeile, an der die Zahlung auf der Karte steht; die Nullen zuerst, dort steht sie dann nicht mehr
    FOR v_t IN SELECT t FROM jsonb_array_elements(v_todo) t WHERE v_code IS NULL ORDER BY (t->>'amount')::numeric > 0, (t->>'n')::int LOOP
        SELECT COALESCE(jsonb_agg(DISTINCT jsonb_build_object('idx', m->'line_idx', 'head', m->'head', 'amount', v_t->'amount')), '[]'::jsonb),
               COALESCE(jsonb_agg(DISTINCT l->'real'), '[]'::jsonb)
        INTO v_hits, v_dates
        FROM jsonb_array_elements(v_matched) m JOIN jsonb_array_elements(v_lines) l ON l->'idx' = m->'line_idx'
        WHERE m->>'kind' = 'recurring' AND v_t->'heads' @> (m->'head') AND (v_t->>'date' IS NULL OR v_t->>'date' IN (l->>'d', l->>'real'))
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z WHERE z->'idx' = m->'line_idx' AND z->'head' = m->'head');
        -- ohne Datum genannt, aber ein anderer Tag wurde gerade frei und passt genau: welcher ist gemeint?
        IF jsonb_array_length(v_hits) = 1 AND (v_t->>'amount')::numeric > 0 AND v_t->>'date' IS NULL THEN
            v_dates := (SELECT jsonb_agg(DISTINCT d) FROM (
                SELECT v_dates->0 AS d UNION ALL
                SELECT l->'real' FROM jsonb_array_elements(v_lines) l
                WHERE abs((l->>'amt')::numeric) = (v_t->>'amount')::numeric AND l->'idx' <> v_hits->0->'idx'
                  AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z WHERE z->'idx' = l->'idx' AND (z->>'amount')::numeric = 0)) q);
        END IF;
        IF jsonb_array_length(v_hits) > 1 OR jsonb_array_length(v_dates) > 1 THEN
            v_code := CASE WHEN jsonb_array_length(v_dates) > 1 THEN 'correction_unknown' ELSE 'correction_not_possible' END;
            v_why  := CASE WHEN jsonb_array_length(v_dates) > 1 THEN 'several payments fit "' || (v_t->>'name') || '" (payment_dates): name the date of the payment as "'
                                || (v_t->>'name') || ' | YYYY-MM-DD = amount"'
                           ELSE 'several payments of the same day are named "' || (v_t->>'name') || '" and cannot be told apart' END;
            EXIT;
        END IF;
        v_named := v_named || v_hits;
        IF v_hits = '[]'::jsonb THEN v_open := v_open || v_t; END IF;
    END LOOP;
    SELECT COALESCE(jsonb_agg(m ORDER BY n), '[]'::jsonb) INTO v_keep FROM jsonb_array_elements(v_matched) WITH ORDINALITY AS x(m, n)
    WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z
                      WHERE z->'idx' = m->'line_idx' AND z->'head' = m->'head' AND (z->>'amount')::numeric = 0);

    -- 2. genannte Zahlungen, die noch an keiner Zeile stehen: erst jede fuer sich, dann der Rest gemeinsam (Summe einer offenen Zeile)
    FOREACH v_last IN ARRAY ARRAY[false, true] LOOP
      EXIT WHEN v_code IS NOT NULL;
      v_todo := v_open;
      v_sum  := CASE WHEN v_last THEN (SELECT sum((t->>'amount')::numeric) FROM jsonb_array_elements(v_open) t) END;
      FOR v_t IN SELECT t FROM jsonb_array_elements(v_todo) t WHERE (t->>'amount')::numeric > 0 LOOP
        v_amount := (v_t->>'amount')::numeric;
        SELECT COALESCE(jsonb_agg(q.hit), '[]'::jsonb), COALESCE(jsonb_agg(DISTINCT q.hit->'real'), '[]'::jsonb) INTO v_hits, v_dates
        FROM (SELECT jsonb_build_object('idx', l->'idx', 'real', l->'real', 'head', o.o->'head', 'amount', v_amount, 'occ', o.o, 'busy', o.busy) AS hit,
                     rank() OVER (ORDER BY o.busy IS NOT NULL) AS best, r.rnk, min(r.rnk) OVER (PARTITION BY o.busy IS NOT NULL, l->'real') AS day_best
              FROM jsonb_array_elements(v_lines) l
              CROSS JOIN LATERAL (SELECT abs((l->>'amt')::numeric) AS amt,
                                         (SELECT sum((z->>'amount')::numeric) FROM jsonb_array_elements(v_named) z WHERE z->'idx' = l->'idx') AS part,
                                         EXISTS (SELECT 1 FROM jsonb_array_elements(v_keep) m WHERE m->'line_idx' = l->'idx') AS used) s
              -- mit genannte Zeile (rnk 1 = der Betrag schliesst sie oder ersetzt einen geloesten Teil); offene Zeile
              CROSS JOIN LATERAL (SELECT CASE
                  WHEN s.part > 0 OR (s.part = 0 AND s.used) THEN
                      CASE WHEN s.amt - s.part = v_amount
                                OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z JOIN jsonb_array_elements(v_matched) m
                                             ON m->'line_idx' = z->'idx' AND m->'head' = z->'head'
                                           WHERE z->'idx' = l->'idx' AND (z->>'amount')::numeric = 0 AND abs((m->>'amount')::numeric) = v_amount) THEN 1
                           WHEN s.amt - s.part > v_amount THEN 3 END
                  WHEN NOT s.used AND s.amt = v_amount THEN 2
                  WHEN NOT s.used AND s.amt = v_sum THEN 4 END AS rnk) r
              CROSS JOIN LATERAL (
                  -- naechster freier Termin; ist keiner frei, der belegte samt Datum seiner Zeile (fuer die Meldung)
                  SELECT x AS o, b.busy
                  FROM jsonb_array_elements(v_occ) x
                  LEFT JOIN LATERAL (SELECT li->>'real' AS busy
                                     FROM (SELECT m->'line_idx' AS idx FROM jsonb_array_elements(v_keep) m
                                           WHERE m->'recurring_payment_id' = x->'rp' AND m->'due_date' = x->'due'
                                           UNION ALL
                                           SELECT z->'idx' FROM jsonb_array_elements(v_named) z WHERE z->'occ'->'rp' = x->'rp' AND z->'occ'->'due' = x->'due') u
                                     JOIN jsonb_array_elements(v_lines) li ON li->'idx' = u.idx LIMIT 1) b ON true
                  WHERE v_t->'heads' @> (x->'head') AND NOT (x->>'solo')::boolean AND sign((x->>'exp')::numeric) = sign((l->>'amt')::numeric)
                    AND (abs((l->>'real')::date - (x->>'due')::date) <= 10
                         OR ((x->>'rare')::boolean AND date_trunc('month', (x->>'due')::date) IN (
                                SELECT date_trunc('month', (l->>'real')::date)
                                UNION ALL SELECT date_trunc('month', (m->>'due_date')::date) FROM jsonb_array_elements(v_keep) m WHERE m->'line_idx' = l->'idx')))
                  ORDER BY b.busy IS NOT NULL, abs((l->>'real')::date - (x->>'due')::date), x->>'due', x->>'rp' LIMIT 1) o
              WHERE r.rnk IS NOT NULL AND (l->>'cash')::boolean AND (v_t->>'date' IS NULL OR v_t->>'date' IN (l->>'d', l->>'real'))
                -- eine hier geloeste Zahlung kommt nicht an dieselbe Zeile zurueck; Uebertrag, Sparplan, Kredit bleiben ungeteilt
                AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z WHERE z->'idx' = l->'idx' AND v_t->'heads' @> (z->'head'))
                AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_keep) m WHERE m->'line_idx' = l->'idx'
                                  AND (m->>'kind' <> 'recurring' OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_occ) x
                                       WHERE x->'rp' = m->'recurring_payment_id' AND x->'due' = m->'due_date' AND NOT (x->>'solo')::boolean)))) q
        WHERE q.best = 1 AND q.rnk = q.day_best;
        CONTINUE WHEN v_hits = '[]'::jsonb AND NOT v_last;
        IF jsonb_array_length(v_hits) <> 1 OR v_hits->0->>'busy' IS NOT NULL THEN
            v_code := CASE WHEN jsonb_array_length(v_dates) > 1 AND v_hits->0->>'busy' IS NULL THEN 'correction_unknown' ELSE 'correction_not_possible' END;
            v_why  := CASE
                WHEN v_code = 'correction_unknown' THEN 'several payments fit "' || (v_t->>'name') || '" (payment_dates): name the date of the payment as "'
                     || (v_t->>'name') || ' | YYYY-MM-DD = amount"'
                WHEN v_hits->0->>'busy' IS NOT NULL THEN '"' || (v_t->>'name') || '" is still ticked off with the payment of ' || (v_hits->0->>'busy')
                     || '; if it does not belong there, also pass "' || (v_t->>'name') || ' | ' || (v_hits->0->>'busy') || ' = 0"'
                WHEN v_hits <> '[]'::jsonb THEN 'several payments of the same day fit "' || (v_t->>'name') || '" and cannot be told apart'
                WHEN NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_occ) x WHERE v_t->'heads' @> (x->'head') AND NOT (x->>'solo')::boolean)
                    THEN '"' || (v_t->>'name') || '" is a transfer, savings plan or loan payment: it can only be removed (0), not moved to another payment'
                ELSE 'no payment near the due date of "' || (v_t->>'name') || '" has room for ' || v_amount
                     || COALESCE((SELECT string_agg(' - "' || (m->>'name') || '" is in the payment of ' || abs((l->>'amt')::numeric) || ' on ' || (l->>'real'), '' ORDER BY l->>'real')
                                  FROM jsonb_array_elements(v_named) z JOIN jsonb_array_elements(v_lines) l ON l->'idx' = z->'idx'
                                  JOIN jsonb_array_elements(v_matched) m ON m->'line_idx' = z->'idx' AND m->'head' = z->'head'
                                  WHERE (z->>'amount')::numeric > 0), '')
                     || '; if it is part of a recognised payment, name every part of it, together exactly that payment' END;
            EXIT;
        END IF;
        v_named := v_named || v_hits;
        v_open  := (SELECT COALESCE(jsonb_agg(t), '[]'::jsonb) FROM jsonb_array_elements(v_open) t WHERE t->'n' <> v_t->'n');
      END LOOP;
    END LOOP;

    -- eine 0 ohne Wirkung ist nur in Ordnung, wenn die gemeinte Zahlung sowieso korrigiert wird
    SELECT t->>'name' INTO v_name FROM jsonb_array_elements(v_open) t
    WHERE v_code IS NULL AND (t->>'amount')::numeric = 0
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z JOIN jsonb_array_elements(v_lines) l ON l->'idx' = z->'idx'
                      WHERE t->>'date' IS NULL OR t->>'date' IN (l->>'d', l->>'real')) LIMIT 1;
    IF FOUND THEN
        v_code := 'correction_unknown';
        v_why  := '"' || v_name || '" was not recognised in that payment, there is nothing to remove';
    END IF;

    -- 3. genannte Zeilen neu zusammensetzen
    FOR v_l IN SELECT l FROM jsonb_array_elements(v_lines) l
               WHERE v_code IS NULL AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z WHERE z->'idx' = l->'idx') LOOP
        SELECT sum((z->>'amount')::numeric) INTO v_sum FROM jsonb_array_elements(v_named) z WHERE z->'idx' = v_l->'idx';
        v_amount := abs((v_l->>'amt')::numeric) - v_sum;
        -- nicht genannte Teile, die Hauptzahlung zuerst; ohne sie oder ohne Rest bleibt keiner
        SELECT COALESCE(jsonb_agg(m || jsonb_build_object('take', abs((m->>'amount')::numeric)) ORDER BY m ? 'combined_with'), '[]'::jsonb)
        INTO v_parts FROM jsonb_array_elements(v_keep) m
        WHERE m->'line_idx' = v_l->'idx' AND v_amount <> 0
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z WHERE z->'idx' = v_l->'idx' AND z->'head' = m->'head')
          AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_keep) h WHERE h->'line_idx' = v_l->'idx' AND NOT h ? 'combined_with');
        IF v_parts <> '[]'::jsonb THEN
            v_amount := v_amount - COALESCE((SELECT sum((x->>'take')::numeric) FROM jsonb_array_elements(v_parts - 0) x), 0);
            v_parts  := jsonb_set(v_parts, '{0,take}', to_jsonb(v_amount));
        END IF;
        IF (v_parts = '[]'::jsonb AND v_amount <> 0 AND v_sum > 0)
           OR (v_parts <> '[]'::jsonb AND (v_amount <= 0 OR (jsonb_array_length(v_parts) > 1 AND v_parts->0 ? 'combined_with'))) THEN
            v_code  := 'correction_not_possible';
            v_dates := jsonb_build_array(v_l->'real');
            v_why   := 'the amounts named do not add up to the payment of ' || abs((v_l->>'amt')::numeric) || ' on ' || (v_l->>'real')
                       || ' (every part above 0, together exactly the payment); if another payment is meant, name its date as "Name | YYYY-MM-DD = amount", and pass the name with 0 for this date only if it does not belong here';
            EXIT;
        END IF;
        SELECT v_parts || COALESCE(jsonb_agg(COALESCE(
                   (SELECT m FROM jsonb_array_elements(v_keep) m WHERE m->'line_idx' = v_l->'idx' AND m->'head' = z->'head' LIMIT 1),
                   jsonb_build_object('line_idx', v_l->'idx', 'stage', 'S', 'kind', 'recurring', 'recurring_payment_id', z->'occ'->'rp', 'head', z->'head',
                       'due_date', z->'occ'->'due', 'interest_period_end', NULL, 'transaction_id', NULL, 'group_id', NULL, 'other_account_id', NULL,
                       'tx_date', NULL, 'line_date', v_l->'d', 'expected', z->'occ'->'exp', 'name', z->'occ'->'name', 'side', 'source', 'learn_mandate', NULL,
                       'learn_iban', CASE WHEN NOT z->'occ'->'ibans' ? (v_l->>'iban') THEN v_l->>'iban' END,
                       'guessed', COALESCE(NOT z->'occ'->'ibans' ? (v_l->>'iban'), false), 'combined_with', NULL))
                   || jsonb_build_object('take', z->'amount')), '[]'::jsonb)
        INTO v_parts FROM jsonb_array_elements(v_named) z WHERE z->'idx' = v_l->'idx' AND (z->>'amount')::numeric > 0;
        SELECT (SELECT COALESCE(jsonb_agg(m ORDER BY n), '[]'::jsonb) FROM jsonb_array_elements(v_keep) WITH ORDINALITY AS k(m, n) WHERE m->'line_idx' <> v_l->'idx')
               || COALESCE(jsonb_agg((q.x - 'take' - 'combined_with') || jsonb_build_object('combined', true,
                      'amount', sign((v_l->>'amt')::numeric) * (q.x->>'take')::numeric)
                  || CASE WHEN q.n > 1 THEN jsonb_build_object('combined_with', jsonb_build_object('name', q.main->'name', 'due_date', q.main->'due_date',
                         'total', abs((v_l->>'amt')::numeric), 'rest', false)) ELSE '{}'::jsonb END ORDER BY q.n), '[]'::jsonb)
        INTO v_keep
        FROM (SELECT x, row_number() OVER w AS n, first_value(x) OVER w AS main FROM jsonb_array_elements(v_parts) x
              WINDOW w AS (ORDER BY x ? 'combined_with', (x->>'take')::numeric DESC, x->>'recurring_payment_id')) q;
    END LOOP;

    IF v_code IS NULL THEN
        RETURN finance.fn_statement_match_result(p_cut, p_lines, (SELECT COALESCE(jsonb_agg(m - 'head' ORDER BY n), '[]'::jsonb)
                                                                  FROM jsonb_array_elements(v_keep) WITH ORDINALITY AS k(m, n)));
    END IF;
    RETURN jsonb_build_object('ok', false, 'code', v_code, 'candidates', v_names, 'payment_dates', v_dates,
        'reason', 'Nothing was booked: ' || v_why || ' - ask the user what is meant'
               || CASE WHEN p->>'source' = 'file' AND NULLIF(btrim(p->>'closing_balance'), '') IS NOT NULL
                       THEN ' and, in the same question, for the current balance exactly as the bank app shows it, because each new message must state it again' ELSE '' END
               || ', then call again with all corrections.');
END;
$$;
