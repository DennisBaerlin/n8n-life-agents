-- tests/db/finance/test_fn_set_loan_future_rate.sql
-- Zins, der erst spaeter gilt (fn_set_loan, fn_loan_interest_switch): Solange eine offene, buchbare Rate den alten Zins traegt, lehnt
-- die fn ihn ab (interest_not_yet), die Raten davor rechnen richtig, und der Grundtext nennt Kredit, Satz und Tage. Mit Rate, Tag oder
-- Status zusammen geht ein Zins mit Stichtag nie (interest_alone): Beide Aufrufe laufen nacheinander.
-- Alle Daten relativ zu heute: m(k) = Monatserster in k Monaten.
BEGIN;

CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
-- laufender Kredit 120.000 EUR, 1,2 %, Rate 700 am Tag p_dom; erster Termin im Monat p_first
CREATE FUNCTION pg_temp.mk(p_name text, p_acc int, p_dom int, p_first int, p_more jsonb DEFAULT '{}') RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_first date := pg_temp.m(p_first) + p_dom - 1; v_old boolean := v_first < core.fn_today() - 90; r jsonb;
BEGIN
    r := finance.fn_create_loan(jsonb_build_object('name', p_name, 'lender', 'Buchenbank', 'original_amount', 120000,
        'disbursement_date', LEAST(pg_temp.m(p_first) - 1, core.fn_today()), 'interest_rate', 1.2, 'interest_rate_fixed_until', pg_temp.m(24),
        'monthly_annuity', 700, 'schedule_day_of_month', p_dom, 'first_payment_date', CASE WHEN v_old THEN pg_temp.m(1) + p_dom - 1 ELSE v_first END,
        'debit_account_id', p_acc) || p_more);
    -- damals angelegt: heute nimmt fn_create_loan so alte Raten nicht mehr an
    UPDATE finance.recurring_payments SET first_payment_date = v_first, valid_from = v_first WHERE v_old AND id = (r->>'recurring_payment_id')::int;
    RETURN (r->>'loan_id')::int;
