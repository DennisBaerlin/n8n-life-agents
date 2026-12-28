-- ============================================================
-- core.fn_advisor_hint_due(p_pid, p_domain) (WRITE) — was dem Berater am Plan auffaellt, als Sache der Morgen-Nachricht (nur Owner)
--   Wertet hoechstens einmal am Tag aus (core.fn_advisor_review_evaluate je Berater und Person, core.fn_advisor_scopes): ohne p_domain alle Berater
--   des geteilten Schalters drift_check, mit p_domain nur diesen; dann prueft der Aufrufer dessen Schalter (Paket mit own_review_cron).
--   Ein Punkt, der eine eigene Frage hat, wird sie (core.fn_advisor_alert_prompts); vom Rest nennt core.fn_advisor_alerts_cap die wichtigsten.
--   Derselbe Punkt kommt fruehestens nach general.morning_note_quiet_days wieder, auch wenn er zwischendurch weg war: der Merker des Waechters
--   ('advisor:<domain>[:<person>]') faellt dann mit dem Reconcile, die Zeile 'advisor_row' '<quelle>/<metric_key>' bleibt.
--   RUECKGABE: [{key 'hint:<domain>:<JJJJMMTT>' | Schluessel der Frage, latches}], dazu {source 'hint:<domain>', error} je Berater, dessen Pruefung wirft.
--   Familie:
--     fn_advisor_scopes(p_domain) (READ): {person_id, person_name} — fuer wen ein Berater ausgewertet wird (per_user je Person mit Plan, sonst einmal NULL).
--     fn_advisor_hint_open(p_domain, p_day, p_lang) (READ): die Punkte, die an diesem Tag gemeldet wurden und noch gelten, neu gerechnet ->
--       {alerts, first_run, lines [Text], more Text | NULL, note_msg} | NULL. Eine eigene Ablage zeigte laengst Erledigtes.
--     fn_advisor_hint_item(p_pid, p_key, p_reply) (READ): der Eintrag fuer core.fn_open_items | NULL.
--   INVOKER unter der Host-Credential. Tests: tests/db/core/test_fn_advisor_hint_due.sql, tests/db/estate/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_advisor_scopes(p_domain text)
RETURNS TABLE (person_id text, person_name text)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_ctx text := (SELECT a.plan_context FROM core.advisors a WHERE a.domain = p_domain);
BEGIN
    IF (SELECT cs.scope FROM core.context_scopes cs WHERE cs.context_name = v_ctx) = 'per_user' THEN
        RETURN QUERY SELECT c.person_id::text, split_part(ap.full_name, ' ', 1)
                       FROM agent.fn_context_persons(v_ctx) c LEFT JOIN agent.persons ap ON ap.person_id = c.person_id;
    ELSE
        RETURN QUERY SELECT NULL::text, NULL::text;
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_advisor_scopes(text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_advisor_hint_due(p_pid text, p_domain text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_src   CONSTANT text := 'advisor_row';
    v_day   text := to_char(core.fn_today(), 'YYYYMMDD');
    v_mark  text := concat_ws(':', 'day', COALESCE(p_domain, '-'), v_day);
    v_since timestamptz := (core.fn_today() - core.fn_config_require('core', 'general', 'morning_note_quiet_days')::int + 1)::timestamptz;
    v_new   jsonb := '[]'::jsonb;
    v_first boolean := false;
    v_out   jsonb;
    v_split jsonb;
    v_row   text;
    v_part  jsonb;
    v_errs  jsonb := '[]'::jsonb;
    r       record;
    e       jsonb;
BEGIN
    IF p_pid IS DISTINCT FROM agent.fn_owner_person_id() OR (p_domain IS NULL AND NOT core.fn_reminder_allowed('drift_check', p_pid))
       OR NOT core.fn_morning_reserve(c_src, v_mark) THEN
        RETURN '[]'::jsonb;
    END IF;
    PERFORM core.fn_notify_forget_before(c_src, (core.fn_today() - 400)::timestamptz);
    FOR r IN SELECT a.domain, s.person_id, s.person_name FROM core.advisors a CROSS JOIN LATERAL core.fn_advisor_scopes(a.domain) s
              WHERE core.fn_package_active(a.package) AND CASE WHEN p_domain IS NULL THEN NOT a.own_review_cron ELSE a.domain = p_domain END
              ORDER BY a.domain, s.person_id NULLS FIRST LOOP
        -- je Berater ein eigener Block; Variablen nimmt eine Ausnahme nicht zurueck, darum erst am Ende uebernehmen
        BEGIN
            v_part := '[]'::jsonb;
            v_split := core.fn_advisor_review_evaluate(r.domain, r.person_id, '{}'::jsonb);
            FOR e IN SELECT x FROM jsonb_array_elements(v_split->'alerts') x LOOP
                v_row := concat_ws(':', 'advisor', r.domain, r.person_id) || '/' || (e->>'metric_key');
                IF EXISTS (SELECT 1 FROM core.notification_state n WHERE n.source = c_src AND n.key = v_row AND n.state = 'fired' AND n.expires_at IS NULL AND n.last_fired_at >= v_since) THEN
                    PERFORM core.fn_notify_resolve(x->>'source', x->>'key') FROM jsonb_array_elements(e->'_latched') x;
                    CONTINUE;
                END IF;
                PERFORM core.fn_notify_resolve(c_src, v_row);
                PERFORM core.fn_morning_reserve(c_src, v_row);
                v_part := v_part || jsonb_build_array(e || jsonb_build_object('domain', r.domain, 'person_name', r.person_name,
                             '_latched', (e->'_latched') || jsonb_build_object('source', c_src, 'key', v_row)));
            END LOOP;
            v_new := v_new || v_part;
            v_first := v_first OR (v_part <> '[]'::jsonb AND COALESCE((v_split->>'first_run')::boolean, false));
        EXCEPTION WHEN OTHERS THEN
            v_errs := v_errs || jsonb_build_array(jsonb_build_object('source', 'hint:' || r.domain, 'error', SQLERRM));
        END;
    END LOOP;

    v_split := core.fn_advisor_alert_prompts(v_new, v_first);
    v_new := core.fn_advisor_alerts_cap(v_split->'alerts', v_first)->'latched';
    SELECT COALESCE(jsonb_agg(jsonb_build_object('key', q->'key', 'latches', q->'latched')), '[]'::jsonb) INTO v_out
      FROM jsonb_array_elements(v_split->'prompts') q;
    FOR r IN SELECT split_part(split_part(CASE WHEN x->>'source' = c_src THEN x->>'key' ELSE x->>'source' END, '/', 1), ':', 2) AS domain, jsonb_agg(x) AS latches
               FROM jsonb_array_elements(v_new) x GROUP BY 1 ORDER BY 1 LOOP
        v_out := v_out || jsonb_build_array(jsonb_build_object('key', concat_ws(':', 'hint', r.domain, v_day), 'latches', r.latches));
    END LOOP;
    IF v_out = '[]'::jsonb THEN
        PERFORM core.fn_notify_commit(c_src, v_mark);
    ELSE
        v_out := jsonb_set(v_out, '{0,latches}', (v_out->0->'latches') || jsonb_build_object('source', c_src, 'key', v_mark));
    END IF;
    RETURN v_out || v_errs;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_advisor_hint_due(text, text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_advisor_hint_open(p_domain text, p_day text, p_lang text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_chat   text    := core.fn_person_chat_id(agent.fn_owner_person_id())::text;
    v_alerts jsonb   := '[]'::jsonb;
    v_lines  jsonb   := '[]'::jsonb;
    v_note   jsonb   := '[]'::jsonb;
    v_first  boolean := false;
    v_more   int     := 0;
    v_src    text;
    v_day    date;
    r        record;
    e        jsonb;
BEGIN
    FOR r IN SELECT s.person_id, s.person_name FROM core.fn_advisor_scopes(p_domain) s ORDER BY s.person_id NULLS FIRST LOOP
        v_src := concat_ws(':', 'advisor', p_domain, r.person_id);
        v_first := v_first OR EXISTS (SELECT 1 FROM core.notification_state n WHERE n.source = v_src AND n.key = '__first_run__' AND n.state = 'fired'
                                         AND to_char(core.fn_today(n.last_fired_at), 'YYYYMMDD') = p_day);
        FOR e IN SELECT x FROM jsonb_array_elements(core.fn_advisor_review_read(p_domain, r.person_id, '{}'::jsonb)->'alerts') x
                  WHERE (x->>'own_message')::boolean IS NOT TRUE LOOP
            v_day := (SELECT core.fn_today(n.last_fired_at) FROM core.notification_state n
                       WHERE n.source = 'advisor_row' AND n.key = v_src || '/' || (e->>'metric_key') AND n.state = 'fired');
            IF v_day IS NULL THEN
                -- noch nie gemeldet: angekuendigter Rest, ausser er gilt schon als gesagt
                v_more := v_more + CASE WHEN EXISTS (SELECT 1 FROM core.notification_state n WHERE n.source = v_src AND n.state = 'fired'
                              AND (n.key = e->>'metric_key' OR starts_with(n.key, (e->>'metric_key') || '#'))) THEN 0 ELSE 1 END;
            ELSIF to_char(v_day, 'YYYYMMDD') = p_day
                  AND NOT EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.chat_id = v_chat AND c.payload->>'metric_key' = e->>'metric_key'
                                     AND to_char(core.fn_today(c.created_at), 'YYYYMMDD') = p_day) THEN   -- er kam als eigene Frage
                v_alerts := v_alerts || jsonb_build_array(e || jsonb_build_object('person_name', r.person_name));
            END IF;
        END LOOP;
    END LOOP;
    IF v_alerts = '[]'::jsonb THEN RETURN NULL; END IF;
    SELECT jsonb_agg(a ORDER BY COALESCE((a->>'priority')::numeric, 50) DESC, o) INTO v_alerts FROM jsonb_array_elements(v_alerts) WITH ORDINALITY x(a, o);
    IF p_lang IS NOT NULL THEN
        SELECT jsonb_agg(COALESCE((a->>'person_name') || ': ', '')
                   || (SELECT string_agg(core.fn_ui_render_values(m, p_lang) #>> '{}', ' ' ORDER BY i) FROM jsonb_array_elements(a->'msg') WITH ORDINALITY y(m, i) WHERE m <> 'null'::jsonb) ORDER BY o)
          INTO v_lines FROM jsonb_array_elements(v_alerts) WITH ORDINALITY x(a, o);
        -- agent.fn_note_proactive_turn verwirft den ganzen Eintrag bei einem langen Text-Parameter
        SELECT COALESCE(jsonb_agg(m ORDER BY o, i), '[]'::jsonb) INTO v_note
          FROM jsonb_array_elements(v_alerts) WITH ORDINALITY x(a, o), jsonb_array_elements(a->'msg') WITH ORDINALITY y(m, i)
         WHERE m->>'kind' = 'tpl' AND NOT EXISTS (SELECT 1 FROM jsonb_each(COALESCE(m->'params', '{}'::jsonb)) q(k, v)
                                                   WHERE jsonb_typeof(v) = 'string' AND NOT agent.fn_note_text_ok(v #>> '{}'));
    END IF;
    RETURN jsonb_build_object('alerts', v_alerts, 'first_run', v_first, 'lines', v_lines, 'note_msg', v_note,
        'more', CASE WHEN p_lang IS NULL OR v_more = 0 THEN NULL
                     WHEN v_more = 1 THEN core.fn_ui_text('core.advisor.more_one', p_lang)
                     ELSE core.fn_ui_text('core.advisor.more_count', p_lang, jsonb_build_object('n', v_more)) END);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_advisor_hint_open(text, text, text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_advisor_hint_item(p_pid text, p_key text, p_reply boolean)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_adv  core.advisors%ROWTYPE;
    v_lang text := agent.fn_person_lang(p_pid)->>'lang';
    v      jsonb;
    v_it   jsonb;
    n      int;
BEGIN
    SELECT * INTO v_adv FROM core.advisors a WHERE a.domain = split_part(p_key, ':', 2) AND NOT a.own_review_cron AND core.fn_package_active(a.package);
    IF NOT FOUND OR p_pid IS DISTINCT FROM agent.fn_owner_person_id() OR NOT core.fn_reminder_allowed('drift_check', p_pid) THEN RETURN NULL; END IF;
    v := core.fn_advisor_hint_open(v_adv.domain, split_part(p_key, ':', 3), CASE WHEN p_reply THEN v_lang END);
    IF v IS NULL THEN RETURN NULL; END IF;
    n := jsonb_array_length(v->'alerts');
    v_it := jsonb_build_object('package', v_adv.package, 'emoji', '🧭', 'name', core.fn_ui_tpl(v_adv.package || '.plan.name'),
        'text', CASE WHEN n = 1 THEN core.fn_ui_tpl('core.morning.hint_one') ELSE core.fn_ui_tpl('core.morning.hint', jsonb_build_object('n', n)) END,
        'button', core.fn_ui_tpl('core.morning.hint_btn'));
    IF p_reply THEN
        v_it := v_it || jsonb_build_object('reply', jsonb_build_object(
            'text', core.fn_ui_text(CASE WHEN (v->>'first_run')::boolean THEN 'core.advisor.first_run_intro' ELSE 'core.advisor.drift_title' END, v_lang) || E'\n\n'
                    || (SELECT string_agg('• ' || t, E'\n' ORDER BY o) FROM jsonb_array_elements_text(v->'lines') WITH ORDINALITY x(t, o))
                    || E'\n\n' || COALESCE(v->>'more', core.fn_ui_text('core.advisor.drift_cta', v_lang)),
            'buttons', jsonb_build_array(
                jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.advisor.btn_what_now', v_lang), 'data', 'plan:drift:' || v_adv.domain)),
                jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.advisor.btn_off', v_lang), 'data', 'cron_off:drift_check'))),
            'note', jsonb_build_object('agent', v_adv.advisor_agent, 'msg', jsonb_build_array(
                core.fn_ui_tpl(CASE WHEN (v->>'first_run')::boolean THEN 'core.advisor.first_run_intro' ELSE 'core.advisor.drift_title' END)) || (v->'note_msg'))));
    END IF;
    RETURN v_it;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_advisor_hint_item(text, text, boolean) FROM public;
