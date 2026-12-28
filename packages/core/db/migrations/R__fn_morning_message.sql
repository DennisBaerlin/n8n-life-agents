-- ============================================================
-- core.fn_morning_message(p_pid, p_items, p_day, p_from) (READ) — Text und Knoepfe der Morgen-Nachricht
--   p_items: Eintraege aus core.fn_open_items in Reihenfolge, bei einer Folgeseite mit nr (Platz in der Nachricht des Tages p_day, JJJJMMTT).
--   Drei Sachen je Seite, Knopf open:m:<key>, der Rest hinter open:m:more:<tag>:<nr der letzten gezeigten>. p_from > 0 = Folgeseite (Antwort
--   auf einen Tipp, darum ohne Fusszeile).
--   RUECKGABE: {text, parts, buttons} in der Sprache der Person.
--   core.fn_morning_more(p_pid, p_day, p_from) (READ): die naechsten Sachen dieses Tages, soweit noch offen; NULL = nichts mehr offen.
--   INVOKER unter der Host-Credential. Tests: tests/db/core/test_fn_morning_claim.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_morning_message(p_pid text, p_items jsonb, p_day text, p_from int DEFAULT 0)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    c_page  CONSTANT int := 3;
    v_lang  text := agent.fn_person_lang(p_pid)->>'lang';
    v_n     int := jsonb_array_length(p_items);
    v_page  jsonb;
    v_lines jsonb;
    v_parts jsonb;
    v_btns  jsonb;
BEGIN
    SELECT jsonb_agg(x.e ORDER BY x.o) INTO v_page FROM jsonb_array_elements(p_items) WITH ORDINALITY x(e, o) WHERE x.o <= c_page;
    v_lines := core.fn_open_items_lines(v_page, v_lang, 'open:m:');
    v_btns  := v_lines->'buttons';
    v_parts := jsonb_build_array(jsonb_build_object('b', true, 't', CASE
        WHEN p_from > 0 THEN core.fn_ui_text('core.open.head_more', v_lang)
        ELSE core.fn_ui_text((ARRAY['core.morning.head_one', 'core.morning.head_two', 'core.morning.head_three', 'core.morning.head_many'])[LEAST(v_n, 4)],
                             v_lang, jsonb_build_object('n', v_n)) END)) || (v_lines->'parts');
    IF jsonb_array_length(v_btns) > 1 THEN
        v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', E'\n\n' || core.fn_ui_text('core.open.ask', v_lang)));
    END IF;
    IF p_from = 0 THEN
        v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', E'\n\n' || core.fn_ui_text('core.morning.footer', v_lang)));
    END IF;
    IF v_n > c_page THEN
        v_btns := v_btns || core.fn_open_items_more_button(v_n - c_page, v_lang,
            'open:m:more:' || p_day || ':' || COALESCE((v_page->(c_page - 1)->>'nr')::int, c_page));
    END IF;
    RETURN core.fn_open_items_compose(v_parts, v_btns);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_morning_message(text, jsonb, text, int) FROM public;

CREATE OR REPLACE FUNCTION core.fn_morning_more(p_pid text, p_day text, p_from int)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pre   text := p_pid || ':' || p_day || ':';
    v_rows  jsonb;
    v_items jsonb;
BEGIN
    SELECT jsonb_object_agg(regexp_replace(x.k, '^[0-9]+:', ''), split_part(x.k, ':', 1)::int) INTO v_rows
      FROM (SELECT substr(ns.key, length(v_pre) + 1) AS k FROM core.notification_state ns
             WHERE ns.source = 'morning' AND left(ns.key, length(v_pre)) = v_pre AND core.fn_notify_told(ns.source, ns.key)) x
     WHERE split_part(x.k, ':', 1)::int > p_from;
    IF v_rows IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT jsonb_agg(i || jsonb_build_object('nr', v_rows->(i->>'key')) ORDER BY (v_rows->>(i->>'key'))::int) INTO v_items
      FROM jsonb_array_elements(core.fn_open_items(p_pid, NULL, ARRAY(SELECT jsonb_object_keys(v_rows)))->'items') i
     WHERE v_rows ? (i->>'key');
    RETURN CASE WHEN v_items IS NOT NULL THEN core.fn_morning_message(p_pid, v_items, p_day, p_from) END;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_morning_more(text, text, int) FROM public;
