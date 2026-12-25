-- ============================================================
-- fn_statement_tax_refund (READ, STABLE) -- erwartete Steuererstattungen im Kontoauszug
--   Schritt von fn_statement_match nach der gierigen Zuordnung, vor fn_statement_named. Offene Erstattungen
--   (finance.fn_tax_refund_expected) laufen nur hier: ihr Termin ist geschaetzt, das Finanzamt nennt keinen Tag, und sie sind
--   einmalig, eine falsch abgehakte faende die echte nie mehr.
--   Eingabe: p_account_id, p_cut, p_period_end, p_lines, p_matched (Treffer der Zuordnung).
--   Reihenfolge (jede Zeile und jede Erstattung hoechstens einmal, Tag = Buchungsdatum der Bank):
--     1. V = Betrag centgenau und Text nach Finanzamt oder Steuer (fn_is_tax_text); 5 Tage vor dem Bescheiddatum (dem Termin, wenn der frueher liegt)
--        bis finance.tax_refund_wait_days nach dem Termin. Mehrere gleiche: naechster Termin, dann der fruehere.
--     2. V + S = zwei Erstattungen in einer Ueberweisung: gleiche Bedingungen, die Summe passt centgenau und nur ein Paar kommt
--        in Frage; mehrere Paare bleiben offen, auch fuer 3.
--     3. B = 5 Tage vor bis 10 nach dem Termin: centgenau mit jedem Text, bis 5 % (mind. 2,00) Abweichung nur, wenn
--        fn_is_tax_text zutrifft; die Kuerzel (FA, Landeskasse, ESt) reichen dafuer nicht.
--   Eine Zeile, die Stufe B nur ungefaehr einer anderen Einnahme gab, ist fuer 1 und 2 frei; der Treffer dort entfaellt.
--   Lernt keinen Absender (einmalige Zahlung).
--   RUECKGABE: p_matched, neue Treffer mit stage V, B oder S (combined, combined_with wie fn_statement_combined).
--   Tests: tests/db/finance/test_fn_statement_tax_refund.sql, test_tax_expected_refund.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_tax_refund(p_account_id int, p_cut date, p_period_end date, p_lines jsonb,
                                                           p_matched jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_wait  int := core.fn_config_require('finance', 'finance', 'tax_refund_wait_days')::int;
    v_refs  jsonb;
    v_lines jsonb;
    v_new   jsonb := '[]'::jsonb;   -- [{idx, key, stage, amount, main (key der Hauptzahlung)}]
    v_shut  int[] := '{}';          -- Zeilen mit mehreren moeglichen Paaren
    v_h     record;
BEGIN
    -- Ein Bescheid liegt hoechstens rund zwei Wochen vor seinem Termin (fn_tax_notice_date samt Feiertagen)
    SELECT jsonb_agg(jsonb_build_object('key', r.id || ':' || o.due_date, 'rp', r.id, 'due', o.due_date, 'name', r.name,
               'exp', round(COALESCE(finance.fn_recurring_occurrence_amount(r.id, o.due_date), r.amount), 2),
               'first', LEAST(o.due_date, (SELECT min(t.assessment_date) FROM finance.tax_assessment_payments ap
                                           JOIN finance.tax_assessments t ON t.id = ap.tax_assessment_id
                                           WHERE ap.recurring_payment_id = r.id)) - 5))
    INTO v_refs
    FROM finance.fn_recurring_due_open(p_cut - v_wait, p_period_end + 20) o
    JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
    WHERE r.account_id = p_account_id AND finance.fn_tax_refund_expected(r.id);
    IF v_refs IS NULL THEN RETURN p_matched; END IF;

    SELECT COALESCE(jsonb_agg(jsonb_build_object('idx', o.idx, 'd', o.d, 'day', o.real_d, 'amt', o.amt, 'tax', x.tax, 'sure', t.sure, 'open', m.hit IS NULL)), '[]'::jsonb)
    INTO v_lines
    FROM finance.fn_statement_lines(p_cut, p_lines) o
    CROSS JOIN LATERAL (SELECT q.txt, finance.fn_is_tax_text(q.txt) AS sure
                        FROM (SELECT concat_ws(' ', o.line->>'counterparty', o.line->>'purpose') AS txt) q) t
    CROSS JOIN LATERAL (SELECT t.sure
                            -- Kuerzel der Kasse, nur centgenau ("Fa Muster" ist oft eine Firma, die Landeskasse zahlt auch Gehalt)
                            OR t.txt ~* 'landes(ober|haupt)?kasse|\mfa\M(?!\.)|\me-?st\M|\meink\.?\s?st' AS tax) x
    LEFT JOIN LATERAL (SELECT e AS hit FROM jsonb_array_elements(p_matched) e WHERE (e->>'line_idx')::int = o.idx LIMIT 1) m ON true
    WHERE o.amt > 0 AND COALESCE(o.kind, 'cash') = 'cash'
      AND (m.hit IS NULL OR (x.tax AND m.hit->>'stage' = 'B' AND m.hit->>'kind' = 'recurring'
                             AND (m.hit->>'amount')::numeric <> (m.hit->>'expected')::numeric));

    FOR v_h IN
        SELECT (l->>'idx')::int AS idx, r->>'key' AS key, (l->>'amt')::numeric AS amt
        FROM jsonb_array_elements(v_lines) l JOIN jsonb_array_elements(v_refs) r ON (r->>'exp')::numeric = (l->>'amt')::numeric
        WHERE (l->>'tax')::boolean AND (l->>'day')::date BETWEEN (r->>'first')::date AND (r->>'due')::date + v_wait
        ORDER BY abs((l->>'day')::date - (r->>'due')::date), r->>'due', (r->>'rp')::int, (l->>'idx')::int
    LOOP
        v_new := finance.fn_statement_tax_refund_take(v_new, v_h.idx, v_h.key, 'V', v_h.amt);
    END LOOP;

    FOR v_h IN SELECT (l->>'idx')::int AS idx, l FROM jsonb_array_elements(v_lines) l WHERE (l->>'tax')::boolean ORDER BY 1 LOOP
        CONTINUE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_new) n WHERE (n->>'idx')::int = v_h.idx);
        WITH free AS (
            SELECT r, r->>'key' AS key, (r->>'exp')::numeric AS e FROM jsonb_array_elements(v_refs) r
            WHERE (v_h.l->>'day')::date BETWEEN (r->>'first')::date AND (r->>'due')::date + v_wait
              AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_new) n WHERE n->>'key' = r->>'key')),
        two AS (
            SELECT jsonb_build_array(
                       jsonb_build_object('idx', v_h.idx, 'key', a.key, 'stage', 'V', 'amount', a.e, 'main', a.key),
                       jsonb_build_object('idx', v_h.idx, 'key', b.key, 'stage', 'S', 'amount', b.e, 'main', a.key)) AS hits
            FROM free a JOIN free b ON (a.e, a.key) > (b.e, b.key) AND a.e + b.e = (v_h.l->>'amt')::numeric)
        SELECT v_new || CASE WHEN count(*) = 1 THEN (jsonb_agg(hits))->0 ELSE '[]'::jsonb END,
               CASE WHEN count(*) > 1 THEN v_shut || v_h.idx ELSE v_shut END
        INTO v_new, v_shut FROM two;
    END LOOP;

    FOR v_h IN
        SELECT (l->>'idx')::int AS idx, r->>'key' AS key, (l->>'amt')::numeric AS amt
        FROM jsonb_array_elements(v_lines) l
        JOIN jsonb_array_elements(v_refs) r ON (l->>'d')::date - (r->>'due')::date BETWEEN -5 AND 10
        CROSS JOIN LATERAL (SELECT abs((l->>'amt')::numeric - (r->>'exp')::numeric) AS dev) x
        WHERE (l->>'open')::boolean AND (l->>'idx')::int <> ALL (v_shut)
          AND (x.dev <= 0.005 OR ((l->>'sure')::boolean AND x.dev <= GREATEST((r->>'exp')::numeric * 0.05, 2)))
        ORDER BY x.dev, abs((l->>'d')::date - (r->>'due')::date), (l->>'idx')::int, r->>'due', (r->>'rp')::int
    LOOP
        v_new := finance.fn_statement_tax_refund_take(v_new, v_h.idx, v_h.key, 'B', v_h.amt);
    END LOOP;

    RETURN (SELECT COALESCE(jsonb_agg(m ORDER BY o), '[]'::jsonb) FROM jsonb_array_elements(p_matched) WITH ORDINALITY AS k(m, o)
            WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_new) n WHERE n->'idx' = m->'line_idx'))
        || (SELECT COALESCE(jsonb_agg(jsonb_build_object('line_idx', n->'idx', 'stage', n->'stage', 'kind', 'recurring',
                       'recurring_payment_id', r->'rp', 'due_date', r->'due', 'interest_period_end', NULL, 'transaction_id', NULL,
                       'group_id', NULL, 'other_account_id', NULL, 'tx_date', NULL, 'line_date', l->'d', 'amount', n->'amount',
                       'expected', r->'exp', 'name', r->'name', 'side', 'source', 'learn_mandate', NULL, 'learn_iban', NULL)
                   || CASE WHEN n ? 'main' THEN '{"combined": true}'::jsonb ELSE '{}'::jsonb END
                   || CASE WHEN n->>'main' <> n->>'key'
                           THEN jsonb_build_object('combined_with', jsonb_build_object('name', h->'name', 'due_date', h->'due', 'total', l->'amt', 'rest', false))
                           ELSE '{}'::jsonb END ORDER BY o), '[]'::jsonb)
            FROM jsonb_array_elements(v_new) WITH ORDINALITY AS k(n, o)
            JOIN jsonb_array_elements(v_refs) r ON r->'key' = n->'key'
            JOIN jsonb_array_elements(v_lines) l ON l->'idx' = n->'idx'
            LEFT JOIN jsonb_array_elements(v_refs) h ON h->'key' = n->'main');
