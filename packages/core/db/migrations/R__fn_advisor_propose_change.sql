-- ============================================================
-- agent.fn_advisor_propose_change(p) — kleine Aenderung am gueltigen Plan: die eine Frage „gelten lassen?“ (WRITE: agent.chat_prompts,
--   am Plan nur das einmalige Auffuellen, agent.fn_advisor_fill_draft)
--   Rufen agent.fn_advisor_propose_topics gleich nach dem Speichern und tool_publish_plan vor seiner Bestaetigungskarte. In der Phase
--   change (core.fn_advisor_progress) und mit mindestens einer Aenderung (Text: agent.fn_advisor_plan_changes, oder ein im Entwurf
--   vereinbarter Eintrag) legt sie statt der Karte eine offene Frage der Art plan_change an; der Tipp
--   [Ja] veroeffentlicht genau diesen Stand. Sonst handled:false: der Aufrufer geht seinen bisherigen Weg. Auch fuer jeden ausser
--   dem Owner: dessen Plan bestaetigt weiter die Karte mit ihrer Freigabe-Stufe (approval_matrix owner_only).
--   Eingabe p: dieselben Felder wie agent.fn_advisor_publish_plan, ergaenzt um die Erinnerungen der vorigen Frage
--     (agent.fn_advisor_change_params); sie liegen im payload (params) und gelten beim Tipp. Vorher laeuft
--     die Veroeffentlichung als Probelauf: ihre Ablehnung kommt unveraendert zurueck, es entsteht keine Frage.
--   Karte: Kopf, ein Satz (ein Thema fertig | faellt weg | n Aenderungen mit Liste, mitgenommene Themen je Zeile mit ihrem Grund; keiner, wenn nur ein Eintrag neu ist), Erinnerungen
--     und bewusst offene Funde des Probelaufs, die im Entwurf vereinbarten und die wegfallenden Eintraege, offene Punkte der geaenderten Themen, Wortlaut
--     neuer und geaenderter Themen zum Aufklappen (nur solange die Karte in eine Nachricht passt; der Hintergrund why steht nur im
--     Plan-Dokument, der Grund gehoert schon in den Wortlaut), die Frage.
--     Knoepfe apply / note / discard. Eine fruehere Frage zum selben Entwurf und offene Antwort-Knoepfe des Beraters werden ersetzt.
--   Rueckgabe {ok:true, handled:false} | {ok:true, handled:true, prompt_id, too_long? {max, length} (der Wortlaut passt nicht und fehlt
--     auf der Karte: Zeichen aller geaenderten Texte, hoechstens und jetzt)} | {ok:false, code, reason, …}; codes: topic_card_open (eine
--     Themen-Karte wartet noch) und alle von agent.fn_advisor_publish_plan.
--   Familie: agent.fn_prompt_answer_plan_change(p {prompt (die Zeile), key, lang, chat_id}) = answer_fn der Art plan_change.
--     apply: Entwurf unveraendert (Pruefsumme) -> agent.fn_advisor_publish_plan mit der chat_id des Tippenden, dann next + rollout:true
--       (die Gefuehrte Abfolge bringt die vereinbarten Eintraege); veraendert oder abgelehnt -> Zeile superseded, Auftrag an den Berater.
--     discard -> Nachfrage (payload.role discard, Knoepfe discard_yes / back), back -> dieselbe Frage erneut.
--     note beantwortet core.fn_answer_chat_prompt (Eingabefeld, die Zeile bleibt offen).
--   Familie: agent.fn_advisor_discard_draft(p {domain, chat_id}) -> {ok:true, plan_id} | {ok:false, code: no_permission | no_draft,
--     reason}: loescht den Entwurf samt seinen geplanten Vormerkungen; vom Entwurf ersetzte des gueltigen Plans gelten wieder
--     (replaced_by_plan_id per Fremdschluessel NULL), Karten am Entwurf gehen mit ihm.
--   Familie: agent.fn_advisor_own_draft(p_domain, p_chat_id) -> {ok:true, plan_id, target} | {ok:false, code: no_permission | no_draft,
--     reason}: der Entwurf, den dieser Chat aendern darf (Rechte-Stufe und Personen-Bezug aus core.context_scopes), fuer die Transaktion
--     gesperrt; target = person_id eines persoenlichen Plans, sonst NULL.
--   VOLATILE, INVOKER (Host-Rolle des Werkzeugs bzw. des Dispatchers), search_path gepinnt.
--   Tests: tests/db/core/test_fn_advisor_propose_change.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_advisor_propose_change(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_domain text := NULLIF(btrim(COALESCE(p->>'domain', '')), '');
    v_chat   text := COALESCE(p->>'chat_id', '');   -- clone-lint: ok nur dieselben Eingaben, die Logik ist eine andere
    v_who    jsonb;
    v_pid    text;
    v_lang   text;
    v_agent  text;
    v_pkg    text;
    v_plan   agent.advisor_plans%ROWTYPE;
    v_dry    jsonb;
    v_chg    jsonb;
    v_n      int;
    v_name   jsonb;
    v_one    text;
    v_lines  jsonb;
    v_body   jsonb;
    v_tasks  jsonb;
    v_open   jsonb;
    v_args   jsonb;
    v_len    int;       -- Zeichen aller geaenderten Texte
    v_size   int;       -- ganze Karte samt Wortlaut
    v_long   boolean;
    v_id     bigint;
BEGIN
    IF v_domain IS NULL OR NOT core.fn_chat_id_ok(v_chat) THEN
        RETURN jsonb_build_object('ok', true, 'handled', false);
    END IF;
    v_who := core.fn_chat_person(v_chat);
    v_pid := v_who->>'person_id';
    IF v_who->>'role' IS DISTINCT FROM 'owner'
       OR core.fn_advisor_progress(jsonb_build_object('domain', v_domain, 'chat_id', v_chat))->>'phase' IS DISTINCT FROM 'change' THEN
        RETURN jsonb_build_object('ok', true, 'handled', false);
    END IF;
    SELECT a.advisor_agent, a.package INTO v_agent, v_pkg
      FROM core.advisors a WHERE a.domain = regexp_replace(v_domain, '^__e2e_(.+)__$', '\1');
    IF v_agent IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'handled', false);
    END IF;
    PERFORM agent.fn_prompt_lock_cards(v_chat, v_agent);
    IF EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.chat_id = v_chat AND c.agent = v_agent AND c.kind = 'topic' AND c.status IN ('open', 'queued')) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'topic_card_open',
            'reason', 'a topic card still waits for the user: write nothing, the next step follows after the tap');
    END IF;

    v_args := agent.fn_advisor_change_params((agent.fn_advisor_own_draft(v_domain, v_chat)->>'plan_id')::int, p);
    v_dry := core.fn_dry_run('agent.fn_advisor_publish_plan(jsonb)'::regprocedure, v_args);
    IF (v_dry->>'ok')::boolean IS NOT TRUE THEN
        RETURN v_dry;
    END IF;
    SELECT * INTO v_plan FROM agent.advisor_plans WHERE id = (v_dry->>'plan_id')::int FOR UPDATE;
    v_plan.interview_state := agent.fn_advisor_fill_draft(v_plan.id);
    v_lang := agent.fn_person_lang(v_pid)->>'lang';
    v_chg  := agent.fn_advisor_plan_changes(v_plan.id, v_lang);
    v_n    := jsonb_array_length(v_chg->'new') + jsonb_array_length(v_chg->'changed') + jsonb_array_length(v_chg->'removed');
    -- Eintraege: planned = in diesem Entwurf vereinbart, replaced_by_plan_id = faellt mit ihm weg. Wortgleich ersetzt = nichts anders,
    -- auch unter einem umbenannten Thema.
    WITH h AS (SELECT t.*, t.status = 'planned' AS neu, concat_ws('|', t.section_key, t.kind, lower(btrim(t.text)), t.payload) AS same
                 FROM agent.handoff_tasks t
                WHERE t.domain = v_domain AND (v_plan.person_id IS NULL OR t.person_id = v_plan.person_id)
                  AND (t.status = 'planned' OR (t.replaced_by_plan_id = v_plan.id AND t.status IN ('open', 'working', 'deferred'))))
    SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', 'text', 'params', jsonb_build_object('text', h.text),
                                  'key', CASE WHEN NOT h.neu THEN 'core.prompt.change_drop' WHEN h.blocked_code IS NULL THEN 'core.prompt.change_enter'
                                              ELSE 'core.prompt.topic_enter_deferred' END) ORDER BY h.neu DESC, h.id), '[]'::jsonb)
      INTO v_tasks FROM h WHERE NOT EXISTS (SELECT 1 FROM h o WHERE o.neu <> h.neu AND o.same = h.same);
    IF (v_chg->>'first')::boolean OR (v_n = 0 AND v_tasks = '[]'::jsonb AND COALESCE((v_dry->'sync'->>'changes')::int, 0) = 0) THEN
        RETURN jsonb_build_object('ok', true, 'handled', false);
    END IF;

    v_name := jsonb_build_object('plan', core.fn_ui_text(v_pkg || '.plan.name', v_lang));
    v_one  := COALESCE(v_chg->'new'->>0, v_chg->'changed'->>0, v_chg->'removed'->>0);
    v_lines := jsonb_build_array(jsonb_build_object('kind', 'head', 'key', 'core.prompt.change_head', 'params', v_name))
        || CASE WHEN v_n = 0 THEN '[]'::jsonb
                WHEN v_n > 1 THEN jsonb_build_array(
                         jsonb_build_object('kind', 'text', 'key', 'core.prompt.change_many', 'params', jsonb_build_object('n', v_n)))
                     || CASE WHEN jsonb_array_length(v_chg->'lines') = 1 THEN jsonb_build_array(jsonb_build_object('kind', 'text', 'text', v_chg->>'text'))
                             ELSE (SELECT jsonb_agg(jsonb_build_object('kind', 'row', 'text', '• ' || l) ORDER BY i)
                                     FROM jsonb_array_elements_text(v_chg->'lines') WITH ORDINALITY AS x(l, i)) END
                WHEN jsonb_array_length(v_chg->'removed') = 1 THEN jsonb_build_array(
                         jsonb_build_object('kind', 'text', 'key', 'core.prompt.change_removed', 'params', jsonb_build_object('topic', v_one)))
                ELSE jsonb_build_array(
                         jsonb_build_object('kind', 'text', 'key', 'core.prompt.change_ready', 'params', jsonb_build_object('topic', v_one))) END
        -- Was der Tipp sonst noch bewirkt oder offen laesst (Erinnerungen, nicht geklaerte Funde); Zaehlzeilen der grossen Karte nicht.
        || COALESCE((SELECT jsonb_agg(CASE WHEN l->>'kind' = 'raw'
                                           THEN jsonb_build_object('kind', 'text', 'key', 'core.prompt.topic_open_point', 'params', jsonb_build_object('text', l->>'value'))
                                           ELSE jsonb_build_object('kind', 'text', 'text', core.fn_ui_text(l->>'label', v_lang) || ': '
                                                    || CASE WHEN l->>'kind' = 'tpl' THEN core.fn_ui_text(l->>'value', v_lang, COALESCE(l->'params', '{}'::jsonb))
                                                            ELSE l->>'value' END) END ORDER BY i)
                       FROM jsonb_array_elements(COALESCE(v_dry->'card_lines', '[]'::jsonb)) WITH ORDINALITY AS x(l, i)
                      WHERE COALESCE(l->>'label', '') NOT IN ('core.label.changes', 'core.label.final_check')), '[]'::jsonb)
        || v_tasks;
    -- Wortlaut und offene Punkte. whole = ein Abschnitt, der auf einer Seite keine Themen hat (Altbestand): dann stehen alle nicht
    -- uebernommenen Themen dieses Abschnitts da, gibt es keins, alle. Einzeln genannt zaehlt auch ein uebernommenes: ein anderes Thema hat seinen offenen Punkt
    -- geklaert oder seine Zahlen uebernommen.
    WITH item AS (SELECT n, e->>'section_key' AS key, e->>'topic' AS topic, COALESCE(e->>'label', e->>'topic') AS label, e ? 'whole' AS whole
                    FROM jsonb_array_elements(v_chg->'items') WITH ORDINALITY AS x(e, n) WHERE e->>'kind' <> 'removed'),
         sec AS (SELECT s.key, s.value AS sec, CASE WHEN jsonb_typeof(s.value->'topics') = 'array' THEN s.value->'topics' ELSE '[]'::jsonb END AS topics
                   FROM jsonb_each(v_plan.interview_state) s WHERE jsonb_typeof(s.value) = 'object'),
         shown AS (SELECT item.n, sec.key, x.i, x.t, CASE WHEN item.whole THEN x.t->>'topic' ELSE item.label END AS title
                     FROM sec JOIN item USING (key), jsonb_array_elements(sec.topics) WITH ORDINALITY AS x(t, i)
                    WHERE CASE WHEN item.whole THEN x.t->'carried' IS DISTINCT FROM 'true'::jsonb OR NOT jsonb_path_exists(sec.topics, '$[*] ? (!(@.carried == true))') ELSE x.t->>'topic' = item.topic END
                   UNION ALL
                   SELECT item.n, sec.key, 0, sec.sec, item.label FROM sec JOIN item USING (key) WHERE sec.topics = '[]'::jsonb AND item.whole)
    SELECT (SELECT jsonb_agg(jsonb_build_object('kind', 'expand', 'title_key', 'core.prompt.change_details', 'params', jsonb_build_object('topic', s.title),
                                 'text', s.t->>'content') ORDER BY s.key, s.i)
              FROM shown s WHERE btrim(COALESCE(s.t->>'content', '')) <> ''),
           (SELECT jsonb_agg(jsonb_build_object('kind', 'text', 'key', 'core.prompt.topic_open_point', 'params', jsonb_build_object('text', o->>'text')) ORDER BY s.key, s.i, y.n)
              FROM shown s, jsonb_array_elements(CASE WHEN jsonb_typeof(s.t->'open_points') = 'array' THEN s.t->'open_points' ELSE '[]'::jsonb END) WITH ORDINALITY AS y(o, n)
             WHERE NOT o ? 'resolved_at'),
           (SELECT COALESCE(sum(length(s.t->>'content')), 0) FROM shown s)
      INTO v_body, v_open, v_len;
    v_lines := v_lines || COALESCE(v_open, '[]'::jsonb);
    v_size := COALESCE(length(v_body::text), 0) + length(v_lines::text);
    v_long := v_body IS NOT NULL AND v_size > 3500;   -- Telegram-Grenze 4096, Rest fuer Frage und Formatierung
    IF v_body IS NOT NULL AND NOT v_long THEN
        v_lines := v_lines || v_body;
    END IF;
    v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'label', 'key', 'core.prompt.change_question', 'params', v_name));

    UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp()
     WHERE chat_id = v_chat AND agent = v_agent AND kind IN ('plan_change', 'choice') AND status IN ('open', 'queued');
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, plan_id, status, card, options, payload)
    VALUES (v_chat, v_pid, v_agent, 'plan_change', v_plan.id, 'queued', jsonb_build_object('lines', v_lines),
            '[{"key":"apply","label_key":"core.prompt.button.apply"},{"key":"note","label_key":"core.prompt.button.change_more"},{"key":"discard","label_key":"core.prompt.button.discard"}]'::jsonb,
            -- effective: liegt die Frage ueber den Tag einer neuen Erinnerung hinaus oder hat sich ein bewusst gelassener Punkt erledigt,
            -- gilt das Ja trotzdem (erinnert wird dann sofort)
            jsonb_build_object('domain', v_domain, 'params', (v_args - 'chat_id') || COALESCE(v_dry->'effective', '{}'::jsonb),
                               'draft_key', md5(v_plan.interview_state::text),
                               'label', 'does the plan change apply: ' || CASE WHEN v_n > 0 THEN v_chg->>'text' ELSE COALESCE(v_tasks->0->'params'->>'text', v_lines->1->>'text') END))
    RETURNING id INTO v_id;
    RETURN jsonb_build_object('ok', true, 'handled', true, 'prompt_id', v_id)
        || CASE WHEN v_long THEN jsonb_build_object('too_long', jsonb_build_object('max', GREATEST(v_len - (v_size - 3500), 0), 'length', v_len)) ELSE '{}'::jsonb END;
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_propose_change(jsonb) FROM public;

