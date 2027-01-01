-- ============================================================
-- finance.fn_open_items(p) (READ, STABLE) — was aus den Finanzen gerade auf eine Person wartet (Quelle fuer core.fn_open_items)
--   Je Art zaehlt die Sache selbst, nicht nur die Frage dazu: wer den Preis inzwischen selbst angepasst hat, sieht sie nicht mehr.
--     price_up:<meldung>     Frage „Preis gestiegen“: finance.fn_price_up_open (Schalter
--                            remind_price_up);
--     debit_day:<meldung>    Frage zum neuen Abbuchungstag: finance.fn_debit_day_open (Schalter remind_debit_day);
--     card_bill:<konto>      Frage zur Kreditkartenabrechnung: finance.fn_card_bill_open_item (ohne Schalter);
--     balance_order:<meldung> Frage zum Dauerauftrag zum Ausgleich: finance.fn_balance_order_open_item (Schalter remind_balance_order);
--     interest:<konto>:<tag> Frage nach faelligen Zinsen, solange finance.fn_interest_to_ask sie stellt (nur Owner, Schalter remind_interest);
--     recurring_group:<frage> neue regelmaessige Buchungen aus dem Auszug, solange mindestens eine Zeile staged ist;
--     recurring_single       dieselben Vorschlaege, einzeln geschickt und unbeantwortet (hoechstens 7 Tage alt); der Tipp bringt
--                            sie neu, je Tipp hoechstens 10 wie fn_get_recurring_suggestion_queue;
--     plan_gaps:<frage>      Luecken am Finanzplan, solange finance.fn_advisor_plan_gap_alerts sie meldet (Schalter drift_check);
--     statements             faellige Kontoauszuege (finance.fn_docs_due_message, nur Owner, Schalter reconcile_accounts), ein Eintrag
--                            fuer alle Konten; subjects statement:<konto> ersetzt den Hinweis der Konten-Seite;
--     bank_todo:<erste id>   Auftraege, die die Person bei ihrer Bank einstellen muss (finance.fn_bank_todo_groups);
--     pensions               faellige Renteninformationen (nur Owner, Schalter remind_pension_statement).
--   Nur auf Nachfrage (p.news, fuer die Morgen-Nachricht; sie warten nicht, darum stehen sie weder in der App noch unter „Was ist offen?“),
--   finance.fn_open_items_news: bank_end:<kopf> (finance.fn_bank_end_for), loan_end:<kredit> (nur Owner, Schalter remind_loan_end),
--   price_gap:<position>, price_feed, fx_feed (nur Owner, Schalter remind_missing_prices, finance.fn_price_gap_items),
--   plan_funding:<frage> (Geld fuer die Sparplaene reicht nicht, nur Owner, Schalter drift_check, finance.fn_advisor_funding_alerts).
--   Nicht ungefragt: account_short und die Spar-Deckung, sie stehen schon als Zahl oben auf der Konten- bzw.
--   Ziele-Seite; Fristen, die niemand als erledigt melden kann (Einspruch), sonst stuende der Hinweis wochenlang da.
--   p: {person_id, chat_id, role, prompts:[{id, kind, payload}], reply_for, news:[Schluessel]}. reply (Text und Knoepfe wie die Erinnerung selbst) traegt nur
--   der Eintrag reply_for.
--   RUECKGABE: jsonb-Array in der Form von core.fn_open_items. INVOKER unter der Host-Rolle.
--   Tests: tests/db/finance/test_fn_open_items.sql
-- ============================================================
-- Eintrag „neue regelmaessige Buchungen“, als Listen-Frage und einzeln derselbe
CREATE OR REPLACE FUNCTION finance.fn_open_item_recurring(p_key text, p_n int)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('key', p_key, 'state', 'warn', 'icon', 'calendar', 'emoji', '🔁',
        'name', core.fn_ui_tpl('finance.recurring_group.title'),
        'text', CASE WHEN p_n = 1 THEN core.fn_ui_tpl('finance.open.recurring_group_one')
                     ELSE core.fn_ui_tpl('finance.open.recurring_group', jsonb_build_object('n', p_n)) END,
        'button', core.fn_ui_tpl('finance.open.btn_recurring_group'));
$$;
REVOKE ALL ON FUNCTION finance.fn_open_item_recurring(text, int) FROM public;