END;
$$;

-- fn_statement_tax_refund_take (READ HELPER, IMMUTABLE): haengt einen Treffer an, ausser Zeile oder Erstattung ist schon vergeben.
--   Eingabe: p_new (Treffer bisher), p_idx, p_key, p_stage, p_amount. RUECKGABE: Treffer als Array.
CREATE OR REPLACE FUNCTION finance.fn_statement_tax_refund_take(p_new jsonb, p_idx int, p_key text, p_stage text, p_amount numeric)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(p_new) n WHERE (n->>'idx')::int = p_idx OR n->>'key' = p_key) THEN p_new
                ELSE p_new || jsonb_build_object('idx', p_idx, 'key', p_key, 'stage', p_stage, 'amount', p_amount) END;
$$;

-- fn_is_tax_payment (READ HELPER, STABLE): Zahlung an das oder vom Finanzamt? = ein Glied der Kette haengt an einem Steuerbescheid, oder
--   der Name nennt Steuer bzw. Finanzamt (von Hand angelegt). Eingabe: p_rp_id. RUECKGABE: boolean.
CREATE OR REPLACE FUNCTION finance.fn_is_tax_payment(p_rp_id int)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN EXISTS (SELECT 1 FROM finance.recurring_payments r WHERE r.id = p_rp_id AND finance.fn_is_tax_text(r.name))
        OR EXISTS (SELECT 1 FROM finance.tax_assessment_payments ap
                   WHERE ap.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp_id)));
END;
$$;

-- fn_is_tax_text (READ HELPER, IMMUTABLE): nennt der Text Finanzamt oder Steuer? Kanzlei, Berater, Lohnsteuerhilfe und Steuerklasse zaehlen
--   nicht (keine Steuerzahlung), ebenso Grund-, Gewerbe-, Kfz-, Hunde- und Zweitwohnungssteuer (Gemeinde oder Zoll, eigenes Mandat). Eingabe: p_text. RUECKGABE: boolean.
CREATE OR REPLACE FUNCTION finance.fn_is_tax_text(p_text text)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(p_text ~* 'finanzamt|finanzkasse|finanzverwaltung|(?<!(grund|gewerbe|kfz|fahrzeug|hunde|wohnung|wohnungs)[ -]?)steuer(?!\s?-?\s?(berat|kanzlei|hilfe|b(ü|u|ue)ro|klasse|gehilf|fachan))', false);
$$;
