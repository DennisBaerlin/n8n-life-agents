-- ============================================================
-- core.fn_list_card(p jsonb) (READ, Verteiler) — der eine Eingang der Listen im Chat (docs/package-contract.md §3.13)
--   Kette, jede Stufe lehnt als Daten ab (nie ein RAISE, agent.tool_show_list macht daraus einen Werkzeug-Fehler):
--     Frei-SQL-Sitzung -> forbidden; Registry core.chat_lists mit list_key UND package (das Paket bindet der Agent fest,
--     nie das Modell: der Buchhalter ruft keine Listen fremder Pakete) -> unknown_list; Paket inaktiv -> package_inactive;
--     Handler-fn fehlt -> list_unavailable; das eine Chat-Tor core.fn_sender_sees_household (nur owner/partner, Absender
--     selbst aufgeloest; Test-Sentinel '^test_' der Agent-Harnesses = Owner) -> forbidden. Erst dann EXECUTE
--     handler_fn({person_id}).
--   Handler wirft -> list_failed; NULL -> handler_returned_null; ok:false geht unveraendert durch; Form nicht v1
--   (v = 1, card.groups Array) -> list_failed.
--   Deckel 40 Zeilen ueber alle Gruppen (eine Telegram-Nachricht hat 4096 Zeichen und rund 100 Formatierungen): danach
--   card.more = „und {n} weitere“, Gruppen ohne gezeigte Zeile fallen weg, group.count, count und gaps bleiben voll.
--   gaps.total > 0 -> card.question = die eine Frage unter der Liste (core.list.gaps_question_*); das Werkzeug sendet sie
--   in derselben Nachricht, das Modell schreibt danach nichts (ohne Luecken kommt nur die Liste). card.picture_question =
--   dieselbe Frage fuer die eine Zeile unter einem Listen-Bild (core.list.picture_gaps_*: nennt die Liste {title} und die
--   gelbe Marke, denn im Bild steht kein ⚠️).
--   ui = agent.fn_ui_texts_for fuer den Absender mit den festen Renderer-Keys (core.list.details/more/sum/joint, core.fmt.*;
--   fuer die Bild-Karte core.list.kid_excluded/picture_of/part_of/all_sum/stamp/show_text/all_text/pictures_follow/caption,
--   packages/core/build/cards/list_picture.js)
--   + allen Keys in der Karte (Sprache des
--   Empfaengers; Geld/Datum formatiert erst der Renderer im Werkzeug).
--   INVOKER unter der Host-Credential (Muster core.fn_app_screen); handler_fn ist installer-geschrieben und per CHECK
--   schema-qualifiziert, nie Caller-Input.
--   p: {list, package, chat_id} (alle Pflicht)
--   RUECKGABE: Handler-Ergebnis {ok:true, v:1, count, gaps, card (+ card.more, card.question, card.picture_question)} + picture (Vorlagen-Schluessel aus
--              core.chat_lists, '' = nur Text) + ui | {ok:false, code:'forbidden'} |
--              {ok:false, reason: unknown_list|package_inactive|list_unavailable|list_failed|handler_returned_null}
--   Tests: tests/db/core/test_fn_list_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_list_card(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
DECLARE
    c_max    CONSTANT int := 40;
    v_reg    record;
    v_sender jsonb;
    v_pid    text;
    v_res    jsonb;
    v_groups jsonb := '[]'::jsonb;
    v_g      jsonb;
    v_rows   jsonb;
    v_left   int := c_max;
    v_total  int := 0;
    v_shown  int := 0;
    v_keys   jsonb := to_jsonb(ARRAY['core.list.details', 'core.list.more', 'core.list.sum', 'core.list.joint',
                                     'core.list.kid_excluded', 'core.list.picture_of', 'core.list.part_of',
                                     'core.list.all_sum', 'core.list.stamp', 'core.list.show_text', 'core.list.all_text',
                                     'core.list.pictures_follow', 'core.list.caption', 'core.list.picture_gaps_one',
                                     'core.list.picture_gaps_other',
                                     'core.fmt.empty', 'core.fmt.default_suffix', 'core.fmt.yes', 'core.fmt.no',
                                     'core.fmt.removed']);
BEGIN
    IF core.fn_is_free_sql_session() THEN
        RETURN jsonb_build_object('ok', false, 'code', 'forbidden');
    END IF;
    SELECT l.package, l.handler_fn, l.picture INTO v_reg
      FROM core.chat_lists l
     WHERE l.list_key = p->>'list' AND l.package = p->>'package';
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_list');
    END IF;
    IF NOT core.fn_package_active(v_reg.package) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'package_inactive');
    END IF;
    IF to_regprocedure(v_reg.handler_fn || '(jsonb)') IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'list_unavailable');
    END IF;

    IF NOT core.fn_sender_sees_household(p->>'chat_id') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'forbidden');
    END IF;
    IF (p->>'chat_id') ~ '^test_' THEN
        v_pid := agent.fn_owner_person_id();
    ELSE
        v_sender := agent.fn_resolve_sender((p->>'chat_id')::bigint);
        v_pid := v_sender->>'person_id';
    END IF;

    BEGIN
        EXECUTE format('SELECT %s($1)', v_reg.handler_fn) INTO v_res
          USING jsonb_build_object('person_id', v_pid);
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'list_failed');
    END;
    IF v_res IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'handler_returned_null');
    END IF;
    IF jsonb_typeof(v_res) IS DISTINCT FROM 'object' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'list_failed');
    END IF;
    IF (v_res->>'ok') IS DISTINCT FROM 'true' THEN
        RETURN v_res;
    END IF;
    IF (v_res->>'v') IS DISTINCT FROM '1' OR jsonb_typeof(v_res->'card'->'groups') IS DISTINCT FROM 'array' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'list_failed');
    END IF;

    FOR v_g IN SELECT g FROM jsonb_array_elements(v_res->'card'->'groups') g LOOP
        v_rows := CASE WHEN jsonb_typeof(v_g->'rows') = 'array' THEN v_g->'rows' ELSE '[]'::jsonb END;
        v_total := v_total + jsonb_array_length(v_rows);
        IF v_left > 0 AND jsonb_array_length(v_rows) > 0 THEN
            IF jsonb_array_length(v_rows) > v_left THEN
                SELECT jsonb_agg(r ORDER BY o) INTO v_rows
                  FROM jsonb_array_elements(v_rows) WITH ORDINALITY AS x(r, o) WHERE o <= v_left;
            END IF;
            v_left  := v_left - jsonb_array_length(v_rows);
            v_shown := v_shown + jsonb_array_length(v_rows);
            v_groups := v_groups || jsonb_build_array(v_g || jsonb_build_object('rows', v_rows));
        END IF;
    END LOOP;
    v_res := jsonb_set(v_res, '{card,groups}', v_groups);
    IF v_total > v_shown THEN
        v_res := jsonb_set(v_res, '{card,more}',
                     core.fn_ui_tpl('core.list.more', jsonb_build_object('n', core.fn_ui_num(v_total - v_shown))));
    END IF;

    IF COALESCE((v_res->'gaps'->>'total')::int, 0) > 0 THEN
        v_res := jsonb_set(v_res, '{card,question}', core.fn_list_count('core.list.gaps_question_one',
                     'core.list.gaps_question_other', (v_res->'gaps'->>'total')::int));
        v_res := jsonb_set(v_res, '{card,picture_question}', core.fn_list_count('core.list.picture_gaps_one',
                     'core.list.picture_gaps_other', (v_res->'gaps'->>'total')::int)
                     || jsonb_build_object('params', jsonb_build_object('n', core.fn_ui_num((v_res->'gaps'->>'total')::int),
                                                                        'title', v_res->'card'->'title')));
    END IF;

    RETURN v_res || jsonb_build_object('picture', v_reg.picture, 'ui', agent.fn_ui_texts_for(jsonb_build_object(
               'chat_id', p->>'chat_id', 'keys', v_keys, 'doc', v_res->'card')));
END;
$$;
-- Nur die Host-Credential (agent.tool_show_list) ruft den Verteiler; keine Leser- oder Paket-Rolle (Muster core.fn_app_screen).
REVOKE ALL ON FUNCTION core.fn_list_card(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_list_card(jsonb) FROM context_ro;
    END IF;
END $$;
