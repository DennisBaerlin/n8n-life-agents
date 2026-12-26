-- tests/db/finance/test_prop_owned_rhythm_keeps_day.sql
-- Neuer Rhythmus einer Versicherung oder Vorsorge ohne genannten Abbuchungstag (fn_change_owned_recurring): "ab Maerz" (der Erste) heisst
-- ab diesem Monat am bisherigen Tag, ein genau genannter anderer Tag ist die erste Abbuchung. Der Tag steht oft nur in
-- first_payment_date (schedule_day_of_month NULL). Feste Daten in der Zukunft: Tag 29 bis 31 und der Februar gehoeren zum Fall.
BEGIN;

CREATE FUNCTION pg_temp.mk(p_name text, p_acc int, p_first date, p_unit text, p_n int, p_dom int) RETURNS int LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
    r := finance.fn_create_insurance(jsonb_strip_nulls(jsonb_build_object('name', p_name, 'premium_amount', 20,
        'schedule_unit', p_unit, 'schedule_interval', p_n, 'schedule_day_of_month', p_dom, 'valid_from', '2030-01-01', 'first_payment_date', p_first,
        'debit_account_id', p_acc)));
    IF r->>'recurring_payment_id' IS NULL THEN RAISE EXCEPTION 'FAIL Setup %: %', p_name, r; END IF;
    RETURN (r->>'recurring_payment_id')::int;
END $$;
CREATE FUNCTION pg_temp.due(p_rp int, p_to date) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(to_char(o.due_date, 'YY-MM-DD') || '=' || abs(r.amount)::int, ' ' ORDER BY o.due_date)
      FROM finance.fn_recurring_due_open('2031-01-01', p_to) o JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
     WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp)) $$;

DO $$
DECLARE
    a int; rp int; r jsonb; c record; v text; n int := 0;
    d date := (date_trunc('month', core.fn_today() - 40) + interval '11 days')::date;   -- ein 12., gut einen Monat her
