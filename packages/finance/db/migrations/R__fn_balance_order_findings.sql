-- ============================================================
-- fn_balance_order_findings (READ, STABLE) -- welcher Dauerauftrag zum Ausgleich reicht nicht, ist zu hoch oder fehlt? Hoechstens ein Fund je Konto
--   Konten: aktives Geld-Konto mit eigenen Ausgaben (fn_account_has_expenses). Stichtag = naechster offener Termin des groessten Ausgleichs-Auftrags (gleich
--   gross: der aelteste) ab p_today + finance.balance_order_lead_days, ohne Auftrag der naechste Monatserste ab dann. Betraege allein aus fn_balance_order_need
--   am Stichtag, nichts davon haengt an current_date.
--   Neuer Betrag = Bedarf - uebrige Auftraege, auf volle finance.balance_order_step aufgerundet. Jede Lage vergleicht ihn mit dem Auftrag, nicht das Soll des
--   Kontos mit allen Eingaengen: so ist Vorher nie gleich Nachher.
--     up    der am Stichtag geplante Betrag deckt den Bedarf nicht. Fehlt ihm nur das Aufrunden, ist genug Puffer da.
--     down  er liegt mindestens einen Schritt darunter, und alle Eingaenge danach decken auch den geschaetzten Alltag. Nie bei unbekanntem Alltag, am Kinderkonto
--           oder wenn der juengste Auszug (period_end) aelter ist als finance.statement_stale_days. Nicht last_reconciled_at wie fn_account_low_state: ein
--           Kontostand aus dem Chat macht die Schaetzung nicht frischer.
--     new   kein Auftrag, aber mindestens ein Auszug.
--   Kein Fund: neuer Betrag unter einem Schritt; ein Auftrag laesst sich nicht so aendern (fn_balance_order_orders.plain); ein befristeter, mindestens
--   monatlicher Eingang kommt noch (Elterngeld); ein Kurs fehlt, am Konto oder an der Quelle.
--   Kein „new“, weil sonst ein zweiter Dauerauftrag entstuende: Das Konto gleicht selbst ein anderes aus; ein Vorschlag fuer einen Uebertrag hierher ist offen; der
--   juengste Auszug zeigt einen Uebertrag ohne geplante Zahlung (bis zum Tag danach, dort bucht der Auszug des anderen Kontos), oder ab einem Schritt
--   ungeklaerten Eingang oder nicht buchbare eigene Uebertraege (fn_statement_lump_other). Eine einmalige Erstattung schweigt so mit, bis zum naechsten Auszug.
--   Quelle bei new: nie ein Konto, auf das selbst ein Ausgleichs-Auftrag geht (das Geld liefe im Kreis). Von den reichenden (fn_balance_order_source.enough) die mit dem hoechsten Eingang, sonst NULL (der Nutzer waehlt). Keine erlaubte: kein Fund.
--   Merker (finance.balance_order_notices) und Empfaenger prueft der Aufrufer.
--   Eingabe: p_today, p_account_id (nur dieses Konto; NULL = alle). Rueckgabe {ok:true, items:[{account_id, direction, currency, on_date, day (Monatstag, -1 letzter, -2 vorletzter), old_amount|null, new_amount,
--   order_root_id|null, order_head_id|null, source_account_id|null, source_short|null (fehlt dort danach im Monat; nur bei up), sources (nur bei new: alle
--   erlaubten, das mit dem meisten Rest zuerst; fn_balance_order_source), outflow, inflow (alle Eingaenge samt Auftraegen heute), buffer_now = inflow - outflow,
--   cause|null {head_id, name, monthly, from}}]} nach account_id. cause nur bei down: genau eine Zahlung endet vor dem Stichtag, und mit ihr waere der Auftrag nicht
--   zu hoch.
--   Familie: fn_balance_order_orders(account_id, p_from) (READ) = die Uebertraege auf das Konto ohne Besitzer und nicht einmalig, mit einem Termin ab p_from, je Kette das
--   Glied dieses Termins: (head_id, root_id, due, day, amount, source_account_id, plain). plain = der Betrag laesst sich als Dauerauftrag aendern: aktiv, unbefristet,
--   nicht von Hand, jeden Monat an einem Tag, gleiche Waehrung, keine Aenderung und kein Neustart danach. Pausierte stehen mit due NULL dabei.
--   Familie: fn_balance_order_source(source_id, p_on, p_amount, p_replaces, p_today) (READ) = reicht das Konto fuer einen Auftrag ueber p_amount (p_replaces = bisheriger
--   Betrag von dort)? {account_id, income (alle Eingaenge), left = income - Abgaenge - geschaetzter Alltag - p_amount, short = -left|null, enough (mit Puffer, auf volle
--   Schritte; nie bei unbekanntem Alltag)} | NULL ohne Kurs.
--   Tests: tests/db/finance/test_fn_balance_order_findings.sql, test_prop_balance_order_vs_fresh.sql, test_prop_balance_order_rows_vs_amount.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_balance_order_orders(p_account_id int, p_from date)
RETURNS TABLE(head_id int, root_id int, due date, day int, amount numeric, source_account_id int, plain boolean)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN QUERY
    WITH h AS MATERIALIZED (
        SELECT x.head, finance.fn_recurring_next_open(x.head, p_from) AS due,
               (SELECT r.id FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(x.head)) AND r.predecessor_id IS NULL) AS root
          FROM (SELECT DISTINCT finance.fn_recurring_lineage_head(r.id) AS head FROM finance.recurring_payments r WHERE r.target_account_id = p_account_id) x
         WHERE finance.fn_recurring_owner(x.head) IS NULL AND NOT finance.fn_recurring_is_single(x.head)
    )
    SELECT h.head, h.root, h.due, COALESCE(r.schedule_day_of_month, extract(day FROM r.first_payment_date))::int, abs(r.amount), r.account_id,
           finance.fn_recurring_last_valid_day(h.head) IS NULL
           AND finance.fn_transfer_executed_by(r.id) <> 'manual'
           AND r.schedule_unit = 'month' AND r.schedule_interval = 1 AND r.schedule_days_of_month IS NULL
           AND sa.currency = ta.currency
           AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments n
                            WHERE n.id IN (SELECT finance.fn_recurring_lineage(h.head)) AND n.valid_from > h.due AND (n.valid_to IS NULL OR n.valid_to > n.valid_from))
      FROM h
      JOIN finance.recurring_payments r ON r.id IN (SELECT finance.fn_recurring_lineage(h.head)) AND r.status = 'active'
                                       AND r.valid_from <= h.due AND (r.valid_to IS NULL OR r.valid_to > h.due) AND r.target_account_id = p_account_id
      JOIN finance.accounts sa ON sa.id = r.account_id
      JOIN finance.accounts ta ON ta.id = p_account_id
    UNION ALL
    SELECT h.head, h.root, NULL::date, NULL::int, abs(r.amount), r.account_id, false
      FROM h
      JOIN finance.recurring_payments r ON r.id IN (SELECT finance.fn_recurring_lineage(h.head)) AND r.status = 'paused' AND r.target_account_id = p_account_id
     WHERE EXISTS (SELECT 1 FROM finance.fn_recurring_link_dates(r.id, GREATEST(p_from, r.first_payment_date)));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_orders(int, date) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_source(p_source_id int, p_on date, p_amount numeric, p_replaces numeric DEFAULT 0, p_today date DEFAULT core.fn_today())
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_step numeric := core.fn_config_require('finance', 'finance', 'balance_order_step')::numeric;
    v_n    jsonb   := finance.fn_balance_order_need(p_source_id, p_on, p_today);
    v_in   numeric := (v_n->>'income')::numeric + (v_n->>'order_total')::numeric;
    v_out  numeric := (v_n->>'outflow')::numeric - p_replaces + (v_n->>'everyday_estimate')::numeric + p_amount;
