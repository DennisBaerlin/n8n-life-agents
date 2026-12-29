-- ============================================================
-- fn_rhythm_tpl (READ, IMMUTABLE) -- Zahlungs-Rhythmus als Text-Baustein fuer Kartenzeilen aus der DB
--   Dieselbe Regel wie der Karten-Helfer rhythm (packages/finance/kern/lib/card_lines.ts): Intervall 1 oder 3/6/12 Monate -> ein Wort
--   (finance.tpl.plain mit finance.enum.credit_rhythm: monatlich, vierteljaehrlich ...), sonst finance.tpl.every_unit
--   („alle n <Einheit>“, finance.enum.schedule_unit). Gerendert beim Senden in der Sprache des Empfaengers.
--   Eingabe: p_interval (NULL -> 1), p_unit (day/week/month/year). Rueckgabe: core.fn_ui_tpl-Objekt.
--   Konsument: fn_create_account (Kartenzeile der Gebuehr).
--   Tests: tests/db/finance/test_fn_create_account.sql (Block 14)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_rhythm_tpl(p_interval int, p_unit text)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN n = 1 OR (p_unit = 'month' AND n IN (3, 6, 12)) THEN core.fn_ui_tpl('finance.tpl.plain', jsonb_build_object('value',
            jsonb_build_object('kind', 'enum', 'enum', 'finance.enum.credit_rhythm',
                'value', CASE WHEN n = 1 THEN p_unit WHEN n = 3 THEN 'quarter' WHEN n = 6 THEN 'half_year' ELSE 'year' END)))
        ELSE core.fn_ui_tpl('finance.tpl.every_unit', jsonb_build_object('interval', n,
            'unit', jsonb_build_object('kind', 'enum', 'enum', 'finance.enum.schedule_unit', 'value', p_unit)))
    END
    FROM (SELECT COALESCE(p_interval, 1) AS n) x;
$$;