-- Eintrag zu einer Frage ueber eine feste Ausgabe (p_item = payload.item der Frage); die Texte nennt die Art
CREATE OR REPLACE FUNCTION finance.fn_open_item_payment(p_key text, p_prompt_id bigint, p_item jsonb, p_icon text, p_text jsonb, p_banner jsonb, p_button jsonb)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('key', p_key, 'state', 'warn', 'icon', p_icon, 'emoji', finance.fn_recurring_symbol((p_item->>'head_id')::int),
        'name', p_item->>'name', 'text', p_text, 'banner', p_banner, 'button', p_button, 'prompt_id', p_prompt_id);
$$;
REVOKE ALL ON FUNCTION finance.fn_open_item_payment(text, bigint, jsonb, text, jsonb, jsonb, jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_open_items(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pid   text    := p->>'person_id';
    v_chat  text    := p->>'chat_id';
    v_owner boolean := COALESCE(p->>'role' = 'owner', false);
    v_for   text    := p->>'reply_for';
    v_lang  text    := agent.fn_person_lang(p->>'person_id')->>'lang';
    v_out   jsonb   := '[]'::jsonb;
    v_it    jsonb;
    v_n     int;
    v_due   jsonb;
    v_what  jsonb;
    v_bank  jsonb;
    v_off   text;
    v_key   text;
    v_ids   int[];
    r       record;
    g       jsonb;
BEGIN
    FOR r IN SELECT (e->>'id')::bigint AS id, e->>'kind' AS kind, e->'payload' AS pl
               FROM jsonb_array_elements(COALESCE(p->'prompts', '[]'::jsonb)) WITH ORDINALITY x(e, o) ORDER BY o LOOP
        IF r.kind = 'price_up' THEN
            CONTINUE WHEN NOT core.fn_reminder_allowed('remind_price_up', v_pid) OR NOT finance.fn_price_up_open((r.pl->>'notice_id')::int);
            v_it := r.pl->'item';
            v_what := jsonb_build_object('name', v_it->>'name',
                'new', core.fn_ui_money((v_it->>'amount_new')::numeric, v_it->>'currency'),
                'old', core.fn_ui_money((v_it->>'amount_old')::numeric, v_it->>'currency'),
                'per', core.fn_ui_tpl(finance.fn_price_up_per_key(v_it->>'per')));
            v_out := v_out || jsonb_build_array(finance.fn_open_item_payment('price_up:' || (r.pl->>'notice_id'), r.id, v_it, 'info',
                core.fn_ui_tpl('finance.open.price_up', v_what), core.fn_ui_tpl('finance.open.price_up_banner', v_what), core.fn_ui_tpl('finance.open.btn_price_up')));
        ELSIF r.kind = 'debit_day' THEN
            CONTINUE WHEN NOT core.fn_reminder_allowed('remind_debit_day', v_pid) OR NOT finance.fn_debit_day_open((r.pl->>'notice_id')::int);
            v_it := r.pl->'item';
            v_what := finance.fn_debit_day_days(v_it);
            v_out := v_out || jsonb_build_array(finance.fn_open_item_payment('debit_day:' || (r.pl->>'notice_id'), r.id, v_it, 'calendar',
                core.fn_ui_tpl('finance.open.debit_day', v_what), core.fn_ui_tpl('finance.open.debit_day_banner', v_what), core.fn_ui_tpl('finance.open.btn_debit_day')));
        ELSIF r.kind = 'card_bill' THEN
            v_out := v_out || COALESCE(finance.fn_card_bill_open_item(r.id, r.pl), '[]'::jsonb);
        ELSIF r.kind = 'balance_order' THEN
            CONTINUE WHEN NOT core.fn_reminder_allowed('remind_balance_order', v_pid);
            v_out := v_out || COALESCE(finance.fn_balance_order_open_item(r.id, r.pl), '[]'::jsonb);
        ELSIF r.kind = 'recurring_group' THEN
            SELECT count(*) INTO v_n FROM jsonb_array_elements(COALESCE(r.pl->'items', '[]'::jsonb)) i
              JOIN finance.import_staging s ON s.id = (i->>'id')::int AND s.status = 'staged';
            CONTINUE WHEN v_n = 0;
            v_out := v_out || jsonb_build_array(finance.fn_open_item_recurring('recurring_group:' || r.id, v_n) || jsonb_build_object('prompt_id', r.id));
        ELSIF r.kind = 'interest' THEN
            CONTINUE WHEN NOT v_owner OR NOT core.fn_reminder_allowed('remind_interest', v_pid)
                OR EXISTS (SELECT 1 FROM jsonb_array_elements(p->'prompts') q
                            WHERE q->>'kind' = 'interest' AND q->'payload'->>'subject' = r.pl->>'subject' AND (q->>'id')::bigint > r.id);
            v_out := v_out || COALESCE((SELECT jsonb_agg(jsonb_build_object('key', 'interest:' || (r.pl->>'subject'), 'state', 'warn', 'icon', 'calendar', 'emoji', '💶',
                    'name', i.account_label, 'text', core.fn_ui_tpl('finance.open.interest', jsonb_build_object('amount', core.fn_ui_money(i.amount, i.currency))),
                    'button', core.fn_ui_tpl('finance.open.btn_interest'), 'prompt_id', r.id))
                  FROM finance.fn_interest_to_ask(core.fn_today()) i
                 WHERE NOT i.auto_post AND i.account_id = (r.pl->>'account_id')::int AND i.period_end = (r.pl->>'period_end')::date), '[]'::jsonb);
        ELSIF r.kind = 'plan_point' AND r.pl->>'metric_key' = 'plan_gaps' THEN
            CONTINUE WHEN NOT core.fn_reminder_allowed('drift_check', v_pid)
                OR EXISTS (SELECT 1 FROM jsonb_array_elements(p->'prompts') q
                            WHERE q->>'kind' = 'plan_point' AND q->'payload'->>'metric_key' = 'plan_gaps' AND (q->>'id')::bigint > r.id)
                OR NOT finance.fn_advisor_plan_gap_alerts((SELECT c.metadata->'facts' FROM agent.core_contexts c WHERE c.name = 'financial_planning'))
                       @> '[{"plan_button": true}]'::jsonb;
            v_out := v_out || jsonb_build_array(jsonb_build_object(
                'key', 'plan_gaps:' || r.id, 'state', 'warn', 'icon', 'info', 'emoji', '🧩',
                'name', core.fn_ui_tpl('finance.plan.name'), 'text', core.fn_ui_tpl('finance.open.plan_gaps'),
                'button', core.fn_ui_tpl('finance.open.btn_plan_gaps'), 'prompt_id', r.id));
        ELSIF r.kind = 'plan_point' AND p->'news' ? ('plan_funding:' || r.id) THEN
            CONTINUE WHEN NOT v_owner OR NOT core.fn_reminder_allowed('drift_check', v_pid);
            v_out := v_out || COALESCE((SELECT jsonb_agg(jsonb_build_object('key', 'plan_funding:' || r.id, 'state', 'warn', 'icon', 'info', 'emoji', '🧭',
                    'name', a->'picture_values'->>'account_label',
                    'text', core.fn_ui_tpl('finance.open.plan_funding', jsonb_build_object('date', core.fn_ui_date((a->'picture_values'->>'runs_out_on')::date))),
                    'button', core.fn_ui_tpl('finance.open.btn_plan_funding'), 'prompt_id', r.id))
                  FROM jsonb_array_elements(finance.fn_advisor_funding_alerts()) a WHERE a->>'metric_key' = r.pl->>'metric_key'), '[]'::jsonb);
        END IF;
    END LOOP;

    -- einzeln geschickte Vorschlaege („Einzeln“ oder zu wenige fuer eine Liste) ohne Antwort; in einer wartenden Listen-Frage zaehlt diese
    SELECT array_agg(s.id ORDER BY s.id) INTO v_ids FROM finance.import_staging s
     WHERE s.origin = 'recurring_suggestion' AND s.chat_id = v_chat AND s.status = 'staged' AND s.sent_version = s.version
       AND NOT finance.fn_recurring_suggestion_expired(s.batch_id)
       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(p->'prompts', '[]'::jsonb)) q
                         CROSS JOIN LATERAL jsonb_array_elements(COALESCE(q->'payload'->'items', '[]'::jsonb)) h
                        WHERE q->>'kind' = 'recurring_group' AND (h->>'id')::int = s.id)
       AND finance.fn_recurring_suggestion_measure(s.payload) IS NOT NULL;
    v_n := COALESCE(cardinality(v_ids), 0);
    IF v_n > 0 THEN
        v_it := finance.fn_open_item_recurring('recurring_single', v_n);
        IF v_for = 'recurring_single' THEN
            v_it := v_it || jsonb_build_object('reply', (
                SELECT jsonb_agg(jsonb_build_object('text', q.m->>'message', 'buttons', jsonb_build_array(jsonb_build_array(
                           jsonb_build_object('text', q.m->>'btn_accept', 'data', q.m->>'data_ok'),
                           jsonb_build_object('text', q.m->>'btn_decline', 'data', q.m->>'data_no')))) ORDER BY q.id)
                  FROM (SELECT s.id, finance.fn_recurring_suggestion_offer(s.id, finance.fn_recurring_suggestion_measure(s.payload), v_lang) AS m
                          FROM finance.import_staging s WHERE s.id = ANY (v_ids) ORDER BY s.id LIMIT 10) q));
        END IF;
        v_out := v_out || jsonb_build_array(v_it);
    END IF;

    IF v_owner AND core.fn_reminder_allowed('reconcile_accounts', v_pid) THEN
        v_due := finance.fn_docs_due_message('{"kind": "statements"}'::jsonb);
        v_n := COALESCE((v_due->>'count')::int, 0);
        IF v_n > 0 THEN
            v_what := v_due->'rows'->0->'detail'->0;
            v_it := jsonb_build_object('key', 'statements', 'state', 'warn', 'icon', 'clock', 'emoji', '📄',
                'subjects', (SELECT jsonb_agg('statement:' || (a->>'account_id'))
                               FROM jsonb_array_elements(finance.fn_statements_due()->'accounts') a))
                || CASE WHEN v_n > 1 THEN jsonb_build_object('name', core.fn_ui_tpl('finance.open.statements_name'),
                            'text', core.fn_ui_tpl('finance.open.statements', jsonb_build_object('n', v_n)),
                            'button', core.fn_ui_tpl('finance.open.btn_statements'))
                        WHEN v_what->>'value' = 'finance.dialog.monthly_check_pic_stmt_one' THEN jsonb_build_object(
                            'name', v_due->'rows'->0->>'name',
                            'text', core.fn_ui_tpl('finance.open.statement_month', jsonb_build_object('month', v_what->'params'->'month')),
                            'banner', core.fn_ui_tpl('finance.open.statement_month_banner', jsonb_build_object(
                                          'name', v_due->'rows'->0->>'name', 'month', v_what->'params'->'month')),
                            'button', core.fn_ui_tpl('finance.open.btn_statement'))
                        ELSE jsonb_build_object('name', v_due->'rows'->0->>'name',
                            'text', core.fn_ui_tpl('finance.open.missing', jsonb_build_object('what', v_what)),
                            'button', core.fn_ui_tpl('finance.open.btn_missing')) END;
            IF v_for = 'statements' THEN
                v_it := v_it || finance.fn_docs_due_reply('statements', v_chat, v_lang);
            END IF;
            v_out := v_out || jsonb_build_array(v_it);
        END IF;
    END IF;

    v_off := CASE WHEN v_owner THEN 'remind_bank_todo' ELSE 'remind_bank_todo_person' END;
    IF core.fn_reminder_allowed(v_off, v_pid) THEN
        FOR g IN SELECT e FROM jsonb_array_elements(finance.fn_bank_todo_groups(v_chat)) WITH ORDINALITY x(e, o) ORDER BY o LOOP
            v_n := jsonb_array_length(g->'items');
            v_bank := jsonb_build_object('bank', COALESCE(g->>'bank', ''),
                'holder', CASE WHEN v_owner AND g->>'holder_name' IS NOT NULL AND g->>'holder_person_id' IS DISTINCT FROM v_pid THEN ' (' || (g->>'holder_name') || ')' ELSE '' END);
            -- ein alter Knopf nennt den damals ersten Auftrag; ist der erledigt, meint er die uebrigen derselben Bank
            v_key := COALESCE((SELECT 'bank_todo:' || t.id FROM jsonb_array_elements_text(COALESCE(p->'news', '[]'::jsonb) || jsonb_build_array(v_for)) k
                                 JOIN finance.bank_todos t ON k = 'bank_todo:' || t.id
                                CROSS JOIN LATERAL finance.fn_bank_todo_item(t.id) i
                                WHERE t.id < (g->>'first_id')::int AND i->>'bank' IS NOT DISTINCT FROM g->>'bank'
                                  AND i->>'holder_person_id' IS NOT DISTINCT FROM g->>'holder_person_id' ORDER BY t.id LIMIT 1), 'bank_todo:' || (g->>'first_id'));
            v_it := jsonb_build_object('key', v_key, 'state', 'warn', 'icon', 'list', 'emoji', '🏦',
                'name', CASE WHEN g->>'bank' IS NULL THEN core.fn_ui_tpl('finance.open.bank_name', v_bank)
                             ELSE to_jsonb((v_bank->>'bank') || (v_bank->>'holder')) END,
                'text', CASE WHEN v_n = 1 AND g->'items'->0->>'event' <> 'stop' AND jsonb_typeof(g->'items'->0->'line'->1) = 'object' THEN core.fn_ui_tpl('finance.open.bank_todo_rhythm',
                                      jsonb_build_object('what', g->'items'->0->'line'->0, 'rhythm', g->'items'->0->'line'->1))
                             WHEN v_n = 1 THEN core.fn_ui_tpl('finance.open.bank_todo_one', jsonb_build_object('what', g->'items'->0->'line'->0))
                             ELSE core.fn_ui_tpl('finance.open.bank_todo', jsonb_build_object('n', v_n)) END,
                'button', core.fn_ui_tpl('finance.open.btn_bank_todo'));
            IF v_for = v_it->>'key' THEN
                v_it := v_it || jsonb_build_object('reply', jsonb_build_object(
                    'text', core.fn_ui_text(CASE WHEN g->>'bank' IS NULL THEN 'finance.bank_todo.intro_generic' ELSE 'finance.bank_todo.intro' END, v_lang, v_bank)
                            || E'\n\n' || (SELECT string_agg(i.o || '. ' || (SELECT string_agg(core.fn_ui_render_values(l.e, v_lang) #>> '{}', ' ' ORDER BY l.o)
                                                    FROM jsonb_array_elements(i.e->'line') WITH ORDINALITY l(e, o) WHERE jsonb_typeof(l.e) <> 'null'),
                                                E'\n' ORDER BY i.o)
                                             FROM jsonb_array_elements(g->'items') WITH ORDINALITY i(e, o))
                            || E'\n\n' || core.fn_ui_text('finance.bank_todo.howto', v_lang),
                    'buttons', jsonb_build_array(
                        jsonb_build_array(jsonb_build_object('data', 'btodo:' || (g->>'first_id') || ':' || (g->>'max_id'), 'text',
                            core.fn_ui_text(CASE WHEN g->>'bank' IS NULL THEN 'finance.bank_todo.btn_done_generic' ELSE 'finance.bank_todo.btn_done' END, v_lang, v_bank))),
                        jsonb_build_array(jsonb_build_object('text', core.fn_ui_text('core.reminders.btn_off', v_lang),
                            'data', CASE WHEN v_owner THEN 'cron_off:remind_bank_todo' ELSE 'rem:off:remind_bank_todo_person' END)))));
            END IF;
            v_out := v_out || jsonb_build_array(v_it);
        END LOOP;
    END IF;

    IF v_owner AND core.fn_reminder_allowed('remind_pension_statement', v_pid) THEN
        v_due := finance.fn_docs_due_message('{"kind": "pensions"}'::jsonb);
        v_n := COALESCE((v_due->>'count')::int, 0);
        IF v_n > 0 THEN
            v_it := jsonb_build_object('key', 'pensions', 'state', 'warn', 'icon', 'clock', 'emoji', '🧓',
                'button', core.fn_ui_tpl('finance.open.btn_pensions'))
                || CASE WHEN v_n = 1 THEN jsonb_build_object('name', v_due->'rows'->0->>'label', 'text', core.fn_ui_tpl('finance.open.pension'))
                        ELSE jsonb_build_object('name', core.fn_ui_tpl('finance.open.pensions_name'),
                                 'text', core.fn_ui_tpl('finance.open.pensions', jsonb_build_object('n', v_n))) END;
            IF v_for = 'pensions' THEN
                v_it := v_it || finance.fn_docs_due_reply('pensions', v_chat, v_lang);
            END IF;
            v_out := v_out || jsonb_build_array(v_it);
        END IF;
    END IF;
    IF COALESCE(jsonb_array_length(p->'news'), 0) > 0 THEN
        v_out := v_out || finance.fn_open_items_news(p, v_lang);
    END IF;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_open_items(jsonb) FROM public;

-- Neuigkeiten, nach denen gefragt wurde (READ): dieselbe Form wie fn_open_items; reply = der Wortlaut der Meldung, beim Kredit samt note (Eintrag fuers Gedaechtnis)
CREATE OR REPLACE FUNCTION finance.fn_open_items_news(p jsonb, p_lang text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_owner boolean := COALESCE(p->>'role' = 'owner', false);
    v_out   jsonb := '[]'::jsonb;
    v_it    jsonb;
    v_key   text;
    v_own   boolean;
    b       jsonb;
    r       record;
BEGIN
    FOR b IN SELECT e FROM jsonb_array_elements(CASE WHEN p->'news' @? '$[*] ? (@ starts with "bank_end:")' THEN finance.fn_bank_end_for(p) ELSE '[]'::jsonb END) e LOOP
        v_key := 'bank_end:' || (b->>'head');
        CONTINUE WHEN NOT p->'news' ? v_key;
        v_own := b->>'holder_name' IS NULL OR b->>'holder_person_id' = p->>'person_id';
        v_it := jsonb_build_object('key', v_key, 'state', 'warn', 'icon', 'info', 'emoji', '🏦', 'name', b->>'name',
            'text', core.fn_ui_tpl(CASE WHEN b->>'kind' = 'savings_plan' THEN CASE WHEN v_own THEN 'finance.open.bank_end_plan' ELSE 'finance.open.bank_end_plan_other' END
                                        WHEN b->>'execution' = 'unknown' THEN 'finance.open.bank_end_unsure'
                                        WHEN v_own THEN 'finance.open.bank_end' ELSE 'finance.open.bank_end_other' END,
                                   CASE WHEN v_own OR (b->>'kind' <> 'savings_plan' AND b->>'execution' = 'unknown') THEN '{}'::jsonb ELSE jsonb_build_object('holder', b->>'holder_name') END),
            'button', core.fn_ui_tpl(CASE WHEN b->>'kind' = 'savings_plan' THEN 'finance.open.btn_bank_end_plan' ELSE 'finance.open.btn_bank_end' END));
        IF p->>'reply_for' = v_key THEN
            v_it := v_it || jsonb_build_object('reply', finance.fn_bank_end_message(b, v_owner, v_own, p_lang));
        END IF;
        v_out := v_out || jsonb_build_array(v_it);
    END LOOP;

    IF v_owner AND core.fn_reminder_allowed('remind_loan_end', NULL) THEN
        FOR r IN SELECT l.id, finance.fn_loan_end_due(l.id) AS run FROM finance.loans l
                  WHERE l.status = 'active' AND p->'news' ? ('loan_end:' || l.id) ORDER BY l.id LOOP
            CONTINUE WHEN r.run IS NULL;
            v_it := jsonb_build_object('key', 'loan_end:' || r.id, 'state', 'warn', 'icon', 'info', 'emoji', '💳', 'name', r.run->>'name',
                'text', core.fn_ui_tpl(CASE WHEN r.run->>'end_kind' <> 'final' THEN 'finance.open.loan_end'
                                            WHEN r.run->>'free_eur' IS NULL THEN 'finance.open.loan_end_final'   -- Wechselkurs fehlt
                                            WHEN (r.run->>'final_missing_eur')::numeric > 0 THEN 'finance.open.loan_end_final_missing'
                                            ELSE 'finance.open.loan_end_final_covered' END,
                                       jsonb_build_object('date', core.fn_ui_date((r.run->>'last_due')::date))
                                       || CASE WHEN r.run->>'end_kind' = 'final' AND (r.run->>'final_missing_eur')::numeric > 0
                                               THEN jsonb_build_object('missing', core.fn_ui_money((r.run->>'final_missing_eur')::numeric, 'EUR')) ELSE '{}'::jsonb END),
                'button', core.fn_ui_tpl('finance.open.btn_loan_end'));
            IF p->>'reply_for' = 'loan_end:' || r.id THEN
                b := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', r.id, 'lang', p_lang));
                v_it := v_it || jsonb_build_object('reply', jsonb_build_object('text', b->'text', 'buttons', b->'buttons', 'note', jsonb_build_object('agent', 'agent.finance_advisor', 'msg', b->'note_msg'),
                    'picture', finance.fn_loan_runoff_picture(jsonb_build_object('loan_id', r.id, 'lang', p_lang))));
            END IF;
            v_out := v_out || jsonb_build_array(v_it);
        END LOOP;
    END IF;
    RETURN v_out || finance.fn_price_gap_items(p, p_lang);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_open_items_news(jsonb, text) FROM public;
