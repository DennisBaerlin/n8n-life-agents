-- ============================================================
-- fn_balance_order_findings (READ, STABLE) -- welcher Dauerauftrag zum Ausgleich reicht nicht, ist zu hoch oder fehlt? Hoechstens ein Fund je Konto
--   Konten: aktives Geld-Konto mit eigenen Ausgaben (fn_account_has_expenses). Verglichen wird der groesste Ausgleichs-Auftrag (gleich gross: der aelteste), dessen
--   naechster Termin, erledigt oder nicht, im Monat nach p_today + finance.balance_order_lead_days liegt; gibt es nur spaetere, kein Fund. Gilt ab (on_date) =
--   sein naechster offener Termin ab dann, ohne Auftrag der naechste Monatserste. Betraege allein aus fn_balance_order_need, nichts haengt an current_date.
--   Bedarf einer Ausfuehrung = Abgaenge + Puffer - Eingaenge - uebrige Auftraege, auf volle finance.balance_order_step aufgerundet. Verglichen wird er mit dem Auftrag, nicht
--   das Soll des Kontos mit allen Eingaengen: so ist Vorher nie gleich Nachher. Es zaehlen die naechste (on_date) und die zwei Ausfuehrungen danach:
--     up    der Auftrag deckt den Bedarf an der naechsten und an der dritten nicht, auch mit dem fest geplanten Geld nicht. Neuer Betrag = der kleinere der beiden,
--           calc_on = seine Ausfuehrung. Fehlt nur das Aufrunden, ist genug Puffer da. Was nur voruebergehend fehlt, meldet „Geld wird knapp“ (fn_account_short_due).
--     down  er liegt an allen dreien mindestens einen Schritt darueber, allein mit Geld, das schon einmal da war (p_proven = p_today). Es gilt der Betrag der naechsten,
--           wenn er danach nicht steigt. Er muss auch den geschaetzten Alltag decken. Nie bei unbekanntem Alltag, am Kinderkonto oder wenn der juengste Auszug (period_end) aelter ist als
--           finance.statement_stale_days. Nicht last_reconciled_at wie fn_account_low_state: ein Kontostand aus dem Chat macht die Schaetzung nicht frischer.
--           Auch nicht, solange ein mindestens monatlicher Eingang mit Ende (Elterngeld) oder ein uebriger Auftrag laeuft, der nicht plain ist. Bei up und new
--           zaehlt beides einfach als Geld, bis es endet: sonst schwiege der Bot wegen eines kleinen befristeten Eingangs jahrelang.
--     new   wie up, aber kein Auftrag und mindestens ein Auszug.
--   Darum kein Hin und Her: Senken verlangt drei Ausfuehrungen hintereinander zu hoch. Jede Dreiergruppe ab einer der drei enthaelt die dritte, und dort wird nach up
--   mindestens der neue Betrag gebraucht; belegtes Geld ist nie mehr als geplantes. Nach down reicht er an allen dreien, up verlangt aber, dass er schon an der
--   naechsten nicht reicht. Das gilt auch fuer ein spaetes Ja, weil fn_balance_order_item dann dieselbe Rechnung ohne Nachlass wiederholt.
--   Nur den hoechsten Betrag der drei zu nehmen hiesse, ihn gleich wieder zu senken; zu warten, bis er feststeht, liesse monatelang mehr fehlen als noetig.
--   Kein Fund: neuer Betrag unter einem Schritt; der verglichene Auftrag laesst sich nicht so aendern (fn_balance_order_orders.plain); irgendeiner ist pausiert;
--   ein Kurs fehlt, am Konto oder an der Quelle.
--   Bewusste Grenzen, still, auch wenn Geld fehlt: Der Auftrag reicht an der dritten Ausfuehrung wieder; der einzige Auftrag beginnt erst spaeter; der verglichene traegt
--   schon eine geplante Aenderung. Gehalt je Quartal ist kein regelmaessiges Geld.
--   „Geld wird knapp“ faengt das nicht immer auf: Seine Vorschau endet am naechsten groessten Eingang, oft dem Auftrag selbst (was kurz danach abgeht, sieht sie erst
--   an dem Tag), und bei einem Auszug aelter als finance.statement_stale_days kommt nur der Hinweis auf den alten Auszug.
--   Kein „new“, weil sonst ein zweiter Dauerauftrag entstuende: Das Konto gleicht selbst ein anderes aus; ein Vorschlag fuer einen Uebertrag hierher ist offen; der
--   juengste Auszug zeigt einen Uebertrag ohne geplante Zahlung (bis zum Tag danach, dort bucht der Auszug des anderen Kontos), oder ab einem Schritt
--   ungeklaerten Eingang oder nicht buchbare eigene Uebertraege (fn_statement_lump_other). Eine einmalige Erstattung schweigt so mit, bis zum naechsten Auszug.
--   Quelle bei new: nie ein Konto, auf das selbst ein Ausgleichs-Auftrag geht (das Geld liefe im Kreis). Von den reichenden (fn_balance_order_source.enough) die mit dem hoechsten Eingang, sonst NULL (der Nutzer waehlt). Keine erlaubte: kein Fund.
--   Merker (finance.balance_order_notices) und Empfaenger prueft der Aufrufer.
--   Eingabe: p_today, p_account_id (nur dieses Konto; NULL = alle).
--   Rueckgabe {ok:true, items:[{account_id, direction, currency, on_date (Gilt ab; outflow, inflow und buffer_now sind die Zahlen dort),
--   calc_on (Ausfuehrung, aus der new_amount stammt, „So gerechnet“ liest sie; nach on_date = der Bedarf sinkt bis dahin),
--   day (Monatstag, -1 letzter, -2 vorletzter), old_amount|null, new_amount,
--   order_root_id|null, order_head_id|null, source_account_id|null, source_short|null (fehlt dort danach im Monat; nur bei up), sources (nur bei new: alle
--   erlaubten, das mit dem meisten Rest zuerst; fn_balance_order_source), outflow, inflow (alle Eingaenge samt Auftraegen), buffer_now = inflow - outflow,
--   cause|null {head_id, name, monthly, from}}]} nach account_id. cause nur bei down: genau eine mindestens monatliche Zahlung endet vor on_date, und mit ihr waere
--   der Auftrag nicht zu hoch. Endet eine Jahreszahlung, entfaellt ihre Ruecklage sofort, from laege aber bis zu ein Jahr spaeter.
--   Familie: fn_balance_order_orders(account_id, p_from) (READ) = die Uebertraege auf das Konto ohne Besitzer und nicht einmalig, mit einem offenen Termin ab p_from, je Kette das
--   Glied dieses Termins: (head_id, root_id, rp_id, due, next_on (naechster Termin, auch erledigt), day, amount, source_account_id, plain). plain = der Betrag laesst sich als
--   Dauerauftrag aendern: aktiv, unbefristet, nicht von Hand, jeden Monat an einem Tag, gleiche Waehrung, keine Aenderung und kein Neustart danach. Pausierte stehen mit due
--   NULL dabei.
--   Familie: fn_balance_order_amount(account_id, p_days, head_id, p_order, p_today, p_lower) (READ) = der neue Betrag aus den drei Ausfuehrungen p_days: {amount, calc_on
--   und zur ersten rest (was ohne den Auftrag head_id ankommt), exact (Bedarf vor dem Aufrunden), need (fn_balance_order_need)} | NULL = keine Frage. p_lower = senken.
--   Familie: fn_balance_order_source(source_id, p_days, p_amount, p_replaces, p_today) (READ) = reicht das Konto fuer einen Auftrag ueber p_amount (p_replaces = bisheriger
--   Betrag von dort)? {account_id, income (alle Eingaenge), left = income - Abgaenge - geschaetzter Alltag - p_amount (beide zur ersten Ausfuehrung), enough (an allen
--   dreien mit Puffer, auf volle Schritte; nie bei unbekanntem Alltag), short|null (was an der zweiten und der dritten fehlt, der kleinere Betrag: eine einzelne Luecke
--   beim Jobwechsel zaehlt nicht)} | NULL ohne Kurs. Bewusste Grenze: Ein Eingang, der erst nach der dritten endet, gilt als ausreichend.
--   Tests: tests/db/finance/test_fn_balance_order_findings.sql, test_fn_balance_order_transition.sql, test_prop_balance_order_no_back_and_forth.sql,
--   test_prop_balance_order_vs_fresh.sql, test_prop_balance_order_rows_vs_amount.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_balance_order_orders(p_account_id int, p_from date)
RETURNS TABLE(head_id int, root_id int, rp_id int, due date, next_on date, day int, amount numeric, source_account_id int, plain boolean)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp SET plan_cache_mode = force_generic_plan
AS $$
BEGIN
    RETURN QUERY
    WITH h AS MATERIALIZED (
        SELECT x.head, finance.fn_recurring_next_open(x.head, p_from) AS due,
               (SELECT r.id FROM finance.fn_recurring_lineage(x.head) y(id) JOIN finance.recurring_payments r ON r.id = y.id WHERE r.predecessor_id IS NULL) AS root
          FROM (SELECT DISTINCT finance.fn_recurring_lineage_head(r.id) AS head FROM finance.recurring_payments r WHERE r.target_account_id = p_account_id) x
         WHERE finance.fn_recurring_owner(x.head) IS NULL AND NOT finance.fn_recurring_is_single(x.head)
    )
    SELECT h.head, h.root, r.id, h.due,
           (SELECT min(d) FROM finance.fn_recurring_lineage(h.head) x(id) JOIN finance.recurring_payments n ON n.id = x.id AND n.status = 'active'
             CROSS JOIN LATERAL finance.fn_recurring_link_dates(n.id, GREATEST(p_from, n.first_payment_date)) d),
           COALESCE(r.schedule_day_of_month, extract(day FROM r.first_payment_date))::int, abs(r.amount), r.account_id,
           finance.fn_recurring_last_valid_day(h.head) IS NULL
           AND finance.fn_transfer_executed_by(r.id) <> 'manual'
           AND r.schedule_unit = 'month' AND r.schedule_interval = 1 AND r.schedule_days_of_month IS NULL
           AND sa.currency = ta.currency
           AND NOT EXISTS (SELECT 1 FROM finance.fn_recurring_lineage(h.head) z(id) JOIN finance.recurring_payments n ON n.id = z.id
                            WHERE n.valid_from > h.due AND (n.valid_to IS NULL OR n.valid_to > n.valid_from))
      FROM h
     CROSS JOIN LATERAL finance.fn_recurring_lineage(h.head) y(id)
      JOIN finance.recurring_payments r ON r.id = y.id AND r.status = 'active'
                                       AND r.valid_from <= h.due AND (r.valid_to IS NULL OR r.valid_to > h.due) AND r.target_account_id = p_account_id
      JOIN finance.accounts sa ON sa.id = r.account_id
      JOIN finance.accounts ta ON ta.id = p_account_id
    UNION ALL
    SELECT h.head, h.root, r.id, NULL::date, NULL::date, NULL::int, abs(r.amount), r.account_id, false
      FROM h
     CROSS JOIN LATERAL finance.fn_recurring_lineage(h.head) y(id)
      JOIN finance.recurring_payments r ON r.id = y.id AND r.status = 'paused' AND r.target_account_id = p_account_id
     WHERE EXISTS (SELECT 1 FROM finance.fn_recurring_link_dates(r.id, GREATEST(p_from, r.first_payment_date)));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_orders(int, date) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_source(p_source_id int, p_days date[], p_amount numeric, p_replaces numeric DEFAULT 0, p_today date DEFAULT core.fn_today())
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_step   numeric   := core.fn_config_require('finance', 'finance', 'balance_order_step')::numeric;
    v_n      jsonb;
    v_in     numeric;
    v_out    numeric;
    v_income numeric;
    v_left   numeric[] := '{}';
    v_enough boolean   := true;
    v_short  numeric;
