-- ============================================================
-- fn_price_increases (READ, STABLE) -- faellige Meldungen "Preis gestiegen"
--   Je laufender Konsum-Kette (finance.recurring_cashflow_classified, cashflow_class consumption, Ausgabe, kein Uebertrag; Kopf
--   aktiv und ohne vergangenes Ende) werden nur die per
--   Kontoauszug gebuchten Termine verglichen (transactions.bank_statement_id gesetzt), geordnet nach recurring_due_date:
--     * Wechselpunkt: die juengste Serie gleicher Betraege gegen den Betrag davor; liegt sie mindestens spending_price_pct
--       Prozent und spending_price_abs (EUR, in Kontowaehrung) hoeher -> Erhoehung, due_date = erster hoeherer Termin (schon
--       ein Termin genuegt; kommt der naechste Auszug vor der Meldung, bleibt sie erhalten);
--     * der alte Preis muss stabil sein: gibt es einen Auszugs-Termin vor dem alten, traegt er denselben Betrag (sonst Rabatt-
--       Monat oder Rechnung nach Verbrauch -> nie); eine fruehere, laengst abgeschlossene Preisaenderung stoert nicht;
--     * das am Termin gueltige Glied traegt schon den neuen Betrag und entstand vor dem Auszug -> nie (selbst eingetragen;
--       eine Plan-Anpassung des Monats-Checks entsteht mit dem Auszug und zaehlt deshalb weiter);
--     * Faelligkeit des hoeheren Termins aelter als spending_price_max_age_days -> nie (nachgereichter alter Auszug);
--     * Gegenstand (Wurzel der Kette + neuer Betrag in Cent) steht schon in finance.price_up_notices -> nie, ausser die Meldung
--       ist noch offen, wurde seltener als spending_price_max_asks gefragt und ist aelter als spending_price_reask_days (ging im Chat unter: die
--       offene Frage verliert ihre Knoepfe, sobald der Bot auf etwas anderes antwortet) -> reask:true.
--   Empfaenger = Inhaber des Kontos; Haushalts- und Kinder-Konto -> Owner (ueber core.fn_household_persons).
--   annual = Jahreswert der Differenz (fn_annual_equivalent, Takt der Kette); per = month | quarter | year | week | term
--   (Textbaustein "im Monat" usw.; term = anderer Takt, "je Abbuchung").
--   Eingabe p: {} (reserviert; Stichtag ist heute).
--   Rueckgabe {ok:true, items:[{root_id, head_id, account_id, currency, name, amount_old, amount_new, diff, annual, per,
--   due_date, account_name, shared (Haushalts- oder Kinderkonto), recipient_person_id}]} nach Jahreswert in EUR absteigend.
--   Tests: tests/db/finance/test_fn_price_increases.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_price_increases(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_today date    := current_date;
    v_pct   numeric := core.fn_config_require('finance', 'finance', 'spending_price_pct')::numeric;
    v_age   int     := core.fn_config_require('finance', 'finance', 'spending_price_max_age_days')::int;
    v_reask int     := core.fn_config_require('finance', 'finance', 'spending_price_reask_days')::int;
    v_asks  int     := core.fn_config_require('finance', 'finance', 'spending_price_max_asks')::int;
    -- Owner ueber das Paket-Fenster (agent.fn_owner_person_id ist fuer finance_rw gesperrt)
    v_owner text    := (SELECT hp.person_id FROM core.fn_household_persons() hp WHERE hp.role = 'owner' LIMIT 1);
    v_items jsonb;
BEGIN
    WITH chains AS (
        -- nur laufende Ketten: Kopf aktiv, ohne Ende in der Vergangenheit (Praedikat wie finance.active_recurring_payments)
        SELECT DISTINCT COALESCE(finance.fn_recurring_lineage_head(c.id), c.id) AS head
          FROM finance.recurring_cashflow_classified c
         WHERE c.cashflow_class = 'consumption' AND c.target_account_id IS NULL AND c.amount < 0
    ), live AS (
        SELECT ch.head FROM chains ch JOIN finance.recurring_payments h ON h.id = ch.head
         WHERE h.status = 'active' AND (h.valid_to IS NULL OR h.valid_to > v_today)
    ), members AS (
        SELECT l.head, m.id AS member FROM live l CROSS JOIN LATERAL finance.fn_recurring_lineage(l.head) AS m(id)
    ), occ AS (
        SELECT mb.head, abs(t.amount) AS amt, t.recurring_due_date AS due, t.bank_statement_id,
               row_number() OVER (PARTITION BY mb.head ORDER BY t.recurring_due_date DESC, t.id DESC) AS rn
          FROM members mb
          JOIN finance.transactions t ON t.recurring_payment_id = mb.member
         WHERE t.bank_statement_id IS NOT NULL AND t.recurring_due_date IS NOT NULL
    ), firsts AS (
        SELECT o.head, max(o.amt) FILTER (WHERE o.rn = 1) AS a1 FROM occ o GROUP BY o.head
    ), chg AS (
        -- Wechselpunkt: der juengste Termin mit anderem Betrag als der juengste (k); die Serie gleicher Betraege davor
        -- beginnt bei rn = k - 1 (erster hoeherer Termin)
        SELECT f.head, f.a1, min(o.rn) AS k
          FROM firsts f JOIN occ o ON o.head = f.head AND o.amt <> f.a1
         GROUP BY f.head, f.a1
    ), pairs AS (
        SELECT c.head, c.a1,
               max(o.amt) FILTER (WHERE o.rn = c.k) AS a2,
               max(o.amt) FILTER (WHERE o.rn = c.k + 1) AS a3,
               max(o.due) FILTER (WHERE o.rn = c.k - 1) AS due1,
               max(o.bank_statement_id) FILTER (WHERE o.rn = c.k - 1) AS stmt1
          FROM chg c JOIN occ o ON o.head = c.head
         GROUP BY c.head, c.a1, c.k
    ), cand AS (
        SELECT pr.*, rp.name, rp.account_id, rp.schedule_unit, rp.schedule_interval, rp.schedule_days_of_month,
               a.currency, a.owner_person_id, a.name AS account_name,
               (SELECT r2.id FROM finance.recurring_payments r2
                 WHERE r2.id IN (SELECT mb.member FROM members mb WHERE mb.head = pr.head) AND r2.predecessor_id IS NULL
                 ORDER BY r2.id LIMIT 1) AS root
          FROM pairs pr
          JOIN finance.recurring_payments rp ON rp.id = pr.head
          JOIN finance.accounts a ON a.id = rp.account_id
         WHERE pr.a1 IS NOT NULL AND pr.a2 IS NOT NULL
           AND pr.a1 >= pr.a2 * (1 + v_pct / 100)
           AND pr.a1 - pr.a2 >= finance.fn_config_eur_in_currency('spending_price_abs', a.currency, v_today)
           AND pr.due1 >= v_today - v_age
           -- alter Preis stabil: gibt es einen Termin vor dem alten, traegt er denselben Betrag (ein Rabatt-Monat oder eine
           -- Rechnung nach Verbrauch ist kein alter Preis)
           AND (pr.a3 IS NULL OR pr.a3 = pr.a2)
           -- selbst eingetragen: das am Termin gueltige Glied hat den neuen Betrag und ist aelter als der Auszug
           AND NOT EXISTS (
               SELECT 1 FROM finance.recurring_payments g
                JOIN finance.bank_statements s ON s.id = pr.stmt1
                WHERE g.id = finance.fn_recurring_current(pr.head, pr.due1)
                  AND abs(g.amount) = pr.a1 AND g.created_at < s.created_at)
    )
    SELECT COALESCE(jsonb_agg(x.item ORDER BY finance.fn_to_eur((x.item->>'annual')::numeric, (x.item->>'currency')::char(3)) DESC NULLS LAST,
                              (x.item->>'root_id')::int), '[]'::jsonb)
      INTO v_items
      FROM (
        SELECT jsonb_build_object(
                   'root_id', c.root, 'head_id', c.head, 'account_id', c.account_id, 'currency', c.currency,
                   'name', c.name, 'amount_old', c.a2, 'amount_new', c.a1, 'diff', c.a1 - c.a2,
                   'annual', abs(finance.fn_annual_equivalent(c.a1 - c.a2, c.schedule_interval, c.schedule_unit,
                                                              COALESCE(cardinality(c.schedule_days_of_month), 1))),
                   'per', CASE WHEN c.schedule_unit = 'month' AND c.schedule_interval = 1 AND c.schedule_days_of_month IS NULL THEN 'month'
                               WHEN c.schedule_unit = 'month' AND c.schedule_interval = 3 THEN 'quarter'
                               WHEN c.schedule_unit = 'year' AND c.schedule_interval = 1 THEN 'year'
                               WHEN c.schedule_unit = 'week' AND c.schedule_interval = 1 THEN 'week'
                               ELSE 'term' END,
                   'due_date', c.due1,
                   -- Haushalts- oder Kinderkonto: die Meldung geht an den Owner und nennt das Konto
                   'account_name', c.account_name,
                   'shared', (c.owner_person_id IS NULL OR EXISTS (SELECT 1 FROM core.fn_household_persons() hp
                                                                    WHERE hp.person_id = c.owner_person_id AND hp.role = 'child')),
                   'recipient_person_id',
                       CASE WHEN c.owner_person_id IS NULL
                                 OR EXISTS (SELECT 1 FROM core.fn_household_persons() hp
                                             WHERE hp.person_id = c.owner_person_id AND hp.role = 'child')
                            THEN v_owner ELSE c.owner_person_id END) AS item
          FROM cand c
         WHERE NOT EXISTS (SELECT 1 FROM finance.price_up_notices n
                            WHERE n.root_id = c.root AND n.amount_cents = round(c.a1 * 100)::bigint
                              AND NOT (n.status = 'asked' AND n.ask_count < v_asks
                                       AND n.asked_at < now() - make_interval(days => v_reask)))) x;
    RETURN jsonb_build_object('ok', true, 'items', v_items);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_increases(jsonb) FROM public;
