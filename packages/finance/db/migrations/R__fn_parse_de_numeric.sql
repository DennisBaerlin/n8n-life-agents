-- ============================================================
-- fn_parse_de_numeric (IMMUTABLE — eine Zahl in deutscher/plainer Schreibweise -> kanonischer Zahl-Text)
--   Die eine Regel, wie das System eine als Text eingegebene Zahl liest. Erlaubt ist genau eine Zahl, dazu Vorzeichen und eine
--   bekannte Einheit. Alles andere ("12 bis 15", "ca. 100", "10k", "1,5 Mio", "3x50", ein Datum, NaN) ist nicht lesbar:
--   nachfragen statt raten, nie Zeichen herausstreichen.
--   Eingabe: p_raw (text), p_thousands_dot (boolean): TRUE = Geldbetrag, FALSE = genaue Zahl (Stueck, Kurs, Zins, Monate).
--   Rueckgabe: text mit '.' als Dezimalpunkt ohne Tausender (immer castbar) | '' bei leer | NULL bei NULL oder nicht lesbar.
--   Ein NULL-Ergebnis zu einer nicht leeren Eingabe muss der Aufrufer ablehnen (fn_numeric_unreadable), sonst gaelte der Wert als
--   nicht genannt.
--   Regel:
--     * Punkt bei Geld: Tausender, wenn die Gruppen stimmen ("200.000", "1.234.567"); sonst dezimal ("4.2", "0.125").
--       "1234.567" ist mehrdeutig -> NULL. Bei genauen Zahlen immer dezimal ("0.125" BTC, "1.250" %), mehrere Punkte -> NULL.
--     * Komma: dezimal; Geld mit genau drei Ziffern danach ("1,234") ist mehrdeutig -> NULL, "1,234,567" sind Tausender.
--     * beide: der letzte Trenner ist dezimal, die Gruppen davor muessen stimmen ("4.200,50", "4,200.50").
--     * Leerzeichen/Apostroph als Tausender ("1 200,50", "1'200.50"), Exponent ("1e-7"), ".5", "5.", "1.200,-".
--     * negativ: "-50", "50-", "(50)", Unicode-Minus.
--     * Einheiten vor oder nach der Zahl: Waehrungen, Euro/Dollar, gaengige Krypto-Kuerzel, %, Prozent, Stueck/Anteile, Punkte,
--       Monate, g/kg/oz/ozt. Vielfache (k, Tsd, Mio) und andere Zeitraeume (Jahre) sind keine Einheit dieser Liste.
--   Echte Zahlen (JSON) kommen hier nie an: ihr Wert steht fest (fn_parse_numeric_or_null mit Payload und Schluessel).
--   Tests: tests/db/finance/test_fn_parse_de_numeric.sql
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_parse_de_numeric(text);   -- alte 1-arg-Signatur, sonst bliebe sie als Ueberladung

CREATE OR REPLACE FUNCTION finance.fn_parse_de_numeric(p_raw text, p_thousands_dot boolean)
RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    c_unit CONSTANT TEXT := '(?:€|\$|£|¥|₩|%|eur|euros?|usd|dollars?|chf|franken|gbp|jpy|krw|cny|hkd|sgd|twd|inr|aud|nzd|cad|sek|nok|dkk|isk|pln|czk|huf|ron|bgn'
        || '|try|ils|aed|sar|zar|brl|mxn|clp|cop|ars|pen|thb|idr|myr|php|vnd|uah|kzt|btc|xbt|eth|sol|ada|xrp|bnb|dot|doge|ltc|bch|link|avax|matic|pol|atom'
        || '|uni|xlm|trx|usdt|usdc|near|algo|etc|xtz|shib|ton|prozent|percent|st(?:ü|ue)cke?|stk\.?|anteile?|shares?|pieces?|units?|punkte?|points?|monate?n?|months?'
        || '|kg|g|gramm|ozt?|unzen?)';
    v      TEXT;
    v_neg  INT := 0;
    v_exp  TEXT := '';
    v_dot  INT;
    v_com  INT;
