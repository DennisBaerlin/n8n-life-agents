-- ============================================================
-- fn_resolve_numeric_inputs (READ HELPER) -- Zahl-Keys eines Tool-Payloads einmal pruefen und lesbar machen
--   Gegenstueck zu core.fn_resolve_input_dates fuer freie Zahl-Eingaben der finance-Write-fns: jeder Key aus p_keys, der
--   in p als nicht-leerer String steht, laeuft durch fn_parse_numeric_or_null(wert, false). Schalter false: jede
--   Schreibweise, die der alte ::numeric-Cast las, behaelt exakt ihren Wert ("10.005" bleibt 10.005); deutsche
--   Schreibweise ("12,5", "1.234,50") wird lesbar. Danach liest jeder spaetere Cast/Helfer denselben Wert.
--   Nicht fuer Felder, die eine fn mit Tausender-Schalter true liest (z. B. cost_basis_total, total_credited).
--   Eingabe: p jsonb (Payload), p_keys text[] (Zahl-Keys).
--   Rueckgabe: {ok:true, p:<p, lesbare Strings als JSON-Zahl, leere/Leerzeichen-Strings als ''>} |
--     {ok:false, reason:'<key> must be a number, got <rohwert>.'} (erster unlesbarer Key; kein RAISE).
--   Fehlende Keys, JSON-null und JSON-Zahlen bleiben unberuehrt.
--   Aufruf-Muster (im Body vor jedem Write; im DECLARE die Keys nur ueber fn_parse_numeric_or_null lesen, nie per Cast):
--     v_nums := finance.fn_resolve_numeric_inputs(p, ARRAY['amount']);
--     IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
--     p := v_nums->'p';
--   IMMUTABLE, INVOKER, ohne Tabellenzugriff.
-- fn_resolve_inputs (READ HELPER) -- Zahlen und Datumsangaben eines Payloads in einem Schritt
--   Erst fn_resolve_numeric_inputs(p, p_numeric_keys), dann core.fn_resolve_input_dates(p, p_date_keys) auf dem Ergebnis.
--   Rueckgabe wie core.fn_resolve_input_dates ({ok:true, p, resolved} | {ok:false, ...}); die erste Ablehnung gewinnt.
-- Tests: tests/db/finance/test_fn_numeric_input_rejections_optional_b.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_resolve_numeric_inputs(p jsonb, p_keys text[])
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_key TEXT;
    v_raw TEXT;
    v_num NUMERIC;
BEGIN
    p := COALESCE(p, '{}'::jsonb);   -- wie core.fn_resolve_input_dates: nie JSON-null zurueckgeben
    FOREACH v_key IN ARRAY p_keys LOOP
        v_raw := p->>v_key;
        CONTINUE WHEN v_raw IS NULL OR jsonb_typeof(p->v_key) = 'number';
        IF NULLIF(btrim(v_raw), '') IS NULL THEN
            -- Leerzeichen = nicht genannt (ein spaeteres NULLIF(p->>key, '') sieht sonst einen Wert)
            p := jsonb_set(p, ARRAY[v_key], '""'::jsonb);
            CONTINUE;
        END IF;
        v_num := finance.fn_parse_numeric_or_null(v_raw, false);
        IF v_num IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_key || ' must be a number, got ' || v_raw || '.');
        END IF;
        p := jsonb_set(p, ARRAY[v_key], to_jsonb(v_num));
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'p', p);
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_resolve_inputs(p jsonb, p_date_keys text[], p_numeric_keys text[])
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_nums JSONB := finance.fn_resolve_numeric_inputs(p, p_numeric_keys);
BEGIN
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
    RETURN core.fn_resolve_input_dates(v_nums->'p', p_date_keys);
END;
$$;
