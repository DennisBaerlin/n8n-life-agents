-- ============================================================
-- fn_queue_card_bill (WRITE, VOLATILE) -- Meldung und Frage zu den Kreditkartenabrechnungen eines eben gebuchten Auszugs
--   Ein Auszug ohne Abrechnung legt nichts an. Sonst der Reihe nach:
--     1. Absender lernen dazu, woran ihre Abrechnung diesmal zu erkennen war; passte wieder eine, zaehlt die Nachfrage von vorn.
--     2. Steckt in der neuesten bestaetigten Abrechnung eine Zahlung, kommt die Meldung card_bill_done in den Chat dieses Laufs. Ist dort
--        schon eine Frage offen, entfaellt sie: die Buchungs-Karte hat es schon gesagt.
--     3. Die eine Frage aus fn_card_bill_ask geht an den Inhaber des Kontos (Haushalts- und Kinderkonto: Owner). Gleich kommt sie nur in
--        diesem Chat und ohne die Meldung davor, sonst liegt sie bereit (Morgen-Nachricht, Liste „Offen“).
--   Eingabe p: {statement_id, chat_id (Chat des laufenden Werkzeugs)}. Rueckgabe {ok:true, done_prompt_id?, prompt_id?}.
--   Laeuft unter finance_rw: in agent.chat_prompts schreibt nur core.fn_queue_package_prompt.
--   Familie: fn_card_bill_card(payload) (READ) = {card, options} einer Frage (payload aus fn_card_bill_ask mit account_id; ask low|bill|payments, mit step als einzelne Zahlung nur Text)
--     bzw. der Meldung (ask done). Bild: Vorlage notice; mit mehr Zahlungen als cards.list_max_rows nur Text.
--   Familie: fn_card_bill_named(items) (READ) = items mit label: der Name, und bei mehreren Terminen mit demselben Namen dazu der Tag.
--   Familie: fn_card_bill_list(items mit label, waehrung|NULL) (READ) = Aufzaehlung als Textbaustein: „A 1,00 €, B 2,00 €“ bzw. ohne Waehrung „A und B“.
--   Tests: tests/db/finance/test_fn_queue_card_bill.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_card_bill_named(p_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN (SELECT COALESCE(jsonb_agg(q.i || jsonb_build_object('label', CASE WHEN q.twins > 1 AND q.i ? 'due_date'
                       THEN core.fn_ui_tpl('finance.card_bill.name_day', jsonb_build_object('name', q.i->>'name', 'day', core.fn_ui_day((q.i->>'due_date')::date)))
                       ELSE q.i->'name' END) ORDER BY q.n), '[]'::jsonb)
              FROM (SELECT i, n, count(*) OVER (PARTITION BY i->>'name') AS twins FROM jsonb_array_elements(p_items) WITH ORDINALITY x(i, n)) q);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_named(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_list(p_items jsonb, p_currency text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_out jsonb;
    v_one jsonb;
    r     record;
BEGIN
    -- core.fn_ui_text kennt keine Liste, darum haengt jedes Glied am vorigen
    FOR r IN SELECT i, n, count(*) OVER () AS cnt FROM jsonb_array_elements(p_items) WITH ORDINALITY x(i, n) ORDER BY n LOOP
        v_one := CASE WHEN p_currency IS NULL THEN r.i->'label'
                      ELSE core.fn_ui_tpl('finance.card_bill.list_item', jsonb_build_object('name', r.i->'label', 'amount', core.fn_ui_money((r.i->>'amount')::numeric, p_currency))) END;
        v_out := CASE WHEN v_out IS NULL THEN v_one
                      ELSE core.fn_ui_tpl(CASE WHEN p_currency IS NULL AND r.n = r.cnt THEN 'core.list.pair' ELSE 'finance.advisor.list_join' END,
                                          jsonb_build_object('a', v_out, 'b', v_one)) END;
    END LOOP;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_list(jsonb, text) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_bill_card(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_opts CONSTANT jsonb := '{"bill_yes": "btn_bill_yes", "bill_no": "btn_bill_no", "card_yes": "btn_card_yes", "card_no": "btn_card_no", "both": "btn_both", "all": "btn_all",
                               "none": "btn_none", "each": "btn_each", "low_yes": "btn_low_yes", "low_no": "btn_low_no"}';
    a      finance.accounts%ROWTYPE;
    b      jsonb := (SELECT s.card_bills->(p->>'bill')::int FROM finance.bank_statements s WHERE s.id = (p->>'statement_id')::int);
    v_ask  text  := p->>'ask';
    v_step int   := (p->>'step')::int;
    v_items jsonb := finance.fn_card_bill_named(CASE WHEN p->>'ask' = 'low' AND p->>'step' IS NULL THEN finance.fn_card_bill_low_left(p) ELSE p->'items' END);
    v_n    int   := jsonb_array_length(v_items);
    v_fit  jsonb;
    v_vals jsonb;
    v_bill jsonb;
    v_text text;
    v_cap  text;
    v_title text := 'finance.card_bill.title';
    v_body jsonb;
    v_btns text[];
    v_acc  text;
BEGIN
    SELECT * INTO a FROM finance.accounts WHERE id = (p->>'account_id')::int;
    v_acc := finance.fn_account_label(a.emoji, a.account_type, a.name);
    v_bill := CASE WHEN b ? 'month' AND b->>'month' IS NOT NULL
                   THEN core.fn_ui_tpl('finance.card_bill.bill_month', jsonb_build_object('month', core.fn_ui_tpl((ARRAY['core.fmt.month_1', 'core.fmt.month_2', 'core.fmt.month_3', 'core.fmt.month_4', 'core.fmt.month_5', 'core.fmt.month_6',
                        'core.fmt.month_7', 'core.fmt.month_8', 'core.fmt.month_9', 'core.fmt.month_10', 'core.fmt.month_11', 'core.fmt.month_12'])[(b->>'month')::int])))
                   ELSE core.fn_ui_tpl('finance.card_bill.bill') END;
    v_vals := jsonb_build_object('day', core.fn_ui_day((b->>'booked_on')::date), 'amount', core.fn_ui_money((b->>'amount')::numeric, a.currency), 'bill', v_bill,
        'account', v_acc, 'from', core.fn_ui_tpl(CASE WHEN a.name ~* '^\S*konto$' THEN 'finance.card_bill.from_konto' ELSE 'finance.card_bill.from_account' END, jsonb_build_object('account', v_acc)),
        'list', finance.fn_card_bill_list(v_items, a.currency), 'n', v_n, 'i', v_step + 1, 'name', v_items->COALESCE(v_step, 0)->'label');
    v_body := jsonb_build_array(jsonb_build_object('row', jsonb_build_object('symbol', '💳', 'name', v_bill, 'value', v_vals->'amount')),
                                jsonb_build_object('fact', jsonb_build_object('name', core.fn_ui_tpl('finance.card_bill.debited_on'), 'value', v_vals->'day')));

    IF v_step IS NOT NULL THEN
        v_text := CASE v_ask WHEN 'low' THEN 'finance.card_bill.step_low' ELSE 'finance.card_bill.step_payments' END;
        v_btns := CASE v_ask WHEN 'low' THEN ARRAY['low_yes', 'low_no'] ELSE ARRAY['card_yes', 'card_no'] END;
    ELSIF v_ask = 'bill' THEN
        v_text := CASE WHEN b->>'month' IS NULL THEN 'finance.card_bill.text_bill' ELSE 'finance.card_bill.text_bill_month' END;
        v_cap := 'finance.card_bill.ask_bill';
        v_btns := ARRAY['bill_yes', 'bill_no'];
    ELSIF v_ask = 'payments' THEN
        v_body := '[]'::jsonb;
        IF v_n = 1 THEN
            v_text := 'finance.card_bill.text_payments_one'; v_cap := 'finance.card_bill.ask_payments_one'; v_title := 'finance.card_bill.title_payments_one';
            v_btns := ARRAY['card_yes', 'card_no'];
        ELSE
            v_text := 'finance.card_bill.text_payments'; v_cap := 'finance.card_bill.ask_payments'; v_title := 'finance.card_bill.title_payments';
            v_btns := ARRAY[CASE WHEN v_n = 2 THEN 'both' ELSE 'all' END, 'none', 'each'];
        END IF;
    ELSIF v_ask = 'low' THEN
        v_title := 'finance.card_bill.title_low';
        v_body := v_body || jsonb_build_array(jsonb_build_object('section', jsonb_build_object('label', core.fn_ui_tpl('finance.card_bill.section_planned'))));
        v_fit := (SELECT jsonb_agg(i) FROM jsonb_array_elements(v_items) i WHERE (i->>'fits')::boolean);
        IF jsonb_array_length(v_fit) = 1 THEN
            v_vals := v_vals || jsonb_build_object('name', v_fit->0->'label');
            v_text := 'finance.card_bill.text_low_one'; v_cap := 'finance.card_bill.ask_low_one';
            v_btns := ARRAY['low_yes', 'low_no'];
        ELSE
            v_text := 'finance.card_bill.text_low'; v_cap := 'finance.card_bill.ask_low';
            v_btns := ARRAY['none', 'each'];
        END IF;
    ELSE
        v_body := v_body || jsonb_build_array(jsonb_build_object('section', jsonb_build_object('label', core.fn_ui_tpl('finance.card_bill.section_contains'))));
        v_text := 'finance.card_bill.text_ticked';
        v_cap := CASE v_n WHEN 1 THEN 'finance.card_bill.done_one' WHEN 2 THEN 'finance.card_bill.done_both' ELSE 'finance.card_bill.done_all' END;
        v_vals := v_vals || jsonb_build_object('done', core.fn_ui_tpl(v_cap, jsonb_build_object('n', v_n)));
    END IF;

    RETURN jsonb_build_object(
        'options', COALESCE((SELECT jsonb_agg(jsonb_build_object('key', k, 'label_key', 'finance.card_bill.' || (c_opts->>k))
                                              -- die dritte Antwort steht neben „Als Text zeigen“
                                              || CASE WHEN k = 'each' AND cardinality(v_btns) = 3 THEN '{"beside_text": true}'::jsonb ELSE '{}'::jsonb END ORDER BY n)
                               FROM unnest(v_btns) WITH ORDINALITY x(k, n)), '[]'::jsonb),
        'card', jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'text', 'key', v_text, 'params', v_vals)))
            || CASE WHEN v_step IS NOT NULL OR v_n > core.fn_config_require('core', 'cards', 'list_max_rows')::int THEN '{}'::jsonb
                    ELSE jsonb_build_object('picture', jsonb_build_object('template', 'notice', 'caption', jsonb_build_object('key', v_cap, 'params', v_vals),
                        'data', jsonb_build_object('title', core.fn_ui_tpl(v_title), 'accounts', jsonb_build_array(finance.fn_card_account(a.id)),
                            'body', v_body || COALESCE((SELECT jsonb_agg(jsonb_build_object('row', jsonb_build_object('name', i->'label', 'value', core.fn_ui_money((i->>'amount')::numeric, a.currency),
                                                           'symbol', finance.fn_recurring_symbol(COALESCE((i->>'head_id')::int, finance.fn_recurring_lineage_head((i->>'recurring_payment_id')::int))))) ORDER BY n)
                                                 FROM jsonb_array_elements(v_items) WITH ORDINALITY x(i, n)), '[]'::jsonb),
                            'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(core.fn_today())))))) END);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_bill_card(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_queue_card_bill(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s       finance.bank_statements%ROWTYPE;
    v_chat  text := p->>'chat_id';
    v_to    text;
    v_pl    jsonb;
    v_msg   jsonb;
    v_done  jsonb;
    v_asked jsonb;
    r       record;
BEGIN
    SELECT * INTO s FROM finance.bank_statements WHERE id = (p->>'statement_id')::int;
    IF COALESCE(jsonb_array_length(s.card_bills), 0) = 0 THEN
        RETURN '{"ok": true}'::jsonb;
    END IF;

    FOR r IN SELECT k.id, array_agg(DISTINCT v) AS keys, bool_or(jsonb_array_length(e->'payments') > 0 AND jsonb_array_length(e->'low') = 0) AS fits
               FROM jsonb_array_elements(s.card_bills) e
              CROSS JOIN LATERAL finance.fn_card_bill_sender(s.account_id, ARRAY(SELECT jsonb_array_elements_text(e->'keys'))) k
              CROSS JOIN LATERAL (SELECT jsonb_array_elements_text(e->'keys') UNION SELECT unnest(k.keys)) q(v)
              WHERE e->>'status' <> 'booked' GROUP BY k.id LOOP
        UPDATE finance.card_bill_senders c SET keys = r.keys, low_asks = CASE WHEN r.fits THEN 0 ELSE c.low_asks END WHERE c.id = r.id;
    END LOOP;

    SELECT jsonb_build_object('statement_id', s.id, 'account_id', s.account_id, 'bill', n - 1, 'ask', 'done', 'items', e->'payments') INTO v_pl
      FROM jsonb_array_elements(s.card_bills) WITH ORDINALITY x(e, n)
     WHERE e->>'status' = 'yes' AND jsonb_array_length(e->'payments') > 0 ORDER BY (e->>'booked_on')::date DESC, n DESC LIMIT 1;
    IF v_pl IS NOT NULL THEN
        v_msg := finance.fn_card_bill_card(v_pl);
        v_done := core.fn_queue_package_prompt(jsonb_build_object('kind', 'card_bill_done', 'chat_id', v_chat, 'agent', 'agent.finance', 'in_run', true,
                      'card', v_msg->'card', 'options', v_msg->'options', 'payload', v_pl || '{"label": "credit card bill ticked off"}'::jsonb));
    END IF;

    v_pl := finance.fn_card_bill_ask(s.id);
    SELECT core.fn_person_chat_id(CASE WHEN a.owner_person_id IS NULL OR EXISTS (SELECT 1 FROM core.fn_household_persons() hp WHERE hp.person_id = a.owner_person_id AND hp.role = 'child')
                                       THEN (SELECT hp.person_id FROM core.fn_household_persons() hp WHERE hp.role = 'owner' LIMIT 1) ELSE a.owner_person_id END)
      INTO v_to FROM finance.accounts a WHERE a.id = s.account_id;
    IF v_pl IS NOT NULL AND v_to IS NOT NULL THEN
        v_msg := finance.fn_card_bill_card(v_pl) || jsonb_build_object('kind', 'card_bill', 'chat_id', v_to, 'agent', 'agent.finance', 'payload', v_pl);
        IF v_to = v_chat AND (v_done->>'ok')::boolean IS NOT TRUE THEN
            v_asked := core.fn_queue_package_prompt(v_msg || '{"in_run": true}'::jsonb);
        END IF;
        IF (v_asked->>'ok')::boolean IS NOT TRUE THEN
            v_asked := core.fn_queue_package_prompt(v_msg || '{"prepared": true}'::jsonb);
        END IF;
        IF (v_asked->>'ok')::boolean THEN
            PERFORM finance.fn_card_bill_asked(v_pl);
        END IF;
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'done_prompt_id', v_done->'prompt_id', 'prompt_id', v_asked->'prompt_id'));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_queue_card_bill(jsonb) FROM public;
