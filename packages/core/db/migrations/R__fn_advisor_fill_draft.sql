-- ============================================================
-- agent.fn_advisor_fill_draft(p_plan_id) — einen Entwurf genau einmal aus dem gueltigen Plan auffuellen (WRITE)
--   Was der Nutzer in einer Ueberarbeitung nicht anspricht, gilt unveraendert weiter: der Entwurf traegt darum immer den ganzen Plan.
--   Wirkt nur auf einen Entwurf mit leerer base_plan_id, zu dessen (domain, person_id) ein gueltiger Plan existiert; setzt danach
--   base_plan_id (woraus aufgefuellt wurde), ein zweiter Aufruf aendert nichts (Gestrichenes kommt nicht zurueck). Deckt so auch
--   Entwuerfe aus einer Sicherung von vor dieser Spalte. Seine schon vereinbarten Vormerkungen (ab Entwurfs-Beginn, ohne
--   follows_task_id; open, abgelaufenes working, beim Vereinbaren zurueckgestellte) werden planned; dieselbe Regel einmalig fuer
--   Bestand: V044. Rueckgabe: interview_state nach dem Auffuellen (NULL ohne Entwurf).
--   Aufrufer: agent.fn_advisor_save_section, agent.fn_advisor_publish_plan, agent.fn_advisor_record_check_findings (alle nach
--   ihrer Rechte-Pruefung). VOLATILE, INVOKER, search_path gepinnt.
--   Familie: agent.fn_advisor_fill_state(p_base, p_draft, p_domain, p_person) -> jsonb: rechnet den aufgefuellten Stand ohne Write.
--     Marken je Thema (ohne Themen am Abschnitt): carried = unveraendert uebernommen, bis zum ersten Save; was = Bezeichnung im
--     gueltigen Plan ('' = dessen Alt-Text ohne Thema), ueberlebt Umbenennen; beide gelten nur fuer diesen Entwurf. Dasselbe Thema auf
--     beiden Seiten: der Entwurf gilt, ohne eigene data behaelt er die Bloecke des gueltigen Plans. Ein Block, den der Entwurf
--     schon traegt, wird nicht uebernommen. Hat nur eine Seite eines Abschnitts Themen, wird der Text der anderen ein eigenes Thema
--     (Name des Abschnitts), sonst stuende er nicht mehr im Plan. Nur uebernommene Punkt-Nummern wandern hinter die des Entwurfs.
--     Am Abschnitt: gone {letzte Bezeichnung: was} = in diesem Entwurf gestrichene Themen (agent.fn_advisor_restore_topic).
--   Familie: agent.fn_advisor_text_topic(p_sec, p_label, p_taken) -> jsonb: Abschnitts-Text als Thema (freie Bezeichnung);
--     agent.fn_advisor_section_data(p_sec) -> jsonb: Abschnitt mit abgeleiteter data (legacy_data || Themen-data).
--   Tests: tests/db/core/test_fn_advisor_fill_draft.sql, tests/db/core/test_advisor_plan_carry_upgrade.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_advisor_section_data(p_sec jsonb)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT (p_sec - 'data') || CASE WHEN d.data = '{}'::jsonb THEN '{}'::jsonb ELSE jsonb_build_object('data', d.data) END
      FROM (SELECT CASE WHEN jsonb_typeof(p_sec->'legacy_data') = 'object' THEN p_sec->'legacy_data' ELSE '{}'::jsonb END
                || COALESCE((SELECT jsonb_object_agg(e.key, e.value)
                               FROM jsonb_array_elements(p_sec->'topics') AS x(t),
                                    jsonb_each(CASE WHEN jsonb_typeof(t->'data') = 'object' THEN t->'data' ELSE '{}'::jsonb END) AS e), '{}'::jsonb) AS data) d;
$$;

