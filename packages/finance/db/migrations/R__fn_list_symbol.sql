-- ============================================================
-- finance.fn_list_symbol(p_kind text, p_code text) (READ, IMMUTABLE) — Zeichen einer Zeile der Listen im Chat
--   Das Zeichen folgt allein der gespeicherten Art des Eintrags, nie
--   dem Namen und nie dem Modell. p_kind: insurance (insurance_type), pension (pension_type), goal (savings_goal_kind),
--   recurring (insurance = mit Versicherung verknuepfte Rate, income = Einnahme, sonst Ausgabe). Unbekannte Art eines
--   bekannten kind -> Zeichen von 'other' bzw. der Ausgabe; unbekanntes kind oder NULL -> neutrales Zeichen, nie NULL.
--   Konten, Kredite und Ziel-Konten eines Dauerauftrags tragen das Konto-Zeichen (finance.fn_account_emoji), nicht dieses.
--   RUECKGABE: text (ein Emoji)
--   Tests: tests/db/finance/test_fn_list_symbol.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_list_symbol(p_kind text, p_code text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_kind
        WHEN 'insurance' THEN CASE p_code
            WHEN 'life' THEN '❤️' WHEN 'accident' THEN '🩹' WHEN 'disability' THEN '💼' WHEN 'health' THEN '🩺'
            WHEN 'care' THEN '🤲' WHEN 'liability' THEN '⚖️' WHEN 'household' THEN '🛋️'
            WHEN 'residential_building' THEN '🏡' WHEN 'legal' THEN '📜' WHEN 'vehicle' THEN '🚗'
            ELSE '🛡️' END
        WHEN 'pension' THEN CASE p_code
            WHEN 'statutory' THEN '🏛️' WHEN 'occupational' THEN '🏢' WHEN 'riester' THEN '🌱'
            WHEN 'ruerup' THEN '📊' ELSE '💰' END
        WHEN 'goal' THEN CASE p_code
            WHEN 'maintenance_reserve' THEN '🔧' WHEN 'emergency_reserve' THEN '🛟' ELSE '🎯' END
        WHEN 'recurring' THEN CASE p_code
            WHEN 'insurance' THEN '🛡️' WHEN 'income' THEN '💶' ELSE '💸' END
        ELSE '🔹' END
$$;

-- ============================================================
-- finance.fn_recurring_symbol(p_head_id int) (READ, STABLE) — Zeichen einer festen Ausgabe auf Fragen und Hinweisen dazu
--   Wie in der Liste der festen Ausgaben: haengt die Zahlung an einer Versicherung, deren Zeichen, sonst das der Ausgabe.
--   RUECKGABE: text (ein Emoji)
--   Tests: tests/db/finance/test_fn_recurring_symbol.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_symbol(p_head_id int)
RETURNS text
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT finance.fn_list_symbol('recurring', CASE WHEN EXISTS (SELECT 1 FROM finance.insurances i WHERE i.recurring_payment_id = p_head_id)
                                                    THEN 'insurance' ELSE 'expense' END);
$$;
REVOKE ALL ON FUNCTION finance.fn_recurring_symbol(int) FROM public;

-- ============================================================
-- finance.fn_list_symbol_choices() (READ, IMMUTABLE) — alle Zeichen, die eine Liste im Chat zeigen kann
--   Vereinigung aus finance.fn_list_symbol (jede Art) und finance.fn_account_emoji_choices (Konto-Zeichen inkl.
--   Typ-Vorgaben). Grundlage fuer einen spaeteren Waechter der Bild-Karten (je Zeichen ein mitgeliefertes Bild).
--   RUECKGABE: text[] ohne Dubletten
--   Tests: tests/db/finance/test_fn_list_symbol.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_list_symbol_choices()
RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
    SELECT array_agg(DISTINCT s ORDER BY s) FROM (
        SELECT finance.fn_list_symbol(k, c) AS s
          FROM (VALUES ('insurance'), ('pension'), ('goal'), ('recurring')) AS kk(k),
               unnest(ARRAY['life','accident','disability','health','care','liability','household','residential_building',
                            'legal','vehicle','other','statutory','occupational','riester','ruerup','private','goal',
                            'maintenance_reserve','emergency_reserve','insurance','income','expense']) AS c
        UNION SELECT finance.fn_list_symbol(NULL, NULL)
        UNION SELECT unnest(finance.fn_account_emoji_choices())
        UNION SELECT finance.fn_account_emoji(NULL, t) FROM unnest(enum_range(NULL::finance.account_type)) AS t
    ) x
$$;
