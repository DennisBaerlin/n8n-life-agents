-- ============================================================
-- core.fn_open_items_message(p_chat, p_from, p_seen) (READ) — die Chat-Antwort auf „Was ist offen?“
--   Dieselben Hinweise wie oben auf der Startseite der App (core.fn_app_nav, Feld open), in derselben Reihenfolge, je drei; der
--   Rest steht hinter dem Knopf open:more:<n>:<kurzzeichen>. Sachen mit eigenem Eintrag (core.fn_open_items) bekommen einen Knopf open:<key>;
--   ein Hinweis eines Bildschirms (Zahlen) steht ohne Knopf da, dafuer verweist ein Satz auf die Uebersicht.
--   p_from = wie viele schon gezeigt sind (0 = erste Nachricht), p_seen = deren Kurzzeichen (core.fn_open_items_seen); passt es nicht
--   mehr, kommt die Liste von vorn. Gleich beschriftete Knoepfe tragen zusaetzlich den Namen ihrer Sache.
--   RUECKGABE: {chat_id, text, parts:[{t, b?}], buttons:[[{text, data}]…]} = ein Eintrag fuer core.sub_send_messages (parts = derselbe
--     Text in Stuecken, b = fett) | NULL (Chat nicht aufloesbar). Texte in der Sprache der Person. Nichts offen -> ein Satz; konnte
--     eine Quelle nicht gelesen werden, sagt die Nachricht das, statt „nichts“ zu behaupten.
--   INVOKER unter der Host-Credential. Tests: tests/db/core/test_fn_open_items.sql
-- ============================================================
-- Kurzzeichen der ersten p_n Sachen (8 Zeichen): steht im Knopf „weitere anzeigen“, damit er merkt, ob die Liste davor noch dieselbe ist
CREATE OR REPLACE FUNCTION core.fn_open_items_seen(p_open jsonb, p_n int)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT left(md5(COALESCE(string_agg(COALESCE(x.e->>'key', (x.e->'target')::text || (x.e->'text'->>'value')), '|' ORDER BY x.o), '')), 8)
      FROM jsonb_array_elements(p_open) WITH ORDINALITY x(e, o) WHERE x.o <= p_n;
$$;
REVOKE ALL ON FUNCTION core.fn_open_items_seen(jsonb, int) FROM public;

CREATE OR REPLACE FUNCTION core.fn_open_items_message(p_chat text, p_from int DEFAULT 0, p_seen text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_page  CONSTANT int := 3;
    v_pid   text := core.fn_chat_person(p_chat)->>'person_id';
    v_lang  text;
    v_nav   jsonb;
    v_open  jsonb;
    v_n     int;
    v_from  int := GREATEST(COALESCE(p_from, 0), 0);
    v_parts jsonb := '[]'::jsonb;
    v_btns  jsonb := '[]'::jsonb;
    v_app   boolean := false;
    v_page  jsonb;
    v_label text;
    e       jsonb;
BEGIN
    IF v_pid IS NULL OR core.fn_is_free_sql_session() THEN
        RETURN NULL;
    END IF;
    v_lang := agent.fn_person_lang(v_pid)->>'lang';
    v_nav  := core.fn_app_nav(v_pid);
    v_open := v_nav->'open';
    v_n    := jsonb_array_length(v_open);
    -- seit der Liste erledigt oder dazugekommen: von vorn, sonst uebersprange die Position eine Sache
    IF v_from >= v_n OR (p_seen IS NOT NULL AND p_seen <> core.fn_open_items_seen(v_open, v_from)) THEN
        v_from := 0;
    END IF;
    IF v_n = 0 THEN
        v_parts := jsonb_build_array(jsonb_build_object('t', core.fn_ui_text(
            CASE WHEN (v_nav->>'failed')::boolean THEN 'core.open.incomplete' ELSE 'core.open.nothing' END, v_lang)));
    ELSE
        v_parts := jsonb_build_array(jsonb_build_object('b', true, 't', CASE
            WHEN v_from > 0 THEN core.fn_ui_text('core.open.head_more', v_lang)
            WHEN v_n = 1 THEN core.fn_ui_text('core.open.head_one', v_lang)
            WHEN v_n = 2 THEN core.fn_ui_text('core.open.head_two', v_lang)
            WHEN v_n = 3 THEN core.fn_ui_text('core.open.head_three', v_lang)
            ELSE core.fn_ui_text('core.open.head_many', v_lang, jsonb_build_object('n', v_n)) END));
        SELECT jsonb_agg(x.e ORDER BY x.o) INTO v_page FROM jsonb_array_elements(v_open) WITH ORDINALITY x(e, o)
         WHERE x.o > v_from AND x.o <= v_from + c_page;
        FOR e IN SELECT x.e FROM jsonb_array_elements(v_page) WITH ORDINALITY x(e, o) ORDER BY x.o LOOP
            v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', E'\n\n' || COALESCE(e->>'emoji', '⚠️') || ' '));
            IF e ? 'key' THEN
                v_parts := v_parts || jsonb_build_array(
                    jsonb_build_object('b', true, 't', (core.fn_ui_render_values(e->'name', v_lang) #>> '{}') || ':'),
                    jsonb_build_object('t', ' ' || (core.fn_ui_render_values(e->'text', v_lang) #>> '{}')));
                v_label := core.fn_ui_render_values(e->'button', v_lang) #>> '{}';
                -- zwei gleiche Knoepfe (zwei Preise): dann mit dem Namen der Sache
                IF (SELECT count(*) FROM jsonb_array_elements(v_page) y WHERE core.fn_ui_render_values(y->'button', v_lang) #>> '{}' = v_label) > 1 THEN
                    v_label := v_label || ': ' || (core.fn_ui_render_values(e->'name', v_lang) #>> '{}');
                END IF;
                v_btns := v_btns || jsonb_build_array(jsonb_build_array(jsonb_build_object('text', v_label, 'data', 'open:' || (e->>'key'))));
            ELSE
                v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', core.fn_ui_render_values(e->'text', v_lang) #>> '{}'));
                v_app := true;
            END IF;
        END LOOP;
        IF v_app THEN
            v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', E'\n\n' || core.fn_ui_text('core.open.see_app', v_lang,
                jsonb_build_object('button', core.fn_ui_text('core.app.menu_button', v_lang)))));
        END IF;
        IF jsonb_array_length(v_btns) > 1 THEN
            v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', E'\n\n' || core.fn_ui_text('core.open.ask', v_lang)));
        END IF;
        IF v_n > v_from + c_page THEN
            v_btns := v_btns || jsonb_build_array(jsonb_build_array(jsonb_build_object(
                'text', CASE WHEN v_n - v_from - c_page = 1 THEN core.fn_ui_text('core.open.btn_more_one', v_lang)
                             ELSE core.fn_ui_text('core.open.btn_more', v_lang, jsonb_build_object('n', v_n - v_from - c_page)) END,
                'data', 'open:more:' || (v_from + c_page) || ':' || core.fn_open_items_seen(v_open, v_from + c_page))));
        ELSIF (v_nav->>'failed')::boolean THEN
            v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', E'\n\n' || core.fn_ui_text('core.open.incomplete', v_lang)));
        END IF;
    END IF;
    RETURN jsonb_build_object('chat_id', p_chat, 'parts', v_parts, 'buttons', v_btns,
        'text', (SELECT string_agg(x.p->>'t', '' ORDER BY x.o) FROM jsonb_array_elements(v_parts) WITH ORDINALITY x(p, o)));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_open_items_message(text, int, text) FROM public;
