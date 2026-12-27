-- ============================================================
-- agent.fn_advisor_change_params(p_plan_id, p) (READ, STABLE) -- Veroeffentlichungs-Angaben einer kleinen Aenderung vervollstaendigen
--   Die Schlussfrage (agent.fn_advisor_propose_change) ersetzt die vorige desselben Entwurfs. Ohne das hier ginge eine dort schon
--   vereinbarte Erinnerung still verloren, und das Plan-Dokument verloere seine Termine: agent.fn_advisor_compose_plan_md setzt sie nur
--   aus der uebergebenen Liste zusammen.
--   Eingabe: p_plan_id (Entwurf), p (Felder von agent.fn_advisor_publish_plan). Je Bezeichnung (getrimmt, ohne Gross-/Kleinschreibung)
--     gewinnt p, dann die letzte Schlussfrage dieses Entwurfs, dann die bevorstehenden Termine, die der gueltige Plan im Dokument nennt.
--     Ein Name steht danach nur in einer der Listen reminders, declined, retire.
--   Rueckgabe: p mit diesen drei Listen. Hat weder p noch die letzte Frage reminders, bleibt p unveraendert: die Pflicht, Termine zu
--     sammeln (plan_sync_missing), prueft der Aufrufer. Unlesbare Listen bleiben ebenfalls stehen, die Veroeffentlichung lehnt sie ab.
--   Tests: tests/db/core/test_fn_advisor_propose_change.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_advisor_change_params(p_plan_id int, p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_prev jsonb;
    v_all  jsonb;
BEGIN
    SELECT c.payload->'params' INTO v_prev FROM agent.chat_prompts c
     WHERE c.plan_id = p_plan_id AND c.kind = 'plan_change' AND c.payload ? 'params' ORDER BY c.id DESC LIMIT 1;
    IF btrim(COALESCE(p->>'reminders', '')) = '' AND btrim(COALESCE(v_prev->>'reminders', '')) = '' THEN
        RETURN p;
    END IF;
    BEGIN
        WITH src AS (
            SELECT 1 AS prio, k AS list, e FROM unnest(ARRAY['reminders', 'declined', 'retire']) k, jsonb_array_elements(core.fn_jsonb_list(p->k)) e
            UNION ALL
            SELECT 2, k, e FROM unnest(ARRAY['reminders', 'declined', 'retire']) k, jsonb_array_elements(core.fn_jsonb_list(v_prev->k)) e
            UNION ALL
            SELECT 3, 'reminders', jsonb_build_object('label', t.label, 'remind_on', t.due_date::text)
                                   || CASE WHEN t.warn_days_before > 0 THEN '{"deadline": true}'::jsonb ELSE '{}'::jsonb END
              FROM agent.advisor_plans d
              JOIN agent.advisor_plans a ON a.domain = d.domain AND a.person_id IS NOT DISTINCT FROM d.person_id AND a.status = 'active'
              JOIN agent.monitor_triggers t ON t.domain = d.domain AND t.trigger_type = 'date' AND t.status <> 'disabled' AND t.due_date >= core.fn_today()
             WHERE d.id = p_plan_id AND position(' · ' || btrim(t.label) IN COALESCE(a.plan_md, '')) > 0
        ), pick AS (
            SELECT s.list, s.e FROM src s
             WHERE NOT EXISTS (SELECT 1 FROM src n WHERE n.prio < s.prio AND lower(btrim(n.e->>'label')) = lower(btrim(s.e->>'label')))
               -- die vorige Frage lag vielleicht Wochen: ein inzwischen vergangener Tag braucht keine Erinnerung mehr
               AND NOT (s.prio = 2 AND s.list = 'reminders' AND s.e->>'remind_on' < core.fn_today()::text)
               -- nur auf der vorigen Frage vereinbart, nie angelegt: Absagen heisst weglassen, abzuschalten gibt es nichts (retire_unknown)
               AND NOT (s.list = 'retire' AND EXISTS (SELECT 1 FROM src n WHERE n.prio = 2 AND n.list = 'reminders' AND lower(btrim(n.e->>'label')) = lower(btrim(s.e->>'label')))
                        AND NOT EXISTS (SELECT 1 FROM agent.advisor_plans d JOIN agent.monitor_triggers t ON t.domain = d.domain
                                         WHERE d.id = p_plan_id AND lower(btrim(t.label)) = lower(btrim(s.e->>'label'))))
        )
        SELECT jsonb_object_agg(k, (SELECT COALESCE(jsonb_agg(x.e ORDER BY x.e->>'remind_on', x.e->>'label'), '[]'::jsonb) FROM pick x WHERE x.list = k))
          INTO v_all FROM unnest(ARRAY['reminders', 'declined', 'retire']) k;
    EXCEPTION WHEN data_exception OR raise_exception THEN
        RETURN p;
    END;
    RETURN p || v_all;
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_change_params(int, jsonb) FROM public;
