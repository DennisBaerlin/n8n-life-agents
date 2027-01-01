-- ============================================================
-- fn_prompt_answer_card_bill (ANSWER-FN der Prompt-Art card_bill, WRITE) -- Tipp auf eine Frage zur Kreditkarte
--   Gerufen von core.fn_answer_chat_prompt (Prefix q); die Frage steht in payload.ask (fn_card_bill_ask), ihre Knoepfe in fn_card_bill_card.
--     bill      bill_yes -> Absender bestaetigt, fehlende Zahlungen fragt gleich die naechste Frage. bill_no -> nie wieder zu diesem Absender.
--     payments  both|all|card_yes -> Zahlungen laufen ueber die Karte (card_payments yes). Ihre Termine, die dieser Auszug uebersprungen hat,
--               kommen nachtraeglich in die Abrechnung, an der sie haengen, wenn alle zusammen hineinpassen (sonst bleiben sie erledigt: ihr Geld steckt
--               dann schon im Rest); Termine nach der letzten Abrechnung werden wieder offen. none|card_no -> no, alles bleibt, wie es war.
--     low       low_yes -> die Zahlung steckt doch in der zu niedrigen Abrechnung, wird gebucht. none|low_no -> sie bleibt offen.
--     each      je Zahlung eine Frage ohne Bild (payload.step ab 0). Gebucht wird bei payments erst nach der letzten, damit „alle zusammen“
--               die Auswahl meint (payload.yes); bei low sofort, was danach nicht mehr passt, wird nicht mehr gefragt.
--   Rechte: Owner, oder ein Mitglied am eigenen Konto; ein Kind nie.
--   Eingabe p: {prompt (Zeile agent.chat_prompts), key, chat_id, lang}.
--   Rueckgabe {ok:true, then none|next, append?} | {ok:false, reason, toast}; reasons gone (Auszug storniert), answered (anderswo entschieden),
--   not_allowed, set_failed, unknown_option. Bei gone und answered schliesst die Frage selbst (fn_price_up_close_prompt).
--   VOLATILE, INVOKER unter der Host-Rolle des Dispatchers.
--   Familie: fn_card_bill_follow(p, payload) (WRITE) legt die Folgefrage in denselben Chat, sie geht mit then:'next' hinaus.
--   Familie: fn_card_bill_settle(statement_id, root_ids) (WRITE) bucht bzw. oeffnet die uebersprungenen Termine wie oben.
--   Tests: tests/db/finance/test_fn_prompt_answer_card_bill.sql, tests/db/finance/test_prop_card_bill_vs_void.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_card_bill_follow(p jsonb, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_msg jsonb := finance.fn_card_bill_card(p_payload);
BEGIN
    -- recall_due: core.fn_next_chat_prompt schickt eine schon offene Paket-Frage nur mit diesem Vermerk
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, card, options, payload)
    VALUES (p->>'chat_id', p->'prompt'->>'person_id', 'agent.finance', 'card_bill', v_msg->'card', v_msg->'options',
            p_payload || jsonb_build_object('asked_from', p->'prompt'->>'id', 'recall_due', true, 'recalled_at', clock_timestamp()));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_follow(jsonb, jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_settle(p_statement_id int, p_roots int[])
RETURNS void
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s       finance.bank_statements%ROWTYPE;
    v_terms jsonb;
    r       record;
BEGIN
    SELECT * INTO s FROM finance.bank_statements WHERE id = p_statement_id;
    SELECT jsonb_agg(jsonb_build_object('recurring_payment_id', k.recurring_payment_id, 'due_date', k.due_date)) INTO v_terms
      FROM jsonb_array_elements(s.skipped) e
      JOIN finance.recurring_payment_skips k ON k.recurring_payment_id = (e->>'recurring_payment_id')::int AND k.due_date = (e->>'due_date')::date
     WHERE EXISTS (SELECT 1 FROM unnest(p_roots) x(root) WHERE k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(x.root)));
    -- je Termin die erste bestaetigte Abrechnung ab seinem Tag
    FOR r IN SELECT b.idx, jsonb_agg(t) AS terms FROM jsonb_array_elements(v_terms) t
               LEFT JOIN LATERAL (SELECT n::int - 1 AS idx FROM jsonb_array_elements(s.card_bills) WITH ORDINALITY x(e, n)
                                   WHERE e->>'status' <> 'booked' AND (e->>'booked_on')::date >= (t->>'due_date')::date
                                     AND EXISTS (SELECT 1 FROM finance.fn_card_bill_sender(s.account_id, ARRAY(SELECT jsonb_array_elements_text(e->'keys'))) k WHERE k.status = 'yes')
                                   ORDER BY (e->>'booked_on')::date, n LIMIT 1) b ON true
              GROUP BY b.idx LOOP
        IF r.idx IS NULL THEN
            PERFORM finance.fn_reconciliation_release_skips(s.account_id, r.terms);
        ELSE
            PERFORM finance.fn_card_bill_book(s.id, r.idx, r.terms);
        END IF;
    END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_settle(int, int[]) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_card_bill(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pl     jsonb := p->'prompt'->'payload';
    v_key    text  := p->>'key';
    v_ask    text  := p->'prompt'->'payload'->>'ask';
    v_lang   text  := COALESCE(p->>'lang', 'de');
    v_who    jsonb := core.fn_chat_person(p->>'chat_id');
    v_stmt   int   := (p->'prompt'->'payload'->>'statement_id')::int;
    v_acct   int   := (p->'prompt'->'payload'->>'account_id')::int;
    v_step   int   := (p->'prompt'->'payload'->>'step')::int;
    v_items  jsonb := p->'prompt'->'payload'->'items';   -- bei einer einzelnen Zahlung nur diese
    v_fit    jsonb;
    b        jsonb;
    v_keys   text[];
    v_sender int;
    v_line   text;
    v_next   jsonb;
    v_res    jsonb;
    v_roots  int[];
BEGIN
    PERFORM 1 FROM finance.account_balances WHERE account_id = v_acct FOR UPDATE;
    b := (SELECT s.card_bills->(v_pl->>'bill')::int FROM finance.bank_statements s WHERE s.id = v_stmt);
    IF b IS NULL THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN finance.fn_prompt_refusal('gone', 'finance.card_bill.toast_gone', v_lang);
    END IF;
    IF NOT finance.fn_card_bill_live(v_pl) THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN finance.fn_prompt_refusal('answered', 'core.toast.prompt_outdated', v_lang);
    END IF;
    IF v_who->>'role' IS DISTINCT FROM 'owner'
       AND (v_who->>'role' = 'child' OR (SELECT a.owner_person_id FROM finance.accounts a WHERE a.id = v_acct) IS DISTINCT FROM v_who->>'person_id') THEN
        RETURN finance.fn_prompt_refusal('not_allowed', 'core.toast.owner_only', v_lang);
    END IF;
    v_keys := ARRAY(SELECT jsonb_array_elements_text(b->'keys'));
    v_sender := (SELECT k.id FROM finance.fn_card_bill_sender(v_acct, v_keys) k);
    v_fit := (SELECT jsonb_agg(i ORDER BY n) FROM jsonb_array_elements(v_items) WITH ORDINALITY x(i, n) WHERE v_ask = 'low' AND (i->>'amount')::numeric <= (b->>'rest')::numeric);

    IF v_key = 'each' THEN
        PERFORM finance.fn_card_bill_follow(p, v_pl || jsonb_build_object('step', 0, 'items', COALESCE(v_fit, v_items)));
        RETURN '{"ok": true, "then": "next"}'::jsonb;
    END IF;
    IF v_step IS NOT NULL THEN
        v_items := jsonb_build_array(v_items->v_step);
    ELSIF v_ask = 'low' AND v_key <> 'none' THEN
        v_items := v_fit;
    END IF;

    BEGIN
        IF v_key IN ('bill_yes', 'bill_no') THEN
            IF v_sender IS NULL THEN
                INSERT INTO finance.card_bill_senders (account_id, keys) VALUES (v_acct, v_keys) RETURNING id INTO v_sender;
            END IF;
            UPDATE finance.card_bill_senders c SET status = CASE v_key WHEN 'bill_yes' THEN 'yes' ELSE 'no' END, answered_at = now(),
                   keys = ARRAY(SELECT DISTINCT k FROM unnest(c.keys || v_keys) k ORDER BY k) WHERE c.id = v_sender;
            v_line := CASE v_key WHEN 'bill_yes' THEN 'finance.card_bill.append_bill_yes' ELSE 'finance.card_bill.append_bill_no' END;
            IF v_key = 'bill_yes' THEN
                v_next := finance.fn_card_bill_ask(v_stmt, 'payments');
                IF v_next IS NOT NULL THEN
                    PERFORM finance.fn_card_bill_asked(v_next);
                    v_line := NULL;   -- Frage 2 sagt selbst, wie es weitergeht
                END IF;
            END IF;
        ELSIF v_ask = 'payments' AND v_key IN ('both', 'all', 'card_yes', 'none', 'card_no') THEN
            v_roots := ARRAY(SELECT (i->>'root_id')::int FROM jsonb_array_elements(v_items) i);
            UPDATE finance.card_payments c SET status = CASE WHEN v_key IN ('none', 'card_no') THEN 'no' ELSE 'yes' END, answered_at = now() WHERE c.root_id = ANY (v_roots);
            v_line := CASE WHEN v_key IN ('none', 'card_no') THEN CASE cardinality(v_roots) WHEN 1 THEN 'finance.card_bill.append_unmarked_one' ELSE 'finance.card_bill.append_unmarked' END
                           ELSE CASE cardinality(v_roots) WHEN 1 THEN 'finance.card_bill.append_marked_one' WHEN 2 THEN 'finance.card_bill.append_marked_both'
                                                          ELSE 'finance.card_bill.append_marked_all' END END;
            IF v_key IN ('none', 'card_no') THEN v_roots := '{}'; END IF;
            v_roots := v_roots || ARRAY(SELECT jsonb_array_elements_text(v_pl->'yes')::int);
            IF v_step + 1 < jsonb_array_length(v_pl->'items') THEN
                v_next := v_pl || jsonb_build_object('step', v_step + 1, 'yes', to_jsonb(v_roots));
            ELSE
                PERFORM finance.fn_card_bill_settle(v_stmt, v_roots);
                v_next := finance.fn_card_bill_ask(v_stmt, 'payments');   -- mehr als auf eine Karte passten
                IF v_next IS NOT NULL THEN PERFORM finance.fn_card_bill_asked(v_next); END IF;
            END IF;
        ELSIF v_ask = 'low' AND v_key IN ('low_yes', 'low_no', 'none') THEN
            v_line := CASE v_key WHEN 'low_yes' THEN 'finance.card_bill.append_low_yes' WHEN 'low_no' THEN 'finance.card_bill.append_low_no' ELSE 'finance.card_bill.append_low_none' END;
            IF v_key = 'low_yes' THEN
                v_res := finance.fn_card_bill_book(v_stmt, (v_pl->>'bill')::int, v_items);
                IF (v_res->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION '%', v_res->>'reason'; END IF;
                UPDATE finance.card_bill_senders SET low_asks = 0 WHERE id = v_sender;
            END IF;
            v_step := (SELECT min(n) - 1 FROM jsonb_array_elements(v_pl->'items') WITH ORDINALITY x(i, n)
                        WHERE n > v_step + 1 AND (i->>'amount')::numeric <= COALESCE(v_res->'rest', b->'rest')::text::numeric);
            v_next := CASE WHEN v_step IS NOT NULL THEN v_pl || jsonb_build_object('step', v_step) END;
        ELSE
            RETURN finance.fn_prompt_refusal('unknown_option', 'core.toast.prompt_outdated', v_lang);
        END IF;
        IF v_next IS NOT NULL THEN PERFORM finance.fn_card_bill_follow(p, v_next); END IF;
    EXCEPTION WHEN OTHERS THEN
        RETURN finance.fn_prompt_refusal('set_failed', 'core.toast.prompt_save_failed', v_lang);
    END;
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'then', CASE WHEN v_next IS NULL THEN 'none' ELSE 'next' END,
                                                'append', CASE WHEN v_line IS NOT NULL THEN core.fn_ui_text(v_line, v_lang, jsonb_build_object('name', v_items->0->>'name')) END));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_card_bill(jsonb) FROM public;