CREATE OR REPLACE FUNCTION agent.fn_advisor_text_topic(p_sec jsonb, p_label text, p_taken text[])
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_strip_nulls(jsonb_build_object(
               'topic', (SELECT l FROM (SELECT left(btrim(p_label), 60) AS l, 1 AS n
                                        UNION ALL SELECT left(btrim(p_label), 55) || ' (' || n || ')', n FROM generate_series(2, 99) n) c
                          WHERE NOT lower(l) = ANY (p_taken) ORDER BY n LIMIT 1),
               'content', COALESCE(NULLIF(btrim(COALESCE(p_sec->>'content', '')), ''), p_sec->>'legacy_content'),
               'why', p_sec->'why', 'data', p_sec->'data', 'open_points', p_sec->'open_points', 'saved_at', p_sec->'saved_at',
               'carried', p_sec->'carried'));
$$;

CREATE OR REPLACE FUNCTION agent.fn_advisor_fill_state(p_base jsonb, p_draft jsonb, p_domain text, p_person text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_out    jsonb := CASE WHEN jsonb_typeof(p_draft) = 'object' THEN p_draft ELSE '{}'::jsonb END;
    v_pkg    text := COALESCE((SELECT a.package FROM core.advisors a WHERE a.domain = regexp_replace(p_domain, '^__e2e_(.+)__$', '\1')), 'core');
    v_lang   text := agent.fn_person_lang(COALESCE(p_person, agent.fn_owner_person_id()))->>'lang';
    v_shift  int;
    v_blocks text[];
    v_k      text;
    v_b      jsonb;
    v_d      jsonb;
    v_label  text;
    v_bt     jsonb;
    v_dt     jsonb;
    v_new    jsonb;
    v_t      jsonb;
    v_hit    jsonb;
    v_used   text[];
BEGIN
    SELECT COALESCE(max(o.id), 0) INTO v_shift FROM core.fn_plan_open_points(v_out) o;
    v_blocks := ARRAY(SELECT DISTINCT b FROM jsonb_each(v_out) s,
                             LATERAL (SELECT jsonb_object_keys(s.value->'data') WHERE jsonb_typeof(s.value->'data') = 'object') x(b));

    FOR v_k, v_b IN SELECT key, value FROM jsonb_each(CASE WHEN jsonb_typeof(p_base) = 'object' THEN p_base ELSE '{}'::jsonb END) LOOP
        v_d := v_out->v_k;
        IF jsonb_typeof(v_b) <> 'object' THEN
            CONTINUE;
        END IF;
        -- Uebernahme-Form des gueltigen Abschnitts: Marken neu, vergebene Bloecke heraus, Punkt-Nummern hinter die des Entwurfs
        v_bt := COALESCE((SELECT jsonb_agg(agent.fn_advisor_carry(t, v_blocks, v_shift) || jsonb_build_object('was', COALESCE(t->>'topic', '')) ORDER BY i)
                            FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_b->'topics') = 'array' THEN v_b->'topics' ELSE '[]'::jsonb END) WITH ORDINALITY AS x(t, i)
                           WHERE jsonb_typeof(t) = 'object'), '[]'::jsonb);
        IF v_bt = '[]'::jsonb THEN
            v_b := agent.fn_advisor_carry(v_b, v_blocks, v_shift) || '{"was": ""}'::jsonb;
        ELSE
            -- legacy_data = was kein Thema traegt
            v_b := (agent.fn_advisor_carry(v_b, v_blocks || ARRAY(SELECT jsonb_object_keys(t->'data') FROM jsonb_array_elements(v_bt) t
                                                                   WHERE jsonb_typeof(t->'data') = 'object'), v_shift) - 'carried' - 'legacy_data');
            v_b := agent.fn_advisor_section_data((v_b - 'data') || jsonb_build_object('topics', v_bt)
                       || CASE WHEN v_b ? 'data' THEN jsonb_build_object('legacy_data', v_b->'data') ELSE '{}'::jsonb END);
        END IF;
        IF jsonb_typeof(v_d) IS DISTINCT FROM 'object' THEN
            v_out := v_out || jsonb_build_object(v_k, v_b);
            CONTINUE;
        END IF;

        v_dt := CASE WHEN jsonb_typeof(v_d->'topics') = 'array' THEN v_d->'topics' ELSE '[]'::jsonb END;
        IF v_bt = '[]'::jsonb AND v_dt = '[]'::jsonb THEN
            v_out := v_out || jsonb_build_object(v_k, agent.fn_advisor_inherit(v_d, v_b) || '{"was": ""}'::jsonb);
            CONTINUE;
        END IF;
        v_label := core.fn_ui_text(v_pkg || '.plan_section.' || v_k, v_lang);
        IF v_dt = '[]'::jsonb AND btrim(COALESCE(v_d->>'content', '')) <> '' THEN
            v_dt := jsonb_build_array(agent.fn_advisor_text_topic(v_d, v_label, ARRAY(SELECT lower(btrim(t->>'topic')) FROM jsonb_array_elements(v_bt) t)));
            v_d  := v_d - 'content' - 'why' - 'data' - 'open_points';
        ELSIF v_bt = '[]'::jsonb AND btrim(COALESCE(v_b->>'content', v_b->>'legacy_content', '')) <> '' THEN
            v_bt := jsonb_build_array(agent.fn_advisor_text_topic(v_b, v_label, ARRAY(SELECT lower(btrim(t->>'topic')) FROM jsonb_array_elements(v_dt) t))
                                      || '{"was": ""}'::jsonb);
            v_b  := '{}'::jsonb;
        END IF;
        -- Reihenfolge des gueltigen Plans, dahinter die neuen Themen des Entwurfs
        v_new := '[]'::jsonb;
        v_used := '{}';
        FOR v_t IN SELECT t FROM jsonb_array_elements(v_bt) WITH ORDINALITY AS x(t, i) ORDER BY i LOOP
            SELECT t INTO v_hit FROM jsonb_array_elements(v_dt) t WHERE lower(btrim(t->>'topic')) = lower(btrim(v_t->>'topic')) LIMIT 1;
            IF FOUND THEN
                v_t := agent.fn_advisor_inherit(v_hit, v_t) || jsonb_build_object('was', v_t->'was');
                v_used := v_used || lower(btrim(v_t->>'topic'));
            END IF;
            v_new := v_new || jsonb_build_array(v_t);
        END LOOP;
        v_new := v_new || COALESCE((SELECT jsonb_agg(t ORDER BY i) FROM jsonb_array_elements(v_dt) WITH ORDINALITY AS x(t, i)
                                     WHERE NOT lower(btrim(COALESCE(t->>'topic', ''))) = ANY (v_used)), '[]'::jsonb);
        v_t := COALESCE(v_b->'legacy_data', '{}'::jsonb) || COALESCE(v_d->'legacy_data', '{}'::jsonb);
        v_out := v_out || jsonb_build_object(v_k, agent.fn_advisor_section_data((v_d - 'legacy_data') || jsonb_build_object('topics', v_new)
                     || CASE WHEN v_t = '{}'::jsonb THEN '{}'::jsonb ELSE jsonb_build_object('legacy_data', v_t) END));
    END LOOP;
    RETURN v_out;
