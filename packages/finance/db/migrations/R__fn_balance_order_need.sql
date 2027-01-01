-- ============================================================
-- fn_balance_order_need (READ, STABLE) -- was ein Konto ab einem Stichtag regelmaessig braucht (Dauerauftrag zum Ausgleich)
--   Die eine Rechen-Adresse: Meldung (fn_balance_order_findings) und „So gerechnet“ lesen dieselben Zeilen, ihre Summe ist der Kopf.
--   Nicht fn_account_funding (per_day_net verteilt Einmaliges, eine Kartenrechnung erhoehte den Auftrag) und nicht fn_account_flows (kennt
--   nur das heute gueltige Glied).
--   Glied: je Kette das aktive mit dem fruehesten Termin ab p_on (fn_recurring_link_dates), ob gebucht oder nicht; ohne offenen Termin ab
--   p_on (fn_recurring_next_open, wie fn_balance_order_orders) ist die Kette zu Ende, auch wenn ihr letzter Termin erst kommt. Es zaehlt nach
--   fn_recurring_starts_within_cycle, der Regel der Monatsrechnung: hoechstens ein Rhythmus (mindestens ein Monat) und drei Tage nach p_on. Nie
--   Einmaliges (fn_recurring_is_single).
--   Geld, das ankommen soll (incomes, orders, die Rate eines Ziels), zaehlt erst, wenn es vor der naechsten Ausfuehrung kommt (p_on + ein Monat)
--   oder ohne Luecke schon laeuft: Ein Abgang darf einen Monat zu frueh zaehlen, ein Eingang nicht, sonst fehlt er in diesem Monat.
--     rows    alle Abgaenge, auch Karten-Zahlungen und Uebertraege von hier weg. Kreditrate bis zum absehbaren Ende (fn_loan_runoff), danach
--             nur noch, wenn eine Anschlussfinanzierung folgen kann. Ein Sparplan, den Ziel-Geld auf diesem Konto bezahlt, zaehlt mit dem
--             ungedeckten Anteil: gedeckt = GREATEST(Raten des Ziels hierher, sein Geld hier) / seine Plaene. Nicht die Summe beider, sonst
--             schwankte der Bedarf im Monat mit jeder gebuchten Rate; und je Ziel statt je Konto wie recurring_cashflow_classified, sonst
--             verkleinerte die Rate fuer den Urlaub einen fremden Sparplan. Zuletzt der vom Nutzer festgelegte Alltag, wenn ueber 0.
--     incomes unbefristete Eingaenge, die mindestens monatlich kommen (ein Jahresbonus ist noch nicht da), ohne erwartete Steuererstattung.
--     orders  Uebertraege hierher ohne Besitzer. Sparziel-Raten hierher sind weder Eingang noch Ausgleich.
--     ended   Abgaenge, die vor p_on zuletzt kamen und deren naechster Termin nach p_today gelegen haette (from), ohne Plaene eines Ziels.
--   Eingabe: p_account_id, p_on (Stichtag), p_today (nur fuer Kredit-Ende und ended).
--   Rueckgabe {ok:true, account_id, currency, on_date, rows:[{kind: payment|everyday, rp_id, head_id, name, monthly, yearly}] (groesste zuerst,
--   everyday zuletzt, dort rp_id, head_id und name NULL), incomes, orders (je wie rows ohne kind, orders mit source_account_id),
--   ended:[{head_id, name, monthly, from}], outflow, income, order_total (ihre Summen), buffer (finance.balance_order_buffer),
--   need = outflow + buffer - income, everyday_source (fn_account_everyday_per_day), everyday_estimate (geschaetzter Alltag im Monat,
--   positiv; 0 ausser bei source estimate, ein festgelegter steht schon in rows), fx_gap (ein Uebertrag hierher ohne Kurs)}
--   | {ok:false, reason} bei unbekanntem Konto. Alle Betraege positiv in Kontowaehrung.
--   Tests: tests/db/finance/test_fn_balance_order_need.sql, test_prop_balance_order_rows_vs_amount.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_balance_order_need(p_account_id int, p_on date, p_today date DEFAULT core.fn_today())
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_cur    char(3);
    v_buffer numeric := core.fn_config_require('finance', 'finance', 'balance_order_buffer')::numeric;
    v_ev     record;
    v_rows   jsonb;
    v_in     jsonb;
    v_orders jsonb;
    v_ended  jsonb;
    v_gap    boolean;
    v_out    numeric;
    v_income numeric;
    v_order  numeric;
