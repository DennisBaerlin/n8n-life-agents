-- ============================================================
-- fn_statement_card_bill (READ, STABLE) -- Kreditkartenabrechnungen eines Auszugs: markierte Zahlungen abhaken, den Rest stehen lassen
--   Schritt von fn_statement_prepare nach allen Zuordnungen. Je bestaetigter Abrechnung (kind card_bill, fn_card_bill_mark), nach
--   Buchungstag: Alle offenen markierten Termine bis dahin (fn_card_payment_open, hoechstens finance.card_payment_open_days zurueck) ohne
--   eigenen Treffer stecken darin, wenn ihre Summe hineinpasst. Jeder bekommt einen Treffer auf dieser Zeile, und der Zeilenbetrag
--   sinkt um die Summe; Alltag, Einmaliges und Rest-Buchung rechnen damit ohne Sonderregel. Passt die Summe nicht, wird keiner abgehakt:
--   welche fehlt, weiss nur der Nutzer.
--   Eine von Hand gebuchte Abrechnung bleibt, wie sie ist (fn_card_bill_mark): Das Geld der Termine bis zu ihrem Tag ist schon gebucht,
--   also wartet keiner davon auf die naechste. Ein Termin, der direkt vom Konto abging und zurueckkam, steckt in keiner Abrechnung:
--   die Bank holt ihn nach (fn_statement_retried).
--   Eingabe: p_account_id, p_cut, p_period_end, p_lines, p_match {matched, unmatched, ...}
--   RUECKGABE: {lines, match (p_match, neue Treffer stage K mit combined und card_bill, Betrag = Soll, ohne zu lernen; eine ganz
--   aufgeteilte Zeile ist nicht mehr unmatched), keep [{recurring_payment_id, due_date}] (ueberspringt dieser Abgleich nicht: gerade
--   abgehakt oder noch wartend), bills [{status yes|ask|booked (von Hand gebucht), keys, booked_on, amount, rest, month,
--   payments, low (passen nicht hinein): je [{recurring_payment_id, due_date, name, amount}]}] (Betraege positiv)}
--   Familie: fn_card_payment_open, fn_card_bill_mark, fn_statement_unknown_mandates, fn_card_skip_excused, fn_card_bill_notes.
--   Tests: tests/db/finance/test_fn_statement_card_bill.sql, tests/db/finance/test_prop_card_bill_vs_void.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_card_bill(p_account_id int, p_cut date, p_period_end date, p_lines jsonb, p_match jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_days    INT   := core.fn_config_require('finance', 'finance', 'card_payment_open_days')::int;
    v_lines   JSONB := p_lines;
    v_matched JSONB := p_match->'matched';
    v_open    JSONB := p_match->'unmatched';
    v_bills   JSONB := '[]'::jsonb;
    v_keep    JSONB;
    v_hand    DATE;      -- Tag der letzten von Hand gebuchten Abrechnung
    v_due     JSONB;
    v_sum     NUMERIC;
    v_fits    BOOLEAN;
    b         RECORD;
BEGIN
    FOR b IN
        SELECT l.idx, l.d, l.real_d, abs(l.amt) AS amt, l.line,
               CASE WHEN p_match->'unmatched' @> to_jsonb(l.idx) THEN CASE WHEN l.kind = 'card_bill' THEN 'yes' WHEN c.answer = 'ask' THEN 'ask' END
                    WHEN c.answer = 'yes' AND p_match->'matched' @> jsonb_build_array(jsonb_build_object('line_idx', l.idx, 'kind', 'booked')) THEN 'booked' END AS status
        FROM finance.fn_statement_lines(p_cut, p_lines) l
        CROSS JOIN LATERAL (SELECT finance.fn_card_bill_line(p_account_id, l.line) AS answer) c
        WHERE c.answer IS NOT NULL
        ORDER BY l.real_d, l.idx
    LOOP
        CONTINUE WHEN b.status IS NULL;
        v_due := '[]'::jsonb; v_sum := 0;
        IF b.status = 'booked' THEN
            v_hand := b.real_d;
        ELSIF b.status = 'yes' THEN
            SELECT COALESCE(jsonb_agg(to_jsonb(o) ORDER BY o.due_date, o.name, o.recurring_payment_id), '[]'::jsonb), COALESCE(sum(o.amount), 0)
            INTO v_due, v_sum
            FROM finance.fn_card_payment_open(p_account_id, GREATEST(b.real_d - v_days, v_hand + 1), b.real_d) o
            WHERE NOT v_matched @> jsonb_build_array(jsonb_build_object('recurring_payment_id', o.recurring_payment_id, 'due_date', o.due_date))
              AND NOT p_lines @> jsonb_build_array(jsonb_build_object('returned', jsonb_build_object('recurring_payment_id', o.recurring_payment_id, 'due_date', o.due_date)));
        END IF;
        v_fits := v_sum <= b.amt;
        IF v_fits AND v_sum > 0 THEN
            SELECT v_matched || jsonb_agg(jsonb_build_object('line_idx', b.idx, 'stage', 'K', 'kind', 'recurring', 'recurring_payment_id', o->'recurring_payment_id',
                       'due_date', o->'due_date', 'interest_period_end', NULL, 'transaction_id', NULL, 'group_id', NULL, 'other_account_id', NULL, 'tx_date', NULL,
                       'line_date', b.d, 'amount', -(o->>'amount')::numeric, 'expected', -(o->>'amount')::numeric, 'name', o->'name', 'side', 'source',
                       'learn_mandate', NULL, 'learn_iban', NULL, 'combined', true, 'card_bill', true) ORDER BY n)
            INTO v_matched FROM jsonb_array_elements(v_due) WITH ORDINALITY AS x(o, n);
            v_lines := jsonb_set(v_lines, ARRAY[(b.idx - 1)::text, 'amount'], to_jsonb(v_sum - b.amt));
            IF v_sum = b.amt THEN
                SELECT COALESCE(jsonb_agg(u), '[]'::jsonb) INTO v_open FROM jsonb_array_elements(v_open) u WHERE u <> to_jsonb(b.idx);
            END IF;
        END IF;
        v_bills := v_bills || jsonb_build_object('status', b.status, 'keys', to_jsonb(finance.fn_card_bill_keys(b.line)), 'booked_on', b.real_d, 'amount', b.amt,
            'rest', CASE WHEN v_fits THEN b.amt - v_sum ELSE b.amt END, 'month', finance.fn_card_bill_month(b.line),
            'payments', CASE WHEN v_fits THEN v_due ELSE '[]'::jsonb END, 'low', CASE WHEN v_fits THEN '[]'::jsonb ELSE v_due END);
    END LOOP;

    SELECT COALESCE(jsonb_agg(k.e), '[]'::jsonb) INTO v_keep FROM (
        SELECT jsonb_build_object('recurring_payment_id', m->'recurring_payment_id', 'due_date', m->'due_date') AS e
        FROM jsonb_array_elements(v_matched) m WHERE m ? 'card_bill'
        UNION
        SELECT jsonb_build_object('recurring_payment_id', o.recurring_payment_id, 'due_date', o.due_date)
        FROM finance.fn_card_payment_open(p_account_id, GREATEST(p_period_end - v_days, v_hand + 1), p_period_end) o) k;
    RETURN jsonb_build_object('lines', v_lines, 'match', p_match || jsonb_build_object('matched', v_matched, 'unmatched', v_open), 'bills', v_bills, 'keep', v_keep);
END;
$$;

-- fn_card_payment_open (READ, STABLE): offene Termine der Zahlungen, die ueber die Kreditkarte dieses Kontos laufen (fn_card_payment_marked),
--   nur Ausgaben, kein Uebertrag. Was in einer frueher gebuchten Abrechnung steckt, wartet nicht mehr: in einer von Hand gebuchten alles bis
--   zu ihrem Tag, in einer bestaetigten, was sie nicht nennt (payments, low). Die Zahlung lief damals noch nicht erkennbar ueber die Karte,
--   ihr Geld steckt im Rest: Ein Ja gilt ab der naechsten Abrechnung. Abgeleitet statt gespeichert, damit es jede Ruecknahme uebersteht. Was ein frueherer Auszug als Rueckgabe zeigte, wartet auf die Bank (fn_recurring_kept_open), nicht auf die Karte. amount = Soll, positiv.
CREATE OR REPLACE FUNCTION finance.fn_card_payment_open(p_account_id int, p_from date, p_until date)
RETURNS TABLE(recurring_payment_id int, due_date date, name text, amount numeric) LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM finance.card_payments c WHERE c.account_id = p_account_id AND c.status = 'yes') THEN
        RETURN;   -- die Terminliste ist teuer
    END IF;
    RETURN QUERY
    SELECT r.id::int, o.due_date, r.name::text, abs(round(COALESCE(finance.fn_recurring_occurrence_amount(r.id, o.due_date), r.amount), 2))
    FROM finance.fn_recurring_due_open(p_from, p_until) o
    JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
    WHERE r.account_id = p_account_id AND r.target_account_id IS NULL AND r.amount < 0 AND finance.fn_card_payment_marked(r.id)
      AND NOT EXISTS (SELECT 1 FROM finance.bank_statements s, jsonb_array_elements(s.card_bills) b
                      WHERE s.account_id = p_account_id AND (b->>'booked_on')::date >= o.due_date
                        AND (b->>'status' = 'booked' OR b->>'status' = 'yes' AND NOT EXISTS (
                                SELECT 1 FROM jsonb_array_elements((b->'payments') || (b->'low')) m
                                WHERE (m->>'due_date')::date = o.due_date AND (m->>'recurring_payment_id')::int IN (SELECT finance.fn_recurring_lineage(r.id)))))
      AND NOT EXISTS (SELECT 1 FROM finance.bank_statements s
                      WHERE s.account_id = p_account_id AND s.returned @> jsonb_build_array(jsonb_build_object('recurring_payment_id', r.id, 'due_date', o.due_date)));
