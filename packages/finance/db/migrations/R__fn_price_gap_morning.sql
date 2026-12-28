-- ============================================================
-- fn_price_gap_morning (WRITE, VOLATILE) -- fehlende Kurse fuer die Morgen-Nachricht (finance.fn_morning_due), nur Owner, Schalter remind_missing_prices
--   Hoechstens eine Sache zu Wertpapieren (faellt der Kursdienst aus: price_feed, sonst die erste noch nicht gemeldete Luecke aus
--   finance.fn_price_gaps) und eine zu Wechselkursen (fx_feed, finance.fn_fx_feed_gap).
--   Merker 'finance:prices' (Key <position> | feed_down) und 'finance:fx' (feed_down); besteht die Sache weiter, wieder nach
--   general.morning_note_quiet_days Tagen. Behobenes verliert seinen Merker sofort: eine neue Luecke meldet sich am naechsten Morgen.
--   p: {person_id, chat_id, role}. RUECKGABE: [{key 'price_gap:<position>' | 'price_feed' | 'fx_feed', latches}].
--   Familie: fn_price_gap_items(p jsonb {role, news, reply_for}, p_lang) (READ, STABLE) = die Eintraege dazu fuer finance.fn_open_items_news. Eine Luecke
--     mit ISIN oder ohne traegt run {service, args}: der Tipp startet die Suche (agent.finance.sub_search_price). Ein alter Kurs von Hand und ein
--     fehlender Split brauchen keine Suche, der Tipp sagt, was zu schreiben ist.
--   INVOKER unter der Host-Credential. Tests: tests/db/finance/test_fn_price_gap_morning.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_price_gap_morning(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_src  CONSTANT text := 'finance:prices';
    c_fx   CONSTANT text := 'finance:fx';
    v_since timestamptz;
    v_out  jsonb := '[]'::jsonb;
    v_all  jsonb;
    v_keys text[];
    v_key  text;
BEGIN
    IF p->>'role' IS DISTINCT FROM 'owner' OR NOT core.fn_reminder_allowed('remind_missing_prices', p->>'person_id') THEN RETURN v_out; END IF;
    v_since := (core.fn_today() - core.fn_config_require('core', 'general', 'morning_note_quiet_days')::int + 1)::timestamptz;
    PERFORM core.fn_notify_forget_before(c_src, v_since);
    PERFORM core.fn_notify_forget_before(c_fx, v_since);

    v_all := finance.fn_price_gaps();
    v_keys := CASE WHEN (v_all->>'feed_down')::boolean THEN ARRAY['feed_down'] ELSE '{}'::text[] END
           || ARRAY(SELECT g->>'holding_id' FROM jsonb_array_elements(v_all->'gaps') WITH ORDINALITY x(g, o) ORDER BY o);
    PERFORM core.fn_notify_resolve(c_src, s.key) FROM core.notification_state s WHERE s.source = c_src AND s.state = 'fired' AND s.key <> ALL (v_keys);
    FOREACH v_key IN ARRAY v_keys LOOP
        IF core.fn_morning_reserve(c_src, v_key) THEN
            v_out := v_out || jsonb_build_array(jsonb_build_object('key', CASE WHEN v_key = 'feed_down' THEN 'price_feed' ELSE 'price_gap:' || v_key END,
                'latches', jsonb_build_array(jsonb_build_object('source', c_src, 'key', v_key))));
            EXIT;
        END IF;
        EXIT WHEN v_key = 'feed_down';   -- der Dienst ist aus: eine Suche je Position fiele ebenso aus
    END LOOP;

    IF NOT (finance.fn_fx_feed_gap()->>'feed_down')::boolean THEN
        PERFORM core.fn_notify_resolve(c_fx, 'feed_down');
    ELSIF core.fn_morning_reserve(c_fx, 'feed_down') THEN
        v_out := v_out || jsonb_build_array(jsonb_build_object('key', 'fx_feed', 'latches', jsonb_build_array(jsonb_build_object('source', c_fx, 'key', 'feed_down'))));
    END IF;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_gap_morning(jsonb) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_price_gap_items(p jsonb, p_lang text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_out  jsonb := '[]'::jsonb;
    v_all  jsonb;
    v_fx   jsonb;
    v_base jsonb := '{"state": "warn", "icon": "info", "emoji": "📉"}'::jsonb;
    v_key  text;
    v_it   jsonb;
    v_vals jsonb;
    v_say  text;
    g      jsonb;
    s      jsonb;
BEGIN
    IF p->>'role' IS DISTINCT FROM 'owner' OR NOT p->'news' @? '$[*] ? (@ starts with "price_gap:" || @ == "price_feed" || @ == "fx_feed")'
       OR NOT core.fn_reminder_allowed('remind_missing_prices', p->>'person_id') THEN RETURN v_out; END IF;
    v_all := finance.fn_price_gaps();
    IF p->'news' ? 'price_feed' AND (v_all->>'feed_down')::boolean THEN
        v_vals := jsonb_build_object('date', core.fn_ui_date((v_all->>'stale_since')::date));
        v_out := v_out || jsonb_build_array(v_base || jsonb_build_object('key', 'price_feed', 'name', core.fn_ui_tpl('finance.open.price_feed_name'),
            'text', core.fn_ui_tpl('finance.open.price_feed', v_vals), 'button', core.fn_ui_tpl('finance.open.btn_price_feed'))
            || CASE WHEN p->>'reply_for' = 'price_feed' THEN jsonb_build_object('reply', jsonb_build_object('text', core.fn_ui_text('finance.dialog.price_feed_down', p_lang, v_vals)))
                    ELSE '{}'::jsonb END);
    END IF;
    IF p->'news' ? 'fx_feed' THEN
        v_fx := finance.fn_fx_feed_gap();
        IF (v_fx->>'feed_down')::boolean THEN
            v_say := CASE WHEN (v_fx->>'never')::boolean THEN '_never' ELSE '' END;
            v_vals := CASE WHEN (v_fx->>'never')::boolean THEN '{}'::jsonb ELSE jsonb_build_object('date', core.fn_ui_date((v_fx->>'stale_since')::date)) END;
            v_out := v_out || jsonb_build_array(v_base || jsonb_build_object('key', 'fx_feed', 'emoji', '💱', 'name', core.fn_ui_tpl('finance.open.fx_feed_name'),
                'text', core.fn_ui_tpl('finance.open.fx_feed' || v_say, v_vals), 'button', core.fn_ui_tpl('finance.open.btn_fx_feed'))
                || CASE WHEN p->>'reply_for' = 'fx_feed' THEN jsonb_build_object('reply', jsonb_build_object('text', core.fn_ui_text('finance.dialog.fx_feed_down' || v_say, p_lang, v_vals)))
                        ELSE '{}'::jsonb END);
        END IF;
    END IF;
    FOR g IN SELECT e FROM jsonb_array_elements(v_all->'gaps') WITH ORDINALITY x(e, o) ORDER BY o LOOP
        v_key := 'price_gap:' || (g->>'holding_id');
        CONTINUE WHEN NOT p->'news' ? v_key;
        s := NULLIF(g->'split_missing', 'null'::jsonb);
        v_vals := jsonb_build_object('name', g->>'name', 'account', g->>'account_label')
            || CASE WHEN g->>'price_as_of' IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('date', core.fn_ui_date((g->>'price_as_of')::date)) END;
        IF s IS NOT NULL THEN
            v_say := CASE WHEN s->>'isin_new' IS NULL THEN 'finance.dialog.price_gap_split_missing' WHEN s->>'kind' = 'split' THEN 'finance.dialog.price_gap_split_isin_missing'
                          ELSE 'finance.dialog.price_gap_exchange_missing' END;
            v_vals := v_vals || jsonb_build_object('depot', s->>'depot', 'isin', s->>'isin_new', 'date', core.fn_ui_date((s->>'date')::date),
                'new', jsonb_build_object('kind', 'number', 'value', s->'ratio_new', 'digits', -1), 'old', jsonb_build_object('kind', 'number', 'value', s->'ratio_old', 'digits', -1));
            v_it := jsonb_build_object('text', core.fn_ui_tpl('finance.open.price_gap_split'), 'button', core.fn_ui_tpl('finance.open.btn_price_split'));
        ELSIF (g->>'manual')::boolean THEN
            v_say := 'finance.dialog.price_gap_stale_manual';
            v_vals := v_vals || jsonb_build_object('days', (g->>'age_days')::int);
            v_it := jsonb_build_object('text', core.fn_ui_tpl('finance.open.price_gap_manual', jsonb_build_object('days', (g->>'age_days')::int)),
                'button', core.fn_ui_tpl('finance.open.btn_price_manual'));
        ELSE
            v_say := 'finance.price_search.running';
            v_it := jsonb_build_object('text', CASE WHEN v_vals ? 'date' THEN core.fn_ui_tpl('finance.open.price_gap_stale', jsonb_build_object('date', v_vals->'date'))
                                                   ELSE core.fn_ui_tpl('finance.open.price_gap_missing') END,
                'button', core.fn_ui_tpl('finance.open.btn_price_search'),
                'run', jsonb_build_object('service', 'finance:search_price', 'args', jsonb_build_object('holding_id', g->>'holding_id', 'step', 'search')));
        END IF;
        v_out := v_out || jsonb_build_array(v_base || v_it || jsonb_build_object('key', v_key, 'name', g->>'name')
            || CASE WHEN p->>'reply_for' = v_key THEN jsonb_build_object('reply', jsonb_build_object('text', core.fn_ui_text(v_say, p_lang, v_vals))) ELSE '{}'::jsonb END);
    END LOOP;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_gap_items(jsonb, text) FROM public;
