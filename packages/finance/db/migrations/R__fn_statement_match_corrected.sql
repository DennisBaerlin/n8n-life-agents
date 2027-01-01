-- fn_statement_match_corrected (READ, STABLE): Zuordnung samt Korrekturen des Nutzers ("Anpassen" auf der Karte des Monats-Checks).
--   Eingabe p: payment_corrections = "Name = Betrag" je Zahlung, getrennt mit ";", optional "Name | JJJJ-MM-TT = Betrag" (Datum der
--   Zahlung laut Karte). Betrag 0 = steckt nicht in der Zahlung; > 0 = Anteil an der Zahlung. Leer -> fn_statement_match.
--   source file mit closing_balance (Export ohne gedruckten Stand): reason erbittet in derselben Frage den Stand neu.
--   Eine Korrektur aendert nur die Zeilen der genannten Zahlungen; alles andere bleibt, wie es auf der Karte stand, und auf eine
--   geloeste Zeile rueckt nichts nach (so auch YNAB, Xero, QuickBooks: Verbindung loesen oder setzen, kein neuer Suchlauf).
--   Zeile einer genannten Zahlung: ohne Datum nur die, an der sie auf der Karte steht; steht sie nirgends oder aendert die Angabe dort
--   nichts und ein anderer Tag kaeme in Frage, ist das Datum noetig (gesucht wird nie). Mit Datum: eine Zeile dieses Tages, die offen ist
--   und genau den Betrag oder die Summe der fuer den Tag genannten hat, oder eine mit genannte mit genug Rest; kommen mehrere in Frage,
--   geht nur die vor, in die der Betrag genau passt. Umhaengen heisst: 0 an der alten Zeile und Betrag mit Datum an der neuen.
--   Anteile: nicht genannte Teile der Zeile behalten ihren Betrag, den Rest traegt der einzige bzw. die Hauptzahlung; ein Betrag ueber
--   die ganze Zeile gilt allein; ist die Hauptzahlung geloest, sind es auch ihre nicht genannten Teile. Uebertrag, Sparplan und
--   Kredit werden nie geteilt oder neu gesetzt, nur geloest. Korrigierte Treffer tragen combined (keine Plan-Anpassung).
--   Passt keine Zahlung des Auszugs (payment_dates leer), sagt reason genau das: nach einem Datum zu fragen liefe ins Leere.
--   RUECKGABE: wie fn_statement_match oder {ok:false, code, reason, candidates[Namen], payment_dates[]}: correction_unknown (Name, Betrag
--   oder Datum unlesbar, nicht erkannt, oder Datum noetig), correction_not_possible (Anteile ergeben die Zahlung nicht, keine passende
--   Zahlung an dem Tag, der Termin haengt noch an einer anderen, oder die Angabe aendert nichts).
--   Tests: tests/db/finance/test_fn_statement_match.sql (K1-K23)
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
    v_wait    INT := core.fn_config_require('finance', 'finance', 'tax_refund_wait_days')::int;
    v_fit     JSONB;  -- [{idx, real, o}]: welche geplante Zahlung zeitlich zu welcher Zeile passt
