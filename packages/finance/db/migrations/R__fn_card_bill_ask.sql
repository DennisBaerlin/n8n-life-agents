-- ============================================================
-- fn_card_bill_ask (READ, STABLE) -- die naechste Frage zu den Kreditkartenabrechnungen eines Auszugs
--   Hoechstens eine, Nachfrage vor Erkennen vor Zahlungen, je zur neuesten Abrechnung; der Stand von jetzt zaehlt, nicht der beim Buchen.
--     low       bestaetigte Abrechnung, in die nicht alle markierten Zahlungen passen, aber wenigstens eine fuer sich. Passt keine, gibt es
--               nichts zu entscheiden.
--     bill      Abrechnung mit unbekanntem Absender: ist sie das?
--     payments  zu einer bestaetigten Abrechnung: Zahlungen, die dieser Auszug als fehlend uebersprungen hat, laufen sie ueber die Karte?
--               Nur Konsum dieses Kontos (kein Uebertrag, Sparplan, Kredit), hoechstens cards.list_max_rows, der Rest nach der Antwort.
--   Ohne Antwort kommt jede hoechstens finance.spending_price_max_asks Mal, low je Absender so oft nacheinander. Die Grenze steht nur hier:
--   in fn_card_bill_line kaeme eine unbeantwortete Abrechnung danach als regelmaessige Zahlung zurueck.
--   Eingabe: p_statement_id, p_only (opt: nur diese Frage)
--   RUECKGABE: payload der Prompt-Art card_bill {statement_id, bill (Platz in card_bills ab 0), account_id, subject (= Konto: je Konto lebt eine
--     Frage), ask, items} | NULL. items bei payments [{root_id, head_id, name, amount, dates}], bei low [{recurring_payment_id, head_id, due_date,
--     name, amount}] (alle, auch was nicht hineinpasst), sonst []. Beim Einzeln-Waehlen kommt step (Zahlung ab 0) dazu.
--   Familie: fn_card_bill_low(konto, abrechnung) (READ) = ihre Zahlungen aus low, die noch offen sind; fn_card_bill_low_left(payload) (READ) =
--     items einer Frage low, die noch offen sind, je mit pos (Platz ab 0) und fits (passt in den Rest): eine zweite offene Nachfrage kann sie
--     inzwischen abgehakt haben; fn_card_bill_live(payload) (READ) = die Frage
--     hat noch etwas zu entscheiden; fn_card_bill_asked(payload) (WRITE) = gestellt merken (Zaehler, Tag); fn_card_payment_asked(kopf) (READ) =
--     zur Karte gefragt und hoechstens spending_price_reask_days her: so lange schweigt die Kuendigungs-Frage (fn_advisor_review).
--   Tests: tests/db/finance/test_fn_queue_card_bill.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_card_bill_low(p_account_id int, p_bill jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN (SELECT COALESCE(jsonb_agg(l || jsonb_build_object('head_id', finance.fn_recurring_lineage_head(o.recurring_payment_id)) ORDER BY n), '[]'::jsonb)
              FROM jsonb_array_elements(p_bill->'low') WITH ORDINALITY x(l, n)
              JOIN finance.fn_card_payment_open(p_account_id, (SELECT min((m->>'due_date')::date) FROM jsonb_array_elements(p_bill->'low') m), (p_bill->>'booked_on')::date) o
                ON o.recurring_payment_id = (l->>'recurring_payment_id')::int AND o.due_date = (l->>'due_date')::date);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_low(int, jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_low_left(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    b      jsonb := (SELECT s.card_bills->(p->>'bill')::int FROM finance.bank_statements s WHERE s.id = (p->>'statement_id')::int);
    v_open jsonb := finance.fn_card_bill_low((p->>'account_id')::int, b);
BEGIN
    RETURN (SELECT COALESCE(jsonb_agg(i || jsonb_build_object('pos', n - 1, 'fits', (i->>'amount')::numeric <= (b->>'rest')::numeric) ORDER BY n), '[]'::jsonb)
              FROM jsonb_array_elements(p->'items') WITH ORDINALITY x(i, n)
             WHERE v_open @> jsonb_build_array(jsonb_build_object('recurring_payment_id', i->'recurring_payment_id', 'due_date', i->'due_date')));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_low_left(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_ask(p_statement_id int, p_only text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_max   int   := core.fn_config_require('finance', 'finance', 'spending_price_max_asks')::int;
    v_found jsonb := '{}'::jsonb;
    s       finance.bank_statements%ROWTYPE;
    v_items jsonb;
    b       record;
BEGIN
    SELECT * INTO s FROM finance.bank_statements WHERE id = p_statement_id;
    FOR b IN SELECT e AS bill, n - 1 AS idx, COALESCE(k.status, 'asked') AS status, COALESCE(k.ask_count, 0) AS asks, COALESCE(k.low_asks, 0) AS low_asks
               FROM jsonb_array_elements(s.card_bills) WITH ORDINALITY x(e, n)
               LEFT JOIN LATERAL finance.fn_card_bill_sender(s.account_id, ARRAY(SELECT jsonb_array_elements_text(e->'keys'))) k ON true
              WHERE e->>'status' <> 'booked' ORDER BY (e->>'booked_on')::date DESC, n DESC LOOP
        v_items := NULL;
        IF b.status = 'yes' AND NOT v_found ? 'low' AND b.low_asks < v_max THEN
            v_items := finance.fn_card_bill_low(s.account_id, b.bill);
            IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) i WHERE (i->>'amount')::numeric <= (b.bill->>'rest')::numeric)
               AND (SELECT sum((i->>'amount')::numeric) FROM jsonb_array_elements(v_items) i) > (b.bill->>'rest')::numeric THEN
                v_found := v_found || jsonb_build_object('low', jsonb_build_object('bill', b.idx, 'items', v_items));
            END IF;
        END IF;
        IF b.status = 'asked' AND NOT v_found ? 'bill' AND b.asks < v_max THEN
            v_found := v_found || jsonb_build_object('bill', jsonb_build_object('bill', b.idx, 'items', '[]'::jsonb));
        END IF;
        IF b.status = 'yes' AND NOT v_found ? 'payments' THEN
            SELECT jsonb_agg(jsonb_build_object('root_id', q.root_id, 'head_id', q.head, 'name', q.name, 'amount', q.amount, 'dates', q.dates) ORDER BY q.dates->0, q.name, q.root_id)
              INTO v_items
              FROM (SELECT h.head, m.root_id, hp.name, jsonb_agg(k.due_date ORDER BY k.due_date) AS dates,
                           abs(round((array_agg(COALESCE(finance.fn_recurring_occurrence_amount(r.id, k.due_date), r.amount) ORDER BY k.due_date DESC))[1], 2)) AS amount
                      FROM jsonb_array_elements(s.skipped) x(e)
                      -- ein nachtraeglich gebuchter Termin steht noch in der Liste, hat aber keinen Skip mehr
                      JOIN finance.recurring_payment_skips k ON k.recurring_payment_id = (x.e->>'recurring_payment_id')::int AND k.due_date = (x.e->>'due_date')::date
                      JOIN finance.recurring_payments r ON r.id = k.recurring_payment_id
                     CROSS JOIN LATERAL (SELECT finance.fn_recurring_lineage_head(r.id) AS head) h
                      JOIN finance.recurring_payments hp ON hp.id = h.head AND hp.account_id = s.account_id
                     CROSS JOIN LATERAL (SELECT min(g.id) AS root_id FROM finance.recurring_payments g
                                          WHERE g.predecessor_id IS NULL AND g.id IN (SELECT finance.fn_recurring_lineage(h.head))) m
                      LEFT JOIN finance.card_payments c ON c.root_id = m.root_id AND c.account_id = s.account_id
                     WHERE (c.root_id IS NULL OR c.status = 'asked' AND c.ask_count < v_max)
                       AND EXISTS (SELECT 1 FROM finance.recurring_cashflow_classified f WHERE f.id IN (SELECT finance.fn_recurring_lineage(h.head))
                                                AND f.cashflow_class = 'consumption' AND f.target_account_id IS NULL AND f.amount < 0)
                     GROUP BY h.head, m.root_id, hp.name ORDER BY min(k.due_date), hp.name, m.root_id
                     LIMIT core.fn_config_require('core', 'cards', 'list_max_rows')::int) q;
            IF v_items IS NOT NULL THEN
                v_found := v_found || jsonb_build_object('payments', jsonb_build_object('bill', b.idx, 'items', v_items));
            END IF;
        END IF;
    END LOOP;
    RETURN (SELECT jsonb_build_object('statement_id', s.id, 'account_id', s.account_id, 'subject', s.account_id::text, 'ask', o.ask,
                                      'label', 'credit card question: ' || o.ask) || (v_found->o.ask)
              FROM unnest(ARRAY['low', 'bill', 'payments']) WITH ORDINALITY o(ask, n)
             WHERE v_found ? o.ask AND (p_only IS NULL OR o.ask = p_only) ORDER BY o.n LIMIT 1);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_ask(int, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_live(p jsonb)
RETURNS boolean
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_acct int := (p->>'account_id')::int;
    b      jsonb := (SELECT s.card_bills->(p->>'bill')::int FROM finance.bank_statements s WHERE s.id = (p->>'statement_id')::int);
BEGIN
    RETURN b IS NOT NULL AND CASE p->>'ask'
        WHEN 'bill' THEN NOT EXISTS (SELECT 1 FROM finance.fn_card_bill_sender(v_acct, ARRAY(SELECT jsonb_array_elements_text(b->'keys'))) k WHERE k.status <> 'asked')
        WHEN 'payments' THEN EXISTS (SELECT 1 FROM jsonb_array_elements(p->'items') WITH ORDINALITY x(i, n) JOIN finance.card_payments c ON c.root_id = (i->>'root_id')::int
                                      WHERE c.status = 'asked' AND c.account_id = v_acct AND n > COALESCE((p->>'step')::int, 0))
        ELSE EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_card_bill_low_left(p)) i WHERE (i->>'fits')::boolean AND (i->>'pos')::int >= COALESCE((p->>'step')::int, 0)) END;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_live(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_asked(p jsonb)
RETURNS void
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_acct int    := (p->>'account_id')::int;
    v_keys text[] := ARRAY(SELECT jsonb_array_elements_text(s.card_bills->(p->>'bill')::int->'keys') FROM finance.bank_statements s WHERE s.id = (p->>'statement_id')::int);
    v_id   int    := (SELECT k.id FROM finance.fn_card_bill_sender(v_acct, v_keys) k);
BEGIN
    IF p->>'ask' = 'payments' THEN
        INSERT INTO finance.card_payments AS c (root_id, account_id)
        SELECT (i->>'root_id')::int, v_acct FROM jsonb_array_elements(p->'items') i
        -- auf ein anderes Konto umgezogen: eine andere Karte, also beginnt die Frage von vorn
        ON CONFLICT (root_id) DO UPDATE SET account_id = excluded.account_id, status = 'asked', answered_at = NULL, asked_at = now(),
                                            ask_count = CASE WHEN c.account_id = excluded.account_id THEN c.ask_count + 1 ELSE 1 END
         WHERE c.status = 'asked' OR c.account_id <> excluded.account_id;
    ELSIF p->>'ask' = 'low' THEN
        UPDATE finance.card_bill_senders SET low_asks = low_asks + 1 WHERE id = v_id;
    ELSIF v_id IS NULL THEN
        INSERT INTO finance.card_bill_senders (account_id, keys) VALUES (v_acct, v_keys);
    ELSE
        UPDATE finance.card_bill_senders SET ask_count = ask_count + 1, asked_at = now() WHERE id = v_id;
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_asked(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_payment_asked(p_head_id int)
RETURNS boolean
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN EXISTS (SELECT 1 FROM finance.card_payments c
                    WHERE c.status = 'asked' AND c.root_id IN (SELECT finance.fn_recurring_lineage(p_head_id))
                      AND core.fn_today(c.asked_at) >= core.fn_today() - core.fn_config_require('finance', 'finance', 'spending_price_reask_days')::int);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_payment_asked(int) FROM public;