END;
$$;

-- agent.fn_advisor_carry(p_obj, p_blocks, p_shift): Thema oder Abschnitt in Uebernahme-Form: carried, ohne die genannten Bloecke,
-- offene Punkte um p_shift verschoben; Marken eines frueheren Entwurfs (was, gone, gone_at, change_reason) fallen weg.
CREATE OR REPLACE FUNCTION agent.fn_advisor_carry(p_obj jsonb, p_blocks text[], p_shift int)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT (p_obj - 'was' - 'gone' - 'gone_at' - 'change_reason' - 'data' - 'open_points') || '{"carried": true}'::jsonb
        || CASE WHEN jsonb_typeof(p_obj->'data') = 'object' AND (p_obj->'data') - p_blocks <> '{}'::jsonb
                THEN jsonb_build_object('data', (p_obj->'data') - p_blocks) ELSE '{}'::jsonb END
        || CASE WHEN jsonb_typeof(p_obj->'open_points') = 'array'
                THEN jsonb_build_object('open_points', (SELECT COALESCE(jsonb_agg(o || jsonb_build_object('id', (o->>'id')::int + p_shift) ORDER BY i), '[]'::jsonb)
                                                          FROM jsonb_array_elements(p_obj->'open_points') WITH ORDINALITY AS x(o, i)))
                ELSE '{}'::jsonb END;
