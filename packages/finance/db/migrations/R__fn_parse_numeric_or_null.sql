-- ============================================================
-- fn_parse_numeric_or_null (rein, IMMUTABLE) -- freie Zahl-Eingabe -> numeric oder NULL (nie ein Cast-RAISE)
--   Regel der Schreibweisen: fn_parse_de_numeric. p_money TRUE = Geldbetrag ("200.000" = 200000), FALSE = genaue Zahl
--   (Stueck, Kurs, Zins: "1.250" = 1.25).
--   (p jsonb, p_key text, p_money boolean): der Weg fuer Eingaben einer Write-fn. Eine echte Zahl behaelt ihren Wert (12.345 bleibt
--     12.345); p->>key verloere den Typ und laese sie als Text neu. Darum liest keine fn ein Zahl-Feld ueber p->>.
--   (p_raw text, p_money boolean): fuer Text ohne Payload.
--   Rueckgabe: numeric; NULL bei NULL/leer/unlesbar. Unterscheiden: fn_numeric_unreadable.
-- fn_numeric_unreadable (rein, IMMUTABLE) -- steht im Schluessel etwas, das keine lesbare Zahl ist? Dann lehnt die fn ab ({ok:false}),
--   statt den Wert als nicht genannt zu behandeln.
-- fn_price_text_ambiguous (rein, IMMUTABLE) -- Kurs als Text mit Punkt vor genau drei Ziffern ("50.000", "1.250"): 50 oder 50000?
--   Ein Kurs kann beides sein -> nachfragen. Echte Zahlen (Datei-Leser, JSON) sind nie mehrdeutig.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_parse_numeric_or_null(p_raw text, p_thousands_dot boolean)
RETURNS numeric LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_txt TEXT := NULLIF(finance.fn_parse_de_numeric(p_raw, p_thousands_dot), '');
BEGIN
    IF v_txt IS NULL OR NOT pg_input_is_valid(v_txt, 'numeric') THEN RETURN NULL; END IF;
    RETURN v_txt::numeric;
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_parse_numeric_or_null(p jsonb, p_key text, p_money boolean)
RETURNS numeric LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    IF jsonb_typeof(p->p_key) = 'number' THEN RETURN (p->>p_key)::numeric; END IF;
    RETURN finance.fn_parse_numeric_or_null(p->>p_key, p_money);
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_numeric_unreadable(p jsonb, p_key text, p_money boolean)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN NULLIF(btrim(p->>p_key), '') IS NOT NULL AND finance.fn_parse_numeric_or_null(p, p_key, p_money) IS NULL;
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_price_text_ambiguous(p jsonb, p_key text)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(jsonb_typeof(p->p_key) = 'string' AND p->>p_key ~ '^[^0-9.,]*[1-9][0-9]{0,2}\.[0-9]{3}([^0-9.,].*)?$', false);
$$;
