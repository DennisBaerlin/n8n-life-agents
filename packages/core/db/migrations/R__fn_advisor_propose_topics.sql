-- ============================================================
-- agent.fn_advisor_propose_topics(p) — Themen eines Plan-Teils als Karte vorschlagen (WRITE: agent.chat_prompts; kleine Aenderung: auch der Entwurf)
--   Das Werkzeug tool_propose_plan_topics (ohne Gate) legt
--   die Themen als offene Frage der Art topic an; erst der Tipp [Übernehmen] speichert (agent.fn_prompt_answer_topic), und
--   zwar genau die Themen dieser Zeile. Der Plan selbst bleibt bis dahin unberuehrt.
--   Probelauf: jedes Thema laeuft der Reihe nach durch agent.fn_advisor_save_section (alle Gesetze: Key, Laenge, why,
--   offene Punkte, Schriftzeichen, Aufgaben, Rechte) und wird danach vollstaendig zurueckgerollt (auch ein neu angelegter
--   Entwurf). Die erste Ablehnung kommt unveraendert mit topic_index (1-basiert) zurueck, es entsteht keine Zeile.
--   Kleine Aenderung am gueltigen Plan (Owner, ohne full_review, nach dem Speichern Phase change): eine Themen-Karte vor der Schlussfrage
--     waere eine zweite Frage zur selben Sache. Darum bleiben die Themen im Entwurf (er gilt noch nicht), und die Schlussfrage
--     (agent.fn_advisor_propose_change) kommt sofort. Entweder steht danach eine vollstaendige Frage da, oder nichts ist gespeichert:
--     Ablehnung -> zurueck an den Berater, die alte Karte bleibt; kein Unterschied zum gueltigen Plan -> Entwurf geloescht,
--     cards 0; Wortlaut aller Aenderungen zu lang fuer eine Karte -> too_long, der Berater kuerzt (auf Karten verteilt laegen Themen
--     ausserhalb des Entwurfs, und ein Ja koennte ein mitgenommenes ohne seinen Anlass gelten lassen). Andere Lage (jemand ausser dem
--     Owner, der Entwurf fuellt Luecken des Plans und dem Plan fehlt noch etwas oder nicht alles passt auf eine Karte) -> Themen-Karten wie sonst, dann ein Teil je Aufruf und kein restore.
--     Ein Aufruf darf Themen mehrerer Teile tragen (section_key am Thema), gespeichert wird alles oder nichts; ein weiterer Aufruf kommt
--     auf dieselbe Karte dazu.
--   Eingabe p: {domain, chat_id (Identitaet, nie LLM), section_key, topics (Array oder JSON-String, 1..8 Objekte je {topic,
--     content|section_content, why?, open_points?, resolves?, replaces_topic?, remove?, handoff_tasks?, section_data?} — die Felder von
--     fn_advisor_save_section; bei einer kleinen Aenderung auch section_key? (sein Teil, Vorgabe der des Aufrufs) und reason? (1..120
--     Zeichen: warum sie dieses Thema mitnimmt; beim Streichen ersetzt er ein leeres content, beides darf dort fehlen), restore? (true = die Aenderung
--     dieses Themas zuruecknehmen, agent.fn_advisor_undo_topics; nur topic und section_key zaehlen)), one_card (bool: alle Themen in einer Karte, z. B. Bestandsplan "Stimmt so"), more_in_part (bool:
--     im selben Teil folgen weitere Themen; der Auftrag nach dem letzten Tipp lautet dann "weitere Themen dieses Teils"), full_review
--     (bool: der Nutzer will den ganzen gueltigen Plan durchgehen; der Tipp merkt es am Entwurf, advisor_plans.full_review), dazu fuer
--     die Schlussfrage einer kleinen Aenderung check_findings, reminders, declined, retire (agent.fn_advisor_publish_plan)}.
--   Karten: ohne one_card je Thema eine Zeile (ein Stapel, ord), sonst eine; Spezifikation Kopf core.prompt.topic_head {k, m,
--     section} (Teil k von m aus core.fn_advisor_parts; bei einer kleinen Aenderung am gueltigen Plan core.prompt.topic_head_change), ein gestrichenes Thema mit core.prompt.topic_remove, auf der ersten Karte "Stand heute" (facts), Text, aufklappbar Warum,
--     je Aufgabe core.prompt.topic_enter_later (im Probelauf zurueckgestellt: core.prompt.topic_enter_deferred), je neuem
--     offenen Punkt core.prompt.topic_open_point, Hinweis
--     core.prompt.topic_hint; Knoepfe accept/note. Eine Karte ueber 3500 Zeichen Inhalt -> code too_long (Telegram 4096).
--   Ersetzt: die offene Frage desselben Agenten (Art topic, choice oder plan_change) samt wartendem Rest ihres Stapels, dazu alle
--     wartenden Themen-Karten des Agenten im Chat (superseded). Ein offener Pruefpunkt (Art finding) des Agenten wartet dahinter.
--   Rueckgabe {ok:true, plan_id (bestehender Entwurf oder null), prompt_ids, cards, deferred_entries [{text, reason}] (zurueckgestellte
--     Eintraege des Probelaufs, reason = Katalog <paket>.handoff.blocked.<code> in der Sprache der Person)},
--     bei einer kleinen Aenderung dazu saved und next (cards 0: was der Berater sagen soll) | {ok:false, code, reason, topic_index?,
--     …Felder der Ablehnung}; codes: invalid_input, invalid_topics, unknown_domain, unknown_chat, too_long (bei einer kleinen Aenderung mit
--     max, length = Zeichen aller geaenderten Texte zusammen), reason_too_long {max, length}, one_part und restore_not_here (Themen mehrerer
--     Teile bzw. restore, wo Themen-Karten kommen; restore auch bei einem Entwurf ohne draft_steps) + alle von fn_advisor_save_section und agent.fn_advisor_undo_topics; bei einer kleinen Aenderung die von agent.fn_advisor_publish_plan (ohne eigenen Code: publish_rejected). Echte Fehler (RAISE) gehen durch.
--   Familie: agent.fn_prompt_answer_topic(p) = answer_fn der Art topic (Tipp accept): speichert alle Themen der Zeile in
--     einer Transaktion (eines abgelehnt -> keines, Zeile superseded, {ok:false, then:'continue', continue:{agent, as:'task',
--     text}} mit dem Grund); ok -> append core.prompt.button.accept_done, then 'next' solange im Chat noch Fragen warten (ein Hinweis
--     zaehlt nicht: er kann beim Auffrischen wegfallen, dann stuende das Gespraech still; er kommt, sobald keine Themen-Karte mehr wartet), sonst
--     'continue' mit festem Auftrag an den Berater (Phase change: die eine Frage ueber tool_publish_plan, kein weiterer Teil).
--   Familie: agent.fn_prompt_save_failed(p_id, p_lang, p_task) -> Antwort einer answer_fn, deren Speichern abgelehnt wurde: die Zeile ist
--     superseded, der Tippende bekommt einen Hinweis, ihr Berater den Auftrag p_task (Grund und was zu korrigieren ist).
--   VOLATILE, INVOKER (Host-Rolle des Werkzeugs bzw. des Dispatchers), search_path gepinnt.
--   Tests: tests/db/core/test_fn_advisor_propose_topics.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_advisor_propose_topics(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_domain  text := NULLIF(btrim(COALESCE(p->>'domain', '')), '');
    v_chat    text := COALESCE(p->>'chat_id', '');   -- clone-lint: ok nur dieselben Eingaben, die Logik ist eine andere
    v_key     text := btrim(COALESCE(p->>'section_key', ''));
    v_one     boolean := COALESCE(NULLIF(p->>'one_card', '')::boolean, false);
    v_more    boolean := COALESCE(NULLIF(p->>'more_in_part', '')::boolean, false);
    v_full    boolean := COALESCE(NULLIF(p->>'full_review', '')::boolean, false);
    v_small   boolean;                -- Ergaenzung am gueltigen Plan: kein "Teil k von m"
    v_q       jsonb;                  -- Schlussfrage einer kleinen Aenderung, NULL = Themen-Karten
    v_topics  jsonb;
    v_norm    jsonb;                  -- die Themen genau so, wie der Tipp sie speichert
    v_saved   jsonb := '[]'::jsonb;   -- Probelauf-Ergebnisse je Thema (Ids neuer offener Punkte)
    v_fail    jsonb;
    v_t       jsonb;
    v_r       jsonb;
    v_u       jsonb;                  -- zurueckgenommene Themen
    v_agent   text;
    v_pkg     text;
    v_pid     text;
    v_lang    text;
    v_parts   jsonb;
    v_k       int;
    v_sect    text;
    v_label   text;
    v_why     text;
    v_plan    int;
    v_batch   uuid := gen_random_uuid();
    v_defer   jsonb;
    v_groups  jsonb;
    v_g       jsonb;
    v_lines   jsonb;
    v_ids     jsonb := '[]'::jsonb;
    v_id      bigint;
    i         int;
    gi        int := 0;
BEGIN
    IF v_domain IS NULL OR NOT core.fn_chat_id_ok(v_chat) OR v_key = '' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_input', 'reason', 'domain, chat_id and section_key are required');
    END IF;
    BEGIN
        v_topics := core.fn_jsonb_list(p->'topics');
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_topics', 'reason', 'topics must be a JSON array of topic objects');
    END;
    IF jsonb_array_length(v_topics) NOT BETWEEN 1 AND 8
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_topics) t WHERE jsonb_typeof(t) <> 'object') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_topics',
            'reason', 'topics must list 1-8 objects {topic, content, …}: one object per topic of this part');
    END IF;
    SELECT a.advisor_agent, a.package INTO v_agent, v_pkg
      FROM core.advisors a WHERE a.domain = regexp_replace(v_domain, '^__e2e_(.+)__$', '\1');
    IF v_agent IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'unknown_domain', 'reason', 'domain has no advisor');
    END IF;
    v_pid := core.fn_chat_person(v_chat)->>'person_id';
    IF v_pid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'unknown_chat', 'reason', 'chat is not a known person');
    END IF;
    v_lang := agent.fn_person_lang(v_pid)->>'lang';

    -- Normalform je Thema = Eingabe von fn_advisor_save_section (content -> section_content). Ein Streichen traegt nur, was das
    -- Speichern davon nutzt: die Karte zeigte sonst Eintraege und Punkte, die nie entstehen.
    SELECT jsonb_agg((CASE WHEN lower(btrim(COALESCE(x.t->>'restore', ''))) = 'true' THEN jsonb_build_object('topic', x.t->'topic', 'restore', true)
                           WHEN x.drop
                           THEN (SELECT jsonb_object_agg(k, v) FROM jsonb_each(x.t) e(k, v) WHERE k IN ('topic', 'remove', 'resolves'))
                           ELSE x.t - 'domain' - 'chat_id' - 'content' - 'reason' - 'restore' END
                      || CASE WHEN x.reason IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('reason', x.reason) END
                      || jsonb_build_object('section_key', COALESCE(NULLIF(btrim(COALESCE(x.t->>'section_key', '')), ''), v_key),
                             'section_content', COALESCE(CASE WHEN x.drop AND btrim(COALESCE(x.t->>'content', x.t->>'section_content', '')) = '' THEN x.reason END,
                                                         x.t->>'content', x.t->>'section_content', ''))) ORDER BY x.n)
      INTO v_norm FROM (SELECT t, n, lower(btrim(COALESCE(t->>'remove', ''))) = 'true' AS drop,
                              NULLIF(btrim(regexp_replace(COALESCE(t->>'reason', ''), '\s+', ' ', 'g')), '') AS reason
                         FROM jsonb_array_elements(v_topics) WITH ORDINALITY AS y(t, n)) x;
    SELECT jsonb_build_object('ok', false, 'code', 'reason_too_long', 'max', 120, 'length', length(t->>'reason'), 'topic_index', n,
               'reason', 'reason must be at most 120 characters: one short clause why this topic has to change too') INTO v_fail
      FROM jsonb_array_elements(v_norm) WITH ORDINALITY AS x(t, n) WHERE length(t->>'reason') > 120 ORDER BY n LIMIT 1;
    IF v_fail IS NOT NULL THEN
        RETURN v_fail;
    END IF;

    PERFORM agent.fn_prompt_lock_cards(v_chat, v_agent);
    -- Der Reihe nach speichern (spaetere Themen sehen fruehere); bleibt es nicht bei einer Schlussfrage, war es ein Probelauf.
    BEGIN
        IF jsonb_path_exists(v_norm, '$[*].restore') THEN
            v_u := agent.fn_advisor_undo_topics(jsonb_build_object('domain', v_domain, 'chat_id', v_chat, 'topics', v_norm));
            IF v_u IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = 'LA001', MESSAGE = 'propose_topics no restore';
            END IF;
            v_norm := COALESCE(v_u->'topics', v_norm);
            v_fail := CASE WHEN (v_u->>'ok')::boolean IS NOT TRUE THEN v_u END;
        END IF;
        FOR i IN 0 .. CASE WHEN v_fail IS NULL THEN jsonb_array_length(v_norm) ELSE 0 END - 1 LOOP
            v_t := (v_norm->i) || jsonb_build_object('domain', v_domain, 'chat_id', v_chat);
            v_r := CASE WHEN v_t ? 'restore' THEN v_u ELSE agent.fn_advisor_save_section(v_t) END;
            IF (v_r->>'ok')::boolean IS NOT TRUE THEN
                v_fail := v_r || jsonb_build_object('topic_index', i + 1);
                EXIT;
            END IF;
            v_saved := v_saved || jsonb_build_array(v_r);
        END LOOP;
        IF v_fail IS NULL AND NOT v_full THEN
            v_q := agent.fn_advisor_ask_saved_change(p || jsonb_build_object('domain', v_domain, 'chat_id', v_chat, 'one_part', v_u IS NULL AND (SELECT count(DISTINCT t->>'section_key') = 1 FROM jsonb_array_elements(v_norm) t),
                       'only_restore', NOT jsonb_path_exists(v_norm, '$[*] ? (!exists(@.restore))')), v_agent, (v_saved->-1->>'plan_id')::int);
        END IF;
        IF (v_q->>'saved') IS NULL THEN
            RAISE EXCEPTION USING ERRCODE = 'LA001', MESSAGE = 'propose_topics dry run';
        END IF;
    EXCEPTION WHEN SQLSTATE 'LA001' THEN
        NULL;
    END;
    IF v_fail IS NOT NULL OR (v_q->>'ok')::boolean = false THEN
        RETURN COALESCE(v_fail, v_q);
    END IF;
    -- "geht noch nicht": Eintraege, die das Speichern zurueckstellte, mit dem Satz des Pakets (der Berater sagt es in einem Satz)
    v_defer := COALESCE((SELECT jsonb_agg(jsonb_build_object('text', d->>'text',
                                    'reason', core.fn_ui_text(v_pkg || '.handoff.blocked.' || (d->>'blocked_code'), v_lang)) ORDER BY s.n, d.n)
                           FROM jsonb_array_elements(v_saved) WITH ORDINALITY AS s(r, n),
                                jsonb_array_elements(COALESCE(s.r->'deferred', '[]'::jsonb)) WITH ORDINALITY AS d(d, n)), '[]'::jsonb);
    IF v_q IS NOT NULL THEN
        RETURN v_q || jsonb_build_object('deferred_entries', v_defer);
    END IF;

    IF jsonb_path_exists(v_norm, '$[*].restore') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'restore_not_here',
            'reason', 'restore does not work on this draft: send the topic exactly as in the published plan, with content, why, section_data and handoff_tasks ([] when it had no entry there), and close open points the draft added to it with resolves; if the draft renamed it, under its published label with replaces_topic = its label in the draft; or remove if the published plan does not have it');
    ELSIF (SELECT count(DISTINCT t->>'section_key') FROM jsonb_array_elements(v_norm) t) > 1 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'one_part',
            'reason', 'here every part has its own cards: send only the topics of one part in this call, the next part follows after the tap');
    END IF;
    v_key := v_norm->0->>'section_key';

    v_parts := core.fn_advisor_parts(v_domain);
    SELECT (e->>'n')::int INTO v_k FROM jsonb_array_elements(v_parts) e WHERE e->>'section_key' = v_key;
    SELECT ap.id INTO v_plan FROM agent.advisor_plans ap
     WHERE ap.domain = v_domain AND ap.status = 'draft' AND (ap.person_id IS NULL OR ap.person_id = v_pid)
     ORDER BY ap.person_id NULLS LAST LIMIT 1;
    v_sect  := core.fn_ui_text(v_pkg || '.plan_section.' || v_key, v_lang);
    v_small := NOT v_full AND core.fn_advisor_progress(jsonb_build_object('domain', v_domain, 'chat_id', v_chat))->>'scope' = 'change';

    -- Karten: ohne one_card je Thema eine Gruppe, sonst eine Gruppe mit allen Themen.
    v_groups := CASE WHEN v_one THEN jsonb_build_array((SELECT jsonb_agg(n - 1 ORDER BY n) FROM generate_series(1, jsonb_array_length(v_norm)) n))
                     ELSE (SELECT jsonb_agg(jsonb_build_array(n - 1) ORDER BY n) FROM generate_series(1, jsonb_array_length(v_norm)) n) END;
    FOR v_g IN SELECT e FROM jsonb_array_elements(v_groups) e LOOP
        gi := gi + 1;
        -- Grob wie gerendert: Texte, Aufgaben- und Offen-Zeilen je Thema plus Platz fuer Kopf, "Stand heute" (bis 6 Zeilen) und Hinweis.
        IF (SELECT sum(length(COALESCE(v_norm->(x #>> '{}')::int->>'section_content', '')) + length(COALESCE(v_norm->(x #>> '{}')::int->>'why', ''))
                       + length(concat(v_norm->(x #>> '{}')::int->>'topic', v_norm->(x #>> '{}')::int->>'reason')) + 120
                       + COALESCE((SELECT sum(length(COALESCE(h->>'text', '')) + 40) FROM jsonb_array_elements(core.fn_jsonb_list(v_norm->(x #>> '{}')::int->'handoff_tasks')) h), 0)
                       + COALESCE((SELECT sum(length(COALESCE(o->>'text', o #>> '{}', '')) + 20) FROM jsonb_array_elements(core.fn_jsonb_list(v_norm->(x #>> '{}')::int->'open_points')) o), 0))
              FROM jsonb_array_elements(v_g) x) + 500 > 3500 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'too_long',
                'reason', 'the card is longer than one Telegram message: shorten the topics or send them without one_card');
        END IF;
    END LOOP;

    PERFORM agent.fn_prompt_replace_topics(v_chat, v_agent);

    gi := 0;
    FOR v_g IN SELECT e FROM jsonb_array_elements(v_groups) e LOOP
        gi := gi + 1;
        v_lines := jsonb_build_array(CASE WHEN v_small
            THEN jsonb_build_object('kind', 'head', 'key', 'core.prompt.topic_head_change',
                     'params', jsonb_build_object('plan', core.fn_ui_text(v_pkg || '.plan.name', v_lang), 'section', v_sect))
            ELSE jsonb_build_object('kind', 'head', 'key', 'core.prompt.topic_head',
                     'params', jsonb_build_object('k', v_k, 'm', jsonb_array_length(v_parts), 'section', v_sect)) END);
        IF gi = 1 THEN
            v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'facts', 'domain', v_domain, 'section_key', v_key));
        END IF;
        IF jsonb_array_length(v_g) > 1 THEN
            v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'label', 'key', 'core.prompt.topic_keep_many'));
        END IF;
        FOR i IN SELECT (x #>> '{}')::int FROM jsonb_array_elements(v_g) x LOOP
            v_t := v_norm->i;
            v_label := COALESCE(NULLIF(btrim(COALESCE(v_t->>'topic', '')), ''), v_sect);   -- ohne Thema gilt der Vorschlag dem Abschnitt
            v_why := CASE WHEN v_small THEN ' (' || rtrim(v_t->>'reason', ' .') || ')' END;
            v_lines := v_lines
                || CASE WHEN lower(btrim(COALESCE(v_t->>'remove', ''))) = 'true'
                        THEN jsonb_build_array(jsonb_build_object('kind', 'label', 'key', 'core.prompt.topic_remove',
                                 'params', jsonb_build_object('topic', v_label)))
                        WHEN jsonb_array_length(v_g) > 1 THEN jsonb_build_array(jsonb_build_object('kind', 'label', 'text', concat(v_label, v_why)))
                        ELSE jsonb_build_array(jsonb_build_object('kind', 'label', 'key', 'core.prompt.topic_keep',
                                 'params', jsonb_build_object('topic', concat(v_label, v_why)))) END
                || CASE WHEN btrim(v_t->>'section_content') = '' THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('kind', 'text', 'text', v_t->>'section_content')) END
                || CASE WHEN NULLIF(btrim(COALESCE(v_t->>'why', '')), '') IS NOT NULL
                        THEN jsonb_build_array(jsonb_build_object('kind', 'expand', 'title_key', 'core.prompt.topic_why', 'text', btrim(v_t->>'why')))
                        ELSE '[]'::jsonb END
                -- was die Vorpruefung im Probelauf zurueckstellte, verspricht die Karte nicht als "tragen wir am Ende ein".
                -- Zuordnung ueber die Stelle: der Probelauf liefert je Aufgabe genau eine handoff_planned-Zeile in Aufgaben-Folge
                || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'text',
                                                  'key', CASE WHEN (SELECT c.l->>'value'
                                                                      FROM (SELECT l, row_number() OVER (ORDER BY ln) AS rn
                                                                              FROM jsonb_array_elements(COALESCE(v_saved->i->'card_lines', '[]'::jsonb))
                                                                                   WITH ORDINALITY AS cl(l, ln)
                                                                             WHERE l->>'value' IN ('core.hitl.handoff_planned', 'core.hitl.handoff_planned_deferred')) c
                                                                     WHERE c.rn = y.n) = 'core.hitl.handoff_planned_deferred'
                                                              THEN 'core.prompt.topic_enter_deferred' ELSE 'core.prompt.topic_enter_later' END,
                                                                 'params', jsonb_build_object('text', btrim(h->>'text'))) ORDER BY n)
                               FROM jsonb_array_elements(core.fn_jsonb_list(v_t->'handoff_tasks')) WITH ORDINALITY AS y(h, n)), '[]'::jsonb)
                || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'text', 'key', 'core.prompt.topic_open_point',
                                                                 'params', jsonb_build_object('text', CASE WHEN jsonb_typeof(o) = 'object' THEN btrim(o->>'text') ELSE btrim(o #>> '{}') END)) ORDER BY n)
                               FROM jsonb_array_elements(core.fn_jsonb_list(v_t->'open_points')) WITH ORDINALITY AS y(o, n)), '[]'::jsonb);
        END LOOP;
        v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'hint', 'key', 'core.prompt.topic_hint'));
        INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, plan_id, batch_id, ord, status, card, options, payload)
        VALUES (v_chat, v_pid, v_agent, 'topic', v_plan, v_batch, gi, 'queued', jsonb_build_object('lines', v_lines),
                '[{"key":"accept","label_key":"core.prompt.button.accept"},{"key":"note","label_key":"core.prompt.button.note"}]'::jsonb,
                jsonb_build_object('domain', v_domain, 'section_key', v_key, 'more_in_part', v_more, 'full_review', v_full,
                    'topics', (SELECT jsonb_agg((v_norm->((x #>> '{}')::int)) - 'section_key') FROM jsonb_array_elements(v_g) x),
                    'label', v_key || ': ' || (SELECT string_agg(COALESCE(NULLIF(btrim(v_norm->((x #>> '{}')::int)->>'topic'), ''), v_sect), ', ') FROM jsonb_array_elements(v_g) x)))
        RETURNING id INTO v_id;
        v_ids := v_ids || to_jsonb(v_id);
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'plan_id', v_plan, 'prompt_ids', v_ids, 'cards', jsonb_array_length(v_ids), 'deferred_entries', v_defer);
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_propose_topics(jsonb) FROM public;

CREATE OR REPLACE FUNCTION agent.fn_prompt_replace_topics(p_chat text, p_agent text)
RETURNS void
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_open agent.chat_prompts%ROWTYPE;
BEGIN
    SELECT * INTO v_open FROM agent.chat_prompts
     WHERE chat_id = p_chat AND status = 'open' AND agent = p_agent AND kind IN ('topic', 'choice', 'plan_change') FOR UPDATE;
    IF FOUND THEN
        UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp()
         WHERE id = v_open.id OR (v_open.kind = 'topic' AND batch_id = v_open.batch_id AND status = 'queued');
    END IF;
    UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp()
     WHERE chat_id = p_chat AND agent = p_agent AND kind IN ('topic', 'plan_change') AND status = 'queued';
    -- Ein offener Pruefpunkt tritt zurueck und kommt nach den Themen von selbst wieder: sonst ginge er statt der neuen Karte noch
    -- einmal hinaus. Ohne parked_at: sein Gespraech laeuft gerade.
    UPDATE agent.chat_prompts SET status = 'queued'
     WHERE chat_id = p_chat AND agent = p_agent AND kind = 'finding' AND status = 'open';
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_prompt_replace_topics(text, text) FROM public;

CREATE OR REPLACE FUNCTION agent.fn_prompt_answer_topic(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_row  jsonb := p->'prompt';
    v_pay  jsonb := p->'prompt'->'payload';
    v_lang text  := p->>'lang';
    v_chat text  := p->>'chat_id';
    v_r    jsonb;
    v_err  jsonb;
    v_plan int;
    i      int;
BEGIN
    IF p->>'key' IS DISTINCT FROM 'accept' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option');
    END IF;
    BEGIN
        FOR i IN 0 .. jsonb_array_length(COALESCE(v_pay->'topics', '[]'::jsonb)) - 1 LOOP
            v_r := agent.fn_advisor_save_section(jsonb_build_object('domain', v_pay->>'domain', 'chat_id', v_chat,
                                                                    'section_key', v_pay->>'section_key') || (v_pay->'topics'->i));
            IF (v_r->>'ok')::boolean IS NOT TRUE THEN
                v_err := v_r || jsonb_build_object('topic_index', i + 1);
                RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'topic save rejected';
            END IF;
            v_plan := (v_r->>'plan_id')::int;
        END LOOP;
    EXCEPTION WHEN SQLSTATE 'LA002' THEN
        RETURN agent.fn_prompt_save_failed((v_row->>'id')::bigint, v_lang,
            format('Saving the topic card for part %s failed (topic %s, %s): %s Propose the topics again, corrected.',
                   v_pay->>'section_key', v_err->>'topic_index', COALESCE(v_err->>'code', 'rejected'), v_err->>'reason'));
    END;
    IF (v_pay->>'full_review')::boolean THEN
        UPDATE agent.advisor_plans SET full_review = true WHERE id = v_plan AND NOT full_review;
    END IF;
    IF EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.chat_id = v_chat AND c.status = 'queued' AND c.kind <> 'hint' AND c.id <> (v_row->>'id')::bigint
                  AND c.agent = v_row->>'agent' AND NOT c.payload ? 'parked_at') THEN
        RETURN jsonb_build_object('ok', true, 'append', core.fn_ui_text('core.prompt.button.accept_done', v_lang), 'then', 'next');
    END IF;
    RETURN jsonb_build_object('ok', true, 'append', core.fn_ui_text('core.prompt.button.accept_done', v_lang), 'then', 'continue',
        'continue', jsonb_build_object('agent', v_row->>'agent', 'as', 'task',
            'text', format('The user accepted the topic card for part %s (%s). %s',
                           v_pay->>'section_key', (SELECT string_agg(t->>'topic', ', ') FROM jsonb_array_elements(v_pay->'topics') t),
                           CASE WHEN COALESCE((v_pay->>'more_in_part')::boolean, false)
                                THEN 'Propose the remaining topics of the same part now.'
                                WHEN core.fn_advisor_progress(jsonb_build_object('domain', v_pay->>'domain', 'chat_id', v_chat))->>'phase' = 'change'
                                THEN 'This is a small change to the published plan: never go on to another part. If the user already asked for a further '
                                     || 'change that is not on a card yet, propose that one; otherwise call tool_publish_plan now, it shows one card that '
                                     || 'asks whether the change applies. Write nothing else.'
                                ELSE 'Continue the plan conversation with the next step.' END)));
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_prompt_answer_topic(jsonb) FROM public;

CREATE OR REPLACE FUNCTION agent.fn_prompt_save_failed(p_id bigint, p_lang text, p_task text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_agent text;
BEGIN
    UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp() WHERE id = p_id RETURNING agent INTO v_agent;
    RETURN jsonb_build_object('ok', false, 'reason', 'save_failed', 'toast', core.fn_ui_text('core.toast.prompt_save_failed', p_lang),
        'then', 'continue', 'continue', jsonb_build_object('agent', v_agent, 'as', 'task', 'text', p_task));
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_prompt_save_failed(bigint, text, text) FROM public;
