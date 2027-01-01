-- ============================================================
-- fn_balance_order_morning (WRITE, VOLATILE) -- Fragen zum Dauerauftrag zum Ausgleich, die heute in die Morgen-Nachricht einer Person gehoeren
--   Ablauf wie finance.fn_debit_day_morning mit den Bausteinen fn_notice_*. Dazu hier:
--     * Je Konto eine offene Zeile (finance.balance_order_notices): andere Richtung oder anderer Betrag -> die alte und ihre Fragen weg, neue Zeile. Dieselbe noch
--       einmal -> gezaehlt, mit der ersten Karte und der vorgeschlagenen Quelle.
--     * Nicht heute, wenn finance.fn_balance_order_wait es sagt oder „Geld wird knapp“ zum Konto noch hinausgehen kann (finance.fn_account_short_pending, teuer und
--       darum nur bei einem Kandidaten gerechnet). told_on haelt die Warnung danach bis morgen zurueck.
--     * Offene Karten bekommen jeden Morgen die heutigen Daten (Gilt ab). Fehlt auf der Quelle inzwischen etwas anderes als gezeigt, bleibt eine schon
--       gesendete stehen: Beim Ja zeigt die Antwort die neue Karte (fn_prompt_answer_balance_order vergleicht mit payload.item).
--   Schalter remind_balance_order; aus -> nichts angelegt. Merker 'finance:balance_order', Key <meldung>:<ask_count>.
--   p: {person_id, chat_id, role}. Rueckgabe: [{key 'balance_order:<meldung>', latches}].
--   Familie: fn_balance_order_footer(role) (READ) = Fusszeile der Text-Fassung; der Owner hat den Knopf zum Abschalten.
--   Familie: fn_balance_order_open_item(prompt_id, payload) (READ) = Eintrag fuer finance.fn_open_items | NULL. Name und Zeichen vom Zielkonto: Bei „fehlt“ gibt es noch
--     keinen Auftrag.
--   Tests: tests/db/finance/test_fn_balance_order_morning.sql, tests/db/finance/test_prop_balance_order_chain.sql, tests/db/finance/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_balance_order_footer(p_role text)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN p_role = 'owner' THEN NULL ELSE 'core.reminders.card_footer' END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_footer(text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_open_item(p_prompt_id bigint, p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i     jsonb := finance.fn_balance_order_item((p_payload->>'notice_id')::int);
    v_acc jsonb := finance.fn_card_account((i->>'account_id')::int);
BEGIN
    IF i IS NULL THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('key', 'balance_order:' || (p_payload->>'notice_id'), 'state', 'warn', 'icon', 'info', 'emoji', v_acc->'symbol', 'name', v_acc->'name',
        'text', core.fn_ui_tpl(CASE i->>'direction' WHEN 'new' THEN 'finance.open.balance_order_setup' ELSE 'finance.open.balance_order_change' END,
                               jsonb_build_object('amount', core.fn_ui_money((i->>'new_amount')::numeric, i->>'currency'))),
        'button', core.fn_ui_tpl('finance.open.btn_balance_order'), 'prompt_id', p_prompt_id);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_open_item(bigint, jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_morning(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pid   text := p->>'person_id';
    v_chat  text := p->>'chat_id';
    v_foot  text := finance.fn_balance_order_footer(p->>'role');
    v_short int[];      -- Konten, zu denen „Geld wird knapp“ noch kommen kann
    v_open  jsonb := '[]'::jsonb;
    v_out   jsonb;
    it      jsonb;
    v_pl    jsonb;
    v_msg   jsonb;
    v_old   finance.balance_order_notices%ROWTYPE;
    v_id    int;
    r       record;
BEGIN
    IF NOT core.fn_reminder_allowed('remind_balance_order', v_pid) THEN RETURN '[]'::jsonb; END IF;
    PERFORM core.fn_notify_forget_before('finance:balance_order', (core.fn_today() - 400)::timestamptz);

    FOR it IN SELECT e FROM finance.fn_notice_items(finance.fn_balance_order_changes('{}'::jsonb)->'items', v_pid) e LOOP
        CONTINUE WHEN finance.fn_balance_order_wait((it->>'account_id')::int);
        v_short := COALESCE(v_short, ARRAY(SELECT (e->>'acc')::int FROM jsonb_array_elements(finance.fn_account_short_pending()) e));
        CONTINUE WHEN (it->>'account_id')::int = ANY (v_short);
        SELECT * INTO v_old FROM finance.balance_order_notices n WHERE n.account_id = (it->>'account_id')::int AND n.status = 'asked' FOR UPDATE;
        v_id := v_old.id;
        IF v_old.direction = it->>'direction' AND v_old.new_amount = (it->>'new_amount')::numeric THEN
            UPDATE finance.balance_order_notices n SET ask_count = finance.fn_notice_next_count('balance_order', n.id, n.ask_count), asked_at = now(), person_id = v_pid,
                   source_account_id = (it->>'source_account_id')::int WHERE n.id = v_id;
        ELSE
            DELETE FROM finance.balance_order_notices n WHERE n.id = v_id;
            INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id)
            VALUES ((it->>'account_id')::int, it->>'direction', (it->>'new_amount')::numeric, (it->>'source_account_id')::int, v_pid) RETURNING id INTO v_id;
        END IF;
        -- die Frage zur alten Zeile, und die zur selben, wenn jetzt eine andere Person gefragt wird
        UPDATE agent.chat_prompts c SET status = 'superseded', decided_at = clock_timestamp()
         WHERE c.kind = 'balance_order' AND c.status IN ('open', 'queued') AND c.payload->>'subject' = v_old.id::text AND (v_id <> v_old.id OR c.chat_id <> v_chat);
        v_pl := jsonb_build_object('item', finance.fn_balance_order_item(v_id));
        IF finance.fn_notice_prompt(v_chat, 'balance_order', v_id) IS NULL THEN
            PERFORM finance.fn_notice_ask(v_chat, 'balance_order', v_id, v_pl->'item', finance.fn_balance_order_card(v_pl, v_foot), format('balance order question: account %s', it->>'account_id'));
        ELSE
            v_msg := finance.fn_balance_order_card(v_pl, v_foot);
            UPDATE agent.chat_prompts c SET card = v_msg->'card', options = v_msg->'options', payload = (c.payload - ARRAY['view', 'not_source']) || v_pl
             WHERE c.id = finance.fn_notice_prompt(v_chat, 'balance_order', v_id);
        END IF;
    END LOOP;

    FOR r IN SELECT n.id, n.account_id, n.ask_count, c.id AS prompt_id, c.payload, c.message_id, finance.fn_balance_order_item(n.id) AS item
               FROM finance.balance_order_notices n JOIN agent.chat_prompts c ON c.id = finance.fn_notice_prompt(v_chat, 'balance_order', n.id)
              WHERE n.person_id = v_pid AND n.status = 'asked' ORDER BY n.asked_at, n.id LOOP
        CONTINUE WHEN r.item IS NULL;
        IF r.message_id IS NULL OR (r.item->>'source_short')::numeric IS NOT DISTINCT FROM (r.payload->'item'->>'source_short')::numeric THEN
            v_pl := r.payload || jsonb_build_object('item', r.item);
            v_msg := finance.fn_balance_order_card(v_pl, v_foot);
            UPDATE agent.chat_prompts c SET card = v_msg->'card', options = v_msg->'options', payload = v_pl WHERE c.id = r.prompt_id;
        END IF;
        CONTINUE WHEN core.fn_notify_told('finance:balance_order', r.id || ':' || r.ask_count) OR finance.fn_balance_order_wait(r.account_id);
        v_short := COALESCE(v_short, ARRAY(SELECT (e->>'acc')::int FROM jsonb_array_elements(finance.fn_account_short_pending()) e));
        CONTINUE WHEN r.account_id = ANY (v_short);
        v_open := v_open || jsonb_build_object('id', r.id, 'ask_count', r.ask_count);
    END LOOP;
    v_out := finance.fn_notice_due(v_chat, 'balance_order', v_open);
    UPDATE finance.balance_order_notices n SET told_on = core.fn_today()
     WHERE n.id IN (SELECT split_part(e->>'key', ':', 2)::int FROM jsonb_array_elements(v_out) e);
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_morning(jsonb) FROM public;
