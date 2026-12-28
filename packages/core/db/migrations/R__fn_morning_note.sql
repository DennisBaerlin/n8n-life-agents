-- ============================================================
-- core.fn_morning_note(p) (WRITE) — ein Ereignis fuer die naechste Morgen-Nachricht merken
--   p: {person_id oder role 'owner', grp (Zeile der Morgen-Nachricht), key (dasselbe Ereignis zaehlt hoch), emoji, name (Text oder tpl), text (tpl,
--     Werte {when} und {n} setzt die Anzeige), button (tpl), detail (tpl oder Text, eine Zeile der geoeffneten Nachricht), head?, foot?, buttons?
--     [[{text (tpl), data}]], quiet? (nach dem Senden Ruhe fuer general.morning_note_quiet_days), plan_id? (gilt nur, solange die Version
--     gilt), reminder? (Schalter)}. Stehen mehrere Zeilen einer Gruppe an, kommt der Text aus core.note.<gruppe>_many.
--   RUECKGABE: {ok:true, id} | {ok:false, reason}. Wirft nie: Wer kein ok bekommt, schickt seine Meldung sofort.
--   Familie:
--     fn_morning_notes_due(p_pid) (WRITE): reserviert alles Ungesendete dieser Person fuer heute, eine Sache je Gruppe
--       [{key: note:<gruppe>:<JJJJMMTT>, latches}]; loescht vor 30 Tagen Gesendetes.
--     fn_morning_note_item(p_pid, p_key, p_reply) (READ): der Eintrag dazu fuer core.fn_open_items, NULL = keiner fuer diese Person.
--   INVOKER unter der Host-Credential. Tests: tests/db/core/test_fn_morning_note.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_morning_note(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_details CONSTANT int := 10;
    v_pid text := COALESCE(p->>'person_id', CASE WHEN p->>'role' = 'owner' THEN agent.fn_owner_person_id() END);
    v_id  bigint;
BEGIN
    IF v_pid IS NULL OR p->'text'->>'kind' IS DISTINCT FROM 'tpl' OR p->'button'->>'kind' IS DISTINCT FROM 'tpl' OR NOT p ? 'detail' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid');
    END IF;
    -- ohne Chat holt core.fn_morning_claim die Notiz nie ab
    IF core.fn_person_chat_id(v_pid) IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'no_chat');
    END IF;
    -- sonst zaehlte ein Ereignis eine Zeile hoch, die gerade eingesammelt wird, und ginge mit ihr unter
    PERFORM pg_advisory_xact_lock(hashtextextended('core.morning_note:' || v_pid, 0));
    SELECT n.id INTO v_id FROM agent.morning_notes n
     WHERE n.person_id = v_pid AND n.grp = p->>'grp' AND n.key = p->>'key' AND NOT core.fn_notify_told('morning_note', n.id::text)
     ORDER BY n.id DESC LIMIT 1;
    IF v_id IS NULL THEN
        INSERT INTO agent.morning_notes (person_id, grp, key, quiet, emoji, name, text, button, head, details, foot, buttons, plan_id, reminder)
        VALUES (v_pid, p->>'grp', p->>'key', COALESCE((p->>'quiet')::boolean, false), p->>'emoji', p->'name', p->'text', p->'button', p->'head',
                jsonb_build_array(p->'detail'), p->'foot', COALESCE(p->'buttons', '[]'::jsonb), (p->>'plan_id')::bigint, p->>'reminder')
        RETURNING id INTO v_id;
    ELSE
        UPDATE agent.morning_notes n
           SET cnt = n.cnt + 1, last_at = now(), text = p->'text', head = p->'head', foot = p->'foot', buttons = COALESCE(p->'buttons', '[]'::jsonb),
               details = (SELECT jsonb_agg(d.e ORDER BY d.o) FROM jsonb_array_elements(n.details || jsonb_build_array(p->'detail')) WITH ORDINALITY d(e, o)
                           WHERE d.o > jsonb_array_length(n.details) + 1 - c_details)
         WHERE n.id = v_id;
    END IF;
    RETURN jsonb_build_object('ok', true, 'id', v_id);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', SQLERRM);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_morning_note(jsonb) FROM public;

