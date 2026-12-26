-- ============================================================
-- fn_resolve_numeric_inputs (READ HELPER) -- Zahl-Keys eines Tool-Payloads einmal pruefen und lesbar machen
--   Gegenstueck zu core.fn_resolve_input_dates fuer freie Zahl-Eingaben der finance-Write-fns. Zwei Listen, weil ein Punkt vor drei
--   Ziffern je Feld etwas anderes heisst (fn_parse_de_numeric): p_money = Geldbetraege ("200.000" = 200000), p_exact = Stueck, Kurs,
--   Zins, Monate ("1.250" = 1.25). Danach liest jeder spaetere Cast/Helfer denselben Wert.
--   Eingabe: p jsonb (Payload), p_money text[], p_exact text[].
--   Rueckgabe: {ok:true, p:<p, lesbare Strings als JSON-Zahl, leere/Leerzeichen-Strings als ''>, resolved:{key: gelesene Zahl}} |
--     {ok:false, reason} (erster unlesbarer Key; kein RAISE).
--   resolved gehoert in effective der fn: die Karte zeigt und der Write bucht dann genau die gelesene Zahl (Get-WritePayloadExpr).
--   Fehlende Keys und JSON-null bleiben unberuehrt, JSON-Zahlen behalten ihren Wert und stehen ebenfalls in resolved.
--   Aufruf-Muster (im Body vor jedem Write; im DECLARE die Keys nur ueber fn_parse_numeric_or_null(p, key, geld) lesen, nie per Cast):
--     v_nums := finance.fn_resolve_numeric_inputs(p, ARRAY['amount']);
--     IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
--     p := v_nums->'p';
--   IMMUTABLE, INVOKER, ohne Tabellenzugriff.
-- fn_resolve_inputs (READ HELPER) -- Zahl-Keys im Ergebnis von core.fn_resolve_input_dates lesbar machen
--   Aufruf: finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY[<Datums-Keys>]), ARRAY[<Geld-Keys>], ARRAY[<genaue Keys>]).
--   Der Datums-Aufruf steht woertlich beim Aufrufer, weil der Drift-Guard in tests/db/finance/test_fn_relative_dates.sql ihn dort sucht.
--   Rueckgabe wie core.fn_resolve_input_dates ({ok:true, p, resolved} | {ok:false, ...}), resolved mit den Zahlen; eine
--   Datums-Ablehnung gewinnt.
-- Tests: tests/db/finance/test_fn_numeric_input_rejections_optional_b.sql, test_money_input_contract.sql
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_resolve_numeric_inputs(jsonb, text[]);   -- alte Signaturen, sonst waere der Aufruf mehrdeutig
DROP FUNCTION IF EXISTS finance.fn_resolve_inputs(jsonb, text[]);

CREATE OR REPLACE FUNCTION finance.fn_resolve_numeric_inputs(p jsonb, p_money text[], p_exact text[] DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_key TEXT;
    v_raw TEXT;
    v_num NUMERIC;
    v_res JSONB := '{}'::jsonb;
BEGIN
    p := COALESCE(p, '{}'::jsonb);   -- wie core.fn_resolve_input_dates: nie JSON-null zurueckgeben
    FOREACH v_key IN ARRAY p_money || p_exact LOOP
        v_raw := p->>v_key;
        CONTINUE WHEN v_raw IS NULL;
        IF btrim(v_raw) = '' THEN
            -- Leerzeichen = nicht genannt (ein spaeteres NULLIF(p->>key, '') sieht sonst einen Wert)
            p := jsonb_set(p, ARRAY[v_key], '""'::jsonb);
            CONTINUE;
        END IF;
        v_num := finance.fn_parse_numeric_or_null(p, v_key, v_key = ANY(p_money));
        IF v_num IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_key || ' must be a number, got ' || v_raw || '.');
        END IF;
        p := jsonb_set(p, ARRAY[v_key], to_jsonb(v_num));
        v_res := v_res || jsonb_build_object(v_key, v_num);
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'p', p, 'resolved', v_res);
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_resolve_inputs(p_dates jsonb, p_money text[], p_exact text[] DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_nums JSONB;
BEGIN
    IF NOT (p_dates->>'ok')::boolean THEN RETURN p_dates; END IF;
    v_nums := finance.fn_resolve_numeric_inputs(p_dates->'p', p_money, p_exact);
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
    RETURN p_dates || jsonb_build_object('p', v_nums->'p', 'resolved', COALESCE(p_dates->'resolved', '{}'::jsonb) || (v_nums->'resolved'));
END;
$$;