$$;

-- agent.fn_advisor_inherit(p_own, p_carried): dasselbe Thema (bzw. der Abschnitts-Text) auf beiden Seiten: der Entwurf gilt, ohne
-- eigene data behaelt er die uebernommenen Bloecke, die offenen Punkte beider Seiten bleiben.
CREATE OR REPLACE FUNCTION agent.fn_advisor_inherit(p_own jsonb, p_carried jsonb)
RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
-- plpgsql: core.fn_plan_merge_points kommt alphabetisch spaeter, eine sql-fn pruefte den Body schon beim CREATE.
BEGIN
    RETURN p_own
        || CASE WHEN NOT p_own ? 'data' AND p_carried ? 'data' THEN jsonb_build_object('data', p_carried->'data') ELSE '{}'::jsonb END
        || CASE WHEN p_carried ? 'open_points'
                THEN jsonb_build_object('open_points', core.fn_plan_merge_points(p_own->'open_points', p_carried->'open_points')) ELSE '{}'::jsonb END;
END;
$$;

-- agent.fn_advisor_take_blocks(p_state, p_blocks, p_section, p_topic): nimmt neu gesendete Bloecke aus allem noch Uebernommenen
-- (carried) und aus legacy_data; das Ziel selbst (Abschnitt + Thema, ohne Thema der Abschnitt) bleibt. Gespeicherte Themen des
-- Entwurfs behalten ihren Block (dann block_in_two_topics bzw. die Ablehnung im Publish).
CREATE OR REPLACE FUNCTION agent.fn_advisor_take_blocks(p_state jsonb, p_blocks text[], p_section text, p_topic text)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_object_agg(s.key, CASE
               WHEN jsonb_typeof(s.value) <> 'object' THEN s.value
               WHEN jsonb_typeof(s.value->'topics') = 'array' AND jsonb_array_length(s.value->'topics') > 0 THEN
                   agent.fn_advisor_section_data(s.value
                       || CASE WHEN jsonb_typeof(s.value->'legacy_data') = 'object'
                               THEN jsonb_build_object('legacy_data', (s.value->'legacy_data') - p_blocks) ELSE '{}'::jsonb END
                       || jsonb_build_object('topics', (
                              SELECT jsonb_agg(CASE WHEN t->'carried' = 'true'::jsonb AND jsonb_typeof(t->'data') = 'object'
                                                         AND NOT (s.key = p_section AND lower(btrim(t->>'topic')) IS NOT DISTINCT FROM lower(p_topic))
                                                    THEN t || jsonb_build_object('data', (t->'data') - p_blocks) ELSE t END ORDER BY i)
                                FROM jsonb_array_elements(s.value->'topics') WITH ORDINALITY AS x(t, i))))
               WHEN s.value->'carried' = 'true'::jsonb AND jsonb_typeof(s.value->'data') = 'object' AND NOT (s.key = p_section AND p_topic IS NULL)
                   THEN s.value || jsonb_build_object('data', (s.value->'data') - p_blocks)
               ELSE s.value END), '{}'::jsonb)
      FROM jsonb_each(p_state) AS s;
$$;

CREATE OR REPLACE FUNCTION agent.fn_advisor_fill_draft(p_plan_id int)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_plan  agent.advisor_plans%ROWTYPE;
    v_base  int;
    v_state jsonb;
