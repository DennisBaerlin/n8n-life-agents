-- ============================================================
-- fn_book_corporate_action (ATOMIC WRITE) -- Kapitalmassnahme an einer Depot-Position buchen
--   split       Aktiensplit oder Zusammenlegung, auf Wunsch mit neuer ISIN. 1:1 nur, wo ein Split fehlt, der in einem anderen Depot steht
--               (fn_split_missing, dessen Tag): Der Nutzer bestaetigt, dass die Stuecke hier schon neue sind. Nichts aendert sich, der Kurs zaehlt wieder.
--   isin_change neue Kennung oder Umtausch in ein anderes Papier, mit oder ohne Verhaeltnis.
--   spin_off    Abspaltung: neue Position mit Einstand 0; die alte behaelt ihren ganzen Einstand (die Karte sagt es).
--   write_off   wertlos ausgebucht: alle Stuecke weg, kein Geld.
--   Eine Buchung category corporate_action (amount 0, shares = Aenderung) auf dem Verrechnungskonto + eine Zeile
--   finance.corporate_actions. Stuecke = Bestand vor dem Tag x neu : alt, auf 8 Stellen; was am Tag selbst gekauft oder verkauft
--   wurde, zaehlt schon in neuen Stuecken. Das bezahlte Geld bleibt (fn_holding_avg_cost). symbol bleibt: Es ist der Schluessel der
--   Kursreihe, ein neuer Ticker geht nach provider_symbol. Sparplaene des Depots mit der alten ISIN wechseln mit.
--   isin_change ohne neues Kuerzel: das alte wird nicht weiter abgefragt (es liefert den Kurs des alten Papiers), sondern die neue ISIN;
--   findet der Kursdienst dazu nichts, fehlt der Kurs und wird gemeldet. Ein Split mit neuer ISIN behaelt das Kuerzel.
--   write_off nimmt auch weg, was am Tag selbst dazukam (Split, Kauf).
--   Die Karte nennt andere Depots mit demselben Papier, in denen die Massnahme fehlt (fn_split_unrecorded), und Stuecke mit altem
--   Kaufdatum, die erst nach dem Tag eingetragen wurden (vielleicht schon neue).
--   Barausgleich (cash_amount): das Bruchstueck ueber den ganzen Stuecken wird in derselben Gruppe verkauft (fn_book_stock_sell).
--   Ruecknahme: fn_void_transaction (die ganze Gruppe, stellt Kennungen wieder her).
--   Eingabe jsonb: holding_id, kind, action_date (Pflicht, ISO oder relativ), ratio_new, ratio_old (Stuecke danach : davor; bei
--   spin_off neue Stuecke je alte), new_isin, new_name, new_symbol, new_shares (spin_off, statt Verhaeltnis), cash_amount.
--   depot_id statt holding_id nur bei spin_off mit new_shares (Bank-Datei: die alte Position steht nicht in der Zeile).
--   Rueckgabe: {ok:true, transaction_id, group_id, holding_id (bei spin_off die neue Position), kind, shares_before, shares_after,
--   avg_before, avg_after, fraction_shares (Bruchstueck danach; mit Barausgleich das verkaufte), cash_tx_id, settlement_balance,
--   settlement_change, other_depots [{holding_id, depot_label}], effective, card_lines}.
--   {ok:false, reason, code}: invalid_kind, invalid_date, date_missing, ratio_missing, ratio_unchanged, invalid_isin, isin_missing,
--   isin_unchanged, isin_taken (mit transaction_ids und dem ganzen Weg), no_shares, already_booked
--   (fn_corporate_action_repeat), corporate_action_after, later_sales, invalid_cash,
--   shares_missing, name_missing, price_ambiguous (fn_ambiguous_number); ohne code: eine Zahl ist unlesbar. RAISE nur bei unbekannter holding_id.
--   Tests: tests/db/finance/test_fn_book_corporate_action.sql, test_corporate_action_isin.sql,
--   test_prop_corporate_action_vs_replay.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_book_corporate_action(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_kind   TEXT := NULLIF(btrim(p->>'kind'), '');
    v_h      finance.depot_holdings%ROWTYPE;   -- die alte Position
    v_n      finance.depot_holdings%ROWTYPE;   -- die geaenderte Position danach
    v_settle INT;
    v_ccy    TEXT;
    v_dates  JSONB;
    v_day    DATE;
    v_new    NUMERIC := finance.fn_parse_numeric_or_null(p, 'ratio_new', false);
    v_old    NUMERIC := finance.fn_parse_numeric_or_null(p, 'ratio_old', false);
    v_isin   TEXT := upper(NULLIF(btrim(p->>'new_isin'), ''));
    v_name   TEXT := NULLIF(btrim(p->>'new_name'), '');
    v_symbol TEXT := NULLIF(btrim(p->>'new_symbol'), '');
    v_units  NUMERIC := finance.fn_parse_numeric_or_null(p, 'new_shares', false);
    v_cash   NUMERIC := finance.fn_parse_numeric_or_null(p, 'cash_amount', true);
    v_before NUMERIC;
    v_after  NUMERIC;
    v_frac   NUMERIC := 0;
    v_min    NUMERIC;
    v_prev   RECORD;
    v_block  JSONB;
    v_target INT;
    v_avg    NUMERIC;
    v_plans  INT[] := '{}';
    v_group  UUID := gen_random_uuid();
    v_tx     INT;
    v_sell   JSONB;
    v_sell_id INT;
    v_bal    NUMERIC;
    v_what   TEXT;
    v_ids    INT[];
    v_feed   TEXT;       -- neues Kurs-Symbol
    v_late   NUMERIC;    -- Stuecke von vor dem Tag, erst danach eingetragen
    v_other  JSONB;
    v_card   JSONB;
BEGIN
    IF v_kind IS NULL OR v_kind NOT IN ('split', 'isin_change', 'spin_off', 'write_off') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_kind',
            'reason', 'kind must be split, isin_change, spin_off or write_off, got ' || COALESCE(v_kind, 'nothing') || '.');
    END IF;
    IF NULLIF(btrim(p->>'action_date'), '') IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'date_missing',
            'reason', 'The day it took effect is missing. Ask the user (it is in the message of the bank).');
    END IF;
    v_dates := finance.fn_ambiguous_number(p, 'ratio_new', 'ratio_old', 'new_shares');   -- "1.000" als Text: 1 oder 1000?
    IF v_dates IS NOT NULL THEN RETURN v_dates; END IF;
    v_dates := finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY['action_date']), ARRAY['cash_amount'], ARRAY['ratio_new', 'ratio_old', 'new_shares']);
    IF (v_dates->>'ok')::boolean IS DISTINCT FROM true THEN RETURN v_dates; END IF;
    v_day := (v_dates->'p'->>'action_date')::date;
    IF v_day > core.fn_today() THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_date',
            'reason', 'The day ' || v_day || ' is in the future. Book it once it has taken effect.');
    END IF;

    SELECT * INTO v_h FROM finance.depot_holdings WHERE id = (p->>'holding_id')::int;
    IF v_kind = 'spin_off' AND NOT p ? 'holding_id' AND p ? 'depot_id' THEN   -- Bank-Datei: sie nennt die alte Position nicht
        SELECT d.id, d.currency INTO v_h.account_id, v_h.currency FROM finance.accounts d WHERE d.id = (p->>'depot_id')::int;
    ELSIF v_h.id IS NULL THEN
        RAISE EXCEPTION 'Holding % not found.', COALESCE(p->>'holding_id', 'null');
    END IF;
    SELECT d.settlement_account_id INTO v_settle FROM finance.accounts d WHERE d.id = v_h.account_id;
    -- Konto vor Position sperren (Grund: fn_book_stock_buy)
    PERFORM 1 FROM finance.account_balances WHERE account_id = v_settle FOR UPDATE;
    IF v_h.id IS NOT NULL THEN SELECT * INTO v_h FROM finance.depot_holdings WHERE id = v_h.id FOR UPDATE; END IF;
    SELECT currency INTO v_ccy FROM finance.accounts WHERE id = v_settle;
    v_bal := finance.fn_get_balance(v_settle);

    -- Verhaeltnis: beide Zahlen oder keine
    IF (v_kind = 'split' OR COALESCE(NULLIF(btrim(p->>'ratio_new'), ''), NULLIF(btrim(p->>'ratio_old'), '')) IS NOT NULL)
       AND (v_new > 0 AND v_old > 0) IS DISTINCT FROM true THEN
        RETURN jsonb_build_object('ok', false, 'code', 'ratio_missing',
            'reason', 'Give the ratio as two positive numbers: ratio_new units for ratio_old old ones (10 and 1 when 1 share becomes 10). Ask the user, never guess it.');
    END IF;
    IF v_kind = 'write_off' THEN v_new := NULL; v_old := NULL; END IF;
    IF v_kind = 'split' AND v_new = v_old AND finance.fn_split_missing(v_h.id)->>'date' IS DISTINCT FROM v_day::text THEN
        RETURN jsonb_build_object('ok', false, 'code', 'ratio_unchanged',
            'reason', 'With this ratio the number of units stays the same. Ask the user for the ratio; if only the ISIN changed, use kind isin_change.');
    END IF;

    IF v_isin IS NOT NULL AND v_isin !~ '^[A-Z]{2}[A-Z0-9]{9}[0-9]$' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_isin', 'reason', '"' || v_isin || '" is not a valid ISIN (12 characters). Ask the user.');
    END IF;
    IF v_kind = 'isin_change' AND v_isin IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'isin_missing', 'reason', 'The new ISIN is missing. Ask the user.');
    END IF;
    IF v_kind IN ('split', 'isin_change') AND v_isin = upper(v_h.isin) THEN
        IF v_kind = 'isin_change' THEN
            RETURN jsonb_build_object('ok', false, 'code', 'isin_unchanged', 'reason', 'This position already has the ISIN ' || v_isin || '. Nothing to change.');
        END IF;
        v_isin := NULL;
    END IF;
    IF v_kind IN ('split', 'isin_change') AND v_isin IS NOT NULL THEN
        SELECT x.id INTO v_target FROM finance.depot_holdings x WHERE x.account_id = v_h.account_id AND x.id <> v_h.id AND upper(x.isin) = v_isin LIMIT 1;
        IF FOUND THEN
            v_ids := ARRAY(SELECT max(t.id) FROM finance.transactions t WHERE t.holding_id = v_target GROUP BY COALESCE(t.group_id::text, t.id::text)
                           ORDER BY min(t.transaction_date) DESC, max(t.id) DESC);   -- ein Storno nimmt die ganze Gruppe
            RETURN jsonb_build_object('ok', false, 'code', 'isin_taken', 'transaction_ids', to_jsonb(v_ids),
                'reason', 'This depot already has another position with the ISIN ' || v_isin || ', and two positions cannot be merged. The way: '
                       || CASE WHEN cardinality(v_ids) > 0 THEN 'void its bookings in this order with tool_void_transaction (transaction id ' || array_to_string(v_ids, ', ') || '), then ' ELSE '' END
                       || 'delete the empty position (tool_delete_holding), then book this again'
                       || CASE WHEN cardinality(v_ids) > 0 THEN ', and afterwards book the voided ones again, oldest first; they then go to this position' ELSE '' END
                       || '. Tell the user all steps before you start.');
        END IF;
    END IF;

    -- Nie doppelt (fn_corporate_action_repeat)
    SELECT c.transaction_id, c.action_date, c.kind INTO v_prev
    FROM finance.corporate_actions c
    WHERE c.transaction_id = finance.fn_corporate_action_repeat(v_h.id, v_kind, v_day, v_new, v_old, v_isin,
                                 CASE WHEN v_kind = 'spin_off' THEN finance.fn_depot_holding_id(v_h.account_id, v_isin, finance.fn_holding_symbol(v_symbol, v_isin)) END);
    IF FOUND THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_booked', 'transaction_id', v_prev.transaction_id,
            'reason', 'This position already has a booking of this kind (' || v_prev.kind || ' of ' || v_prev.action_date || ', transaction id '
                   || v_prev.transaction_id || '). Nothing was booked. If that one is wrong, void it first (tool_void_transaction).');
    END IF;

    SELECT COALESCE(sum(t.shares), 0) INTO v_before
    FROM finance.transactions t WHERE t.holding_id = v_h.id AND (t.transaction_date < v_day OR (v_kind = 'write_off' AND t.transaction_date = v_day));
    IF v_before <= 0 AND v_h.id IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'no_shares',
            'reason', 'No units of this position are booked before ' || v_day || '. Units booked on or after that day count as already in new units, so there may be '
                   || 'nothing to change. Ask the user for the day and for the number of units the bank shows now.');
    END IF;

    v_avg := v_h.average_purchase_price;
    IF v_kind = 'spin_off' THEN
        IF v_new IS NOT NULL THEN
            v_after := round(v_before * v_new / v_old, 8);
            IF v_units IS NOT NULL AND v_units <> v_after THEN
                RETURN jsonb_build_object('ok', false, 'code', 'shares_missing',
                    'reason', 'The ratio gives ' || trim_scale(v_after) || ' new units, but ' || trim_scale(v_units) || ' were named. Ask the user how many units the bank booked and pass only new_shares.');
            END IF;
        ELSE
            v_after := v_units;
        END IF;
        IF v_after IS NULL OR v_after <= 0 OR v_after <> round(v_after, 8) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'shares_missing',
                'reason', 'The number of new units is missing or not a positive number (at most 8 decimal places). Ask the user how many the bank booked.');
        END IF;
        IF v_name IS NULL OR finance.fn_holding_symbol(v_symbol, v_isin) IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'name_missing',
                'reason', 'The new position needs its name and its ISIN or ticker. Ask the user.');
        END IF;
        IF v_isin = upper(v_h.isin) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'isin_unchanged', 'reason', 'The new position needs its own ISIN, ' || v_isin || ' belongs to the old one. Ask the user.');
        END IF;
        v_target := finance.fn_depot_holding_id(v_h.account_id, v_isin, finance.fn_holding_symbol(v_symbol, v_isin));
    ELSE
        v_target := v_h.id;
        v_after := CASE WHEN v_kind = 'write_off' THEN 0 WHEN v_new IS NULL THEN v_before ELSE round(v_before * v_new / v_old, 8) END;
        IF v_kind <> 'write_off' AND v_after <= 0 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'no_shares', 'reason', 'With this ratio nothing of the position is left. Ask the user for the ratio.');
        END IF;
    END IF;

    IF NULLIF(btrim(p->>'cash_amount'), '') IS NOT NULL THEN
        v_frac := CASE WHEN v_kind IN ('split', 'isin_change') THEN v_after - trunc(v_after) ELSE 0 END;
        IF v_cash IS NULL OR v_cash <= 0 OR v_frac = 0 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'invalid_cash',
                'reason', CASE WHEN v_frac = 0 THEN 'No fraction of a unit is left over, so there is nothing the bank could have paid out. Check the ratio with the user, or call again without cash_amount.'
                               ELSE 'cash_amount must be the positive amount credited for the fraction of a unit, got ' || (p->>'cash_amount') || '.' END);
        END IF;
    END IF;

    -- Spaetere Massnahmen rechnen mit dem Bestand von davor; spaetere Verkaeufe duerfen nicht mehr Stuecke brauchen, als bleiben.
    v_block := finance.fn_corporate_action_guard(v_target, v_day, '{}',
                   v_kind IN ('split', 'isin_change') AND COALESCE(v_isin, v_name, v_symbol) IS NOT NULL);
    IF v_block IS NOT NULL THEN RETURN v_block; END IF;
    IF v_kind <> 'spin_off' THEN
        SELECT min(x.run) INTO v_min
        FROM (SELECT v_after - v_frac + sum(t.shares) OVER (ORDER BY t.transaction_date, (t.category::text = 'corporate_action') DESC, t.id) AS run
              FROM finance.transactions t
              WHERE t.holding_id = v_h.id AND t.transaction_date >= v_day AND t.shares IS NOT NULL
                AND (v_kind <> 'write_off' OR t.transaction_date > v_day)) x;
        IF v_min < 0 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'later_sales',
                'reason', 'After this only ' || trim_scale(v_after - v_frac) || ' units are left, but later sales need more. They were probably booked in units from before. '
                       || 'Check the ratio and the day with the user; to correct the sales, void them first (tool_void_transaction), then book this, then book them again.');
        END IF;
    END IF;

    -- ab hier wird geschrieben
    IF v_target IS NULL THEN
        v_target := finance.fn_depot_holding_id(v_h.account_id, v_isin, finance.fn_holding_symbol(v_symbol, v_isin),
                        jsonb_build_object('name', v_name, 'currency', v_h.currency));
    END IF;
    v_what := CASE v_kind WHEN 'split' THEN 'Aktiensplit ' || trim_scale(v_new) || ':' || trim_scale(v_old)
                          WHEN 'isin_change' THEN 'Neue Kennung' WHEN 'spin_off' THEN 'Abspaltung' ELSE 'Wertlos ausgebucht' END;
    INSERT INTO finance.transactions (account_id, holding_id, category, amount, shares, transaction_date, description, group_id)
    VALUES (v_settle, v_target, 'corporate_action', 0, v_after - CASE WHEN v_kind = 'spin_off' THEN 0 ELSE v_before END, v_day,
            left(v_what || ' ' || COALESCE(CASE WHEN v_kind = 'spin_off' THEN v_name END, v_h.name), 255), v_group)
    RETURNING id INTO v_tx;

    IF v_kind IN ('split', 'isin_change') AND v_isin IS NOT NULL AND v_h.isin IS NOT NULL THEN
        WITH u AS (UPDATE finance.savings_plans s SET isin = v_isin
                    WHERE s.depot_id = v_h.account_id AND upper(s.isin) = upper(v_h.isin) RETURNING s.id)
        SELECT COALESCE(array_agg(u.id ORDER BY u.id), '{}') INTO v_plans FROM u;
    END IF;
    v_feed := COALESCE(v_symbol, CASE WHEN v_kind = 'isin_change' THEN v_isin END);
    INSERT INTO finance.corporate_actions
        (transaction_id, holding_id, source_holding_id, kind, action_date, ratio_new, ratio_old, isin_old, isin_new,
         name_old, name_new, provider_symbol_old, provider_symbol_new, savings_plan_ids)
    SELECT v_tx, v_target, CASE WHEN v_kind = 'spin_off' THEN v_h.id END, v_kind, v_day, v_new, v_old,
           CASE WHEN x.ids AND v_isin IS NOT NULL THEN v_h.isin END, CASE WHEN x.ids THEN v_isin END,
           CASE WHEN x.ids AND v_name IS NOT NULL THEN v_h.name END, CASE WHEN x.ids THEN v_name END,
           CASE WHEN x.ids AND COALESCE(v_feed, v_isin) IS NOT NULL THEN v_h.provider_symbol END, CASE WHEN x.ids THEN v_feed END, v_plans
    FROM (SELECT v_kind IN ('split', 'isin_change') AS ids) x;
    IF v_kind IN ('split', 'isin_change') THEN
        UPDATE finance.depot_holdings SET isin = COALESCE(v_isin, isin), name = COALESCE(v_name, name),
               provider_symbol = COALESCE(v_feed, provider_symbol), updated_at = now()
        WHERE id = v_h.id;
    END IF;

    IF v_frac > 0 THEN
        v_sell := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_settle, 'holding_id', v_h.id, 'symbol', v_h.symbol,
                      'shares', v_frac, 'total_credited', v_cash, 'transaction_date', v_day::text, 'price_currency_confirmed', true));
        IF (v_sell->>'ok')::boolean IS DISTINCT FROM true THEN   -- vorab geprueft: echte Ausnahme
            RAISE EXCEPTION 'fn_book_corporate_action: fraction of holding % refused: %', v_h.id, v_sell->>'reason';
        END IF;
        v_sell_id := (v_sell->>'sell_tx_id')::int;
        -- ein Vorgang = eine Gruppe, samt der Gegenbuchung im bestaetigten Stand
        UPDATE finance.transactions t SET group_id = v_group
        WHERE t.id = v_sell_id OR t.group_id = (SELECT s.group_id FROM finance.transactions s WHERE s.id = v_sell_id);
    ELSIF v_kind IN ('split', 'isin_change') AND v_new <> v_old THEN
        v_frac := v_after - trunc(v_after);
    END IF;

    SELECT * INTO v_n FROM finance.depot_holdings WHERE id = v_target;
    v_card := jsonb_build_array(
        jsonb_build_object('label', 'finance.label.corporate_kind', 'kind', 'key', 'value',
            CASE WHEN v_kind = 'split' AND v_new < v_old THEN 'finance.value.corporate_merge' WHEN v_kind = 'split' THEN 'finance.value.corporate_split'
                 WHEN v_kind = 'isin_change' THEN 'finance.value.corporate_isin_change' WHEN v_kind = 'spin_off' THEN 'finance.value.corporate_spin_off'
                 ELSE 'finance.value.corporate_write_off' END),
        core.fn_ui_date(v_day) || jsonb_build_object('label', 'core.label.date'));
    IF v_new IS NOT NULL AND v_new <> v_old THEN
        v_card := v_card || jsonb_build_object('label', 'finance.label.corporate_ratio', 'kind', 'tpl',
            'value', CASE WHEN v_kind = 'spin_off' THEN 'finance.tpl.corporate_ratio_spin_off' ELSE 'finance.tpl.corporate_ratio' END,
            'params', jsonb_build_object('old', core.fn_ui_num(v_old, scale(trim_scale(v_old))), 'new', core.fn_ui_num(v_new, scale(trim_scale(v_new)))));
    END IF;
    IF v_kind = 'spin_off' THEN
        v_card := v_card || jsonb_build_array(
            jsonb_build_object('label', 'finance.label.corporate_new_position', 'kind', 'text', 'value', v_n.name),
            core.fn_ui_num(v_after, 8) || jsonb_build_object('label', 'finance.label.shares_pieces'));
        IF v_h.id IS NOT NULL THEN
            v_card := v_card || jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_spin_off_cost', 'params', jsonb_build_object('name', v_h.name));
        END IF;
    ELSE
        IF v_isin IS NOT NULL THEN
            v_card := v_card || jsonb_build_object('label', 'finance.label.isin', 'kind', 'tpl', 'value', 'finance.tpl.change',
                          'params', jsonb_build_object('from', COALESCE(v_h.isin, '-'), 'to', v_isin));
        END IF;
        IF v_name IS NOT NULL THEN
            v_card := v_card || jsonb_build_object('label', 'finance.label.new_name', 'kind', 'text', 'value', v_name);
        END IF;
        IF v_symbol IS NOT NULL THEN
            v_card := v_card || jsonb_build_object('label', 'finance.label.quote_symbol', 'kind', 'text', 'value', v_symbol);
        END IF;
        IF v_n.shares <> v_h.shares THEN
            v_card := v_card || jsonb_build_array(
                jsonb_build_object('label', 'finance.label.shares_pieces', 'kind', 'tpl', 'value', 'finance.tpl.change',
                    'params', jsonb_build_object('from', core.fn_ui_num(v_h.shares, 8), 'to', core.fn_ui_num(v_n.shares, 8))));
        END IF;
        IF v_n.shares > 0 AND v_n.average_purchase_price IS DISTINCT FROM v_avg THEN
            v_card := v_card || jsonb_build_array(
                jsonb_build_object('label', 'finance.label.corporate_avg', 'kind', 'tpl', 'value', 'finance.tpl.change',
                    'params', jsonb_build_object('from', core.fn_ui_money(v_avg, v_h.currency), 'to', core.fn_ui_money(v_n.average_purchase_price, v_h.currency))));
        END IF;
        IF v_sell_id IS NOT NULL THEN
            v_card := v_card || jsonb_build_object('label', 'finance.label.corporate_cash', 'kind', 'tpl', 'value', 'finance.tpl.corporate_cash',
                          'params', jsonb_build_object('shares', core.fn_ui_num(v_frac, 8), 'amount', core.fn_ui_money(v_cash, v_ccy)))
                      || COALESCE(v_sell->'card_lines', '[]'::jsonb);
        ELSIF v_frac > 0 AND v_h.isin IS NOT NULL AND v_new < v_old THEN
            v_card := v_card || jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_fraction',
                          'params', jsonb_build_object('shares', core.fn_ui_num(v_frac, 8)));
        END IF;
        IF cardinality(v_plans) > 0 THEN
            v_card := v_card || jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_savings_plan');
        END IF;
        IF v_new <> v_old THEN
            v_card := v_card || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_price_follows'),
                                                  jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_price_watch'));
        END IF;
        IF v_new <> v_old THEN
            SELECT sum(t.shares) INTO v_late FROM finance.transactions t
            WHERE t.holding_id = v_h.id AND t.transaction_date < v_day AND t.shares > 0 AND t.category::text <> 'corporate_action' AND core.fn_today(t.created_at) > v_day;
            IF v_late > 0 THEN
                v_card := v_card || jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_entered_later',
                              'params', jsonb_build_object('shares', core.fn_ui_num(v_late, 8), 'date', core.fn_ui_date(v_day)));
            END IF;
        END IF;
        IF v_kind = 'split' AND v_new = v_old THEN
            v_card := v_card || jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_units_new');
        END IF;
        IF v_kind = 'write_off' THEN
            v_card := v_card || jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_write_off');
        END IF;
    END IF;

    SELECT COALESCE(jsonb_agg(jsonb_build_object('holding_id', o.id, 'depot_label', finance.fn_account_label(d.emoji, d.account_type, d.name)) ORDER BY o.id), '[]'::jsonb) INTO v_other
    FROM finance.depot_holdings o JOIN finance.accounts d ON d.id = o.account_id AND d.status = 'active'
    CROSS JOIN LATERAL finance.fn_split_unrecorded(o.id, v_tx) u;
    IF jsonb_array_length(v_other) > 0 THEN
        v_card := v_card || jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_other_depots', 'params',
                      jsonb_build_object('names', (SELECT string_agg(e->>'depot_label', ', ' ORDER BY o) FROM jsonb_array_elements(v_other) WITH ORDINALITY AS x(e, o))));
    END IF;

    RETURN jsonb_build_object('ok', true, 'transaction_id', v_tx, 'group_id', v_group, 'holding_id', v_target, 'kind', v_kind,
        'shares_before', CASE WHEN v_kind = 'spin_off' THEN v_n.shares - v_after ELSE v_h.shares END, 'shares_after', v_n.shares,
        'avg_before', CASE WHEN v_kind <> 'spin_off' THEN v_avg END, 'avg_after', v_n.average_purchase_price,
        'fraction_shares', v_frac, 'cash_tx_id', v_sell_id, 'other_depots', v_other,
        'settlement_balance', finance.fn_get_balance(v_settle), 'settlement_change', finance.fn_get_balance(v_settle) - v_bal,
        'effective', (v_dates->'resolved') || jsonb_build_object('action_date', v_day), 'card_lines', v_card);
END;
$$;
