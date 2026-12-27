-- ============================================================
-- core.fn_open_items(p_pid, p_key) (READ, STABLE) — was gerade auf diese Person wartet, eine Quelle fuer App, Chat und Zeitplaene
--   Nur wartende Sachen, nie eine eigene Ablage: Jede Quelle rechnet bei jedem Aufruf neu, Erledigtes und Abgeschaltetes
--   (core.fn_reminder_allowed) fehlt damit von selbst.
--   Quellen:
--     Pakete: Konvention <pkg>.fn_open_items(jsonb {person_id, chat_id, role, prompts, reply_for}) -> jsonb-Array. Gefragt werden nur
--       aktive Pakete und nur eine fn, deren Eigentuemer der des Schemas core ist (sie laeuft mit den Rechten des Aufrufers).
--       prompts = [{id, kind, payload}] der wartenden Fragen dieses Pakets im Chat der Person (agent.chat_prompts open|queued).
--     Core: je Berater die naechste unbeantwortete Frage (core.fn_chat_prompt_waiting, Schalter advisor_resume) und die vereinbarten,
--       noch nicht eingetragenen Punkte (agent.handoff_tasks, Schalter plan_rollout; nur gezaehlt, die Liste baut erst der Tipp).
--   Eintrag: {key (stabil, eindeutig, mit 'open:' hoechstens 64 Zeichen), package, state alert|warn, icon (Seite), emoji (Chat),
--     name (Text oder tpl), text (tpl, ganzer Satz), banner? (tpl, eigener Satz fuer die Seite), button (tpl), due? (Datum),
--     subjects? [Text] (dieselbe Sache als Banner eines Bildschirms, core.fn_app_nav zeigt sie dann nur einmal),
--     prompt_id (die Frage kommt per Tipp neu) oder keine (dann liefert der Tipp eine Nachricht)}.
--     Texte sind immer Verweise (core.fn_ui_tpl), nie fertig gerendert.
--   p_key: genau dieser Eintrag traegt zusaetzlich reply {text, buttons} (oder ein Array davon), fertig in der Sprache der Person (core.fn_handle_open_cb);
--     ohne p_key baut keine Quelle ihn (die Liste laeuft bei jedem Oeffnen der App).
--   RUECKGABE: {items:[…] (alert vor warn, dann in Reihenfolge der Quellen), failed} ; failed = eine Quelle warf oder lieferte
--     einen kaputten Eintrag: dann darf niemand „Alles in Ordnung“ sagen. Ohne Chat der Person oder in einer Frei-SQL-Sitzung leer.
--   INVOKER unter der Host-Credential wie core.fn_app_nav.
--   Tests: tests/db/core/test_fn_open_items.sql, tests/db/finance/test_fn_open_items.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_open_items(p_pid text, p_key text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_chat    text;
    v_role    text;
    v_lang    text;
    v_owner   oid := (SELECT n.nspowner FROM pg_catalog.pg_namespace n WHERE n.nspname = 'core');
    v_pkg     text;
    v_fn      regprocedure;
    v_res     jsonb;
    v_raw     jsonb := '[]'::jsonb;
    v_items   jsonb;
    v_failed  boolean := false;
    v_adv     record;
    v_name    jsonb;
    v_id      bigint;
    v_section text;
    v_n       int;
    v_max     int;
    v_ov      jsonb;
BEGIN
    IF NOT core.fn_is_free_sql_session() THEN
        v_chat := core.fn_person_chat_id(p_pid)::text;
    END IF;
    IF v_chat IS NULL THEN
        RETURN jsonb_build_object('items', '[]'::jsonb, 'failed', false);
    END IF;
    v_role := core.fn_chat_person(v_chat)->>'role';
    v_lang := agent.fn_person_lang(p_pid)->>'lang';

    FOR v_pkg IN SELECT r.package FROM core.package_registry r
                  WHERE r.status = 'active' AND r.package <> 'core' AND r.package ~ '^[a-z][a-z0-9_]*$' ORDER BY r.package LOOP
        v_fn := to_regprocedure(format('%I.fn_open_items(jsonb)', v_pkg));
        CONTINUE WHEN v_fn IS NULL
                   OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc pr WHERE pr.oid = v_fn AND pr.proowner = v_owner);
        BEGIN
            EXECUTE format('SELECT %s($1)', v_fn::regproc) INTO v_res USING jsonb_build_object(
                'person_id', p_pid, 'chat_id', v_chat, 'role', v_role, 'reply_for', p_key,
                'prompts', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', c.id, 'kind', c.kind, 'payload', c.payload) ORDER BY c.id), '[]'::jsonb)
                              FROM agent.chat_prompts c JOIN core.prompt_kinds k ON k.kind = c.kind AND k.package = v_pkg
                             WHERE c.chat_id = v_chat AND c.status IN ('open', 'queued')));
        EXCEPTION WHEN OTHERS THEN
            v_res := NULL;
        END;
        IF jsonb_typeof(v_res) IS DISTINCT FROM 'array' THEN
            v_failed := true;
            CONTINUE;
        END IF;
        v_raw := v_raw || (SELECT COALESCE(jsonb_agg(CASE WHEN jsonb_typeof(e) = 'object' THEN e || jsonb_build_object('package', v_pkg) ELSE e END ORDER BY o), '[]'::jsonb)
                             FROM jsonb_array_elements(v_res) WITH ORDINALITY x(e, o));
    END LOOP;

    FOR v_adv IN SELECT a.domain, a.package, a.advisor_agent FROM core.advisors a
                  WHERE a.advisor_agent IS NOT NULL AND core.fn_package_active(a.package) ORDER BY a.domain LOOP
        BEGIN
            v_name := core.fn_ui_tpl(v_adv.package || '.plan.name');
            v_id := CASE WHEN core.fn_reminder_allowed('advisor_resume', p_pid)
                         THEN core.fn_chat_prompt_waiting(v_chat, v_adv.advisor_agent) END;
            IF v_id IS NOT NULL THEN
                SELECT v_adv.package || '.plan_section.' || (c.payload->>'section_key') INTO v_section
                  FROM agent.chat_prompts c WHERE c.id = v_id;
                IF NOT EXISTS (SELECT 1 FROM core.ui_texts t WHERE t.key = v_section) THEN
                    v_section := NULL;
                END IF;
                v_raw := v_raw || jsonb_build_array(jsonb_build_object(
                    'key', 'question:' || v_adv.domain, 'package', v_adv.package, 'state', 'warn', 'icon', 'info', 'emoji', '🧭',
                    'name', v_name,
                    'text', CASE WHEN v_section IS NULL THEN core.fn_ui_tpl('core.open.question')
                                 ELSE core.fn_ui_tpl('core.open.question_about', jsonb_build_object('section', core.fn_ui_tpl(v_section))) END,
                    'button', core.fn_ui_tpl('core.open.btn_continue', jsonb_build_object('name', v_name)),
                    'prompt_id', v_id));
            END IF;

            SELECT count(*), max(t.id) INTO v_n, v_max FROM agent.handoff_tasks t
             WHERE t.domain = v_adv.domain AND t.person_id = p_pid AND core.fn_handoff_status_now(t.status, t.claimed_at) = 'open';
            IF v_n > 0 AND core.fn_reminder_allowed('plan_rollout', p_pid) THEN
                v_res := jsonb_build_object(
                    'key', 'tasks:' || v_adv.domain, 'package', v_adv.package, 'state', 'warn', 'icon', 'list', 'emoji', '📝',
                    'name', v_name,
                    'text', CASE WHEN v_n = 1 THEN core.fn_ui_tpl('core.open.tasks_one')
                                 ELSE core.fn_ui_tpl('core.open.tasks', jsonb_build_object('n', v_n)) END,
                    'button', core.fn_ui_tpl('core.open.btn_tasks'));
                IF p_key = v_res->>'key' THEN
                    v_ov := core.fn_handoff_overview(jsonb_build_object('domain', v_adv.domain, 'chat_id', v_chat, 'via', 'advisor'));
                    v_res := v_res || jsonb_build_object('overview', jsonb_build_object('domain', v_adv.domain, 'max_task_id', v_max), 'reply', jsonb_build_object(
                        'text', core.fn_ui_render_values(v_ov->'msg', v_lang) #>> '{}',
                        'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object(
                            'text', core.fn_ui_text('core.handoff.btn_go', v_lang),
                            'data', 'handoff:' || v_adv.domain || ':' || v_max)))));
                END IF;
                v_raw := v_raw || jsonb_build_array(v_res);
            END IF;
        EXCEPTION WHEN OTHERS THEN
            v_failed := true;
        END;
    END LOOP;

    SELECT COALESCE(jsonb_agg(y.e ORDER BY y.e->>'state' = 'alert' DESC, y.o), '[]'::jsonb) INTO v_items
      FROM (SELECT DISTINCT ON (x.e->>'key') x.e, x.o
              FROM jsonb_array_elements(v_raw) WITH ORDINALITY x(e, o)
             WHERE jsonb_typeof(x.e) = 'object'
               AND x.e->>'key' ~ '^[a-z][a-z0-9_]*(:[A-Za-z0-9_]+)*$' AND length(x.e->>'key') <= 59
               AND x.e->>'key' !~ '^more(:|$)'
               AND x.e->>'state' IN ('alert', 'warn')
               AND COALESCE(x.e->>'icon', '') <> '' AND COALESCE(x.e->>'emoji', '') <> ''
               AND x.e->'text'->>'kind' = 'tpl' AND x.e->'button'->>'kind' = 'tpl'
               AND (x.e->'name'->>'kind' = 'tpl' OR (jsonb_typeof(x.e->'name') = 'string' AND btrim(x.e->>'name') <> ''))
             ORDER BY x.e->>'key', x.o) y;
    -- ein kaputter oder doppelter Eintrag ist ein verlorener Hinweis
    IF jsonb_array_length(v_items) < jsonb_array_length(v_raw) THEN
        v_failed := true;
    END IF;
    RETURN jsonb_build_object('items', v_items, 'failed', v_failed);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_open_items(text, text) FROM public;
