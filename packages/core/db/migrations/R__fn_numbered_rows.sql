-- ============================================================
-- core.fn_numbered_rows(p) (READ, STABLE) — die Knopf-Reihen einer Seite einer nummerierten Liste (Stellen, Merk-Vorschlaege)
--   Je offener Nummer eine Reihe mit zwei Knoepfen, dann „weitere“ und ein Knopf zum Abschalten. Erledigte Nummern fehlen: Die Reihen kommen
--   bei jedem Tipp neu aus dem Stand der Datenbank, zwei schnelle Tipps bringen so keine erledigte Reihe zurueck.
--   Eingabe p (alle Pflicht): person_id, day (JJJJMMTT), from (Seitenanfang, 0-basiert), batch [{nr, id, is_open}],
--     yes und no {key (Text mit {nr}), data (Knopf-Anfang)}, more {key (Text mit {n}), data}, off {key, data (ganz)}.
--   Knoepfe: <data>:<id>:<day>:<from>, weitere <data>:<day>:<from + 3>.
--   RUECKGABE: [[{text, data}]]. Tests: tests/db/core/test_fn_learn_list.sql, tests/db/career/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_numbered_rows(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_lang text := agent.fn_person_lang(p->>'person_id')->>'lang';
    v_from int  := (p->>'from')::int;
    v_rows jsonb;
    v_rest int;
BEGIN
    SELECT COALESCE(jsonb_agg((SELECT jsonb_agg(jsonb_build_object(
                   'text', core.fn_ui_text(k.b->>'key', v_lang, jsonb_build_object('nr', (e->>'nr')::int - v_from)),
                   'data', concat_ws(':', k.b->>'data', e->>'id', p->>'day', v_from)) ORDER BY k.o)
                 FROM (VALUES (1, p->'yes'), (2, p->'no')) AS k(o, b)) ORDER BY (e->>'nr')::int) FILTER (WHERE (e->>'nr')::int <= v_from + 3), '[]'::jsonb),
           count(*) FILTER (WHERE (e->>'nr')::int > v_from + 3)
      INTO v_rows, v_rest FROM jsonb_array_elements(p->'batch') e WHERE (e->>'is_open')::boolean AND (e->>'nr')::int > v_from;
    IF v_rest > 0 THEN
        v_rows := v_rows || jsonb_build_array(jsonb_build_array(jsonb_build_object(
            'text', core.fn_ui_text(p->'more'->>'key', v_lang, jsonb_build_object('n', v_rest)), 'data', concat_ws(':', p->'more'->>'data', p->>'day', v_from + 3))));
    END IF;
    RETURN v_rows || jsonb_build_array(jsonb_build_array(jsonb_build_object('text', core.fn_ui_text(p->'off'->>'key', v_lang), 'data', p->'off'->>'data')));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_numbered_rows(jsonb) FROM public;
