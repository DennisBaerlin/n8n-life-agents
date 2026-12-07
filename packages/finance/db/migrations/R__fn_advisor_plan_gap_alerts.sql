-- ============================================================
-- fn_advisor_plan_gap_alerts (READ, STABLE) -- Berater-Punkt plan_gaps (Teil von fn_advisor_review)
--   Erinnert, wenn am veroeffentlichten Haushalts-Finanzplan etwas fehlt; die Luecken rechnet allein finance.fn_plan_gaps.
--   Nur mit aktivem Plan. Gemeldet werden nie bestaetigte Sektionen (open_sections, Satz plan_gaps_open) und bestaetigte
--   Sektionen ohne verwertbaren Block (missing_blocks, Satz plan_gaps_block); eine fehlende Notreserve hat einen eigenen
--   Satz mit dem Buchhalter-Weg (plan_gaps_reserve). Nur im Entwurf gespeicherte Sektionen (draft_only_sections) meldet
--   die Fortsetzungs-Erinnerung (core.fn_advisor_resume_due), hier nicht doppelt.
--   latch_keys = je Luecke ein Element (open:<sektion>, block:<sektion>.<block>): dieselbe Menge schweigt, eine neue
--   Luecke meldet wieder (Mengen-Alarm der Engine). plan_button = true, wenn eine Plan-Luecke dabei ist: dann wird der
--   Punkt eine Karte mit dem Plan-Knopf (fn_advisor_alert_prompt); nur Notreserve bleibt Zeile der Sammel-Meldung.
--   Abschnittsnamen als verschachtelte Text-Bausteine (finance.plan_section.<key>, verbunden ueber
--   finance.advisor.list_join), damit sie in der Sprache des Empfaengers erscheinen.
--   Eingabe: p_facts jsonb (Sidecar financial_planning.metadata.facts, wie fn_advisor_review ihn liest).
--   Rueckgabe: jsonb-Array mit hoechstens einem Punkt {metric_key, kind, label, value (Anzahl), latch_keys, plan_button, msg}.
--   Rolle: liest ueber fn_plan_gaps agent.advisor_plans, wie fn_advisor_review agent.core_contexts (Haupt-RW-Cron).
--   Tests: tests/db/finance/test_fn_advisor_review.sql (Block PG)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_advisor_plan_gap_alerts(p_facts jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_g       jsonb := finance.fn_plan_gaps(p_facts);
    v_open    text[];
    v_block   text[];
    v_reserve boolean;
    v_latch   jsonb;
BEGIN
    IF NOT COALESCE((v_g->>'has_active_plan')::boolean, false) THEN
        RETURN '[]'::jsonb;
    END IF;
    SELECT COALESCE(array_agg(s ORDER BY i), '{}') INTO v_open
      FROM jsonb_array_elements_text(v_g->'open_sections') WITH ORDINALITY x(s, i);
    SELECT COALESCE(array_agg(d.sec ORDER BY d.i), '{}') INTO v_block
      FROM (SELECT b->>'section' AS sec, min(i) AS i
              FROM jsonb_array_elements(v_g->'missing_blocks') WITH ORDINALITY x(b, i)
             WHERE b->>'section' <> 'emergency_reserve'
             GROUP BY b->>'section') d;
    v_reserve := EXISTS (SELECT 1 FROM jsonb_array_elements(v_g->'missing_blocks') b WHERE b->>'section' = 'emergency_reserve');
    IF cardinality(v_open) = 0 AND cardinality(v_block) = 0 AND NOT v_reserve THEN
        RETURN '[]'::jsonb;
    END IF;
    SELECT COALESCE(jsonb_agg('open:' || s ORDER BY i), '[]'::jsonb) INTO v_latch
      FROM jsonb_array_elements_text(v_g->'open_sections') WITH ORDINALITY x(s, i);
    v_latch := v_latch || (SELECT COALESCE(jsonb_agg('block:' || (b->>'section') || '.' || (b->>'block') ORDER BY i), '[]'::jsonb)
                             FROM jsonb_array_elements(v_g->'missing_blocks') WITH ORDINALITY x(b, i));
    RETURN jsonb_build_array(jsonb_build_object(
        'metric_key',  'plan_gaps',
        'kind',        'plan_gaps',
        'label',       'plan_gaps',
        'value',       jsonb_array_length(v_latch),
        'latch_keys',  v_latch,
        'plan_button', cardinality(v_open) + cardinality(v_block) > 0,
        -- nur vorhandene Saetze: die Karte macht den ersten zur Warn-Zeile
        'msg', (SELECT jsonb_agg(m ORDER BY i) FROM jsonb_array_elements(jsonb_build_array(
            CASE WHEN cardinality(v_open) > 0 THEN core.fn_ui_tpl('finance.advisor.plan_gaps_open',
                jsonb_build_object('sections', finance.fn_plan_section_list(v_open))) END,
            CASE WHEN cardinality(v_block) > 0 THEN core.fn_ui_tpl('finance.advisor.plan_gaps_block',
                jsonb_build_object('sections', finance.fn_plan_section_list(v_block))) END,
            CASE WHEN v_reserve THEN core.fn_ui_tpl('finance.advisor.plan_gaps_reserve') END)) WITH ORDINALITY x(m, i)
                 WHERE m <> 'null'::jsonb)));
END;
$$;

-- finance.fn_plan_section_list(p_keys) -- Anzeigenamen der Plan-Sektionen als ein Text-Baustein: Name (finance.plan_section.<key>)
--   oder verschachtelt finance.advisor.list_join {a: erster Name, b: Rest}, das letzte Paar ueber core.list.pair (A, B und C);
--   gerendert in der Sprache des Empfaengers. NULL bei leerer Liste.
CREATE OR REPLACE FUNCTION finance.fn_plan_section_list(p_keys text[])
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_out jsonb;
    i     int;
BEGIN
    IF COALESCE(cardinality(p_keys), 0) = 0 THEN
        RETURN NULL;
    END IF;
    v_out := core.fn_ui_tpl('finance.plan_section.' || p_keys[cardinality(p_keys)]);
    FOR i IN REVERSE cardinality(p_keys) - 1 .. 1 LOOP
        v_out := core.fn_ui_tpl(CASE WHEN i = cardinality(p_keys) - 1 THEN 'core.list.pair' ELSE 'finance.advisor.list_join' END,
                     jsonb_build_object('a', core.fn_ui_tpl('finance.plan_section.' || p_keys[i]), 'b', v_out));
    END LOOP;
    RETURN v_out;
END;
$$;