BEGIN
    IF p_raw IS NULL THEN RETURN NULL; END IF;
    v := btrim(translate(p_raw, E'−’\u00A0\u202F\u2009\t\n\r', '-''      '));
    IF v = '' THEN RETURN ''; END IF;

    -- Klammer, Vorzeichen und je eine Einheit davor/danach abnehmen
    FOR i IN 1..2 LOOP
        v := btrim(regexp_replace(v, '^([+-]?)\s*' || c_unit || '\s*(?=[+(.0-9-])', '\1', 'i'));
        v := btrim(regexp_replace(v, '([0-9).,-])\s*' || c_unit || '$', '\1', 'i'));
        IF v ~ '^\(.*\)$' THEN v := btrim(substr(v, 2, length(v) - 2)); v_neg := v_neg + 1; END IF;
    END LOOP;
    v := regexp_replace(v, '([0-9][.,])--?$', '\100');                                    -- "1.200,-" = "1.200,00"
    IF v ~ '^-' THEN v_neg := v_neg + 1; END IF;
    v := regexp_replace(v, '^[+-]\s*', '');
    IF v ~ '[0-9]\s*-$' THEN v_neg := v_neg + 1; v := regexp_replace(v, '\s*-$', ''); END IF;   -- "50-" (Kontoauszug-Soll)
    IF v_neg > 1 THEN RETURN NULL; END IF;

    v_exp := COALESCE(substring(v FROM '[eE][+-]?[0-9]{1,2}$'), '');
    IF v_exp <> '' THEN
        v := left(v, length(v) - length(v_exp));
        IF v !~ '^([0-9]+[.,]?[0-9]*|[.,][0-9]+)$' THEN RETURN NULL; END IF;
        v := replace(v, ',', '.');
    ELSE
        IF v ~ '^[1-9][0-9]{0,2}( [0-9]{3})+([.,][0-9]+)?$' OR v ~ '^[1-9][0-9]{0,2}(''[0-9]{3})+([.,][0-9]+)?$' THEN
            IF p_thousands_dot AND v ~ '[.,][0-9]{3}$' THEN RETURN NULL; END IF;
            v := replace(regexp_replace(v, '[ '']', '', 'g'), ',', '.');                   -- Gruppen stehen fest, der Rest ist dezimal
        ELSE
            IF v !~ '^[0-9.,]*[0-9][0-9.,]*$' THEN RETURN NULL; END IF;
            v_dot := length(v) - length(replace(v, '.', ''));
            v_com := length(v) - length(replace(v, ',', ''));
            IF v_dot > 0 AND v_com > 0 THEN
                IF v ~ '^[1-9][0-9]{0,2}(\.[0-9]{3})+,[0-9]*$' THEN v := replace(replace(v, '.', ''), ',', '.');
                ELSIF v ~ '^[1-9][0-9]{0,2}(,[0-9]{3})+\.[0-9]*$' THEN v := replace(v, ',', '');
                ELSE RETURN NULL; END IF;
            ELSIF v_dot + v_com > 1 THEN
                IF NOT p_thousands_dot OR v !~ '^[1-9][0-9]{0,2}([.,][0-9]{3})+$' THEN RETURN NULL; END IF;
                v := regexp_replace(v, '[.,]', '', 'g');
            ELSIF p_thousands_dot AND v ~ '^[0-9]*[1-9][0-9]*[.,][0-9]{3}$' THEN          -- vor dem Trenner mehr als 0
                IF v !~ '^[1-9][0-9]{0,2}\.' THEN RETURN NULL; END IF;                     -- "1,234" / "1234.567"
                v := replace(v, '.', '');
            ELSE
                v := replace(v, ',', '.');
            END IF;
        END IF;
    END IF;

    v := regexp_replace(v, '\.$', '');
    IF v ~ '^\.' THEN v := '0' || v; END IF;
    RETURN CASE WHEN v_neg = 1 THEN '-' ELSE '' END || v || v_exp;
END;
$$;
