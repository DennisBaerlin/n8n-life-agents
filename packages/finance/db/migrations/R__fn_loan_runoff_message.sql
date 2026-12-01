-- ============================================================
-- finance.fn_loan_runoff_message (READ, STABLE) -- die Nachricht „Kredit bald abbezahlt“ als fertiger Text
--   Die eine Adresse fuer den Wortlaut: der Cron agent.finance.cron_remind_loan_end sendet ihn, der Knopf
--   „Als Text zeigen“ der Bildkarte holt ihn spaeter frisch. Zahlen aus fn_loan_runoff, Texte aus dem Katalog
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
