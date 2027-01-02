-- ============================================================
-- core.fn_handoff_check_hint(p_chk, p_chat_id) — Kandidaten bzw. Optionen einer abgelehnten Vorpruefung als Satz fuer reason
--   Die Berater-Werkzeuge reichen bei einer Ablehnung nur code + reason an das Modell durch; ohne diesen Zusatz kennt der
--   Berater die Antwort-Knoepfe der Rueckfrage nicht. p_chk = Rueckgabe der Paket-Vorpruefung (core.advisors.handoff_check_fn).
--     handoff_ref_ambiguous -> ' Candidates: <label> | <label>.' (Reihenfolge der Paket-fn)
--     handoff_choice_needed -> ' Options: option=<key> (recommended): <Text> (<Grund>); option=<key>: <Text>. …' (empfohlene zuerst;
--                              Text/Grund aus label_key/reason_key mit params, gerendert in der Sprache der Person des Absenders)
--     sonst ''.
--   Konsumenten: agent.fn_advisor_check_tasks, agent.fn_record_handoff_correction. STABLE, INVOKER.
--   Familie: agent.fn_advisor_check_tasks(p_domain, p_package, p_chat_id, p_tasks) -> jsonb: Vorpruefung aller Eintraege eines Saves (mode agree);
--     Array je Eintrag {wanted, blocked_code} oder die Ablehnung als Objekt {ok:false, code, reason, task_index}. Ruft agent.fn_advisor_save_step
--     vor jedem Write, damit bei einer Ablehnung kein Entwurf entsteht. VOLATILE, INVOKER.
--   Tests: tests/db/core/test_fn_advisor_save_section_handoffs.sql, tests/db/core/test_fn_record_handoff_correction.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_handoff_check_hint(p_chk jsonb, p_chat_id text)
RETURNS text
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_lang text;
    v_out  text;
BEGIN
    IF p_chk->>'code' = 'handoff_ref_ambiguous' AND jsonb_typeof(p_chk->'candidates') = 'array' THEN
        SELECT string_agg(c->>'label', ' | ' ORDER BY o) INTO v_out
          FROM jsonb_array_elements(p_chk->'candidates') WITH ORDINALITY AS x(c, o);
        RETURN COALESCE(' Candidates: ' || v_out || '.', '');
    END IF;
    IF p_chk->>'code' = 'handoff_choice_needed' AND jsonb_typeof(p_chk->'options') = 'array' THEN
        v_lang := agent.fn_person_lang(core.fn_handoff_person(p_chat_id))->>'lang';
        SELECT string_agg('option=' || (x.e->>'key')
                          || CASE WHEN x.e->'recommended' = 'true'::jsonb THEN ' (recommended)' ELSE '' END || ': '
                          || core.fn_ui_text(x.e->>'label_key', v_lang, COALESCE(x.e->'params', '{}'::jsonb))
                          || CASE WHEN COALESCE(x.e->>'reason_key', '') <> ''
                                  THEN ' (' || core.fn_ui_text(x.e->>'reason_key', v_lang, COALESCE(x.e->'params', '{}'::jsonb)) || ')' ELSE '' END,
                          '; ' ORDER BY COALESCE(x.e->'recommended' = 'true'::jsonb, false) DESC, x.o) INTO v_out
          FROM jsonb_array_elements(p_chk->'options') WITH ORDINALITY AS x(e, o);
        RETURN COALESCE(' Options: ' || v_out || '. Save again with option set to the chosen key.', '');
    END IF;
    RETURN '';
END;
$$;
REVOKE ALL ON FUNCTION core.fn_handoff_check_hint(jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION agent.fn_advisor_check_tasks(p_domain text, p_package text, p_chat_id text, p_tasks jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_real    text := regexp_replace(p_domain, '^__e2e_(.+)__$', '\1');
    -- Name aus der Registry (CHECK auf <schema>.fn_<name>), nie aus einer Eingabe
    v_chkfn   regprocedure := to_regprocedure((SELECT a.handoff_check_fn FROM core.advisors a WHERE a.domain = v_real) || '(jsonb)');
    v_chk     jsonb;
    v_checked jsonb := '[]'::jsonb;
    v_ti      int;
BEGIN
    FOR v_ti IN 1 .. jsonb_array_length(p_tasks) LOOP
        v_chk := NULL;
        IF v_chkfn IS NOT NULL THEN
            BEGIN
                EXECUTE format('SELECT %s($1)', v_chkfn::regproc) INTO v_chk USING jsonb_build_object(
                    'mode', 'agree', 'domain', v_real, 'chat_id', p_chat_id,
                    'kind', p_tasks->(v_ti - 1)->>'kind',
                    'payload', COALESCE(NULLIF(p_tasks->(v_ti - 1)->'payload', 'null'::jsonb), '{}'::jsonb),
                    'text', btrim(p_tasks->(v_ti - 1)->>'text'), 'option', p_tasks->(v_ti - 1)->>'option');
            EXCEPTION WHEN OTHERS THEN
                v_chk := NULL;
            END;
        END IF;
        IF v_chk IS NOT NULL AND v_chk->'ok' IS DISTINCT FROM 'true'::jsonb THEN
            RETURN v_chk || jsonb_build_object('ok', false, 'task_index', v_ti,
                'code', COALESCE(v_chk->>'code', 'handoff_not_enterable'),
                'reason', format('handoff_tasks #%s: %s', v_ti, COALESCE(v_chk->>'reason', 'the entry cannot be entered like this'))
                          || core.fn_handoff_check_hint(v_chk, p_chat_id));
        END IF;
        IF v_chk->'unsupported' = 'true'::jsonb AND NOT (core.fn_handoff_blocked_codes(p_package) ? COALESCE(v_chk->>'blocked_code', '')) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'unknown_blocked_code', 'task_index', v_ti,
                'valid_codes', core.fn_handoff_blocked_codes(p_package),
                'reason', format('handoff_tasks #%s: the entry check returned an unknown blocked_code', v_ti));
        END IF;
        v_checked := v_checked || jsonb_build_array(jsonb_build_object(
            'wanted', CASE WHEN jsonb_typeof(v_chk->'calls') = 'array' THEN v_chk->'calls'
                           WHEN jsonb_typeof(v_chk->'call') = 'object' THEN v_chk->'call' END,
            'blocked_code', CASE WHEN v_chk->'unsupported' = 'true'::jsonb THEN v_chk->>'blocked_code' END));
    END LOOP;
    RETURN v_checked;
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_check_tasks(text, text, text, jsonb) FROM public;
