-- ============================================================
-- fn_advisor_plan_changes (READ, STABLE — was ein Entwurf gegenueber dem aktiven Plan aendert)
--   Vergleicht den Plan p_plan_id (Entwurf) mit dem aktiven Plan derselben (Domain, Person), Abschnitt fuer Abschnitt in
--   Katalog-Reihenfolge (core.fn_advisor_parts, danach uebrige Schluessel alphabetisch wie agent.fn_advisor_compose_plan_md).
--   Haben beide Seiten Themen (oder fehlt der Abschnitt auf einer Seite ganz): je Thema das Label als neu, geaendert oder
--   entfallen (Identitaet lower(btrim(topic)) wie fn_advisor_save_section). Hat nur eine Seite Themen (Altbestand mit
--   content) oder keine: der Abschnitt als Ganzes mit seinem Anzeigenamen (<paket>.plan_section.<key>), nie dem Schluessel.
--   Verglichen wird nur, was ins Plan-Dokument geht (agent.fn_advisor_topic_norm): Text, why, data ohne as_of, Texte der
--   ungeloesten offenen Punkte; saved_at, Punkt-ids und Stempel zaehlen nicht. Nicht-Objekte im Zustand werden uebergangen.
--   Quelle der Zeile "Aenderungen" der Veroeffentlichungs-Karte und der gespeicherten Aenderungs-Zusammenfassung
--   (agent.fn_advisor_publish_plan): das Modell kopiert keine Themen-Liste.
--   Grund eines mitgenommenen Themas (change_reason am Thema des Entwurfs, beim Streichen gone_at.<thema>.reason): zaehlt nie als
--     Aenderung. Ein umbenanntes Thema gibt seinen Grund auch der Zeile seiner alten Bezeichnung; ein Abschnitt als Ganzes traegt die
--     Gruende seiner nicht uebernommenen Themen.
--   Eingabe: p_plan_id (Pflicht), p_lang (Sprache des Textes; NULL = Sprache des Owners).
--   Rueckgabe: jsonb {first, new[], changed[], removed[], items[], text, lines[]} (text = core.tpl.plan_changes_first | _none | Teile
--     _new/_changed/_removed mit ' · ', neue und geaenderte je hoechstens sechs Labels plus core.tpl.plan_changes_more {n}, gestrichene alle:
--     ihr Name steht sonst nirgends); items = je Aenderung {kind, section_key, topic, why, whole? (Abschnitt als Ganzes), label? (Thema und
--     Teil, wenn zwei Teile ein Thema dieses Namens aendern)}; lines = ohne Gruende nur
--     [text], sonst zuerst dieser Text fuer die Themen ohne Grund (der Wunsch selbst), dann je Thema mit Grund eine Zeile
--     "<Art>: <Thema> (<Grund>)" in Plan-Reihenfolge; unbekannte plan_id -> NULL.
--   Familie: agent.fn_advisor_changes_text(p_items (items), p_lang) -> dieser Text, NULL ohne Eintraege.
--   Tests: tests/db/core/test_fn_advisor_plan_changes.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_advisor_topic_norm(t jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object(
        'content', btrim(COALESCE(t->>'content', t->>'legacy_content', '')),
        'why',     btrim(COALESCE(t->>'why', '')),
        'data',    COALESCE((SELECT jsonb_object_agg(k, CASE WHEN jsonb_typeof(v) = 'object' THEN v - 'as_of' ELSE v END)
                               FROM jsonb_each(CASE WHEN jsonb_typeof(t->'data') = 'object' THEN t->'data' ELSE '{}'::jsonb END) x(k, v)), '{}'::jsonb),
        'open',    COALESCE((SELECT jsonb_agg(btrim(o->>'text') ORDER BY btrim(o->>'text'))
                               FROM jsonb_array_elements(CASE WHEN jsonb_typeof(t->'open_points') = 'array' THEN t->'open_points' ELSE '[]'::jsonb END) o
                              WHERE jsonb_typeof(o) = 'object' AND NOT o ? 'resolved_at'), '[]'::jsonb));
$$;

CREATE OR REPLACE FUNCTION agent.fn_advisor_changes_text(p_items jsonb, p_lang text)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_parts text[] := '{}';
    v_kind  text;
    v_list  text[];
    v_cut   boolean;
BEGIN
    FOREACH v_kind IN ARRAY ARRAY['new', 'changed', 'removed'] LOOP
        v_list := ARRAY(SELECT COALESCE(e->>'label', e->>'topic') FROM jsonb_array_elements(p_items) WITH ORDINALITY AS x(e, i) WHERE e->>'kind' = v_kind ORDER BY i);
        CONTINUE WHEN cardinality(v_list) = 0;
        v_cut := v_kind <> 'removed' AND cardinality(v_list) > 6;
        v_parts := v_parts || core.fn_ui_text(CASE v_kind WHEN 'new' THEN 'core.tpl.plan_changes_new' WHEN 'changed' THEN 'core.tpl.plan_changes_changed'
                                                       ELSE 'core.tpl.plan_changes_removed' END, p_lang, jsonb_build_object('topics',
            array_to_string(CASE WHEN v_cut THEN v_list[1:6] ELSE v_list END, ', ')
            || CASE WHEN v_cut
                    THEN ' ' || core.fn_ui_text('core.tpl.plan_changes_more', p_lang, jsonb_build_object('n', cardinality(v_list) - 6))
                    ELSE '' END));
    END LOOP;
    RETURN NULLIF(array_to_string(v_parts, ' · '), '');
END;
$$;

CREATE OR REPLACE FUNCTION agent.fn_advisor_plan_changes(p_plan_id int, p_lang text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_plan   agent.advisor_plans%ROWTYPE;
    v_found  boolean;
    v_dst    jsonb;
    v_ast    jsonb;
    v_pkg    text;
    v_lang   text := COALESCE(p_lang, agent.fn_person_lang(agent.fn_owner_person_id())->>'lang');
    v_keys   text[];
    v_k      text;
    v_d      jsonb;
    v_a      jsonb;
    v_dt     jsonb;
    v_at     jsonb;
    v_kind   text;
    v_items  jsonb := '[]'::jsonb;   -- items in Plan-Reihenfolge, why = Grund oder null
    v_text   text;
BEGIN
    SELECT * INTO v_plan FROM agent.advisor_plans WHERE id = p_plan_id;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    SELECT a.interview_state, true INTO v_ast, v_found FROM agent.advisor_plans a
     WHERE a.domain = v_plan.domain AND a.person_id IS NOT DISTINCT FROM v_plan.person_id AND a.status = 'active' AND a.id <> v_plan.id;
    IF v_found IS NOT TRUE THEN
        RETURN jsonb_build_object('first', true, 'new', '[]'::jsonb, 'changed', '[]'::jsonb, 'removed', '[]'::jsonb,
                                  'text', core.fn_ui_text('core.tpl.plan_changes_first', v_lang),
                                  'lines', jsonb_build_array(core.fn_ui_text('core.tpl.plan_changes_first', v_lang)));
    END IF;
    v_dst := CASE WHEN jsonb_typeof(v_plan.interview_state) = 'object' THEN v_plan.interview_state ELSE '{}'::jsonb END;
    v_ast := CASE WHEN jsonb_typeof(v_ast) = 'object' THEN v_ast ELSE '{}'::jsonb END;
    v_pkg := COALESCE((SELECT a.package FROM core.advisors a WHERE a.domain = regexp_replace(v_plan.domain, '^__e2e_(.+)__$', '\1')), 'core');
    v_keys := ARRAY(SELECT e->>'section_key' FROM jsonb_array_elements(core.fn_advisor_parts(v_plan.domain)) e ORDER BY (e->>'n')::int)
           || ARRAY(SELECT DISTINCT s FROM (SELECT jsonb_object_keys(v_dst) UNION SELECT jsonb_object_keys(v_ast)) x(s)
                     WHERE NOT s = ANY (ARRAY(SELECT e->>'section_key' FROM jsonb_array_elements(core.fn_advisor_parts(v_plan.domain)) e))
                     ORDER BY s);

    FOREACH v_k IN ARRAY v_keys LOOP
        v_d  := CASE WHEN jsonb_typeof(v_dst->v_k) = 'object' THEN v_dst->v_k END;
        v_a  := CASE WHEN jsonb_typeof(v_ast->v_k) = 'object' THEN v_ast->v_k END;
        v_dt := CASE WHEN jsonb_typeof(v_d->'topics') = 'array' AND jsonb_array_length(v_d->'topics') > 0 THEN v_d->'topics' END;
        v_at := CASE WHEN jsonb_typeof(v_a->'topics') = 'array' AND jsonb_array_length(v_a->'topics') > 0 THEN v_a->'topics' END;
        IF (v_dt IS NOT NULL OR v_d IS NULL) AND (v_at IS NOT NULL OR v_a IS NULL) THEN
            -- Themen-Ebene (eine fehlende Seite = keine Themen)
            WITH d AS (SELECT t->>'topic' AS label, lower(btrim(t->>'topic')) AS id, lower(btrim(t->>'was')) AS was, t->>'change_reason' AS why,
                              agent.fn_advisor_topic_norm(t) AS body, i
                         FROM jsonb_array_elements(COALESCE(v_dt, '[]'::jsonb)) WITH ORDINALITY AS x(t, i) WHERE jsonb_typeof(t) = 'object'),
                 a AS (SELECT t->>'topic' AS label, lower(btrim(t->>'topic')) AS id, agent.fn_advisor_topic_norm(t) AS body, i
                         FROM jsonb_array_elements(COALESCE(v_at, '[]'::jsonb)) WITH ORDINALITY AS x(t, i) WHERE jsonb_typeof(t) = 'object'),
                 c AS (SELECT 'new' AS kind, 1 AS k, d.i, d.label, d.why FROM d WHERE NOT EXISTS (SELECT 1 FROM a WHERE a.id = d.id)
                       UNION ALL
                       SELECT 'changed', 2, d.i, d.label, d.why FROM d JOIN a ON a.id = d.id WHERE a.body IS DISTINCT FROM d.body
                       UNION ALL
                       -- umbenannt: gone_at kann noch den Grund eines frueheren, zurueckgenommenen Streichens tragen
                       SELECT 'removed', 3, a.i, a.label, CASE WHEN EXISTS (SELECT 1 FROM d WHERE d.was = a.id) THEN (SELECT d.why FROM d WHERE d.was = a.id LIMIT 1)
                                  ELSE (SELECT g.value->>'reason' FROM jsonb_each(CASE WHEN jsonb_typeof(v_d->'gone_at') = 'object' THEN v_d->'gone_at' ELSE '{}'::jsonb END) g
                                         WHERE lower(btrim(COALESCE(NULLIF(v_d->'gone'->>g.key, ''), g.key))) = a.id LIMIT 1) END
                         FROM a WHERE NOT EXISTS (SELECT 1 FROM d WHERE d.id = a.id))
            SELECT v_items || COALESCE(jsonb_agg(jsonb_build_object('kind', c.kind, 'section_key', v_k, 'topic', c.label, 'why', c.why) ORDER BY c.k, c.i), '[]'::jsonb)
              INTO v_items FROM c;
        ELSE
            -- Abschnitts-Ebene: nur eine Seite hat Themen (Altbestand) oder keine
            v_kind := CASE WHEN v_a IS NULL THEN 'new' WHEN v_d IS NULL THEN 'removed'
                WHEN (SELECT COALESCE(jsonb_agg(agent.fn_advisor_topic_norm(t) ORDER BY i), jsonb_build_array(agent.fn_advisor_topic_norm(v_d)))
                        FROM jsonb_array_elements(COALESCE(v_dt, '[]'::jsonb)) WITH ORDINALITY AS x(t, i))
                     IS DISTINCT FROM
                     (SELECT COALESCE(jsonb_agg(agent.fn_advisor_topic_norm(t) ORDER BY i), jsonb_build_array(agent.fn_advisor_topic_norm(v_a)))
                        FROM jsonb_array_elements(COALESCE(v_at, '[]'::jsonb)) WITH ORDINALITY AS x(t, i)) THEN 'changed' END;
            IF v_kind IS NOT NULL THEN
                v_items := v_items || jsonb_build_array(jsonb_build_object('kind', v_kind, 'section_key', v_k, 'whole', true, 'topic', core.fn_ui_text(v_pkg || '.plan_section.' || v_k, v_lang),
                    'why', COALESCE((SELECT string_agg(y.why, '; ' ORDER BY y.i)
                                       FROM (SELECT rtrim(t->>'change_reason', ' .') AS why, min(i) AS i
                                               FROM jsonb_array_elements(COALESCE(v_dt, '[]'::jsonb)) WITH ORDINALITY AS x(t, i) GROUP BY 1) y),
                                    v_d->>'change_reason')));
            END IF;
        END IF;
    END LOOP;

    SELECT COALESCE(jsonb_agg(CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) o WHERE o->>'section_key' <> e->>'section_key' AND lower(btrim(o->>'topic')) = lower(btrim(e->>'topic')))
                                   THEN e || jsonb_build_object('label', (e->>'topic') || ' – ' || core.fn_ui_text(v_pkg || '.plan_section.' || (e->>'section_key'), v_lang))
                                   ELSE e END ORDER BY i), '[]'::jsonb)
      INTO v_items FROM jsonb_array_elements(v_items) WITH ORDINALITY AS x(e, i);
    v_text := COALESCE(agent.fn_advisor_changes_text(v_items, v_lang), core.fn_ui_text('core.tpl.plan_changes_none', v_lang));
    RETURN jsonb_build_object('first', false, 'text', v_text, 'items', v_items,
        'new',     COALESCE((SELECT jsonb_agg(e->'topic' ORDER BY i) FROM jsonb_array_elements(v_items) WITH ORDINALITY AS x(e, i) WHERE e->>'kind' = 'new'), '[]'::jsonb),
        'changed', COALESCE((SELECT jsonb_agg(e->'topic' ORDER BY i) FROM jsonb_array_elements(v_items) WITH ORDINALITY AS x(e, i) WHERE e->>'kind' = 'changed'), '[]'::jsonb),
        'removed', COALESCE((SELECT jsonb_agg(e->'topic' ORDER BY i) FROM jsonb_array_elements(v_items) WITH ORDINALITY AS x(e, i) WHERE e->>'kind' = 'removed'), '[]'::jsonb),
        'lines', CASE WHEN NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) e WHERE e->>'why' IS NOT NULL) THEN jsonb_build_array(v_text)
                      ELSE (SELECT jsonb_agg(l ORDER BY i)
                              FROM (SELECT 0 AS i, agent.fn_advisor_changes_text((SELECT jsonb_agg(e ORDER BY n) FROM jsonb_array_elements(v_items) WITH ORDINALITY AS x(e, n)
                                                                                   WHERE e->>'why' IS NULL), v_lang) AS l
                                    UNION ALL
                                    SELECT i, agent.fn_advisor_changes_text(jsonb_build_array(e), v_lang) || ' (' || rtrim(e->>'why', ' .') || ')'
                                      FROM jsonb_array_elements(v_items) WITH ORDINALITY AS x(e, i) WHERE e->>'why' IS NOT NULL) z
                             WHERE l IS NOT NULL) END);
END;
$$;
