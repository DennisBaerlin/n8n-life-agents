-- ============================================================
-- core.fn_tap_line(p) — Auswahl-Zeile des Knopf-Ausgangs (READ-ONLY)
--   Zum Text des getippten Knopfs die Vergangenheitsform aus dem Textkatalog (docs/reference/packages.md *Knopf-Ausgang*):
--   jeder Knopf-Text <key> hat ein Geschwister <key>_done (Waechter contract_lint (44)). Gesucht wird der Katalog-Text, der
--   dem Knopftext gleicht (Sprache des Tippenden zuerst); ein Text mit Platzhaltern ({bank}) passt als Muster, die Werte aus
--   dem Knopftext gehen in die Vergangenheitsform. Ohne Treffer (Knopftext ohne Katalog-Eintrag: Sprache, Persona, Zeichen,
--   freie Antwort-Optionen) -> core.tap.chosen ("Gewählt: {label}") in der Sprache des Tippenden.
--   p: {label (Pflicht), chat_id (optional, Tippender: callback_query.from.id)}.
--   Rueckgabe: {line} | {line:null} bei leerem Knopftext oder Fehler (dann nur Knoepfe weg). Nie RAISE.
--   Gerufen vom Dienst (provisioning/kern/src/ingress/callbacks/mark.ts). Tests: tests/db/core/test_fn_tap_line.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_tap_line(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_label text := btrim(COALESCE(p->>'label', ''));
    v_chat  bigint;
    v_lang  text;
    v_done  text;
    r       record;
    v_rx    text;
    v_parts text[];
    v_names text[];
    v_vals  text[];
    i       int;
BEGIN
    IF v_label = '' THEN
        RETURN jsonb_build_object('line', NULL);
    END IF;
    BEGIN
        v_chat := NULLIF(p->>'chat_id', '')::bigint;
    EXCEPTION WHEN OTHERS THEN
        v_chat := NULL;
    END;
    v_lang := agent.fn_person_lang(agent.fn_resolve_sender(v_chat)->>'person_id')->>'lang';

    SELECT d.text INTO v_done
      FROM core.ui_texts b JOIN core.ui_texts d ON d.key = b.key || '_done' AND d.lang = b.lang
     WHERE b.text = v_label
     ORDER BY (b.lang = v_lang) DESC, b.key
     LIMIT 1;
    IF v_done IS NOT NULL THEN
        RETURN jsonb_build_object('line', v_done);
    END IF;

    -- Knopftexte mit Platzhaltern: literal Teile escapt, je Platzhalter eine Gruppe; erster Treffer gewinnt. Falle: in der
    -- Klammer-Liste nie '[' direkt vor '.', ':' oder '=' (PostgreSQL liest das als Kollations-/Klassen-Ausdruck).
    FOR r IN
        SELECT b.text AS tpl, d.text AS done
          FROM core.ui_texts b JOIN core.ui_texts d ON d.key = b.key || '_done' AND d.lang = b.lang
         WHERE b.text LIKE '%{%}%'
         ORDER BY (b.lang = v_lang) DESC, b.key
    LOOP
        v_parts := regexp_split_to_array(r.tpl, '\{[a-z_]+\}');
        v_names := ARRAY(SELECT m.g[1] FROM regexp_matches(r.tpl, '\{([a-z_]+)\}', 'g') AS m(g));
        v_rx := '^';
        FOR i IN 1 .. array_length(v_parts, 1) LOOP
            v_rx := v_rx || regexp_replace(v_parts[i], '([].[\\+*?^$(){}|=!<>:#/-])', '\\\1', 'g');
            IF i < array_length(v_parts, 1) THEN v_rx := v_rx || '(.+?)'; END IF;
        END LOOP;
        v_vals := regexp_match(v_label, v_rx || '$');
        IF v_vals IS NOT NULL THEN
            v_done := r.done;
            FOR i IN 1 .. COALESCE(array_length(v_names, 1), 0) LOOP
                v_done := replace(v_done, '{' || v_names[i] || '}', v_vals[i]);
            END LOOP;
            RETURN jsonb_build_object('line', v_done);
        END IF;
    END LOOP;

    RETURN jsonb_build_object('line', core.fn_ui_text('core.tap.chosen', v_lang, jsonb_build_object('label', v_label)));
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('line', NULL);   -- lieber keine Zeile als der Knopftext in Befehlsform
END;
$$;

REVOKE ALL ON FUNCTION core.fn_tap_line(jsonb) FROM public;