CREATE OR REPLACE FUNCTION agent.fn_advisor_own_draft(p_domain text, p_chat_id text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_ctx    text;
    v_scope  text;
    v_perm   text;
    v_target text;
    v_err    text;
    v_id     int;
BEGIN
    v_ctx := COALESCE((SELECT a.plan_context FROM core.advisors a WHERE a.domain = regexp_replace(p_domain, '^__e2e_(.+)__$', '\1')), p_domain || '_planning');
    SELECT cs.scope, cs.write_permission INTO v_scope, v_perm FROM core.context_scopes cs WHERE cs.context_name = v_ctx;
    IF COALESCE(v_scope, 'household') = 'per_user' THEN
        v_target := core.fn_chat_person(p_chat_id)->>'person_id';
        IF v_target IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'no_draft', 'reason', 'cannot resolve person for per-user plan');
        END IF;
    END IF;
    v_err := agent.fn_check_write_permission(COALESCE(v_perm, 'owner_only'), p_chat_id, v_target);
    IF v_err IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'no_permission', 'reason', v_err);
    END IF;
    SELECT ap.id INTO v_id FROM agent.advisor_plans ap
     WHERE ap.domain = p_domain AND ap.person_id IS NOT DISTINCT FROM v_target AND ap.status = 'draft' FOR UPDATE;
    IF v_id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'no_draft', 'reason', 'there is no plan draft');
    END IF;
    RETURN jsonb_build_object('ok', true, 'plan_id', v_id, 'target', v_target);
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_own_draft(text, text) FROM public;

