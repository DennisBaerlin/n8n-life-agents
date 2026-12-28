-- ============================================================
-- estate.fn_open_items(p) (READ, STABLE) — faellige Aufgaben eines Todes- oder Vorsorgefalls (Quelle fuer core.fn_open_items)
--   Ein Eintrag case_tasks fuer alle faelligen Aufgaben (estate.fn_case_tasks_due) der Faelle, deren Empfaenger die Person ist
--   (estate.fn_case_recipient); ohne erreichbaren Empfaenger bekommt sie der Owner, wie beim Fristen-Reminder. Rot, sobald eine Aufgabe
--   ueberfaellig oder kritisch ist, sonst Gelb. Kein Schalter: der Fristen-Reminder ist Pflicht.
--   Nur auf Nachfrage (p.news, fuer die Morgen-Nachricht): care:<JJJJMMTT>, die Vorsorge-Hinweise dieses Tages, soweit sie noch gelten
--   (core.fn_advisor_hint_open, nur Owner, Schalter review_register).
--   p: {person_id, chat_id, role, prompts, reply_for, news}. reply (Wortlaut und est:-Knoepfe des Reminders, dringendste Aufgabe zuerst) nur
--   bei reply_for = case_tasks.
--   RUECKGABE: jsonb-Array in der Form von core.fn_open_items. INVOKER unter der Host-Credential.
--   Tests: tests/db/estate/test_fn_open_items.sql
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_open_items(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_lang  text := agent.fn_person_lang(p->>'person_id')->>'lang';
    v_today date := CURRENT_DATE;
    v_n     int;
    v_red   boolean;
    v_top   bigint;
    v_lines text;
    v_it    jsonb;
    v_out   jsonb := '[]'::jsonb;
    v_care  jsonb;
    v_key   text  := jsonb_path_query_first(p->'news', '$[*] ? (@ like_regex "^care:[0-9]{8}$")') #>> '{}';
BEGIN
    IF v_key IS NOT NULL AND p->>'role' = 'owner' AND core.fn_reminder_allowed('review_register', p->>'person_id') THEN
        v_care := core.fn_advisor_hint_open('estate', split_part(v_key, ':', 2), CASE WHEN p->>'reply_for' = v_key THEN v_lang END);
    END IF;
    IF v_care IS NOT NULL THEN
        -- nur fehlende Dokumente: ihre Zahl; sonst der allgemeine Satz
        SELECT CASE WHEN bool_and(a->>'kind' = 'directive_gap') THEN sum((a->>'value')::int) END INTO v_n FROM jsonb_array_elements(v_care->'alerts') a;
        v_it := jsonb_build_object('key', v_key, 'state', 'warn', 'icon', 'info', 'emoji', '🗂️', 'name', core.fn_ui_tpl('estate.open.care_name'),
            'text', CASE WHEN v_n IS NULL THEN core.fn_ui_tpl('estate.open.care_other') WHEN v_n = 1 THEN core.fn_ui_tpl('estate.open.care_doc')
                         ELSE core.fn_ui_tpl('estate.open.care_docs', jsonb_build_object('n', v_n)) END,
            'button', core.fn_ui_tpl(CASE WHEN v_n IS NULL THEN 'estate.open.btn_care' ELSE 'estate.open.btn_care_docs' END));
        IF p->>'reply_for' = v_key THEN
            v_it := v_it || jsonb_build_object('reply', jsonb_build_object(
                'text', core.fn_ui_text('estate.advisor.review_intro', v_lang) || E'\n\n'
                        || (SELECT string_agg(l, E'\n\n' ORDER BY o) FROM jsonb_array_elements_text(v_care->'lines') WITH ORDINALITY x(l, o)) || COALESCE(E'\n\n' || (v_care->>'more'), ''),
                'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.reminders.btn_off', v_lang), 'data', 'cron_off:review_register')))));
        END IF;
        v_out := jsonb_build_array(v_it);
    END IF;
    SELECT count(*), bool_or(t.due_date < v_today OR t.hardness = 'critical'), (array_agg(t.id ORDER BY t.o))[1], string_agg(t.line, E'\n' ORDER BY t.o)
      INTO v_n, v_red, v_top, v_lines
      FROM (SELECT d.id, d.due_date, d.hardness, row_number() OVER (ORDER BY (d.hardness = 'critical') DESC, d.due_date, d.id) AS o,
                   CASE d.hardness WHEN 'critical' THEN '‼️' WHEN 'optional' THEN '·' ELSE '•' END || ' '
                   || estate.fn_case_task_title(d.id, v_lang) || ' ('
                   || COALESCE(hp.full_name, core.fn_ui_text('estate.dialog.subject_fallback', v_lang)) || ') — '
                   || core.fn_ui_text(CASE WHEN d.due_date < v_today THEN 'estate.dialog.case_task_overdue' ELSE 'estate.dialog.case_task_due' END,
                                      v_lang, jsonb_build_object('date', core.fn_ui_date(d.due_date))) AS line
              FROM estate.fn_case_tasks_due(v_today) d
              LEFT JOIN core.fn_household_persons() hp ON hp.person_id = d.subject_person_id
             WHERE COALESCE(core.fn_person_chat_id(estate.fn_case_recipient(d.case_id))::text, CASE WHEN p->>'role' = 'owner' THEN p->>'chat_id' END) = p->>'chat_id') t;
    IF v_n = 0 THEN
        RETURN v_out;
    END IF;
    v_it := jsonb_build_object('key', 'case_tasks', 'state', CASE WHEN v_red THEN 'alert' ELSE 'warn' END, 'icon', 'calendar', 'emoji', '📋',
        'name', core.fn_ui_tpl('estate.open.name'),
        'text', CASE WHEN v_n = 1 THEN core.fn_ui_tpl(CASE WHEN v_red THEN 'estate.open.case_task_urgent' ELSE 'estate.open.case_task' END)
                     ELSE core.fn_ui_tpl(CASE WHEN v_red THEN 'estate.open.case_tasks_urgent' ELSE 'estate.open.case_tasks' END, jsonb_build_object('n', v_n)) END,
        'button', core.fn_ui_tpl('estate.open.btn'));
    IF p->>'reply_for' = 'case_tasks' THEN
        v_it := v_it || jsonb_build_object('reply', jsonb_build_object(
            'text', core.fn_ui_text('estate.dialog.case_tasks_title', v_lang, jsonb_build_object('count', v_n)) || E'\n' || v_lines
                    || CASE WHEN v_n > 1 THEN E'\n\n' || core.fn_ui_text('estate.dialog.case_tasks_more', v_lang) ELSE '' END,
            'buttons', jsonb_build_array(
                jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('estate.dialog.btn_done', v_lang), 'data', 'est:done:' || v_top)),
                jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('estate.dialog.btn_not_applicable', v_lang), 'data', 'est:skip:' || v_top)))));
    END IF;
    RETURN jsonb_build_array(v_it) || v_out;
END;
$$;
REVOKE ALL ON FUNCTION estate.fn_open_items(jsonb) FROM public;
