-- ============================================================
-- fn_statement_link_savings (READ, STABLE, Hilfs-fn von fn_statement_prepare) -- frei eingetragene Kaeufe als Sparplan-Ausfuehrung erkennen
--   Traegt der Nutzer den Kauf eines Sparplans von Hand ein, bliebe die Ausfuehrung offen: der Monats-Check meldete sie als
--   fehlend, und eine spaetere Bestaetigung buchte den Kauf doppelt.
--   Je schon erfasstem Kauf ohne Dauerauftrag die naechste offene Ausfuehrung eines Sparplans mit derselben Position und
--   demselben Verrechnungskonto: hoechstens 5 Tage auseinander, Betrag der Buchung +-5 % (mind. 2,00; Muster Stufe B in
--   fn_statement_match). Jede Ausfuehrung und jeder Kauf hoechstens einmal. Nie: ein uebernommener Bestand; ein Sparplan mit
--   Sparziel, dessen Depot eine andere Waehrung hat als das Verrechnungskonto (dieselbe Sperre wie fn_book_stock_buy).
--   Eingabe: p_account (Verrechnungskonto), p_booked (already_booked der Vorschau), p_taken (Zeilen, die schon eine
--   Ausfuehrung belegen), p_pe (period_end).
--   Rueckgabe: p_booked; verknuepfte Eintraege zusaetzlich mit link true, recurring_payment_id, due_date, plan_name.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_link_savings(p_account int, p_booked jsonb, p_taken jsonb, p_pe date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_c   RECORD;
    v_out JSONB  := p_booked;
    v_o   INT[]  := '{}';
    v_due TEXT[] := '{}';
    v_from DATE  := (SELECT min((e->>'tx_date')::date) - 5 FROM jsonb_array_elements(p_booked) e WHERE (e->>'trade')::boolean);
BEGIN
    IF v_from IS NULL THEN RETURN p_booked; END IF;   -- keine Wertpapier-Buchung dabei
    FOR v_c IN
        SELECT b.o::int AS o, d.recurring_payment_id AS rp, d.due_date AS due, sp.name
        FROM jsonb_array_elements(p_booked) WITH ORDINALITY AS b(e, o)
        JOIN finance.transactions t ON t.id = (b.e->>'transaction_id')::int
        JOIN finance.depot_holdings h ON h.id = t.holding_id
        JOIN finance.savings_plans sp ON sp.depot_id = h.account_id
             AND (sp.isin = h.isin OR (sp.isin IS NULL AND h.isin IS NULL AND upper(sp.symbol) = upper(h.symbol)))
        JOIN finance.accounts dep ON dep.id = sp.depot_id
        JOIN finance.accounts acc ON acc.id = p_account
        JOIN finance.fn_recurring_due_open(v_from, p_pe + 5) d
             ON finance.fn_recurring_lineage_head(d.recurring_payment_id) = sp.recurring_payment_id
        JOIN finance.recurring_payments r ON r.id = d.recurring_payment_id AND r.account_id = p_account
        CROSS JOIN LATERAL (SELECT abs(r.amount) AS plan) x
        WHERE (b.e->>'trade')::boolean AND t.category::text = 'buy' AND t.recurring_payment_id IS NULL
          AND finance.fn_statement_plan_fits(t.transaction_date, d.due_date, t.amount, x.plan)
          AND (sp.savings_goal_id IS NULL OR dep.currency = acc.currency)
          AND NOT EXISTS (SELECT 1 FROM finance.transactions g
                          WHERE g.group_id = t.group_id AND g.category::text = 'position_takeover')
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_taken) k
                          WHERE (k->>'recurring_payment_id')::int = d.recurring_payment_id AND (k->>'due_date')::date = d.due_date)
        ORDER BY abs(abs(t.amount) - x.plan), abs(t.transaction_date - d.due_date), d.due_date, b.o, d.recurring_payment_id
    LOOP
        CONTINUE WHEN v_c.o = ANY(v_o) OR (v_c.rp || '|' || v_c.due) = ANY(v_due);
        v_o   := v_o || v_c.o;
        v_due := v_due || (v_c.rp || '|' || v_c.due);
        v_out := jsonb_set(v_out, ARRAY[(v_c.o - 1)::text], (v_out->(v_c.o - 1)) || jsonb_build_object(
                     'link', true, 'recurring_payment_id', v_c.rp, 'due_date', v_c.due, 'plan_name', v_c.name));
    END LOOP;
    RETURN v_out;
