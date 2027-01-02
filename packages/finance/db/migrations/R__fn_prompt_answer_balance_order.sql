-- ============================================================
-- fn_prompt_answer_balance_order (ANSWER-FN der Prompt-Art balance_order, WRITE) -- Tipp auf die Frage zum Dauerauftrag zum Ausgleich
--   Gerufen von core.fn_answer_chat_prompt (Prefix q); Karten und Knoepfe baut finance.fn_balance_order_card. Gerechnet wird beim Tipp neu (fn_balance_order_item).
--     yes   Betrag ab dem naechsten offenen Termin ueber fn_set_recurring_payment, bei „fehlt“ neuer Dauerauftrag ueber fn_create_recurring_transfer; Merker taken.
--           Beides legt den Bank-Punkt an, sein Knopf haengt an derselben Nachricht (fn_bank_todo_told). Fehlt auf der Quelle inzwischen mehr, als die Karte zeigte
--           (zwei Konten, eine Quelle), kommt statt des Schreibens die Karte noch einmal mit dem Betrag;
--           gibt es das gewaehlte Konto nicht mehr, kommt die Kontowahl.
--     no    nichts aendern, kept: zu Richtung und Betrag nie wieder, bei „fehlt“ zum ganzen Konto. Gilt auch, wenn die Zahlen nicht mehr stimmen.
--     calc  „So gerechnet“ · other Kontowahl · src_<konto> dieses Konto, zurueck zur Karte: je eine Folgefrage (fn_notice_follow) zur selben Merkzeile.
--   Stimmen Richtung oder Betrag nicht mehr, schliesst die Frage (stale); den neuen Stand fragt die naechste Morgen-Nachricht.
--   Rechte: nie ein Kind. yes: Owner, oder ein Mitglied mit eigenem Quellkonto (bei „fehlt“ auch Haushalt) und eigenem oder Haushalts-Ziel; der Owner erfaehrt es
--   (owner_notice, ohne Vornamen der Schluessel _anon). contract_lint 35 koppelt das an die Stufen von tool_set_recurring_payment und tool_create_recurring_transfer.
--   Eingabe p: {prompt (Zeile agent.chat_prompts), key, chat_id, lang}.
--   Rueckgabe {ok:true, then none|next, append?, mode?, buttons?, owner_notice?} | {ok:false, reason, toast}; reasons answered, stale, not_allowed, set_failed,
--   unknown_option. Bei answered und stale schliesst die Frage selbst (fn_price_up_close_prompt).
--   VOLATILE, INVOKER unter der Host-Rolle des Dispatchers.
--   Tests: tests/db/finance/test_fn_prompt_answer_balance_order.sql, tests/db/finance/test_prop_balance_order_chain.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_balance_order(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pl     jsonb := p->'prompt'->'payload';
    v_key    text  := p->>'key';
    v_lang   text  := COALESCE(p->>'lang', 'de');
    v_who    jsonb := core.fn_chat_person(p->>'chat_id');
    v_pid    text  := core.fn_chat_person(p->>'chat_id')->>'person_id';
    v_owner  boolean := core.fn_chat_person(p->>'chat_id')->>'role' IS NOT DISTINCT FROM 'owner';
    n        finance.balance_order_notices%ROWTYPE;
    i        jsonb;
    v_next   jsonb;
    v_ok     boolean;
    v_res    jsonb;
    v_rp     int;
    v_start  date;
    v_name   text;
    v_told   jsonb;
    v_vals   jsonb;
    v_member text;
BEGIN
    SELECT * INTO n FROM finance.balance_order_notices x WHERE x.id = (v_pl->>'notice_id')::int FOR UPDATE;
    IF n.status IS DISTINCT FROM 'asked' THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN finance.fn_prompt_refusal('answered', 'core.toast.prompt_outdated', v_lang);
    END IF;
    IF v_who->>'role' = 'child' THEN
        RETURN finance.fn_prompt_refusal('not_allowed', 'core.toast.owner_only', v_lang);
    END IF;
    IF v_key = 'no' THEN
        UPDATE finance.balance_order_notices x SET status = 'kept', answered_at = now(), answered_by = v_pid WHERE x.id = n.id;
        RETURN jsonb_build_object('ok', true, 'then', 'none', 'mode', 'replace',
            'append', core.fn_ui_text(CASE n.direction WHEN 'new' THEN 'finance.balance_order.append_none' ELSE 'finance.balance_order.append_keep' END, v_lang));
    END IF;
    i := finance.fn_balance_order_item(n.id);
    IF i IS NULL THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN finance.fn_prompt_refusal('stale', 'finance.balance_order.toast_outdated', v_lang);
    END IF;

    v_next := (v_pl - ARRAY['view', 'not_source']) || jsonb_build_object('item', i);
    IF v_key = 'calc' THEN
        -- die Rechnung zeigt nicht, was auf der Quelle fehlt: das Ja vergleicht weiter mit dem, was zuletzt zu sehen war
        v_next := v_next || jsonb_build_object('view', 'calc', 'item', i || jsonb_build_object('source_short', v_pl->'item'->'source_short'));
    ELSIF v_key = 'other' AND n.direction = 'new' THEN
        v_next := v_next || jsonb_build_object('view', 'accounts', 'not_source', i->'source_account_id');
    ELSIF v_key LIKE 'src\_%' AND n.direction = 'new' AND EXISTS (SELECT 1 FROM jsonb_array_elements(i->'sources') s WHERE 'src_' || (s->>'account_id') = v_key) THEN
        UPDATE finance.balance_order_notices x SET source_account_id = substr(v_key, 5)::int WHERE x.id = n.id;
        v_next := v_next || jsonb_build_object('item', finance.fn_balance_order_item(n.id));
    ELSIF v_key = 'yes' AND i->>'source_account_id' IS NULL AND jsonb_array_length(COALESCE(NULLIF(i->'sources', 'null'), '[]')) > 0 THEN
        NULL;  -- das gewaehlte Konto gibt es nicht mehr: ohne Quelle zeigt die Karte die Wahl
    ELSIF v_key <> 'yes' OR i->>'source_account_id' IS NULL THEN
        RETURN finance.fn_prompt_refusal('unknown_option', 'core.toast.prompt_outdated', v_lang);
    ELSE
        SELECT v_owner OR COALESCE((s.owner_person_id = v_pid OR (n.direction = 'new' AND s.owner_person_id IS NULL)) AND (t.owner_person_id IS NULL OR t.owner_person_id = v_pid), false)
          INTO v_ok FROM finance.accounts s, finance.accounts t WHERE s.id = (i->>'source_account_id')::int AND t.id = n.account_id;
        IF NOT v_ok THEN
            RETURN finance.fn_prompt_refusal('not_allowed', 'core.toast.owner_only', v_lang);
        END IF;
        IF COALESCE((i->>'source_short')::numeric, 0) <= COALESCE((v_pl->'item'->>'source_short')::numeric, 0) THEN
            v_next := NULL;
        END IF;
    END IF;
    IF v_next IS NOT NULL THEN
        PERFORM finance.fn_notice_follow(p, finance.fn_balance_order_card(v_next, finance.fn_balance_order_footer(v_who->>'role')), v_next);
        RETURN '{"ok": true, "then": "next"}'::jsonb;
    END IF;

    BEGIN
        IF n.direction = 'new' THEN
            v_name := core.fn_ui_text('finance.balance_order.order_name', v_lang, jsonb_build_object('account', finance.fn_card_account(n.account_id)->'name'));
            FOR v_try IN 1..20 LOOP
                v_res := finance.fn_create_recurring_transfer(jsonb_build_object('name', v_name || CASE WHEN v_try > 1 THEN ' ' || v_try ELSE '' END,
                    'from_account_id', i->'source_account_id', 'to_account_id', n.account_id, 'amount', n.new_amount,
                    'schedule_interval', 1, 'schedule_unit', 'month', 'schedule_day_of_month', i->'day', 'first_payment_date', i->'on_date'));
                EXIT WHEN v_res->>'code' IS DISTINCT FROM 'duplicate_name';
            END LOOP;
            v_start := (v_res->'effective'->>'first_payment_date')::date;
        ELSE
            v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', i->'order_head_id', 'amount', n.new_amount, 'valid_from', i->'on_date'));
            v_start := (v_res->>'first_due')::date;
        END IF;
        IF (v_res->>'ok')::boolean IS NOT TRUE OR v_start IS NULL THEN RAISE EXCEPTION '%', COALESCE(v_res->>'reason', 'no start date'); END IF;
        v_rp := (v_res->>'recurring_payment_id')::int;
        UPDATE finance.balance_order_notices x SET status = 'taken', answered_at = now(), answered_by = v_pid, source_account_id = (i->>'source_account_id')::int,
               order_root_id = (i->>'order_root_id')::int WHERE x.id = n.id;
        v_told := finance.fn_bank_todo_told(v_rp, v_lang, v_pid);
    EXCEPTION WHEN OTHERS THEN
        RETURN finance.fn_prompt_refusal('set_failed', 'core.toast.prompt_save_failed', v_lang);
    END;
    v_member := COALESCE((SELECT split_part(pp.full_name, ' ', 1) FROM agent.persons pp WHERE pp.person_id = v_pid), '');
    v_vals := finance.fn_balance_order_words(i) || jsonb_build_object('member', v_member, 'day', core.fn_ui_day(v_start), 'amount', core.fn_ui_money(n.new_amount, i->>'currency'));
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'then', 'none', 'mode', 'replace', 'buttons', v_told->'buttons',
        'append', concat_ws(' ', core.fn_ui_text('finance.balance_order.append_yes', v_lang, v_vals),
            CASE WHEN v_told IS NOT NULL THEN core.fn_ui_text(CASE v_told->>'event' WHEN 'setup' THEN 'finance.balance_order.append_tap_setup'
                                                              ELSE 'finance.balance_order.append_tap_change' END, v_lang, v_vals) END),
        'owner_notice', CASE WHEN NOT v_owner THEN
            core.fn_ui_text(CASE WHEN v_member = '' THEN 'finance.balance_order.owner_notice_anon' ELSE 'finance.balance_order.owner_notice' END,
                            agent.fn_person_lang(agent.fn_owner_person_id())->>'lang', v_vals) END));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_balance_order(jsonb) FROM public;
