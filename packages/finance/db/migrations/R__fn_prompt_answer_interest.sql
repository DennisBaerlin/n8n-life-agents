-- ============================================================
-- fn_prompt_answer_interest (ANSWER-FN der Frage-Art interest, WRITE) -- Tipp auf die Frage nach faelligen Zinsen
--   Gerufen von core.fn_answer_chat_prompt (Prefix q); Chat und Stand der Frage sind dort geprueft. Nur Owner.
--   Massgeblich ist der heutige Stand (finance.fn_interest_to_ask), nie der Betrag in der Frage: die Frage kann Tage alt sein.
--     book  -> bucht genau die Periode der Frage (fn_book_interest_occurrence). Rechnet die Datenbank inzwischen einen anderen Betrag,
--              wird nichts gebucht; eine neue Frage mit dem neuen Betrag folgt (payload.asked_from).
--     other -> nichts gebucht, die Frage bleibt offen; der Betrag kommt als Nachricht (tool_book_interest).
--     skip  -> fn_skip_interest_occurrence, diese Periode wird nie wieder gefragt.
--   Eingabe p: {prompt (Zeile agent.chat_prompts), key, chat_id, lang}.
--   Rueckgabe {ok:true, append, then, keep_open?} | {ok:false, reason, toast}; reasons not_allowed, gone (inzwischen gebucht, uebersprungen
--   oder abgeglichen; die Frage schliesst selbst), set_failed, unknown_option.
--   INVOKER unter der Host-Cred des Dispatchers. Tests: tests/db/finance/test_fn_interest_morning.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_interest(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pl   jsonb := COALESCE(p->'prompt'->'payload', '{}'::jsonb);
    v_lang text  := COALESCE(p->>'lang', 'de');
    v_now  record;
    v_vals jsonb;
    v_res  jsonb;
    q      jsonb;
BEGIN
    IF core.fn_chat_person(p->>'chat_id')->>'role' IS DISTINCT FROM 'owner' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_allowed', 'toast', core.fn_ui_text('core.toast.owner_only', v_lang));
    END IF;
    IF COALESCE(p->>'key', '') NOT IN ('book', 'other', 'skip') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option', 'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;
    -- zwei Tipps aus zwei Fragen zum selben Konto nacheinander
    PERFORM 1 FROM finance.accounts a WHERE a.id = (v_pl->>'account_id')::int FOR UPDATE;
    SELECT * INTO v_now FROM finance.fn_interest_to_ask(core.fn_today()) i
     WHERE i.account_id = (v_pl->>'account_id')::int AND i.period_end = (v_pl->>'period_end')::date AND NOT i.auto_post;
    IF NOT FOUND THEN
        UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp() WHERE id = (p->'prompt'->>'id')::bigint AND status IN ('open', 'queued');
        RETURN jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('finance.interest.toast_gone', v_lang));
    END IF;
    v_vals := jsonb_build_object('account', v_now.account_label, 'amount', core.fn_ui_money(v_now.amount, v_now.currency));

    IF p->>'key' = 'other' THEN
        RETURN jsonb_build_object('ok', true, 'keep_open', true, 'then', 'none', 'append', core.fn_ui_text('finance.interest.append_other', v_lang, v_vals));
    END IF;
    IF p->>'key' = 'book' AND v_now.amount IS DISTINCT FROM (v_pl->>'amount')::numeric THEN
        q := finance.fn_interest_prompt(to_jsonb(v_now));
        -- recall_due: core.fn_next_chat_prompt schickt eine schon offene Paket-Frage nur mit diesem Vermerk
        INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, card, options, payload)
        VALUES (p->>'chat_id', p->'prompt'->>'person_id', q->>'agent', q->>'kind', q->'card', q->'options',
                (q->'payload') || jsonb_build_object('asked_from', p->'prompt'->>'id', 'recall_due', true, 'recalled_at', clock_timestamp()));
        RETURN jsonb_build_object('ok', true, 'then', 'next', 'append', core.fn_ui_text('finance.interest.append_changed', v_lang));
    END IF;
    BEGIN
        v_res := CASE WHEN p->>'key' = 'skip'
            THEN finance.fn_skip_interest_occurrence(jsonb_build_object('account_id', v_now.account_id, 'period_end', v_now.period_end))
            ELSE finance.fn_book_interest_occurrence(jsonb_build_object('account_id', v_now.account_id, 'value_date', v_now.value_date, 'period_end', v_now.period_end)) END;
    EXCEPTION WHEN OTHERS THEN
        v_res := NULL;
    END;
    IF (v_res->>'ok')::boolean IS NOT TRUE THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'set_failed', 'toast', core.fn_ui_text('core.toast.prompt_save_failed', v_lang));
    END IF;
    RETURN jsonb_build_object('ok', true, 'then', 'none', 'append',
        core.fn_ui_text(CASE WHEN p->>'key' = 'skip' THEN 'finance.interest.append_skip' ELSE 'finance.interest.append_book' END, v_lang, v_vals));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_interest(jsonb) FROM public;