END $$;
CREATE FUNCTION pg_temp.st(p_id int, p_more jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_set_loan(jsonb_build_object('loan_id', p_id) || p_more) $$;
CREATE FUNCTION pg_temp.chain(p_id int) RETURNS SETOF int LANGUAGE sql AS $$
    SELECT finance.fn_recurring_lineage(recurring_payment_id) FROM finance.loans WHERE id = p_id $$;
CREATE FUNCTION pg_temp.link(p_id int, p_due date) RETURNS int LANGUAGE sql AS $$
    SELECT finance.fn_recurring_current(recurring_payment_id, p_due) FROM finance.loans WHERE id = p_id $$;
CREATE FUNCTION pg_temp.book(p_id int, p_due date) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_book_loan_payment(jsonb_build_object('loan_id', l.id, 'loan_account_id', l.loan_account_id, 'debit_account_id', l.debit_account_id,
        'due_date', p_due, 'recurring_payment_id', pg_temp.link(p_id, p_due))) FROM finance.loans l WHERE l.id = p_id $$;
CREATE FUNCTION pg_temp.skip(p_id int, p_due date) RETURNS void LANGUAGE sql AS $$
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (pg_temp.link(p_id, p_due), p_due) $$;
-- Zins | Zinsbindung | Status | Kette: nach einer Ablehnung unveraendert
CREATE FUNCTION pg_temp.snap(p_id int) RETURNS text LANGUAGE sql AS $$
    SELECT (SELECT concat_ws('|', l.interest_rate, l.interest_rate_fixed_until, l.status, l.recurring_payment_id, l.name) FROM finance.loans l WHERE l.id = p_id)
        || COALESCE((SELECT string_agg(concat_ws(',', r.id, r.amount, r.status, r.valid_from, r.valid_to, r.schedule_day_of_month), ';' ORDER BY r.id)
              FROM finance.recurring_payments r WHERE r.id IN (SELECT pg_temp.chain(p_id))), '')
        || (SELECT count(*) FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id IN (SELECT pg_temp.chain(p_id))) $$;
-- zusammen genannt: abgelehnt, nichts geschrieben, der Grund nennt fuer den zweiten Aufruf Satz, Zinsbindung und den eigenen Stichtag;
-- danach der Aufruf ohne Zins (p_first) und der Zins allein. Rueckgabe {first, then}
CREATE FUNCTION pg_temp.two(p_id int, p_first jsonb, p_int jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; f jsonb; v_snap text := pg_temp.snap(p_id);
BEGIN
    r := pg_temp.st(p_id, p_first || p_int);
    IF r->>'code' IS DISTINCT FROM 'interest_alone' OR pg_temp.snap(p_id) IS DISTINCT FROM v_snap
       OR r->>'reason' NOT LIKE '%without interest_rate and interest_rate_fixed_until%' OR strpos(r->>'reason', 'effective_from ' || (p_int->>'effective_from')) = 0
       OR strpos(r->>'reason', 'interest_rate ' || (p_int->>'interest_rate')) = 0
       OR strpos(r->>'reason', 'interest_rate_fixed_until ' || (p_int->>'interest_rate_fixed_until')) = 0 THEN
        RAISE EXCEPTION 'FAIL zusammen genannt %: %', p_first || p_int, r; END IF;
    f := pg_temp.st(p_id, p_first || CASE WHEN p_first ? 'effective_from' THEN '{}' ELSE jsonb_build_object('effective_from', p_int->'effective_from') END);
    RETURN jsonb_build_object('first', f, 'then', pg_temp.st(p_id, p_int));
END $$;
CREATE FUNCTION pg_temp.rate(p_id int) RETURNS numeric LANGUAGE sql AS $$ SELECT interest_rate FROM finance.loans WHERE id = p_id $$;

DO $$
DECLARE
    a int; b int; i int; r jsonb; w jsonb; c jsonb; t date := core.fn_today(); v_snap text; v_remind date; v_want date; v_name text; n int := 0;
BEGIN
    a := (finance.fn_create_account('{"name":"__t_sfr_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;

    -- F1 Beispiel: ab m(0) 3,6 % und 900 EUR; die Raten bis m(0) tragen 1,2 %, erst m(1) traegt 3,6 %
    i := pg_temp.mk('__t_sfr_f1__', a, 1, -2);
    r := pg_temp.two(i, '{"monthly_annuity":900}', jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
    IF (r #>> '{first,ok}')::boolean IS DISTINCT FROM true OR r #>> '{then,code}' IS DISTINCT FROM 'interest_not_yet' OR pg_temp.rate(i) <> 1.2 THEN
        RAISE EXCEPTION 'FAIL F1 Zins und Rate: % | Zins %', r, pg_temp.rate(i); END IF;
    FOR c IN SELECT * FROM jsonb_array_elements('[[-2,120.00,119420.00],[-1,119.42,118839.42],[0,118.84,118058.26]]') LOOP
        r := pg_temp.book(i, pg_temp.m((c->>0)::int));
        IF (r->>'interest_portion')::numeric IS DISTINCT FROM (c->>1)::numeric OR (r->>'remaining_debt')::numeric IS DISTINCT FROM (c->>2)::numeric THEN
            RAISE EXCEPTION 'FAIL F1 Rate %: %', c, r; END IF;
        IF (c->>0)::int < 0 THEN   -- noch eine alte Rate offen: weiter abgelehnt
            w := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
            IF w->>'code' IS DISTINCT FROM 'interest_not_yet' THEN RAISE EXCEPTION 'FAIL F1 nach Rate %: %', c, w; END IF;
        END IF;
    END LOOP;
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 3.6 THEN RAISE EXCEPTION 'FAIL F1 alle gebucht: %', r; END IF;
    r := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id', i, 'due_date', pg_temp.m(1), 'recurring_payment_id', pg_temp.link(i, pg_temp.m(1))));
    IF (r->>'interest_portion')::numeric IS DISTINCT FROM 354.17 OR (r->>'remaining_debt')::numeric - (r->>'principal_amount')::numeric IS DISTINCT FROM 117512.43 THEN
        RAISE EXCEPTION 'FAIL F1 erste Rate mit 3,6 %%: %', r; END IF;

    -- F2 nur Zins: abgelehnt, nichts geschrieben, Text nennt Kredit, Satz, Stichtag und Erinnerungstag. Tag der letzten Rate mit altem
    --    Zins + 1, nie vor dem Stichtag: weniger als die halbe Periode nach dem Stichtag = alter Zins
    FOR c IN SELECT * FROM jsonb_array_elements('[[1,1],[3,3],[15,15],[16,0],[28,0]]') LOOP
        v_name := '__t_sfr_f2_' || (c->>0) || '__';
        i := pg_temp.mk(v_name, a, (c->>0)::int, 1);
        v_want := pg_temp.m(3) + (c->>1)::int;
        v_snap := pg_temp.snap(i);
        r := pg_temp.st(i, jsonb_build_object('interest_rate', '3,6', 'interest_rate_fixed_until', pg_temp.m(60), 'effective_from', pg_temp.m(3)));
        IF r->>'code' IS DISTINCT FROM 'interest_not_yet' OR (r->>'remind_on')::date IS DISTINCT FROM v_want OR pg_temp.snap(i) IS DISTINCT FROM v_snap
           OR r->>'reason' NOT LIKE '%Nothing was changed%' OR strpos(r->>'reason', v_name) = 0 OR strpos(r->>'reason', '3.6%') = 0
           OR strpos(r->>'reason', pg_temp.m(3)::text) = 0 OR strpos(r->>'reason', v_want::text) = 0 OR strpos(r->>'reason', pg_temp.m(60)::text) = 0 THEN
            RAISE EXCEPTION 'FAIL F2 Tag %: % | erwartet %', c->>0, r, v_want; END IF;
    END LOOP;

    -- F3 Quartalsrate: 28 bis 31 Tage nach dem Stichtag ist weniger als die halbe Periode
    i := pg_temp.mk('__t_sfr_f3__', a, 1, 1);
    UPDATE finance.recurring_payments SET schedule_interval = 3 WHERE id IN (SELECT pg_temp.chain(i));
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(3)));
    IF r->>'code' IS DISTINCT FROM 'interest_not_yet' OR (r->>'remind_on')::date IS DISTINCT FROM pg_temp.m(4) + 1 THEN RAISE EXCEPTION 'FAIL F3 Quartal: %', r; END IF;

    -- F4 Stichtag in 14 Monaten, ueber eine geplante Ratenaenderung hinweg; auch wenn nur die Raten vor der Aenderung offen sind
    i := pg_temp.mk('__t_sfr_f4__', a, 1, 1);
    PERFORM pg_temp.st(i, jsonb_build_object('monthly_annuity', 800, 'effective_from', pg_temp.m(5)));
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(14)));
    IF r->>'code' IS DISTINCT FROM 'interest_not_yet' OR (r->>'remind_on')::date IS DISTINCT FROM pg_temp.m(14) + 1 THEN RAISE EXCEPTION 'FAIL F4 14 Monate: %', r; END IF;
    PERFORM pg_temp.skip(i, pg_temp.m(k)) FROM generate_series(5, 14) k;
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(14)));
    IF r->>'code' IS DISTINCT FROM 'interest_not_yet' OR (r->>'remind_on')::date IS DISTINCT FROM pg_temp.m(14) THEN RAISE EXCEPTION 'FAIL F4 altes Glied offen: %', r; END IF;

    -- F5 fruehere Rate offen, spaetere gebucht: Stichtag erreicht, der Grund nennt die offene Rate; danach geht es
    i := pg_temp.mk('__t_sfr_f5__', a, 1, -1);
    PERFORM pg_temp.book(i, pg_temp.m(0));
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
    IF r->>'code' IS DISTINCT FROM 'interest_not_yet' OR strpos(r->>'reason', 'due ' || pg_temp.m(-1)) = 0 OR (r->>'remind_on')::date <= t
       OR r->>'reason' NOT LIKE '%book it%' OR r->>'reason' LIKE '%skip%' THEN   -- eine Kreditrate laesst sich nicht ueberspringen
        RAISE EXCEPTION 'FAIL F5 fruehere Rate offen: %', r; END IF;
    PERFORM pg_temp.book(i, pg_temp.m(-1));
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 3.6 THEN RAISE EXCEPTION 'FAIL F5 alles gebucht: %', r; END IF;

    -- F6 Abgleich nach der Faelligkeit: 1 bis 9 Tage danach ist sie noch buchbar, ab 10 Tagen nicht mehr; aelter als 90 Tage auch nicht
    FOR c IN SELECT * FROM jsonb_array_elements('[[1,true],[9,true],[10,false]]') LOOP
        b := (finance.fn_create_account(jsonb_build_object('name', '__t_sfr_giro_' || (c->>0) || '__', 'account_type', 'cash'))->>'account_id')::int;
        i := pg_temp.mk('__t_sfr_f6_' || (c->>0) || '__', b, 1, -1);
        PERFORM pg_temp.skip(i, pg_temp.m(0));
        UPDATE finance.accounts SET last_reconciled_at = pg_temp.m(-1) + (c->>0)::int WHERE id = b;
        r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
        IF (r->>'code' IS NOT DISTINCT FROM 'interest_not_yet') IS DISTINCT FROM (c->>1)::boolean OR (pg_temp.rate(i) = 1.2) IS DISTINCT FROM (c->>1)::boolean THEN
            RAISE EXCEPTION 'FAIL F6 Abgleich % Tage danach: %', c->>0, r; END IF;
        -- von Hand nicht buchbar: Der Grund schickt nicht ins Leere, erinnert wird, wenn der naechste Abgleich sie schliesst
        IF (c->>1)::boolean AND (r->>'reason' LIKE '%book it%' OR strpos(r->>'reason', 'bank statement') = 0
           OR (r->>'remind_on')::date IS DISTINCT FROM GREATEST(pg_temp.m(-1) + 10, t + 1) OR strpos(r->>'reason', r->>'remind_on') = 0) THEN
            RAISE EXCEPTION 'FAIL F6 Ausweg % Tage danach: %', c->>0, r; END IF;
    END LOOP;
    i := pg_temp.mk('__t_sfr_f6_alt__', a, 1, -4);
    PERFORM pg_temp.skip(i, pg_temp.m(k)) FROM generate_series(-3, 0) k;
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL F6 aelter als 90 Tage: %', r; END IF;

    -- F7 pausiert: spaeterer Stichtag abgelehnt, die neue Rate wird geplant; ohne oder mit erreichtem Tag wie bisher sofort
    i := pg_temp.mk('__t_sfr_f7__', a, 1, 1);
    PERFORM pg_temp.st(i, '{"status":"paused"}');
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(2)));
    IF r->>'code' IS DISTINCT FROM 'interest_not_yet' OR (r->>'remind_on')::date IS DISTINCT FROM pg_temp.m(2) THEN RAISE EXCEPTION 'FAIL F7 pausiert: %', r; END IF;
    r := pg_temp.two(i, '{"monthly_annuity":900}', jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(2)));
    IF (r #>> '{first,ok}')::boolean IS DISTINCT FROM true OR r #>> '{then,code}' IS DISTINCT FROM 'interest_not_yet' OR pg_temp.rate(i) <> 1.2 THEN RAISE EXCEPTION 'FAIL F7 pausiert mit Rate: %', r; END IF;
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', t));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 3.6 THEN RAISE EXCEPTION 'FAIL F7 pausiert, ab heute: %', r; END IF;

    -- F8 ohne Tag gilt der Zins sofort; keine alte Rate mehr offen -> auch vor dem Stichtag speicherbar
    i := pg_temp.mk('__t_sfr_f8__', a, 1, 1);
    r := pg_temp.st(i, '{"interest_rate":3.6}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 3.6 THEN RAISE EXCEPTION 'FAIL F8 ohne Tag: %', r; END IF;
    PERFORM pg_temp.skip(i, pg_temp.m(k)) FROM generate_series(1, 2) k;
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 2.4, 'effective_from', pg_temp.m(2)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 2.4 THEN RAISE EXCEPTION 'FAIL F8 keine alte Rate offen: %', r; END IF;

    -- F9 Zins und Rate nacheinander: Rate geplant, Zins und Zinsbindung unveraendert, der Grund nennt beide fuer die Erinnerung
    v_name := '__t_sfr_f9__';
    i := pg_temp.mk(v_name, a, 1, 1);
    r := pg_temp.two(i, '{"monthly_annuity":900}', jsonb_build_object('interest_rate', 3.6, 'interest_rate_fixed_until', pg_temp.m(60), 'effective_from', pg_temp.m(3)));
    IF (r #>> '{first,ok}')::boolean IS DISTINCT FROM true OR r #>> '{then,code}' IS DISTINCT FROM 'interest_not_yet' OR pg_temp.rate(i) <> 1.2
       OR strpos(r #>> '{then,reason}', v_name) = 0 OR strpos(r #>> '{then,reason}', '3.6%') = 0 OR strpos(r #>> '{then,reason}', pg_temp.m(60)::text) = 0
       OR (r #>> '{then,remind_on}')::date IS DISTINCT FROM pg_temp.m(3) + 1
       OR (SELECT interest_rate_fixed_until FROM finance.loans WHERE id = i) IS DISTINCT FROM pg_temp.m(24)
       OR (SELECT abs(x.amount) FROM finance.recurring_payments x WHERE x.id = pg_temp.link(i, pg_temp.m(3))) IS DISTINCT FROM 900
       OR (SELECT abs(x.amount) FROM finance.recurring_payments x WHERE x.id = pg_temp.link(i, pg_temp.m(3) - 1)) IS DISTINCT FROM 700 THEN
        RAISE EXCEPTION 'FAIL F9: % | %', r, pg_temp.snap(i); END IF;

    -- F10 Fortsetzen: erst laeuft der Kredit wieder, dann kommt der Zins; eine schon vor der Pause offene Rate behaelt den alten
    i := pg_temp.mk('__t_sfr_f10__', a, 1, 1);
    PERFORM pg_temp.st(i, '{"status":"paused"}');
    r := pg_temp.two(i, '{"status":"active","effective_from":""}', jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(3)));
    IF (r #>> '{first,ok}')::boolean IS DISTINCT FROM true OR r #>> '{then,code}' IS DISTINCT FROM 'interest_not_yet' THEN RAISE EXCEPTION 'FAIL F10 spaeter: %', r; END IF;
    FOREACH c IN ARRAY ARRAY['{"status":"active"}'::jsonb, '{"status":"active","schedule_day_of_month":20}', '{"status":"active","schedule_day_of_month":20,"monthly_annuity":900}'] LOOP
        n := n + 1;
        i := pg_temp.mk('__t_sfr_f10_' || n || '__', a, 1, -1);   -- m(-1) blieb vor der Pause offen
        PERFORM pg_temp.st(i, '{"status":"paused"}');
        UPDATE finance.recurring_payments SET paused_since = pg_temp.m(-1) + 9 WHERE id IN (SELECT pg_temp.chain(i));
        -- Stichtag in der Pause: Der Rat zu during_pause (ohne effective_from) haette den Zins sonst sofort gespeichert
        r := pg_temp.two(i, c || '{"effective_from":""}', jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
        IF (r #>> '{first,ok}')::boolean IS DISTINCT FROM true OR r #>> '{then,code}' IS DISTINCT FROM 'interest_not_yet' OR pg_temp.rate(i) <> 1.2
           OR (SELECT status::text FROM finance.loans WHERE id = i) <> 'active' THEN RAISE EXCEPTION 'FAIL F10 in der Pause %: %', c, r; END IF;
        r := pg_temp.book(i, pg_temp.m(-1));
        IF (r->>'interest_portion')::numeric IS DISTINCT FROM 120 THEN RAISE EXCEPTION 'FAIL F10 alte Rate %: %', c, r; END IF;
    END LOOP;
    i := pg_temp.mk('__t_sfr_f10b__', a, 1, 1);
    r := pg_temp.two(i, '{"status":"paused"}', jsonb_build_object('interest_rate', 3.6, 'effective_from', t));
    IF (r #>> '{first,ok}')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL F10 pausieren: %', r; END IF;

    -- F11 dieselbe Rate genannt ist keine Rate; derselbe Zins ist kein neuer Zins (Zinsbindung und Rate gehen durch)
    i := pg_temp.mk('__t_sfr_f11__', a, 1, 1);
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'monthly_annuity', 700, 'effective_from', pg_temp.m(3)));
    IF r->>'code' IS DISTINCT FROM 'interest_not_yet' THEN RAISE EXCEPTION 'FAIL F11 dieselbe Rate: %', r; END IF;
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 1.2, 'interest_rate_fixed_until', pg_temp.m(60), 'monthly_annuity', 900, 'effective_from', pg_temp.m(3)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT interest_rate_fixed_until FROM finance.loans WHERE id = i) IS DISTINCT FROM pg_temp.m(60) THEN
        RAISE EXCEPTION 'FAIL F11 derselbe Zins: %', r; END IF;

    -- F12 Kredit ohne Rate: spaeterer Stichtag wie pausiert; die erste Rate ab heute bringt ihren Zins mit
    i := pg_temp.mk('__t_sfr_f12__', a, 1, -1, '{"monthly_annuity":"","schedule_day_of_month":"","first_payment_date":"","status":"paused"}');
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(2)));
    IF r->>'code' IS DISTINCT FROM 'interest_not_yet' THEN RAISE EXCEPTION 'FAIL F12 ohne Rate: %', r; END IF;
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'monthly_annuity', 900, 'effective_from', pg_temp.m(2)));
    IF r->>'code' IS DISTINCT FROM 'interest_alone' THEN RAISE EXCEPTION 'FAIL F12 erste Rate spaeter: %', r; END IF;
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'monthly_annuity', 900, 'effective_from', t));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 3.6 THEN RAISE EXCEPTION 'FAIL F12 erste Rate heute: %', r; END IF;

    -- F13 die Rate am Stichtag ist schon gebucht: Der Rat, fuer die Rate einen spaeteren Tag zu nehmen, verschiebt den Zins nicht mit
    i := pg_temp.mk('__t_sfr_f13__', a, 1, 0);
    PERFORM pg_temp.book(i, pg_temp.m(0));
    r := pg_temp.two(i, '{"monthly_annuity":900}', jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
    IF (r #>> '{first,ok}')::boolean IS DISTINCT FROM false OR (r #>> '{then,ok}')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 3.6 THEN
        RAISE EXCEPTION 'FAIL F13 schon gebucht: %', r; END IF;
    i := pg_temp.mk('__t_sfr_f13b__', a, 1, 1);   -- mehrere geplante Aenderungen: auch hier zuerst trennen, dann fragen
    PERFORM pg_temp.st(i, jsonb_build_object('monthly_annuity', 800, 'effective_from', pg_temp.m(3)));
    PERFORM pg_temp.st(i, jsonb_build_object('monthly_annuity', 850, 'effective_from', pg_temp.m(5)));
    r := pg_temp.two(i, '{"monthly_annuity":900}', jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(4)));

    -- F14 der neue Tag holt eine Rate naeher an den Stichtag: sie traegt noch den alten Zins; F17 er beseitigt die letzte alte Rate
    i := pg_temp.mk('__t_sfr_f14__', a, 20, 1);
    PERFORM pg_temp.skip(i, pg_temp.m(1) + 19);
    r := pg_temp.two(i, '{"schedule_day_of_month":10}', jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(2)));
    IF (r #>> '{first,ok}')::boolean IS DISTINCT FROM true OR (r #>> '{then,remind_on}')::date IS DISTINCT FROM pg_temp.m(2) + 10 OR pg_temp.rate(i) <> 1.2 THEN
        RAISE EXCEPTION 'FAIL F14 neuer Tag: %', r; END IF;
    i := pg_temp.mk('__t_sfr_f17__', a, 10, 1);
    PERFORM pg_temp.skip(i, pg_temp.m(1) + 9);
    r := pg_temp.two(i, '{"schedule_day_of_month":20}', jsonb_build_object('interest_rate', 3.6, 'interest_rate_fixed_until', pg_temp.m(60), 'effective_from', pg_temp.m(2)));
    IF (r #>> '{then,ok}')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 3.6
       OR (SELECT interest_rate_fixed_until FROM finance.loans WHERE id = i) IS DISTINCT FROM pg_temp.m(60) THEN RAISE EXCEPTION 'FAIL F17 neuer Tag: %', r; END IF;

    -- F15 nur Zins, abgelehnt: Der Rat fuer den Rest des Aufrufs laesst auch die Zinsbindung weg
    i := pg_temp.mk('__t_sfr_f15__', a, 1, 1);
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'interest_rate_fixed_until', pg_temp.m(60), 'effective_from', pg_temp.m(3)));
    IF r->>'reason' NOT LIKE '%without interest_rate and interest_rate_fixed_until%' THEN RAISE EXCEPTION 'FAIL F15 nur Zins: %', r; END IF;

    -- F16 Zins und Rate sinken: Die kleinere Rate scheitert am alten Zins, der Grund nennt ihn und die Reihenfolge
    i := pg_temp.mk('__t_sfr_f16__', a, 1, 1, '{"interest_rate":4.8}');
    r := pg_temp.two(i, '{"monthly_annuity":400}', jsonb_build_object('interest_rate', 2.4, 'effective_from', pg_temp.m(3)));
    IF (r #>> '{first,interest}')::numeric IS DISTINCT FROM 480 OR r #>> '{first,reason}' NOT LIKE '%4.8%% interest%lower%first%'
       OR r #>> '{then,code}' IS DISTINCT FROM 'interest_not_yet' THEN RAISE EXCEPTION 'FAIL F16 sinkende Rate: %', r; END IF;

    -- F19 die hoehere Rate beginnt nach dem Zins: Gedeckt sein muss er an der naechsten offenen Rate, nicht an der alten vom Stichtag
    i := pg_temp.mk('__t_sfr_f19__', a, 1, 0, '{"original_amount":240000}');
    PERFORM pg_temp.book(i, pg_temp.m(0));
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
    IF (r->>'payment')::numeric IS DISTINCT FROM 700 OR (r->>'interest')::numeric IS DISTINCT FROM 718.62 THEN RAISE EXCEPTION 'FAIL F19 alte Rate: %', r; END IF;
    r := pg_temp.st(i, jsonb_build_object('monthly_annuity', 1300, 'effective_from', pg_temp.m(1)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL F19 neue Rate: %', r; END IF;
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 3.6 THEN RAISE EXCEPTION 'FAIL F19 Zins danach: %', r; END IF;
    r := pg_temp.st(i, '{"interest_rate":9}');
    IF (r->>'payment')::numeric IS DISTINCT FROM 1300 THEN RAISE EXCEPTION 'FAIL F19 auch die neue Rate deckt nicht: %', r; END IF;

    -- F20 eine ueberfaellige Rate ist noch buchbar und deckt den neuen Zins nicht, die geplante hoehere schon: erst sie erledigen
    i := pg_temp.mk('__t_sfr_f20__', a, 1, 0, '{"original_amount":240000}');
    r := pg_temp.st(i, jsonb_build_object('monthly_annuity', 1300, 'effective_from', pg_temp.m(1)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL F20 Vorbereitung: %', r; END IF;
    v_snap := pg_temp.snap(i);
    FOREACH c IN ARRAY ARRAY['{"interest_rate":3.6}'::jsonb, jsonb_build_object('interest_rate', 3.6, 'effective_from', pg_temp.m(0) - 20),
                             '{"interest_rate":3.6,"monthly_annuity":1400}'] LOOP
        r := pg_temp.st(i, c);
        IF (r->>'payment')::numeric IS DISTINCT FROM 700 OR (r->>'interest')::numeric IS DISTINCT FROM 720 OR (r->>'due_date')::date IS DISTINCT FROM pg_temp.m(0)
           OR pg_temp.snap(i) IS DISTINCT FROM v_snap THEN RAISE EXCEPTION 'FAIL F20 offene Rate %: %', c, r; END IF;
    END LOOP;
    IF t > pg_temp.m(0) AND r->>'reason' NOT LIKE '%still open%' THEN RAISE EXCEPTION 'FAIL F20 naechster Schritt: %', r; END IF;
    PERFORM pg_temp.book(i, pg_temp.m(0));
    r := pg_temp.st(i, '{"interest_rate":3.6}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) <> 3.6 THEN RAISE EXCEPTION 'FAIL F20 nach der Buchung: %', r; END IF;

    -- F21 geplante kleinere Rate deckt nicht: abgelehnt mit ihrem Tag, auch pausiert; ebenso pausiert mit geplanter hoeherer (zuerst laeuft die alte)
    FOREACH c IN ARRAY ARRAY['{"r":500,"z":3.0,"p":500,"m":3}'::jsonb, '{"r":1300,"z":3.6,"p":700,"m":1}'] LOOP
        i := pg_temp.mk('__t_sfr_f21_' || (c->>'r') || '__', a, 1, 1, '{"original_amount":240000}');
        r := pg_temp.st(i, jsonb_build_object('monthly_annuity', c->'r', 'effective_from', pg_temp.m(3)));
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL F21 Vorbereitung %: %', c, r; END IF;
        FOR n IN 1..2 LOOP
            v_snap := pg_temp.snap(i);
            r := pg_temp.st(i, jsonb_build_object('interest_rate', c->'z'));
            IF (r->>'payment')::numeric IS DISTINCT FROM (c->>'p')::numeric OR (r->>'due_date')::date IS DISTINCT FROM pg_temp.m((c->>'m')::int)
               OR r->>'reason' NOT LIKE '%first change the rate%' OR pg_temp.snap(i) IS DISTINCT FROM v_snap THEN
                RAISE EXCEPTION 'FAIL F21 % (Durchlauf %): %', c, n, r; END IF;
            r := pg_temp.st(i, '{"status":"paused"}');
        END LOOP;
        r := pg_temp.st(i, '{"interest_rate":2.0}');
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL F21 gedeckter Zins %: %', c, r; END IF;
    END LOOP;

    -- F22 nur ein Tag genannt: Der Grund laesst nachfragen, ob er auch fuer den Zins gilt, statt ihn wegzulassen
    r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'monthly_annuity', 900, 'effective_from', pg_temp.m(3)));
    IF r->>'reason' NOT LIKE '%ask the user first from which day the new interest applies%' THEN RAISE EXCEPTION 'FAIL F22: %', r; END IF;

    -- F23 erste Rate weit hinter dem Suchfenster (drei Monate): auch sie muss den neuen Zins decken
    i := pg_temp.mk('__t_sfr_f23__', a, 1, 5, '{"original_amount":240000}');
    v_snap := pg_temp.snap(i);
    r := pg_temp.st(i, '{"interest_rate":3.6}');
    IF (r->>'payment')::numeric IS DISTINCT FROM 700 OR (r->>'interest')::numeric IS DISTINCT FROM 720 OR (r->>'due_date')::date IS DISTINCT FROM pg_temp.m(5)
       OR pg_temp.snap(i) IS DISTINCT FROM v_snap THEN RAISE EXCEPTION 'FAIL F23 spaete erste Rate: %', r; END IF;
    r := pg_temp.st(i, '{"interest_rate":3.0}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL F23 gedeckter Zins: %', r; END IF;

    -- F24 hinter der zu kleinen Rate ist schon eine Aenderung geplant: Der Grund nennt den Umweg, und er fuehrt zum Ziel
    i := pg_temp.mk('__t_sfr_f24__', a, 1, 1, '{"original_amount":240000}');
    r := pg_temp.st(i, jsonb_build_object('monthly_annuity', 1300, 'effective_from', pg_temp.m(3)));
    r := pg_temp.st(i, '{"interest_rate":3.6}');
    IF r->>'reason' NOT LIKE '%planned for ' || pg_temp.m(3) || '%' THEN RAISE EXCEPTION 'FAIL F24 Umweg fehlt: %', r; END IF;
    FOREACH c IN ARRAY ARRAY[jsonb_build_object('monthly_annuity', 700, 'effective_from', pg_temp.m(3)), jsonb_build_object('monthly_annuity', 750, 'effective_from', pg_temp.m(1)),
                             jsonb_build_object('monthly_annuity', 1300, 'effective_from', pg_temp.m(3)), '{"interest_rate":3.6}'] LOOP
        r := pg_temp.st(i, c);
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL F24 Schritt %: %', c, r; END IF;
    END LOOP;

    -- F18 falsch erfasster Zins, richtig seit der Auszahlung bzw. seit vor der Eroeffnung zum Stichtag: davor gab es keinen alten Zins
    v_want := t + 8;
    IF extract(day FROM v_want) > 28 THEN v_want := (date_trunc('month', v_want) + interval '1 month')::date; END IF;
    FOREACH c IN ARRAY ARRAY['{}'::jsonb, '{"current_balance":110000,"disbursement_date":""}'::jsonb] LOOP
        i := pg_temp.mk('__t_sfr_f18_' || (c ? 'current_balance') || '__', a, 1, 1, jsonb_build_object('disbursement_date', t - 2,
                 'schedule_day_of_month', extract(day FROM v_want), 'first_payment_date', v_want) || c);
        r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', t));
        IF r->>'code' IS DISTINCT FROM 'interest_not_yet' THEN RAISE EXCEPTION 'FAIL F18 ab heute %: %', c, r; END IF;
        r := pg_temp.st(i, jsonb_build_object('interest_rate', 3.6, 'effective_from', t - 2));
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rate(i) IS DISTINCT FROM 3.6 THEN RAISE EXCEPTION 'FAIL F18 von Anfang an %: %', c, r; END IF;
    END LOOP;
    RAISE NOTICE 'PASS set_loan future rate';
END $$;
ROLLBACK;
