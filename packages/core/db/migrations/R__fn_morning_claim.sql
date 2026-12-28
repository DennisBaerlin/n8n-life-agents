-- ============================================================
-- core.fn_morning_claim(p) (WRITE) — die eine Morgen-Nachricht je Person: sammelt, was heute dran ist und nicht eilt
--   Der Workflow core.cron_morning ruft sie alle 15 Minuten; hoechstens eine Nachricht je Person und Tag. Je Person mit Chat, der Reihe nach:
--   Erinnerungs-Fenster, Pause (/reminders), heute noch keine, Ruhe im Chat (core.fn_chat_quiet). Bis hierher bleibt keine Spur.
--   Was dran ist, entscheidet jede Quelle mit ihren eigenen Merkern: Konvention <pkg>.fn_morning_due(jsonb {person_id, chat_id, role}) ->
--     [{key, latches:[{source, key}]} | {source, error}] (WRITE; reserviert mit core.fn_morning_reserve; key wie in <pkg>.fn_open_items;
--     {source, error} = ein Teil des Pakets warf, der Rest gilt),
--     dazu gemerkte Ereignisse (core.fn_morning_notes_due), Merk-Vorschlaege (core.fn_learn_due), Plan-Hinweise (core.fn_advisor_hint_due), die Einrichtung (core.fn_onboarding_nudges_due),
--     angefangene Plaene (core.fn_advisor_resume_due) und den naechsten Schritt nach einem Plan (core.fn_plan_rollout_due).
--   Text und Knopf kommen allein aus core.fn_open_items; hat ein Schluessel dort keinen Eintrag (eben erledigt), wird sein Merker zurueckgegeben.
--   Genau eine Sache kommt direkt (ihre Antwort bzw. ihre Frage), mehrere als Liste (core.fn_morning_message).
--   Merker source 'morning': '<person>:<JJJJMMTT>' (heute geschickt) und je Sache '<person>:<JJJJMMTT>:<nr>:<key>' (fuer „weitere anzeigen“).
--   Budget: ein Platz 'morning', Klasse priority (zaehlt mit, wird nie abgewiesen: die Zahl der Nachrichten begrenzt schon der Tagesmerker).
--   p: {order:["core:household","<pkg>:<key>",…], plan_order:["<domain>",…]} = dieselbe build-time-Reihenfolge wie beim Orchestrator (core.fn_get_next_step).
--   RUECKGABE: {ok, items:[{person_id, chat_id, key? (genau eine Sache), message? {text, buttons, parts?, picture?, note?}, prompt_id?, rollout_agent? (core.sub_plan_rollout_next sendet den Schritt), latches}], errors:[Text]}.
--     Danach gehoert core.fn_morning_done; stirbt der Lauf, laufen die Fristen ab. Eine kaputte Quelle haelt die anderen nicht auf (errors,
--     je Quelle hoechstens einmal am Tag: der Workflow laeuft alle 15 Minuten und meldet jeden als Stoerung).
--   INVOKER unter der Host-Credential. Tests: tests/db/core/test_fn_morning_claim.sql, tests/db/finance/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_morning_claim(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_day    text := to_char(core.fn_today(), 'YYYYMMDD');
    v_out    jsonb := '[]'::jsonb;
    v_errs   jsonb := '[]'::jsonb;
    v_args   jsonb;
    r        record;
    v_part   text;
    v_chat   bigint;
    v_pkg    text;
    v_fn     regprocedure;
    v_res    jsonb;
    v_due    jsonb;
    v_items  jsonb;
    v_latch  jsonb;
    v_msg    jsonb;
    e        jsonb;
    n        int;
    -- die Bereiche in derselben Reihenfolge wie ihre Abschnitte (die Einrichtung kennt nur Pakete)
    v_areas  jsonb := (SELECT COALESCE(jsonb_agg(a.pkg ORDER BY a.o), '[]'::jsonb)
                         FROM (SELECT split_part(x, ':', 1) AS pkg, min(o) AS o
                                 FROM jsonb_array_elements_text(COALESCE(p->'order', '[]'::jsonb)) WITH ORDINALITY t(x, o) GROUP BY 1) a);
BEGIN
    IF NOT core.fn_in_reminder_window() THEN
        RETURN jsonb_build_object('ok', true, 'items', v_out, 'errors', v_errs);
    END IF;
    PERFORM core.fn_notify_forget_before('morning', (core.fn_today() - 400)::timestamptz);
    FOR r IN SELECT ap.person_id, ap.role FROM agent.persons ap ORDER BY ap.person_id LOOP
        v_chat := core.fn_person_chat_id(r.person_id);
        CONTINUE WHEN v_chat IS NULL;
        -- zwei Laeufe teilten sich sonst die Sachen auf zwei Nachrichten auf
        PERFORM pg_advisory_xact_lock(hashtextextended('core.morning:' || r.person_id, 0));
        CONTINUE WHEN EXISTS (SELECT 1 FROM agent.reminder_pause rp WHERE rp.person_id = r.person_id AND rp.until_date >= core.fn_today())
                   OR core.fn_notify_told('morning', r.person_id || ':' || v_day)
                   OR NOT core.fn_chat_quiet(v_chat);
        v_due := '[]'::jsonb;
        FOR v_pkg, v_fn IN SELECT s.package, s.fn FROM core.fn_package_source_fns('fn_morning_due') s LOOP
            BEGIN
                EXECUTE format('SELECT %s($1)', v_fn::regproc) INTO v_res
                  USING jsonb_build_object('person_id', r.person_id, 'chat_id', v_chat::text, 'role', r.role);
                v_due := v_due || jsonb_path_query_array(v_res, '$[*] ? (!exists(@.error))');
                FOR e IN SELECT x FROM jsonb_array_elements(v_res) x WHERE x ? 'error' LOOP
                    IF core.fn_should_notify('morning', 'error:' || v_day || ':' || v_pkg || ':' || (e->>'source')) THEN
                        v_errs := v_errs || to_jsonb(v_pkg || '.fn_morning_due (' || (e->>'source') || '): ' || (e->>'error'));
                    END IF;
                END LOOP;
            EXCEPTION WHEN OTHERS THEN
                IF core.fn_should_notify('morning', 'error:' || v_day || ':' || v_pkg) THEN
                    v_errs := v_errs || to_jsonb(v_pkg || '.fn_morning_due: ' || SQLERRM);
                END IF;
            END;
        END LOOP;
        v_args := COALESCE(p, '{}'::jsonb) || jsonb_build_object('person_id', r.person_id);
        -- je Quelle ein eigener Block: ein Fehler nimmt die Merker der anderen nicht zurueck
        FOREACH v_part IN ARRAY ARRAY['notes', 'learn', 'hint', 'setup', 'plan', 'rollout'] LOOP
            BEGIN
                IF v_part = 'notes' THEN
                    v_due := v_due || core.fn_morning_notes_due(r.person_id);
                ELSIF v_part = 'learn' THEN
                    v_due := v_due || core.fn_learn_due(r.person_id);
                ELSIF v_part = 'hint' THEN
                    v_res := core.fn_advisor_hint_due(r.person_id);
                    v_due := v_due || jsonb_path_query_array(v_res, '$[*] ? (!exists(@.error))');
                    FOR e IN SELECT x FROM jsonb_array_elements(v_res) x WHERE x ? 'error' LOOP
                        IF core.fn_should_notify('morning', 'error:' || v_day || ':core:' || (e->>'source')) THEN
                            v_errs := v_errs || to_jsonb('core (' || (e->>'source') || '): ' || (e->>'error'));
                        END IF;
                    END LOOP;
                ELSIF v_part = 'rollout' THEN
                    v_due := v_due || core.fn_plan_rollout_due(r.person_id);
                ELSIF v_part = 'setup' THEN
                    SELECT v_due || COALESCE(jsonb_agg(jsonb_build_object('key', 'setup:' || (x->>'package') || ':' || (x->>'section_key'),
                                                                          'latches', jsonb_build_array(x->'latch'))), '[]'::jsonb)
                      INTO v_due FROM jsonb_array_elements(core.fn_onboarding_nudges_due(v_args || jsonb_build_object('order', v_areas))->'nudges') x;
                ELSE
                    SELECT v_due || COALESCE(jsonb_agg(jsonb_build_object('key', 'plan:' || (x->>'domain'), 'latches', jsonb_build_array(x->'latch'))), '[]'::jsonb)
                      INTO v_due FROM jsonb_array_elements(core.fn_advisor_resume_due(v_args)->'items') x;
                END IF;
            EXCEPTION WHEN OTHERS THEN
                IF core.fn_should_notify('morning', 'error:' || v_day || ':core:' || v_part) THEN
                    v_errs := v_errs || to_jsonb('core (' || v_part || '): ' || SQLERRM);
                END IF;
            END;
        END LOOP;
        CONTINUE WHEN jsonb_array_length(v_due) = 0;

        v_items := core.fn_open_items(r.person_id, NULL, ARRAY(SELECT d->>'key' FROM jsonb_array_elements(v_due) d));
        -- sonst sieht eine kaputte Quelle aus wie „alles erledigt“
        IF (v_items->>'failed')::boolean AND core.fn_should_notify('morning', 'error:' || v_day || ':open_items') THEN
            v_errs := v_errs || to_jsonb('core.fn_open_items: incomplete'::text);
        END IF;
        SELECT COALESCE(jsonb_agg(i.e ORDER BY i.o), '[]'::jsonb) INTO v_items
          FROM jsonb_array_elements(v_items->'items') WITH ORDINALITY i(e, o)
         WHERE i.e->>'key' IN (SELECT d->>'key' FROM jsonb_array_elements(v_due) d);
        v_latch := '[]'::jsonb;
        FOR e IN SELECT l || jsonb_build_object('shown', EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) i WHERE i->>'key' = d->>'key'))
                   FROM jsonb_array_elements(v_due) d, jsonb_array_elements(d->'latches') l LOOP
            IF (e->>'shown')::boolean THEN
                v_latch := v_latch || jsonb_build_array(e - 'shown');
            ELSE
                PERFORM core.fn_notify_resolve(e->>'source', e->>'key');
            END IF;
        END LOOP;
        n := jsonb_array_length(v_items);
        CONTINUE WHEN n = 0;

        FOR e IN SELECT jsonb_build_object('source', 'morning', 'key', r.person_id || ':' || v_day || k.s)
                   FROM (SELECT '' AS s, 0 AS o UNION ALL SELECT ':' || i.o || ':' || (i.e->>'key'), i.o FROM jsonb_array_elements(v_items) WITH ORDINALITY i(e, o)) k
                  ORDER BY k.o LOOP
            PERFORM core.fn_morning_reserve('morning', e->>'key');
            v_latch := v_latch || jsonb_build_array(e);
        END LOOP;
        PERFORM core.fn_proactive_claim(r.person_id, 'morning', 'priority');

        v_res := jsonb_build_object('person_id', r.person_id, 'chat_id', v_chat::text, 'latches', v_latch);
        IF n = 1 THEN
            v_res := v_res || jsonb_build_object('key', v_items->0->>'key');
            IF v_items->0 ? 'prompt_id' THEN
                v_out := v_out || jsonb_build_array(v_res || jsonb_build_object('prompt_id', v_items->0->'prompt_id'));
                CONTINUE;
            ELSIF v_items->0 ? 'rollout' THEN
                v_out := v_out || jsonb_build_array(v_res || jsonb_build_object('rollout_agent', v_items->0->'rollout'->'agent'));
                CONTINUE;
            END IF;
            SELECT i->'reply' INTO v_msg FROM jsonb_array_elements(core.fn_open_items(r.person_id, v_items->0->>'key', ARRAY[v_items->0->>'key'])->'items') i
             WHERE i->>'key' = v_items->0->>'key';
            -- mehrere Nachrichten auf einmal waeren keine eine Morgen-Nachricht: dann die Zeile mit Knopf
            -- startet der Tipp erst etwas (run), sagt die Antwort nur das an: auch dann die Zeile mit Knopf
            IF NOT v_items->0 ? 'run' AND jsonb_typeof(v_msg) = 'object' AND COALESCE(v_msg->>'text', '') <> '' THEN
                IF v_msg::text NOT LIKE '%"rem:off:%' AND v_msg::text NOT LIKE '%"cron_off:%' THEN   -- sonst steht der Abschalt-Knopf schon da
                    v_args := to_jsonb(E'\n\n' || core.fn_ui_text('core.morning.footer', agent.fn_person_lang(r.person_id)->>'lang'));
                    v_msg := v_msg || jsonb_build_object('text', (v_msg->>'text') || (v_args #>> '{}'))
                          || CASE WHEN jsonb_typeof(v_msg->'parts') = 'array' THEN jsonb_build_object('parts', (v_msg->'parts') || jsonb_build_array(jsonb_build_object('t', v_args)))
                                  ELSE '{}'::jsonb END;
                END IF;
                v_out := v_out || jsonb_build_array(v_res || jsonb_build_object('message', v_msg));
                CONTINUE;
            END IF;
        END IF;
        v_out := v_out || jsonb_build_array(v_res || jsonb_build_object('message', core.fn_morning_message(r.person_id, v_items, v_day)));
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'items', v_out, 'errors', v_errs);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_morning_claim(jsonb) FROM public;

-- Nach dem Senden (WRITE): p {latches, sent}. sent=true schreibt alle Merker fest. Sonst gibt sie die Merker der Sachen zurueck und schreibt nur den
-- Tagesmerker fest: die Sachen kommen am naechsten Tag wieder. Kein zweiter Versuch heute, denn nach einem Zeitlimit ist offen, ob die
-- Nachricht ankam, und wer den Bot gesperrt hat, bekaeme sonst alle 15 Minuten einen Versuch.
CREATE OR REPLACE FUNCTION core.fn_morning_done(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    l jsonb;
BEGIN
    FOR l IN SELECT x FROM jsonb_array_elements(p->'latches') x LOOP
        IF COALESCE((p->>'sent')::boolean, false) OR (l->>'source' = 'morning' AND l->>'key' ~ '^[^:]+:[0-9]{8}$') THEN
            PERFORM core.fn_notify_commit(l->>'source', l->>'key');
        ELSE
            PERFORM core.fn_notify_resolve(l->>'source', l->>'key');
        END IF;
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'sent', COALESCE((p->>'sent')::boolean, false));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_morning_done(jsonb) FROM public;