END;
$$;

-- fn_card_bill_mark (READ, STABLE): bestaetigte Abrechnungen bekommen kind card_bill, damit keine Stufe der Zuordnung sie als einzelne
--   Zahlung nimmt. Nicht, wenn der Nutzer sie schon von Hand gebucht hat (Stufe 0): sie zaehlte sonst doppelt. RUECKGABE: p_lines.
CREATE OR REPLACE FUNCTION finance.fn_card_bill_mark(p_account_id int, p_cut date, p_period_end date, p_lines jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_idx INT[];
BEGIN
    v_idx := ARRAY(SELECT l.idx FROM finance.fn_statement_lines(p_cut, p_lines) l WHERE finance.fn_card_bill_line(p_account_id, l.line) = 'yes');
    IF cardinality(v_idx) = 0 THEN
        RETURN p_lines;
    END IF;
    v_idx := ARRAY(SELECT unnest(v_idx) EXCEPT
                   SELECT (m->>'line_idx')::int FROM jsonb_array_elements(finance.fn_statement_match(p_account_id, p_cut, p_period_end, p_lines)->'matched') m
                   WHERE m->>'kind' = 'booked');
    RETURN (SELECT jsonb_agg(CASE WHEN o::int = ANY (v_idx) THEN l || '{"kind":"card_bill"}'::jsonb ELSE l END ORDER BY o)
            FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS x(l, o));
END;
$$;

-- fn_statement_unknown_mandates (READ, STABLE): Lastschriften ohne Treffer, zu denen es keine geplante Zahlung gibt; eine
--   Kreditkartenabrechnung ist keine (fn_card_bill_line). RUECKGABE: [{name, amount, date}]
CREATE OR REPLACE FUNCTION finance.fn_statement_unknown_mandates(p_account_id int, p_lines jsonb, p_match jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT COALESCE(jsonb_agg(jsonb_build_object('name', COALESCE(NULLIF(l->>'counterparty', ''), l->>'purpose'),
                       'amount', round((l->>'amount')::numeric, 2), 'date', (l->>'date')::date) ORDER BY o), '[]'::jsonb)
            FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS x(l, o)
            WHERE p_match->'unmatched' @> to_jsonb(o) AND (l->>'amount')::numeric < 0
              AND NULLIF(trim(l->>'creditor_id'), '') IS NOT NULL AND NULLIF(trim(l->>'mandate_ref'), '') IS NOT NULL
              AND finance.fn_card_bill_line(p_account_id, l) IS NULL);
END;
$$;

-- fn_card_skip_excused (READ, STABLE): ein uebersprungener Termin einer Zahlung ueber die Kreditkarte, der nicht als ausgeblieben zaehlt:
--   Er lag vor der Antwort des Nutzers, oder eine von Hand gebuchte Abrechnung enthielt ihn.
CREATE OR REPLACE FUNCTION finance.fn_card_skip_excused(p_rp_id int, p_due_date date)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT finance.fn_card_payment_marked(p_rp_id)
       AND (EXISTS (SELECT 1 FROM finance.card_payments c
                    WHERE c.root_id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND p_due_date <= core.fn_today(c.answered_at))
            OR EXISTS (SELECT 1 FROM finance.recurring_payments r JOIN finance.bank_statements s ON s.account_id = r.account_id
                       CROSS JOIN LATERAL jsonb_array_elements(s.card_bills) b
                       WHERE r.id = p_rp_id AND b->>'status' = 'booked' AND (b->>'booked_on')::date >= p_due_date));
$$;

-- fn_card_bill_notes (READ, STABLE): je Abrechnung, in der geplante Zahlungen stecken, ein Satz unter „Abgehakt“: welche, und was uebrig bleibt. Er steht
--   vorn auf der Karte, denn der Nutzer bestaetigt damit, dass die Zahlungen erledigt sind.
--   Eingabe: bills von fn_statement_card_bill, Waehrung. RUECKGABE: [{kind:'note', value, params}]
CREATE OR REPLACE FUNCTION finance.fn_card_bill_notes(p_bills jsonb, p_currency text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', 'note',
                'value', CASE WHEN (b->>'rest')::numeric > 0 THEN CASE jsonb_array_length(b->'payments') WHEN 1 THEN 'finance.note.card_bill_rest_one' ELSE 'finance.note.card_bill_rest' END
                              ELSE CASE jsonb_array_length(b->'payments') WHEN 1 THEN 'finance.note.card_bill_one' ELSE 'finance.note.card_bill' END END,
                'params', jsonb_build_object('amount', core.fn_ui_money((b->>'amount')::numeric, p_currency), 'rest', core.fn_ui_money((b->>'rest')::numeric, p_currency),
                                             'names', finance.fn_card_bill_list(finance.fn_card_bill_named(b->'payments')))) ORDER BY o), '[]'::jsonb)
              FROM jsonb_array_elements(p_bills) WITH ORDINALITY x(b, o)
             WHERE b->>'status' = 'yes' AND jsonb_array_length(b->'payments') > 0);
END;
$$;
