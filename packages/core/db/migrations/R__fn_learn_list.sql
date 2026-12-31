-- ============================================================
-- core.fn_learn_list(p_pid, p_day, p_from) (READ) — die Merk-Vorschlaege eines Tages als eine Nachricht mit Knoepfen je Nummer
--   Drei je Nachricht, Nummern je Nachricht ab 1, ab der ersten Seite mit einem offenen Vorschlag.
--   RUECKGABE {text, buttons} (Form ReadyMessage, provisioning/kern/src/types.ts) | NULL (nichts mehr offen).
--   Familie:
--     fn_learn_due(p_pid) (WRITE): reserviert fuer die Morgen-Nachricht alle noch nicht gezeigten offenen Vorschlaege (Merker 'learn', id) ->
--       [{key: learn:<JJJJMMTT>, latches}]; nur der Owner, nur bei eingeschaltetem learn_context.
--     fn_learn_batch(p_pid, p_day): alle Vorschlaege, die an diesem Tag in der Morgen-Nachricht standen; auch erledigte, damit Seiten und
--       Nummern nach einem Tipp stehen bleiben.
--     fn_learn_rows(p_pid, p_day, p_from): die Knopf-Reihen einer Seite aus dem Stand der Datenbank (Erledigtes fehlt) samt „weitere“.
--     fn_learn_item(p_pid, p_key, p_reply): der Eintrag fuer core.fn_open_items.
--     fn_handle_mem_cb(p {data, chat_id}) (CALLBACK HANDLER, Prefix 'mem', nur Owner): mem:ok|no:<id>:<tag>:<ab> speichert bzw. verwirft
--       (agent.fn_approve_learn_candidate / fn_reject_learn_candidate) und laesst per edit.mode 'rows' die uebrigen Reihen stehen;
--       mem:more:<tag>:<ab> zeigt die naechsten. Eine gespeicherte Notiz bekommt den Weg zurueck (learn:undo). Nie RAISE.
--   INVOKER unter der Host-Rolle. Tests: tests/db/core/test_fn_learn_list.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_learn_batch(p_pid text, p_day text)
RETURNS TABLE (nr int, id bigint, is_open boolean)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
#variable_conflict use_column
BEGIN
    RETURN QUERY SELECT row_number() OVER (ORDER BY c.id)::int, c.id::bigint, c.status = 'pending' AND c.expires_at > now()
      FROM agent.guide_learn_candidates c JOIN core.notification_state s ON s.source = 'learn' AND s.key = c.id::text
     WHERE s.state = 'fired' AND to_char(core.fn_today(s.last_fired_at), 'YYYYMMDD') = p_day
       AND (SELECT ap.role FROM agent.persons ap WHERE ap.person_id = p_pid) = 'owner' AND core.fn_reminder_allowed('learn_context', p_pid);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_learn_batch(text, text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_learn_rows(p_pid text, p_day text, p_from int)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN core.fn_numbered_rows(jsonb_build_object('person_id', p_pid, 'day', p_day, 'from', p_from,
        'batch', (SELECT COALESCE(jsonb_agg(to_jsonb(b)), '[]'::jsonb) FROM core.fn_learn_batch(p_pid, p_day) b),
        'yes', '{"key": "core.learn.btn_nr_save", "data": "mem:ok"}'::jsonb, 'no', '{"key": "core.learn.btn_nr_discard", "data": "mem:no"}'::jsonb,
        'more', '{"key": "core.learn.btn_more", "data": "mem:more"}'::jsonb, 'off', '{"key": "core.learn.btn_stop", "data": "cron_off:learn_context"}'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_learn_rows(text, text, int) FROM public;

CREATE OR REPLACE FUNCTION core.fn_learn_due(p_pid text)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_l  jsonb := '[]'::jsonb;
    v_id bigint;
BEGIN
    IF (SELECT ap.role FROM agent.persons ap WHERE ap.person_id = p_pid) IS DISTINCT FROM 'owner' OR NOT core.fn_reminder_allowed('learn_context', p_pid) THEN
        RETURN '[]'::jsonb;
    END IF;
    FOR v_id IN SELECT c.id FROM agent.guide_learn_candidates c WHERE c.status = 'pending' AND c.expires_at > now() ORDER BY c.id LOOP
        IF core.fn_morning_reserve('learn', v_id::text) THEN
            v_l := v_l || jsonb_build_array(jsonb_build_object('source', 'learn', 'key', v_id::text));
        END IF;
    END LOOP;
    RETURN CASE WHEN jsonb_array_length(v_l) = 0 THEN '[]'::jsonb
                ELSE jsonb_build_array(jsonb_build_object('key', 'learn:' || to_char(core.fn_today(), 'YYYYMMDD'), 'latches', v_l)) END;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_learn_due(text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_learn_list(p_pid text, p_day text, p_from int DEFAULT 0)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_lang  text := agent.fn_person_lang(p_pid)->>'lang';
    v_from  int;
    v_lines text;
BEGIN
    SELECT (min(b.nr) FILTER (WHERE b.is_open AND b.nr > p_from) - 1) / 3 * 3 INTO v_from FROM core.fn_learn_batch(p_pid, p_day) b;
    IF v_from IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT string_agg((b.nr - v_from) || '. ' || CASE WHEN c.target_kind = 'fact'
               THEN core.fn_ui_text(CASE WHEN c.kind = 'update' THEN 'core.learn.line_update' ELSE 'core.learn.line_fact' END, v_lang, jsonb_build_object(
                        'person', COALESCE((SELECT pp->>'first_name' FROM agent.core_contexts cc, jsonb_array_elements(cc.metadata->'facts'->'persons') pp WHERE cc.name = 'family' AND pp->>'person_id' = c.person_slug LIMIT 1), c.person_slug),
                        'field', COALESCE((SELECT core.fn_ui_text(t.key, v_lang) FROM core.ui_texts t WHERE t.key LIKE '%.facts.' || replace(c.context_name || '.' || c.field, '_', '\_') LIMIT 1), replace(c.field, '_', ' ')),
                        'value', left(c.proposed_value, 300)))
               ELSE left(c.proposed_value, 300) END, E'\n' ORDER BY b.nr) INTO v_lines
      FROM core.fn_learn_batch(p_pid, p_day) b JOIN agent.guide_learn_candidates c ON c.id = b.id WHERE b.nr BETWEEN v_from + 1 AND v_from + 3;
    RETURN jsonb_build_object('text', core.fn_ui_text('core.learn.list_head', v_lang) || E'\n\n' || v_lines, 'buttons', core.fn_learn_rows(p_pid, p_day, v_from));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_learn_list(text, text, int) FROM public;

CREATE OR REPLACE FUNCTION core.fn_learn_item(p_pid text, p_key text, p_reply boolean)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    n int := (SELECT count(*) FROM core.fn_learn_batch(p_pid, split_part(p_key, ':', 2)) b WHERE b.is_open);
BEGIN
    RETURN CASE WHEN n > 0 THEN jsonb_build_object('emoji', '🧠', 'name', core.fn_ui_tpl('core.learn.name'),
        'text', CASE WHEN n = 1 THEN core.fn_ui_tpl('core.learn.open_one') ELSE core.fn_ui_tpl('core.learn.open', jsonb_build_object('n', n)) END,
        'button', core.fn_ui_tpl('core.learn.btn_open'))
        || CASE WHEN p_reply THEN jsonb_build_object('reply', core.fn_learn_list(p_pid, split_part(p_key, ':', 2))) ELSE '{}'::jsonb END END;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_learn_item(text, text, boolean) FROM public;

CREATE OR REPLACE FUNCTION core.fn_handle_mem_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data text  := COALESCE(p->>'data', '');
    v_who  jsonb := core.fn_chat_person(p->>'chat_id');
    v_lang text  := agent.fn_person_lang(v_who->>'person_id')->>'lang';
    v_arg  jsonb := jsonb_build_object('candidate_id', split_part(v_data, ':', 3), 'chat_id', p->>'chat_id');
    v_res  jsonb;
    v_out  jsonb;
BEGIN
    IF v_who->>'role' IS DISTINCT FROM 'owner' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'owner_only', 'toast', core.fn_ui_text('core.toast.owner_only', v_lang));
    ELSIF v_data ~ '^mem:more:[0-9]{8}:[0-9]{1,3}$' THEN
        v_res := core.fn_learn_list(v_who->>'person_id', split_part(v_data, ':', 3), split_part(v_data, ':', 4)::int);
        RETURN CASE WHEN v_res IS NULL THEN jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('core.open.toast_gone', v_lang))
                    ELSE jsonb_build_object('ok', true, 'edit', '{"mode": "keep"}'::jsonb, 'reply', v_res) END;
    ELSIF v_data !~ '^mem:(ok|no):[0-9]{1,15}:[0-9]{8}:[0-9]{1,3}$' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid', 'toast', core.fn_ui_text('core.open.toast_gone', v_lang));
    END IF;
    v_res := CASE WHEN v_data LIKE 'mem:ok:%' THEN agent.fn_approve_learn_candidate(v_arg) ELSE agent.fn_reject_learn_candidate(v_arg) END;
    v_out := jsonb_build_object('ok', v_res->'ok', 'edit', jsonb_build_object('mode', 'rows',
        'buttons', core.fn_learn_rows(v_who->>'person_id', split_part(v_data, ':', 4), split_part(v_data, ':', 5)::int)));
    IF (v_res->>'ok')::boolean THEN
        RETURN v_out || jsonb_build_object('toast', core.fn_ui_text(CASE WHEN v_data LIKE 'mem:ok:%' THEN 'core.learn.btn_save_done' ELSE 'core.learn.btn_discard_done' END, v_lang))
            || CASE WHEN v_res->>'target_kind' = 'note' THEN jsonb_build_object('reply', jsonb_build_object('text', core.fn_ui_text('core.orch.learn_undo_offer', v_lang),
                   'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.orch.btn_undo', v_lang), 'data', 'learn:undo:' || split_part(v_data, ':', 3))))))
               ELSE '{}'::jsonb END;
    END IF;
    RETURN v_out || jsonb_build_object('reason', v_res->>'reason', 'toast', CASE WHEN v_res->>'reason' LIKE 'candidate %' THEN core.fn_ui_text('core.orch.toast_already_done', v_lang)
        ELSE left(core.fn_ui_text('core.toast.save_failed', v_lang) || ' (' || COALESCE(v_res->>'reason', '?') || ')', 190) END);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'failed', 'toast', core.fn_ui_text('core.open.toast_failed', v_lang));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_handle_mem_cb(jsonb) FROM public;
