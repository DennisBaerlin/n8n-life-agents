-- ============================================================
-- fn_handle_bank_todo_cb (CALLBACK HANDLER) -- Registry-Handler des Callback-Prefix 'btodo' (member_permeable)
--   Knopf btodo:<erste-id>:<max-id>: erledigt alle sichtbaren Punkte derselben Bank und desselben Inhabers von der ersten bis max-id
--   (aeltere haben ihren eigenen Knopf; ein seither geaenderter Auftrag hat eine neue id, fn_bank_note_recorded).
--   An der Nachfrage (finance.fn_bank_todo_reply) zwei Endungen, beide schreiben nichts:
--     :later „Noch nicht“        edit.append nennt den Tag der naechsten Nachfrage (finance.fn_bank_todo_next_ask) oder, dass keine mehr kommt; ist die
--                                Erinnerung aus, stimmte beides nicht, dann ohne append;
--     :text  „Als Text zeigen“   reply {text, buttons} = Text-Fassung; die Frage am Bild weicht core.prompt.show_text_done (mode replace).
--   Owner alles, erwachsenes Mitglied (partner) nur eigene, Kind nichts. Doppeltipp oder geloeschter Punkt: Hinweis.
--   p: {data, chat_id, chat_type}. Rueckgabe {ok:true, edit[, closed][, reply]} |
--   {ok:false, reason (not_allowed|unknown|nothing_open|error), toast, edit?}. Nie RAISE (EXCEPTION WHEN OTHERS).
--   edit (Registry-Feld, docs/package-contract.md §2) = die getippte Nachricht behaelt ihren Text, der Knopf verschwindet:
--   erledigt oder schon erledigt -> append = Ausgangs-Zeile finance.bank_todo.done_line[_generic] {bank} in der Sprache des
--   Tippenden; Punkt geloescht, vom System ersetzt oder unsichtbar -> nur Knopf weg. Kein edit bei not_allowed/unknown/error (Nachricht bleibt).
--   Tests: tests/db/finance/test_fn_handle_bank_todo_cb.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_handle_bank_todo_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data  text := COALESCE(p->>'data', '');
    v_first text := split_part(v_data, ':', 2);
    v_max   text := split_part(v_data, ':', 3);
    v_act   text := split_part(v_data, ':', 4);
    v_chat  text := COALESCE(p->>'chat_id', '');
    v_s     jsonb;
    v_lang  text;
    v_item  jsonb;
    v_n     int;
    v_done  jsonb;
    v_group jsonb;
    v_owner boolean;
    v_next  date;