BEGIN
    IF v_text IS NULL THEN RETURN v_match; END IF;
    SELECT COALESCE(jsonb_agg(m || jsonb_build_object('head', finance.fn_recurring_lineage_head((m->>'recurring_payment_id')::int)) ORDER BY n), '[]'::jsonb)
    INTO v_matched FROM jsonb_array_elements(v_match->'matched') WITH ORDINALITY AS x(m, n);
    SELECT COALESCE(jsonb_agg(jsonb_build_object('idx', o.idx, 'd', o.d, 'real', o.real_d, 'amt', o.amt, 'iban', o.iban,
               'cash', COALESCE(o.kind, 'cash') = 'cash')), '[]'::jsonb)
    INTO v_lines FROM finance.fn_statement_lines(p_cut, p_lines) o;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('rp', o.rp, 'head', o.head, 'due', o.due, 'name', o.name, 'exp', o.expected,
               'rare', o.rare, 'solo', o.solo, 'ibans', o.ibans, 'any_day', o.expected < 0 AND r.schedule_unit IN ('month', 'year'))), '[]'::jsonb)
    INTO v_occ FROM finance.fn_statement_occurrences(p_account_id, p_cut, p_period_end) o JOIN finance.recurring_payments r ON r.id = o.rp;
    SELECT COALESCE(jsonb_agg(DISTINCT x->'name'), '[]'::jsonb) INTO v_names FROM jsonb_array_elements(v_occ) x;

    FOR v_entry IN SELECT e FROM regexp_split_to_table(v_text, ';') e WHERE btrim(e) <> '' LOOP
        v_left   := btrim(left(v_entry, length(v_entry) - position('=' IN reverse(v_entry))));
        v_amount := round(finance.fn_parse_numeric_or_null(right(v_entry, position('=' IN reverse(v_entry)) - 1), true), 2);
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

    SELECT COALESCE(jsonb_agg(jsonb_build_object('idx', l->'idx', 'real', l->'real', 'o', x)), '[]'::jsonb) INTO v_fit
    FROM jsonb_array_elements(v_lines) l JOIN jsonb_array_elements(v_occ) x ON sign((x->>'exp')::numeric) = sign((l->>'amt')::numeric)
    WHERE (l->>'cash')::boolean AND NOT (x->>'solo')::boolean
      AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_todo) t WHERE t->'heads' @> (x->'head'))
      AND (abs((l->>'real')::date - (x->>'due')::date) <= 10
           -- verlegter Abbuchungstag, den Stufe D nicht eindeutig zuordnen konnte
           OR ((x->>'any_day')::boolean AND date_trunc('month', (x->>'due')::date) = date_trunc('month', (l->>'real')::date))
           -- geplatzt und noch offen: die Nachholung kommt, wann die Bank will
           OR ((l->>'real')::date >= (x->>'due')::date AND (finance.fn_recurring_kept_open((x->>'rp')::int, (x->>'due')::date, p_period_end)
                OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) z WHERE z->'returned'->'recurring_payment_id' = x->'rp' AND z->'returned'->'due_date' = x->'due')))
           OR ((l->>'real')::date BETWEEN (x->>'due')::date AND (x->>'due')::date + v_wait AND finance.fn_tax_refund_expected((x->>'rp')::int))
           OR ((x->>'rare')::boolean AND date_trunc('month', (x->>'due')::date) IN (
                  SELECT date_trunc('month', (l->>'real')::date)
                  UNION ALL SELECT date_trunc('month', (m->>'due_date')::date) FROM jsonb_array_elements(v_matched) m WHERE m->'line_idx' = l->'idx')));

    -- 1. Zeile, an der die Zahlung auf der Karte steht; die Nullen zuerst, dort steht sie dann nicht mehr
    FOR v_t IN SELECT t FROM jsonb_array_elements(v_todo) t WHERE v_code IS NULL ORDER BY (t->>'amount')::numeric > 0, (t->>'n')::int LOOP
        SELECT COALESCE(jsonb_agg(DISTINCT jsonb_build_object('idx', m->'line_idx', 'head', m->'head', 'amount', v_t->'amount')), '[]'::jsonb),
               COALESCE(jsonb_agg(DISTINCT l->'real'), '[]'::jsonb)
        INTO v_hits, v_dates
        FROM jsonb_array_elements(v_matched) m JOIN jsonb_array_elements(v_lines) l ON l->'idx' = m->'line_idx'
        WHERE m->>'kind' = 'recurring' AND v_t->'heads' @> (m->'head') AND (v_t->>'date' IS NULL OR v_t->>'date' IN (l->>'d', l->>'real'))
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z WHERE z->'idx' = m->'line_idx' AND z->'head' = m->'head');
        -- ohne Datum und nicht auf der Karte oder dort schon genau so: moegliche Tage (offene oder mit genannte Zeilen) nennen
        IF v_t->>'date' IS NULL AND (v_t->>'amount')::numeric > 0 AND (v_hits = '[]'::jsonb OR (jsonb_array_length(v_hits) = 1 AND EXISTS (
               SELECT 1 FROM jsonb_array_elements(v_matched) m WHERE m->'line_idx' = v_hits->0->'idx' AND m->'head' = v_hits->0->'head'
                 AND abs((m->>'amount')::numeric) = (v_t->>'amount')::numeric))) THEN
            v_dates := (SELECT COALESCE(jsonb_agg(DISTINCT d), '[]'::jsonb) FROM (
                SELECT d FROM jsonb_array_elements(v_dates) d UNION ALL
                SELECT f->'real' FROM jsonb_array_elements(v_fit) f JOIN jsonb_array_elements(v_lines) l ON l->'idx' = f->'idx'
                WHERE v_t->'heads' @> (f->'o'->'head')
                  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z WHERE z->'idx' = l->'idx' AND v_t->'heads' @> (z->'head'))
                  AND CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_matched) m WHERE m->'line_idx' = l->'idx')
                           THEN abs((l->>'amt')::numeric) >= (v_t->>'amount')::numeric
                                AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_matched) m JOIN jsonb_array_elements(v_todo) t ON t->'heads' @> (m->'head')
                                            WHERE m->'line_idx' = l->'idx' AND (t->>'date' IS NULL OR t->>'date' IN (l->>'d', l->>'real')))
                           ELSE abs((l->>'amt')::numeric) IN ((v_t->>'amount')::numeric, (SELECT sum((t->>'amount')::numeric) FROM jsonb_array_elements(v_todo) t)) END) q);
            v_name := CASE WHEN v_hits <> '[]'::jsonb THEN 'is already on the card with this amount, but another payment may be meant'
                           WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_occ) x WHERE v_t->'heads' @> (x->'head') AND NOT (x->>'solo')::boolean)
                           THEN 'is not on the card with a payment yet' END;
        ELSE
            v_name := CASE WHEN jsonb_array_length(v_dates) > 1 THEN 'is on the card with several payments' END;
        END IF;
        IF jsonb_array_length(v_hits) > 1 OR jsonb_array_length(v_dates) > 1 OR (v_name IS NOT NULL AND v_hits = '[]'::jsonb) THEN
            v_code := CASE WHEN jsonb_array_length(v_dates) = 1 AND v_hits <> '[]'::jsonb THEN 'correction_not_possible' ELSE 'correction_unknown' END;
            v_why  := CASE WHEN v_code = 'correction_unknown' AND v_dates = '[]'::jsonb THEN '"' || (v_t->>'name') || '" is not on this statement: no open payment near its due date is exactly '
                                || (v_t->>'amount') || ' - tell the user that instead of asking for a date; only if the user says it is part of another payment there: "' || (v_t->>'name') || ' | YYYY-MM-DD = amount" with the date of that payment'
                           WHEN v_code = 'correction_unknown' THEN '"' || (v_t->>'name') || '" ' || v_name || ': name the date of the payment (possible: payment_dates) as "'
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

    -- 2. genannte Zahlungen mit Datum, die noch an keiner Zeile stehen: eine Zeile dieses Tages
    FOR v_t IN SELECT t FROM jsonb_array_elements(v_open) t WHERE v_code IS NULL AND (t->>'amount')::numeric > 0 LOOP
        v_amount := (v_t->>'amount')::numeric;
        v_sum := (SELECT sum((t->>'amount')::numeric) FROM jsonb_array_elements(v_open) t WHERE t->'date' = v_t->'date');
        SELECT COALESCE(jsonb_agg(q.hit), '[]'::jsonb) INTO v_hits
        FROM (SELECT jsonb_build_object('idx', l->'idx', 'head', o.o->'head', 'amount', v_amount, 'occ', o.o, 'busy', o.busy) AS hit,
                     rank() OVER (ORDER BY o.busy IS NOT NULL, NOT r.exact) AS best
              FROM jsonb_array_elements(v_lines) l
              CROSS JOIN LATERAL (SELECT abs((l->>'amt')::numeric) AS amt,
                                         (SELECT sum((z->>'amount')::numeric) FROM jsonb_array_elements(v_named) z WHERE z->'idx' = l->'idx') AS part,
                                         EXISTS (SELECT 1 FROM jsonb_array_elements(v_keep) m WHERE m->'line_idx' = l->'idx') AS used) s
              -- exact = der Betrag schliesst eine mit genannte Zeile oder ersetzt darin einen geloesten Teil
              CROSS JOIN LATERAL (SELECT s.part > 0 OR (s.part = 0 AND s.used) AS shared,
                  (s.part > 0 OR (s.part = 0 AND s.used))
                  AND (s.amt - s.part = v_amount
                       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z JOIN jsonb_array_elements(v_matched) m
                                    ON m->'line_idx' = z->'idx' AND m->'head' = z->'head'
                                  WHERE z->'idx' = l->'idx' AND (z->>'amount')::numeric = 0 AND abs((m->>'amount')::numeric) = v_amount)) IS TRUE AS exact) r
              CROSS JOIN LATERAL (
                  -- naechster freier Termin; ist keiner frei, der belegte samt Datum seiner Zeile (fuer die Meldung)
                  SELECT f->'o' AS o, b.busy
                  FROM jsonb_array_elements(v_fit) f
                  LEFT JOIN LATERAL (SELECT li->>'real' AS busy
                                     FROM (SELECT m->'line_idx' AS idx FROM jsonb_array_elements(v_keep) m
                                           WHERE m->'recurring_payment_id' = f->'o'->'rp' AND m->'due_date' = f->'o'->'due'
                                           UNION ALL
                                           SELECT z->'idx' FROM jsonb_array_elements(v_named) z WHERE z->'occ'->'rp' = f->'o'->'rp' AND z->'occ'->'due' = f->'o'->'due') u
                                     JOIN jsonb_array_elements(v_lines) li ON li->'idx' = u.idx LIMIT 1) b ON true
                  WHERE f->'idx' = l->'idx' AND v_t->'heads' @> (f->'o'->'head')
                  ORDER BY b.busy IS NOT NULL, abs((l->>'real')::date - (f->'o'->>'due')::date), f->'o'->>'due', f->'o'->>'rp' LIMIT 1) o
              WHERE v_t->>'date' IN (l->>'d', l->>'real')
                AND CASE WHEN r.shared THEN r.exact OR s.amt - s.part > v_amount ELSE NOT s.used AND s.amt IN (v_amount, v_sum) END
                -- eine hier geloeste Zahlung kommt nicht an dieselbe Zeile zurueck; Uebertrag, Sparplan, Kredit bleiben ungeteilt
                AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z WHERE z->'idx' = l->'idx' AND v_t->'heads' @> (z->'head'))
                AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_keep) m WHERE m->'line_idx' = l->'idx'
                                  AND (m->>'kind' <> 'recurring' OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_occ) x
                                       WHERE x->'rp' = m->'recurring_payment_id' AND x->'due' = m->'due_date' AND NOT (x->>'solo')::boolean)))) q
        WHERE q.best = 1;
        IF jsonb_array_length(v_hits) <> 1 OR v_hits->0->>'busy' IS NOT NULL THEN
            v_code  := 'correction_not_possible';
            v_dates := COALESCE(jsonb_build_array(v_t->'date') - 'null', '[]'::jsonb);
            v_why   := CASE
                WHEN v_hits->0->>'busy' IS NOT NULL THEN '"' || (v_t->>'name') || '" is still ticked off with the payment of ' || (v_hits->0->>'busy')
                     || '; if it does not belong there, also pass "' || (v_t->>'name') || ' | ' || (v_hits->0->>'busy') || ' = 0"'
                WHEN v_hits <> '[]'::jsonb THEN 'several payments of that day fit "' || (v_t->>'name') || '" and cannot be told apart'
                WHEN NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_occ) x WHERE v_t->'heads' @> (x->'head') AND NOT (x->>'solo')::boolean)
                    THEN '"' || (v_t->>'name') || '" is a transfer, savings plan or loan payment: it can only be removed (0), not moved to another payment'
                ELSE 'no payment of ' || (v_t->>'date') || ' near the due date of "' || (v_t->>'name') || '" has room for ' || v_amount
                     || COALESCE((SELECT string_agg(' - "' || (m->>'name') || '" is in the payment of ' || abs((l->>'amt')::numeric) || ' on ' || (l->>'real'), '' ORDER BY l->>'real')
                                  FROM jsonb_array_elements(v_named) z JOIN jsonb_array_elements(v_lines) l ON l->'idx' = z->'idx'
                                  JOIN jsonb_array_elements(v_matched) m ON m->'line_idx' = z->'idx' AND m->'head' = z->'head'
                                  WHERE (z->>'amount')::numeric > 0), '')
                     || '; if it is part of a recognised payment, name every part of it, together exactly that payment' END;
            EXIT;
        END IF;
        v_named := v_named || v_hits;
    END LOOP;

    IF v_code IS NULL AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_open) t)
       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) z WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_matched) m
                         WHERE m->'line_idx' = z->'idx' AND m->'head' = z->'head' AND abs((m->>'amount')::numeric) = (z->>'amount')::numeric)) THEN
        v_code := 'correction_not_possible';
        v_why  := 'these corrections change nothing, the card already shows exactly these amounts';
    END IF;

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

-- fn_statement_match_result (READ, STABLE): Rueckgabe von fn_statement_match und fn_statement_match_corrected aus den Treffern: matched,
--   dazu die Zeilen nach p_cut ohne Treffer (unmatched[]) und ihre Summen je Richtung (unmatched_out, unmatched_in). Zeilen mit kind
--   returned heben sich auf (fn_statement_returned) und zaehlen nicht dazu.
CREATE OR REPLACE FUNCTION finance.fn_statement_match_result(p_cut date, p_lines jsonb, p_matched jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT jsonb_build_object('matched', p_matched, 'unmatched', COALESCE(jsonb_agg(o.idx ORDER BY o.idx), '[]'::jsonb),
                       'unmatched_out', COALESCE(sum(o.amt) FILTER (WHERE o.amt < 0), 0),
                       'unmatched_in', COALESCE(sum(o.amt) FILTER (WHERE o.amt > 0), 0))
            FROM finance.fn_statement_lines(p_cut, p_lines) o
            WHERE o.kind IS DISTINCT FROM 'returned'
              AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m WHERE (m->>'line_idx')::int = o.idx));
END;
$$;
