-- ============================================================
-- fn_card_bill_morning (WRITE, VOLATILE) -- bereitgelegte Fragen zur Kreditkarte, die heute in die Morgen-Nachricht einer Person gehoeren
--   Die Fragen legt finance.fn_queue_card_bill nach dem Buchen an. Jede wird einmal gemeldet; danach steht sie nur noch unter „Offen“.
--   Merker 'finance:card_bill', Key <konto>:<frage> (finance.fn_notice_due).
--   p: {person_id, chat_id, role}. Rueckgabe: [{key 'card_bill:<konto>', latches}].
--   Familie: fn_card_bill_open_item(prompt_id, payload) (READ) = Eintrag fuer finance.fn_open_items | NULL, wenn nichts mehr zu entscheiden
--     ist oder zum selben Konto eine neuere Frage lebt.
--   Familie: fn_card_bill_open_text(payload, tag der Abrechnung) (READ) = {text, button}.
--   payload wie finance.fn_card_bill_ask: {statement_id, bill, subject (= Konto), ask, items, step (beim Einzeln-Waehlen)}.
--   Tests: tests/db/finance/test_fn_queue_card_bill.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_card_bill_open_text(p jsonb, p_day date)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_step int   := COALESCE((p->>'step')::int, 0);   -- davor ist schon geantwortet
    v_n    int   := CASE WHEN p->>'ask' = 'payments' THEN jsonb_array_length(p->'items') - v_step END;
    v_vals jsonb := jsonb_build_object('day', core.fn_ui_day(p_day), 'n', v_n, 'name', p->'items'->v_step->>'name',
                        'names', CASE WHEN v_n = 2 THEN finance.fn_card_bill_list(finance.fn_card_bill_named(jsonb_build_array(p->'items'->v_step, p->'items'->(v_step + 1)))) END);
BEGIN
    RETURN jsonb_build_object(
        'text', core.fn_ui_tpl(CASE WHEN p->>'ask' = 'bill' THEN 'finance.open.card_bill' WHEN p->>'ask' = 'low' THEN 'finance.open.card_low'
                                    WHEN v_n = 1 THEN 'finance.open.card_payments_one' WHEN v_n = 2 THEN 'finance.open.card_payments_both' ELSE 'finance.open.card_payments' END, v_vals),
        'button', core.fn_ui_tpl(CASE WHEN v_n IS NULL THEN 'finance.open.btn_card_bill' ELSE 'finance.open.btn_card_payments' END));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_open_text(jsonb, date) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_open_item(p_prompt_id bigint, p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT finance.fn_card_bill_live(p) OR EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.kind = 'card_bill' AND c.status IN ('open', 'queued') AND c.id > p_prompt_id
                                                      AND c.payload->>'subject' = p->>'subject') THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('key', 'card_bill:' || (p->>'subject'), 'state', 'warn', 'icon', 'info', 'emoji', '💳', 'name', core.fn_ui_tpl('finance.card_bill.title'), 'prompt_id', p_prompt_id)
        || finance.fn_card_bill_open_text(p, (SELECT (s.card_bills->(p->>'bill')::int->>'booked_on')::date FROM finance.bank_statements s WHERE s.id = (p->>'statement_id')::int));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_open_item(bigint, jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_morning(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM core.fn_notify_forget_before('finance:card_bill', (core.fn_today() - 400)::timestamptz);
    RETURN finance.fn_notice_due(p->>'chat_id', 'card_bill', (SELECT jsonb_agg(jsonb_build_object('id', c.payload->>'subject', 'ask_count', c.id) ORDER BY c.id)
        FROM agent.chat_prompts c WHERE c.chat_id = p->>'chat_id' AND c.kind = 'card_bill' AND c.status IN ('open', 'queued') AND c.payload ? 'prepared'
                                    AND finance.fn_card_bill_open_item(c.id, c.payload) IS NOT NULL));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_morning(jsonb) FROM public;