BEGIN
    a := (finance.fn_create_account('{"name":"__t_prk_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
    FOR c IN SELECT * FROM (VALUES
        -- Name, erste Zahlung, Einheit, Intervall, fester Tag | neu: Tag genannt ab, Intervall, Einheit, Tag | bis, Termine, effective_from
        ('Monat zu Quartal',      '2031-01-12', 'month', 1, NULL, '2031-03-01', 3, 'month', NULL, '2031-07-31', '31-01-12=20 31-02-12=20 31-03-12=60 31-06-12=60', '2031-03-12'),
        ('gespeicherter Tag',     '2031-01-12', 'month', 1, 12,   '2031-03-01', 3, 'month', NULL, '2031-07-31', '31-01-12=20 31-02-12=20 31-03-12=60 31-06-12=60', '2031-03-12'),
        ('genauer Tag',           '2031-01-12', 'month', 1, NULL, '2031-03-15', 3, 'month', NULL, '2031-07-31', '31-01-12=20 31-02-12=20 31-03-12=20 31-03-15=60 31-06-15=60', '2031-03-15'),
        ('genauer Tag, fest 12',  '2031-01-12', 'month', 1, 12,   '2031-03-15', 3, 'month', NULL, '2031-07-31', '31-01-12=20 31-02-12=20 31-03-12=20 31-03-15=60 31-06-15=60', '2031-03-15'),
        ('genauer Tag statt 31',  '2031-01-31', 'month', 1, NULL, '2031-03-15', 3, 'month', NULL, '2031-07-31', '31-01-31=20 31-02-28=20 31-03-15=60 31-06-15=60', '2031-03-15'),
        ('genauer Tag statt -1',  '2031-01-31', 'month', 1, -1,   '2031-03-15', 3, 'month', NULL, '2031-07-31', '31-01-31=20 31-02-28=20 31-03-15=60 31-06-15=60', '2031-03-15'),
        ('Tag dazugesagt',        '2031-01-12', 'month', 1, NULL, '2031-03-01', 3, 'month', 20,   '2031-07-31', '31-01-12=20 31-02-12=20 31-03-20=60 31-06-20=60', '2031-03-01'),
        ('schon am Ersten',       '2031-01-01', 'month', 1, NULL, '2031-03-01', 3, 'month', NULL, '2031-07-31', '31-01-01=20 31-02-01=20 31-03-01=60 31-06-01=60', '2031-03-01'),
        ('Monat zu Jahr',         '2031-01-12', 'month', 1, NULL, '2031-03-01', 1, 'year',  NULL, '2032-04-30', '31-01-12=20 31-02-12=20 31-03-12=60 32-03-12=60', '2031-03-12'),
        ('Jahr zu Monat',         '2031-01-12', 'year',  1, NULL, '2031-04-01', 1, 'month', NULL, '2031-06-30', '31-01-12=20 31-04-12=60 31-05-12=60 31-06-12=60', '2031-04-12'),
        ('Quartal zu Monat',      '2031-01-12', 'month', 3, NULL, '2031-03-01', 1, 'month', NULL, '2031-05-31', '31-01-12=20 31-03-12=60 31-04-12=60 31-05-12=60', '2031-03-12'),
        ('Tag 31, Februar',       '2033-01-31', 'month', 1, NULL, '2033-02-01', 3, 'month', NULL, '2033-08-31', '33-01-31=20 33-02-28=60 33-05-31=60 33-08-31=60', '2033-02-28'),
        ('Tag 30',                '2031-01-30', 'month', 1, NULL, '2031-03-01', 3, 'month', NULL, '2031-07-31', '31-01-30=20 31-02-28=20 31-03-30=60 31-06-30=60', '2031-03-30'),
        ('Tag 29, Februar',       '2033-01-29', 'month', 1, NULL, '2033-02-01', 3, 'month', NULL, '2033-06-30', '33-01-29=20 33-02-28=60 33-05-28=60', '2033-02-28'),
        ('Monatsletzter',         '2031-01-31', 'month', 1, -1,   '2031-04-01', 3, 'month', NULL, '2031-07-31', '31-01-31=20 31-02-28=20 31-03-31=20 31-04-30=60 31-07-31=60', '2031-04-30'),
        ('Woche zu Monat',        '2031-01-06', 'week',  2, NULL, '2031-02-01', 1, 'month', NULL, '2031-03-31', '31-01-06=20 31-01-20=20 31-02-01=60 31-03-01=60', '2031-02-01')
      ) x(name, first, unit, iv, dom, eff, n_iv, n_unit, n_dom, until, want, want_eff) LOOP
        n := n + 1;
        rp := pg_temp.mk('__t_prk_' || n || '__', a, c.first::date, c.unit, c.iv, c.dom);
        r := finance.fn_change_owned_recurring(rp, c.eff::date, -60, c.n_iv::smallint, c.n_unit::finance.schedule_unit, c.n_dom::smallint);
        v := pg_temp.due((r->>'recurring_payment_id')::int, c.until::date);
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR v IS DISTINCT FROM c.want OR r->>'effective_from' IS DISTINCT FROM c.want_eff THEN
            RAISE EXCEPTION 'FAIL Rhythmus %: % | ist % | soll % ab %', c.name, r, v, c.want, c.want_eff; END IF;
    END LOOP;

    -- in place: erst nur der Betrag ab Maerz, dann doch vierteljaehrlich, mit und ohne Datum; danach zurueck auf den alten Stand
    FOREACH v IN ARRAY ARRAY['2031-03-01', ''] LOOP
        n := n + 1;
        rp := pg_temp.mk('__t_prk_' || n || '__', a, '2031-01-12', 'month', 1, NULL);
        r := finance.fn_change_owned_terms(rp, '2031-03-01', -25, NULL, NULL, NULL);
        r := finance.fn_change_owned_terms((r->>'recurring_payment_id')::int, NULLIF(v, '')::date, -60, 3::smallint, 'month', NULL);
        IF pg_temp.due((r->>'recurring_payment_id')::int, '2031-07-31') IS DISTINCT FROM '31-01-12=20 31-02-12=20 31-03-12=60 31-06-12=60' THEN
            RAISE EXCEPTION 'FAIL in place (Datum "%"): % | %', v, r, pg_temp.due((r->>'recurring_payment_id')::int, '2031-07-31'); END IF;
        r := finance.fn_change_owned_terms((r->>'recurring_payment_id')::int, NULL, -20, 1::smallint, 'month', NULL);
        IF (SELECT count(*) FROM finance.fn_recurring_lineage((r->>'recurring_payment_id')::int)) <> 1
           OR pg_temp.due((r->>'recurring_payment_id')::int, '2031-04-30') IS DISTINCT FROM '31-01-12=20 31-02-12=20 31-03-12=20 31-04-12=20' THEN
            RAISE EXCEPTION 'FAIL zuruecknehmen (Datum "%"): % | %', v, r, pg_temp.due((r->>'recurring_payment_id')::int, '2031-04-30'); END IF;
    END LOOP;

    -- in place mit genanntem Tag: der erste Termin liegt im Monat der geplanten Aenderung, nicht erst nach dem alten Termin
    n := n + 1;
    rp := pg_temp.mk('__t_prk_' || n || '__', a, '2031-01-20', 'month', 1, NULL);
    r := finance.fn_change_owned_terms(rp, '2031-03-01', -25, NULL, NULL, NULL);
    r := finance.fn_change_owned_terms((r->>'recurring_payment_id')::int, NULL, -240, 1::smallint, 'year', 15::smallint);
    IF pg_temp.due((r->>'recurring_payment_id')::int, '2032-02-28') IS DISTINCT FROM '31-01-20=20 31-02-20=20 31-03-15=240' THEN
        RAISE EXCEPTION 'FAIL in place mit Tag: % | %', r, pg_temp.due((r->>'recurring_payment_id')::int, '2032-02-28'); END IF;

    -- gekuendigt und wieder aktiv mit kuerzerem Rhythmus, ohne Datum: der naechste faellige Termin bleibt der erste
    n := n + 1;
    rp := pg_temp.mk('__t_prk_' || n || '__', a, d, 'month', 3, NULL);
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (rp, d);
    PERFORM finance.fn_set_recurring_chain_end(rp, core.fn_today() - 20);
    UPDATE finance.insurances SET status = 'cancelled' WHERE recurring_payment_id = finance.fn_recurring_lineage_head(rp);
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', (SELECT id FROM finance.insurances WHERE name = '__t_prk_' || n || '__'), 'status', 'active', 'premium_amount', 20,
        'schedule_unit', 'month', 'schedule_interval', 1));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'first_due')::date IS DISTINCT FROM (d + interval '3 months')::date THEN
        RAISE EXCEPTION 'FAIL wieder aktiv, kuerzerer Rhythmus: % | soll %', r, (d + interval '3 months')::date; END IF;

    -- Tag 30 genannt, fester Tag 12: laesst sich nicht als fester Tag speichern -> Grund statt falscher erster Abbuchung
    n := n + 1;
    rp := pg_temp.mk('__t_prk_' || n || '__', a, '2031-01-12', 'month', 1, 12);
    r := finance.fn_change_owned_recurring(rp, '2031-03-30', -60, 3::smallint, 'month', NULL);
    IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' IS NULL THEN RAISE EXCEPTION 'FAIL Tag 30 genannt: %', r; END IF;

    -- Vertrag endet vor dem bisherigen Tag: keine wirkungslose Aenderung, sondern ein Grund
    n := n + 1;
    rp := pg_temp.mk('__t_prk_' || n || '__', a, '2031-01-12', 'month', 1, NULL);
    PERFORM finance.fn_set_recurring_chain_end(rp, '2031-03-06');
    r := finance.fn_change_owned_recurring(rp, '2031-03-01', -60, 3::smallint, 'month', NULL);
    IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' IS NULL THEN RAISE EXCEPTION 'FAIL Ende vor dem Tag: %', r; END IF;
    RAISE NOTICE 'PASS rhythm keeps day';
END $$;
ROLLBACK;
