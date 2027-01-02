-- ============================================================
-- agent.fn_advisor_undo_topics(p {domain, chat_id, topics}) — Aenderungen einzelner Themen des Entwurfs zuruecknehmen (WRITE)
--   Danach steht der Entwurf da, als waeren diese Themen nie geaendert, neu angelegt, umbenannt oder gestrichen worden: er beginnt wieder beim
--     gueltigen Plan, und die Schritte aller uebrigen Themen (advisor_plans.draft_steps) laufen der Reihe nach neu durch
--     agent.fn_advisor_save_step. Aus dem Endstand zurueckzurechnen ginge nicht: er sagt nicht, welche Aenderung worauf aufbaut.
--   topics = Themen eines Aufrufs von agent.fn_advisor_propose_topics, je {section_key, topic, restore?, resolves?}: die mit restore werden
--     zusammen zurueckgenommen (ihre Reihenfolge zaehlt nicht). topic = Bezeichnung im Entwurf oder im gueltigen Plan (ohne
--     Gross-/Kleinschreibung; leer = Text eines Abschnitts ohne Themen); ein unveraendertes Thema bleibt, wie es ist.
--   Zusammengehoerige Schritte: gleiche Bezeichnung im gueltigen Plan (was); bei einem neuen Thema seine Bezeichnung, die replaces_topic mitnimmt.
--   Vormerkungen: geplante entstehen aus den Schritten neu, mit altem Zeitpunkt und Soll; ersetzte gelten wieder, soweit kein uebriger Schritt
--     sie ersetzt. Eine ersetzte, inzwischen erledigte behaelt ihre Marke, sonst faende agent.fn_advisor_replaced_done sie nicht mehr.
--   Rueckgabe {ok:true, plan_id, topics (wie eingegeben, resolves mit den neuen Nummern der offenen Punkte)} | NULL = Entwurf ohne Protokoll |
--     {ok:false, code, reason}; codes: no_permission, no_draft (agent.fn_advisor_own_draft), unknown_topic {topic_index, topics: geaenderte dieses
--     Abschnitts}, restore_needs_more {topics [{section_key, topic}]}: Schritte dieser Themen gelten ohne das Zurueckgenommene nicht mehr oder haben
--     ein selbst unveraendertes Thema mitveraendert (Punkt geklaert, Zahlen uebernommen), nichts geaendert; Ausweg: auch sie zuruecknehmen und, was bleiben soll, im selben Aufruf neu senden.
--   Aufrufer: agent.fn_advisor_propose_topics (Thema mit restore).
--   Familie: agent.fn_advisor_point_refs(p_state, p_ids) -> jsonb: Nummern von Punkten als {section_key, topic, text} (Unbekanntes bleibt, wie es
--     ist; auch geklaerte: nach dem Zuruecknehmen koennen sie wieder offen sein und ihre alte Nummer ein anderer tragen); agent.fn_advisor_point_ids(p_state, p_refs) -> jsonb: zurueck in Nummern dieses Stands; ein Punkt, den es nicht mehr offen gibt, entfaellt.
--     Gesucht wird ueber Teil und Text, das Thema entscheidet nur bei gleichem Text (es kann inzwischen anders heissen).
--   VOLATILE, INVOKER, search_path gepinnt. Tests: tests/db/core/test_fn_advisor_undo_topics.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_advisor_point_refs(p_state jsonb, p_ids jsonb)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(COALESCE((SELECT jsonb_build_object('section_key', o.section_key, 'topic', o.topic, 'text', o.text)
                                          FROM core.fn_plan_open_points(p_state) o WHERE o.id::text = btrim(e #>> '{}') LIMIT 1), e) ORDER BY i), '[]'::jsonb)
      FROM jsonb_array_elements(p_ids) WITH ORDINALITY AS x(e, i);
$$;

CREATE OR REPLACE FUNCTION agent.fn_advisor_point_ids(p_state jsonb, p_refs jsonb)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(r.id ORDER BY r.i) FILTER (WHERE r.id IS NOT NULL), '[]'::jsonb)
      FROM (SELECT i, CASE WHEN jsonb_typeof(e) <> 'object' THEN e
                           ELSE (SELECT to_jsonb(o.id) FROM core.fn_plan_open_points(p_state) o
                                  WHERE o.section_key = e->>'section_key' AND o.text = e->>'text' AND NOT o.resolved
                                    AND (lower(o.topic) IS NOT DISTINCT FROM lower(e->>'topic') OR NOT EXISTS (
                                         SELECT 1 FROM core.fn_plan_open_points(p_state) d WHERE d.section_key = e->>'section_key' AND d.text = e->>'text'
                                            AND lower(d.topic) IS NOT DISTINCT FROM lower(e->>'topic') AND d.resolved))
                                  ORDER BY lower(o.topic) IS NOT DISTINCT FROM lower(e->>'topic') DESC, o.id LIMIT 1) END AS id
              FROM jsonb_array_elements(p_refs) WITH ORDINALITY AS x(e, i)) r;
$$;

CREATE OR REPLACE FUNCTION agent.fn_advisor_undo_topics(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_own    jsonb := agent.fn_advisor_own_draft(p->>'domain', p->>'chat_id');
    v_id     int := (v_own->>'plan_id')::int;
    v_topics jsonb := COALESCE(p->'topics', '[]'::jsonb);
    v_plan   agent.advisor_plans%ROWTYPE;
    v_base   jsonb;                  -- gueltiger Plan in Uebernahme-Form
    v_state  jsonb;
    v_steps  jsonb;
    v_names  jsonb := '{}'::jsonb;   -- <teil>/<bezeichnung> -> Thema, Stand des gerade betrachteten Schritts
    v_items  jsonb := '{}'::jsonb;   -- Thema -> {section_key, topic (letzte Bezeichnung), was, gone}
    v_of     text[] := '{}';         -- Thema je Schritt
    v_drop   text[] := '{}';
    v_more   text[] := '{}';
    v_why    text;
    v_s      jsonb;
    v_r      jsonb;
    v_key    text;
    v_name   text;
    v_from   text;
    v_item   text;
    v_cand   text[];
    v_kept   jsonb := '[]'::jsonb;   -- zurueckzunehmen, aber ohne eigenen Schritt
    v_i      int;
BEGIN
    IF (v_own->>'ok')::boolean IS NOT TRUE THEN
        RETURN v_own || CASE WHEN v_own->>'code' = 'no_draft' THEN jsonb_build_object('reason',
            'restore: there is no change to take back, the published plan applies as it is. Send the other topics of this call without the ones with restore') ELSE '{}'::jsonb END;
    END IF;
    v_state := agent.fn_advisor_fill_draft(v_id);
    SELECT * INTO v_plan FROM agent.advisor_plans WHERE id = v_id;
    SELECT agent.fn_advisor_fill_state(ap.interview_state, '{}'::jsonb, ap.domain, ap.person_id) INTO v_base
      FROM agent.advisor_plans ap WHERE ap.id = v_plan.base_plan_id;
    v_steps := v_plan.draft_steps;
    IF v_steps IS NULL OR v_base IS NULL THEN
        RETURN NULL;
    END IF;

    FOR i IN 0 .. jsonb_array_length(v_steps) - 1 LOOP
        v_s    := v_steps->i;
        v_key  := btrim(v_s->>'section_key') || '/';
        v_name := v_key || lower(btrim(COALESCE(v_s->>'topic', '')));
        v_from := v_key || lower(NULLIF(btrim(COALESCE(v_s->>'replaces_topic', '')), ''));
        v_item := CASE WHEN v_s->>'was' IS NOT NULL OR v_name = v_key THEN 'was:' || v_key || lower(btrim(COALESCE(v_s->>'was', '')))
                       -- ein Name, den ein Thema des gueltigen Plans nur zwischendurch trug, macht ein neues nicht zu diesem
                       ELSE COALESCE(substring(v_names->>COALESCE(v_from, v_name) FROM '^new:.*'), 'new:' || i) END;
        v_names := CASE WHEN v_from IS NULL THEN v_names ELSE v_names - v_from END || jsonb_build_object(v_name, v_item);
        v_items := v_items || jsonb_build_object(v_item, jsonb_build_object('section_key', btrim(v_s->>'section_key'), 'topic', btrim(COALESCE(v_s->>'topic', '')),
                       'was', CASE WHEN v_item LIKE 'was:%' THEN COALESCE(v_s->>'was', '') END, 'gone', lower(btrim(COALESCE(v_s->>'remove', ''))) = 'true'));
        v_of := v_of || v_item;
    END LOOP;

    -- Zwei Themen koennen auf denselben Namen hoeren (eins gestrichen, eins heisst inzwischen so): eindeutige zuerst, dann was noch nicht gewaehlt ist
    FOR v_i, v_cand IN
        SELECT x.n::int - 1, k.items
          FROM jsonb_array_elements(v_topics) WITH ORDINALITY AS x(t, n), LATERAL (
               SELECT COALESCE(array_agg(e.key ORDER BY lower(e.value->>'topic') = lower(btrim(COALESCE(x.t->>'topic', ''))) AND NOT (e.value->>'gone')::boolean DESC,
                                         e.value->>'was' IS NOT NULL DESC, e.key), '{}'::text[]) AS items
                 FROM jsonb_each(v_items) e
                WHERE e.value->>'section_key' = btrim(COALESCE(x.t->>'section_key', ''))
                  AND lower(btrim(COALESCE(x.t->>'topic', ''))) IN (lower(e.value->>'topic'), lower(btrim(e.value->>'was')))) k
         WHERE x.t ? 'restore' ORDER BY cardinality(k.items), x.n LOOP
        v_s    := v_topics->v_i;
        v_key  := btrim(COALESCE(v_s->>'section_key', ''));
        v_name := lower(btrim(COALESCE(v_s->>'topic', '')));
        IF cardinality(v_cand) > 0 THEN
            v_drop := v_drop || COALESCE((SELECT x FROM unnest(v_cand) WITH ORDINALITY AS o(x, n) WHERE x <> ALL (v_drop) ORDER BY n LIMIT 1), v_cand[1]);
        ELSIF EXISTS (SELECT 1 FROM jsonb_path_query(v_state->v_key, '$.topics[*]') t WHERE lower(btrim(t->>'topic')) = v_name AND t->'carried' = 'true'::jsonb) THEN
            v_kept := v_kept || jsonb_build_array(v_s);
        ELSE
            SELECT COALESCE(jsonb_agg(e.value->'topic' ORDER BY e.value->>'topic'), '[]'::jsonb) INTO v_r FROM jsonb_each(v_items) e
             WHERE e.value->>'section_key' = v_key AND (e.value->>'was' IS NOT NULL OR NOT (e.value->>'gone')::boolean);
            SELECT e.value->>'section_key' INTO v_from FROM jsonb_each(v_items) e WHERE v_name IN (lower(e.value->>'topic'), lower(btrim(e.value->>'was'))) LIMIT 1;
            RETURN jsonb_build_object('ok', false, 'code', 'unknown_topic', 'topic_index', v_i + 1, 'topics', v_r,
                'reason', format('restore: "%s" is not a changed topic of section %s. Changed there: %s. ', v_s->>'topic', v_key,
                                 COALESCE((SELECT string_agg(x, ', ') FROM jsonb_array_elements_text(v_r) x), 'none'))
                          || CASE WHEN v_from IS NULL THEN 'Use that label, or leave the topic out: it already is as in the published plan'
                                  ELSE format('A topic of this name was changed in another section: send it with section_key %s', v_from) END);
        END IF;
    END LOOP;
    -- Selbst unveraendert, aber ein uebriger Schritt hat seinen Punkt geklaert oder seine Zahlen uebernommen: ohne diesen Hinweis bliebe es still anders
    FOR i IN 0 .. jsonb_array_length(v_steps) - 1 LOOP
        v_item := v_of[i + 1];
        CONTINUE WHEN v_item = ANY (v_drop || v_more);
        SELECT k INTO v_s FROM jsonb_array_elements(v_kept) k
         WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(v_steps->i->'refs') e
                        WHERE e->>'section_key' = btrim(k->>'section_key') AND lower(btrim(e->>'topic')) = lower(btrim(k->>'topic')))
            OR EXISTS (SELECT 1 FROM jsonb_path_query(v_base->btrim(k->>'section_key'), '$.topics[*]') t, jsonb_path_query(t->'data', '$.keyvalue()') d
                        WHERE lower(btrim(t->>'topic')) = lower(btrim(k->>'topic')) AND v_steps->i->'data' ? (d->>'key')) LIMIT 1;
        IF FOUND THEN
            v_more := v_more || v_item;
            v_why  := concat_ws('; ', v_why, format('"%s" in %s settled an open point or took over figures of "%s"; sent once more, then without that resolves and those figures', v_items->v_item->>'topic', v_items->v_item->>'section_key', v_s->>'topic'));
        END IF;
    END LOOP;
    FOR i IN 0 .. jsonb_array_length(v_topics) - 1 LOOP
        v_s := v_topics->i;
        CONTINUE WHEN v_s ? 'restore' OR COALESCE(jsonb_typeof(v_s->'resolves'), '') NOT IN ('array', 'string');
        BEGIN
            v_topics := jsonb_set(v_topics, ARRAY[i::text, 'resolves'], agent.fn_advisor_point_refs(v_state, core.fn_jsonb_list(v_s->'resolves')));
        EXCEPTION WHEN data_exception OR raise_exception THEN
            NULL;   -- unlesbar: das Speichern lehnt es mit seinem Grund ab
        END;
    END LOOP;

    LOOP
        v_r := NULL;
        BEGIN
            UPDATE agent.advisor_plans SET interview_state = v_base, draft_steps = '[]'::jsonb WHERE id = v_id;
            UPDATE agent.handoff_tasks SET replaced_by_plan_id = NULL WHERE replaced_by_plan_id = v_id AND status NOT IN ('done', 'cancelled');
            DELETE FROM agent.handoff_tasks h
             WHERE h.domain = v_plan.domain AND (v_plan.person_id IS NULL OR h.person_id = v_plan.person_id) AND h.status = 'planned';
            FOR i IN 0 .. jsonb_array_length(v_steps) - 1 LOOP
                CONTINUE WHEN v_of[i + 1] = ANY (v_drop || v_more);
                v_s := v_steps->i;
                v_r := agent.fn_advisor_save_step(v_s || jsonb_build_object('domain', p->'domain', 'chat_id', p->'chat_id', 'resolves',
                           agent.fn_advisor_point_ids((SELECT ap.interview_state FROM agent.advisor_plans ap WHERE ap.id = v_id), v_s->'refs')), v_s);
                IF (v_r->>'ok')::boolean IS NOT TRUE THEN
                    -- im Entwurf neu und wieder gestrichen: davon bleibt nichts, also auch keine Rueckfrage (ausser es hat einen Punkt geklaert)
                    IF v_of[i + 1] LIKE 'new:%' AND (v_items->v_of[i + 1]->>'gone')::boolean AND NOT EXISTS (
                            SELECT 1 FROM unnest(v_of) WITH ORDINALITY AS o(item, n) WHERE o.item = v_of[i + 1] AND jsonb_array_length(v_steps->(n::int - 1)->'refs') > 0) THEN
                        v_drop := v_drop || v_of[i + 1];
                        EXIT;
                    END IF;
                    v_more := v_more || v_of[i + 1];
                    v_why  := concat_ws('; ', v_why, format('"%s" in %s: %s', v_items->v_of[i + 1]->>'topic', v_s->>'section_key', v_r->>'reason'));
                    EXIT;
                END IF;
            END LOOP;
            IF cardinality(v_more) > 0 OR (v_r->>'ok')::boolean IS FALSE THEN
                RAISE EXCEPTION USING ERRCODE = 'LA003', MESSAGE = 'undo_topics: a remaining step does not apply';
            END IF;
        EXCEPTION WHEN SQLSTATE 'LA003' THEN
            NULL;
        END;
        -- bis der Rest ohne Ablehnung durchlaeuft: der Berater erfaehrt alle betroffenen Themen auf einmal
        EXIT WHEN v_r IS NULL OR (v_r->>'ok')::boolean;
    END LOOP;
    IF cardinality(v_more) > 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'restore_needs_more',
            'topics', (SELECT jsonb_agg(jsonb_build_object('section_key', v_items->x->'section_key', 'topic', v_items->x->'topic')) FROM unnest(v_more) x),
            'reason', format('restore: other changes of this draft cannot stay as they were agreed: %s. Nothing was changed. Send the same call again and add each of these topics with restore true. '
                || 'If such a change should stay, send it in that call once more after its restore, complete with content, why, reason, replaces_topic, section_data, open_points, resolves and handoff_tasks as far as it had them, '
                || 'under another label when its label belongs to a topic of the published plan it is not meant to replace', v_why));
    END IF;
    SELECT ap.interview_state INTO v_state FROM agent.advisor_plans ap WHERE ap.id = v_id;
    RETURN jsonb_build_object('ok', true, 'plan_id', v_id, 'topics', (
        SELECT jsonb_agg(CASE WHEN NOT t ? 'restore' AND jsonb_typeof(t->'resolves') = 'array'
                              THEN t || jsonb_build_object('resolves', agent.fn_advisor_point_ids(v_state, t->'resolves')) ELSE t END ORDER BY i)
          FROM jsonb_array_elements(v_topics) WITH ORDINALITY AS x(t, i)));
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_undo_topics(jsonb) FROM public;
