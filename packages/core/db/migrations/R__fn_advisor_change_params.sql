-- ============================================================
-- agent.fn_advisor_change_params(p_plan_id, p) (READ, STABLE) -- Veroeffentlichungs-Angaben einer kleinen Aenderung vervollstaendigen
--   Die Schlussfrage (agent.fn_advisor_propose_change) ersetzt die vorige desselben Entwurfs. Ohne das hier ginge eine dort schon
--   vereinbarte Erinnerung still verloren, und das Plan-Dokument verloere seine Termine: agent.fn_advisor_compose_plan_md setzt sie nur
--   aus der uebergebenen Liste zusammen.
--   Eingabe: p_plan_id (Entwurf), p (Felder von agent.fn_advisor_publish_plan). Je Bezeichnung (getrimmt, ohne Gross-/Kleinschreibung)
--     gewinnt p, dann die letzte Schlussfrage dieses Entwurfs, dann die bevorstehenden Termine, die der gueltige Plan im Dokument nennt.
--     Diese letzten tragen from_plan:true und werden bei jedem Aufruf frisch aus agent.monitor_triggers gelesen, auch beim Tipp
--     (agent.fn_prompt_answer_plan_change): hat die Person eine Erinnerung verschoben oder geloescht, waehrend die Frage wartete, machte
--     ihr Ja das sonst unbemerkt rueckgaengig.
--     check_findings: bewusst offen gelassene Funde der letzten Schlussfrage bleiben (je Text, p gewinnt), sonst verschwaende mit der
--     naechsten kleinen Aenderung ein Widerspruch, den niemand geklaert hat; der Berater schickt denselben Text als resolved, sobald er es ist.
--   Rueckgabe: p mit reminders, declined, retire (ein Name steht danach nur in einer davon) und ergaenzten check_findings. Hat weder p noch die letzte Frage reminders,
--     bleibt p unveraendert: die Pflicht, Termine zu sammeln (plan_sync_missing), prueft der Aufrufer. Unlesbare Listen bleiben ebenfalls
--     stehen, die Veroeffentlichung lehnt sie ab.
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
            SELECT 1 AS prio, k AS list, e, lower(btrim(e->>'label')) AS id
              FROM unnest(ARRAY['reminders', 'declined', 'retire']) k, jsonb_array_elements(core.fn_jsonb_list(p->k)) e
             WHERE NOT COALESCE((e->>'from_plan')::boolean, false)
            UNION ALL
            SELECT 2, k, e, lower(btrim(e->>'label')) FROM unnest(ARRAY['reminders', 'declined', 'retire']) k, jsonb_array_elements(core.fn_jsonb_list(v_prev->k)) e
             WHERE NOT COALESCE((e->>'from_plan')::boolean, false)
               -- die vorige Frage lag vielleicht Wochen: ein inzwischen vergangener Tag braucht keine Erinnerung mehr
               AND NOT (k = 'reminders' AND e->>'remind_on' < core.fn_today()::text)
            UNION ALL
            SELECT 3, 'reminders', jsonb_build_object('label', t.label, 'remind_on', t.due_date::text, 'from_plan', true)
                                   || CASE WHEN t.warn_days_before > 0 THEN '{"deadline": true}'::jsonb ELSE '{}'::jsonb END, lower(btrim(t.label))
              FROM agent.advisor_plans d
              JOIN agent.advisor_plans a ON a.domain = d.domain AND a.person_id IS NOT DISTINCT FROM d.person_id AND a.status = 'active'
              JOIN agent.monitor_triggers t ON t.domain = d.domain AND t.trigger_type = 'date' AND t.status <> 'disabled' AND t.due_date >= core.fn_today()
             -- bis zum Zeilenende: "Steuer" ist nicht "Steuererklaerung"
             WHERE d.id = p_plan_id AND position(' · ' || lower(btrim(t.label)) || E'\n' IN lower(COALESCE(a.plan_md, '')) || E'\n') > 0
        ), pick AS (
            -- Ein mitgeschickter Termin, der schon genau so besteht, ist nicht neu vorgeschlagen: auch er folgt dem Stand beim Tipp.
            SELECT s.list, COALESCE((SELECT n.e FROM src n WHERE s.list = 'reminders' AND n.prio = 3 AND n.id = s.id
                                        AND n.e->>'remind_on' = s.e->>'remind_on' LIMIT 1), s.e) AS e FROM src s
             WHERE NOT EXISTS (SELECT 1 FROM src n WHERE n.prio < s.prio AND n.id = s.id)
               -- Absagen heisst weglassen, wo es nichts mehr abzuschalten gibt: nur auf der vorigen Frage vereinbart, oder seit ihr
               -- geloescht. Sonst scheiterte jeder weitere Vorschlag an retire_unknown.
               AND NOT (s.list = 'retire' AND EXISTS (SELECT 1 FROM src n WHERE n.prio = 2 AND n.id = s.id)
                        AND NOT EXISTS (SELECT 1 FROM agent.advisor_plans d JOIN agent.monitor_triggers t ON t.domain = d.domain
                                         WHERE d.id = p_plan_id AND lower(btrim(t.label)) = s.id))
        )
        SELECT jsonb_object_agg(k, (SELECT COALESCE(jsonb_agg(x.e ORDER BY x.e->>'remind_on', x.e->>'label'), '[]'::jsonb) FROM pick x WHERE x.list = k))
          INTO v_all FROM unnest(ARRAY['reminders', 'declined', 'retire']) k;
        IF btrim(COALESCE(p->>'check_findings', '')) <> '' THEN
            SELECT v_all || jsonb_build_object('check_findings', core.fn_jsonb_list(p->'check_findings') || COALESCE(jsonb_agg(f), '[]'::jsonb)) INTO v_all
              FROM jsonb_array_elements(core.fn_jsonb_list(v_prev->'check_findings')) f
             WHERE f->>'outcome' IS DISTINCT FROM 'resolved'
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(core.fn_jsonb_list(p->'check_findings')) n WHERE lower(btrim(n->>'text')) = lower(btrim(f->>'text')));
        END IF;
    EXCEPTION WHEN data_exception OR raise_exception THEN
        RETURN p;
    END;
    RETURN p || v_all;
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_change_params(int, jsonb) FROM public;