BEGIN
    IF core.fn_chat_id_numeric(v_chat) THEN v_s := agent.fn_resolve_sender(v_chat::bigint); END IF;
    v_lang := agent.fn_person_lang(v_s->>'person_id')->>'lang';
    IF v_s->>'role' IS NULL OR v_s->>'role' NOT IN ('owner', 'partner') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_allowed', 'toast', core.fn_ui_text('finance.bank_todo.toast_not_yours', v_lang));
    END IF;
    IF v_data !~ '^btodo:[0-9]{1,9}:[0-9]{1,9}(:later|:text)?$' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown', 'toast', core.fn_ui_text('finance.bank_todo.toast_nothing', v_lang));
    END IF;
    -- Der erste Punkt muss nur noch existieren: er kann schon gebucht sein, waehrend andere derselben Nachricht offen sind.
    v_item := finance.fn_bank_todo_item(v_first::int);
    IF v_item IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'nothing_open', 'toast', core.fn_ui_text('finance.bank_todo.toast_nothing', v_lang),
            'edit', jsonb_build_object('keep_text', true));
    END IF;
    IF v_s->>'role' <> 'owner' AND v_item->>'holder_person_id' IS DISTINCT FROM v_s->>'person_id' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_allowed', 'toast', core.fn_ui_text('finance.bank_todo.toast_not_yours', v_lang));
    END IF;
    v_owner := v_s->>'role' = 'owner';
    IF v_act <> '' THEN
        SELECT g INTO v_group FROM jsonb_array_elements(finance.fn_bank_todo_groups(v_chat)) g
         WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(g->'items') i WHERE (i->>'id')::int BETWEEN v_first::int AND v_max::int) LIMIT 1;
        v_n := CASE WHEN v_group IS NULL THEN 0 ELSE 1 END;
    ELSE
        WITH d AS (
            UPDATE finance.bank_todos t SET status = 'done', closed_at = now()
              FROM (SELECT o.id, finance.fn_bank_todo_item(o.id) AS item
                      FROM finance.bank_todos o
                     WHERE o.status = 'open' AND o.id BETWEEN v_first::int AND v_max::int AND finance.fn_bank_todo_visible(o.id)) c
             WHERE t.id = c.id
               AND c.item->>'bank' IS NOT DISTINCT FROM v_item->>'bank'
               AND c.item->>'holder_person_id' IS NOT DISTINCT FROM v_item->>'holder_person_id'
            RETURNING t.id)
        SELECT count(*) INTO v_n FROM d;
    END IF;
    v_done := jsonb_build_object('keep_text', true, 'append', CASE WHEN v_item->>'bank' IS NULL
        THEN core.fn_ui_text('finance.bank_todo.done_line_generic', v_lang)
        ELSE core.fn_ui_text('finance.bank_todo.done_line', v_lang, jsonb_build_object('bank', v_item->>'bank')) END);
    -- Nichts mehr offen: die Erledigt-Zeile nur, wenn ein Punkt dieser Nachricht (gleiche Bank und Inhaber bis max-id) vom
    -- Nutzer erledigt wurde. Ersetzt das System einen Punkt (fn_bank_note_recorded), entsteht der Nachfolger in derselben
    -- Transaktion (created_at = closed_at); unsichtbare offene Punkte sind nicht done -> nur Knopf weg.
    IF v_n = 0 THEN
        IF NOT EXISTS (SELECT 1 FROM finance.bank_todos f
                        WHERE f.id BETWEEN v_first::int AND v_max::int AND f.status = 'done'
                          AND NOT EXISTS (SELECT 1 FROM finance.bank_todos o WHERE o.head_id = f.head_id AND o.id > f.id AND o.created_at = f.closed_at)
                          AND finance.fn_bank_todo_item(f.id)->>'bank' IS NOT DISTINCT FROM v_item->>'bank'
                          AND finance.fn_bank_todo_item(f.id)->>'holder_person_id' IS NOT DISTINCT FROM v_item->>'holder_person_id') THEN
            v_done := jsonb_build_object('keep_text', true);
        END IF;
        RETURN jsonb_build_object('ok', false, 'reason', 'nothing_open', 'toast', core.fn_ui_text('finance.bank_todo.toast_nothing', v_lang),
            'edit', v_done);
    END IF;
    IF v_act = 'text' THEN
        v_group := finance.fn_bank_todo_reply(v_group, v_s->>'person_id', v_owner, v_lang);
        RETURN jsonb_build_object('ok', true, 'reply', jsonb_build_object('text', v_group->>'text', 'buttons', v_group->'buttons'),
            'edit', jsonb_build_object('keep_text', true, 'mode', 'replace', 'append', core.fn_ui_text('core.prompt.show_text_done', v_lang)));
    ELSIF v_act = 'later' THEN
        IF NOT core.fn_reminder_allowed(CASE WHEN v_owner THEN 'remind_bank_todo' ELSE 'remind_bank_todo_person' END, CASE WHEN v_owner THEN NULL ELSE v_s->>'person_id' END) THEN
            RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('keep_text', true));
        END IF;
        v_next := finance.fn_bank_todo_next_ask(ARRAY(SELECT (i->>'id')::int FROM jsonb_array_elements(v_group->'items') i), CASE WHEN v_owner THEN 'owner' ELSE v_s->>'person_id' END);
        RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('keep_text', true, 'append', CASE WHEN v_next IS NULL
            THEN core.fn_ui_text('finance.bank_todo.later_last', v_lang)
            ELSE core.fn_ui_text('finance.bank_todo.later_line', v_lang, jsonb_build_object('date', core.fn_ui_day(v_next))) END));
    END IF;
    RETURN jsonb_build_object('ok', true, 'closed', v_n, 'edit', v_done);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'error', 'toast', core.fn_ui_text('finance.bank_todo.toast_nothing', v_lang));
END;
$$;