BEGIN
    IF (v_n->>'fx_gap')::boolean IS NOT FALSE THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('account_id', p_source_id, 'income', v_in, 'left', v_in - v_out, 'short', CASE WHEN v_out > v_in THEN v_out - v_in END,
        'enough', v_n->>'everyday_source' IN ('account', 'estimate') AND ceil((v_out + (v_n->>'buffer')::numeric) / v_step) * v_step <= v_in);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_source(int, date, numeric, numeric, date) FROM public;

DROP FUNCTION IF EXISTS finance.fn_balance_order_findings(date);
CREATE OR REPLACE FUNCTION finance.fn_balance_order_findings(p_today date DEFAULT core.fn_today(), p_account_id int DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_step    numeric := core.fn_config_require('finance', 'finance', 'balance_order_step')::numeric;
    v_stale   int     := core.fn_config_require('finance', 'finance', 'statement_stale_days')::int;
    v_from    date    := p_today + core.fn_config_require('finance', 'finance', 'balance_order_lead_days')::int;
    v_first   date    := (date_trunc('month', v_from - 1) + interval '1 month')::date;
    v_kids    text[]  := ARRAY(SELECT hp.person_id FROM core.fn_household_persons() hp WHERE hp.role = 'child');
    v_items   jsonb   := '[]'::jsonb;
    v_a       record;
    v_ord     record;
    v_stmt    record;
    v_n       jsonb;
    v_need    numeric;      -- Bedarf ohne die uebrigen Auftraege
    v_new     numeric;
    v_in      numeric;
    v_out     numeric;
    v_dir     text;
    v_cause   jsonb;
    v_source  int;
    v_src     jsonb;
    v_sources jsonb;
BEGIN
    FOR v_a IN
        SELECT a.id, a.currency, COALESCE(a.owner_person_id = ANY (v_kids), false) AS is_kid
          FROM finance.accounts a
         WHERE a.account_type = 'cash' AND a.status = 'active' AND (p_account_id IS NULL OR a.id = p_account_id) AND finance.fn_account_has_expenses(a.id)
         ORDER BY a.id
    LOOP
        CONTINUE WHEN EXISTS (SELECT 1 FROM finance.fn_balance_order_orders(v_a.id, v_from) o WHERE NOT o.plain);
        CONTINUE WHEN EXISTS (
            SELECT 1 FROM finance.recurring_payments r
             WHERE r.account_id = v_a.id AND r.amount > 0 AND r.status = 'active' AND finance.fn_period_months(r.schedule_interval, r.schedule_unit) <= 1
               AND finance.fn_recurring_last_valid_day(r.id) IS NOT NULL AND NOT finance.fn_recurring_is_single(r.id) AND NOT finance.fn_tax_refund_expected(r.id)
               AND finance.fn_recurring_next_open(r.id, v_from) IS NOT NULL);
        SELECT o.* INTO v_ord FROM finance.fn_balance_order_orders(v_a.id, v_from) o ORDER BY o.amount DESC, o.root_id LIMIT 1;

        v_n := finance.fn_balance_order_need(v_a.id, COALESCE(v_ord.due, v_first), p_today);
        CONTINUE WHEN (v_n->>'fx_gap')::boolean;
        v_out  := (v_n->>'outflow')::numeric;
        v_in   := (v_n->>'income')::numeric + (v_n->>'order_total')::numeric;
        v_need := (v_n->>'need')::numeric - ((v_n->>'order_total')::numeric - COALESCE(v_ord.amount, 0));
        v_new  := ceil(v_need / v_step) * v_step;
        CONTINUE WHEN v_new < v_step;

        SELECT s.id, s.period_start, s.period_end, s.unmatched_in INTO v_stmt
          FROM finance.bank_statements s WHERE s.account_id = v_a.id ORDER BY s.period_end DESC, s.id DESC LIMIT 1;
        v_dir := CASE WHEN v_ord.head_id IS NULL THEN 'new' WHEN v_need > v_ord.amount THEN 'up' WHEN v_ord.amount - v_new >= v_step THEN 'down' END;
        v_cause := NULL; v_source := v_ord.source_account_id; v_src := NULL; v_sources := '[]'::jsonb;

        IF v_dir IS NULL THEN
            CONTINUE;
        ELSIF v_dir = 'down' THEN
            CONTINUE WHEN v_a.is_kid OR v_n->>'everyday_source' NOT IN ('account', 'estimate') OR v_stmt.period_end IS NULL OR v_stmt.period_end < p_today - v_stale
                          OR v_in - v_ord.amount + v_new < v_out + (v_n->>'everyday_estimate')::numeric;
            SELECT e INTO v_cause FROM jsonb_array_elements(v_n->'ended') e
             WHERE jsonb_array_length(v_n->'ended') = 1 AND ceil((v_need + (e->>'monthly')::numeric) / v_step) * v_step > v_ord.amount - v_step;
        ELSIF v_dir = 'up' THEN
            v_src := finance.fn_balance_order_source(v_source, v_ord.due, v_new, v_ord.amount, p_today);
            CONTINUE WHEN v_src IS NULL;
        ELSE
            CONTINUE WHEN v_stmt.id IS NULL OR v_stmt.unmatched_in >= v_step
                OR (SELECT lo.other FROM finance.fn_statement_lump_other(v_stmt.id) lo) >= v_step
                OR EXISTS (SELECT 1 FROM finance.transactions t
                            WHERE t.account_id = v_a.id AND t.category::text = 'transfer' AND t.amount > 0 AND t.recurring_payment_id IS NULL
                              AND t.transaction_date BETWEEN v_stmt.period_start AND v_stmt.period_end + 1)
                OR EXISTS (SELECT 1 FROM finance.import_staging s
                            WHERE s.entity_type = 'recurring_transfer' AND s.status = 'staged' AND s.origin = 'recurring_suggestion'
                              AND (s.payload->>'to_account_id')::int = v_a.id AND NOT finance.fn_recurring_suggestion_expired(s.batch_id))
                OR EXISTS (SELECT 1 FROM finance.accounts k CROSS JOIN LATERAL finance.fn_balance_order_orders(k.id, v_from) o
                            WHERE k.account_type = 'cash' AND k.status = 'active' AND k.id <> v_a.id AND o.source_account_id = v_a.id AND o.due IS NOT NULL
                              AND finance.fn_account_has_expenses(k.id));
            SELECT COALESCE(jsonb_agg(c.src ORDER BY (c.src->>'left')::numeric DESC, c.id), '[]'::jsonb),
                   (array_agg(c.id ORDER BY (c.src->>'income')::numeric DESC, c.id) FILTER (WHERE (c.src->>'enough')::boolean))[1]
              INTO v_sources, v_source
              FROM (SELECT a.id, finance.fn_balance_order_source(a.id, v_first, v_new, 0, p_today) AS src
                      FROM finance.accounts a
                     WHERE a.account_type = 'cash' AND a.status = 'active' AND a.id <> v_a.id AND a.currency = v_a.currency
                       AND (a.owner_person_id IS NULL OR a.owner_person_id <> ALL (v_kids))
                       AND NOT EXISTS (SELECT 1 FROM finance.fn_balance_order_orders(a.id, v_from) o WHERE o.due IS NOT NULL)
                       -- sonst stuende auch ein Tagesgeldkonto zur Wahl
                       AND (finance.fn_account_is_payment(a.id) OR jsonb_array_length(finance.fn_balance_order_need(a.id, v_first, p_today)->'incomes') > 0)) c
             WHERE c.src IS NOT NULL;
            CONTINUE WHEN v_sources = '[]'::jsonb;
        END IF;

        v_items := v_items || jsonb_build_object('account_id', v_a.id, 'direction', v_dir, 'currency', v_a.currency,
            'on_date', COALESCE(v_ord.due, v_first), 'day', COALESCE(v_ord.day, 1), 'old_amount', v_ord.amount, 'new_amount', v_new,
            'order_root_id', v_ord.root_id, 'order_head_id', v_ord.head_id, 'source_account_id', v_source, 'source_short', v_src->'short', 'sources', v_sources,
            'outflow', v_out, 'inflow', v_in, 'buffer_now', v_in - v_out, 'cause', v_cause);
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'items', v_items);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_findings(date, int) FROM public;
