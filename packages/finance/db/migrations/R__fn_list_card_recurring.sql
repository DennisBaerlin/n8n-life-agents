-- ============================================================
-- finance.fn_list_card_recurring(p jsonb) (READ) — Liste „Dauerauftraege“ im Chat (Listen-Karte v1, §3.13)
--   Handler der Registry chat_lists (Schluessel recurring). Bestand und Einordnung kommen allein aus
--   finance.recurring_cashflow_classified (je Kette das massgebliche Glied, laufend oder im laufenden Zyklus startend);
--   dazu spaeter startende Ketten (finance.upcoming_recurring_payments, counted_in_cashflow false) und pausierte
--   Glieder (status paused, nicht beendet). Ketten von Kinder-Konten fehlen (zaehlen nicht zum Haushalt, Regel aus
--   finance.parent_cashflow_overview); Eltern -> Kind ist eine feste Ausgabe.
--   Gruppen: income · consumption · loan · saving (inkl. saving_internal) · transfer (eigene Konten) · paused. Spaeter
--   startende Ketten stehen in ihrer Gruppe (dieselben Regeln: Kredit-, Spar-Bindung, Kind, Ziel-Konto; Einmal-Zahlungen nie),
--   zaehlen aber in keine Summe. Pausierte: je Kette ein Glied (fn_recurring_effective).
--   Zeile: Name = finance.fn_recurring_label (Text oder tpl je Art), sortiert nach diesem Namen in der Sprache des Lesers;
--   Zeichen (Versicherungs-Beitrag 🛡️, Umbuchung oder Sparen mit Ziel-Konto = Zeichen des Ziel-Kontos, Einnahme 💶, sonst 💸 —
--   finance.fn_list_symbol), Betrag je Ausfuehrung positiv in Kontowaehrung, Zusatz = Rhythmus aus
--   finance.fn_app_order_line; Einzelheiten „ab“ (spaeter startend), Quellkonto, „auf“ Ziel-Konto, „bis“ Ende.
--   Gruppen-Summe im Monat wie die Monatsrechnung (Sparen = saving_eur, saving_internal 0; sonst monthly_equivalent_eur; nicht
--   transfer/paused); entfaellt bei Kurs-Luecke der Gruppe.
--   Note = Ausgaben (consumption + loan + saving) umgerechnet im Monat; entfaellt bei Kurs-Luecke.
--   Sichtbarkeit: nur owner/partner, sonst forbidden. SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC.
--   p: {person_id} (Pflicht)
--   RUECKGABE: Listen-Karte v1 (gaps leer) | {ok:false, code: forbidden|bad_request}
--   Tests: tests/db/finance/test_fn_list_card_recurring.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_list_card_recurring(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, finance, core, pg_temp
AS $$
DECLARE
    v_groups jsonb[] := ARRAY[]::jsonb[];
    v_n      int;
    v_spend  numeric;
    v_gap    boolean;
    v_g      record;
    v_lang   text;
BEGIN
    IF core.fn_is_free_sql_session() THEN
        RETURN jsonb_build_object('ok', false, 'code', 'forbidden');
    END IF;
    IF jsonb_typeof(p) IS DISTINCT FROM 'object' OR jsonb_typeof(p -> 'person_id') IS DISTINCT FROM 'string' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'bad_request');
    END IF;
    IF NOT core.fn_app_sees_household(p ->> 'person_id') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'forbidden');
    END IF;
    -- Reihenfolge nach dem angezeigten Namen in der Sprache des Lesers.
    v_lang := agent.fn_person_lang(p ->> 'person_id') ->> 'lang';

    FOR v_g IN
        WITH kids AS (SELECT person_id FROM core.fn_household_persons() WHERE role = 'child'),
        chains AS (
            SELECT rc.id, rc.name, rc.amount, rc.account_id, rc.target_account_id, rc.last_valid_day, NULL::date AS starts_on,
                   -- Sparen zaehlt wie in der Monatsrechnung: saving_eur (ohne internen Anteil), saving_internal nicht.
                   CASE rc.cashflow_class WHEN 'saving' THEN rc.saving_eur WHEN 'saving_internal' THEN 0 ELSE rc.monthly_equivalent_eur END AS eur, rc.fx_gap,
                   CASE WHEN rc.cashflow_class = 'saving_internal' THEN 'saving'
                        WHEN rc.cashflow_class = 'transfer' AND ta.owner_person_id IN (SELECT person_id FROM kids) THEN 'consumption'
                        ELSE rc.cashflow_class END AS grp
              FROM finance.recurring_cashflow_classified rc
              LEFT JOIN finance.accounts ta ON ta.id = rc.target_account_id
             WHERE rc.account_owner_person_id IS NULL OR rc.account_owner_person_id NOT IN (SELECT person_id FROM kids)
            UNION ALL
            SELECT u.id, u.name, u.amount, u.account_id, u.target_account_id, u.last_valid_day, u.starts_on, NULL, false,
                   CASE WHEN u.amount > 0 THEN 'income'
                        WHEN EXISTS (SELECT 1 FROM finance.loans l WHERE l.recurring_payment_id = h.head) THEN 'loan'
                        WHEN EXISTS (SELECT 1 FROM finance.savings_plans sp WHERE sp.recurring_payment_id = h.head)
                          OR EXISTS (SELECT 1 FROM finance.savings_goals g WHERE g.recurring_payment_id = h.head)
                          OR EXISTS (SELECT 1 FROM finance.pension pe WHERE pe.recurring_payment_id = h.head) THEN 'saving'
                        WHEN ta.owner_person_id IN (SELECT person_id FROM kids) THEN 'consumption'
                        WHEN u.target_account_id IS NOT NULL THEN 'transfer' ELSE 'consumption' END
              FROM finance.upcoming_recurring_payments u
              JOIN finance.accounts a ON a.id = u.account_id
              LEFT JOIN finance.accounts ta ON ta.id = u.target_account_id
              CROSS JOIN LATERAL (SELECT COALESCE(finance.fn_recurring_lineage_head(u.id), u.id) AS head) h
             WHERE NOT u.counted_in_cashflow AND NOT finance.fn_recurring_is_single(u.id)
               AND (a.owner_person_id IS NULL OR a.owner_person_id NOT IN (SELECT person_id FROM kids))
            UNION ALL
            SELECT rp.id, rp.name, rp.amount, rp.account_id, rp.target_account_id,
                   finance.fn_recurring_last_valid_day(rp.id), NULL, NULL, false, 'paused'
              FROM finance.recurring_payments rp
              JOIN finance.accounts a ON a.id = rp.account_id
             WHERE rp.status = 'paused' AND (rp.valid_to IS NULL OR rp.valid_to > current_date)
               AND rp.id = finance.fn_recurring_effective(COALESCE(finance.fn_recurring_lineage_head(rp.id), rp.id), current_date)
               AND (a.owner_person_id IS NULL OR a.owner_person_id NOT IN (SELECT person_id FROM kids))
        ),
        rws AS (
            SELECT c.grp, finance.fn_recurring_label_text(c.id, v_lang) AS name, c.eur, c.fx_gap, c.starts_on,
                   jsonb_build_object(
                       'symbol', CASE WHEN EXISTS (SELECT 1 FROM finance.insurances i
                                                    WHERE i.recurring_payment_id = COALESCE(finance.fn_recurring_lineage_head(c.id), c.id))
                                      THEN finance.fn_list_symbol('recurring', 'insurance')
                                      WHEN c.target_account_id IS NOT NULL AND c.grp IN ('transfer', 'saving')
                                      THEN finance.fn_account_emoji(ta.emoji, ta.account_type)
                                      WHEN c.amount > 0 THEN finance.fn_list_symbol('recurring', 'income')
                                      ELSE finance.fn_list_symbol('recurring', 'expense') END,
                       'name', finance.fn_recurring_label(c.id),
                       'value', core.fn_ui_money(abs(c.amount), a.currency),
                       'note', finance.fn_app_order_line(c.id) -> 'params' -> 'rhythm',
                       'detail', core.fn_list_parts(
                           CASE WHEN c.starts_on IS NOT NULL THEN core.fn_ui_tpl('core.list.from',
                                    jsonb_build_object('date', core.fn_ui_date(c.starts_on))) END,
                           to_jsonb(finance.fn_account_label(a.emoji, a.account_type, a.name)),
                           CASE WHEN ta.id IS NOT NULL THEN core.fn_ui_tpl('finance.list.detail.target_account',
                                    jsonb_build_object('account', finance.fn_account_label(ta.emoji, ta.account_type, ta.name))) END,
                           CASE WHEN c.last_valid_day IS NOT NULL THEN core.fn_ui_tpl('core.list.until',
                                    jsonb_build_object('date', core.fn_ui_date(c.last_valid_day))) END),
                       'flag', NULL,
                       'kid', false) AS r
              FROM chains c
              JOIN finance.accounts a ON a.id = c.account_id
              LEFT JOIN finance.accounts ta ON ta.id = c.target_account_id
        )
        SELECT x.grp, x.ord, count(*) AS n,
               sum(abs(rws.eur)) FILTER (WHERE rws.starts_on IS NULL) AS eur,
               bool_or(rws.fx_gap) AS gap,
               jsonb_agg(rws.r ORDER BY lower(rws.name)) AS rows
          FROM rws
          JOIN (VALUES ('income', 1), ('consumption', 2), ('loan', 3), ('saving', 4), ('transfer', 5), ('paused', 6)) x(grp, ord)
            ON x.grp = rws.grp
         GROUP BY x.grp, x.ord
         ORDER BY x.ord
    LOOP
        v_groups := v_groups || core.fn_list_group(v_g.grp,
            core.fn_ui_tpl(CASE v_g.grp WHEN 'paused' THEN 'core.list.group_paused' WHEN 'income' THEN 'finance.list.group.income'
                                        WHEN 'loan' THEN 'finance.list.group.loan' WHEN 'saving' THEN 'finance.list.group.saving'
                                        WHEN 'transfer' THEN 'finance.list.group.transfer' ELSE 'finance.list.group.consumption' END),
            v_g.rows,
            CASE WHEN v_g.grp NOT IN ('transfer', 'paused') AND v_g.eur IS NOT NULL AND NOT v_g.gap
                 THEN core.fn_ui_money(v_g.eur, 'EUR') END,
            CASE WHEN v_g.grp NOT IN ('transfer', 'paused') AND v_g.eur IS NOT NULL AND NOT v_g.gap
                 THEN core.fn_ui_tpl('finance.list.sum.per_month') END);
        v_n := COALESCE(v_n, 0) + v_g.n;
        IF v_g.grp IN ('consumption', 'loan', 'saving') THEN
            v_spend := COALESCE(v_spend, 0) + COALESCE(v_g.eur, 0);
            v_gap := COALESCE(v_gap, false) OR v_g.gap;
        END IF;
    END LOOP;

    RETURN core.fn_list_card_result(COALESCE(v_n, 0), '{}'::jsonb, core.fn_ui_tpl('finance.list.title.recurring'),
        CASE WHEN v_n > 0 THEN core.fn_list_count('finance.list.count.recurring_one', 'finance.list.count.recurring_other', v_n) END,
        CASE WHEN v_spend IS NOT NULL AND NOT v_gap
             THEN core.fn_ui_tpl('finance.list.note.spending', jsonb_build_object('sum', core.fn_ui_money(v_spend, 'EUR'))) END,
        v_groups,
        CASE WHEN v_spend IS NOT NULL AND NOT v_gap THEN core.fn_ui_money(v_spend, 'EUR') END,
        core.fn_ui_tpl('finance.list.sum_note.spending'));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_list_card_recurring(jsonb) FROM public;
-- EXECUTE an finance_rw: core.fn_provision_package_roles (Bulk); finance_ro/core_ro bekommen ihn nicht (DEFINER).
