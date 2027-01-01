-- ============================================================
-- fn_prompt_answer_card_bill (ANSWER-FN der Prompt-Art card_bill, WRITE) -- Tipp auf eine Frage zur Kreditkarte
--   Gerufen von core.fn_answer_chat_prompt (Prefix q); die Frage steht in payload.ask (fn_card_bill_ask), ihre Knoepfe in fn_card_bill_card.
--     bill      bill_yes -> Absender bestaetigt. Was schon ueber die Karte laeuft und noch offen ist, steckt darin wie beim Einlesen
--               (fn_card_bill_confirm); passt es nicht, folgt gleich die Nachfrage, sonst die Frage nach fehlenden Zahlungen. bill_no -> nie wieder.
--     payments  both|all|card_yes -> Zahlungen laufen ab der naechsten Abrechnung ueber die Karte (card_payments yes, fn_card_payment_begin);
--               gebuchte Auszuege aendert das nicht. none|card_no -> no, alles bleibt, wie es war.
--     low       low_yes -> die Zahlung steckt doch in der zu niedrigen Abrechnung, wird gebucht. none|low_no -> sie bleibt offen.
--     each      je Zahlung eine Frage ohne Bild (payload.step ab 0). Jede Antwort gilt sofort, denn die naechste
--               kann ausbleiben; bei low wird nicht mehr gefragt, was danach nicht mehr passt.
--   Rechte: Owner, oder ein Mitglied am eigenen Konto (wurde dabei etwas zugeordnet: owner_notice an den Owner, ohne Vornamen der Schluessel _anon;
--   contract_lint 35 koppelt das an die Stufe von tool_set_recurring_payment); ein Kind nie.
--   Eingabe p: {prompt (Zeile agent.chat_prompts), key, chat_id, lang}.
--   Rueckgabe {ok:true, then none|next, append?, owner_notice?} | {ok:false, reason, toast}; reasons gone (Auszug storniert), answered (anderswo entschieden),
--   not_allowed, set_failed, unknown_option. Bei gone und answered schliesst die Frage selbst (fn_price_up_close_prompt).
--   VOLATILE, INVOKER unter der Host-Rolle des Dispatchers.
--   Familie: fn_card_bill_follow(p, payload) (WRITE) legt die Folgefrage in denselben Chat, sie geht mit then:'next' hinaus. Die Marken der
--     getippten Frage erbt sie nicht: mit prepared gaelte sie am naechsten Morgen als neue Meldung.
--   Familie: fn_card_bill_confirm(account_id) (WRITE) holt fuer Abrechnungen, deren Absender erst jetzt bestaetigt ist, das Abhaken nach.
--     Rueckgabe: die abgehakten Termine [{recurring_payment_id, due_date, name, amount}].
--   Familie: fn_card_payment_begin(account_id, root_ids) (WRITE) macht Termine dieser Zahlungen wieder offen, die der juengste Auszug uebersprang
--     und die nach der letzten Abrechnung liegen: Sie warten auf die naechste. Bucht nichts. Nur der juengste Auszug, denn seine Ruecknahme
--     gibt dieselben Termine frei. Nicht, wenn danach ein Kontostand aus dem Chat kam: der kann sie schon enthalten.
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
            (p_payload - ARRAY['prepared', 'parked_at', 'photo', 'text_shown_at']) || jsonb_build_object('asked_from', p->'prompt'->>'id', 'recall_due', true, 'recalled_at', clock_timestamp()));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_follow(jsonb, jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_confirm(p_account_id int)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_days int   := core.fn_config_require('finance', 'finance', 'card_payment_open_days')::int;
    v_out  jsonb := '[]'::jsonb;
    v_due  jsonb;
    v_sum  numeric;
    v_res  jsonb;
    b      record;
BEGIN
    FOR b IN SELECT q.id, n::int - 1 AS idx, (e->>'booked_on')::date AS day, (e->>'rest')::numeric AS rest
               FROM finance.bank_statements q CROSS JOIN LATERAL jsonb_array_elements(q.card_bills) WITH ORDINALITY x(e, n)
              WHERE q.account_id = p_account_id AND e->>'status' = 'ask'
                AND EXISTS (SELECT 1 FROM finance.fn_card_bill_sender(p_account_id, ARRAY(SELECT jsonb_array_elements_text(e->'keys'))) k WHERE k.status = 'yes')
              ORDER BY 3, 1, 2 LOOP
        SELECT COALESCE(jsonb_agg(to_jsonb(o) ORDER BY o.due_date, o.name, o.recurring_payment_id), '[]'::jsonb), COALESCE(sum(o.amount), 0) INTO v_due, v_sum
          FROM finance.fn_card_payment_open(p_account_id, b.day - v_days, b.day) o;
        UPDATE finance.bank_statements q SET card_bills = jsonb_set(q.card_bills, ARRAY[b.idx::text], (q.card_bills->b.idx)
                   || jsonb_build_object('status', 'yes', 'low', CASE WHEN v_sum > b.rest THEN v_due ELSE '[]'::jsonb END)) WHERE q.id = b.id;
        IF v_sum > 0 AND v_sum <= b.rest THEN
            v_res := finance.fn_card_bill_book(b.id, b.idx, v_due);
            IF (v_res->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION '%', v_res->>'reason'; END IF;
            v_out := v_out || v_due;
        END IF;
    END LOOP;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_confirm(int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_payment_begin(p_account_id int, p_roots int[])
RETURNS void
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_days int  := core.fn_config_require('finance', 'finance', 'card_payment_open_days')::int;
    v_mine int[] := ARRAY(SELECT finance.fn_recurring_lineage(x) FROM unnest(p_roots) x);
    s      finance.bank_statements%ROWTYPE;
    v_bill date;
BEGIN
    SELECT * INTO s FROM finance.bank_statements q WHERE q.account_id = p_account_id ORDER BY q.period_end DESC, q.id DESC LIMIT 1;
    IF (SELECT a.last_reconciled_at FROM finance.accounts a WHERE a.id = p_account_id) IS DISTINCT FROM s.period_end THEN
        RETURN;
    END IF;
    v_bill := (SELECT max((e->>'booked_on')::date) FROM finance.bank_statements q, jsonb_array_elements(q.card_bills) e
                WHERE q.account_id = p_account_id AND e->>'status' IN ('yes', 'booked'));
    PERFORM finance.fn_reconciliation_release_skips(p_account_id, (
        SELECT jsonb_agg(e) FROM jsonb_array_elements(s.skipped) e JOIN finance.recurring_payments r ON r.id = (e->>'recurring_payment_id')::int
         WHERE r.id = ANY (v_mine) AND r.account_id = p_account_id
           AND (e->>'due_date')::date > COALESCE(v_bill, '-infinity') AND (e->>'due_date')::date >= s.period_end - v_days
           -- direkt abgegangen und zurueckgekommen: steckt in keiner Abrechnung (fn_card_payment_open)
           AND NOT EXISTS (SELECT 1 FROM finance.bank_statements q WHERE q.account_id = p_account_id
                              AND q.returned @> jsonb_build_array(jsonb_build_object('recurring_payment_id', r.id, 'due_date', e->'due_date')))));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_payment_begin(int, int[]) FROM public;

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
    v_items  jsonb;   -- die Zahlungen, die diese Antwort meint, mit label wie auf der Karte
    v_done   jsonb;
    b        jsonb;
    v_keys   text[];
    v_sender int;
    v_line   text;
    v_add    text;
    v_next   jsonb;
    v_res    jsonb;
    v_roots  int[];
    v_told   jsonb;   -- was jetzt ueber die Karte laeuft oder abgehakt ist: davon erfaehrt der Owner, wenn ein Mitglied antwortet
    v_member text;
BEGIN
    PERFORM 1 FROM finance.account_balances WHERE account_id = v_acct FOR UPDATE;
    b := (SELECT s.card_bills->(v_pl->>'bill')::int FROM finance.bank_statements s WHERE s.id = v_stmt);
    IF b IS NULL THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN finance.fn_prompt_refusal('gone', 'finance.card_bill.toast_gone', v_lang);
    END IF;
    -- der Termin dieser Einzelfrage ist nicht mehr offen, etwa weil ein neuer Preis ihn der Folge-Zahlung gab: sonst zaehlte er doppelt
    IF NOT finance.fn_card_bill_live(v_pl)
       OR v_ask = 'low' AND v_step IS NOT NULL AND NOT finance.fn_card_bill_low_left(v_pl) @> jsonb_build_array(jsonb_build_object('pos', v_step)) THEN
        PERFORM finance.fn_price_up_close_prompt(p);
        RETURN finance.fn_prompt_refusal('answered', 'core.toast.prompt_outdated', v_lang);
    END IF;
    IF v_who->>'role' IS DISTINCT FROM 'owner'
       AND (v_who->>'role' = 'child' OR (SELECT a.owner_person_id FROM finance.accounts a WHERE a.id = v_acct) IS DISTINCT FROM v_who->>'person_id') THEN
        RETURN finance.fn_prompt_refusal('not_allowed', 'core.toast.owner_only', v_lang);
    END IF;
    v_keys := ARRAY(SELECT jsonb_array_elements_text(b->'keys'));
    v_sender := (SELECT k.id FROM finance.fn_card_bill_sender(v_acct, v_keys) k);
    v_items := finance.fn_card_bill_named(CASE WHEN v_ask = 'low' AND v_step IS NULL THEN finance.fn_card_bill_low_left(v_pl) ELSE v_pl->'items' END);
    IF v_step IS NOT NULL THEN
        v_items := jsonb_build_array(v_items->v_step);
    ELSIF v_ask = 'low' THEN
        v_items := (SELECT jsonb_agg(i ORDER BY n) FROM jsonb_array_elements(v_items) WITH ORDINALITY x(i, n) WHERE (i->>'fits')::boolean);
    END IF;

    IF v_key = 'each' THEN
        PERFORM finance.fn_card_bill_follow(p, v_pl || jsonb_build_object('step', 0, 'items', (SELECT jsonb_agg(i - ARRAY['label', 'pos', 'fits'] ORDER BY n) FROM jsonb_array_elements(v_items) WITH ORDINALITY x(i, n))));
        RETURN '{"ok": true, "then": "next"}'::jsonb;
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
                v_done := finance.fn_card_bill_confirm(v_acct);
                v_next := COALESCE(finance.fn_card_bill_ask(v_stmt, 'low'), finance.fn_card_bill_ask(v_stmt, 'payments'));
                IF v_next IS NOT NULL THEN
                    PERFORM finance.fn_card_bill_asked(v_next);
                    v_line := NULL;   -- die naechste Frage sagt selbst, wie es weitergeht
                END IF;
                IF v_done <> '[]'::jsonb THEN
                    v_told := finance.fn_card_bill_named(v_done);
                    v_add := core.fn_ui_text('finance.card_bill.append_low_yes', v_lang, jsonb_build_object('name', finance.fn_card_bill_list(v_told)));
                END IF;
            END IF;
        ELSIF v_ask = 'payments' AND v_key IN ('both', 'all', 'card_yes', 'none', 'card_no') THEN
            v_roots := ARRAY(SELECT (i->>'root_id')::int FROM jsonb_array_elements(v_items) i);
            UPDATE finance.card_payments c SET status = CASE WHEN v_key IN ('none', 'card_no') THEN 'no' ELSE 'yes' END, answered_at = now()
             WHERE c.root_id = ANY (v_roots) AND c.account_id = v_acct;
            v_line := CASE WHEN v_key IN ('none', 'card_no') THEN CASE cardinality(v_roots) WHEN 1 THEN 'finance.card_bill.append_unmarked_one' ELSE 'finance.card_bill.append_unmarked' END
                           ELSE CASE cardinality(v_roots) WHEN 1 THEN 'finance.card_bill.append_marked_one' WHEN 2 THEN 'finance.card_bill.append_marked_both'
                                                          ELSE 'finance.card_bill.append_marked_all' END END;
            IF v_key NOT IN ('none', 'card_no') THEN
                v_told := v_items;
                PERFORM finance.fn_card_payment_begin(v_acct, v_roots);
            END IF;
            IF v_step + 1 < jsonb_array_length(v_pl->'items') THEN
                v_next := v_pl || jsonb_build_object('step', v_step + 1);
            ELSE
                v_next := finance.fn_card_bill_ask(v_stmt, 'payments');   -- mehr als auf eine Karte passten
                IF v_next IS NOT NULL THEN PERFORM finance.fn_card_bill_asked(v_next); END IF;
            END IF;
        ELSIF v_ask = 'low' AND v_key IN ('low_yes', 'low_no', 'none') THEN
            v_line := CASE v_key WHEN 'low_yes' THEN 'finance.card_bill.append_low_yes' WHEN 'low_no' THEN 'finance.card_bill.append_low_no' ELSE 'finance.card_bill.append_low_none' END;
            IF v_key = 'low_yes' THEN
                v_res := finance.fn_card_bill_book(v_stmt, (v_pl->>'bill')::int, v_items);
                IF (v_res->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION '%', v_res->>'reason'; END IF;
                UPDATE finance.card_bill_senders SET low_asks = 0 WHERE id = v_sender;
                v_told := v_items;
            END IF;
            v_step := (SELECT min((i->>'pos')::int) FROM jsonb_array_elements(finance.fn_card_bill_low_left(v_pl)) i WHERE (i->>'pos')::int > v_step AND (i->>'fits')::boolean);
            v_next := CASE WHEN v_step IS NOT NULL THEN v_pl || jsonb_build_object('step', v_step) END;
        ELSE
            RETURN finance.fn_prompt_refusal('unknown_option', 'core.toast.prompt_outdated', v_lang);
        END IF;
        -- eine bereitgelegte Nachfrage zeigt sonst noch, was eben abgehakt wurde
        UPDATE agent.chat_prompts c SET card = m.msg->'card', options = m.msg->'options'
          FROM (SELECT q.id, finance.fn_card_bill_card(q.payload) AS msg FROM agent.chat_prompts q
                 WHERE q.kind = 'card_bill' AND q.status = 'queued' AND q.payload->>'ask' = 'low' AND q.payload->>'subject' = v_acct::text AND finance.fn_card_bill_live(q.payload)) m
         WHERE c.id = m.id;
        IF v_next IS NOT NULL THEN PERFORM finance.fn_card_bill_follow(p, v_next); END IF;
    EXCEPTION WHEN OTHERS THEN
        RETURN finance.fn_prompt_refusal('set_failed', 'core.toast.prompt_save_failed', v_lang);
    END;
    v_member := COALESCE((SELECT split_part(pp.full_name, ' ', 1) FROM agent.persons pp WHERE pp.person_id = v_who->>'person_id'), '');
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'then', CASE WHEN v_next IS NULL THEN 'none' ELSE 'next' END,
                                                'append', NULLIF(concat_ws(' ', CASE WHEN v_line IS NOT NULL THEN core.fn_ui_text(v_line, v_lang, jsonb_build_object('name', v_items->0->'label')) END, v_add), ''),
        'owner_notice', CASE WHEN v_told IS NOT NULL AND v_who->>'role' IS DISTINCT FROM 'owner' THEN
            core.fn_ui_text(CASE WHEN v_member = '' THEN 'finance.card_bill.owner_notice_anon' ELSE 'finance.card_bill.owner_notice' END, agent.fn_person_lang(agent.fn_owner_person_id())->>'lang',
                jsonb_build_object('member', v_member, 'names', finance.fn_card_bill_list(v_told),
                                   'account', (SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) FROM finance.accounts a WHERE a.id = v_acct))) END));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_card_bill(jsonb) FROM public;
