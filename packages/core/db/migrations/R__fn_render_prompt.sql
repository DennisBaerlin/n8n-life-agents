-- ============================================================
-- core.fn_render_prompt(p_id) — Karte und Knoepfe einer offenen Frage, fertig in der Sprache des Chats (READ)
--   Rendert die Karten-Spezifikation agent.chat_prompts.card beim Senden (nie beim Anlegen): Spezifikations-Zeilen
--   {kind, text} | {kind, key, params} | {kind:'expand', title|title_key, text} | {kind:'facts', domain, section_key}.
--     text-Zeilen laufen durch core.fn_render_plan_text, key-Zeilen durch core.fn_ui_text (Sprache der Person des Chats);
--     facts = "Stand heute" der Paket-fn core.advisors.section_facts_fn(section_key, chat_id) als hoechstens 6 Zitat-
--     Zeilen mit Kopfzeile core.prompt.facts_head; fehlt die fn, wirft sie oder liefert sie nichts -> keine Zeilen
--     (die Karte bleibt).
--   Knoepfe aus options [{key, label | label_key, label_params?}] mit data (= callback_data) q:<id>:<key>; alle in einer Reihe, wenn es
--   hoechstens drei sind und ihre Beschriftungen zusammen hoechstens 36 Zeichen haben, sonst einer je Reihe.
--   Feste Reihen: traegt eine Option row (Zahl ab 1; ohne Angabe 1), stehen die Antworten genau in diesen Reihen, und die Rueckgabe hat
--   fixed_rows:true. Am Bild haengt „Als Text zeigen“ an der letzten Reihe ab der zweiten (Karten-Regel 8 in docs/reference/ui.md), unter nur
--   einer Reihe steht es allein. Jeder Zusatz-Knopf bekommt am Ende eine eigene Reihe; extra_first wirkt hier nicht.
--   Zusatz-Knoepfe (optional, card.extra_buttons [{label_key, data, text_only?}]) haengen hinter den Antwort-Knoepfen, im Text- und im
--   Bild-Weg; erlaubt nur data plan:<domain>, plan:ask:<domain>:<topic>:<ref> und cron_off:<key> (nur fuer den Owner), andere fallen weg;
--   Antwort-Knoepfe stehen vorn: kappt der Versand auf seine festen Plaetze, fallen zuerst Zusatz-Knoepfe weg. card.extra_first
--   stellt plan:ask davor (die Loesung vor der Einstellung). text_only:true (boolean) = nur an der Text-Fassung: der Knopf traegt das Feld
--   weiter, und der Dienst laesst ihn am Bild weg (provisioning/kern/src/ingress/due_prompt.ts). Die Knoepfe kommen nur einmal, weil
--   erst der Dienst weiss, ob das Bild ankam.
--   Bild (optional, Karten-Spezifikation card.picture {template, data, caption:{key, params}}): data mit typisierten
--   Werten (core.fn_ui_money/_date/_tpl …) wird in derselben Sprache und Darstellung gerendert wie die Textzeilen
--   (core.fn_ui_render_values); caption = die eine Zeile unter dem Bild; dazu der Knopf „Als Text zeigen“ (q:<id>:text,
--   core.fn_answer_chat_prompt). Abschalten kommt als Zusatz-Knopf cron_off:<key>, damit Bild und Text-Fassung ihn gleich tragen
--   (mit text_only nur die Text-Fassung).
--   Ohne caption.key kein Bild (die Knoepfe am Foto liessen sich sonst nie entfernen). Die Textzeilen bleiben
--   die Ersatz-Fassung (kein Bild, „Als Text zeigen“). Bei der Vorlage notice liegt part {tag „Bild {i} von {n}“, caption} bei: Passt die
--   Karte nicht auf ein Bild, teilt der Dienst sie beim Senden (nur der Maler weiss, was passt) und setzt i und n ein.
--   Rueckgabe {card:{lines:[{kind, text[, title]}]}, buttons:[[{text, data, text_only?}]], fixed_rows?:true, picture?:{template, lang, data, caption, part?,
--   buttons_extra:[[{text, data}]] (Reihen nach den Antworten) | bei fixed_rows rows:[[{text, data}]] (alle Reihen am Bild)}} | NULL (unbekannte id). Klartext: Escaping
--   und Telegram-Format macht der Dienst (packages/core/kern/lib/card_html.ts; Vertrag der Zeilenarten: head, quote, label, text, expand, row,
--   total, warning, hint).
--   STABLE, INVOKER (Host-Rolle), search_path gepinnt. plpgsql: ruft alphabetisch spaetere R__-fns (late-bound).
--   Familie: core.fn_ui_render_values(p_value jsonb, p_lang text) = jeder typisierte Wert ({kind:'money'|'date'|'month'|'number'|'tpl'})
--   in einem JSON-Baum als Text in p_lang (Darstellung von core.fn_ui_text), alles andere unveraendert.
--   Tests: tests/db/core/test_fn_render_prompt.sql, tests/db/core/test_chat_prompts.sql, tests/db/core/test_fn_advisor_propose_topics.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_ui_render_values(p_value jsonb, p_lang text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF jsonb_typeof(p_value) = 'object' AND p_value->>'kind' IN ('money', 'date', 'month', 'number', 'tpl') THEN
        -- ein Platzhalter-Text ohne Katalog-Eintrag faellt auf den Key selbst zurueck (fn_ui_text) -> genau der eine Wert
        RETURN to_jsonb(core.fn_ui_text('{v}', p_lang, jsonb_build_object('v', p_value)));
    ELSIF jsonb_typeof(p_value) = 'object' THEN
        RETURN (SELECT COALESCE(jsonb_object_agg(k, core.fn_ui_render_values(v, p_lang)), '{}'::jsonb) FROM jsonb_each(p_value) AS x(k, v));
    ELSIF jsonb_typeof(p_value) = 'array' THEN
        RETURN (SELECT COALESCE(jsonb_agg(core.fn_ui_render_values(v, p_lang) ORDER BY i), '[]'::jsonb)
                  FROM jsonb_array_elements(p_value) WITH ORDINALITY AS x(v, i));
    END IF;
    RETURN p_value;
END;
$$;

CREATE OR REPLACE FUNCTION core.fn_render_prompt(p_id bigint)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_row   agent.chat_prompts%ROWTYPE;
    v_lang  text;
    v_lines jsonb := '[]'::jsonb;
    l       jsonb;
    v_fn    regprocedure;
    v_facts jsonb;
    v_btns  jsonb;
    v_extra jsonb;
    v_show  jsonb;
    v_fixed boolean;
    v_rows  jsonb;   -- Reihen am Bild
    v_pic   jsonb;
BEGIN
    SELECT * INTO v_row FROM agent.chat_prompts WHERE id = p_id;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    v_lang := agent.fn_person_lang(v_row.person_id)->>'lang';

    FOR l IN SELECT e FROM jsonb_array_elements(COALESCE(v_row.card->'lines', '[]'::jsonb)) AS x(e) LOOP
        IF l->>'kind' = 'facts' THEN
            v_facts := NULL;
            BEGIN
                v_fn := to_regprocedure((SELECT a.section_facts_fn FROM core.advisors a
                                          WHERE a.domain = regexp_replace(l->>'domain', '^__e2e_(.+)__$', '\1')) || '(text,text)');
                IF v_fn IS NOT NULL THEN
                    EXECUTE format('SELECT %s($1, $2)', v_fn::regproc) INTO v_facts USING l->>'section_key', v_row.chat_id;
                END IF;
            EXCEPTION WHEN OTHERS THEN
                v_facts := NULL;
            END;
            IF jsonb_typeof(v_facts) = 'array' AND jsonb_array_length(v_facts) > 0 THEN
                v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'quote',
                               'text', core.fn_ui_text('core.prompt.facts_head', v_lang)))
                        || (SELECT jsonb_agg(jsonb_build_object('kind', 'quote', 'text', concat_ws(': ', f->>'label', f->>'value')) ORDER BY i)
                              FROM jsonb_array_elements(v_facts) WITH ORDINALITY AS y(f, i) WHERE i <= 6);
            END IF;
        ELSIF l->>'kind' = 'expand' THEN
            v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'expand',
                'title', COALESCE(l->>'title', core.fn_ui_text(l->>'title_key', v_lang, COALESCE(l->'params', '{}'::jsonb))),
                'text', core.fn_render_plan_text(l->>'text', v_lang)));
        ELSE
            v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', COALESCE(l->>'kind', 'text'),
                'text', CASE WHEN l ? 'text' THEN core.fn_render_plan_text(l->>'text', v_lang)
                             ELSE core.fn_ui_text(l->>'key', v_lang, COALESCE(l->'params', '{}'::jsonb)) END));
        END IF;
    END LOOP;

    SELECT jsonb_agg(jsonb_build_object('text', COALESCE(o->>'label', core.fn_ui_text(o->>'label_key', v_lang, COALESCE(o->'label_params', '{}'::jsonb))),
                                        'data', format('q:%s:%s', v_row.id, o->>'key')) ORDER BY i)
      INTO v_btns FROM jsonb_array_elements(v_row.options) WITH ORDINALITY AS x(o, i);
    v_btns := COALESCE(v_btns, '[]'::jsonb);
    -- Zusatz-Knoepfe nur mit festen Wegen im Dienst (plan:<domain> = Plan-Knopf des Menues, plan:ask = Berater-Knopf mit seinen Sperren, cron_off = fester Owner-Knopf);
    -- die Muster begrenzen data unter 64 Byte. Mehr Knoepfe als Plaetze kappt der Dienst kern (Antwort-Knoepfe zuerst).
    v_extra := COALESCE((
        SELECT jsonb_agg(jsonb_build_object('text', core.fn_ui_text(y.e->>'label_key', v_lang), 'data', y.e->>'data')
                         || CASE WHEN y.e->'text_only' = 'true'::jsonb THEN '{"text_only": true}'::jsonb ELSE '{}'::jsonb END ORDER BY y.n)
          FROM (SELECT e, row_number() OVER (ORDER BY i) AS n
                  FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_row.card->'extra_buttons') = 'array'
                                                 THEN v_row.card->'extra_buttons' ELSE '[]'::jsonb END) WITH ORDINALITY AS x(e, i)
                 WHERE (e->>'data' ~ '^plan:ask:[a-z][a-z0-9_]{0,15}:[a-z][a-z0-9_]{0,23}:[0-9]{1,12}$'
                        OR e->>'data' ~ '^plan:[a-z][a-z0-9_]{0,15}$'
                        OR (e->>'data' ~ '^cron_off:[a-z][a-z0-9_]{0,40}$' AND core.fn_chat_person(v_row.chat_id)->>'role' = 'owner'))
                   AND NULLIF(e->>'label_key', '') IS NOT NULL) y), '[]'::jsonb);
    v_show := jsonb_build_object('text', core.fn_ui_text('core.list.show_text', v_lang), 'data', format('q:%s:text', v_row.id));
    v_fixed := EXISTS (SELECT 1 FROM jsonb_array_elements(v_row.options) o WHERE jsonb_typeof(o->'row') = 'number');
    IF v_fixed THEN
        SELECT jsonb_agg(g.r ORDER BY g.n) INTO v_btns
          FROM (SELECT x.n, jsonb_agg(x.b ORDER BY x.i) AS r
                  FROM (SELECT b, i, CASE WHEN jsonb_typeof(v_row.options->(i::int - 1)->'row') = 'number' THEN (v_row.options->(i::int - 1)->>'row')::numeric ELSE 1 END AS n
                          FROM jsonb_array_elements(v_btns) WITH ORDINALITY AS y(b, i)) x GROUP BY x.n) g;
        v_rows := CASE WHEN jsonb_array_length(v_btns) > 1 THEN (v_btns - (-1)) || jsonb_build_array((v_btns->-1) || v_show)
                       ELSE v_btns || jsonb_build_array(jsonb_build_array(v_show)) END
               || COALESCE((SELECT jsonb_agg(jsonb_build_array(b) ORDER BY i) FROM jsonb_array_elements(v_extra) WITH ORDINALITY AS x(b, i) WHERE NOT b ? 'text_only'), '[]'::jsonb);
        v_btns := v_btns || COALESCE((SELECT jsonb_agg(jsonb_build_array(b) ORDER BY i) FROM jsonb_array_elements(v_extra) WITH ORDINALITY AS x(b, i)), '[]'::jsonb);
    ELSE
        v_btns := v_btns || v_extra;
        IF (v_row.card->>'extra_first')::boolean THEN
            v_btns := (SELECT COALESCE(jsonb_agg(b ORDER BY b->>'data' NOT LIKE 'plan:ask:%', i), '[]'::jsonb) FROM jsonb_array_elements(v_btns) WITH ORDINALITY AS x(b, i));
        END IF;
        IF jsonb_array_length(v_btns) <= 3
           AND (SELECT COALESCE(sum(length(b->>'text')), 0) FROM jsonb_array_elements(v_btns) b) <= 36 THEN
            v_btns := CASE WHEN jsonb_array_length(v_btns) = 0 THEN '[]'::jsonb ELSE jsonb_build_array(v_btns) END;
        ELSE
            v_btns := (SELECT jsonb_agg(jsonb_build_array(b) ORDER BY i) FROM jsonb_array_elements(v_btns) WITH ORDINALITY AS x(b, i));
        END IF;
    END IF;
    -- Bild nur mit Unterschrift: ohne sie koennte kein Tipp und keine veraltete Frage die Knoepfe am Foto wieder entfernen.
    IF jsonb_typeof(v_row.card->'picture') = 'object' AND NULLIF(v_row.card->'picture'->'caption'->>'key', '') IS NOT NULL THEN
        v_pic := jsonb_build_object(
            'template', v_row.card->'picture'->>'template', 'lang', v_lang,
            'data', core.fn_ui_render_values(COALESCE(v_row.card->'picture'->'data', '{}'::jsonb), v_lang),
            'caption', core.fn_ui_text(v_row.card->'picture'->'caption'->>'key', v_lang,
                                       COALESCE(v_row.card->'picture'->'caption'->'params', '{}'::jsonb)))
            || CASE WHEN v_fixed THEN jsonb_build_object('rows', v_rows) ELSE jsonb_build_object('buttons_extra', jsonb_build_array(jsonb_build_array(v_show))) END
            || CASE WHEN v_row.card->'picture'->>'template' = 'notice'
                    THEN jsonb_build_object('part', jsonb_build_object('tag', core.fn_ui_text('core.list.picture_of', v_lang), 'caption', core.fn_ui_text('core.hitl.caption_part', v_lang)))
                    ELSE '{}'::jsonb END;
    END IF;
    RETURN jsonb_build_object('card', jsonb_build_object('lines', v_lines), 'buttons', v_btns)
        || CASE WHEN v_fixed THEN '{"fixed_rows": true}'::jsonb ELSE '{}'::jsonb END
        || CASE WHEN v_pic IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('picture', v_pic) END;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_render_prompt(bigint) FROM public;
REVOKE ALL ON FUNCTION core.fn_ui_render_values(jsonb, text) FROM public;
