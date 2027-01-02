-- ============================================================
-- fn_balance_order_card (READ, STABLE) -- Karten-Spezifikation und Knoepfe der Frage zum Dauerauftrag zum Ausgleich (Prompt-Art balance_order)
--   Bild nach Vorlage notice; die Text-Fassung nennt dieselben Angaben, auch den gelben Streifen (Zeilenart warning). Abschalten nur an der Text-Fassung.
--   Eingabe p_payload {item (finance.fn_balance_order_item), view?, not_source?}, p_footer (Katalog-Key der Fusszeile der Text-Fassung | NULL).
--     view order (Vorgabe)  Vorher/Nachher bzw. Betrag, Gilt ab, Wann; blauer Streifen: Geaendert wird bei der Bank. Gelb: So viel fehlt danach auf der Quelle.
--     view calc             „So gerechnet“: die Zeilen aus fn_balance_order_need, aus denen der Betrag stammt (calc_on), darunter, was ohne diesen Auftrag schon ankommt.
--     view accounts         Kontowahl, auch immer, solange keine Quelle feststeht: hoechstens balance_order_max_accounts Konten ausser not_source, zwei je Reihe.
--   Liegt calc_on nach on_date, nennt der Satz weder Summe noch Datum fuer die Zeit bis dahin: Jahreszahlungen zaehlen anteilig und der geschaetzte Alltag gar nicht, beides waere
--   oft falsch. Wie viel wann fehlt, rechnet „Geld wird knapp“.
--   Rueckgabe {card, options}; Schluessel yes, no, calc, other, src_<konto>.
--   Familie: fn_balance_order_words(item) (READ) = Textbausteine {out „Vom Haushaltskonto“, on, onto, src „Vom Girokonto“, where „bei Lindenbank“}. Der deutsche
--   Artikel geht nur bei Namen auf „konto“, sonst steht „Konto“ davor; Banken stehen ohne Artikel.
--   Tests: tests/db/finance/test_fn_balance_order_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_balance_order_words(p_item jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_to   jsonb := jsonb_build_object('account', finance.fn_card_account((p_item->>'account_id')::int)->'name');
    v_src  jsonb := finance.fn_card_account((p_item->>'source_account_id')::int);
    v_from jsonb := jsonb_build_object('account', v_src->'name');
    v_k    boolean := v_to->>'account' ~* '^\S*konto$';
    v_sk   boolean := v_from->>'account' ~* '^\S*konto$';
BEGIN
    RETURN jsonb_build_object(
        'out',   core.fn_ui_tpl(CASE WHEN v_k THEN 'finance.balance_order.out_konto' ELSE 'finance.balance_order.out_account' END, v_to),
        'on',    core.fn_ui_tpl(CASE WHEN v_k THEN 'finance.balance_order.on_konto' ELSE 'finance.balance_order.on_account' END, v_to),
        'onto',  core.fn_ui_tpl(CASE WHEN v_k THEN 'finance.balance_order.onto_konto' ELSE 'finance.balance_order.onto_account' END, v_to),
        'src',   core.fn_ui_tpl(CASE WHEN v_sk THEN 'finance.balance_order.out_konto' ELSE 'finance.balance_order.out_account' END, v_from),
        'where', CASE WHEN v_src ? 'detail' THEN core.fn_ui_tpl('finance.balance_order.where_bank', jsonb_build_object('bank', v_src->'detail'))
                      ELSE core.fn_ui_tpl('finance.balance_order.where_unknown', v_from) END);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_words(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_balance_order_card(p_payload jsonb, p_footer text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i        jsonb   := p_payload->'item';
    v_new    boolean := p_payload->'item'->>'direction' = 'new';
    v_view   text    := CASE WHEN p_payload->'item'->>'source_account_id' IS NULL THEN 'accounts' ELSE COALESCE(p_payload->>'view', 'order') END;
    v_cur    text    := p_payload->'item'->>'currency';
    v_to     jsonb   := finance.fn_card_account((p_payload->'item'->>'account_id')::int);
    v_from   jsonb   := finance.fn_card_account((p_payload->'item'->>'source_account_id')::int);
    w        jsonb   := finance.fn_balance_order_words(p_payload->'item');
    v_amount jsonb   := core.fn_ui_money((p_payload->'item'->>'new_amount')::numeric, v_cur);
    v_old    jsonb   := core.fn_ui_money((p_payload->'item'->>'old_amount')::numeric, v_cur);
    v_left   numeric := (p_payload->'item'->>'buffer_now')::numeric;
    v_buffer jsonb   := core.fn_ui_money(core.fn_config_require('finance', 'finance', 'balance_order_buffer')::numeric, v_cur);
    v_start  jsonb   := core.fn_ui_day((p_payload->'item'->>'on_date')::date);
    v_when   jsonb   := finance.fn_card_month_day((p_payload->'item'->>'day')::int);
    v_soon   boolean := p_payload->'item'->>'calc_on' <> p_payload->'item'->>'on_date';   -- der Bedarf sinkt gleich wieder
    v_need   jsonb;
    v_have   numeric;
    v_in     jsonb;
    v_vals   jsonb;
    v_title  text;
    v_reason text;
    v_ask    text;
    v_say    jsonb;     -- der Satz unter dem Bild, zugleich der Text der Text-Fassung
    v_warn   jsonb;
    v_lines  jsonb;
    v_data   jsonb;
    v_opts   jsonb;
    v_yes_no jsonb;
    v_max    int     := core.fn_config_require('finance', 'finance', 'balance_order_max_accounts')::int;
BEGIN
    v_vals := w || jsonb_build_object('outflow', core.fn_ui_money((i->>'outflow')::numeric, v_cur), 'inflow', core.fn_ui_money((i->>'inflow')::numeric, v_cur),
        'gap', core.fn_ui_money(-v_left, v_cur), 'left', core.fn_ui_money(v_left, v_cur), 'buffer', v_buffer, 'amount', v_amount);
    v_yes_no := jsonb_build_array(jsonb_build_object('key', 'yes', 'label_key', 'finance.balance_order.btn_yes', 'row', 1),
        jsonb_build_object('key', 'no', 'label_key', CASE WHEN v_new THEN 'finance.balance_order.btn_none' ELSE 'finance.balance_order.btn_keep' END, 'row', 1));

    IF v_view = 'calc' THEN
        v_need := finance.fn_balance_order_need((i->>'account_id')::int, (i->>'calc_on')::date, core.fn_today(), CASE WHEN i->>'direction' = 'down' THEN core.fn_today() END);
        v_in := (SELECT COALESCE(jsonb_agg(e ORDER BY (e->>'monthly')::numeric DESC, o), '[]'::jsonb)
                   FROM jsonb_array_elements((v_need->'incomes') || (v_need->'orders')) WITH ORDINALITY x(e, o) WHERE e->'head_id' IS DISTINCT FROM i->'order_head_id');
        v_have := (SELECT COALESCE(sum((e->>'monthly')::numeric), 0) FROM jsonb_array_elements(v_in) e);
        v_title := CASE WHEN v_soon THEN 'finance.balance_order.title_calc_from' ELSE 'finance.balance_order.title_calc' END;
        v_reason := CASE WHEN v_have >= (v_need->>'outflow')::numeric THEN 'finance.balance_order.calc_covered'
                         WHEN v_have > 0 THEN 'finance.balance_order.calc_rest' ELSE 'finance.balance_order.calc_all' END;
        v_ask := CASE WHEN v_new THEN 'finance.balance_order.calc_ask_setup' ELSE 'finance.balance_order.calc_ask_change' END;
        v_vals := v_vals || jsonb_build_object('outflow', core.fn_ui_money((v_need->>'outflow')::numeric, v_cur), 'have', core.fn_ui_money(v_have, v_cur), 'left', core.fn_ui_money(v_have - (v_need->>'outflow')::numeric, v_cur),
            'step', core.fn_ui_money(core.fn_config_require('finance', 'finance', 'balance_order_step')::numeric, v_cur) || '{"trim": true}'::jsonb);
    ELSE
        v_title := CASE i->>'direction' WHEN 'new' THEN 'finance.balance_order.title_missing' WHEN 'down' THEN 'finance.balance_order.title_high'
                        ELSE CASE WHEN v_left < 0 THEN 'finance.balance_order.title_short' ELSE 'finance.balance_order.title_tight' END END;
        v_reason := CASE i->>'direction'
            WHEN 'new'  THEN CASE WHEN v_soon THEN 'finance.balance_order.reason_missing_soon' WHEN v_left < 0 THEN 'finance.balance_order.reason_missing' ELSE 'finance.balance_order.reason_missing_tight' END
            WHEN 'down' THEN CASE WHEN jsonb_typeof(i->'cause') = 'object' THEN 'finance.balance_order.reason_high_cause' ELSE 'finance.balance_order.reason_high' END
            ELSE CASE WHEN v_soon THEN CASE WHEN v_left < 0 THEN 'finance.balance_order.reason_short_soon' ELSE 'finance.balance_order.reason_tight_soon' END
                      WHEN v_left < 0 THEN 'finance.balance_order.reason_short' ELSE 'finance.balance_order.reason_tight' END END;
        IF jsonb_typeof(i->'cause') = 'object' THEN
            v_vals := v_vals || jsonb_build_object('name', i->'cause'->'name', 'amount', core.fn_ui_money((i->'cause'->>'monthly')::numeric, v_cur),
                'month', core.fn_ui_tpl((ARRAY['core.fmt.month_1', 'core.fmt.month_2', 'core.fmt.month_3', 'core.fmt.month_4', 'core.fmt.month_5', 'core.fmt.month_6',
                    'core.fmt.month_7', 'core.fmt.month_8', 'core.fmt.month_9', 'core.fmt.month_10', 'core.fmt.month_11', 'core.fmt.month_12'])[extract(month FROM (i->'cause'->>'from')::date)::int]));
        END IF;
        v_ask := CASE WHEN v_view = 'accounts' THEN 'finance.balance_order.ask_account'
                      WHEN v_soon THEN CASE WHEN v_new THEN 'finance.balance_order.calc_ask_setup' ELSE 'finance.balance_order.calc_ask_change' END
                      WHEN v_new THEN 'finance.balance_order.ask_setup' ELSE 'finance.balance_order.ask_change' END;
    END IF;
    v_say := jsonb_build_object('key', 'finance.balance_order.ask', 'params', jsonb_build_object('reason', core.fn_ui_tpl(v_reason, v_vals), 'ask', core.fn_ui_tpl(v_ask, w)));

    IF v_view = 'calc' THEN
        v_lines := (SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', 'row', 'key', 'finance.balance_order.line_row', 'params', jsonb_build_object(
                        'name', CASE WHEN e->>'kind' = 'everyday' THEN core.fn_ui_tpl('finance.balance_order.everyday') ELSE e->'name' END,
                        'month', core.fn_ui_money((e->>'monthly')::numeric, v_cur), 'year', core.fn_ui_money((e->>'yearly')::numeric, v_cur))) ORDER BY o), '[]'::jsonb)
                      FROM jsonb_array_elements(v_need->'rows') WITH ORDINALITY x(e, o))
            || jsonb_build_array(jsonb_build_object('kind', 'row', 'key', 'finance.balance_order.line_total', 'params', jsonb_build_object('amount', v_vals->'outflow')))
            || CASE WHEN v_in = '[]'::jsonb THEN v_in ELSE jsonb_build_array('{"kind": "row", "key": "finance.balance_order.line_income"}'::jsonb)
                || (SELECT jsonb_agg(jsonb_build_object('kind', 'row', 'key', 'finance.balance_order.line_row', 'params', jsonb_build_object('name', e->'name',
                        'month', core.fn_ui_money((e->>'monthly')::numeric, v_cur), 'year', core.fn_ui_money((e->>'yearly')::numeric, v_cur))) ORDER BY o)
                      FROM jsonb_array_elements(v_in) WITH ORDINALITY x(e, o)) END
            || jsonb_build_array('{"kind": "text"}'::jsonb || v_say);
        v_data := jsonb_build_object('accounts', jsonb_build_array(v_to),
            'total', jsonb_build_object('value', v_vals->'outflow', 'note', core.fn_ui_tpl('finance.balance_order.total')),
            'body', (SELECT COALESCE(jsonb_agg(jsonb_build_object('row', jsonb_build_object(
                         'symbol', CASE WHEN e->>'kind' = 'everyday' THEN '🛒' ELSE finance.fn_recurring_symbol((e->>'head_id')::int) END,
                         'name', CASE WHEN e->>'kind' = 'everyday' THEN core.fn_ui_tpl('finance.balance_order.everyday') ELSE e->'name' END,
                         'value', core.fn_ui_money((e->>'monthly')::numeric, v_cur),
                         'note', core.fn_ui_tpl('finance.balance_order.per_year', jsonb_build_object('amount', core.fn_ui_money((e->>'yearly')::numeric, v_cur))))) ORDER BY o), '[]'::jsonb)
                       FROM jsonb_array_elements(v_need->'rows') WITH ORDINALITY x(e, o))
                || CASE WHEN v_in = '[]'::jsonb THEN v_in ELSE jsonb_build_array(jsonb_build_object('section', jsonb_build_object('label', core.fn_ui_tpl('finance.balance_order.section_income'))))
                    || (SELECT jsonb_agg(jsonb_build_object('row', jsonb_build_object('symbol', finance.fn_list_symbol('recurring', 'income'), 'name', e->'name',
                            'value', core.fn_ui_money((e->>'monthly')::numeric, v_cur),
                            'note', core.fn_ui_tpl('finance.balance_order.per_year', jsonb_build_object('amount', core.fn_ui_money((e->>'yearly')::numeric, v_cur))))) ORDER BY o)
                          FROM jsonb_array_elements(v_in) WITH ORDINALITY x(e, o)) END);
        v_opts := v_yes_no;
    ELSE
        v_lines := jsonb_build_array('{"kind": "text"}'::jsonb || v_say)
            || CASE WHEN v_view = 'accounts' THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('kind', 'row',
                   'key', CASE WHEN v_from ? 'detail' THEN 'finance.card.line_from_bank' ELSE 'finance.card.line_from' END,
                   'params', jsonb_build_object('account', v_from->'name', 'bank', v_from->'detail'))) END
            || jsonb_build_array(
                jsonb_build_object('kind', 'row', 'key', CASE WHEN v_to ? 'detail' THEN 'finance.card.line_to_bank' ELSE 'finance.card.line_to' END,
                    'params', jsonb_build_object('account', v_to->'name', 'bank', v_to->'detail')),
                CASE WHEN v_new THEN jsonb_build_object('kind', 'row', 'key', 'finance.card.line_amount', 'params', jsonb_build_object('amount', v_amount))
                     ELSE jsonb_build_object('kind', 'row', 'key', 'finance.card.line_amount_change', 'params', jsonb_build_object('before', v_old, 'after', v_amount)) END,
                jsonb_build_object('kind', 'row', 'key', 'finance.card.line_effective', 'params', jsonb_build_object('date', v_start)),
                jsonb_build_object('kind', 'row', 'key', 'finance.card.line_when', 'params', jsonb_build_object('when', v_when)));
        v_data := jsonb_build_object(
            'accounts', CASE WHEN v_view = 'accounts' THEN '[]'::jsonb
                             ELSE jsonb_build_array(v_from || jsonb_build_object('name', core.fn_ui_tpl('finance.card.from_account', jsonb_build_object('account', v_from->'name')))) END
                || jsonb_build_array(v_to || jsonb_build_object('name', core.fn_ui_tpl('finance.card.to_account', jsonb_build_object('account', v_to->'name')))),
            'body', jsonb_build_array(
                CASE WHEN v_new THEN jsonb_build_object('single', jsonb_build_object('label', core.fn_ui_tpl('finance.card.amount'), 'value', v_amount))
                     ELSE finance.fn_card_change(v_old, v_amount) END,
                jsonb_build_object('fact', jsonb_build_object('name', core.fn_ui_tpl('finance.label.effective_from'), 'value', v_start)),
                jsonb_build_object('fact', jsonb_build_object('name', core.fn_ui_tpl('finance.card.when'), 'value', v_when))));
        IF v_view = 'accounts' THEN
            v_opts := (SELECT COALESCE(jsonb_agg(jsonb_build_object('key', 'src_' || q.id, 'label', q.name, 'row', (q.n + 1) / 2) ORDER BY q.n), '[]'::jsonb)
                         || jsonb_build_array((v_yes_no->1) || jsonb_build_object('row', (count(*) + 1) / 2 + 1))
                         FROM (SELECT (s->>'account_id')::int AS id, finance.fn_card_account((s->>'account_id')::int)->>'name' AS name, row_number() OVER (ORDER BY o) AS n
                                 FROM jsonb_array_elements(i->'sources') WITH ORDINALITY x(s, o) WHERE s->'account_id' IS DISTINCT FROM p_payload->'not_source') q WHERE q.n <= v_max);
        ELSE
            v_data := v_data || jsonb_build_object('hint', core.fn_ui_tpl(CASE WHEN v_new THEN 'finance.balance_order.hint_setup' ELSE 'finance.balance_order.hint_change' END, w));
            IF (i->>'source_short')::numeric > 0 THEN
                v_warn := jsonb_build_object('out', w->'src', 'amount', core.fn_ui_money((i->>'source_short')::numeric, v_cur));
                v_data := v_data || jsonb_build_object('warn', core.fn_ui_tpl('finance.balance_order.warn', v_warn));
                v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'warning', 'key', 'finance.balance_order.warn', 'params', v_warn));
            END IF;
            v_opts := v_yes_no
                || CASE WHEN v_new AND jsonb_array_length(i->'sources') > 1 THEN '[{"key": "other", "label_key": "finance.balance_order.btn_other", "row": 2}]'::jsonb ELSE '[]'::jsonb END
                || '[{"key": "calc", "label_key": "finance.balance_order.btn_calc", "row": 2}]'::jsonb;
        END IF;
    END IF;

    RETURN jsonb_build_object('options', v_opts,
        'card', jsonb_build_object(
            'lines', v_lines || CASE WHEN NULLIF(p_footer, '') IS NOT NULL THEN jsonb_build_array(jsonb_build_object('kind', 'hint', 'key', p_footer)) ELSE '[]'::jsonb END,
            'extra_buttons', jsonb_build_array(jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'cron_off:remind_balance_order', 'text_only', true)),
            'picture', jsonb_build_object('template', 'notice', 'caption', v_say,
                'data', v_data || jsonb_build_object('title', core.fn_ui_tpl(v_title, jsonb_build_object('day', core.fn_ui_day((i->>'calc_on')::date))),
                    'stamp', core.fn_ui_tpl('core.list.stamp', jsonb_build_object('date', core.fn_ui_date(core.fn_today())))))));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_balance_order_card(jsonb, text) FROM public;
