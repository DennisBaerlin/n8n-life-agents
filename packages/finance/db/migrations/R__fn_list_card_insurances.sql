-- ============================================================
-- finance.fn_list_card_insurances(p jsonb) (READ) — Liste „Versicherungen und Vorsorge“ im Chat (Listen-Karte v1, §3.13)
--   Handler der Registry chat_lists (Manifest finance, Schluessel insurances); core.fn_list_card ruft ihn, das Werkzeug
--   agent.tool_show_list sendet die Karte.
--   Versicherungen = finance.active_insurances (laufend, nicht beendet) + Art aus finance.insurances. Wert = Beitrag je
--   Abbuchung in Kontowaehrung, Zusatz = Rhythmus aus finance.fn_app_order_line (dieselben Woerter wie die Uebersicht);
--   ohne Beitrags-Kette Marke „Beitrag fehlt“. Ein kleiner Beitrag (z. B. 1,00) ist ein Beitrag.
--   Vorsorge = finance.pension_overview ohne ausgezahlte Vertraege. Gesetzlich: juengste Renteninformation, Hochrechnung
--   (sonst erreichter Anspruch) im Monat; ohne Information Marke „Renteninfo fehlt“ (der Wert ist per CHECK nie
--   gespeichert). Sonst current_value, ohne Wert Marke „Wert fehlt“. Pausiert -> Zusatz „pausiert“.
--   Kinder (Versicherungsnehmer bzw. Inhaber mit role child) stehen in der Gruppe kids und zaehlen in keine Summe.
--   Note = Beitraege umgerechnet im Monat (monthly_equivalent; Beitraege sind per fn_create_insurance immer EUR).
--   Vorsorge-Beitrag in der Waehrung seines Kontos (fn_create_pension erlaubt Fremdwaehrung). Inhaber leer = „gemeinsam“ aus dem Katalog (die View-Spalten tragen einen deutschen Festtext).
--   Sichtbarkeit: nur owner/partner (core.fn_app_sees_household), sonst forbidden (der Verteiler prueft es ebenfalls).
--   SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC (Muster finance.fn_app_screen_loans).
--   p: {person_id} (Pflicht)
--   RUECKGABE: Listen-Karte v1 {ok, v, count, gaps{premium_missing, value_missing, statement_missing, total}, card} |
--              {ok:false, code: forbidden|bad_request}
--   Tests: tests/db/finance/test_fn_list_card_insurances.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_list_card_insurances(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, finance, core, pg_temp
AS $$
DECLARE
    v_ins     jsonb;
    v_pen     jsonb;
    v_kids    jsonb;
    v_n_ins   int;
    v_n_pen   int;
    v_sum     numeric;
    v_gaps    jsonb;
    v_gaplist jsonb;
    v_head    jsonb;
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

    WITH rws (kind, kid, ord, r, gap, eur) AS (
    SELECT 'insurance', COALESCE(hp.role = 'child', false), lower(ai.name),
           jsonb_build_object(
               'symbol', finance.fn_list_symbol('insurance', i.insurance_type),
               'name', ai.name,
               'value', CASE WHEN ai.premium_amount IS NULL THEN NULL ELSE core.fn_ui_money(ai.premium_amount, a.currency) END,
               'note', CASE WHEN ai.premium_amount IS NULL THEN NULL
                            ELSE finance.fn_app_order_line(finance.fn_recurring_current(ai.recurring_payment_id, current_date))
                                     -> 'params' -> 'rhythm' END,
               'detail', core.fn_list_parts(
                   to_jsonb(NULLIF(ai.insurance_company, '')),
                   CASE WHEN ai.policyholder_person_id IS NULL THEN core.fn_ui_tpl('core.list.joint') ELSE to_jsonb(hp.full_name) END,
                   to_jsonb(ai.account_label),
                   CASE WHEN ai.last_valid_day IS NOT NULL
                        THEN core.fn_ui_tpl('core.list.until', jsonb_build_object('date', core.fn_ui_date(ai.last_valid_day))) END),
               'flag', CASE WHEN ai.premium_amount IS NULL
                            THEN jsonb_build_object('text', core.fn_ui_tpl('finance.list.flag.premium_missing'), 'tone', 'warn') END,
               'kid', COALESCE(hp.role = 'child', false)),
           CASE WHEN ai.premium_amount IS NULL THEN 'premium_missing' END,
           ai.monthly_equivalent
      FROM finance.active_insurances ai
      JOIN finance.insurances i ON i.id = ai.id
      LEFT JOIN finance.accounts a ON a.id = ai.account_id
      LEFT JOIN core.fn_household_persons() hp ON hp.person_id = ai.policyholder_person_id
    UNION ALL
    SELECT 'pension', COALESCE(hp.role = 'child', false), lower(po.name),
           jsonb_build_object(
               'symbol', finance.fn_list_symbol('pension', po.pension_type::text),
               'name', po.name,
               'value', CASE WHEN po.pension_type = 'statutory'
                             THEN CASE WHEN COALESCE(st.projection, st.reached_claim) IS NOT NULL
                                       THEN core.fn_ui_money(COALESCE(st.projection, st.reached_claim), 'EUR') END
                             WHEN po.current_value IS NOT NULL THEN core.fn_ui_money(po.current_value, 'EUR') END,
               'note', CASE WHEN po.status = 'paused' THEN core.fn_ui_tpl('core.list.paused')
                            WHEN po.pension_type = 'statutory' AND st.projection IS NOT NULL
                                 THEN core.fn_ui_tpl('finance.list.value.pension_projection')
                            WHEN po.pension_type = 'statutory' AND st.reached_claim IS NOT NULL
                                 THEN core.fn_ui_tpl('finance.list.value.pension_reached') END,
               'detail', core.fn_list_parts(
                   to_jsonb(NULLIF(po.provider, '')),
                   CASE WHEN po.owner_person_id IS NULL THEN core.fn_ui_tpl('core.list.joint') ELSE to_jsonb(hp.full_name) END,
                   CASE WHEN po.contribution_amount IS NOT NULL THEN core.fn_ui_tpl('finance.list.detail.contribution',
                            jsonb_build_object('amount', core.fn_ui_money(po.contribution_amount, pa.currency),
                                'rhythm', finance.fn_app_order_line(prc.id) -> 'params' -> 'rhythm')) END,
                   CASE WHEN po.retirement_start_date IS NOT NULL THEN core.fn_ui_tpl('finance.list.detail.pension_start',
                            jsonb_build_object('date', core.fn_ui_date(po.retirement_start_date))) END),
               'flag', CASE WHEN po.pension_type = 'statutory' AND COALESCE(st.projection, st.reached_claim) IS NULL
                                 THEN jsonb_build_object('text', core.fn_ui_tpl('finance.list.flag.statement_missing'), 'tone', 'warn')
                            WHEN po.pension_type <> 'statutory' AND po.current_value IS NULL
                                 THEN jsonb_build_object('text', core.fn_ui_tpl('finance.list.flag.value_missing'), 'tone', 'warn') END,
               'kid', COALESCE(hp.role = 'child', false)),
           CASE WHEN po.pension_type = 'statutory' AND COALESCE(st.projection, st.reached_claim) IS NULL THEN 'statement_missing'
                WHEN po.pension_type <> 'statutory' AND po.current_value IS NULL THEN 'value_missing' END,
           NULL::numeric
      FROM finance.pension_overview po
      LEFT JOIN LATERAL (SELECT s.projection, s.reached_claim FROM finance.pension_statements s
                          WHERE s.pension_id = po.id ORDER BY s.statement_date DESC LIMIT 1) st ON true
      LEFT JOIN finance.recurring_payments prc ON prc.id = finance.fn_recurring_current(po.recurring_payment_id, current_date)
      LEFT JOIN finance.accounts pa ON pa.id = prc.account_id
      LEFT JOIN core.fn_household_persons() hp ON hp.person_id = po.owner_person_id
     WHERE po.status IN ('active', 'paused'))
    SELECT count(*) FILTER (WHERE kind = 'insurance'), count(*) FILTER (WHERE kind = 'pension'),
           sum(eur) FILTER (WHERE kind = 'insurance' AND NOT kid),
           jsonb_agg(r ORDER BY ord) FILTER (WHERE kind = 'insurance' AND NOT kid),
           jsonb_agg(r ORDER BY ord) FILTER (WHERE kind = 'pension' AND NOT kid),
           jsonb_agg(r ORDER BY kind, ord) FILTER (WHERE kid),
           jsonb_agg(gap) FILTER (WHERE gap IS NOT NULL)
      INTO v_n_ins, v_n_pen, v_sum, v_ins, v_pen, v_kids, v_gaplist FROM rws;
    IF v_n_ins + v_n_pen = 0 THEN
        RETURN core.fn_list_card_result(0, '{}'::jsonb, core.fn_ui_tpl('finance.list.title.insurances'), NULL, NULL, ARRAY[]::jsonb[]);
    END IF;
    SELECT COALESCE(jsonb_object_agg(g, n), '{}'::jsonb) INTO v_gaps
      FROM (SELECT g, count(*) AS n FROM jsonb_array_elements_text(COALESCE(v_gaplist, '[]'::jsonb)) g GROUP BY g) x;

    v_head := CASE WHEN v_n_ins > 0 AND v_n_pen > 0
                   THEN core.fn_ui_tpl('core.list.pair', jsonb_build_object(
                            'a', core.fn_list_count('finance.list.count.insurance_one', 'finance.list.count.insurance_other', v_n_ins),
                            'b', core.fn_list_count('finance.list.count.pension_one', 'finance.list.count.pension_other', v_n_pen)))
                   WHEN v_n_ins > 0 THEN core.fn_list_count('finance.list.count.insurance_one', 'finance.list.count.insurance_other', v_n_ins)
                   ELSE core.fn_list_count('finance.list.count.pension_one', 'finance.list.count.pension_other', v_n_pen) END;

    RETURN core.fn_list_card_result(v_n_ins + v_n_pen, v_gaps,
        core.fn_ui_tpl('finance.list.title.insurances'), v_head,
        CASE WHEN v_sum IS NOT NULL
             THEN core.fn_ui_tpl('finance.list.note.premiums', jsonb_build_object('sum', core.fn_ui_money(v_sum, 'EUR'))) END,
        ARRAY[core.fn_list_group('insurance', core.fn_ui_tpl('finance.list.group.insurance'), v_ins),
              core.fn_list_group('pension', core.fn_ui_tpl('finance.list.group.pension'), v_pen),
              core.fn_list_group('kids', core.fn_ui_tpl('core.list.group_kids'), v_kids, NULL, NULL, true)],
        CASE WHEN v_sum IS NOT NULL THEN core.fn_ui_money(v_sum, 'EUR') END,
        core.fn_ui_tpl('finance.list.sum_note.premiums'));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_list_card_insurances(jsonb) FROM public;
-- EXECUTE an finance_rw: core.fn_provision_package_roles (Bulk); finance_ro/core_ro bekommen ihn nicht (DEFINER).
