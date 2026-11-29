-- ============================================================
-- finance.fn_list_card_loans(p jsonb) (READ) — Liste „Kredite“ im Chat (Listen-Karte v1, §3.13)
--   Handler der Registry chat_lists (Schluessel loans). Quelle finance.loan_overview mit finance.fn_loan_is_outstanding
--   (active + paused). Gruppen: loans · paused · kids (Kreditnehmer role child; zaehlen in keine Summe).
--   Zeile: Zeichen des Kreditkontos (finance.fn_account_emoji), Name, Restschuld positiv in Kontowaehrung; Marke
--   „Zinsbindung endet“ (warn, Text der Uebersicht finance.app.loans.fixed_ends) ueber finance.fn_loan_fixed_rate_warn. Einzelheiten Bank, Kreditnehmer (nur Kinder), Rate, Zins, Zinsbindung bis,
--   schuldenfrei (Monat der Hochrechnung, nur wenn sie vor dem Laufzeitende fertig ist).
--   Note „zusammen {sum} Restschuld“ ohne Kinder; entfaellt, wenn einer Restschuld der Kurs fehlt.
--   Sichtbarkeit: nur owner/partner, sonst forbidden. SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC.
--   p: {person_id} (Pflicht)
--   RUECKGABE: Listen-Karte v1 (gaps leer) | {ok:false, code: forbidden|bad_request}
--   Tests: tests/db/finance/test_fn_list_card_loans.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_list_card_loans(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, finance, core, pg_temp
AS $$
DECLARE
    v_act   jsonb;
    v_pause jsonb;
    v_kids  jsonb;
    v_n     int;
    v_sum   numeric;
    v_gap   boolean;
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

    WITH rws AS (
        SELECT lo.status, COALESCE(hp.role = 'child', false) AS kid, lo.name,
               abs(lo.current_remaining_debt_eur) AS eur,
               (lo.current_remaining_debt <> 0 AND lo.current_remaining_debt_eur IS NULL) AS fxgap,
               abs(lo.current_remaining_debt_eur) AS ord,
               jsonb_build_object(
                   'symbol', finance.fn_account_emoji(la.emoji, la.account_type),
                   'name', lo.name,
                   'value', core.fn_ui_money(abs(lo.current_remaining_debt), lo.currency),
                   'note', NULL,
                   'detail', core.fn_list_parts(
                       to_jsonb(NULLIF(lo.lender, '')),
                       CASE WHEN hp.role = 'child' THEN to_jsonb(hp.full_name) END,
                       CASE WHEN lo.monthly_annuity IS NOT NULL THEN core.fn_ui_tpl('finance.list.detail.rate',
                                jsonb_build_object('amount', core.fn_ui_money(lo.monthly_annuity, lo.currency))) END,
                       CASE WHEN lo.interest_rate IS NOT NULL THEN core.fn_ui_tpl('finance.list.detail.interest',
                                jsonb_build_object('rate', core.fn_ui_num(lo.interest_rate, 2))) END,
                       CASE WHEN lo.interest_rate_fixed_until IS NOT NULL THEN core.fn_ui_tpl('finance.list.detail.fixed_until',
                                jsonb_build_object('date', core.fn_ui_date(lo.interest_rate_fixed_until))) END,
                       CASE WHEN lo.payoff_date_projected IS NOT NULL
                                 AND (lo.term_end_date IS NULL OR lo.payoff_date_projected <= lo.term_end_date)
                            THEN core.fn_ui_tpl('finance.list.detail.payoff',
                                     jsonb_build_object('month', core.fn_ui_month(lo.payoff_date_projected))) END),
                   'flag', CASE WHEN finance.fn_loan_fixed_rate_warn(lo.interest_rate_fixed_until)
                                THEN jsonb_build_object('text', core.fn_ui_tpl('finance.app.loans.fixed_ends'), 'tone', 'warn') END,
                   'kid', COALESCE(hp.role = 'child', false)) AS r
          FROM finance.loan_overview lo
          LEFT JOIN finance.accounts la ON la.id = lo.loan_account_id
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = lo.borrower_person_id
         WHERE finance.fn_loan_is_outstanding(lo.status)
    )
    SELECT count(*), sum(eur) FILTER (WHERE NOT kid), bool_or(fxgap) FILTER (WHERE NOT kid),
           jsonb_agg(r ORDER BY ord DESC NULLS LAST, lower(name)) FILTER (WHERE NOT kid AND status = 'active'),
           jsonb_agg(r ORDER BY ord DESC NULLS LAST, lower(name)) FILTER (WHERE NOT kid AND status <> 'active'),
           jsonb_agg(r ORDER BY ord DESC NULLS LAST, lower(name)) FILTER (WHERE kid)
      INTO v_n, v_sum, v_gap, v_act, v_pause, v_kids FROM rws;

    RETURN core.fn_list_card_result(v_n, '{}'::jsonb, core.fn_ui_tpl('finance.list.title.loans'),
        CASE WHEN v_n > 0 THEN core.fn_list_count('finance.list.count.loan_one', 'finance.list.count.loan_other', v_n) END,
        CASE WHEN v_sum IS NOT NULL AND NOT COALESCE(v_gap, false)
             THEN core.fn_ui_tpl('finance.list.note.debt', jsonb_build_object('sum', core.fn_ui_money(v_sum, 'EUR'))) END,
        ARRAY[core.fn_list_group('loans', core.fn_ui_tpl('finance.list.group.loans'), v_act),
              core.fn_list_group('paused', core.fn_ui_tpl('core.list.group_paused'), v_pause),
              core.fn_list_group('kids', core.fn_ui_tpl('core.list.group_kids'), v_kids, NULL, NULL, true)],
        CASE WHEN v_sum IS NOT NULL AND NOT COALESCE(v_gap, false) THEN core.fn_ui_money(v_sum, 'EUR') END,
        core.fn_ui_tpl('finance.list.sum_note.debt'));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_list_card_loans(jsonb) FROM public;
-- EXECUTE an finance_rw: core.fn_provision_package_roles (Bulk); finance_ro/core_ro bekommen ihn nicht (DEFINER).
