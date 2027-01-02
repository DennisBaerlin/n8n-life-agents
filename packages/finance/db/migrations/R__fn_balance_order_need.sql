-- ============================================================
-- fn_balance_order_need (READ, STABLE) -- was ein Konto ab einer Ausfuehrung regelmaessig braucht (Dauerauftrag zum Ausgleich)
--   Die eine Rechen-Adresse: Meldung (fn_balance_order_findings) und „So gerechnet“ lesen dieselben Zeilen, ihre Summe ist der Kopf.
--   Nicht fn_account_funding (per_day_net verteilt Einmaliges, eine Kartenrechnung erhoehte den Auftrag) und nicht fn_account_flows (kennt
--   nur das heute gueltige Glied).
--   Ein Fenster fuer alles, was geht und kommt: je Kette das aktive Glied mit dem fruehesten Termin ab p_on (fn_recurring_link_dates), ob gebucht oder nicht.
--   Es zaehlt nach fn_recurring_starts_within_cycle, der Regel der Monatsrechnung: hoechstens ein Rhythmus (mindestens ein Monat) und drei Tage nach p_on.
--   Ohne offenen Termin ab p_on (fn_recurring_next_open, wie fn_balance_order_orders) ist die Kette zu Ende. Nie Einmaliges (fn_recurring_is_single).
--   p_proven: Im Uebergang gibt es zwei richtige Antworten. NULL = mit allem Geld, das fest geplant ist (so wenig braucht das Konto mindestens). Ein Tag = nur
--   mit Geld, das bis dahin schon einmal da war (fn_balance_order_proof), hoechstens mit dem Betrag von damals. Geld sind incomes, orders und die Rate eines
--   Ziels; Abgaenge zaehlen immer gleich, darum ist need mit p_proven nie kleiner.
--     rows    alle Abgaenge, auch Karten-Zahlungen und Uebertraege von hier weg. Kreditrate bis zum absehbaren Ende (fn_loan_runoff), danach
--             nur noch, wenn eine Anschlussfinanzierung folgen kann. Ein Sparplan, den Ziel-Geld auf diesem Konto bezahlt, zaehlt mit dem
--             ungedeckten Anteil: gedeckt = GREATEST(Raten des Ziels hierher, sein Geld hier) / seine Plaene. Nicht die Summe beider, sonst
--             schwankte der Bedarf im Monat mit jeder gebuchten Rate; und je Ziel statt je Konto wie recurring_cashflow_classified, sonst
--             verkleinerte die Rate fuer den Urlaub einen fremden Sparplan. Sein Geld = Stand vor p_on: heute, plus offene Raten, minus offene Kaeufe davor,
--             sonst bezahlte dasselbe Geld jede kuenftige Ausfuehrung. Offen ist auch, was hoechstens statement_stale_days zurueckliegt: Gebucht wird
--             erst mit dem Auszug. Zuletzt der vom Nutzer festgelegte Alltag, wenn ueber 0.
--     incomes Eingaenge, die mindestens monatlich kommen (ein Jahresbonus ist noch nicht da), auch befristete, ohne erwartete Steuererstattung.
--     orders  Uebertraege hierher ohne Besitzer. Sparziel-Raten hierher sind weder Eingang noch Ausgleich.
--     ended   Abgaenge, die vor p_on zuletzt kamen und deren naechster Termin nach p_today gelegen haette (from), ohne Plaene eines Ziels.
--   Eingabe: p_account_id, p_on (Ausfuehrung), p_today (Kredit-Ende, ended, Ziel-Geld), p_proven.
--   Rueckgabe {ok:true, account_id, currency, on_date, rows:[{kind: payment|everyday, rp_id, head_id, name, monthly, yearly}] (groesste zuerst,
--   everyday zuletzt, dort rp_id, head_id und name NULL), incomes, orders (je wie rows ohne kind, orders mit source_account_id),
--   ended:[{head_id, name, monthly, from}], outflow, income, order_total (ihre Summen), buffer (finance.balance_order_buffer),
--   need = outflow + buffer - income, everyday_source (fn_account_everyday_per_day), everyday_estimate (geschaetzter Alltag im Monat,
--   positiv; 0 ausser bei source estimate, ein festgelegter steht schon in rows), fx_gap (ein Uebertrag hierher ohne Kurs)}
--   | {ok:false, reason} bei unbekanntem Konto. Alle Betraege positiv in Kontowaehrung.
--   Familie: fn_balance_order_proof(head_id, p_day, p_due) (READ) = Glied des juengsten Termins bis p_day, der nicht uebersprungen ist, wenn die Kette von dort bis p_due
--   ohne Luecke laeuft; sonst NULL. Wegen einer Pause uebersprungene Termine (skips.paused) sind eine Luecke. Ob das Geld gebucht ist, spielt keine Rolle: Das
--   zeigt erst der naechste Auszug, und der vermerkt Ausgebliebenes als uebersprungen.
--   Tests: tests/db/finance/test_fn_balance_order_need.sql, test_prop_balance_order_rows_vs_amount.sql, test_prop_balance_order_no_back_and_forth.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_balance_order_proof(p_head_id int, p_day date, p_due date)
RETURNS int
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp SET plan_cache_mode = force_generic_plan
AS $$
BEGIN
    RETURN (
        WITH o AS (
            SELECT r.id, d.d, r.schedule_interval, r.schedule_unit, k.due_date IS NOT NULL AS skipped
              FROM finance.fn_recurring_lineage(p_head_id) x(id)
              JOIN finance.recurring_payments r ON r.id = x.id
             CROSS JOIN LATERAL finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.schedule_days_of_month,
                                                                r.valid_from, LEAST(p_due, r.valid_to - 1)) d(d)
              LEFT JOIN finance.recurring_payment_skips k ON k.recurring_payment_id = r.id AND k.due_date = d.d
             WHERE r.status = 'active' AND k.paused IS NOT TRUE
        ), p AS (
            SELECT o.id, o.d FROM o WHERE o.d <= p_day AND NOT o.skipped ORDER BY o.d DESC LIMIT 1
        )
        SELECT p.id FROM p
         WHERE NOT EXISTS (SELECT 1 FROM (SELECT o.*, lag(o.d) OVER (ORDER BY o.d) AS before FROM o WHERE o.d >= p.d) g
                            WHERE NOT finance.fn_recurring_starts_within_cycle(g.d, g.schedule_interval, g.schedule_unit, g.before)));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_proof(int, date, date) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_need(p_account_id int, p_on date, p_today date DEFAULT core.fn_today(), p_proven date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE
-- fester Plan und jit aus wie fn_loan_allocate: eine Meldung ruft sie je Konto bis zu neunmal, das Planen kostete sonst die Haelfte
SET search_path = pg_catalog, pg_temp SET jit = off SET plan_cache_mode = force_generic_plan
AS $$
DECLARE
    v_cur    char(3);
    v_buffer numeric := core.fn_config_require('finance', 'finance', 'balance_order_buffer')::numeric;
    v_since  date    := p_today - core.fn_config_require('finance', 'finance', 'statement_stale_days')::int;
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

    -- hier und nicht in l: dort liefe fn_recurring_is_single je Kette ueber die ganze Tabelle (drei Viertel der Laufzeit)
    WITH h AS MATERIALIZED (
        SELECT x.head
          FROM (SELECT DISTINCT finance.fn_recurring_lineage_head(r.id) AS head
                  FROM finance.recurring_payments r
                 WHERE r.account_id = p_account_id OR r.target_account_id = p_account_id) x
         WHERE NOT finance.fn_recurring_is_single(x.head)
    ), l AS MATERIALIZED (
        SELECT h.head, r.id, r.name, r.account_id, r.target_account_id, r.amount, r.monthly_equivalent, r.first_payment_date, r.valid_from, r.valid_to,
               r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.schedule_days_of_month,
               finance.fn_annual_equivalent(r.amount, r.schedule_interval, r.schedule_unit, COALESCE(cardinality(r.schedule_days_of_month), 1)) AS yearly,
               -- ein Anker nach dem Stichtag laege sonst ausserhalb des Suchfensters
               (SELECT min(d) FROM finance.fn_recurring_link_dates(r.id, GREATEST(p_on, r.first_payment_date)) d) AS due,
               -- Kontowaehrung je Einheit; NULL = kein Kurs
               CASE WHEN r.account_id = p_account_id OR sa.currency = v_cur THEN 1
                    ELSE finance.fn_to_eur_unrounded(1, sa.currency) / NULLIF(finance.fn_to_eur_unrounded(1, v_cur), 0) END AS rate
          FROM h
         CROSS JOIN LATERAL finance.fn_recurring_lineage(h.head) x(id)
          JOIN finance.recurring_payments r ON r.id = x.id
          JOIN finance.accounts sa ON sa.id = r.account_id
         WHERE r.status = 'active' AND (r.valid_to IS NULL OR r.valid_to > r.valid_from)
    ), nxt AS (
        SELECT DISTINCT ON (l.head) l.* FROM l
         WHERE l.due IS NOT NULL
           -- meist ist schon dieser Termin offen, dann hat die Kette einen: das erspart fast jeden Aufruf
           AND ((NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_payment_id = l.id AND t.recurring_due_date = l.due)
                 AND NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips k WHERE k.recurring_payment_id = l.id AND k.due_date = l.due))
                OR finance.fn_recurring_next_open(l.head, p_on) IS NOT NULL)
         ORDER BY l.head, l.due, l.valid_from DESC
    ), cur AS MATERIALIZED (
        SELECT n.*, finance.fn_recurring_owner(n.head) AS owner, e.last_due,
               CASE WHEN n.account_id = p_account_id THEN n.monthly_equivalent ELSE abs(n.monthly_equivalent) * n.rate END AS monthly
          FROM nxt n
          LEFT JOIN LATERAL (SELECT (q.ro->>'last_due')::date AS last_due
                               FROM finance.loans lo CROSS JOIN LATERAL (SELECT finance.fn_loan_runoff(lo.id, p_today) AS ro) q
                              WHERE lo.recurring_payment_id = n.head AND (q.ro->>'may_refinance')::boolean IS NOT TRUE
                              ORDER BY lo.id LIMIT 1) e ON true
         WHERE (n.account_id = p_account_id OR n.target_account_id = p_account_id)
           AND finance.fn_recurring_starts_within_cycle(n.due, n.schedule_interval, n.schedule_unit, p_on)
    ), money AS MATERIALIZED (
        SELECT c.head, c.name, c.owner, c.account_id, c.target_account_id, c.schedule_interval, c.schedule_unit, m.id, m.monthly, m.yearly
          FROM cur c
         -- OFFSET 0: sonst setzt PostgreSQL den Aufruf unten zweimal ein, einmal davon je Zeile von l
         CROSS JOIN LATERAL (SELECT CASE WHEN p_proven IS NOT NULL THEN finance.fn_balance_order_proof(c.head, p_proven, c.due) END AS id OFFSET 0) pr
         CROSS JOIN LATERAL (SELECT x.id, abs(x.monthly_equivalent) * x.rate AS monthly, abs(x.yearly) * x.rate AS yearly
                               FROM l x WHERE x.id = c.id OR x.id = pr.id
                              ORDER BY abs(x.monthly_equivalent), x.id = c.id DESC LIMIT 1) m
         WHERE (c.target_account_id = p_account_id OR c.amount > 0)
           AND (p_proven IS NULL OR pr.id IS NOT NULL)
    ), goal_heads AS MATERIALIZED (
        SELECT DISTINCT l.head, g.id AS goal_id, g.recurring_payment_id AS rate_head
          FROM l
          JOIN finance.savings_plans sp ON sp.recurring_payment_id = l.head
          JOIN finance.savings_goals g ON g.id = sp.savings_goal_id AND g.status = 'active'
         WHERE l.account_id = p_account_id AND l.amount < 0
    ), moves AS (
        SELECT gh.goal_id, NULL::date AS d, 0 AS o, GREATEST(COALESCE(sum(s.share_native), 0), 0) AS delta
          FROM (SELECT DISTINCT goal_id FROM goal_heads) gh
          LEFT JOIN finance.savings_goal_account_share s ON s.goal_id = gh.goal_id AND s.account_id = p_account_id
         GROUP BY gh.goal_id
        UNION ALL
        SELECT x.goal_id, d.d, x.o,
               CASE WHEN x.o = 2 THEN r.amount
                    WHEN p_proven IS NULL THEN abs(r.amount) * r.rate
                    ELSE COALESCE((SELECT LEAST(abs(r.amount), abs(q.amount)) * r.rate FROM l q WHERE q.id = (SELECT finance.fn_balance_order_proof(x.head, p_proven, d.d))), 0) END
          FROM (SELECT gh.head, gh.goal_id, 2 AS o FROM goal_heads gh UNION ALL SELECT DISTINCT gh.rate_head, gh.goal_id, 1 FROM goal_heads gh) x
          JOIN l r ON r.head = x.head AND (x.o = 2 OR r.target_account_id = p_account_id)
         CROSS JOIN LATERAL finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.schedule_days_of_month,
                                                            GREATEST(r.valid_from, v_since), LEAST(p_on, r.valid_to) - 1) d(d)
         WHERE NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_payment_id = r.id AND t.recurring_due_date = d.d)
           AND NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips k WHERE k.recurring_payment_id = r.id AND k.due_date = d.d)
    ), saved AS (
        -- ein Kauf nimmt nur, was da ist: der Stand faellt nie unter 0
        SELECT z.goal_id, sum(z.delta) - LEAST(0, min(z.run)) AS left_over
          FROM (SELECT m.goal_id, m.delta, sum(m.delta) OVER (PARTITION BY m.goal_id ORDER BY m.d NULLS FIRST, m.o ROWS UNBOUNDED PRECEDING) AS run FROM moves m) z
         GROUP BY z.goal_id
    ), covered AS (
        SELECT gh.goal_id, LEAST(1, GREATEST(COALESCE((SELECT sum(m.monthly) FROM money m WHERE m.head = min(gh.rate_head) AND m.target_account_id = p_account_id), 0),
                                             (SELECT v.left_over FROM saved v WHERE v.goal_id = gh.goal_id)) / NULLIF(sum(-c.monthly), 0)) AS share
          FROM goal_heads gh JOIN cur c ON c.head = gh.head GROUP BY gh.goal_id
    ), outs AS (
        SELECT c.id, c.head, c.name, round(-c.monthly * (1 - COALESCE(cv.share, 0)), 2) AS monthly, round(-c.yearly * (1 - COALESCE(cv.share, 0)), 2) AS yearly
          FROM cur c
          LEFT JOIN goal_heads gh ON gh.head = c.head
          LEFT JOIN covered cv ON cv.goal_id = gh.goal_id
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
           (SELECT jsonb_agg(jsonb_build_object('rp_id', m.id, 'head_id', m.head, 'name', m.name, 'monthly', m.monthly, 'yearly', m.yearly)
                             ORDER BY m.monthly DESC, m.name, m.id)
              FROM money m
             WHERE m.target_account_id IS DISTINCT FROM p_account_id AND finance.fn_period_months(m.schedule_interval, m.schedule_unit) <= 1 AND NOT finance.fn_tax_refund_expected(m.id)),
           (SELECT jsonb_agg(jsonb_build_object('rp_id', m.id, 'head_id', m.head, 'name', m.name, 'monthly', round(m.monthly, 2),
                                                'yearly', round(m.yearly, 2), 'source_account_id', m.account_id)
                             ORDER BY m.monthly DESC NULLS LAST, m.name, m.id)
              FROM money m WHERE m.target_account_id = p_account_id AND m.owner IS NULL),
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
REVOKE ALL ON FUNCTION finance.fn_balance_order_need(int, date, date, date) FROM public;