BEGIN
    FOR k IN 1..cardinality(p_days) LOOP
        v_n := finance.fn_balance_order_need(p_source_id, p_days[k], p_today);
        IF (v_n->>'fx_gap')::boolean IS NOT FALSE THEN
            RETURN NULL;
        END IF;
        v_in     := (v_n->>'income')::numeric + (v_n->>'order_total')::numeric;
        v_out    := (v_n->>'outflow')::numeric - p_replaces + (v_n->>'everyday_estimate')::numeric + p_amount;
        v_income := COALESCE(v_income, v_in);
        v_left   := v_left || (v_in - v_out);
        v_enough := v_enough AND v_n->>'everyday_source' IN ('account', 'estimate') AND ceil((v_out + (v_n->>'buffer')::numeric) / v_step) * v_step <= v_in;
    END LOOP;
    -- die naechste Ausfuehrung allein sagt nichts: dort kommt vielleicht gerade das letzte Gehalt, oder einmal keins
    SELECT -max(x) INTO v_short FROM unnest(v_left[2:]) x;
    RETURN jsonb_build_object('account_id', p_source_id, 'income', v_income, 'left', v_left[1], 'short', CASE WHEN v_short > 0 THEN v_short END, 'enough', v_enough);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_source(int, date[], numeric, numeric, date) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_amount(p_account_id int, p_days date[], p_head_id int, p_order numeric, p_today date, p_lower boolean)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_step   numeric := core.fn_config_require('finance', 'finance', 'balance_order_step')::numeric;
    v_n      jsonb;
    v_rest   numeric;
    v_need   numeric;
    v_amount numeric;
    v_new    numeric;
    v_fit    jsonb;
    k        int;