BEGIN
    SELECT * INTO v_plan FROM agent.advisor_plans WHERE id = p_plan_id AND status = 'draft' FOR UPDATE;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF v_plan.base_plan_id IS NULL THEN
        SELECT ap.id, agent.fn_advisor_fill_state(ap.interview_state, v_plan.interview_state, v_plan.domain, v_plan.person_id) INTO v_base, v_state
          FROM agent.advisor_plans ap
         WHERE ap.domain = v_plan.domain AND ap.person_id IS NOT DISTINCT FROM v_plan.person_id AND ap.status = 'active';
    END IF;
    IF v_base IS NULL THEN
        RETURN v_plan.interview_state;
    END IF;
    UPDATE agent.advisor_plans SET interview_state = v_state, base_plan_id = v_base WHERE id = v_plan.id;
    UPDATE agent.handoff_tasks SET status = 'open'
     WHERE domain = v_plan.domain AND (v_plan.person_id IS NULL OR person_id = v_plan.person_id) AND created_at >= v_plan.created_at
       AND follows_task_id IS NULL AND status = 'working' AND core.fn_handoff_status_now(status, claimed_at) = 'open';
    UPDATE agent.handoff_tasks SET status = 'planned', claimed_at = NULL
     WHERE domain = v_plan.domain AND (v_plan.person_id IS NULL OR person_id = v_plan.person_id) AND created_at >= v_plan.created_at
       AND follows_task_id IS NULL AND (status = 'open' OR (status = 'deferred' AND claimed_at IS NULL));
    RETURN v_state;
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_fill_draft(int) FROM public;

-- agent.fn_advisor_restore_topic(p_base, p_state, p_section, p_topic) -> jsonb: ein im Entwurf gestrichenes Thema, das doch wieder
-- gespeichert wird, ist nicht neu: der Stand mit dem Thema des gueltigen Plans (p_base) in Uebernahme-Form wie beim Auffuellen (was,
-- Zahlen ohne inzwischen vergebene Bloecke, offene Punkte mit freien Nummern). Gesucht wird unter der letzten Bezeichnung im Entwurf
-- (gone), sonst unter der des gueltigen Plans. NULL = nichts zurueckzuholen (steht noch im Entwurf, heisst dort anders, war dort neu
-- (gone traegt null), fehlt im gueltigen Plan). Rechnet nur, ohne Write.
CREATE OR REPLACE FUNCTION agent.fn_advisor_restore_topic(p_base int, p_state jsonb, p_section text, p_topic text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_topics jsonb := p_state->p_section->'topics';
    v_gone   jsonb := COALESCE(p_state->p_section->'gone', '{}'::jsonb);
    v_was    text  := CASE WHEN v_gone ? lower(p_topic) THEN v_gone->>lower(p_topic) ELSE p_topic END;
    v_hit    jsonb;
BEGIN
    IF p_base IS NULL OR p_topic IS NULL OR v_was IS NULL OR jsonb_typeof(v_topics) IS DISTINCT FROM 'array'
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_topics) t WHERE lower(btrim(t->>'topic')) = lower(p_topic)) THEN
        RETURN NULL;
    END IF;
    -- Bezeichnungen des Entwurfs leer: ein neues Thema unter der alten Bezeichnung verschmilzt sonst mit dem gesuchten
    SELECT t || jsonb_build_object('topic', p_topic) INTO v_hit
      FROM agent.advisor_plans ap,
           jsonb_array_elements(agent.fn_advisor_fill_state(ap.interview_state, jsonb_set(p_state, ARRAY[p_section, 'topics'],
               (SELECT jsonb_agg(o || '{"topic": ""}'::jsonb) FROM jsonb_array_elements(v_topics) o)), ap.domain, ap.person_id)->p_section->'topics') t
     WHERE ap.id = p_base AND t->'carried' = 'true'::jsonb AND lower(t->>'was') = lower(v_was)
       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_topics) o WHERE lower(o->>'was') = lower(t->>'was'))
     LIMIT 1;
    IF v_hit IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_set(p_state, ARRAY[p_section, 'topics'], v_topics || jsonb_build_array(v_hit));