BEGIN
    SELECT a.currency INTO v_cur FROM finance.accounts a WHERE a.id = p_account_id;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'Account ' || COALESCE(p_account_id::text, 'NULL') || ' not found.');
    END IF;
    SELECT * INTO v_ev FROM finance.fn_account_everyday_per_day(p_account_id);

    WITH h AS (
        SELECT DISTINCT finance.fn_recurring_lineage_head(r.id) AS head
          FROM finance.recurring_payments r
         WHERE r.account_id = p_account_id OR r.target_account_id = p_account_id
    ), l AS MATERIALIZED (
        SELECT h.head, r.id, r.name, r.account_id, r.target_account_id, r.amount, r.monthly_equivalent, r.first_payment_date, r.valid_from, r.valid_to,
               r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.schedule_days_of_month,
               finance.fn_annual_equivalent(r.amount, r.schedule_interval, r.schedule_unit, COALESCE(cardinality(r.schedule_days_of_month), 1)) AS yearly,
               -- ein Anker nach dem Stichtag laege sonst ausserhalb des Suchfensters
               (SELECT min(d) FROM finance.fn_recurring_link_dates(r.id, GREATEST(p_on, r.first_payment_date)) d) AS due,
               (SELECT max(d) FROM finance.fn_recurring_link_dates(r.id,
                       p_on - ceil(finance.fn_period_months(r.schedule_interval, r.schedule_unit) * 31)::int) d WHERE d < p_on) AS prev
          FROM h JOIN finance.recurring_payments r ON r.id IN (SELECT finance.fn_recurring_lineage(h.head))
         WHERE r.status = 'active' AND (r.valid_to IS NULL OR r.valid_to > r.valid_from) AND NOT finance.fn_recurring_is_single(r.id)
    ), nxt AS (
        SELECT DISTINCT ON (l.head) l.* FROM l
         WHERE l.due IS NOT NULL AND finance.fn_recurring_next_open(l.head, p_on) IS NOT NULL
         ORDER BY l.head, l.due, l.valid_from DESC
    ), cur AS MATERIALIZED (
        SELECT n.*, finance.fn_recurring_owner(n.head) AS owner, e.last_due,
               CASE WHEN n.account_id = p_account_id THEN n.monthly_equivalent
                    ELSE abs(n.monthly_equivalent) * fx.rate END AS monthly,
               CASE WHEN n.account_id = p_account_id THEN 1 ELSE fx.rate END AS rate,
               -- der Termin davor, weil zwischen dem vorletzten Februar- und Maerztag mehr als ein Monat ab dem 28. liegt
               n.due < p_on + interval '1 month'
               OR COALESCE(finance.fn_recurring_starts_within_cycle(n.due, n.schedule_interval, n.schedule_unit,
                               (SELECT max(x.prev) FROM l x WHERE x.head = n.head)), false) AS arrives
          FROM nxt n
          JOIN finance.accounts sa ON sa.id = n.account_id
         CROSS JOIN LATERAL (SELECT CASE WHEN sa.currency = v_cur THEN 1
                                         ELSE finance.fn_to_eur_unrounded(1, sa.currency) / NULLIF(finance.fn_to_eur_unrounded(1, v_cur), 0) END AS rate) fx
          LEFT JOIN LATERAL (SELECT (q.ro->>'last_due')::date AS last_due
                               FROM finance.loans lo CROSS JOIN LATERAL (SELECT finance.fn_loan_runoff(lo.id, p_today) AS ro) q
                              WHERE lo.recurring_payment_id = n.head AND (q.ro->>'may_refinance')::boolean IS NOT TRUE
                              ORDER BY lo.id LIMIT 1) e ON true
         WHERE (n.account_id = p_account_id OR n.target_account_id = p_account_id)
           AND finance.fn_recurring_starts_within_cycle(n.due, n.schedule_interval, n.schedule_unit, p_on)
    ), goal_plans AS (
        SELECT c.head, g.id AS goal_id, g.recurring_payment_id AS rate_head, -c.monthly AS monthly
          FROM cur c
          JOIN finance.savings_plans sp ON sp.recurring_payment_id = c.head
          JOIN finance.savings_goals g ON g.id = sp.savings_goal_id AND g.status = 'active'
         WHERE c.account_id = p_account_id AND c.amount < 0
    ), covered AS (
        SELECT gp.goal_id, LEAST(1, GREATEST(
                   COALESCE((SELECT sum(c.monthly) FROM cur c WHERE c.head = min(gp.rate_head) AND c.target_account_id = p_account_id AND c.arrives), 0),
                   COALESCE((SELECT sum(s.share_native) FROM finance.savings_goal_account_share s
                              WHERE s.goal_id = gp.goal_id AND s.account_id = p_account_id), 0)) / NULLIF(sum(gp.monthly), 0)) AS share
          FROM goal_plans gp GROUP BY gp.goal_id
    ), outs AS (
        SELECT c.id, c.head, c.name, round(-c.monthly * (1 - COALESCE(cv.share, 0)), 2) AS monthly, round(-c.yearly * (1 - COALESCE(cv.share, 0)), 2) AS yearly
          FROM cur c
          LEFT JOIN goal_plans gp ON gp.head = c.head
          LEFT JOIN covered cv ON cv.goal_id = gp.goal_id
         WHERE c.account_id = p_account_id AND c.amount < 0 AND (c.last_due IS NULL OR c.due <= c.last_due)
    ), gone AS (
        SELECT c.head, c.name, -c.monthly AS monthly, (SELECT min(d) FROM finance.fn_recurring_link_dates(c.id, c.last_due + 1) d) AS from_date
          FROM cur c WHERE c.account_id = p_account_id AND c.amount < 0 AND c.due > c.last_due
        UNION ALL
        SELECT x.head, x.name, -x.monthly_equivalent,
               (SELECT min(d) FROM finance.fn_schedule_occurrences(x.first_payment_date, x.schedule_interval, x.schedule_unit, x.schedule_day_of_month,
                       x.schedule_days_of_month, x.valid_to,
                       x.valid_to + ceil(finance.fn_period_months(x.schedule_interval, x.schedule_unit) * 2 * 31)::int) d)
          FROM (SELECT DISTINCT ON (l.head) l.* FROM l ORDER BY l.head, l.valid_from DESC) x
         WHERE x.account_id = p_account_id AND x.amount < 0 AND NOT EXISTS (SELECT 1 FROM nxt n WHERE n.head = x.head)
           AND x.valid_to - 1 = finance.fn_recurring_last_valid_day(x.head)   -- dahinter liegt keine Pause
           AND NOT EXISTS (SELECT 1 FROM finance.savings_plans sp WHERE sp.recurring_payment_id = x.head AND sp.savings_goal_id IS NOT NULL)
    )
    SELECT (SELECT jsonb_agg(jsonb_build_object('kind', 'payment', 'rp_id', o.id, 'head_id', o.head, 'name', o.name, 'monthly', o.monthly, 'yearly', o.yearly)
                             ORDER BY o.monthly DESC, o.name, o.id) FROM outs o WHERE o.monthly > 0),
           (SELECT jsonb_agg(jsonb_build_object('rp_id', c.id, 'head_id', c.head, 'name', c.name, 'monthly', c.monthly, 'yearly', c.yearly)
                             ORDER BY c.monthly DESC, c.name, c.id)
              FROM cur c
             WHERE c.account_id = p_account_id AND c.amount > 0 AND c.arrives AND finance.fn_period_months(c.schedule_interval, c.schedule_unit) <= 1
               AND finance.fn_recurring_last_valid_day(c.head) IS NULL AND NOT finance.fn_tax_refund_expected(c.id)),
           (SELECT jsonb_agg(jsonb_build_object('rp_id', c.id, 'head_id', c.head, 'name', c.name, 'monthly', round(c.monthly, 2),
                                                'yearly', round(abs(c.yearly) * c.rate, 2), 'source_account_id', c.account_id)
                             ORDER BY c.monthly DESC NULLS LAST, c.name, c.id)
              FROM cur c WHERE c.target_account_id = p_account_id AND c.owner IS NULL AND c.arrives),
           (SELECT jsonb_agg(jsonb_build_object('head_id', g.head, 'name', g.name, 'monthly', g.monthly, 'from', g.from_date) ORDER BY g.from_date, g.head)
              FROM gone g WHERE g.from_date > p_today),
           (SELECT COALESCE(bool_or(c.monthly IS NULL), false) FROM cur c)
      INTO v_rows, v_in, v_orders, v_ended, v_gap;

    IF v_ev.source = 'account' AND v_ev.per_month < 0 THEN
        v_rows := COALESCE(v_rows, '[]'::jsonb) || jsonb_build_object('kind', 'everyday', 'rp_id', NULL, 'head_id', NULL, 'name', NULL,
                      'monthly', -v_ev.per_month, 'yearly', finance.fn_annual_equivalent(-v_ev.per_month, 1, 'month', 1));
    END IF;
    SELECT COALESCE(sum((e->>'monthly')::numeric), 0) INTO v_out    FROM jsonb_array_elements(v_rows) e;
    SELECT COALESCE(sum((e->>'monthly')::numeric), 0) INTO v_income FROM jsonb_array_elements(v_in) e;
    SELECT COALESCE(sum((e->>'monthly')::numeric), 0) INTO v_order  FROM jsonb_array_elements(v_orders) e;

    RETURN jsonb_build_object('ok', true, 'account_id', p_account_id, 'currency', v_cur, 'on_date', p_on,
        'rows', COALESCE(v_rows, '[]'::jsonb), 'incomes', COALESCE(v_in, '[]'::jsonb), 'orders', COALESCE(v_orders, '[]'::jsonb),
        'ended', COALESCE(v_ended, '[]'::jsonb), 'outflow', v_out, 'income', v_income, 'order_total', v_order, 'buffer', v_buffer,
        'need', v_out + v_buffer - v_income, 'everyday_source', v_ev.source,
        'everyday_estimate', CASE WHEN v_ev.source = 'estimate' THEN abs(v_ev.per_month) ELSE 0 END, 'fx_gap', v_gap);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_need(int, date, date) FROM public;
