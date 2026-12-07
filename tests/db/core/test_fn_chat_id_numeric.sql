-- tests/db/core/test_fn_chat_id_numeric.sql
-- core.fn_chat_id_numeric: strenge Chat-ID-Pruefung (nur Ziffern, 1 bis 18 Stellen) als Wertetabelle gegen die Inline-Formel COALESCE(x ~ '^[0-9]{1,18}$', false).
--   Je Wert: Baustein = COALESCE(x ~ '^[0-9]{1,18}$', false); NOT Baustein = (x IS NULL OR x !~ '^[0-9]{1,18}$').
--   Erwartung zusaetzlich fest hinterlegt (nicht nur Formel gegen Formel). BEGIN..ROLLBACK, kein State.
BEGIN;
DO $$
DECLARE
    r record;
    v_new boolean;
    v_old boolean;
    v_old_not boolean;
    v_n int := 0;
BEGIN
    FOR r IN
        SELECT * FROM (VALUES
            ('one digit',        '1',                    true),
            ('typical',          '123456',               true),
            ('18 digits',        '123456789012345678',   true),
            ('19 digits',        '1234567890123456789',  false),
            ('empty',            '',                     false),
            ('null',             NULL,                   false),
            ('negative',         '-100',                 false),
            ('test sentinel',    'test_abc',             false),
            ('leading space',    ' 100',                 false),
            ('trailing space',   '100 ',                 false),
            ('inner space',      '10 0',                 false),
            ('letters',          'abc',                  false),
            ('mixed',            '12a4',                 false),
            ('decimal',          '1.5',                  false),
            ('trailing newline', E'100\n',               false)
        ) AS t(label, val, expected)
    LOOP
        v_new     := core.fn_chat_id_numeric(r.val);
        v_old     := COALESCE(r.val ~ '^[0-9]{1,18}$', false);
        v_old_not := (r.val IS NULL OR r.val !~ '^[0-9]{1,18}$');
        IF v_new IS NULL THEN RAISE EXCEPTION 'FAIL [%] Ergebnis ist NULL (soll nie NULL sein)', r.label; END IF;
        IF v_new IS DISTINCT FROM v_old THEN
            RAISE EXCEPTION 'FAIL [%] Baustein % <> Inline-Formel %', r.label, v_new, v_old;
        END IF;
        IF v_new IS DISTINCT FROM r.expected THEN
            RAISE EXCEPTION 'FAIL [%] erwartet %, Baustein %', r.label, r.expected, v_new;
        END IF;
        IF (NOT core.fn_chat_id_numeric(r.val)) IS DISTINCT FROM v_old_not THEN
            RAISE EXCEPTION 'FAIL [%] NOT Baustein % <> (IS NULL OR !~) %', r.label, NOT core.fn_chat_id_numeric(r.val), v_old_not;
        END IF;
        v_n := v_n + 1;
        RAISE NOTICE 'PASS [%] Baustein = Inline-Formel = %', r.label, v_new;
    END LOOP;
    RAISE NOTICE 'PASS [all] % Werte: Baustein und NOT-Form gleich der Inline-Formel', v_n;
END $$;
ROLLBACK;