END;
$$;

-- agent.fn_advisor_merge_blocks(p_old, p_new, p_keep): Zahlen-Bloecke eines Themas nach einem Save. p_new NULL = bleiben, {} = alle
-- heraus; p_keep (das Thema stand schon im gueltigen Plan) laesst dabei nicht gesendete stehen, {"<block>": null} nimmt einen heraus.
CREATE OR REPLACE FUNCTION agent.fn_advisor_merge_blocks(p_old jsonb, p_new jsonb, p_keep boolean)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN p_new IS NULL THEN p_old
                WHEN jsonb_typeof(p_new) <> 'object' THEN p_new
                WHEN p_new = '{}'::jsonb THEN NULL
                ELSE NULLIF(jsonb_strip_nulls(CASE WHEN p_keep AND jsonb_typeof(p_old) = 'object' THEN p_old ELSE '{}'::jsonb END || p_new), '{}'::jsonb) END;
$$;

-- agent.fn_advisor_save_tasks(p) -> jsonb (Ids der neuen): vereinbarte Aufgaben eines Saves (WRITE, nur aus
-- agent.fn_advisor_save_section nach allen Pruefungen). Eingabe: plan_id (Entwurf), base (base_plan_id oder NULL), domain, package,
-- person_id, section_key, topic, was, replaces (alte Bezeichnung), remove, restored (gestrichenes Thema kommt zurueck), given (Liste
-- angegeben), topics (des Abschnitts nach dem Save), tasks, checked (Vorpruefung je Aufgabe), open_points (des Ziels), at (nur beim Abspielen eines Schritts: sein Zeitpunkt; was seither einzeln gestrichen wurde, entsteht nicht neu). Ohne base (erster Plan) ersetzt eine angegebene Liste die offenen.
-- Mit base zaehlt bis zum Publish nur der gueltige Plan: neue entstehen als planned, geloescht und umbenannt werden nur eigene
-- planned; die des gueltigen Plans (auch beanspruchte) bekommen replaced_by_plan_id und bleiben bis dahin eintragbar.
CREATE OR REPLACE FUNCTION agent.fn_advisor_save_tasks(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_plan   int     := (p->>'plan_id')::int;
    v_based  boolean := p->>'base' IS NOT NULL;
    v_domain text    := p->>'domain';
    v_person text    := p->>'person_id';
    v_key    text    := p->>'section_key';
    v_topic  text    := p->>'topic';
    v_was    text    := p->>'was';
    v_remove boolean := (p->>'remove')::boolean;
    -- Themenlose gehoeren zum uebernommenen Alt-Text-Thema (was = ''), wenn der Abschnitt eins hat; sonst traegt jedes neu gespeicherte
    -- Thema die volle Liste des Abschnitts, ein gestrichenes nicht.
    v_loose  boolean := COALESCE(v_was = '', false) OR NOT (v_remove OR EXISTS (SELECT 1 FROM jsonb_array_elements(p->'topics') t WHERE t->>'was' = ''));
    v_ids    jsonb;
BEGIN
    -- Ersetztes Thema: seine Aufgaben ziehen mit (Endzustaende sind unveraenderlich); die des gueltigen Plans benennt der Publish ueber was um.
    IF lower(p->>'replaces') <> lower(v_topic) THEN
        UPDATE agent.handoff_tasks SET topic = v_topic
         WHERE domain = v_domain AND section_key = v_key AND person_id IS NOT DISTINCT FROM v_person AND lower(topic) = lower(p->>'replaces')
           AND CASE WHEN v_based THEN status = 'planned' ELSE status IN ('open', 'working', 'deferred') END;
    END IF;
    -- Weggelassen = unveraendert: eine Prosa-Korrektur ohne den optionalen Parameter darf nichts Vereinbartes loeschen.
    IF (p->>'given')::boolean THEN
        DELETE FROM agent.handoff_tasks
         WHERE domain = v_domain AND section_key = v_key AND person_id IS NOT DISTINCT FROM v_person AND follows_task_id IS NULL
           AND CASE WHEN v_based THEN status = 'planned' ELSE status = 'open' OR (status = 'deferred' AND claimed_at IS NULL) END
           AND (v_topic IS NULL OR lower(topic) = lower(v_topic) OR (topic IS NULL AND v_loose));
        -- Ein neues Thema (was NULL) trifft auch gleichnamige, deren Thema im gueltigen Plan fehlt (aus aelteren Versionen), aber
        -- nicht die eines Themas, das jetzt anders heisst.
        UPDATE agent.handoff_tasks h SET replaced_by_plan_id = v_plan
         WHERE v_based AND h.domain = v_domain AND h.section_key = v_key AND h.person_id IS NOT DISTINCT FROM v_person
           AND h.status IN ('open', 'working', 'deferred') AND h.follows_task_id IS NULL
           AND (v_topic IS NULL OR lower(h.topic) = lower(v_was) OR (h.topic IS NULL AND v_loose)
                OR (v_was IS NULL AND lower(h.topic) = lower(v_topic)
                    AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p->'topics') t WHERE lower(t->>'was') = lower(h.topic))));
    END IF;
    -- Zurueckgeholt ohne Liste: was der gueltige Plan vereinbart hat, gilt wieder.
    IF (p->>'restored')::boolean AND NOT (p->>'given')::boolean THEN
        UPDATE agent.handoff_tasks SET replaced_by_plan_id = NULL
         WHERE replaced_by_plan_id = v_plan AND section_key = v_key AND (lower(topic) = lower(v_was) OR (topic IS NULL AND v_was = ''));
    END IF;
    WITH ins AS (
        INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, topic, kind, payload, text, why, wanted,
                                         status, blocked_code, open_point_id, created_at)
        SELECT v_domain, p->>'package', v_person, v_key, v_topic, t->>'kind', COALESCE(NULLIF(t->'payload', 'null'::jsonb), '{}'::jsonb),
               btrim(t->>'text'), NULLIF(btrim(COALESCE(t->>'why', '')), ''), NULLIF(c->'wanted', 'null'::jsonb),
               CASE WHEN v_based THEN 'planned' WHEN c->>'blocked_code' IS NOT NULL THEN 'deferred' ELSE 'open' END, c->>'blocked_code',
               (SELECT (o->>'id')::int FROM jsonb_array_elements(p->'open_points') o
                 WHERE NOT o ? 'resolved_at' AND core.fn_text_same(o->>'text', t->>'rest') LIMIT 1), COALESCE((p->>'at')::timestamptz, now())
        FROM jsonb_array_elements(p->'tasks') WITH ORDINALITY AS x(t, i), LATERAL (SELECT p->'checked'->(i::int - 1)) AS k(c)
       WHERE NOT EXISTS (SELECT 1 FROM agent.handoff_tasks d WHERE d.domain = v_domain AND d.section_key = v_key AND d.person_id IS NOT DISTINCT FROM v_person
                            AND d.status = 'cancelled' AND d.created_at = (p->>'at')::timestamptz AND d.kind = t->>'kind' AND d.text = btrim(t->>'text')
                            AND d.payload = COALESCE(NULLIF(t->'payload', 'null'::jsonb), '{}'::jsonb)) ORDER BY i
        RETURNING id
    )
    SELECT COALESCE(jsonb_agg(id ORDER BY id), '[]'::jsonb) INTO v_ids FROM ins;
    RETURN v_ids;
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_save_tasks(jsonb) FROM public;

