-- ============================================================
-- finance.fn_loan_runoff_message (READ, STABLE) -- die Nachricht „Kredit bald abbezahlt“ als fertiger Text
--   Die eine Adresse fuer den Wortlaut: finance.fn_open_items_news haengt ihn an die Sache der Morgen-Nachricht, der
--   Knopf „Als Text zeigen“ des Bilds holt ihn spaeter frisch. Zahlen aus fn_loan_runoff, Texte aus dem Katalog
--   (finance.dialog.loan_end_*) ueber core.fn_ui_text in p.lang; das LLM rechnet nichts. Der Kredit steht mit dem Zeichen
--   seines Kreditkontos (wie finance.loan_overview.label).
--   Aufbau: Volltilgung = Satz bald abbezahlt, offene Raten mit Datum der letzten (Betrag nur, wenn sie deutlich kleiner
--   ist), Kaestchen-Reihe (nur wenn fn_loan_runoff eine liefert), Rate faellt weg ab Monat; groessere letzte Rate =
--   Satz bald abbezahlt mit Betrag, Geld-Zeile (reicht / fehlt / alles verplant; entfaellt ohne Kurs), Rate faellt weg.
--   Knopf: Wohin mit dem Geld? (Volltilgung, oder das Geld fuer die groessere letzte Rate reicht), sonst Letzte Rate planen.
--   Eingabe p: {loan_id (Pflicht), lang (Pflicht, core.ui_languages-Code), on (Stichtag, Default heute; auch relativ,
--   aufgeloest ueber core.fn_resolve_input_dates, unlesbar -> {ok:false, code:'invalid_date'})}.
--   Rueckgabe: {ok:true, text, ask_key, ask_label, ask_data ('plan:ask:finance:loan_end:<id>'), off_label,
--   buttons (zwei Reihen [{text, data}]: Berater-Knopf, Abschalt-Knopf 'cron_off:remind_loan_end'; fuer Antworten, die
--   die Knoepfe als Struktur senden), note_msg (Katalog-Struktur fuer agent.fn_note_proactive_turn; Name/Kreditgeber
--   leer, wenn agent.fn_note_text_ok sie ablehnt)} | {ok:false, reason:'not_found'} (Kredit unbekannt) | {ok:false,
--   reason:'not_ending'} (kein absehbares Ende mehr, z. B. abbezahlt oder pausiert).
--   plpgsql: ruft weitere R__-fns (fn_loan_runoff, core.fn_ui_text).
--   Familie: fn_loan_runoff_picture(p, dieselbe Eingabe) = dieselben Zahlen als Bild einer fertigen Nachricht {template 'progress', lang, data,
--   caption, buttons} (Form ReadyMessage, provisioning/kern/src/ready.ts); NULL, wo es keinen Text gibt. Monat je Feld nur, wenn fn_loan_runoff je Feld ein Datum
--   liefert; ob das Geld reicht, nur bei bekanntem Kurs (free_eur), die Marke nur bei fehlendem Geld.
--   Tests: tests/db/finance/test_fn_loan_runoff_message.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_runoff_message(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_id    int := (p->>'loan_id')::int;
    v_lang  text := p->>'lang';
    r       jsonb;
    v_final boolean;
    v_cur   text;
    v_lend  jsonb;
    v_date  jsonb;
    v_tpls  jsonb := '[]'::jsonb;
    v_lines text[] := '{}';
    v_t     jsonb;
    v_n     int;
    v_free  numeric;
    v_miss  numeric;
    v_key   text;
    v_note  jsonb;
    v_dates jsonb;
    v_name  jsonb;   -- Kredit mit Zeichen seines Kreditkontos (wie loan_overview.label)
BEGIN
    v_dates := core.fn_resolve_input_dates(p, ARRAY['on']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    r := finance.fn_loan_runoff(v_id, COALESCE((p->>'on')::date, core.fn_today()));
    IF r IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            CASE WHEN EXISTS (SELECT 1 FROM finance.loans WHERE id = v_id) THEN 'not_ending' ELSE 'not_found' END);
    END IF;
    v_name  := COALESCE((SELECT to_jsonb(finance.fn_account_label(la.emoji, la.account_type, l.name))
                           FROM finance.loans l JOIN finance.accounts la ON la.id = l.loan_account_id WHERE l.id = v_id), r->'name');
    v_final := r->>'end_kind' = 'final';
    v_cur   := r->>'currency';
    v_lend  := CASE WHEN r->>'lender' IS NOT NULL
                    THEN jsonb_build_object('kind', 'tpl', 'value', 'finance.dialog.loan_end_lender', 'params', jsonb_build_object('lender', r->'lender'))
                    ELSE to_jsonb(''::text) END;
    v_date  := jsonb_build_object('kind', 'date', 'value', r->'last_due');
    IF v_final THEN
        v_tpls := v_tpls || jsonb_build_object('kind', 'tpl', 'value', 'finance.dialog.loan_end_title_final', 'params', jsonb_build_object(
            'name', v_name, 'lender', v_lend, 'date', v_date,
            'amount', jsonb_build_object('kind', 'money', 'value', r->'last_amount', 'currency', v_cur)));
        IF r->>'free_eur' IS NOT NULL THEN
            v_free := (r->>'free_eur')::numeric;
            v_miss := (r->>'final_missing_eur')::numeric;
            v_key := CASE WHEN v_miss <= 0 THEN 'finance.dialog.loan_end_final_covered'
                          WHEN v_free > 0 THEN 'finance.dialog.loan_end_final_missing'
                          ELSE 'finance.dialog.loan_end_final_none' END;
            v_tpls := v_tpls || jsonb_build_object('kind', 'tpl', 'value', v_key, 'params', jsonb_build_object(
                'free', jsonb_build_object('kind', 'money', 'value', v_free, 'currency', 'EUR'),
                'missing', jsonb_build_object('kind', 'money', 'value', v_miss, 'currency', 'EUR')));
        END IF;
        v_tpls := v_tpls || jsonb_build_object('kind', 'tpl', 'value', 'finance.dialog.loan_end_free_after', 'params', jsonb_build_object(
            'amount', jsonb_build_object('kind', 'money', 'value', r->'monthly_freed', 'currency', v_cur)));
    ELSE
        v_n := (r->>'remaining')::int;
        v_tpls := v_tpls || jsonb_build_object('kind', 'tpl', 'value', 'finance.dialog.loan_end_title_full', 'params', jsonb_build_object(
            'name', v_name, 'lender', v_lend));
        v_tpls := v_tpls || jsonb_build_object('kind', 'tpl',
            'value', CASE WHEN v_n = 1 THEN 'finance.dialog.loan_end_rate_one' ELSE 'finance.dialog.loan_end_rates' END,
            'params', jsonb_build_object('count', v_n, 'date', v_date,
                'last', CASE WHEN (r->>'last_differs')::boolean
                             THEN jsonb_build_object('kind', 'tpl', 'value', 'finance.dialog.loan_end_last_amount', 'params', jsonb_build_object(
                                 'amount', jsonb_build_object('kind', 'money', 'value', r->'last_amount', 'currency', v_cur)))
                             ELSE to_jsonb(''::text) END));
        v_tpls := v_tpls || jsonb_build_object('kind', 'tpl', 'value', 'finance.dialog.loan_end_free', 'params', jsonb_build_object(
            'month', jsonb_build_object('kind', 'month', 'value', r->'free_from', 'style', 'long'),
            'amount', jsonb_build_object('kind', 'money', 'value', r->'monthly_freed', 'currency', v_cur)));
    END IF;
    FOR v_t IN SELECT e FROM jsonb_array_elements(v_tpls) e LOOP
        v_lines := v_lines || core.fn_ui_text(v_t->>'value', v_lang, v_t->'params');
    END LOOP;
    -- Kaestchen-Reihe nur bei Volltilgung, als Zusatz unter den Raten (der Satz traegt die Aussage)
    IF NOT v_final AND (r->>'fields')::int > 0 THEN
        v_lines := v_lines[1:2] || (repeat('🟩', (r->>'filled')::int) || repeat('⬜', (r->>'fields')::int - (r->>'filled')::int)) || v_lines[3:];
    END IF;
    v_key := CASE WHEN v_final AND NOT (r->>'free_eur' IS NOT NULL AND (r->>'final_missing_eur')::numeric <= 0)
                  THEN 'finance.dialog.loan_end_btn_final' ELSE 'finance.dialog.loan_end_btn_full' END;
    -- Gedaechtnis: agent.fn_note_proactive_turn verwirft den ganzen Eintrag, wenn ein String die Merker-Regel verletzt
    IF NOT agent.fn_note_text_ok(COALESCE(r->>'name', '')) OR NOT agent.fn_note_text_ok(COALESCE(r->>'lender', '')) THEN
        SELECT jsonb_agg(CASE WHEN e->'params' ? 'name'
                              THEN jsonb_set(jsonb_set(e, '{params,name}', to_jsonb(''::text)), '{params,lender}', to_jsonb(''::text))
                              ELSE e END)
          INTO v_note FROM jsonb_array_elements(v_tpls) e;
    ELSE
        v_note := v_tpls;
    END IF;
    RETURN jsonb_build_object('ok', true, 'text', array_to_string(v_lines, E'\n'),
        'ask_key', v_key, 'ask_label', core.fn_ui_text(v_key, v_lang), 'ask_data', 'plan:ask:finance:loan_end:' || v_id,
        'off_label', core.fn_ui_text('core.reminders.btn_off', v_lang),
        'buttons', jsonb_build_array(
            jsonb_build_array(jsonb_build_object('text', core.fn_ui_text(v_key, v_lang), 'data', 'plan:ask:finance:loan_end:' || v_id)),
            jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.reminders.btn_off', v_lang), 'data', 'cron_off:remind_loan_end'))),
        'note_msg', v_note);
END $$;

CREATE OR REPLACE FUNCTION finance.fn_loan_runoff_picture(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_lang  text := p->>'lang';
    v_m     jsonb := finance.fn_loan_runoff_message(p);
    v_on    date;
    r       jsonb;
    v_final boolean;
    v_known boolean;   -- Kurs da, also ist bekannt, ob das Geld reicht
    v_miss  jsonb;
    v_short boolean;
    v_n     int;
    v_par   jsonb;
    v_data  jsonb;
BEGIN
    IF NOT COALESCE((v_m->>'ok')::boolean, false) THEN
        RETURN NULL;
    END IF;
    v_on    := COALESCE((core.fn_resolve_input_dates(p, ARRAY['on'])->'p'->>'on')::date, core.fn_today());
    r       := finance.fn_loan_runoff((p->>'loan_id')::int, v_on);
    v_final := r->>'end_kind' = 'final';
    v_known := v_final AND r->>'free_eur' IS NOT NULL;
    v_short := v_known AND (r->>'final_missing_eur')::numeric > 0;
    v_miss  := core.fn_ui_money((r->>'final_missing_eur')::numeric, 'EUR');
    v_n     := (r->>'remaining')::int;
    v_par   := jsonb_build_object('name', COALESCE(r->'account_label', r->'name'),
        'lender', CASE WHEN r->>'lender' IS NOT NULL THEN core.fn_ui_tpl('finance.dialog.loan_end_lender', jsonb_build_object('lender', r->'lender')) ELSE to_jsonb(''::text) END,
        'month', jsonb_build_object('kind', 'month', 'value', r->'free_from', 'style', 'long'),
        'date', core.fn_ui_date((r->>'last_due')::date), 'count', v_n, 'missing', v_miss,
        'amount', core.fn_ui_money(CASE WHEN v_final THEN r->>'last_amount' ELSE r->>'monthly_freed' END::numeric, r->>'currency'));
    v_data := jsonb_build_object(
        'title', core.fn_ui_tpl('finance.dialog.loan_end_pic_title', v_par),
        'headline', core.fn_ui_money((r->>'monthly_freed')::numeric, r->>'currency'),
        'headline_note', core.fn_ui_tpl('finance.dialog.loan_end_pic_more', v_par),
        'cells', COALESCE((r->>'fields')::int, 0), 'filled', COALESCE((r->>'filled')::int, 0),
        'cell_labels', CASE WHEN jsonb_typeof(r->'field_dates') = 'array' AND jsonb_array_length(r->'field_dates') = (r->>'fields')::int THEN
            (SELECT jsonb_agg(core.fn_ui_tpl((ARRAY['core.fmt.month_short_1', 'core.fmt.month_short_2', 'core.fmt.month_short_3', 'core.fmt.month_short_4',
                        'core.fmt.month_short_5', 'core.fmt.month_short_6', 'core.fmt.month_short_7', 'core.fmt.month_short_8', 'core.fmt.month_short_9',
                        'core.fmt.month_short_10', 'core.fmt.month_short_11', 'core.fmt.month_short_12'])[extract(month FROM d::date)::int]) ORDER BY o)
               FROM jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY x(d, o)) END,
        'bar_note', core.fn_ui_tpl(CASE WHEN v_final AND v_n = 1 THEN 'finance.dialog.loan_end_pic_rate_one_short' WHEN v_final THEN 'finance.dialog.loan_end_pic_rates_short'
                                        WHEN v_n = 1 THEN 'finance.dialog.loan_end_pic_rate_one' ELSE 'finance.dialog.loan_end_pic_rates' END, v_par),
        'rows', CASE WHEN v_final THEN jsonb_build_array(jsonb_build_object('symbol', '💶', 'name', core.fn_ui_tpl('finance.dialog.loan_end_pic_final', v_par),
                    'value', v_par->'amount',
                    'detail', CASE WHEN v_short THEN core.fn_ui_tpl('finance.dialog.loan_end_pic_missing', v_par)
                                   WHEN v_known THEN core.fn_ui_tpl('finance.dialog.loan_end_pic_covered') ELSE to_jsonb(''::text) END,
                    'flag', CASE WHEN v_short THEN jsonb_build_object('text', core.fn_ui_tpl('finance.dialog.loan_end_pic_flag_missing'), 'tone', 'alert') END))
                ELSE '[]'::jsonb END,
        'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(v_on))));
    RETURN jsonb_build_object('template', 'progress', 'lang', v_lang, 'data', core.fn_ui_render_values(v_data, v_lang),
        'caption', core.fn_ui_render_values(core.fn_ui_tpl(CASE WHEN NOT v_final THEN 'finance.dialog.loan_end_cap_full'
                                                                WHEN NOT v_known THEN 'finance.dialog.loan_end_cap_final'
                                                                WHEN v_short THEN 'finance.dialog.loan_end_cap_final_missing'
                                                                ELSE 'finance.dialog.loan_end_cap_final_covered' END, v_par), v_lang),
        'buttons', jsonb_build_array(v_m->'buttons'->0,
            jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.list.show_text', v_lang), 'data', 'loan:text:' || (p->>'loan_id'))),
            v_m->'buttons'->1));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_loan_runoff_picture(jsonb) FROM public;
