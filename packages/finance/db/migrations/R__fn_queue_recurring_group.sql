-- ============================================================
-- fn_queue_recurring_group (WRITE) — Dauerauftrags-Vorschlaege ab 2 als eine offene Frage mit Listen-Bild
--   Fuer tool_send_recurring_suggestions. Liest die Queue (finance.fn_get_recurring_suggestion_queue: offene, noch nicht
--   gesendete, im Probelauf gepruefte Zeilen, hoechstens 10). Ab 2 Zeilen: eine Frage der Art recurring_group (Agent
--   agent.finance) ueber core.fn_queue_package_prompt mit in_run (Tool im laufenden Lauf; der Orchestrator sendet sie am
--   Laufende per send_next; eine offene oder wartende Frage im Chat = busy). Karte: Bild Vorlage list (Kopf Anzahl, je
--   Vorschlag Name, Betrag, Takt, Zusatz „ab <Datum> · <Konto>“, Marke mit Grund bei confidence confirm), Zeile darunter,
--   Text-Fassung (eine Zeile je Vorschlag); hoechstens cards.list_max_rows Zeilen, der Rest kommt mit dem naechsten Aufruf (more); Optionen all/each/none (Als Text zeigen = q:<id>:text, Core); payload.items
--   [{id, version}]. Kein Stempel: die Queue haelt Zeilen einer wartenden oder offenen Listen-Frage zurueck (core.fn_chat_prompt_items),
--   ueberholt ohne Tipp kommen sie wieder; nur die rejected der Queue werden gestempelt.
--   Eingabe p: {chat_id}. Rueckgabe {ok:true, queued:true, prompt_id, count, more, open_count} | {ok:true, queued:false,
--   queue} (zu wenige Zeilen, busy oder Ablehnung: der Aufrufer sendet die Einzel-Nachrichten aus queue wie bisher).
--   Familie: finance.fn_recurring_suggestion_offer(p_id, p_m, p_lang) — Einzel-Nachricht einer Vorschlagszeile {id, version,
--     confidence, amount, message, btn_accept, btn_decline, data_ok, data_no} (eine Adresse fuer die Queue und „Einzeln
--     entscheiden“); p_m = fn_recurring_suggestion_measure der Zeile.
--   Familie: finance.fn_prompt_answer_recurring_group(p {prompt, key, chat_id, lang}) — answer_fn der Art recurring_group:
--     all -> jede Zeile ueber finance.fn_handle_recurring_suggestion_cb rsug:ok (derselbe Weg wie der Einzel-Knopf), Zeile am
--     Bild kurz (result_all / result_partial, gezaehlt hier), Hinweis-Zeilen aller Anlagen ohne Doppel als reply, owner_notice
--     gesammelt; none -> jede Zeile rsug:no; each -> reply = Einzel-Nachrichten der noch offenen Zeilen, gestempelt; sind keine
--     mehr offen, die Zeile already_decided. then none.
--   Tests: tests/db/finance/test_fn_queue_recurring_group.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_suggestion_offer(p_id int, p_m jsonb, p_lang text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_row finance.import_staging%ROWTYPE;
    v_cur text;
BEGIN
    SELECT * INTO v_row FROM finance.import_staging WHERE id = p_id;
    IF NOT FOUND OR p_m IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT a.currency INTO v_cur FROM finance.accounts a
    WHERE a.id = COALESCE((v_row.payload->>'from_account_id')::int, (v_row.payload->>'account_id')::int);
    RETURN jsonb_build_object(
        'id', v_row.id, 'version', v_row.version, 'confidence', p_m->>'confidence', 'amount', v_row.payload->'amount',
        'message', finance.fn_recurring_suggestion_text('offer', jsonb_build_object(
            'name', v_row.payload->>'name', 'entity_type', v_row.entity_type, 'direction', v_row.payload->>'direction',
            'amount', v_row.payload->'amount', 'currency', v_cur, 'unit', v_row.payload->>'schedule_unit',
            'interval', v_row.payload->'schedule_interval', 'dom', v_row.payload->'schedule_day_of_month',
            'start', v_row.payload->>'first_payment_date',
            'account', COALESCE(v_row.payload->>'from_account', v_row.payload->>'account'), 'to_account', v_row.payload->>'to_account',
            'recurring_kind', v_row.payload->>'recurring_kind', 'origin_kind', v_row.payload->>'origin_kind',
            'confidence', p_m->>'confidence', 'rhythm_assumed', p_m->'rhythm_assumed'), p_lang),
        'btn_accept', core.fn_ui_text('finance.recurring_suggest.btn_accept', p_lang),
        'btn_decline', core.fn_ui_text('finance.recurring_suggest.btn_decline', p_lang),
        'data_ok', 'rsug:ok:' || v_row.id || ':' || v_row.version,
        'data_no', 'rsug:no:' || v_row.id || ':' || v_row.version);
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_queue_recurring_group(p jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    v_chat  text := NULLIF(btrim(COALESCE(p->>'chat_id', '')), '');
    v_q     jsonb;
    v_n     int;
    v_max   int;
    v_rows  jsonb := '[]'::jsonb;
    v_lines jsonb := '[]'::jsonb;
    v_items jsonb := '[]'::jsonb;
    r       record;
    v_per   jsonb;
    v_acct  jsonb;
    v_flag  jsonb;
    v_res   jsonb;
BEGIN
    v_q := finance.fn_get_recurring_suggestion_queue(jsonb_build_object('chat_id', v_chat));
    v_n := jsonb_array_length(COALESCE(v_q->'items', '[]'::jsonb));
    IF v_n < core.fn_config_require('core', 'cards', 'list_min_rows')::int THEN
        RETURN jsonb_build_object('ok', true, 'queued', false, 'queue', v_q);
    END IF;
    -- mehr als in ein Bild passen: die ersten list_max_rows, der Rest kommt mit dem naechsten Aufruf (more)
    v_max := core.fn_config_require('core', 'cards', 'list_max_rows')::int;
    IF v_n > v_max THEN
        v_q := jsonb_set(jsonb_set(v_q, '{items}', (SELECT jsonb_agg(e ORDER BY i) FROM jsonb_array_elements(v_q->'items') WITH ORDINALITY AS y(e, i) WHERE i <= v_max)),
                         '{more}', to_jsonb(COALESCE((v_q->>'more')::int, 0) + v_n - v_max));
        v_n := v_max;
    END IF;
    FOR r IN
        SELECT s.id, s.version, s.entity_type, s.payload, (it->>'confidence') AS confidence, i,
               (finance.fn_recurring_suggestion_measure(s.payload)->>'rhythm_assumed')::boolean AS assumed,
               (SELECT a.currency FROM finance.accounts a
                 WHERE a.id = COALESCE((s.payload->>'from_account_id')::int, (s.payload->>'account_id')::int)) AS currency
          FROM jsonb_array_elements(v_q->'items') WITH ORDINALITY AS x(it, i)
          JOIN finance.import_staging s ON s.id = (it->>'id')::int
         ORDER BY i
    LOOP
        v_per := core.fn_ui_tpl(finance.fn_price_up_per_key(finance.fn_period_per(r.payload->>'schedule_unit',
                     (r.payload->>'schedule_interval')::int, CASE WHEN jsonb_typeof(r.payload->'schedule_days_of_month') = 'array'
                     THEN ARRAY(SELECT jsonb_array_elements_text(r.payload->'schedule_days_of_month')::int) END)), '{}'::jsonb);
        v_acct := CASE WHEN r.entity_type = 'recurring_transfer'
                       THEN core.fn_ui_tpl('finance.recurring_group.route', jsonb_build_object(
                                'from', finance.fn_account_label_by_name(COALESCE(r.payload->>'from_account', r.payload->>'account')),
                                'to', finance.fn_account_label_by_name(r.payload->>'to_account')))
                       ELSE to_jsonb(finance.fn_account_label_by_name(r.payload->>'account')) END;
        v_flag := CASE WHEN r.confidence = 'confirm' THEN jsonb_build_object('text', core.fn_ui_tpl(
                      CASE WHEN r.assumed THEN 'finance.recurring_group.flag_assumed' ELSE 'finance.recurring_group.flag_check' END, '{}'::jsonb),
                      'tone', 'warn') END;
        v_rows := v_rows || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
            -- Uebertrag: Zeichen des Ziel-Kontos (fn_list_symbol gibt das fuer Ziel-Konten vor)
            'symbol', CASE WHEN r.entity_type = 'recurring_transfer'
                           THEN finance.fn_account_label_symbol(finance.fn_account_label_by_name(r.payload->>'to_account'),
                                                                finance.fn_list_symbol('recurring', 'expense'))
                           ELSE finance.fn_list_symbol('recurring', CASE WHEN r.payload->>'direction' = 'income' THEN 'income' ELSE 'expense' END) END,
            'name', r.payload->>'name',
            'value', core.fn_ui_money(abs((r.payload->>'amount')::numeric), r.currency),
            'note', v_per,
            'detail', core.fn_ui_tpl('finance.recurring_group.row_detail', jsonb_build_object(
                          'date', core.fn_ui_date((r.payload->>'first_payment_date')::date), 'account', v_acct)),
            'flag', v_flag)));
        v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'text', 'key', 'finance.recurring_group.line',
            'params', jsonb_build_object('name', r.payload->>'name', 'amount', core.fn_ui_money(abs((r.payload->>'amount')::numeric), r.currency),
                                         'per', v_per, 'date', core.fn_ui_date((r.payload->>'first_payment_date')::date), 'account', v_acct)));
        v_items := v_items || jsonb_build_array(jsonb_build_object('id', r.id, 'version', r.version));
    END LOOP;

    v_res := core.fn_queue_package_prompt(jsonb_build_object('kind', 'recurring_group', 'chat_id', v_chat, 'agent', 'agent.finance',
        'in_run', true,
        'card', jsonb_build_object(
            'lines', jsonb_build_array(jsonb_build_object('kind', 'text', 'key', 'finance.recurring_group.caption',
                                                          'params', jsonb_build_object('n', core.fn_ui_num(v_n)))) || v_lines,
            'picture', jsonb_build_object('template', 'list',
                'data', jsonb_build_object(
                    'title', core.fn_ui_tpl('finance.recurring_group.title', '{}'::jsonb),
                    'headline', core.fn_ui_num(v_n),
                    'headline_note', core.fn_ui_tpl('finance.recurring_group.headline_note', '{}'::jsonb),
                    'groups', jsonb_build_array(jsonb_build_object('rows', v_rows)),
                    'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(current_date)))),
                'caption', jsonb_build_object('key', 'finance.recurring_group.caption', 'params', jsonb_build_object('n', core.fn_ui_num(v_n))))),
        'options', jsonb_build_array(
            jsonb_build_object('key', 'all', 'label_key', 'finance.recurring_group.btn_all', 'label_params', jsonb_build_object('n', core.fn_ui_num(v_n))),
            jsonb_build_object('key', 'each', 'label_key', 'finance.recurring_group.btn_each'),
            jsonb_build_object('key', 'none', 'label_key', 'finance.recurring_group.btn_none')),
        'payload', jsonb_build_object('items', v_items, 'label', format('recurring suggestions: %s', v_n))));
    IF (v_res->>'ok')::boolean IS NOT TRUE THEN
        RETURN jsonb_build_object('ok', true, 'queued', false, 'queue', v_q, 'reason', v_res->>'reason');
    END IF;
    -- nicht gestempelt: solange die Frage wartet oder offen ist, haelt die Queue die Zeilen zurueck (core.fn_chat_prompt_items);
    -- wird sie ueberholt, ohne dass jemand tippt, kommen die Vorschlaege beim naechsten Aufruf wieder. Nur die Ablehnungen der Queue.
    PERFORM finance.fn_record_recurring_suggestions_sent(jsonb_build_object('chat_id', v_chat, 'sent', '[]'::jsonb,
                'rejected', COALESCE(v_q->'rejected', '[]'::jsonb)));
    RETURN jsonb_build_object('ok', true, 'queued', true, 'prompt_id', (v_res->>'prompt_id')::bigint, 'count', v_n,
        'more', COALESCE((v_q->>'more')::int, 0),
        'open_count', COALESCE((v_q->>'open_count')::int, 0) - jsonb_array_length(COALESCE(v_q->'rejected', '[]'::jsonb)));
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_recurring_group(p jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    v_key   text := p->>'key';
    v_lang  text := p->>'lang';
    v_chat  text := p->>'chat_id';
    v_items jsonb := COALESCE(p->'prompt'->'payload'->'items', '[]'::jsonb);
    it      jsonb;
    v_r     jsonb;
    v_ok    int := 0;
    v_fail  int := 0;
    v_notes text[] := ARRAY[]::text[];
    v_own   text[] := ARRAY[]::text[];
    v_reply jsonb := '[]'::jsonb;
    v_o     jsonb;
    l       text;
BEGIN
    IF v_key NOT IN ('all', 'each', 'none') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option');
    END IF;
    FOR it IN SELECT e FROM jsonb_array_elements(v_items) e LOOP
        IF v_key = 'each' THEN
            -- nur noch offene Zeilen; Knoepfe wie die Einzel-Nachricht der Queue
            CONTINUE WHEN NOT EXISTS (SELECT 1 FROM finance.import_staging s WHERE s.id = (it->>'id')::int AND s.status = 'staged');
            v_o := finance.fn_recurring_suggestion_offer((it->>'id')::int,
                       finance.fn_recurring_suggestion_measure((SELECT s.payload FROM finance.import_staging s WHERE s.id = (it->>'id')::int)), v_lang);
            CONTINUE WHEN v_o IS NULL;
            v_reply := v_reply || jsonb_build_array(jsonb_build_object('text', v_o->>'message',
                'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object('text', v_o->>'btn_accept', 'data', v_o->>'data_ok'),
                                                               jsonb_build_object('text', v_o->>'btn_decline', 'data', v_o->>'data_no')))));
            CONTINUE;
        END IF;
        v_r := finance.fn_handle_recurring_suggestion_cb(jsonb_build_object('chat_type', 'private', 'chat_id', v_chat,
                   'data', format('rsug:%s:%s:%s', CASE WHEN v_key = 'all' THEN 'ok' ELSE 'no' END, it->>'id', it->>'version')));
        IF (v_r->>'ok')::boolean THEN
            v_ok := v_ok + 1;
            -- Hinweis-Zeilen der Anlage (Cashflow-Warnung, Event-Folds) = alles nach der ersten Zeile; ohne Doppel
            FOREACH l IN ARRAY (string_to_array(COALESCE(v_r->'edit'->>'append', ''), E'\n'))[2:] LOOP
                IF btrim(l) <> '' AND NOT (l = ANY (v_notes)) THEN v_notes := v_notes || l; END IF;
            END LOOP;
            IF NULLIF(v_r->>'owner_notice', '') IS NOT NULL THEN v_own := v_own || (v_r->>'owner_notice'); END IF;
        ELSE
            v_fail := v_fail + 1;
        END IF;
    END LOOP;
    IF v_key = 'each' THEN
        IF jsonb_array_length(v_reply) = 0 THEN
            RETURN jsonb_build_object('ok', true, 'then', 'none', 'append', core.fn_ui_text('finance.recurring_group.already_decided', v_lang));
        END IF;
        PERFORM finance.fn_record_recurring_suggestions_sent(jsonb_build_object('chat_id', v_chat, 'rejected', '[]'::jsonb,
                    'sent', (SELECT jsonb_agg(jsonb_build_object('id', s.id, 'version', s.version)) FROM finance.import_staging s
                              WHERE s.status = 'staged' AND s.id IN (SELECT (e->>'id')::int FROM jsonb_array_elements(v_items) e))));
        RETURN jsonb_build_object('ok', true, 'then', 'none',
            'append', core.fn_ui_text('finance.recurring_group.btn_each_done', v_lang), 'reply', v_reply);
    ELSIF v_key = 'none' THEN
        RETURN jsonb_build_object('ok', true, 'then', 'none',
            'append', core.fn_ui_text('finance.recurring_group.btn_none_done', v_lang));
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'then', 'none',
        'append', core.fn_ui_text(CASE WHEN v_fail = 0 THEN 'finance.recurring_group.result_all' ELSE 'finance.recurring_group.result_partial' END,
                      v_lang, jsonb_build_object('n', core.fn_ui_num(v_ok), 'failed', core.fn_ui_num(v_fail))),
        'reply', CASE WHEN cardinality(v_notes) > 0 THEN jsonb_build_array(jsonb_build_object('text', array_to_string(v_notes, E'\n'))) END,
        'owner_notice', CASE WHEN cardinality(v_own) > 0 THEN array_to_string(v_own, E'\n') END));
END;
$$;