CREATE OR REPLACE FUNCTION agent.fn_advisor_discard_draft(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_draft jsonb := agent.fn_advisor_own_draft(p->>'domain', p->>'chat_id');
BEGIN
    IF (v_draft->>'ok')::boolean IS NOT TRUE THEN
        RETURN v_draft;
    END IF;
    DELETE FROM agent.handoff_tasks h
     WHERE h.domain = p->>'domain' AND (v_draft->>'target' IS NULL OR h.person_id = v_draft->>'target') AND h.status = 'planned';
    DELETE FROM agent.advisor_plans WHERE id = (v_draft->>'plan_id')::int;
    RETURN jsonb_build_object('ok', true, 'plan_id', v_draft->'plan_id');
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_discard_draft(jsonb) FROM public;

CREATE OR REPLACE FUNCTION agent.fn_prompt_answer_plan_change(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_row  agent.chat_prompts%ROWTYPE;
    v_id   bigint := (p->'prompt'->>'id')::bigint;
    v_key  text := p->>'key';
    v_lang text := p->>'lang';
    v_chat text := p->>'chat_id';
    v_name jsonb;
    v_why  text;
    v_r    jsonb;
BEGIN
    SELECT * INTO v_row FROM agent.chat_prompts WHERE id = v_id;
    v_name := jsonb_build_object('plan', core.fn_ui_text(COALESCE((SELECT a.package FROM core.advisors a
                  WHERE a.domain = regexp_replace(v_row.payload->>'domain', '^__e2e_(.+)__$', '\1')), 'core') || '.plan.name', v_lang));
    IF v_key = 'apply' THEN
        IF NOT EXISTS (SELECT 1 FROM agent.advisor_plans ap WHERE ap.id = v_row.plan_id AND ap.status = 'draft') THEN
            UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp() WHERE id = v_id;
            RETURN jsonb_build_object('ok', false, 'reason', 'outdated', 'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
        END IF;
        IF (SELECT md5(ap.interview_state::text) FROM agent.advisor_plans ap WHERE ap.id = v_row.plan_id FOR UPDATE)
           IS DISTINCT FROM v_row.payload->>'draft_key' THEN
            v_why := 'the draft changed after the card was shown';
        ELSE
            v_r := agent.fn_advisor_publish_plan(agent.fn_advisor_change_params(v_row.plan_id, v_row.payload->'params') || jsonb_build_object('domain', v_row.payload->>'domain', 'chat_id', v_chat));
            IF (v_r->>'ok')::boolean IS NOT TRUE THEN
                v_why := v_r->>'reason';
            END IF;
        END IF;
        IF v_why IS NOT NULL THEN
            RETURN agent.fn_prompt_save_failed(v_id, v_lang, format('The user said yes to the plan change, but nothing was published: %s. '
                || 'Fix that and call tool_publish_plan again; it shows a fresh card. Write nothing else.', v_why));
        END IF;
        RETURN jsonb_build_object('ok', true, 'append', core.fn_ui_text('core.prompt.change_applied', v_lang, v_name), 'then', 'next', 'rollout', true);
    ELSIF v_key = 'discard' THEN
        INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, plan_id, status, card, options, payload)
        VALUES (v_row.chat_id, v_row.person_id, v_row.agent, 'plan_change', v_row.plan_id, 'queued',
                jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'text', 'key', 'core.prompt.change_discard_ask', 'params', v_name))),
                '[{"key":"discard_yes","label_key":"core.prompt.button.discard_yes"},{"key":"back","label_key":"core.prompt.button.discard_back"}]'::jsonb,
                jsonb_build_object('domain', v_row.payload->>'domain', 'role', 'discard', 'asked_from', v_id, 'label', 'discard the plan change?'));
        RETURN jsonb_build_object('ok', true, 'then', 'next');
    ELSIF v_key = 'back' THEN
        INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, plan_id, status, card, options, payload)
        SELECT c.chat_id, c.person_id, c.agent, c.kind, c.plan_id, 'queued', c.card, c.options,
               c.payload - 'parked_at' - 'photo' - 'text_shown_at' || jsonb_build_object('asked_from', v_id)
          FROM agent.chat_prompts c WHERE c.id = (v_row.payload->>'asked_from')::bigint;
        RETURN jsonb_build_object('ok', true, 'then', 'next');
    ELSIF v_key = 'discard_yes' THEN
        v_r := agent.fn_advisor_discard_draft(jsonb_build_object('domain', v_row.payload->>'domain', 'chat_id', v_chat));
        IF (v_r->>'ok')::boolean IS NOT TRUE THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_r->>'code', 'toast', core.fn_ui_text('core.toast.prompt_save_failed', v_lang));
        END IF;
        RETURN jsonb_build_object('ok', true, 'append', core.fn_ui_text('core.prompt.change_discarded', v_lang, v_name), 'then', 'next');
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option');
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_prompt_answer_plan_change(jsonb) FROM public;

