-- ============================================================
-- fn_interest_morning (WRITE, VOLATILE) -- faellige Zinsen, die der Owner bestaetigen soll, fuer die Morgen-Nachricht
--   Welche Zinsen gefragt werden, entscheidet finance.fn_interest_to_ask (je Konto nur die aelteste Periode); selbst buchende Konten
--   erledigt der Zeitplan finance.remind_interest. Je Periode liegt eine Frage der Art interest bereit (core.fn_queue_package_prompt, prepared);
--   hat sich der Betrag geaendert, tritt eine neue an ihre Stelle.
--   Merker 'finance:interest', Key <konto>:<JJJJMMTT der Periode>; unbeantwortet wieder nach general.morning_note_quiet_days Tagen.
--   p: {person_id, chat_id, role}, p_on Stichtag. RUECKGABE: [{key 'interest:<konto>:<JJJJMMTT>', latches}]; nur Owner, Schalter remind_interest.
--   Familie: fn_interest_prompt(p_ask jsonb {account_id, account_name, account_label, amount, currency, period_end, value_date}) (READ) = Frage mit
--     card, options und payload, auch fuer die Nachfrage bei geaendertem Betrag (finance.fn_prompt_answer_interest).
--   INVOKER unter der Host-Credential. Tests: tests/db/finance/test_fn_interest_morning.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_interest_prompt(p_ask jsonb)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('kind', 'interest', 'agent', 'agent.finance',
        'card', jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'text', 'key', 'finance.interest.ask',
            'params', jsonb_build_object('amount', core.fn_ui_money((p_ask->>'amount')::numeric, p_ask->>'currency'), 'account', p_ask->>'account_label',
                'period_end', core.fn_ui_date((p_ask->>'period_end')::date), 'value_date', core.fn_ui_date((p_ask->>'value_date')::date))),
            jsonb_build_object('kind', 'hint', 'key', 'core.reminders.card_footer'))),
        'options', jsonb_build_array(jsonb_build_object('key', 'book', 'label_key', 'finance.interest.btn_book'),
            jsonb_build_object('key', 'other', 'label_key', 'finance.interest.btn_other'), jsonb_build_object('key', 'skip', 'label_key', 'finance.interest.btn_skip')),
        'payload', p_ask || jsonb_build_object('subject', (p_ask->>'account_id') || ':' || to_char((p_ask->>'period_end')::date, 'YYYYMMDD'),
            'label', format('interest credit question: %s, period ending %s', p_ask->>'account_name', p_ask->>'period_end')));
$$;
REVOKE ALL ON FUNCTION finance.fn_interest_prompt(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_interest_morning(p jsonb, p_on date)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_src CONSTANT text := 'finance:interest';
    v_out jsonb := '[]'::jsonb;
    v_sub text;
    r     record;
BEGIN
    IF p->>'role' IS DISTINCT FROM 'owner' OR NOT core.fn_reminder_allowed('remind_interest', p->>'person_id') THEN RETURN v_out; END IF;
    PERFORM core.fn_notify_forget_before(c_src, (p_on - core.fn_config_require('core', 'general', 'morning_note_quiet_days')::int + 1)::timestamptz);
    FOR r IN SELECT * FROM finance.fn_interest_to_ask(p_on) q WHERE NOT q.auto_post LOOP
        v_sub := r.account_id || ':' || to_char(r.period_end, 'YYYYMMDD');
        IF NOT EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.chat_id = p->>'chat_id' AND c.kind = 'interest' AND c.status IN ('open', 'queued')
                          AND c.payload->>'subject' = v_sub AND (c.payload->>'amount')::numeric = r.amount) THEN
            CONTINUE WHEN (core.fn_queue_package_prompt(finance.fn_interest_prompt(to_jsonb(r))
                               || jsonb_build_object('chat_id', p->>'chat_id', 'prepared', true))->>'ok')::boolean IS NOT TRUE;
        END IF;
        IF core.fn_morning_reserve(c_src, v_sub) THEN
            v_out := v_out || jsonb_build_array(jsonb_build_object('key', 'interest:' || v_sub,
                'latches', jsonb_build_array(jsonb_build_object('source', c_src, 'key', v_sub))));
        END IF;
    END LOOP;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_interest_morning(jsonb, date) FROM public;
