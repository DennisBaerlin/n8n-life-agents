-- ============================================================
-- core.fn_answer_chat_prompt(p) — Registry-Handler des Callback-Prefix 'q' (member_permeable): Tipp auf eine offene Frage
--   callback_data q:<id>:<key>. Prueft, dann fuehrt die answer_fn der Art (core.prompt_kinds) aus und schliesst die Zeile.
--   Eingabe p: {data (callback_data q:<id>:<key>), chat_id, chat_type}.
--   Regeln (vor jedem Write, Toast in der Sprache des Tippenden):
--     * nur Privatchat (not_private_chat); bei offener Bestaetigungs-Karte im Chat gilt deren Sperre (card_open);
--     * Zeile fehlt -> unknown_prompt; Chat der Zeile <> Chat des Tippenden -> not_yours; Zeile weder open noch zurueckgetreten (queued,
--       in Pause oder schon gezeigt: ihre Nachricht steht noch im Chat) -> outdated, bei einer beantworteten ohne edit: Ihre Nachricht traegt schon
--       die Antwort und vielleicht einen neuen Knopf, ein schneller zweiter Tipp naehme beides wieder weg;
--       Schluessel nicht unter den Optionen -> unknown_option (veraltet/unbekannt: edit {keep_text} nimmt die Knoepfe weg);
--     * Hinweis (Art hint) -> core.fn_advisor_hint_refresh: der Tipp gilt den heutigen Werten; inzwischen geloest -> outdated mit
--       then:'next' (die naechste wartende Frage ist dran). Geprueft wird der Schluessel gegen die Knoepfe vor dem Auffrischen;
--     * reservierter Schluessel text (Foto einer Frage mit Bild, payload.photo): einmal -> {ok, then:'text', edit {mode:'replace',
--       append core.prompt.show_text_done}}, Zeile bleibt offen, payload.text_shown_at; sonst outdated (Doppeltipp, kein Foto);
--     * Schluessel note -> force_reply {text, placeholder} (Eingabefeld "Was soll anders sein?"), die Zeile bleibt offen;
--     * sonst answer_fn(jsonb {prompt (Zeile), key, chat_id, lang}) -> {ok, append?, mode?, buttons?, then, continue?, toast?, keep_open?};
--       mode 'replace' = append ersetzt die Bildunterschrift (am Text steht er darunter), buttons [[{text, data}]] = neue Knoepfe an derselben
--       Nachricht, im selben Aufruf (etwa „Bei <Bank> erledigt“, docs/reference/ui.md Karten-Regel 13); ohne buttons verschwinden sie;
--       ok:false -> deren reason/toast und ggf. then/continue (die answer_fn setzt ihre Zeile dann selbst auf superseded, z. B.
--       Speichern beim Tipp abgelehnt); ok:true -> answered (answer_key, decided_at), es sei denn keep_open. Wirft die
--       answer_fn, gilt das als save_failed (nichts geschrieben, Zeile bleibt offen).
--   Rueckgabe {ok, toast?, edit?:{keep_text:true, append?, mode? ('replace'), buttons?}, force_reply?, then:'none'|'next'|'continue'|'text', continue?:{agent,
--   text, as:'message'|'task'}, owner_notice? (Text der answer_fn an den Owner, Registry-Feld wie bei rsug), reply? ({text, buttons} oder ein Array davon: neue Nachrichten an den Tippenden)} | {ok:false, reason, toast[, edit][, then, continue]}; reasons not_private_chat, card_open,
--   unknown_prompt, not_yours, outdated, unknown_option, answer_fn_missing, save_failed, error. Nie RAISE (Dispatcher-Vertrag).
--   run {service, args} (aus der answer_fn) = diesen Dienst im Hintergrund starten, seine Antwort kommt als neue Nachricht (provisioning/kern/src/tapped.ts).
--   rollout:true (aus der answer_fn) = danach laeuft die Gefuehrte Abfolge, wenn keine weitere Frage kam. Eine Folgefrage legt die
--   answer_fn als queued-Zeile mit payload.asked_from = id der getippten an; sie geht vor jede andere offene Karte.
--   Feine Autorisierung (Schreibrecht am Plan) machen die answer_fns ueber die Write-fns, die sie rufen.
--   Familie: core.fn_prompt_answer_choice(p) = answer_fn der Art choice: der Optionstext laeuft weiter wie eine Nachricht
--   ({then:'continue', continue:{agent, text, as:'message'}, append 'Gewählt: <Option>' (core.tap.chosen)}).
--   VOLATILE, INVOKER unter der Host-Rolle des Dispatchers, search_path gepinnt.
--   Tests: tests/db/core/test_chat_prompts.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_answer_chat_prompt(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data  text := COALESCE(p->>'data', '');
    v_idtxt text := split_part(v_data, ':', 2);
    v_key   text := split_part(v_data, ':', 3);
    v_chat  text := COALESCE(p->>'chat_id', '');
    v_pid   text;
    v_lang  text;
    v_row   agent.chat_prompts%ROWTYPE;
    v_fn    regprocedure;
    v_res   jsonb;
    v_next  bigint;
    v_paused boolean;     -- ihr Gespraech ruht
    v_behind boolean;     -- sie steht weiter oben, eine andere ist offen oder dran
BEGIN
    v_pid  := core.fn_chat_person(v_chat)->>'person_id';
    v_lang := agent.fn_person_lang(v_pid)->>'lang';
    IF COALESCE(p->>'chat_type', '') <> 'private' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_private_chat',
            'toast', core.fn_ui_text('core.toast.prompt_private_only', v_lang));
    END IF;
    IF EXISTS (SELECT 1 FROM agent.hitl_pending h
                WHERE v_chat ~ '^[0-9]{1,18}$' AND h.chat_id = v_chat::bigint AND h.released_at IS NULL AND h.expires_at > now()) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'card_open',
            'toast', core.fn_ui_text('core.toast.prompt_card_open', v_lang));
    END IF;
    IF v_data <> 'q:' || v_idtxt || ':' || v_key OR v_idtxt !~ '^[0-9]{1,18}$' OR v_key !~ '^[a-z0-9_]{1,16}$' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_prompt', 'edit', jsonb_build_object('keep_text', true),
            'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;

    -- dieselbe Sperre wie das Senden am Lauf-Ende (core.fn_next_chat_prompt), vor jeder Zeile
    PERFORM pg_advisory_xact_lock(hashtext('chat_prompt:' || v_chat));
    SELECT * INTO v_row FROM agent.chat_prompts WHERE id = v_idtxt::bigint FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_prompt', 'edit', jsonb_build_object('keep_text', true),
            'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;
    IF v_row.chat_id <> v_chat THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_yours',
            'toast', core.fn_ui_text('core.toast.prompt_not_yours', v_lang));
    END IF;
    IF v_row.status <> 'open' AND NOT (v_row.status = 'queued' AND (v_row.payload ? 'parked_at' OR v_row.message_id IS NOT NULL)) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'outdated', 'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang))
            || CASE WHEN v_row.status = 'answered' THEN '{}'::jsonb ELSE '{"edit": {"keep_text": true}}'::jsonb END;
    END IF;
    IF NOT core.fn_advisor_hint_refresh(v_row.id, 'tap') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'outdated', 'then', 'next', 'edit', jsonb_build_object('keep_text', true),
            'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;
    SELECT c.payload INTO v_row.payload FROM agent.chat_prompts c WHERE c.id = v_row.id;
    -- Text und Anmerkung brauchen die Zeile als die eine offene Frage: eine zurueckgestellte tauscht mit der offenen, die tippbar bleibt.
    v_behind := v_row.status = 'queued';
    v_paused := v_row.payload ? 'parked_at';
    IF v_key IN ('text', 'note') AND v_behind THEN
        PERFORM core.fn_chat_prompt_pause(c.id) FROM agent.chat_prompts c WHERE c.chat_id = v_chat AND c.status = 'open';
        PERFORM core.fn_chat_prompt_resume(v_row.id);
        UPDATE agent.chat_prompts SET status = 'open', sent_at = clock_timestamp() WHERE id = v_row.id;
    END IF;
    -- Reservierter Knopf text („Als Text zeigen“ am Foto einer Frage mit Bild): einmal je Zeile; die Frage bleibt offen und kommt als
    -- Text neu (then:'text', der Dienst kern sendet sie). Die Zeile core.prompt.show_text_done ersetzt die
    -- Bildunterschrift samt Frage (mode replace), damit die Frage nur dort steht, wo man sie beantworten kann.
    IF v_key = 'text' THEN
        IF COALESCE(v_row.payload->>'photo', '') <> 'true' OR v_row.payload ? 'text_shown_at' THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'outdated', 'edit', jsonb_build_object('keep_text', true),
                'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
        END IF;
        UPDATE agent.chat_prompts SET payload = payload || jsonb_build_object('text_shown_at', clock_timestamp()) WHERE id = v_row.id;
        RETURN jsonb_build_object('ok', true, 'then', 'text',
            'edit', jsonb_build_object('keep_text', true, 'mode', 'replace',
                                       'append', core.fn_ui_text('core.prompt.show_text_done', v_lang)));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_row.options) o WHERE o->>'key' = v_key) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option', 'edit', jsonb_build_object('keep_text', true),
            'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;
    IF v_key = 'note' THEN
        RETURN jsonb_build_object('ok', true, 'then', 'none',
            'force_reply', jsonb_build_object('text', core.fn_ui_text('core.prompt.note_ask', v_lang),
                                              'placeholder', core.fn_ui_text('core.prompt.note_placeholder', v_lang)));
    END IF;

    v_fn := to_regprocedure((SELECT k.answer_fn FROM core.prompt_kinds k WHERE k.kind = v_row.kind) || '(jsonb)');
    IF v_fn IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'answer_fn_missing',
            'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;
    -- Das Gespraech ist wieder dran, bevor die answer_fn fragt, ob noch eine Karte wartet (die getippte Zeile zaehlt sie nicht mit).
    IF v_paused THEN
        PERFORM core.fn_chat_prompt_resume(v_row.id);
    END IF;
    BEGIN
        EXECUTE format('SELECT %s($1)', v_fn::regproc) INTO v_res
          USING jsonb_build_object('prompt', to_jsonb(v_row), 'key', v_key, 'chat_id', v_chat, 'lang', v_lang);
    EXCEPTION WHEN OTHERS THEN
        v_res := NULL;
    END;
    IF v_paused AND ((v_res->>'ok')::boolean IS NOT TRUE OR (v_res->>'keep_open')::boolean) THEN
        PERFORM core.fn_chat_prompt_pause(v_row.id);
    END IF;
    IF (v_res->>'ok')::boolean IS NOT TRUE THEN
        RETURN jsonb_build_object('ok', false, 'reason', COALESCE(v_res->>'reason', 'save_failed'),
            'toast', COALESCE(v_res->>'toast', core.fn_ui_text('core.toast.prompt_save_failed', v_lang)))
            || CASE WHEN v_res ? 'then' THEN jsonb_build_object('then', v_res->'then', 'continue', v_res->'continue') ELSE '{}'::jsonb END;
    END IF;
    IF (v_res->>'keep_open')::boolean IS NOT TRUE THEN
        UPDATE agent.chat_prompts SET status = 'answered', answer_key = v_key, decided_at = clock_timestamp()
         WHERE id = v_row.id;
        IF v_key = 'pause' AND v_row.payload->>'role' = 'overview' THEN
            PERFORM core.fn_chat_prompt_pause(c.id) FROM agent.chat_prompts c
             WHERE c.batch_id = v_row.batch_id AND c.status = 'queued' ORDER BY c.id LIMIT 1;
        END IF;
    END IF;
    -- Folgefrage des Tipps (z. B. "Wirklich verwerfen?") oder die naechste Karte eines Stapels, der weiter oben im Chat liegt: sie ist jetzt
    -- dran. Hinter einer fremden offenen Karte bliebe der Tipp ohne sichtbare Antwort.
    IF COALESCE(v_res->>'then', 'next') = 'next' THEN
        SELECT c.id INTO v_next FROM agent.chat_prompts c
         WHERE c.chat_id = v_chat AND c.status = 'queued' AND c.message_id IS NULL
           AND (c.payload->>'asked_from' = v_row.id::text OR (c.batch_id = v_row.batch_id AND v_behind))
         ORDER BY c.ord, c.id LIMIT 1;
        IF v_next IS NOT NULL THEN
            PERFORM core.fn_chat_prompt_pause(c.id) FROM agent.chat_prompts c WHERE c.chat_id = v_chat AND c.status = 'open';
            UPDATE agent.chat_prompts SET status = 'open' WHERE id = v_next;
        END IF;
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'toast', v_res->>'toast',
        'edit', jsonb_strip_nulls(jsonb_build_object('keep_text', true, 'append', v_res->>'append',
            'mode', CASE WHEN v_res->>'mode' = 'replace' THEN 'replace' END, 'buttons', CASE WHEN jsonb_typeof(v_res->'buttons') = 'array' THEN v_res->'buttons' END)),
        'then', COALESCE(v_res->>'then', 'next'), 'continue', v_res->'continue', 'rollout', v_res->'rollout', 'run', v_res->'run', 'owner_notice', v_res->>'owner_notice',
        'reply', CASE WHEN jsonb_typeof(v_res->'reply') IN ('object', 'array') THEN v_res->'reply' END));
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'error',
        'toast', core.fn_ui_text('core.toast.prompt_save_failed', v_lang));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_answer_chat_prompt(jsonb) FROM public;

CREATE OR REPLACE FUNCTION core.fn_prompt_answer_choice(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    -- plpgsql statt sql: core.fn_ui_text liegt alphabetisch spaeter (R__fn_ui_text), ein sql-Rumpf scheiterte beim frischen Apply.
    RETURN (SELECT jsonb_build_object('ok', true, 'append', core.fn_ui_text('core.tap.chosen', p->>'lang', jsonb_build_object('label', o->>'label')),
               'then', 'continue', 'continue', jsonb_build_object('agent', p->'prompt'->>'agent', 'text', o->>'label', 'as', 'message'))
              FROM jsonb_array_elements(p->'prompt'->'options') o
             WHERE o->>'key' = p->>'key');
END;
$$;
REVOKE ALL ON FUNCTION core.fn_prompt_answer_choice(jsonb) FROM public;
