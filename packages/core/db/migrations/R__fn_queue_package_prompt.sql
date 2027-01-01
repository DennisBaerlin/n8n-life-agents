-- ============================================================
-- core.fn_queue_package_prompt(p) — eine offene Frage (agent.chat_prompts) aus einem Paket-Cron anlegen (WRITE, DEFINER)
--   Paket-Crons laufen unter <pkg>_rw und sehen das Schema agent nicht; dieses Fenster legt genau eine Zeile 'queued' an,
--   die der Cron danach mit ctx.duePrompt des Dienstes kern sendet.
--   Regeln (vor dem Write, nie RAISE), reasons in Klammern:
--     * Art aus core.prompt_kinds (unknown_kind), deren package = Paket der aufrufenden Rolle <pkg>_rw (foreign_kind;
--       Owner/Superuser: jedes Paket);
--     * chat_id gueltig (core.fn_chat_id_ok), agent im Format agent.<x>, options ein Array ohne den reservierten Schluessel text (invalid_input); der Chat gehoert
--       einer Person (invalid_chat);
--     * busy: der Chat hat schon eine wartende Frage (sie gehoert zu einem Stapel, die neue Zeile kaeme nach der Stapel-Regel von
--       core.fn_next_chat_prompt mitten hinein), einen laufenden Denk-Schalter (agent.thinking_lease) oder die Person ein
--       laufendes Berater-Gespraech (Entwurf frisch laut core.fn_advisor_hot_since: die offene Frage zoege ihre kurzen Antworten
--       an sich, open_prompt_agent in core.fn_advisor_pins), oder eine offene Frage ist noch frisch (core.fn_advisor_hot_since):
--       die Meldung kommt dann an einem spaeteren Tag, nie unter eine Antwort. Eine aeltere offene Frage und eine geparkte
--       (payload.parked_at, core.fn_next_chat_prompt) machen der neuen Platz und bleiben tippbar. Eine wartende Paket-Frage, deren
--       Lauf ohne Senden endete, tritt vorher zurueck: sie hielte den Chat sonst fuer immer beschaeftigt;
--     * eine neue Meldung loest zurueckgetretene derselben Art und Sache (payload.subject) ab, mit in_run und ohne
--       genannte Sache alle derselben Art.
--   Eingabe p: {kind, chat_id, agent, card (Karten-Spezifikation wie core.fn_render_prompt), options [{key, label_key}],
--   payload (Objekt), in_run? (true = Tool im laufenden Lauf dieses Chats: der Denk-Schalter ist kein busy, jede offene Frage schon,
--   nur eine gesendete Meldung ohne Knoepfe nicht), resume? (true = nichts anlegen:
--   die prompt_id einer Meldung dieser Art, deren Senden Telegram nie bestaetigt hat (core.fn_chat_prompt_lost); sonst reason none),
--   drop_lost? (true = nichts anlegen: solche nie bestaetigten Meldungen dieser Art abloesen; fuer Meldungen, deren Inhalt altert.
--   Rueckgabe reason none samt dropped = ihre payloads), prepared? (true = die Frage nur bereitlegen, zurueckgetreten und auch neben anderen
--   offenen Fragen: sie geht erst nach einem Tipp oder als einzige Sache der Morgen-Nachricht hinaus, core.fn_chat_prompt_recall_id)}.
--   Rueckgabe {ok:true, prompt_id} | {ok:false, reason}. Hinaus geht die Zeile mit core.fn_next_chat_prompt {notice:true}.
--   VOLATILE, SECURITY DEFINER, search_path gepinnt; Grant an jede <pkg>_rw in core.fn_provision_package_roles.
--   Familie: core.fn_chat_prompt_items(p_chat, p_kind) (READ, DEFINER) — die payload.items aller wartenden oder offenen Fragen
--     einer Paket-Art im Chat (jsonb-Array; leer bei fremder Art wie oben foreign_kind): ein Paket schickt so nichts doppelt,
--     was gerade gefragt ist, und bietet es wieder an, sobald die Frage beantwortet, ueberholt oder zurueckgetreten (parked_at) ist.
--   Tests: tests/db/core/test_chat_prompts.sql, tests/db/cross/test_role_permissions.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_queue_package_prompt(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_kind  text := COALESCE(p->>'kind', '');
    v_chat  text := COALESCE(p->>'chat_id', '');
    v_agent text := COALESCE(p->>'agent', '');
    v_pkg   text;
    v_role  text := session_user;
    v_pid   text;
    v_id    bigint;
    v_in_run boolean := COALESCE((p->>'in_run')::boolean, false);
    v_resume boolean := COALESCE((p->>'resume')::boolean, false);
    v_drop     boolean := COALESCE((p->>'drop_lost')::boolean, false);
    v_prep   boolean := COALESCE((p->>'prepared')::boolean, false);
    v_dropped jsonb;
BEGIN
    SELECT k.package INTO v_pkg FROM core.prompt_kinds k WHERE k.kind = v_kind;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_kind');
    END IF;
    -- current_user ist im DEFINER-Koerper der Eigentuemer; die aufrufende Rolle steht in session_user bzw. nach
    -- SET ROLE im Test in current_setting('role').
    IF current_setting('role', true) IS NOT NULL AND current_setting('role', true) <> 'none' THEN
        v_role := current_setting('role', true);
    END IF;
    IF v_role ~ '_rw$' AND v_role <> v_pkg || '_rw' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'foreign_kind');
    END IF;
    IF NOT core.fn_chat_id_ok(v_chat) OR v_agent !~ '^agent\.[a-z][a-z0-9_]*$'
       OR jsonb_typeof(COALESCE(p->'options', 'null')) <> 'array' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid_input');
    END IF;
    -- text ist der reservierte Knopf "Als Text zeigen" einer Frage mit Bild (core.fn_answer_chat_prompt)
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(p->'options') o WHERE o->>'key' = 'text') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid_input');
    END IF;
    v_pid := core.fn_chat_person(v_chat)->>'person_id';
    IF v_pid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid_chat');
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('chat_prompt:' || v_chat));
    -- vor jedem Ausstieg, damit auch ein Lauf ohne eigene Meldung aufraeumt; laeuft noch ein Lauf in diesem Chat, kann er noch senden
    IF NOT EXISTS (SELECT 1 FROM agent.thinking_lease t WHERE t.chat_id::text = v_chat AND t.expires_at > now()) THEN
        UPDATE agent.chat_prompts c SET status = 'queued', payload = c.payload || jsonb_build_object('parked_at', clock_timestamp())
         WHERE c.chat_id = v_chat AND c.status IN ('open', 'queued') AND (c.kind <> v_kind OR NOT (v_resume OR v_drop)) AND NOT c.payload ? 'parked_at'
           AND core.fn_chat_prompt_lost(c, now())
           AND EXISTS (SELECT 1 FROM core.prompt_kinds k WHERE k.kind = c.kind AND k.package <> 'core');
    END IF;
    IF v_drop THEN
        WITH d AS (
            UPDATE agent.chat_prompts c SET status = 'superseded', decided_at = clock_timestamp()
             WHERE c.chat_id = v_chat AND c.kind = v_kind AND core.fn_chat_prompt_lost(c, now())
            RETURNING c.payload)
        SELECT COALESCE(jsonb_agg(d.payload), '[]'::jsonb) INTO v_dropped FROM d;
        RETURN jsonb_build_object('ok', false, 'reason', 'none', 'dropped', v_dropped);
    END IF;
    IF v_resume THEN
        SELECT c.id INTO v_id FROM agent.chat_prompts c
         WHERE c.chat_id = v_chat AND c.kind = v_kind AND core.fn_chat_prompt_lost(c, now())
         ORDER BY c.id DESC LIMIT 1;
        IF v_id IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'none');
        END IF;
    END IF;
    -- in_run: ein Tool im laufenden Lauf dieses Chats (der Orchestrator sendet die Frage am Laufende per send_next); der eigene
    -- Denk-Schalter zaehlt dann nicht, dafuer jede offene Frage (die neue Zeile kaeme sonst erst nach deren Antwort).
    IF NOT v_prep AND (EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.chat_id = v_chat
                AND c.id IS DISTINCT FROM v_id AND NOT c.payload ? 'parked_at'
                AND (c.status = 'queued' OR (c.status = 'open'
                     -- eine gesendete Meldung ohne Knoepfe wartet auf nichts; die Antwort dieses Laufs raeumt sie weg (core.fn_next_chat_prompt)
                     AND NOT (v_in_run AND c.sent_at IS NOT NULL AND c.options = '[]'::jsonb AND COALESCE(c.card->'extra_buttons', '[]'::jsonb) = '[]'::jsonb)
                     AND (v_in_run OR COALESCE(c.sent_at, c.created_at) > core.fn_advisor_hot_since()))))
       OR (NOT v_in_run
           AND EXISTS (SELECT 1 FROM agent.thinking_lease t WHERE t.chat_id::text = v_chat AND t.expires_at > now()))
       OR EXISTS (SELECT 1 FROM agent.advisor_plans ap
                   WHERE ap.status = 'draft' AND ap.updated_at > core.fn_advisor_hot_since()
                     AND (ap.person_id = v_pid
                          OR (ap.person_id IS NULL AND core.fn_chat_person(v_chat)->>'role' = 'owner')))) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'busy');
    END IF;
    IF v_resume THEN
        RETURN jsonb_build_object('ok', true, 'prompt_id', v_id);
    END IF;
    UPDATE agent.chat_prompts c SET status = 'superseded', decided_at = clock_timestamp()
     WHERE c.chat_id = v_chat AND c.kind = v_kind AND c.status = 'queued' AND c.payload ? 'parked_at'
       AND (c.payload->>'subject' = p->'payload'->>'subject' OR (v_in_run AND p->'payload'->>'subject' IS NULL));
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, card, options, payload)
    VALUES (v_chat, v_pid, v_agent, v_kind, COALESCE(p->'card', '{}'::jsonb), p->'options', COALESCE(p->'payload', '{}'::jsonb)
            || CASE WHEN v_prep THEN jsonb_build_object('prepared', true, 'parked_at', clock_timestamp()) ELSE '{}'::jsonb END)
    RETURNING id INTO v_id;
    RETURN jsonb_build_object('ok', true, 'prompt_id', v_id);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_queue_package_prompt(jsonb) FROM public;

CREATE OR REPLACE FUNCTION core.fn_chat_prompt_items(p_chat text, p_kind text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_role text := session_user;
    v_pkg  text;
BEGIN
    SELECT k.package INTO v_pkg FROM core.prompt_kinds k WHERE k.kind = p_kind;
    IF current_setting('role', true) IS NOT NULL AND current_setting('role', true) <> 'none' THEN
        v_role := current_setting('role', true);
    END IF;
    IF v_pkg IS NULL OR (v_role ~ '_rw$' AND v_role <> v_pkg || '_rw') THEN
        RETURN '[]'::jsonb;
    END IF;
    RETURN COALESCE((SELECT jsonb_agg(i) FROM agent.chat_prompts c
                       CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(c.payload->'items') = 'array'
                                                                    THEN c.payload->'items' ELSE '[]'::jsonb END) AS x(i)
                      WHERE c.chat_id = p_chat AND c.kind = p_kind AND c.status IN ('queued', 'open')
                        AND NOT c.payload ? 'parked_at'), '[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_chat_prompt_items(text, text) FROM public;
