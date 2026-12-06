-- ============================================================
-- finance.fn_list_card_subscriptions(p jsonb) (READ) — Liste „Abos und Gebuehren“ im Chat (Listen-Karte v1, §3.13)
--   Handler der Registry chat_lists (Schluessel subscriptions). Bestand, Einordnung und Jahreswerte allein aus
--   finance.fn_subscription_overview (dieselbe Adresse wie die Karte nach dem einmaligen Angebot).
--   Gruppen abo · fee, je Summe = Jahreswert der Gruppe in EUR („im Jahr“; Zeilen ohne Kurs zaehlen nicht mit, ganz ohne Kurs
--   keine Summe statt 0).
--   Zeile: 💸 (Gebuehren laut Kontoauszug 🧾 — finance.fn_list_symbol), Betrag je Ausfuehrung in Kontowaehrung (Gebuehren laut
--   Kontoauszug: Summe des Zeitraums), Zusatz = Takt,
--   Einzelheit = Konto; Zeile ohne Kurs mit Hinweis „nicht umgerechnet“.
--   Kopf = Anzahl („3 Abos und 2 Gebuehren“), Summe = total_year mit „zusammen im Jahr“ (ohne n Zahlungen in Fremdwaehrung);
--   hat der Haushalt Kinder-Konten, steht „(ohne Kinder)“ dahinter (die Uebersicht laesst sie aus, keine Kinder-Gruppe).
--   Sichtbarkeit: nur owner/partner, sonst forbidden. SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC.
--   p: {person_id} (Pflicht)
--   RUECKGABE: Listen-Karte v1 (gaps leer) | {ok:false, code: forbidden|bad_request}
--   Tests: tests/db/finance/test_fn_list_card_subscriptions.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_list_card_subscriptions(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, finance, core, pg_temp
AS $$
DECLARE
    v_ov     jsonb;
    v_na     int;
    v_nf     int;
    v_gap    int;
    v_note   jsonb;
    v_groups jsonb[] := ARRAY[]::jsonb[];
    v_win    jsonb;
    g        record;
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

    v_ov  := finance.fn_subscription_overview();
    v_na  := (v_ov->>'abo_count')::int;
    v_nf  := (v_ov->>'fee_count')::int;
    v_gap := (v_ov->>'fx_gap')::int;
    v_win := core.fn_ui_num((v_ov->>'window_months')::int);

    FOR g IN SELECT * FROM (VALUES ('abo', 'abos', 'finance.subscriptions.group_abos', 1),
                                   ('fee', 'fees', 'finance.subscriptions.group_fees', 2)) AS x(k, arr, label_key, ord)
              ORDER BY ord LOOP
        v_groups := v_groups || core.fn_list_group(g.k, core.fn_ui_tpl(g.label_key),
            (SELECT jsonb_agg(jsonb_build_object(
                        'symbol', CASE WHEN e->>'kind' = 'fee_booked' THEN finance.fn_list_symbol('transaction', 'fee')
                                       ELSE finance.fn_list_symbol('recurring', 'expense') END,
                        'name', CASE WHEN e->>'kind' = 'fee_booked' THEN core.fn_ui_tpl('finance.subscriptions.fee_booked_name')
                                     ELSE to_jsonb(e->>'name') END,
                        'value', core.fn_ui_money((e->>'amount')::numeric, e->>'currency'),
                        'note', CASE WHEN e->>'per' = 'window'
                                     THEN core.fn_ui_tpl('finance.subscriptions.per_window', jsonb_build_object('n', v_win))
                                     ELSE core.fn_ui_tpl(finance.fn_price_up_per_key(e->>'per')) END,
                        'detail', to_jsonb(e->>'account_label'),
                        'flag', CASE WHEN (e->>'fx_gap')::boolean
                                     THEN jsonb_build_object('text', core.fn_ui_tpl('finance.subscriptions.flag_fx'), 'tone', 'warn') END,
                        'kid', false) ORDER BY i)
               FROM jsonb_array_elements(v_ov->g.arr) WITH ORDINALITY AS y(e, i)),
            CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_ov->g.arr) e WHERE e->>'annual_eur' IS NOT NULL)
                 THEN core.fn_ui_money((v_ov->>(g.k || '_year'))::numeric, 'EUR') END,
            core.fn_ui_tpl('finance.subscriptions.sum_note_year'));
    END LOOP;

    v_note := CASE WHEN v_gap > 0 THEN core.fn_list_count('finance.subscriptions.pic_note_fx_one', 'finance.subscriptions.pic_note_fx_other', v_gap)
                   ELSE core.fn_ui_tpl('finance.subscriptions.pic_note') END;
    IF (v_ov->>'kids_excluded')::boolean THEN
        v_note := core.fn_ui_tpl('core.list.without_kids', jsonb_build_object('note', v_note));
    END IF;

    RETURN core.fn_list_card_result((v_ov->>'count')::int, '{}'::jsonb,
        core.fn_ui_tpl(CASE WHEN v_nf > 0 THEN 'finance.subscriptions.pic_title_fees' ELSE 'finance.subscriptions.pic_title' END),
        CASE WHEN v_na > 0 AND v_nf > 0
             THEN core.fn_ui_tpl('finance.subscriptions.count_both', jsonb_build_object(
                      'abos', core.fn_list_count('finance.subscriptions.count_abo_one', 'finance.subscriptions.count_abo_other', v_na),
                      'fees', core.fn_list_count('finance.subscriptions.count_fee_one', 'finance.subscriptions.count_fee_other', v_nf)))
             WHEN v_nf > 0 THEN core.fn_list_count('finance.subscriptions.count_fee_one', 'finance.subscriptions.count_fee_other', v_nf)
             WHEN v_na > 0 THEN core.fn_list_count('finance.subscriptions.count_abo_one', 'finance.subscriptions.count_abo_other', v_na) END,
        NULL,
        v_groups,
        CASE WHEN (v_ov->>'count')::int > (v_ov->>'fx_gap')::int THEN core.fn_ui_money((v_ov->>'total_year')::numeric, 'EUR') END,
        v_note);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_list_card_subscriptions(jsonb) FROM public;
-- EXECUTE an finance_rw: core.fn_provision_package_roles (Bulk); finance_ro/core_ro bekommen ihn nicht (DEFINER).
