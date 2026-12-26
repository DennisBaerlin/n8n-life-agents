-- ============================================================
-- fn_advisor_changed_after_check (READ, STABLE) -- was am Entwurf nach dem letzten Lesedurchgang gespeichert wurde.
--   Vergleicht saved_at der Themen und der Abschnitte und die Zeit gestrichener Themen (gone_at: {thema: {topic, at}}, schreibt
--   agent.fn_advisor_save_section; nicht mehr, sobald das Thema wieder da ist) mit dem Anlegen der Pruefpunkte des juengsten
--   Durchgangs. Ein uebernommener Vorschlag dieser Schlusspruefung zaehlt nicht: den Fall fuehrt
--   payload.changed; ein spaeteres Speichern desselben Themas zaehlt.
--   Rueckgabe jsonb [{section_key, topic?}] nach Abschnitt (ohne topic = Abschnitts-Text oder ein vor gone_at gestrichenes Thema); [] ohne Durchgang.
--   Tests: tests/db/core/test_fn_advisor_record_check_findings.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_advisor_changed_after_check(p_plan_id int)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    WITH rows AS (
        SELECT c.*, (c.payload->>'pass')::int AS pass FROM agent.chat_prompts c
         WHERE c.plan_id = p_plan_id AND c.kind = 'finding' AND c.status <> 'superseded'
    ), chk AS (
        SELECT min(r.created_at) AS at FROM rows r WHERE r.pass = (SELECT max(pass) FROM rows)
    ), own AS (
        -- beim Tipp selbst ist die Zeile noch offen (decided_at setzt der Dispatcher danach)
        SELECT r.payload->'proposal'->>'section_key' AS sec, lower(btrim(COALESCE(r.payload->'proposal'->>'topic', ''))) AS topic,
               COALESCE(r.decided_at, clock_timestamp()) AS at
          FROM rows r WHERE COALESCE((r.payload->>'changed')::boolean, false)
    ), sec AS (
        SELECT s.key, s.value AS v, (s.value->>'saved_at')::timestamptz AS at
          FROM agent.advisor_plans ap, jsonb_each(CASE WHEN jsonb_typeof(ap.interview_state) = 'object' THEN ap.interview_state ELSE '{}'::jsonb END) s
         WHERE ap.id = p_plan_id AND jsonb_typeof(s.value) = 'object'
    ), top AS (
        SELECT sec.key, t->>'topic' AS topic, i, (t->>'saved_at')::timestamptz AS at
          FROM sec, jsonb_array_elements(CASE WHEN jsonb_typeof(sec.v->'topics') = 'array' THEN sec.v->'topics' ELSE '[]'::jsonb END) WITH ORDINALITY x(t, i)
        UNION ALL
        SELECT sec.key, g.value->>'topic', 0, (g.value->>'at')::timestamptz
          FROM sec, jsonb_each(CASE WHEN jsonb_typeof(sec.v->'gone_at') = 'object' THEN sec.v->'gone_at' ELSE '{}'::jsonb END) g
         WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(sec.v->'topics') = 'array' THEN sec.v->'topics' ELSE '[]'::jsonb END) t
                            WHERE lower(btrim(t->>'topic')) = g.key)
    ), late AS (
        SELECT top.key, top.topic, top.i FROM top, chk
         WHERE top.at > chk.at AND NOT EXISTS (SELECT 1 FROM own WHERE own.sec = top.key AND own.topic = lower(btrim(top.topic)) AND own.at >= top.at)
        UNION ALL
        SELECT sec.key, NULL, 0 FROM sec, chk
         WHERE sec.at > chk.at AND NOT EXISTS (SELECT 1 FROM own WHERE own.sec = sec.key AND own.at >= sec.at)
           AND NOT EXISTS (SELECT 1 FROM top WHERE top.key = sec.key AND top.at = sec.at)
    )
    SELECT COALESCE(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('section_key', key, 'topic', topic)) ORDER BY key, i, topic), '[]'::jsonb) FROM late;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_changed_after_check(int) FROM public;

-- fn_advisor_late_changes (READ, STABLE) -- was daraus beim Veroeffentlichen folgt; Aufrufer agent.fn_advisor_publish_plan.
--   Eingabe: Entwurf, juengster Durchgang, Domain, Sprache der Karte. Rueckgabe: {card_lines} (leer ohne spaete Aenderung) oder vor dem
--   letzten Durchgang (core.fn_advisor_check_max_passes) {refuse: {ok:false, code:'final_check_open', reason}} mit den geaenderten Stellen.
CREATE OR REPLACE FUNCTION agent.fn_advisor_late_changes(p_plan_id int, p_pass int, p_domain text, p_lang text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_late jsonb := agent.fn_advisor_changed_after_check(p_plan_id);
    v_pkg  text := COALESCE((SELECT a.package FROM core.advisors a WHERE a.domain = regexp_replace(p_domain, '^__e2e_(.+)__$', '\1')), 'core');
BEGIN
    IF v_late = '[]' THEN
        RETURN '{"card_lines": []}'::jsonb;
    END IF;
    IF p_pass < core.fn_advisor_check_max_passes() THEN
        RETURN jsonb_build_object('refuse', jsonb_build_object('ok', false, 'code', 'final_check_open',
            'reason', format('the draft changed after the final check (%s): read the whole draft once more, call tool_record_check_findings '
                   || 'with every remaining contradiction or gap ([] if none), then publish',
                   (SELECT string_agg(concat_ws(' / ', e->>'section_key', e->>'topic'), ', ' ORDER BY i)
                      FROM jsonb_array_elements(v_late) WITH ORDINALITY x(e, i)))));
    END IF;
    RETURN jsonb_build_object('card_lines', jsonb_build_array(jsonb_build_object('label', 'core.label.changed_after_check', 'kind', 'text', 'value',
        (SELECT string_agg(COALESCE(core.fn_ui_text(v_pkg || '.plan_section.' || (e->>'section_key'), p_lang), e->>'section_key')
                           || COALESCE(' · ' || (e->>'topic'), ''), ', ' ORDER BY i)
           FROM jsonb_array_elements(v_late) WITH ORDINALITY x(e, i)))));
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_late_changes(int, int, text, text) FROM public;