-- Schlussfrage zu den eben gespeicherten Themen von agent.fn_advisor_propose_topics. NULL = hier fragen Themen-Karten
-- (der Aufrufer rollt zurueck). p = Eingabe dort (check_findings, reminders, declined, retire) + one_part (alle Themen in einem Teil,
-- keines zurueckgenommen), only_restore (nur Zurueckgenommenes). ok:false = Ablehnung fuer den Berater; sonst saved true|false.
CREATE OR REPLACE FUNCTION agent.fn_advisor_ask_saved_change(p jsonb, p_agent text, p_plan int)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_args jsonb := (SELECT COALESCE(jsonb_object_agg(k, v), '{}'::jsonb) FROM jsonb_each(p) e(k, v)
                      WHERE k IN ('domain', 'chat_id', 'check_findings', 'reminders', 'declined', 'retire'));
    v_q    jsonb;
BEGIN
    IF core.fn_chat_person(p->>'chat_id')->>'role' IS DISTINCT FROM 'owner'
       OR core.fn_advisor_progress(v_args)->>'phase' IS DISTINCT FROM 'change' THEN
        RETURN NULL;
    END IF;
    PERFORM agent.fn_prompt_replace_topics(p->>'chat_id', p_agent);
    -- Der Berater vergleicht einmal, vor dem Vorschlag; ohne sein Ergebnis bleibt es bei der Ablehnung final_check_missing.
    v_q := agent.fn_advisor_propose_change(v_args || CASE WHEN btrim(COALESCE(p->>'check_findings', '')) <> '' THEN '{"check_passes": 1}'::jsonb ELSE '{}'::jsonb END);
    IF (v_q->>'ok')::boolean IS NOT TRUE THEN
        RETURN jsonb_build_object('code', 'publish_rejected') || v_q || jsonb_build_object('ok', false);
    ELSIF v_q ? 'too_long' AND (p->>'one_part')::boolean AND EXISTS (
            SELECT 1 FROM agent.advisor_plans d JOIN agent.advisor_plans a ON a.domain = d.domain AND a.person_id IS NOT DISTINCT FROM d.person_id AND a.status = 'active',
                   jsonb_array_elements(core.fn_advisor_parts(p->>'domain')) e
             WHERE d.id = p_plan AND core.fn_advisor_part_filled(d.interview_state, e->>'section_key') AND NOT core.fn_advisor_part_filled(a.interview_state, e->>'section_key')) THEN
        RETURN NULL;   -- der letzte fehlende Teil: die Teile davor sind schon auf eigenen Karten bestaetigt und muessen nicht kuerzer werden.
                       -- Mit Themen mehrerer Teile nicht: one_part raet zu einem Teil, und dessen Schlussfrage liesse den Rest fallen.
    ELSIF v_q ? 'too_long' AND NOT (p->>'only_restore')::boolean THEN   -- nur zurueckgenommen: kein Wortlaut, den der Nutzer noch nicht gesehen hat
        RETURN (v_q->'too_long') || jsonb_build_object('ok', false, 'code', 'too_long',
            'reason', format('the texts of all changed topics together have %s characters, the one card takes %s: nothing of this call was saved. Send all its topics again with shorter content, '
                || 'if needed also longer ones of earlier calls that wait in the draft; keep every rule and figure. If that is not possible, ask the user whether to go through the whole plan instead',
                v_q->'too_long'->>'length', v_q->'too_long'->>'max'));
    ELSIF (v_q->>'handled')::boolean THEN
        RETURN jsonb_build_object('ok', true, 'saved', true, 'plan_id', p_plan, 'cards', 1, 'prompt_ids', jsonb_build_array(v_q->'prompt_id'));
    END IF;
    -- handled:false heisst hier: weder Text noch Eintraege noch Erinnerungen unterscheiden sich (Rolle und Phase sind oben geprueft)
    PERFORM agent.fn_advisor_discard_draft(v_args);
    RETURN jsonb_build_object('ok', true, 'saved', false, 'plan_id', NULL, 'cards', 0, 'prompt_ids', '[]'::jsonb,
        'next', 'Nothing differs from the published plan any more, so there is no card: say in one sentence that the plan already says this.');
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_ask_saved_change(jsonb, text, int) FROM public;

-- Karten-Zeilen eines Agenten sperren, bevor sein Vorschlag den Entwurf anfasst; der Tipp sperrt in derselben Reihenfolge, sonst sperren sich beide
-- gegenseitig aus. Aufrufer: agent.fn_advisor_propose_change, agent.fn_advisor_propose_topics.
CREATE OR REPLACE FUNCTION agent.fn_prompt_lock_cards(p_chat text, p_agent text)
RETURNS void
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('chat_prompt:' || p_chat));
    PERFORM 1 FROM agent.chat_prompts c WHERE c.chat_id = p_chat AND c.agent = p_agent AND c.status IN ('open', 'queued') ORDER BY c.id FOR UPDATE;
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_prompt_lock_cards(text, text) FROM public;
