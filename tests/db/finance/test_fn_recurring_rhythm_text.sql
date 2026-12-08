-- tests/db/finance/test_fn_recurring_rhythm_text.sql
-- ============================================================
-- test_fn_recurring_rhythm_text -- Rhythmus-Text (fn_recurring_rhythm_text) und Vorschlags-Nachricht (fn_recurring_suggestion_text)
--   Sollwert ist immer der Katalog-Text ueber core.fn_ui_text mit demselben Key, nie ein abgetippter Satz; zusaetzlich
--   muss der Katalog den Key kennen (fn_ui_text gaebe sonst den Key selbst zurueck und der Vergleich waere wertlos).
--   Vorschlag: Titel je Art, Zeilen-Reihenfolge, Strecke bei Uebertrag, Art-Zeile, Quelle, Hinweise, Konto-Fallback.
-- ============================================================
BEGIN;
-- Test-Katalog (die Test-DB seedet keine Texte): je Sprache eigener Text, Platzhalter wie im echten Katalog
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT v.k, x.l, x.l || ':' || v.t, split_part(v.k, '.', 1) FROM (VALUES
    ('finance.bank_todo.rhythm_month', 'month {day}'), ('finance.bank_todo.rhythm_month_last', 'last'),
    ('finance.bank_todo.rhythm_month_second_last', 'second_last'), ('finance.bank_todo.rhythm_monthly', 'monthly'),
    ('finance.bank_todo.rhythm_other', 'other {n} {unit}'), ('finance.enum.schedule_unit.day', 'unit_day'),
    ('finance.enum.schedule_unit.year', 'unit_year'), ('finance.recurring_suggest.rhythm_quarterly', 'quarterly'),
    ('finance.recurring_suggest.rhythm_half_yearly', 'half_yearly'), ('finance.recurring_suggest.rhythm_months', 'months {n}'),
    ('finance.recurring_suggest.rhythm_yearly', 'yearly'), ('finance.recurring_suggest.rhythm_weekly', 'weekly'),
    ('finance.recurring_suggest.rhythm_weeks', 'weeks {n}'),
    ('finance.recurring_suggest.title_income', 'title_income'), ('finance.recurring_suggest.title_expense', 'title_expense'),
    ('finance.recurring_suggest.title_transfer', 'title_transfer'), ('finance.recurring_suggest.label_kind', 'kind'),
    ('finance.recurring_suggest.route', '{from} > {to}'), ('finance.recurring_suggest.source_statement', 'src_statement'),
    ('finance.recurring_suggest.source_export', 'src_export'), ('finance.recurring_suggest.note_assumed', 'note_assumed'),
    ('finance.recurring_suggest.note_check', 'note_check'), ('finance.enum.recurring_kind.salary', 'salary'),
    ('finance.recurring_suggest.msg_accepted', 'accepted {date}'), ('finance.recurring_suggest.msg_declined', 'declined'),
    ('finance.recurring_suggest.msg_failed', 'failed {reason}'), ('finance.recurring_suggest.reason_failed', 'reason'),
    ('finance.recurring_suggest.owner_notice', 'notice {member} {name} {amount} {rhythm} {date} {account}'),
    ('core.label.name', 'name'), ('core.label.amount', 'amount'), ('finance.label.rhythm', 'rhythm'),
    ('finance.label.first_payment', 'first'), ('finance.label.account', 'account')) v(k, t)
CROSS JOIN (VALUES ('de'), ('en')) x(l)
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
-- Katalog-Text, der den Key wirklich kennt
CREATE FUNCTION pg_temp.ui(p_key text, p_lang text, p_params jsonb DEFAULT '{}'::jsonb)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE v text := core.fn_ui_text(p_key, p_lang, p_params);
BEGIN
    IF v = p_key THEN RAISE EXCEPTION 'SETUP Katalog kennt % (%) nicht', p_key, p_lang; END IF;
    RETURN v;
END $$;
-- Zeile n einer mehrzeiligen Nachricht
CREATE FUNCTION pg_temp.line(p_t text, p_n int) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT (string_to_array(p_t, E'\n'))[p_n];
$$;
CREATE FUNCTION pg_temp.lines(p_t text) RETURNS int LANGUAGE sql IMMUTABLE AS $$
    SELECT array_length(string_to_array(p_t, E'\n'), 1);
$$;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_lang TEXT;
    v_c    RECORD;
    v_got  TEXT;
    v_exp  TEXT;
    v_base JSONB;
    v_t    TEXT;
    v_rh   TEXT;
