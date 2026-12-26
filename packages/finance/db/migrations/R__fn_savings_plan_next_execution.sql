-- ============================================================
-- fn_savings_plan_next_execution (READ) -- naechste offene Ausfuehrung eines Sparplans
--   Eine Quelle fuer die HITL-Karte (tool_book_savings_plan_execution, Read-Node) und die Buchung
--   (fn_book_savings_plan_execution) -> Karte = Buchung. Sucht das frueheste offene Vorkommen (fn_recurring_due_open
--   bis heute) ueber alle Glieder der Vorgaenger-Kette des Plans: nach einer Betragsaenderung mit Stichtag in der
--   Zukunft liegt die noch anstehende Ausfuehrung auf der alten rp (alter Betrag) -> sie wird mit genau dieser rp
--   und ihrem Betrag geliefert.
--   Beim Abgleich uebersprungene Termine der Kette ohne Buchung zu genau dieser Faelligkeit werden genannt, nie geraten: der
--   Nutzer sagt, welche Ausfuehrung er meint, und nur fuer einen dieser Termine bietet der Agent einen Einzelkauf an
--   (tool_book_stock_buy). Auch bei pausiertem Plan. Schon eingetragene Einzelkaeufe des Papiers (kein recurring_payment_id)
--   ab wenigen Tagen vor dem aeltesten genannten Termin stehen dabei, sonst entstuende derselbe Kauf ein zweites Mal.
--   Ein wegen einer Pause ausgefallener Termin (skips.paused) zaehlt nur mit execution_date: hoechstens c_lead Tage davor oder danach
--   (Feiertag, Wochenende) und naeher daran als jeder offene, gebuchte und beim Abgleich uebersprungene. Genannt wird nur der naechste.
--   Eingabe jsonb: savings_plan_name; execution_date (optional, ISO oder relativ: vom Nutzer genannter Kauftag). Mit ihm gilt der
--   naechstliegende offene statt des fruehesten Termins; liegt er naeher an einem uebersprungenen oder gebuchten (Kauf ein
--   zweites Mal gemeldet), wird kein offener still genommen. Bei gleichem Abstand gewinnt der offene. Ein Termin, dessen Kauf ein spaeterer
--   Split sperrt (fn_savings_kept_open), kommt ohne execution_date erst nach allen anderen offenen: Buchen laesst er sich noch nicht.
--   RUECKGABE: {ok:true, savings_plan_id, symbol, security_name, due_date, recurring_payment_id, plan_amount (>0),
--   settlement_account_id, currency (des Verrechnungskontos)} | {ok:false, reason, code?} (nicht gefunden, mehrdeutig,
--   nicht aktiv, kein offenes Vorkommen: reason nennt die naechste Faelligkeit, code 'invalid_date'). code 'occurrence_booked'
--   + booked_due_date: execution_date gehoert zu diesem gebuchten Termin. code 'occurrence_skipped' + skipped_due_dates
--   (hoechstens 6, die naechsten am execution_date bzw. an heute; juengste zuerst), skipped_more (Zahl der uebrigen),
--   booked_due_dates (gebuchte Termine seit dem aeltesten genannten, Auswahl ebenso) + booked_more, single_purchases [{date, shares, amount, currency,
--   takeover}] (hoechstens 10, takeover = Teil einer Bestandsuebernahme); reason nennt dasselbe im Klartext.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_savings_plan_next_execution(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    c_show    CONSTANT INT := 6;    -- genannte Termine je Liste
    c_lead    CONSTANT INT := 5;    -- so viele Tage neben dem Termin gehoert ein Kauf noch zu ihm
    v_name    TEXT := p->>'savings_plan_name';
    v_dates   JSONB;
    v_day     DATE;
    v_resolve RECORD;
    v_plan    finance.savings_plans%ROWTYPE;
    v_chain   INT[];
    v_occ     RECORD;
    v_skipped DATE[];
    v_paused  DATE;     -- Pausen-Termin, zu dem v_day gehoert
    v_show    DATE[];
    v_booked  DATE[];
    v_booked_all INT;
    v_dup     DATE;
    v_next    DATE;
    v_state   TEXT;
    v_holding INT;
    v_buys    JSONB;
BEGIN
    v_dates := core.fn_resolve_input_dates(p, ARRAY['execution_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_day := NULLIF(p->>'execution_date', '')::date;
    -- der Tag waehlt nur den Termin; ein kuenftiger buchte sonst den letzten offenen, obwohl noch nichts gekauft ist
    IF finance.fn_future_date_refusal(p, v_day) IS NOT NULL THEN RETURN finance.fn_future_date_refusal(p, v_day); END IF;

    -- clone-lint: ok das Aufloesen liegt schon in fn_resolve_savings_plan; hier steht nur die Absage, die jede fn selbst zurueckgibt
    SELECT r.id, r.hit_count INTO v_resolve
    FROM finance.fn_resolve_savings_plan(v_name, FALSE) r;
    IF v_resolve.hit_count = 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'No savings plan found matching "' || v_name || '".');
    END IF;
    IF v_resolve.hit_count > 1 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Multiple savings plans match "' || v_name || '". Please be more specific.',
            'hit_count', v_resolve.hit_count);
    END IF;

    SELECT * INTO v_plan FROM finance.savings_plans WHERE id = v_resolve.id;
    v_chain := ARRAY(SELECT finance.fn_recurring_lineage(v_plan.recurring_payment_id));

    -- pausiert -> leere Zeile; first_due = der ohne execution_date genommene Termin
    SELECT o.due_date, first_value(o.due_date) OVER (ORDER BY k.kept, o.due_date, o.recurring_payment_id) AS first_due, o.recurring_payment_id, abs(rp.amount) AS plan_amount, rp.account_id, a.currency
    INTO v_occ
    FROM finance.fn_recurring_due_open(CURRENT_DATE) o
    JOIN finance.recurring_payments rp ON rp.id = o.recurring_payment_id
    JOIN finance.accounts a ON a.id = rp.account_id
    CROSS JOIN LATERAL (SELECT finance.fn_savings_kept_open(o.recurring_payment_id, o.due_date, core.fn_today()) AS kept) k
    WHERE o.recurring_payment_id = ANY(v_chain) AND v_plan.status = 'active'
    ORDER BY abs(o.due_date - v_day), k.kept, o.due_date, o.recurring_payment_id
    LIMIT 1;

    SELECT t.recurring_due_date INTO v_dup
    FROM finance.transactions t
    WHERE t.recurring_payment_id = ANY(v_chain) AND t.recurring_due_date IS NOT NULL
    ORDER BY abs(t.recurring_due_date - v_day), t.recurring_due_date DESC
    LIMIT 1;

    -- LEAST uebergeht NULL; bei gleichem Abstand zaehlt die Pause nicht
    WITH skips AS (
        SELECT s.due_date AS d, s.paused FROM finance.recurring_payment_skips s
        WHERE s.recurring_payment_id = ANY(v_chain) AND s.due_date <= CURRENT_DATE
          AND NOT EXISTS (SELECT 1 FROM finance.transactions t
                          WHERE t.recurring_payment_id = ANY(v_chain) AND t.recurring_due_date = s.due_date))
    SELECT array_agg(DISTINCT k.d) FILTER (WHERE NOT k.paused),
           (SELECT z.d FROM skips z
             WHERE z.paused AND abs(z.d - v_day) < LEAST(c_lead + 1, abs(v_occ.due_date - v_day), abs(v_dup - v_day),
                                                         min(abs(k.d - v_day)) FILTER (WHERE NOT k.paused))
             ORDER BY abs(z.d - v_day), z.d LIMIT 1)
    INTO v_skipped, v_paused
    FROM skips k;
    IF v_paused IS NOT NULL THEN v_skipped := v_skipped || v_paused; END IF;

    IF v_occ.due_date IS NULL AND v_plan.status = 'active' THEN
        -- bis zum naechsten Termin des Kopfs, damit ein noch ausstehender Termin eines Vorgaengers zaehlt
        SELECT min(o.due_date) INTO v_next
        FROM finance.fn_recurring_due_open(CURRENT_DATE + 1,
                 finance.fn_recurring_next_due(v_plan.recurring_payment_id, CURRENT_DATE + 1)) o
        WHERE o.recurring_payment_id = ANY(v_chain);
    END IF;
    v_state := CASE WHEN v_plan.status <> 'active' THEN 'Savings plan "' || v_plan.name || '" is ' || v_plan.status || '.'
                    WHEN v_occ.due_date IS NOT NULL THEN 'The next open execution of savings plan "' || v_plan.name || '" is due '
                         || v_occ.first_due || ' (only if the user means that one, call again without execution_date).'
                    ELSE 'No execution of savings plan "' || v_plan.name || '" is open'
                         || COALESCE('; the next one is due ' || v_next, '') || '.' END;

    -- genannter Tag am naechsten an einem gebuchten Termin: derselbe Kauf noch einmal
    IF abs(v_dup - v_day) < LEAST(abs(v_occ.due_date - v_day), (SELECT min(abs(d - v_day)) FROM unnest(v_skipped) d)) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'occurrence_booked', 'booked_due_date', v_dup,
            'reason', 'The purchase day ' || v_day || ' belongs to the execution due ' || v_dup || ', which is already booked; '
                   || 'never enter it again, also not as a single purchase. ' || v_state
                   || CASE WHEN v_occ.due_date IS NULL
                           THEN ' Only if the user means another one, call again without execution_date to see the skipped executions.'
                           ELSE '' END);
    END IF;

    IF v_skipped IS NOT NULL
       AND (v_occ.due_date IS NULL
            OR EXISTS (SELECT 1 FROM unnest(v_skipped) d WHERE abs(v_day - d) < abs(v_day - v_occ.due_date))) THEN
        v_show := ARRAY(SELECT n.d FROM (SELECT d FROM unnest(v_skipped) d
                                         ORDER BY abs(d - COALESCE(v_day, CURRENT_DATE)), d DESC LIMIT c_show) n ORDER BY n.d DESC);
        v_booked := ARRAY(SELECT DISTINCT t.recurring_due_date FROM finance.transactions t
                          WHERE t.recurring_payment_id = ANY(v_chain) AND t.recurring_due_date > v_show[cardinality(v_show)]);
        v_booked_all := cardinality(v_booked);
        v_booked := ARRAY(SELECT n.d FROM (SELECT d FROM unnest(v_booked) d
                                           ORDER BY abs(d - COALESCE(v_day, CURRENT_DATE)), d DESC LIMIT c_show) n ORDER BY n.d DESC);
        v_holding := finance.fn_depot_holding_id(v_plan.depot_id, v_plan.isin, v_plan.symbol);
        SELECT COALESCE(jsonb_agg(jsonb_build_object('date', b.transaction_date, 'shares', trim_scale(b.shares), 'amount', -b.amount,
                   'currency', b.currency, 'takeover', b.takeover) ORDER BY b.transaction_date DESC, b.id DESC), '[]'::jsonb)
        INTO v_buys
        FROM (SELECT t.id, t.transaction_date, t.shares, t.amount, a.currency,
                     EXISTS (SELECT 1 FROM finance.transactions g
                             WHERE g.group_id = t.group_id AND g.category::text = 'position_takeover') AS takeover
              FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id
              WHERE t.holding_id = v_holding AND t.category = 'buy' AND t.recurring_payment_id IS NULL
                AND t.transaction_date >= v_show[cardinality(v_show)] - c_lead
              ORDER BY (SELECT min(abs(t.transaction_date - d)) FROM unnest(v_show) d), t.id DESC
              LIMIT 10) b;
        RETURN jsonb_build_object('ok', false, 'code', 'occurrence_skipped',
            'skipped_due_dates', to_jsonb(v_show), 'skipped_more', cardinality(v_skipped) - cardinality(v_show),
            'booked_due_dates', to_jsonb(v_booked), 'booked_more', v_booked_all - cardinality(v_booked), 'single_purchases', v_buys,
            'reason', v_state
                || CASE WHEN v_paused IS NOT NULL THEN ' Not executed because the plan was paused: due ' || v_paused || ' (ask whether the broker bought anyway).' ELSE '' END
                || CASE WHEN v_paused IS NULL OR cardinality(v_show) > 1
                        THEN ' Skipped when the account balance was confirmed, not booked: due '
                             || array_to_string(array_remove(v_show, v_paused), ', ')
                             || CASE WHEN cardinality(v_skipped) > cardinality(v_show)
                                     THEN ' and ' || (cardinality(v_skipped) - cardinality(v_show)) || ' more' ELSE '' END || '.'
                        ELSE '' END
                || ' Ask the user which of these executions is meant; only for one of them offer tool_book_stock_buy with the real '
                || 'purchase date (a linked savings goal gets no credit from it).'
                || CASE WHEN jsonb_array_length(v_buys) > 0
                        THEN ' Purchases of this security already entered without the plan: '
                             || (SELECT string_agg((x->>'date') || ' (' || (x->>'shares') || ' units, ' || (x->>'amount') || ' ' || (x->>'currency')
                                        || CASE WHEN (x->>'takeover')::boolean THEN ', part of a taken over position' ELSE '' END || ')', ', ' ORDER BY o)
                                 FROM jsonb_array_elements(v_buys) WITH ORDINALITY e(x, o))
                             || '. Ask first whether it was one of these; never enter a second one unasked.'
                        ELSE '' END
                || CASE WHEN cardinality(v_booked) > 0
                        THEN ' Already booked, never enter them again: due ' || array_to_string(v_booked, ', ')
                             || CASE WHEN v_booked_all > cardinality(v_booked) THEN ' and ' || (v_booked_all - cardinality(v_booked)) || ' more' ELSE '' END || '.'
                        ELSE '' END);
    END IF;

    IF v_plan.status <> 'active' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Savings plan "' || v_plan.name || '" is ' || v_plan.status || '. Only active plans can be executed.');
    END IF;
    IF v_occ.due_date IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'No open occurrence found for savings plan "' || v_plan.name
                   || '". Either already booked for this period or not yet due. Do not book it as a single purchase '
                   || '(tool_book_stock_buy): the same execution could then count twice.' || COALESCE(' The next one is due ' || v_next || '.', ''));
    END IF;

    RETURN jsonb_build_object('ok', true,
        'savings_plan_id',       v_plan.id,
        'symbol',                v_plan.symbol,
        'security_name',         v_plan.security_name,
        'due_date',              v_occ.due_date,
        'recurring_payment_id',  v_occ.recurring_payment_id,
        'plan_amount',           v_occ.plan_amount,
        'settlement_account_id', v_occ.account_id,
        'currency',              v_occ.currency);
END;
$$;
