-- ============================================================
-- core.fn_advisor_hint_row(p_domain, p_hint, p_lang) — Karte eines Kontohinweises der Art hint (READ)
--   Neue Karten dieser Art legt niemand mehr an: Unter einer Antwort steht nur, was zu ihr gehoert; die Warnung kommt als eigene
--   Meldung (finance.fn_account_short_due). Die Familie haelt nur die Karten, die schon in einem Chat stehen, tippbar und aktuell.
--   Karte: Warnzeile text_key mit params (amount -> core.fn_fmt_money, date -> core.fn_ui_date), Knoepfe now/later; nennt eine eintragbare
--   Vormerkung das Konto (pending_entry) enter/later. Zwischen Karte und Tipp kann der Plan veroeffentlicht sein: der Tipp auf now
--   liest den Stand der Vormerkung neu (core.fn_advisor_handoff_states) und gibt dann den Auftrag von enter.
--   Liefert der Hinweis ein Feld picture (Bild-Spezifikation des Pakets), traegt die Karte es; Unterschrift = die Warnzeile.
--   Familie: core.fn_advisor_hint_row(domain, hint, lang) -> {card, options, payload}: Inhalt der Zeile aus einem Hinweis der
--     hints_fn.
--   Familie: core.fn_advisor_hint_refresh(prompt_id, mode) -> boolean: vor jedem Zeigen einer schon angelegten Hinweis-Zeile
--     (core.fn_next_chat_prompt) und vor jedem Tipp (core.fn_answer_chat_prompt). mode show = Senden, nur im laufenden Plan-Gespraech;
--     check = der Bot hat etwas anderes beantwortet, wie show, aber die Karte im Chat bleibt, wie sie ist;
--     text = „Als Text zeigen“, auch danach; tap = Tipp, auch danach, schreibt nur payload: Karte und Knoepfe der Zeile bleiben
--     die der Nachricht im Chat (zweiter Tipp nach save_failed, Neuzeichnen der alten Nachricht).
--     true = zeigen, die Zeile traegt die heutigen Werte (photo, text_shown_at bleiben);
--     false = zurueckgezogen (superseded, payload.withdrawn): das Plan-Gespraech ruht, der Hinweis ist geloest, nicht mehr urgent
--     oder stillgelegt, die Person darf den Plan nicht mehr schreiben, das Paket ist aus oder der Hinweis nicht lesbar (lieber
--     keine Karte als alte Zahlen). Nur ein eben veroeffentlichter
--     Plan (active, noch frisch) haelt eine unbeantwortete Karte. Zeilen anderer Arten und ohne payload.domain/key: true, unveraendert.
--   Familie: core.fn_prompt_answer_hint(p {prompt, key, chat_id, lang}) = answer_fn der Art hint, Zeile nach dem Tipp =
--     Vergangenheitsform des Knopfs (core.prompt.button.<…>_done in lang): now -> continue mit festem Auftrag an den Berater;
--     enter -> continue mit dem Auftrag, die vereinbarten Eintraege jetzt anzubieten;
--     later -> Merker (core.fn_advisor_defer_hint_key, 30 Tage), then none.
--   Familie: agent.fn_advisor_defer_hint(p) — Werkzeug tool_defer_hint (ohne Gate; "bitte nicht mehr danach fragen"):
--     {domain, chat_id, key} -> {ok:true, key} | {ok:false, code: invalid_input | unknown_hint {keys} | no_permission}.
--   VOLATILE, INVOKER (Host-Rolle), search_path gepinnt; Paket-fns nur ueber Registry + to_regprocedure.
--   Tests: tests/db/finance/test_fn_advisor_hints.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_advisor_hint_row(p_domain text, p_hint jsonb, p_lang text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_par jsonb := COALESCE(p_hint->'params', '{}'::jsonb);
BEGIN
    IF v_par ? 'amount' THEN
        v_par := v_par || jsonb_build_object('amount', core.fn_fmt_money((v_par->>'amount')::numeric, COALESCE(v_par->>'currency', 'EUR'), p_lang));
    END IF;
    IF v_par ? 'date' THEN
        v_par := v_par || jsonb_build_object('date', core.fn_ui_date((v_par->>'date')::date));
    END IF;
    RETURN jsonb_build_object(
        'card', jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'warning', 'key', p_hint->>'text_key', 'params', v_par)))
                || CASE WHEN jsonb_typeof(p_hint->'picture') = 'object' THEN jsonb_build_object('picture', (p_hint->'picture')
                       || jsonb_build_object('caption', jsonb_build_object('key', p_hint->>'text_key', 'params', v_par))) ELSE '{}'::jsonb END,
        'options', CASE WHEN COALESCE((p_hint->>'pending_entry')::boolean, false)
                     THEN '[{"key":"enter","label_key":"core.prompt.button.enter_now"},{"key":"later","label_key":"core.prompt.button.later"}]'::jsonb
                     ELSE '[{"key":"now","label_key":"core.prompt.button.clear_now"},{"key":"later","label_key":"core.prompt.button.later"}]'::jsonb END,
        'payload', jsonb_build_object('domain', p_domain, 'key', p_hint->>'key', 'label', 'hint ' || (p_hint->>'key'), 'account', p_hint->>'account',
            'summary', format('%s on %s (problem date %s, amount %s %s)', p_hint->>'kind', p_hint->>'account',
                              p_hint->'params'->>'date', p_hint->'params'->>'amount', p_hint->'params'->>'currency')));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_advisor_hint_row(text, jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_advisor_hint_refresh(p_prompt_id bigint, p_mode text DEFAULT 'show')
RETURNS boolean
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_row    agent.chat_prompts%ROWTYPE;
    v_domain text;
    v_key    text;
    v_fn     regprocedure;
    v_hints  jsonb;
    v_new    jsonb;
BEGIN
    SELECT * INTO v_row FROM agent.chat_prompts WHERE id = p_prompt_id FOR UPDATE;
    v_domain := v_row.payload->>'domain';
    v_key    := v_row.payload->>'key';
    IF v_row.kind IS DISTINCT FROM 'hint' OR v_domain IS NULL OR v_key IS NULL THEN
        RETURN true;
    END IF;
    SELECT to_regprocedure(a.hints_fn || '(text)') INTO v_fn
      FROM core.advisors a JOIN core.package_registry pr ON pr.package = a.package AND pr.status = 'active'
      LEFT JOIN core.context_scopes cs ON cs.context_name = a.plan_context
     WHERE a.domain = v_domain AND COALESCE(cs.scope, 'household') = 'household'
       AND agent.fn_check_write_permission(COALESCE(cs.write_permission, 'owner_only'), v_row.chat_id, NULL) IS NULL;
    -- active: gerade veroeffentlicht, das Gespraech laeuft noch und die Warnung ist unbeantwortet
    IF v_fn IS NOT NULL AND (p_mode NOT IN ('show', 'check') OR EXISTS (
           SELECT 1 FROM agent.advisor_plans ap WHERE ap.id = v_row.plan_id AND ap.status IN ('draft', 'active')
              AND ap.updated_at > core.fn_advisor_hot_since())) THEN
        BEGIN
            EXECUTE format('SELECT %s($1)', v_fn::regproc) INTO v_hints USING v_domain;
            SELECT core.fn_advisor_hint_row(v_domain, h, agent.fn_person_lang(v_row.person_id)->>'lang') INTO v_new
              FROM jsonb_array_elements(v_hints) h
             WHERE h->>'key' = v_key AND h->>'class' = 'urgent'
               AND NOT EXISTS (SELECT 1 FROM core.notification_state n
                                WHERE n.source = 'advisor_hint' AND n.key = v_domain || ':' || v_key AND n.state = 'fired'
                                  AND (n.expires_at IS NULL OR n.expires_at > now()));
        EXCEPTION WHEN OTHERS THEN
            v_new := NULL;
        END;
    END IF;
    IF v_new IS NULL THEN
        UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp(),
               payload = payload || jsonb_build_object('withdrawn', true)
         WHERE id = p_prompt_id;
        RETURN false;
    END IF;
    UPDATE agent.chat_prompts SET card = CASE WHEN p_mode IN ('tap', 'check') THEN card ELSE v_new->'card' END,
           options = CASE WHEN p_mode IN ('tap', 'check') THEN options ELSE v_new->'options' END,
           payload = payload || (v_new->'payload')
     WHERE id = p_prompt_id;
    RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_advisor_hint_refresh(bigint, text) FROM public;

DROP FUNCTION IF EXISTS core.fn_advisor_hint_prompt(text);
DROP FUNCTION IF EXISTS core.fn_advisor_hint_prompt(text, text);

CREATE OR REPLACE FUNCTION core.fn_prompt_answer_hint(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pay   jsonb := p->'prompt'->'payload';
    v_state text  := core.fn_advisor_handoff_states(v_pay->>'domain', ARRAY[v_pay->>'account'])->>(v_pay->>'account');
BEGIN
    IF p->>'key' = 'later' THEN
        PERFORM core.fn_advisor_defer_hint_key(v_pay->>'domain', v_pay->>'key');
        RETURN jsonb_build_object('ok', true, 'append', core.fn_ui_text('core.prompt.button.later_done', p->>'lang'), 'then', 'none');
    ELSIF p->>'key' = 'enter' OR (p->>'key' = 'now' AND v_state = 'open') THEN
        RETURN jsonb_build_object('ok', true, 'append', core.fn_ui_text(CASE WHEN p->>'key' = 'enter' THEN 'core.prompt.button.enter_now_done'
                                                                             ELSE 'core.prompt.button.clear_now_done' END, p->>'lang'), 'then', 'continue',
            'continue', jsonb_build_object('agent', p->'prompt'->>'agent', 'as', 'task',
                'text', format('The user wants to enter the agreed items now that concern this account hint (%s): %s. Offer the list '
                               || 'of agreed items to enter now (handoff overview); then continue the plan where it stopped.', v_pay->>'key', v_pay->>'summary')));
    ELSIF p->>'key' = 'now' THEN
        RETURN jsonb_build_object('ok', true, 'append', core.fn_ui_text('core.prompt.button.clear_now_done', p->>'lang'), 'then', 'continue',
            'continue', jsonb_build_object('agent', p->'prompt'->>'agent', 'as', 'task',
                'text', format('The user wants to clear this account hint now (%s): %s. Explain it in at most four short sentences '
                               || 'and %s; then continue the plan where it stopped.', v_pay->>'key', v_pay->>'summary',
                               CASE WHEN v_state = 'planned'
                                    THEN 'name the agreed entry of the draft that solves it (snapshot open_handoffs, status planned): it can be entered '
                                         || 'only after publishing, so no second solution, no new topic and no list now'
                                    ELSE 'propose what to do' END)));
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option');
END;
$$;
REVOKE ALL ON FUNCTION core.fn_prompt_answer_hint(jsonb) FROM public;

CREATE OR REPLACE FUNCTION agent.fn_advisor_defer_hint(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_domain text := NULLIF(btrim(COALESCE(p->>'domain', '')), '');
    v_chat   text := COALESCE(p->>'chat_id', '');
    v_key    text := btrim(COALESCE(p->>'key', ''));
    v_ctx    text;
    v_fnname text;
    v_fn     regprocedure;
    v_hints  jsonb := '[]'::jsonb;
    v_err    text;
BEGIN
    IF v_domain IS NULL OR NOT core.fn_chat_id_ok(v_chat) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_input', 'reason', 'domain and chat_id are required');
    END IF;
    SELECT a.plan_context, a.hints_fn INTO v_ctx, v_fnname FROM core.advisors a WHERE a.domain = v_domain;
    v_err := agent.fn_check_write_permission(
                 COALESCE((SELECT cs.write_permission FROM core.context_scopes cs WHERE cs.context_name = COALESCE(v_ctx, v_domain || '_planning')), 'owner_only'),
                 v_chat, NULL);
    IF v_err IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'no_permission', 'reason', v_err);
    END IF;
    v_fn := to_regprocedure(v_fnname || '(text)');
    IF v_fn IS NOT NULL THEN
        EXECUTE format('SELECT %s($1)', v_fn::regproc) INTO v_hints USING v_domain;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(v_hints, '[]'::jsonb)) h WHERE h->>'key' = v_key) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'unknown_hint',
            'keys', COALESCE((SELECT jsonb_agg(h->'key') FROM jsonb_array_elements(COALESCE(v_hints, '[]'::jsonb)) h), '[]'::jsonb),
            'reason', 'unknown hint key: use the key of a warning from the snapshot');
    END IF;
    PERFORM core.fn_advisor_defer_hint_key(v_domain, v_key);
    RETURN jsonb_build_object('ok', true, 'key', v_key);
END;
$$;
REVOKE ALL ON FUNCTION agent.fn_advisor_defer_hint(jsonb) FROM public;