BEGIN
    FOREACH k IN ARRAY CASE WHEN p_lower THEN '{1,2,3}'::int[] ELSE '{1,3}' END LOOP
        v_n := finance.fn_balance_order_need(p_account_id, p_days[k], p_today, CASE WHEN p_lower THEN p_today END);
        v_rest := (v_n->>'income')::numeric + COALESCE((SELECT sum((e->>'monthly')::numeric) FROM jsonb_array_elements(v_n->'orders') e WHERE (e->>'head_id')::int IS DISTINCT FROM p_head_id), 0);
        v_need := (v_n->>'outflow')::numeric + (v_n->>'buffer')::numeric - v_rest;
        v_amount := ceil(v_need / v_step) * v_step;
        v_new := COALESCE(v_new, v_amount);
        IF (v_n->>'fx_gap')::boolean OR v_new < v_step
           OR (CASE WHEN p_lower THEN p_order - v_amount < v_step OR v_amount > v_new ELSE v_need <= COALESCE(p_order, 0) END) THEN
            RETURN NULL;
        END IF;
        v_fit := COALESCE(v_fit, jsonb_build_object('rest', v_rest, 'exact', v_need, 'need', v_n)) || CASE WHEN v_fit IS NULL OR (NOT p_lower AND v_amount < v_new) THEN jsonb_build_object('amount', v_amount, 'calc_on', p_days[k]) ELSE '{}' END;
    END LOOP;
    RETURN v_fit;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_amount(int, date[], int, numeric, date, boolean) FROM public;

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
    v_days    date[];       -- die naechsten drei Ausfuehrungen
    v_fit     jsonb;
    v_n       jsonb;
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
        WITH o AS MATERIALIZED (SELECT * FROM finance.fn_balance_order_orders(v_a.id, v_from))
        SELECT s.*, b.* INTO v_ord
          FROM (SELECT count(*) AS cnt, count(*) FILTER (WHERE o.due IS NULL) AS cnt_paused, count(*) FILTER (WHERE NOT o.plain) AS cnt_other FROM o) s
          LEFT JOIN LATERAL (SELECT o.* FROM o WHERE finance.fn_recurring_starts_within_cycle(o.next_on, 1, 'month', v_from)
                              ORDER BY o.amount DESC, o.root_id LIMIT 1) b ON true;
        CONTINUE WHEN v_ord.cnt_paused > 0 OR NOT v_ord.plain OR (v_ord.head_id IS NULL AND v_ord.cnt > 0);
        v_days := CASE WHEN v_ord.head_id IS NULL THEN ARRAY(SELECT (v_first + make_interval(months => m))::date FROM generate_series(0, 2) m)
                       ELSE ARRAY(SELECT d FROM finance.fn_recurring_link_dates(v_ord.rp_id, v_ord.due) d ORDER BY d LIMIT 3) END;
        SELECT s.id, s.period_start, s.period_end, s.unmatched_in INTO v_stmt
          FROM finance.bank_statements s WHERE s.account_id = v_a.id ORDER BY s.period_end DESC, s.id DESC LIMIT 1;

        v_dir := CASE WHEN v_ord.head_id IS NULL THEN 'new' ELSE 'up' END;
        v_fit := finance.fn_balance_order_amount(v_a.id, v_days, v_ord.head_id, v_ord.amount, p_today, false);
        IF v_fit IS NULL AND v_ord.head_id IS NOT NULL AND NOT v_a.is_kid AND v_stmt.period_end >= p_today - v_stale
           AND v_ord.cnt_other = 0
           AND NOT EXISTS (
            SELECT 1 FROM finance.recurring_payments r
             WHERE r.account_id = v_a.id AND r.amount > 0 AND r.status = 'active' AND finance.fn_period_months(r.schedule_interval, r.schedule_unit) <= 1
               AND finance.fn_recurring_last_valid_day(r.id) IS NOT NULL AND NOT finance.fn_recurring_is_single(r.id) AND NOT finance.fn_tax_refund_expected(r.id)
               AND finance.fn_recurring_next_open(r.id, v_from) IS NOT NULL) THEN
            v_dir := 'down';
            v_fit := finance.fn_balance_order_amount(v_a.id, v_days, v_ord.head_id, v_ord.amount, p_today, true);
        END IF;
        CONTINUE WHEN v_fit IS NULL;
        v_n   := v_fit->'need';
        v_new := (v_fit->>'amount')::numeric;
        v_out := (v_n->>'outflow')::numeric;
        v_in  := (v_fit->>'rest')::numeric + COALESCE(v_ord.amount, 0);
        v_cause := NULL; v_source := v_ord.source_account_id; v_src := NULL; v_sources := '[]'::jsonb;

        IF v_dir = 'down' THEN
            CONTINUE WHEN v_n->>'everyday_source' NOT IN ('account', 'estimate') OR v_new < (v_fit->>'exact')::numeric - (v_n->>'buffer')::numeric + (v_n->>'everyday_estimate')::numeric;
            SELECT e INTO v_cause FROM jsonb_array_elements(v_n->'ended') e
             WHERE jsonb_array_length(v_n->'ended') = 1 AND (SELECT finance.fn_period_months(r.schedule_interval, r.schedule_unit) <= 1 FROM finance.recurring_payments r WHERE r.id = (e->>'head_id')::int)
               AND ceil(((v_fit->>'exact')::numeric + (e->>'monthly')::numeric) / v_step) * v_step > v_ord.amount - v_step;
        ELSIF v_dir = 'up' THEN
            v_src := finance.fn_balance_order_source(v_source, v_days, v_new, v_ord.amount, p_today);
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
              FROM (SELECT a.id, finance.fn_balance_order_source(a.id, v_days, v_new, 0, p_today) AS src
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
            'on_date', v_days[1], 'day', COALESCE(v_ord.day, 1), 'old_amount', v_ord.amount, 'new_amount', v_new,
            'order_root_id', v_ord.root_id, 'order_head_id', v_ord.head_id, 'source_account_id', v_source, 'source_short', v_src->'short', 'sources', v_sources,
            'outflow', v_out, 'inflow', v_in, 'buffer_now', v_in - v_out, 'cause', v_cause, 'calc_on', v_fit->'calc_on');
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'items', v_items);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_findings(date, int) FROM public;
