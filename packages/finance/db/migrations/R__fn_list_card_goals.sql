-- ============================================================
-- finance.fn_list_card_goals(p jsonb) (READ) — Liste „Sparziele“ im Chat (Listen-Karte v1, §3.13)
--   Handler der Registry chat_lists (Schluessel goals). Quelle finance.savings_goal_progress (status active) +
--   finance.savings_goals.kind. Gruppen: reserves (Instandhaltung, Notreserve) · goals · kids (Beguenstigte role child;
--   zaehlen in keine Summe).
--   Zeile: Zeichen nach kind (finance.fn_list_symbol), Wert = gespart in EUR, Zusatz „von {Ziel}“ nur mit Zielbetrag;
--   Notreserve: Betrag = gedeckter Betrag, Ziel = abgeleitetes Ziel aus finance.fn_emergency_reserve_status (wie die
--   Uebersicht, auch in der Summe);
--   progress {pct} = Balken der Bild-Karte aus finance.fn_goal_progress_pct (nur mit Zielbetrag);
--   Einzelheiten Beguenstigte (nur Kinder-Ziele), Zieldatum und Sparrate (finance.list.detail.goal_rate, Teile aus finance.fn_app_order_line). Rueckstand und Deckungs-Urteil zeigt die
--   Uebersicht (ein Urteil, ein Zuhause), nicht die Liste.
--   Note „zusammen {sum} gespart“ ohne Kinder; entfaellt bei has_fx_gap. Dieselbe Summe getrennt vom Satz als card.sum +
--   card.sum_note (finance.list.sum_note.saved) fuer die grosse Zahl der Bild-Karte, gleiche Bedingungen.
--   Sichtbarkeit: nur owner/partner, sonst forbidden. SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC.
--   p: {person_id} (Pflicht)
--   RUECKGABE: Listen-Karte v1 (gaps leer) | {ok:false, code: forbidden|bad_request}
--   Tests: tests/db/finance/test_fn_list_card_goals.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_list_card_goals(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, finance, core, pg_temp
AS $$
DECLARE
    v_res  jsonb;
    v_goal jsonb;
    v_kids jsonb;
    v_n    int;
    v_n_res int;
    v_sum  numeric;
    v_gap  boolean;
    v_es   jsonb;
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

    v_es := finance.fn_emergency_reserve_status();
    WITH src AS (
        -- Notreserve: Betrag = Deckung, Ziel = abgeleitetes Ziel (fn_emergency_reserve_status), wie die Uebersicht;
        -- die gebuchte Zuordnung (current_amount) und ein Monatsziel ohne Betrag (target_amount NULL) taeten das nicht.
        SELECT sp.*, sg.kind,
               CASE WHEN sg.id = (v_es->>'goal_id')::int
                    THEN (v_es->>'covered_eur')::numeric ELSE sp.current_amount END AS shown_amount,
               CASE WHEN sg.id = (v_es->>'goal_id')::int
                    THEN (v_es->>'target_eur')::numeric ELSE sp.target_amount END AS shown_target,
               CASE WHEN sg.id = (v_es->>'goal_id')::int
                    THEN (v_es->>'has_fx_gap')::boolean ELSE sp.has_fx_gap END AS shown_gap
          FROM finance.savings_goal_progress sp
          JOIN finance.savings_goals sg ON sg.id = sp.id
         WHERE sp.status = 'active'
    ), rws AS (
        SELECT sp.kind, COALESCE(hp.role = 'child', false) AS kid, sp.name, sp.shown_amount AS current_amount, sp.shown_gap AS has_fx_gap,
               jsonb_build_object(
                   'symbol', finance.fn_list_symbol('goal', sp.kind::text),
                   'name', sp.name,
                   'value', core.fn_ui_money(COALESCE(sp.shown_amount, 0), 'EUR'),
                   'note', CASE WHEN sp.shown_target IS NOT NULL THEN core.fn_ui_tpl('finance.list.value.goal_target',
                                    jsonb_build_object('target', core.fn_ui_money(sp.shown_target, 'EUR'))) END,
                   'detail', core.fn_list_parts(
                       CASE WHEN hp.role = 'child' THEN to_jsonb(hp.full_name) END,
                       CASE WHEN sp.target_date IS NOT NULL THEN core.fn_ui_tpl('finance.list.detail.goal_date',
                                jsonb_build_object('date', core.fn_ui_date(sp.target_date))) END,
                       CASE WHEN ol.l IS NOT NULL THEN core.fn_ui_tpl('finance.list.detail.goal_rate',
                                jsonb_build_object('amount', ol.l -> 'params' -> 'amount', 'rhythm', ol.l -> 'params' -> 'rhythm')) END),
                   'flag', NULL,
                   'progress', CASE WHEN pg.pct IS NOT NULL THEN jsonb_build_object('pct', pg.pct) END,
                   'kid', COALESCE(hp.role = 'child', false)) AS r
          FROM src sp
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = sp.beneficiary_person_id
          LEFT JOIN LATERAL (SELECT finance.fn_app_order_line(finance.fn_recurring_current(sp.recurring_payment_id, current_date)) AS l) ol ON true
          CROSS JOIN LATERAL (SELECT finance.fn_goal_progress_pct(sp.id) AS pct) pg
    )
    SELECT count(*), count(*) FILTER (WHERE kind <> 'goal'), sum(current_amount) FILTER (WHERE NOT kid),
           bool_or(has_fx_gap) FILTER (WHERE NOT kid),
           jsonb_agg(r ORDER BY kind DESC, lower(name)) FILTER (WHERE NOT kid AND kind <> 'goal'),
           jsonb_agg(r ORDER BY lower(name)) FILTER (WHERE NOT kid AND kind = 'goal'),
           jsonb_agg(r ORDER BY lower(name)) FILTER (WHERE kid)
      INTO v_n, v_n_res, v_sum, v_gap, v_res, v_goal, v_kids FROM rws;

    -- Kopfzeile nennt Ruecklagen und Sparziele getrennt (wie die Gruppen); Kinder-Ziele zaehlen bei ihrer Art.
    RETURN core.fn_list_card_result(v_n, '{}'::jsonb, core.fn_ui_tpl('finance.list.title.goals'),
        CASE WHEN v_n_res > 0 AND v_n > v_n_res THEN core.fn_ui_tpl('core.list.pair', jsonb_build_object(
                     'a', core.fn_list_count('finance.list.count.reserve_one', 'finance.list.count.reserve_other', v_n_res),
                     'b', core.fn_list_count('finance.list.count.goal_one', 'finance.list.count.goal_other', v_n - v_n_res)))
             WHEN v_n_res > 0 THEN core.fn_list_count('finance.list.count.reserve_one', 'finance.list.count.reserve_other', v_n_res)
             WHEN v_n > 0 THEN core.fn_list_count('finance.list.count.goal_one', 'finance.list.count.goal_other', v_n) END,
        CASE WHEN v_sum IS NOT NULL AND NOT COALESCE(v_gap, false)
             THEN core.fn_ui_tpl('finance.list.note.saved', jsonb_build_object('sum', core.fn_ui_money(v_sum, 'EUR'))) END,
        ARRAY[core.fn_list_group('reserves', core.fn_ui_tpl('finance.list.group.reserves'), v_res),
              core.fn_list_group('goals', core.fn_ui_tpl('finance.list.group.goals'), v_goal),
              core.fn_list_group('kids', core.fn_ui_tpl('core.list.group_kids'), v_kids, NULL, NULL, true)],
        CASE WHEN v_sum IS NOT NULL AND NOT COALESCE(v_gap, false) THEN core.fn_ui_money(v_sum, 'EUR') END,
        core.fn_ui_tpl('finance.list.sum_note.saved'));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_list_card_goals(jsonb) FROM public;
-- EXECUTE an finance_rw: core.fn_provision_package_roles (Bulk); finance_ro/core_ro bekommen ihn nicht (DEFINER).
