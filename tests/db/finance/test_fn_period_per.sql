-- tests/db/finance/test_fn_period_per.sql
-- ============================================================
-- test_fn_period_per -- Takt-Schluessel finance.fn_period_per als Wertetabelle
--   month | quarter | year | week | term; feste Monatstage haben keinen Monatswert (-> term).
-- ============================================================
BEGIN;
DO $$
DECLARE
    v_c   RECORD;
    v_got TEXT;
    v_n   INT := 0;
BEGIN
    FOR v_c IN SELECT * FROM (VALUES
        ('P1 Monat',                 'month', 1,    NULL::int[],      'month'),
        ('P2 Monat Intervall NULL',  'month', NULL, NULL::int[],      'month'),
        ('P3 Quartal',               'month', 3,    NULL::int[],      'quarter'),
        ('P4 Jahr',                  'year',  1,    NULL::int[],      'year'),
        ('P5 Jahr Intervall NULL',   'year',  NULL, NULL::int[],      'year'),
        ('P6 Woche',                 'week',  1,    NULL::int[],      'week'),
        ('P7 Woche Intervall NULL',  'week',  NULL, NULL::int[],      'week'),
        ('P8 feste Monatstage',      'month', 1,    ARRAY[1, 15],     'term'),
        ('P9 alle 2 Monate',         'month', 2,    NULL::int[],      'term'),
        ('P10 Halbjahr',             'month', 6,    NULL::int[],      'term'),
        ('P11 alle 2 Jahre',         'year',  2,    NULL::int[],      'term'),
        ('P12 alle 2 Wochen',        'week',  2,    NULL::int[],      'term'),
        ('P13 Tag',                  'day',   1,    NULL::int[],      'term'),
        ('P14 ohne Einheit',         NULL,    1,    NULL::int[],      'term')
    ) x(tag, unit, iv, days, want) LOOP
        v_got := finance.fn_period_per(v_c.unit, v_c.iv, v_c.days);
        IF v_got IS DISTINCT FROM v_c.want THEN RAISE EXCEPTION 'FAIL [%]: got % want %', v_c.tag, v_got, v_c.want; END IF;
        v_n := v_n + 1;
    END LOOP;
    -- ohne dritten Parameter gilt der Default NULL (keine festen Tage)
    IF finance.fn_period_per('month', 1) IS DISTINCT FROM 'month' THEN RAISE EXCEPTION 'FAIL [P15 Default ohne Tage]'; END IF;
    RAISE NOTICE 'PASS [P1-P15] fn_period_per Wertetabelle (% Zeilen)', v_n;
END $$;
ROLLBACK;