BEGIN
    -- ---------- R: jeder Zweig von fn_recurring_rhythm_text, in zwei Sprachen ----------
    FOREACH v_lang IN ARRAY ARRAY['de', 'en'] LOOP
        FOR v_c IN SELECT * FROM (VALUES
            ('R1 fester Tag',      'month', 1,    15,   'finance.bank_todo.rhythm_month',               '{"day":"15"}'::jsonb),
            ('R1b Intervall NULL', 'month', NULL, 15,   'finance.bank_todo.rhythm_month',               '{"day":"15"}'::jsonb),
            ('R2 Monatsletzter',   'month', 1,    -1,   'finance.bank_todo.rhythm_month_last',          '{}'::jsonb),
            ('R3 vorletzter Tag',  'month', 1,    -2,   'finance.bank_todo.rhythm_month_second_last',   '{}'::jsonb),
            ('R4 monatlich',       'month', 1,    NULL, 'finance.bank_todo.rhythm_monthly',             '{}'::jsonb),
            ('R5 Quartal',         'month', 3,    15,   'finance.recurring_suggest.rhythm_quarterly',   '{}'::jsonb),
            ('R6 Halbjahr',        'month', 6,    NULL, 'finance.recurring_suggest.rhythm_half_yearly', '{}'::jsonb),
            ('R7 n Monate',        'month', 2,    15,   'finance.recurring_suggest.rhythm_months',      '{"n":"2"}'::jsonb),
            ('R8 Jahr',            'year',  1,    NULL, 'finance.recurring_suggest.rhythm_yearly',      '{}'::jsonb),
            ('R9 Woche',           'week',  1,    NULL, 'finance.recurring_suggest.rhythm_weekly',      '{}'::jsonb),
            ('R10 n Wochen',       'week',  2,    NULL, 'finance.recurring_suggest.rhythm_weeks',       '{"n":"2"}'::jsonb)
        ) x(tag, unit, iv, dom, key, params) LOOP
            v_got := finance.fn_recurring_rhythm_text(v_c.unit, v_c.iv, v_c.dom, v_lang);
            v_exp := pg_temp.ui(v_c.key, v_lang, v_c.params);
            IF v_got IS DISTINCT FROM v_exp THEN RAISE EXCEPTION 'FAIL [% %]: got "%" want "%"', v_c.tag, v_lang, v_got, v_exp; END IF;
        END LOOP;
        -- sonstige: alle n <Einheit>, Einheit aus dem Enum-Katalog
        v_got := finance.fn_recurring_rhythm_text('year', 2, NULL, v_lang);
        v_exp := pg_temp.ui('finance.bank_todo.rhythm_other', v_lang,
                            jsonb_build_object('n', '2', 'unit', pg_temp.ui('finance.enum.schedule_unit.year', v_lang)));
        IF v_got IS DISTINCT FROM v_exp THEN RAISE EXCEPTION 'FAIL [R11 sonstige Jahr %]: got "%" want "%"', v_lang, v_got, v_exp; END IF;
        v_got := finance.fn_recurring_rhythm_text('day', 10, NULL, v_lang);
        v_exp := pg_temp.ui('finance.bank_todo.rhythm_other', v_lang,
                            jsonb_build_object('n', '10', 'unit', pg_temp.ui('finance.enum.schedule_unit.day', v_lang)));
        IF v_got IS DISTINCT FROM v_exp THEN RAISE EXCEPTION 'FAIL [R12 sonstige Tag %]: got "%" want "%"', v_lang, v_got, v_exp; END IF;
    END LOOP;
    -- Sprache wird durchgereicht (sonst waeren alle de/en-Vergleiche oben trivial gleich)
    IF finance.fn_recurring_rhythm_text('year', 1, NULL, 'de') = finance.fn_recurring_rhythm_text('year', 1, NULL, 'en') THEN
        RAISE EXCEPTION 'FAIL [R13 Sprache]'; END IF;
    RAISE NOTICE 'PASS [R1-R13] Rhythmus-Text je Zweig';

    -- ---------- S: Vorschlags-Nachricht (offer) ----------
    v_base := jsonb_build_object('name', '__test_rs_name__', 'entity_type', 'recurring_payment', 'direction', 'expense',
        'amount', 100, 'currency', 'EUR', 'unit', 'month', 'interval', 1, 'dom', 15, 'start', (T + 10)::text,
        'account', '__test_rs_acct__', 'account_label', '__test_rs_label__');
    v_rh := pg_temp.ui('finance.bank_todo.rhythm_month', 'de', '{"day":"15"}');

    -- S1 Ausgabe aus Kontoauszug: Titel, fuenf Feldzeilen in Karten-Reihenfolge, Leerzeile, Quelle; keine Art, kein Hinweis
    v_t := finance.fn_recurring_suggestion_text('offer', v_base, 'de');
    IF pg_temp.lines(v_t) <> 8 THEN RAISE EXCEPTION 'FAIL [S1 Zeilenzahl]: %', v_t; END IF;
    IF pg_temp.line(v_t, 1) <> pg_temp.ui('finance.recurring_suggest.title_expense', 'de') THEN RAISE EXCEPTION 'FAIL [S1a Titel Ausgabe]: %', v_t; END IF;
    IF pg_temp.line(v_t, 2) <> '• ' || pg_temp.ui('core.label.name', 'de') || ': __test_rs_name__'
       OR pg_temp.line(v_t, 3) <> '• ' || pg_temp.ui('core.label.amount', 'de') || ': ' || core.fn_fmt_money(100, 'EUR', 'de')
       OR pg_temp.line(v_t, 4) <> '• ' || pg_temp.ui('finance.label.rhythm', 'de') || ': ' || v_rh
       OR pg_temp.line(v_t, 5) <> '• ' || pg_temp.ui('finance.label.first_payment', 'de') || ': ' || core.fn_fmt_date(T + 10, 'de')
       OR pg_temp.line(v_t, 6) <> '• ' || pg_temp.ui('finance.label.account', 'de') || ': __test_rs_label__' THEN
        RAISE EXCEPTION 'FAIL [S1b Feldreihenfolge]: %', v_t; END IF;
    IF pg_temp.line(v_t, 7) <> '' OR pg_temp.line(v_t, 8) <> pg_temp.ui('finance.recurring_suggest.source_statement', 'de') THEN
        RAISE EXCEPTION 'FAIL [S1c Quelle Kontoauszug]: %', v_t; END IF;
    RAISE NOTICE 'PASS [S1] Ausgabe, Feldreihenfolge, Quelle Kontoauszug';

    -- S2 Einnahme aus Export mit Art und angenommenem Rhythmus
    v_t := finance.fn_recurring_suggestion_text('offer', v_base || jsonb_build_object('direction', 'income', 'recurring_kind', 'salary',
        'origin_kind', 'export', 'confidence', 'confirm', 'rhythm_assumed', true), 'de');
    IF pg_temp.lines(v_t) <> 10 THEN RAISE EXCEPTION 'FAIL [S2 Zeilenzahl]: %', v_t; END IF;
    IF pg_temp.line(v_t, 1) <> pg_temp.ui('finance.recurring_suggest.title_income', 'de') THEN RAISE EXCEPTION 'FAIL [S2a Titel Einnahme]: %', v_t; END IF;
    IF pg_temp.line(v_t, 7) <> '• ' || pg_temp.ui('finance.recurring_suggest.label_kind', 'de') || ': '
                                    || pg_temp.ui('finance.enum.recurring_kind.salary', 'de') THEN RAISE EXCEPTION 'FAIL [S2b Art-Zeile nach Konto]: %', v_t; END IF;
    IF pg_temp.line(v_t, 8) <> '' OR pg_temp.line(v_t, 9) <> pg_temp.ui('finance.recurring_suggest.source_export', 'de') THEN
        RAISE EXCEPTION 'FAIL [S2c Quelle Export]: %', v_t; END IF;
    IF pg_temp.line(v_t, 10) <> pg_temp.ui('finance.recurring_suggest.note_assumed', 'de') THEN RAISE EXCEPTION 'FAIL [S2d note_assumed]: %', v_t; END IF;
    -- leere Art zaehlt wie keine
    IF pg_temp.lines(finance.fn_recurring_suggestion_text('offer', v_base || '{"recurring_kind":""}'::jsonb, 'de')) <> 8 THEN
        RAISE EXCEPTION 'FAIL [S2e leere Art]'; END IF;
    RAISE NOTICE 'PASS [S2] Einnahme, Art, Quelle Export, note_assumed';

    -- S3 Uebertrag: Titel Uebertrag, Konto-Zeile ist die Strecke, ungesicherte Erkennung -> note_check
    v_t := finance.fn_recurring_suggestion_text('offer', v_base || jsonb_build_object('entity_type', 'recurring_transfer',
        'to_account', '__test_rs_to__', 'from_account_label', '__test_rs_from_label__', 'to_account_label', '__test_rs_to_label__',
        'confidence', 'confirm', 'rhythm_assumed', false), 'de');
    IF pg_temp.line(v_t, 1) <> pg_temp.ui('finance.recurring_suggest.title_transfer', 'de') THEN RAISE EXCEPTION 'FAIL [S3a Titel Uebertrag]: %', v_t; END IF;
    IF pg_temp.line(v_t, 6) <> '• ' || pg_temp.ui('finance.label.account', 'de') || ': '
            || pg_temp.ui('finance.recurring_suggest.route', 'de', '{"from":"__test_rs_from_label__","to":"__test_rs_to_label__"}') THEN
        RAISE EXCEPTION 'FAIL [S3b Strecke]: %', v_t; END IF;
    IF pg_temp.lines(v_t) <> 9 OR pg_temp.line(v_t, 9) <> pg_temp.ui('finance.recurring_suggest.note_check', 'de') THEN
        RAISE EXCEPTION 'FAIL [S3c note_check]: %', v_t; END IF;
    -- confidence ohne confirm: kein Hinweis
    IF pg_temp.lines(finance.fn_recurring_suggestion_text('offer', v_base || '{"confidence":"high"}'::jsonb, 'de')) <> 8 THEN
        RAISE EXCEPTION 'FAIL [S3d kein Hinweis ohne confirm]'; END IF;
    RAISE NOTICE 'PASS [S3] Uebertrag, Strecke, note_check';

    -- S4 Konto-Fallback ohne Label: Label des aktiven Kontos dieses Namens (unbekannter Name -> der Name selbst)
    v_t := finance.fn_recurring_suggestion_text('offer', v_base - 'account_label', 'de');
    IF pg_temp.line(v_t, 6) <> '• ' || pg_temp.ui('finance.label.account', 'de') || ': ' || finance.fn_account_label_by_name('__test_rs_acct__') THEN
        RAISE EXCEPTION 'FAIL [S4a Konto-Fallback]: %', v_t; END IF;
    v_t := finance.fn_recurring_suggestion_text('offer', v_base - 'account_label' || jsonb_build_object('entity_type', 'recurring_transfer',
        'to_account', '__test_rs_to__'), 'de');
    IF pg_temp.line(v_t, 6) <> '• ' || pg_temp.ui('finance.label.account', 'de') || ': '
            || pg_temp.ui('finance.recurring_suggest.route', 'de', jsonb_build_object('from', finance.fn_account_label_by_name('__test_rs_acct__'),
                                                                                       'to', finance.fn_account_label_by_name('__test_rs_to__'))) THEN
        RAISE EXCEPTION 'FAIL [S4b Strecken-Fallback]: %', v_t; END IF;
    RAISE NOTICE 'PASS [S4] Konto-Fallback';

    -- ---------- E: Ergebnis-Texte nach dem Tipp und Owner-Hinweis ----------
    IF finance.fn_recurring_suggestion_text('accepted', v_base, 'de')
       <> pg_temp.ui('finance.recurring_suggest.msg_accepted', 'de', jsonb_build_object('date', core.fn_fmt_date(T + 10, 'de'))) THEN
        RAISE EXCEPTION 'FAIL [E1 accepted]'; END IF;
    IF finance.fn_recurring_suggestion_text('declined', v_base, 'de') <> pg_temp.ui('finance.recurring_suggest.msg_declined', 'de') THEN
        RAISE EXCEPTION 'FAIL [E2 declined]'; END IF;
    IF finance.fn_recurring_suggestion_text('failed', v_base, 'de')
       <> pg_temp.ui('finance.recurring_suggest.msg_failed', 'de', jsonb_build_object('reason', pg_temp.ui('finance.recurring_suggest.reason_failed', 'de'))) THEN
        RAISE EXCEPTION 'FAIL [E3 failed Standard-Grund]'; END IF;
    IF finance.fn_recurring_suggestion_text('owner_notice', v_base || '{"member":"__test_rs_member__"}'::jsonb, 'de')
       <> pg_temp.ui('finance.recurring_suggest.owner_notice', 'de', jsonb_build_object('member', '__test_rs_member__', 'name', '__test_rs_name__',
            'amount', core.fn_fmt_money(100, 'EUR', 'de'), 'rhythm', v_rh, 'date', core.fn_fmt_date(T + 10, 'de'), 'account', '__test_rs_label__')) THEN
        RAISE EXCEPTION 'FAIL [E4 owner_notice]'; END IF;
    RAISE NOTICE 'PASS [E1-E4] Ergebnis-Texte';
END $$;
ROLLBACK;
