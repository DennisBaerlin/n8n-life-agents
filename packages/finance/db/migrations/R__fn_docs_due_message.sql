-- ============================================================
-- fn_docs_due_message (READ, STABLE) -- Inhalt der Erinnerungen Monats-Check und Renten-Check (Bild und Text)
--   Die eine Adresse fuer beide Fassungen: Cron (Bild-Karte, Ersatz-Text) und Knopf „Als Text zeigen“
--   (finance.fn_handle_docs_text_cb) lesen dieselbe Struktur. Keine fertigen Texte: Text-Verweise (core.fn_ui_tpl) mit
--   typisierten Werten; der Cron rendert sie per uiRender in der Owner-Sprache, der Handler per core.fn_ui_render_values.
--   Faelligkeit kommt allein aus finance.fn_statements_due bzw. finance.fn_pension_statements_due (keine eigene Regel).
--   Eingabe p: kind ('statements' | 'pensions', Pflicht), today (opt, date; Default core.fn_today, nur Konten).
--   Rueckgabe {ok:true, kind, count, rows:[{id, symbol, name, detail:[tpl|Text], probe_details:[[tpl|Text]], file_export,
--     label (nur pensions: Name samt Person, fuer den Satz unter dem Bild)}],
--     title, head, note, cap (tpl, je nach count und Art), head_part_key, cap_part_keys {pdf, file, mixed},
--     text:[[tpl]] (Text-Fassung: Bloecke, Zeilen je Block mit Zeilenumbruch, Bloecke mit Leerzeile verbinden),
--     off_key (cron_enable-Schluessel), text_data (callback_data des Knopfs „Als Text zeigen“)}
--   | {ok:false, reason:'bad_kind'}.
--   name ohne Zeichen (das Zeichen steht in symbol; ein Kontoname, der selbst mit einem Listen-Zeichen beginnt, verliert es);
--   Renten tragen die Person in der grauen Zeile (bleibt bei langem Namen sichtbar). file_export nur bei Konten.
--   probe_details = die Unterzeilen, die der Eintrag beim spaeteren Austausch zeigen kann: [offen (= detail), erledigt
--   (Datum gesetzt)]; die Hoehen-Probe beim Senden malt je Zeile die laengere.
--   STABLE, INVOKER (laeuft unter finance_ro im Cron und unter der Host-Verbindung im Handler). plpgsql: ruft alphabetisch
--   spaetere R__-fns (late-bound).
--   Tests: tests/db/finance/test_fn_docs_due_message.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_docs_due_message(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_kind  text := COALESCE(p->>'kind', '');
    v_today date := COALESCE(NULLIF(p->>'today', '')::date, core.fn_today());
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
                   COALESCE((e->>'file_export')::boolean, false) AS file_export, a.name, a.emoji, a.account_type, o
              FROM jsonb_array_elements(v_due->'accounts') WITH ORDINALITY x(e, o)
              JOIN finance.accounts a ON a.id = (e->>'account_id')::int
             ORDER BY o
        LOOP
            v_rows := v_rows || jsonb_build_object(
                'id', r.id,
                'symbol', finance.fn_account_emoji(r.emoji, r.account_type),
                'name', COALESCE(finance.fn_account_name_without_emoji(r.name), r.name),
                'file_export', r.file_export,
                'detail', CASE WHEN r.covered IS NULL
                               THEN jsonb_build_array(core.fn_ui_tpl('finance.dialog.monthly_check_pic_never'))
                               ELSE jsonb_build_array(core.fn_ui_tpl('finance.dialog.monthly_check_pic_until',
                                        jsonb_build_object('date', core.fn_ui_date(r.covered)))) END,
                -- vorerst nur die erledigte Fassung; die offene (= detail) setzt der Block nach der Schleife davor
                'probe_details', jsonb_build_array(jsonb_build_array(core.fn_ui_tpl('finance.dialog.monthly_check_pic_until',
                                        jsonb_build_object('date', core.fn_ui_date(v_cut))))));
            v_lines := v_lines || core.fn_ui_tpl(
                CASE WHEN r.file_export THEN 'finance.dialog.monthly_check_line_file' ELSE 'finance.dialog.monthly_check_line' END,
                jsonb_build_object('name', r.label, 'date', CASE WHEN r.covered IS NULL
                    THEN core.fn_ui_tpl('finance.dialog.monthly_check_never') ELSE core.fn_ui_date(r.covered) END));
        END LOOP;
        v_n := jsonb_array_length(v_rows);
        v_pdf := EXISTS (SELECT 1 FROM jsonb_array_elements(v_rows) x WHERE NOT (x->>'file_export')::boolean);
        v_file := EXISTS (SELECT 1 FROM jsonb_array_elements(v_rows) x WHERE (x->>'file_export')::boolean);
        v_art := CASE WHEN v_pdf AND v_file THEN '_mixed' WHEN v_file THEN '_file' ELSE '' END;
        -- Bei gemischten Konten nennt die Zeile des Datei-Kontos ihren Schritt; sind alle Datei-Konten, sagt es der Kopf.
        IF v_pdf AND v_file THEN
            v_rows := (SELECT jsonb_agg(CASE WHEN (x->>'file_export')::boolean
                                             THEN jsonb_set(x, '{detail}', jsonb_build_array(core.fn_ui_tpl('finance.dialog.monthly_check_pic_file')) || (x->'detail'))
                                             ELSE x END ORDER BY o)
                         FROM jsonb_array_elements(v_rows) WITH ORDINALITY y(x, o));
        END IF;
        IF v_n > 0 THEN
            v_rows := (SELECT jsonb_agg(jsonb_set(x, '{probe_details}', jsonb_build_array(x->'detail') || (x->'probe_details')) ORDER BY o)
                         FROM jsonb_array_elements(v_rows) WITH ORDINALITY y(x, o));
        END IF;
        v_one := CASE WHEN v_n = 1 THEN v_rows->0 END;
        RETURN jsonb_build_object('ok', true, 'kind', v_kind, 'count', v_n, 'rows', v_rows,
            'title', core.fn_ui_tpl('finance.dialog.monthly_check_pic_title'),
            'head', CASE WHEN v_n = 1 THEN core.fn_ui_tpl('finance.dialog.monthly_check_pic_head_one')
                         ELSE core.fn_ui_tpl('finance.dialog.monthly_check_pic_head', jsonb_build_object('n', v_n)) END,
            'note', core.fn_ui_tpl(CASE WHEN v_n = 1 AND v_file THEN 'finance.dialog.monthly_check_pic_note_one_file'
                                        WHEN v_n = 1 THEN 'finance.dialog.monthly_check_pic_note_one'
                                        WHEN v_art = '_file' THEN 'finance.dialog.monthly_check_pic_note_file'
                                        WHEN v_art = '_mixed' THEN 'finance.dialog.monthly_check_pic_note_mixed'
                                        ELSE 'finance.dialog.monthly_check_pic_note' END),
            'cap', CASE WHEN v_n = 1 AND v_file THEN core.fn_ui_tpl('finance.dialog.monthly_check_cap_one_file', jsonb_build_object('name', v_one->>'name'))
                        WHEN v_n = 1 THEN core.fn_ui_tpl('finance.dialog.monthly_check_cap_one', jsonb_build_object('name', v_one->>'name'))
                        WHEN v_art = '_file' THEN core.fn_ui_tpl('finance.dialog.monthly_check_cap_file', jsonb_build_object('n', v_n))
                        WHEN v_art = '_mixed' THEN core.fn_ui_tpl('finance.dialog.monthly_check_cap_mixed', jsonb_build_object('n', v_n))
                        ELSE core.fn_ui_tpl('finance.dialog.monthly_check_cap', jsonb_build_object('n', v_n)) END,
            'head_part_key', 'finance.dialog.monthly_check_pic_head_part',
            'cap_part_keys', jsonb_build_object('pdf', 'finance.dialog.monthly_check_cap_part',
                                                'file', 'finance.dialog.monthly_check_cap_part_file',
                                                'mixed', 'finance.dialog.monthly_check_cap_part_mixed'),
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
                'probe_details', jsonb_build_array(
                          CASE WHEN r.pid IS NOT NULL THEN jsonb_build_array(r.owner) ELSE '[]'::jsonb END
                          || CASE WHEN r.last IS NULL THEN jsonb_build_array(core.fn_ui_tpl('finance.dialog.pension_statement_pic_never'))
                                  ELSE jsonb_build_array(core.fn_ui_tpl('finance.dialog.pension_statement_pic_last',
                                           jsonb_build_object('date', core.fn_ui_date(r.last)))) END,
                          CASE WHEN r.pid IS NOT NULL THEN jsonb_build_array(r.owner) ELSE '[]'::jsonb END
                          || jsonb_build_array(core.fn_ui_tpl('finance.dialog.pension_statement_pic_last',
                                           jsonb_build_object('date', core.fn_ui_date(v_today))))),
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
            'head_part_key', 'finance.dialog.pension_statement_pic_head_part',
            'cap_part_keys', jsonb_build_object('pdf', 'finance.dialog.pension_statement_cap_part',
                                                'file', 'finance.dialog.pension_statement_cap_part',
                                                'mixed', 'finance.dialog.pension_statement_cap_part'),
            'text', jsonb_build_array(jsonb_build_array(core.fn_ui_tpl('finance.dialog.pension_statement_intro')), v_lines,
                                      jsonb_build_array(core.fn_ui_tpl('finance.dialog.pension_statement_howto'))),
            'off_key', 'remind_pension_statement', 'text_data', 'docs:text:pensions');
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', 'bad_kind');
END;
$$;
