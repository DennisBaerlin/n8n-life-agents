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
-- fn_resolve_inputs (READ HELPER) -- Zahl-Keys im Ergebnis von core.fn_resolve_input_dates lesbar machen
--   Aufruf: finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY[<Datums-Keys>]), ARRAY[<Zahl-Keys>]). Der Datums-Aufruf
--   steht woertlich beim Aufrufer, weil der Drift-Guard in tests/db/finance/test_fn_relative_dates.sql ihn dort sucht.
--   Rueckgabe wie core.fn_resolve_input_dates ({ok:true, p, resolved} | {ok:false, ...}); eine Datums-Ablehnung gewinnt.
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

CREATE OR REPLACE FUNCTION finance.fn_resolve_inputs(p_dates jsonb, p_numeric_keys text[])
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_nums JSONB;
BEGIN
    IF NOT (p_dates->>'ok')::boolean THEN RETURN p_dates; END IF;
    v_nums := finance.fn_resolve_numeric_inputs(p_dates->'p', p_numeric_keys);
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
    RETURN jsonb_set(p_dates, '{p}', v_nums->'p');
END;
$$;
