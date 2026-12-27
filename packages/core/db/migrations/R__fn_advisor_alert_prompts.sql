-- ============================================================
-- core.fn_advisor_alert_prompts (ein Waechter-Punkt als offene Frage statt Zeile der Sammel-Meldung)
--   Trennt aus den neu gemerkten Punkten eines Waechter-Laufs (core.fn_advisor_review_evaluate, je Punkt domain) den ersten
--   ab, fuer den die Paket-fn core.advisors.alert_prompt_fn(alert, chat_id) eine Frage liefert ({kind, card, options,
--   payload}), und legt sie ueber core.fn_queue_package_prompt im Chat des Owners an (Agent = core.advisors.advisor_agent).
--   Hoechstens eine Frage je Lauf; alles andere bleibt Zeile der Sammel-Meldung, auch: Erstlauf (die Einleitung
--   core.advisor.first_run_intro steht nur in der Sammel-Meldung), per-user-Punkt (person_name), im Chat schon eine offene
--   oder wartende Frage (sie kaeme erst nach der naechsten Bot-Antwort), Ablehnung des Anlegens (busy), Fehler oder NULL der
--   Paket-fn. Merker bleiben unberuehrt; der Tages-Platz ist der eine, den die Evaluate-fn schon belegt hat.
--   Eine fruehere Frage, deren Senden Telegram nie bestaetigt hat, geht zuerst hinaus (core.fn_queue_package_prompt resume; note_msg leer).
--   Nur eigene: payload.metric_key, das jede alert_prompt_fn mitgibt; Meldungen mit eigenem Zeitplan holt dieser selbst nach.
--   Eingaben: p_alerts (jsonb-Array mit _latched), p_first_run. Rueckgabe {alerts (Rest, unveraendert), prompts:[{chat_id,
--   prompt_id, note_msg (msg des Punkts fuers Gespraechs-Gedaechtnis)}]}.
--   VOLATILE, INVOKER wie der Evaluate-Aufrufer (Haupt-RW-Cron), search_path gepinnt; Paket-fn nur ueber Registry +
--   to_regprocedure.
--   Tests: tests/db/core/test_fn_advisor_alert_prompts.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_advisor_alert_prompts(p_alerts jsonb, p_first_run boolean DEFAULT FALSE)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_all   jsonb := COALESCE(p_alerts, '[]'::jsonb);
    v_chat  text;
    r       record;
    v_fn    regprocedure;
    v_agent text;
    v_q     jsonb;
    v_res   jsonb;
BEGIN
    IF p_first_run OR jsonb_typeof(v_all) <> 'array' THEN
        RETURN jsonb_build_object('alerts', v_all, 'prompts', '[]'::jsonb);
    END IF;
    v_chat := core.fn_person_chat_id(agent.fn_owner_person_id());
    FOR r IN
        SELECT DISTINCT c.kind, c.agent FROM agent.chat_prompts c
          JOIN core.advisors ad ON ad.advisor_agent = c.agent AND ad.alert_prompt_fn IS NOT NULL
          JOIN core.prompt_kinds k ON k.kind = c.kind AND k.package <> 'core'
         WHERE c.chat_id = v_chat AND c.status IN ('open', 'queued') AND c.message_id IS NULL AND c.payload ? 'metric_key'
    LOOP
        v_res := core.fn_queue_package_prompt(jsonb_build_object('kind', r.kind, 'chat_id', v_chat, 'agent', r.agent,
                     'options', '[]'::jsonb, 'resume', true));
        IF (v_res->>'ok')::boolean THEN
            RETURN jsonb_build_object('alerts', v_all, 'prompts', jsonb_build_array(jsonb_build_object('chat_id', v_chat,
                'prompt_id', (v_res->>'prompt_id')::bigint, 'note_msg', '[]'::jsonb)));
        END IF;
    END LOOP;
    IF v_chat IS NULL OR EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.chat_id = v_chat AND c.status IN ('open', 'queued') AND NOT c.payload ? 'parked_at') THEN
        RETURN jsonb_build_object('alerts', v_all, 'prompts', '[]'::jsonb);
    END IF;
    FOR r IN
        SELECT a, i, ad.alert_prompt_fn, ad.advisor_agent
          FROM jsonb_array_elements(v_all) WITH ORDINALITY AS x(a, i)
          JOIN core.advisors ad ON ad.domain = x.a->>'domain'
         WHERE ad.alert_prompt_fn IS NOT NULL AND ad.advisor_agent IS NOT NULL AND NULLIF(x.a->>'person_name', '') IS NULL
         ORDER BY i
    LOOP
        v_fn := to_regprocedure(r.alert_prompt_fn || '(jsonb,text)');
        CONTINUE WHEN v_fn IS NULL;
        v_q := NULL;
        BEGIN
            EXECUTE format('SELECT %s($1, $2)', v_fn::regproc) INTO v_q USING r.a - '_latched', v_chat;
        EXCEPTION WHEN OTHERS THEN
            v_q := NULL;
        END;
        CONTINUE WHEN jsonb_typeof(v_q) IS DISTINCT FROM 'object';
        -- eigener Block: ein verletzter CHECK der Paket-Karte rollte sonst den ganzen Waechter-Lauf samt Merkern zurueck
        BEGIN
            v_res := core.fn_queue_package_prompt(jsonb_build_object('kind', v_q->>'kind', 'chat_id', v_chat, 'agent', r.advisor_agent,
                         'card', COALESCE(v_q->'card', '{}'::jsonb), 'options', COALESCE(v_q->'options', '[]'::jsonb),
                         'payload', COALESCE(v_q->'payload', '{}'::jsonb)));
        EXCEPTION WHEN OTHERS THEN
            v_res := jsonb_build_object('ok', false, 'reason', 'error');
        END;
        -- ein abgelehntes Anlegen (busy) gilt fuer jeden weiteren Punkt desselben Chats genauso
        EXIT WHEN (v_res->>'ok')::boolean IS NOT TRUE;
        RETURN jsonb_build_object(
            'alerts', (SELECT COALESCE(jsonb_agg(a ORDER BY i), '[]'::jsonb)
                         FROM jsonb_array_elements(v_all) WITH ORDINALITY AS y(a, i) WHERE i <> r.i),
            'prompts', jsonb_build_array(jsonb_build_object('chat_id', v_chat, 'prompt_id', (v_res->>'prompt_id')::bigint,
                'note_msg', CASE WHEN jsonb_typeof(r.a->'msg') = 'array' THEN r.a->'msg' ELSE '[]'::jsonb END)));
    END LOOP;
    RETURN jsonb_build_object('alerts', v_all, 'prompts', '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_advisor_alert_prompts(jsonb, boolean) FROM public;