CREATE OR REPLACE FUNCTION core.fn_morning_notes_due(p_pid text)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_today date := core.fn_today();
    v_quiet int := core.fn_config_require('core', 'general', 'morning_note_quiet_days')::int;
    v_out   jsonb := '{}'::jsonb;
    v_key   text;
    r       record;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('core.morning_note:' || p_pid, 0));
    DELETE FROM agent.morning_notes n USING core.notification_state s
     WHERE s.source = 'morning_note' AND s.key = n.id::text AND s.state = 'fired' AND s.expires_at IS NULL AND core.fn_today(s.last_fired_at) < v_today - 30;
    DELETE FROM core.notification_state s
     WHERE s.source = 'morning_note' AND NOT EXISTS (SELECT 1 FROM agent.morning_notes n WHERE n.id::text = s.key);
    FOR r IN SELECT n.id, n.grp FROM agent.morning_notes n
              WHERE n.person_id = p_pid
                AND (n.reminder IS NULL OR core.fn_reminder_allowed(n.reminder, p_pid))
                AND (n.plan_id IS NULL OR EXISTS (SELECT 1 FROM agent.advisor_plans ap WHERE ap.id = n.plan_id AND ap.status = 'active'))
                AND NOT (n.quiet AND EXISTS (
                    SELECT 1 FROM agent.morning_notes b JOIN core.notification_state s ON s.source = 'morning_note' AND s.key = b.id::text
                     WHERE b.person_id = n.person_id AND b.key = n.key AND s.state = 'fired' AND s.expires_at IS NULL
                       AND core.fn_today(s.last_fired_at) > v_today - v_quiet))
              ORDER BY n.id LOOP
        CONTINUE WHEN NOT core.fn_morning_reserve('morning_note', r.id::text);
        UPDATE agent.morning_notes SET batch_day = v_today WHERE id = r.id;
        v_key := 'note:' || r.grp || ':' || to_char(v_today, 'YYYYMMDD');
        v_out := v_out || jsonb_build_object(v_key, COALESCE(v_out->v_key, '[]'::jsonb) || jsonb_build_array(jsonb_build_object('source', 'morning_note', 'key', r.id::text)));
    END LOOP;
    RETURN (SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'latches', l) ORDER BY k), '[]'::jsonb) FROM jsonb_each(v_out) x(k, l));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_morning_notes_due(text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_morning_note_item(p_pid text, p_key text, p_reply boolean)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_grp  text := split_part(p_key, ':', 2);
    v_day  date := to_date(split_part(p_key, ':', 3), 'YYYYMMDD');
    v_lang text := agent.fn_person_lang(p_pid)->>'lang';
    r      agent.morning_notes;
    n      int;
    c      int;
    v_ids  bigint[];
    v_last date;
    v_det  jsonb;
    v_res  jsonb;
BEGIN
    SELECT array_agg(x.id ORDER BY x.id), count(*), sum(x.cnt), max(core.fn_today(x.last_at)) INTO v_ids, n, c, v_last FROM agent.morning_notes x
     WHERE x.person_id = p_pid AND x.grp = v_grp AND x.batch_day = v_day AND core.fn_notify_told('morning_note', x.id::text)
       AND (x.reminder IS NULL OR core.fn_reminder_allowed(x.reminder, p_pid))
       AND (x.plan_id IS NULL OR EXISTS (SELECT 1 FROM agent.advisor_plans ap WHERE ap.id = x.plan_id AND ap.status = 'active'));
    IF n = 0 THEN
        RETURN NULL;
    END IF;
    SELECT * INTO r FROM agent.morning_notes WHERE id = v_ids[n];
    v_res := jsonb_build_object('n', c, 'when', CASE v_day - v_last WHEN 0 THEN core.fn_ui_tpl('core.note.today') WHEN 1 THEN core.fn_ui_tpl('core.note.yesterday')
                                ELSE core.fn_ui_tpl('core.note.on_day', jsonb_build_object('date', core.fn_ui_date(v_last))) END);
    v_res := jsonb_build_object('emoji', r.emoji, 'name', r.name, 'button', r.button,
        'text', CASE WHEN c > 1 AND EXISTS (SELECT 1 FROM core.ui_texts t WHERE t.key = 'core.note.' || v_grp || '_many') THEN core.fn_ui_tpl('core.note.' || v_grp || '_many', v_res)
                     ELSE jsonb_set(r.text, '{params}', COALESCE(r.text->'params', '{}'::jsonb) || v_res) END);
    IF p_reply THEN
        SELECT jsonb_agg(z.e ORDER BY z.i DESC, z.o DESC) INTO v_det
          FROM (SELECT x.id AS i, d.o, d.e FROM agent.morning_notes x, jsonb_array_elements(x.details) WITH ORDINALITY d(e, o)
                 WHERE x.id = ANY (v_ids) ORDER BY x.id DESC, d.o DESC LIMIT 10) z;
        v_res := v_res || jsonb_build_object('reply', jsonb_build_object(
            'text', concat_ws(E'\n\n', core.fn_ui_render_values(r.head, v_lang) #>> '{}',
                (SELECT string_agg(core.fn_ui_render_values(e, v_lang) #>> '{}', E'\n' ORDER BY o DESC) FROM jsonb_array_elements(v_det) WITH ORDINALITY y(e, o)),
                core.fn_ui_render_values(r.foot, v_lang) #>> '{}'),
            'buttons', core.fn_ui_render_values(r.buttons, v_lang)));
    END IF;
    RETURN v_res;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_morning_note_item(text, text, boolean) FROM public;
