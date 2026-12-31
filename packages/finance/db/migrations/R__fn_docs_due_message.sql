-- ============================================================
-- fn_docs_due_message (READ, STABLE) -- Inhalt der Erinnerungen Monats-Check und Renten-Check (Bild und Text)
--   Die eine Adresse fuer beide Fassungen: das Bild (finance.fn_docs_due_picture, unten) und der Text, auch hinter dem Knopf „Als Text
--   zeigen“ (finance.fn_handle_docs_text_cb). Keine fertigen Texte: Text-Verweise (core.fn_ui_tpl) mit typisierten Werten; beide rendern
--   sie per core.fn_ui_render_values.
--   Faelligkeit kommt allein aus finance.fn_statements_due bzw. finance.fn_pension_statements_due (keine eigene Regel).
--   Eingabe p: kind ('statements' | 'pensions', Pflicht); p_today (opt, Stichtag fuer fn_statements_due, Default core.fn_today,
--   nur Konten). Der Stichtag ist ein typisierter Parameter, kein jsonb-Schluessel: ihn setzt nie ein Tool-Payload.
--   Rueckgabe {ok:true, kind, count, rows:[{id, symbol, name, detail:[tpl|Text], file_export,
--     label (nur pensions: Name samt Person, fuer den Satz unter dem Bild)}],
--     title, head, note, cap (tpl; head und cap je nach count, cap bei Konten zusaetzlich je nach Art; note
--     bei Konten immer gleich, bei Renten je nach count),
--     text:[[tpl]] (Text-Fassung: Bloecke, Zeilen je Block mit Zeilenumbruch, Bloecke mit Leerzeile verbinden),
--     off_key (cron_enable-Schluessel), text_data (callback_data des Knopfs „Als Text zeigen“)}
--   | {ok:false, reason:'bad_kind'}.
--   Konten: detail = was zu schicken ist, aus finance.fn_statement_request (Zeitraum rechnet die fn); die Notiz (note) bittet darum.
--   name ohne Zeichen (das Zeichen steht in symbol; ein Kontoname, der selbst mit einem Listen-Zeichen beginnt, verliert es);
--   Renten tragen die Person in der grauen Zeile (bleibt bei langem Namen sichtbar). file_export nur bei Konten.
--   STABLE, INVOKER (laeuft unter finance_ro im Cron und unter der Host-Verbindung im Handler). plpgsql: ruft alphabetisch
--   spaetere R__-fns (late-bound).
--   Familie: fn_docs_due_picture({kind, lang}) = dieselben Zeilen als Bild einer fertigen Nachricht {template, lang, data, caption, buttons}
--   (Form ReadyMessage, provisioning/kern/src/ready.ts): ein Eintrag Vorlage progress, bis cards.list_max_rows Eintraege Vorlage list; nichts faellig, mehr Eintraege
--   oder unbekannte Art -> NULL (die Nachricht kommt als Text).
--   Tests: tests/db/finance/test_fn_docs_due_message.sql
-- ============================================================
-- DROP vor CREATE: eine verbliebene Ein-Argument-Form machte Aufrufe mit nur p mehrdeutig.
DROP FUNCTION IF EXISTS finance.fn_docs_due_message(jsonb);
CREATE OR REPLACE FUNCTION finance.fn_docs_due_message(p jsonb, p_today date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_kind  text := COALESCE(p->>'kind', '');
    v_today date := COALESCE(p_today, core.fn_today());
    v_due   jsonb;
    v_cut   date;
    v_rows  jsonb := '[]'::jsonb;
    v_lines jsonb := '[]'::jsonb;
    v_n     int;
    v_pdf   boolean;
    v_file  boolean;
    v_art   text;
    v_one   jsonb;
    r       record;
BEGIN
    IF v_kind = 'statements' THEN
        v_due := finance.fn_statements_due(v_today);
        v_cut := (v_due->>'cut_date')::date;
        FOR r IN
            SELECT (e->>'account_id')::int AS id, e->>'label' AS label, NULLIF(e->>'covered_until', '')::date AS covered,
                   COALESCE((e->>'file_export')::boolean, false) AS file_export,
                   COALESCE((e->>'own_cycle')::boolean, false) AS own_cycle, a.name, a.emoji, a.account_type, o
              FROM jsonb_array_elements(v_due->'accounts') WITH ORDINALITY x(e, o)
              JOIN finance.accounts a ON a.id = (e->>'account_id')::int
             ORDER BY o
        LOOP
            v_rows := v_rows || jsonb_build_object(
                'id', r.id,
                'symbol', finance.fn_account_emoji(r.emoji, r.account_type),
                'name', COALESCE(finance.fn_account_name_without_emoji(r.name), r.name),
                'file_export', r.file_export,
                'detail', jsonb_build_array(finance.fn_statement_request(r.covered, v_cut, r.file_export, r.own_cycle)));
            v_lines := v_lines || core.fn_ui_tpl(
                CASE WHEN r.file_export THEN 'finance.dialog.monthly_check_line_file' ELSE 'finance.dialog.monthly_check_line' END,
                jsonb_build_object('name', r.label, 'date', CASE WHEN r.covered IS NULL
                    THEN core.fn_ui_tpl('finance.dialog.monthly_check_never') ELSE core.fn_ui_date(r.covered) END));
        END LOOP;
        v_n := jsonb_array_length(v_rows);
        v_pdf := EXISTS (SELECT 1 FROM jsonb_array_elements(v_rows) x WHERE NOT (x->>'file_export')::boolean);
        v_file := EXISTS (SELECT 1 FROM jsonb_array_elements(v_rows) x WHERE (x->>'file_export')::boolean);
        v_art := CASE WHEN v_pdf AND v_file THEN '_mixed' WHEN v_file THEN '_file' ELSE '' END;
        v_one := CASE WHEN v_n = 1 THEN v_rows->0 END;
        RETURN jsonb_build_object('ok', true, 'kind', v_kind, 'count', v_n, 'rows', v_rows,
            'title', core.fn_ui_tpl('finance.dialog.monthly_check_pic_title'),
            'head', CASE WHEN v_n = 1 THEN core.fn_ui_tpl('finance.dialog.monthly_check_pic_head_one')
                         ELSE core.fn_ui_tpl('finance.dialog.monthly_check_pic_head', jsonb_build_object('n', v_n)) END,
            'note', core.fn_ui_tpl('finance.dialog.monthly_check_pic_note'),
            'cap', CASE WHEN v_n = 1 AND v_file THEN core.fn_ui_tpl('finance.dialog.monthly_check_cap_one_file', jsonb_build_object('name', v_one->>'name'))
                        WHEN v_n = 1 THEN core.fn_ui_tpl('finance.dialog.monthly_check_cap_one', jsonb_build_object('name', v_one->>'name'))
                        WHEN v_art = '_file' THEN core.fn_ui_tpl('finance.dialog.monthly_check_cap_file', jsonb_build_object('n', v_n))
                        WHEN v_art = '_mixed' THEN core.fn_ui_tpl('finance.dialog.monthly_check_cap_mixed', jsonb_build_object('n', v_n))
                        ELSE core.fn_ui_tpl('finance.dialog.monthly_check_cap', jsonb_build_object('n', v_n)) END,
            -- Text-Fassung: Kopf mit Stichtag, je Konto eine Zeile, Anleitung nur bei PDF-Konten
            'text', jsonb_build_array(
                        jsonb_build_array(core.fn_ui_tpl('finance.dialog.monthly_check_intro', jsonb_build_object('date', core.fn_ui_date(v_cut)))),
                        v_lines)
                    || CASE WHEN v_pdf THEN jsonb_build_array(jsonb_build_array(core.fn_ui_tpl('finance.dialog.monthly_check_howto'))) ELSE '[]'::jsonb END,
            'off_key', 'reconcile_accounts', 'text_data', 'docs:text:statements');
    ELSIF v_kind = 'pensions' THEN
        v_due := finance.fn_pension_statements_due();
        FOR r IN
            SELECT (e->>'pension_id')::int AS id, e->>'name' AS name, e->>'owner' AS owner, e->>'owner_person_id' AS pid,
                   NULLIF(e->>'last_statement_date', '')::date AS last, e->>'pension_type' AS ptype, o
              FROM jsonb_array_elements(v_due) WITH ORDINALITY x(e, o)
             ORDER BY o
        LOOP
            v_rows := v_rows || jsonb_build_object(
                'id', r.id,
                'symbol', finance.fn_list_symbol('pension', r.ptype),
                'name', r.name,
                'file_export', false,
                'detail', CASE WHEN r.pid IS NOT NULL THEN jsonb_build_array(r.owner) ELSE '[]'::jsonb END
                          || CASE WHEN r.last IS NULL THEN jsonb_build_array(core.fn_ui_tpl('finance.dialog.pension_statement_pic_never'))
                                  ELSE jsonb_build_array(core.fn_ui_tpl('finance.dialog.pension_statement_pic_last',
                                           jsonb_build_object('date', core.fn_ui_date(r.last)))) END,
                -- im Satz unter dem Bild: Name samt Person (zwei gleichnamige gesetzliche Renten sonst nicht zu unterscheiden)
                'label', CASE WHEN r.pid IS NOT NULL THEN r.name || ' (' || r.owner || ')' ELSE r.name END);
            v_lines := v_lines || core.fn_ui_tpl('finance.dialog.pension_statement_line',
                jsonb_build_object('name', CASE WHEN r.pid IS NOT NULL THEN r.name || ' (' || r.owner || ')' ELSE r.name END,
                                   'date', CASE WHEN r.last IS NULL THEN core.fn_ui_tpl('finance.dialog.pension_statement_never')
                                                ELSE core.fn_ui_date(r.last) END));
        END LOOP;
        v_n := jsonb_array_length(v_rows);
        RETURN jsonb_build_object('ok', true, 'kind', v_kind, 'count', v_n, 'rows', v_rows,
            'title', core.fn_ui_tpl('finance.dialog.pension_statement_pic_title'),
            'head', CASE WHEN v_n = 1 THEN core.fn_ui_tpl('finance.dialog.pension_statement_pic_head_one')
                         ELSE core.fn_ui_tpl('finance.dialog.pension_statement_pic_head', jsonb_build_object('n', v_n)) END,
            'note', core.fn_ui_tpl(CASE WHEN v_n = 1 THEN 'finance.dialog.pension_statement_pic_note_one'
                                        ELSE 'finance.dialog.pension_statement_pic_note' END),
            'cap', CASE WHEN v_n = 1 THEN core.fn_ui_tpl('finance.dialog.pension_statement_cap_one', jsonb_build_object('name', v_rows->0->>'label'))
                        ELSE core.fn_ui_tpl('finance.dialog.pension_statement_cap', jsonb_build_object('n', v_n)) END,
            'text', jsonb_build_array(jsonb_build_array(core.fn_ui_tpl('finance.dialog.pension_statement_intro')), v_lines,
                                      jsonb_build_array(core.fn_ui_tpl('finance.dialog.pension_statement_howto'))),
            'off_key', 'remind_pension_statement', 'text_data', 'docs:text:pensions');
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', 'bad_kind');
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_docs_due_picture(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_m    jsonb := finance.fn_docs_due_message(jsonb_build_object('kind', p->>'kind'));
    v_lang text := p->>'lang';
    v_n    int := COALESCE((v_m->>'count')::int, 0);
    v_rows jsonb;
    v_data jsonb;
BEGIN
    IF v_n = 0 OR v_n > core.fn_config_require('core', 'cards', 'list_max_rows')::int THEN
        RETURN NULL;
    END IF;
    SELECT jsonb_agg(jsonb_build_object('symbol', e->>'symbol', 'name', e->>'name',
               'detail', (SELECT string_agg(core.fn_ui_render_values(d, v_lang) #>> '{}', ' · ' ORDER BY i)
                            FROM jsonb_array_elements(e->'detail') WITH ORDINALITY y(d, i))) ORDER BY o)
      INTO v_rows FROM jsonb_array_elements(v_m->'rows') WITH ORDINALITY x(e, o);
    v_data := jsonb_build_object('title', v_m->'title', 'headline', v_m->'head', 'headline_note', '', 'subline', v_m->'note',
                  'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(core.fn_today()))));
    RETURN jsonb_build_object('template', CASE WHEN v_n = 1 THEN 'progress' ELSE 'list' END, 'lang', v_lang,
        'data', core.fn_ui_render_values(v_data, v_lang)
                || CASE WHEN v_n = 1 THEN jsonb_build_object('cells', 0, 'filled', 0, 'rows', v_rows)
                        ELSE jsonb_build_object('groups', jsonb_build_array(jsonb_build_object('label', '', 'sum', '', 'rows', v_rows)), 'more', '') END,
        'caption', core.fn_ui_render_values(v_m->'cap', v_lang),
        'buttons', jsonb_build_array(
            jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.list.show_text', v_lang), 'data', v_m->>'text_data')),
            jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.reminders.btn_off', v_lang),
                'data', CASE p->>'kind' WHEN 'statements' THEN 'cron_off:reconcile_accounts' ELSE 'cron_off:remind_pension_statement' END))));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_docs_due_picture(jsonb) FROM public;

-- finance.fn_docs_due_reply(kind, chat_id, lang) (READ) -- die Nachricht zu Auszuegen bzw. Renten als {reply: Text und Knoepfe, picture: dasselbe als Bild}.
CREATE OR REPLACE FUNCTION finance.fn_docs_due_reply(p_kind text, p_chat text, p_lang text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN jsonb_build_object('reply', finance.fn_handle_docs_text_cb(jsonb_build_object('data', 'docs:text:' || p_kind, 'chat_id', p_chat, 'chat_type', 'private'))->'reply'
        || jsonb_build_object('picture', finance.fn_docs_due_picture(jsonb_build_object('kind', p_kind, 'lang', p_lang))));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_docs_due_reply(text, text, text) FROM public;