-- agent.fn_advisor_replaced_done(p_plan_id) -> NULL oder die Ablehnung des Publish {ok:false, code:'replaced_entry_done', entries:[{section_key,
-- topic, entered[], planned[]}], reason}. Eine ersetzte Vormerkung bleibt bis zum Publish eintragbar; ist sie inzwischen erledigt, legte die
-- vorher geplante Nachfolge dasselbe ein zweites Mal an (ihr Soll ist unveraenderlich, der Buchhalter fuehrt es woertlich aus). Abgelehnt wird,
-- bis die Liste des Themas neu vereinbart ist (dann juenger als der Abschluss). Nachfolge = geplante des Themas mit derselben Herkunft
-- (was), bei einem gestrichenen Thema die der neuen Themen des Abschnitts (ob beides zusammengehoert, weiss nur der Berater). topic NULL =
-- Abschnitt ohne Themen; eine geplante ohne Thema nennt das Thema, dessen Liste sie abloest (das mit dem Alt-Text, was = '').
-- Grenze: Bleibt das alte Thema mit geleerter Liste stehen oder liegt der Ersatz in einem anderen Abschnitt, greift die Ablehnung nicht.
-- Sperrt die ersetzten Zeilen: bis zum Tausch wird keine mehr erledigt.
CREATE OR REPLACE FUNCTION agent.fn_advisor_replaced_done(p_plan_id int)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM 1 FROM agent.handoff_tasks WHERE replaced_by_plan_id = p_plan_id ORDER BY id FOR UPDATE;
    RETURN (
        SELECT jsonb_build_object('ok', false, 'code', 'replaced_entry_done',
                   'entries', jsonb_agg(to_jsonb(g) - 'labels' ORDER BY g.section_key, g.topic),
                   'reason', 'an entry of the current plan that this draft replaces was entered in the meantime, publishing may set up a second one: '
                       || string_agg(format('%s is entered, %s still plans %s', g.labels, COALESCE('topic "' || g.topic || '"', format('section "%s" without a topic', g.section_key)),
                                            g.planned), '; ' ORDER BY g.section_key, g.topic)
                       || '. Tell the user in one sentence and propose exactly what is named here again with its full handoff_tasks list: change the existing thing by '
                       || 'its name instead of creating a new one; when the two are unrelated or the user wants both, the same list again is enough')
          FROM (SELECT n.section_key, l.topic, jsonb_agg(DISTINCT d.text) AS entered, jsonb_agg(DISTINCT n.text) AS planned,
                       string_agg(DISTINCT format('"%s"', d.text) || COALESCE((SELECT ' (' || string_agg(concat_ws(' #', x->>'type', x->>'id'), ', ') || ')'
                                                                                 FROM jsonb_array_elements(d.entered_refs) x), ''), ', ') AS labels
                  FROM agent.advisor_plans ap
                  JOIN agent.handoff_tasks d ON d.replaced_by_plan_id = ap.id AND d.status = 'done'
                  JOIN agent.handoff_tasks n ON n.domain = d.domain AND n.person_id = d.person_id AND n.section_key = d.section_key
                                            AND n.status = 'planned' AND n.created_at < d.closed_at
                 CROSS JOIN LATERAL (SELECT ap.interview_state->n.section_key AS sec) s
                 CROSS JOIN LATERAL (SELECT COALESCE(n.topic, (SELECT t->>'topic' FROM jsonb_path_query(s.sec, '$.topics[*]') WITH ORDINALITY AS x(t, i)
                                                                ORDER BY (t->>'was') IS NOT DISTINCT FROM '' DESC, i LIMIT 1)) AS topic) l
                 WHERE ap.id = p_plan_id
                   AND (d.topic IS NULL OR n.topic IS NULL OR EXISTS (
                        SELECT 1 FROM jsonb_path_query(s.sec, '$.topics[*]') t
                         WHERE lower(t->>'topic') = lower(n.topic)
                           AND (lower(t->>'was') = lower(d.topic) OR (NOT t ? 'was' AND NOT EXISTS (
                                SELECT 1 FROM jsonb_path_query(s.sec, '$.topics[*]') o WHERE lower(o->>'was') = lower(d.topic))))))
                 GROUP BY n.section_key, l.topic) g
        HAVING count(*) > 0);
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_replaced_done(int) FROM public;