END;
$$;

-- ============================================================
-- fn_statement_link_text (READ, Hilfs-fn von fn_statement_prepare) -- Kartenzeile zu einem verknuepften Kauf ("zaehlt als Sparplan")
--   Eingabe: p_entry (Eintrag aus fn_statement_link_savings mit link; line_date = Datum der Bankzeile), p_currency.
--   Rueckgabe: jsonb (core.fn_ui_tpl).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_link_text(p_entry jsonb, p_currency text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT core.fn_ui_tpl('finance.tpl.statement_booked_as_plan_row', jsonb_build_object(
               'name', e.name, 'plan', e.plan_name, 'due', core.fn_ui_date(e.due_date),
               'date', core.fn_ui_date(e.line_date), 'amount', core.fn_ui_money(e.amount, p_currency)))
    FROM jsonb_to_record(p_entry) AS e(name text, plan_name text, due_date date, line_date date, amount numeric);
$$;

-- ============================================================
-- fn_apply_savings_links (ATOMIC WRITE, Hilfs-fn von fn_apply_bank_statement) -- die Verknuepfungen der Vorschau speichern
--   Die Buchung bekommt Dauerauftrag und Faelligkeit (die Ausfuehrung ist damit erledigt) und bei einem Sparplan mit Sparziel
--   die Reserve-Zeilen wie jede Ausfuehrung (fn_book_goal_buy_reserve).
--   Eingabe: p_booked (already_booked der Vorschau). Rueckgabe: ids der verknuepften Buchungen (bank_statements.linked_tx_ids).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_apply_savings_links(p_booked jsonb)
RETURNS int[] LANGUAGE plpgsql AS $$
DECLARE
    v_e   JSONB;
    v_ids INT[] := '{}';
BEGIN
    FOR v_e IN SELECT e FROM jsonb_array_elements(p_booked) e WHERE (e->>'link')::boolean LOOP
        UPDATE finance.transactions
        SET recurring_payment_id = (v_e->>'recurring_payment_id')::int, recurring_due_date = (v_e->>'due_date')::date
        WHERE id = (v_e->>'transaction_id')::int;
        PERFORM finance.fn_book_goal_buy_reserve((v_e->>'transaction_id')::int);
        v_ids := v_ids || (v_e->>'transaction_id')::int;
    END LOOP;
    RETURN v_ids;
END;
$$;

-- ============================================================
-- fn_release_savings_links (ATOMIC WRITE, Hilfs-fn von fn_void_bank_statement) -- die Verknuepfungen eines Auszugs wieder loesen
--   Die Kaeufe bleiben (der Nutzer hat sie eingetragen), die Ausfuehrungen sind wieder offen, die Reserve geht zurueck.
--   Eingabe: p_tx_ids (bank_statements.linked_tx_ids; inzwischen stornierte ids stoeren nicht).
--   Rueckgabe: NULL = erledigt | {ok:false, reason, ...} aus fn_void_goal_reserve, dann ohne Write.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_release_savings_links(p_tx_ids int[])
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_r JSONB := finance.fn_void_goal_reserve(p_tx_ids);
BEGIN
    IF v_r IS NULL THEN
        UPDATE finance.transactions SET recurring_payment_id = NULL, recurring_due_date = NULL WHERE id = ANY(p_tx_ids);
    END IF;
    RETURN v_r;
END;
$$;

-- ============================================================
-- fn_statement_blocked_dues (READ, STABLE, Hilfs-fn von fn_statement_prepare) -- Termine gesperrter Sparplan-Kaeufe
--   Ein Kauf aus der Zeit vor einer Kapitalmassnahme wird nur genannt (blocked, fn_statement_corporate). Seine Ausfuehrung ist nicht
--   ausgeblieben: Sie gilt nicht als fehlend, und der Abgleich ueberspringt sie nicht, sonst liesse sie sich nicht mehr nachtragen.
--   Zuordnung wie fn_statement_link_savings: dieselbe Position, Tag und Betrag nach fn_statement_plan_fits.
--   Eingabe: p_account (Verrechnungskonto), p_lines, p_pe (period_end). Rueckgabe: [{recurring_payment_id, due_date}].
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_blocked_dues(p_account int, p_lines jsonb, p_pe date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_c   RECORD;
    v_o   INT[]  := '{}';
    v_out JSONB  := '[]'::jsonb;
BEGIN
    FOR v_c IN
        SELECT b.o::int AS o, jsonb_build_object('recurring_payment_id', d.recurring_payment_id, 'due_date', d.due_date) AS due
        FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS b(e, o)
        JOIN finance.depot_holdings h ON h.id = finance.fn_statement_holding(p_account, b.e->>'isin', b.e->>'symbol')
        JOIN finance.savings_plans sp ON sp.depot_id = h.account_id
             AND (sp.isin = h.isin OR (sp.isin IS NULL AND h.isin IS NULL AND upper(sp.symbol) = upper(h.symbol)))
        JOIN finance.fn_recurring_due_open((b.e->>'booking_date')::date - 5, p_pe) d
             ON finance.fn_recurring_lineage_head(d.recurring_payment_id) = sp.recurring_payment_id
        JOIN finance.recurring_payments r ON r.id = d.recurring_payment_id AND r.account_id = p_account
        WHERE b.e ? 'blocked' AND b.e->>'kind' = 'buy'
          AND finance.fn_statement_plan_fits((b.e->>'booking_date')::date, d.due_date, (b.e->>'amount')::numeric, abs(r.amount))
        ORDER BY abs((b.e->>'booking_date')::date - d.due_date), b.o, d.due_date, d.recurring_payment_id
    LOOP
        CONTINUE WHEN v_c.o = ANY(v_o) OR v_out @> jsonb_build_array(v_c.due);
        v_o   := v_o || v_c.o;
        v_out := v_out || v_c.due;
    END LOOP;
    RETURN v_out;
END;
$$;

-- ============================================================
-- fn_savings_kept_open (READ, STABLE) -- wartet dieser Sparplan-Termin noch auf seinen gesperrten Kauf (bank_statements.kept_open)?
--   Wie fn_recurring_kept_open nur finance.returned_payment_open_days lang, hier ab dem Ende des Auszugs, der den Kauf zeigte, gerechnet zum
--   Stichtag p_date; danach gilt er wie jeder andere als erledigt (fn_reconcile_open_due).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_savings_kept_open(p_recurring_payment_id int, p_due_date date, p_date date)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM finance.bank_statements s, jsonb_array_elements(s.kept_open) x
                   WHERE (x->>'recurring_payment_id')::int = p_recurring_payment_id AND (x->>'due_date')::date = p_due_date
                     AND p_date - s.period_end <= core.fn_config_require('finance', 'finance', 'returned_payment_open_days')::int);
$$;

-- ============================================================
-- fn_statement_plan_fits (READ, IMMUTABLE) -- passt ein Kauf nach Tag und Betrag zu einer Sparplan-Ausfuehrung?
--   Hoechstens 5 Tage auseinander, Betrag +-5 % (mind. 2,00). Die eine Adresse fuer fn_statement_link_savings und fn_statement_blocked_dues.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_plan_fits(p_day date, p_due date, p_amount numeric, p_plan numeric)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT abs(p_day - p_due) <= 5 AND abs(abs(p_amount) - p_plan) <= GREATEST(p_plan * 0.05, 2);
$$;
