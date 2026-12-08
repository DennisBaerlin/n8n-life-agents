-- ============================================================
-- finance.fn_prompt_answer_recurring_group(p {prompt, key, chat_id, lang}) — answer_fn der Art recurring_group (WRITE):
--     all -> jede Zeile ueber finance.fn_handle_recurring_suggestion_cb rsug:ok (derselbe Weg wie der Einzel-Knopf), Zeile am
--     Bild kurz (result_all / result_partial, gezaehlt hier), Hinweis-Zeilen aller Anlagen ohne Doppel als reply, owner_notice
--     gesammelt; none -> jede Zeile rsug:no; each -> reply = Einzel-Nachrichten der noch offenen Zeilen, gestempelt; sind keine
--     mehr offen, die Zeile already_decided. then none.
--   Tests: tests/db/finance/test_fn_queue_recurring_group.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_recurring_group(p jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    v_key   text := p->>'key';
    v_lang  text := p->>'lang';
    v_chat  text := p->>'chat_id';
    v_items jsonb := COALESCE(p->'prompt'->'payload'->'items', '[]'::jsonb);
    it      jsonb;
    v_r     jsonb;
    v_ok    int := 0;
    v_fail  int := 0;
    v_notes text[] := ARRAY[]::text[];
    v_own   text[] := ARRAY[]::text[];
    v_reply jsonb := '[]'::jsonb;
    v_o     jsonb;
    l       text;
BEGIN
    IF v_key IS NULL OR v_key NOT IN ('all', 'each', 'none') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option');
    END IF;
    FOR it IN SELECT e FROM jsonb_array_elements(v_items) e LOOP
        IF v_key = 'each' THEN
            -- nur noch offene Zeilen; Knoepfe wie die Einzel-Nachricht der Queue
            CONTINUE WHEN NOT EXISTS (SELECT 1 FROM finance.import_staging s WHERE s.id = (it->>'id')::int AND s.status = 'staged');
            v_o := finance.fn_recurring_suggestion_offer((it->>'id')::int,
                       finance.fn_recurring_suggestion_measure((SELECT s.payload FROM finance.import_staging s WHERE s.id = (it->>'id')::int)), v_lang);
            CONTINUE WHEN v_o IS NULL;
            v_reply := v_reply || jsonb_build_array(jsonb_build_object('text', v_o->>'message',
                'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object('text', v_o->>'btn_accept', 'data', v_o->>'data_ok'),
                                                               jsonb_build_object('text', v_o->>'btn_decline', 'data', v_o->>'data_no')))));
            CONTINUE;
        END IF;
        v_r := finance.fn_handle_recurring_suggestion_cb(jsonb_build_object('chat_type', 'private', 'chat_id', v_chat,
                   'data', format('rsug:%s:%s:%s', CASE WHEN v_key = 'all' THEN 'ok' ELSE 'no' END, it->>'id', it->>'version')));
        IF (v_r->>'ok')::boolean THEN
            v_ok := v_ok + 1;
            -- Hinweis-Zeilen der Anlage (Cashflow-Warnung, Event-Folds) = alles nach der ersten Zeile; ohne Doppel
            FOREACH l IN ARRAY (string_to_array(COALESCE(v_r->'edit'->>'append', ''), E'\n'))[2:] LOOP
                IF btrim(l) <> '' AND NOT (l = ANY (v_notes)) THEN v_notes := v_notes || l; END IF;
            END LOOP;
            IF NULLIF(v_r->>'owner_notice', '') IS NOT NULL THEN v_own := v_own || (v_r->>'owner_notice'); END IF;
        ELSE
            v_fail := v_fail + 1;
        END IF;
    END LOOP;
    IF v_key = 'each' THEN
        IF jsonb_array_length(v_reply) = 0 THEN
            RETURN jsonb_build_object('ok', true, 'then', 'none', 'append', core.fn_ui_text('finance.recurring_group.already_decided', v_lang));
        END IF;
        PERFORM finance.fn_record_recurring_suggestions_sent(jsonb_build_object('chat_id', v_chat, 'rejected', '[]'::jsonb,
                    'sent', (SELECT jsonb_agg(jsonb_build_object('id', s.id, 'version', s.version)) FROM finance.import_staging s
                              WHERE s.status = 'staged' AND s.id IN (SELECT (e->>'id')::int FROM jsonb_array_elements(v_items) e))));
        RETURN jsonb_build_object('ok', true, 'then', 'none',
            'append', core.fn_ui_text('finance.recurring_group.btn_each_done', v_lang), 'reply', v_reply);
    ELSIF v_key = 'none' THEN
        RETURN jsonb_build_object('ok', true, 'then', 'none',
            'append', core.fn_ui_text('finance.recurring_group.btn_none_done', v_lang));
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'then', 'none',
        'append', core.fn_ui_text(CASE WHEN v_fail = 0 THEN 'finance.recurring_group.result_all' ELSE 'finance.recurring_group.result_partial' END,
                      v_lang, jsonb_build_object('n', core.fn_ui_num(v_ok), 'failed', core.fn_ui_num(v_fail))),
        'reply', CASE WHEN cardinality(v_notes) > 0 THEN jsonb_build_array(jsonb_build_object('text', array_to_string(v_notes, E'\n'))) END,
        'owner_notice', CASE WHEN cardinality(v_own) > 0 THEN array_to_string(v_own, E'\n') END));
END;
$$;
