-- tests/db/finance/test_fn_change_owned_terms.sql
-- Geplante Aenderung korrigieren, ueber alle drei Besitzer (fn_set_loan, fn_set_insurance, fn_set_pension): fn_change_owned_terms,
-- fn_recurring_change_target, fn_recurring_later_planned. Alle Daten relativ zu heute: m(k) = Monatserster in k Monaten.
BEGIN;

CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
-- je Besitzer eine Zahlung ueber p_amt ab m(1), monatlich am 1.
CREATE FUNCTION pg_temp.mk(p_kind text, p_name text, p_acc int, p_amt int) RETURNS int LANGUAGE sql AS $$
    SELECT CASE p_kind
        WHEN 'loan' THEN (finance.fn_create_loan(jsonb_build_object('name', p_name, 'lender', 'Buchenbank', 'current_balance', 1000, 'interest_rate', 1.2,
            'monthly_annuity', p_amt, 'schedule_day_of_month', 1, 'first_payment_date', pg_temp.m(1), 'debit_account_id', p_acc))->>'loan_id')::int
        WHEN 'insurance' THEN (finance.fn_create_insurance(jsonb_build_object('name', p_name, 'premium_amount', p_amt, 'schedule_unit', 'month',
            'valid_from', pg_temp.m(-2), 'first_payment_date', pg_temp.m(1), 'debit_account_id', p_acc))->>'insurance_id')::int
        ELSE (finance.fn_create_pension(jsonb_build_object('name', p_name, 'pension_type', 'private', 'contribution_amount', p_amt,
            'schedule_unit', 'month', 'first_payment_date', pg_temp.m(1), 'debit_account_id', p_acc))->>'pension_id')::int END $$;
CREATE FUNCTION pg_temp.setx(p_kind text, p_id int, p_amt numeric, p_eff date DEFAULT NULL, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
    SELECT CASE p_kind
        WHEN 'loan'      THEN finance.fn_set_loan(jsonb_strip_nulls(jsonb_build_object('loan_id', p_id, 'monthly_annuity', p_amt, 'effective_from', p_eff)) || p_more)
        WHEN 'insurance' THEN finance.fn_set_insurance(jsonb_strip_nulls(jsonb_build_object('insurance_id', p_id, 'premium_amount', p_amt, 'effective_from', p_eff)) || p_more)
        ELSE finance.fn_set_pension(jsonb_strip_nulls(jsonb_build_object('pension_id', p_id, 'contribution_amount', p_amt, 'effective_from', p_eff)) || p_more) END $$;
CREATE FUNCTION pg_temp.rp(p_kind text, p_id int) RETURNS int LANGUAGE sql AS $$
    SELECT CASE p_kind WHEN 'loan' THEN (SELECT recurring_payment_id FROM finance.loans WHERE id = p_id)
                       WHEN 'insurance' THEN (SELECT recurring_payment_id FROM finance.insurances WHERE id = p_id)
                       ELSE (SELECT recurring_payment_id FROM finance.pension WHERE id = p_id) END $$;
-- faellige Betraege der Monate 1 bis 7, z. B. „20 20 25 25 25 25 25“
CREATE FUNCTION pg_temp.due(p_rp int) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(COALESCE((SELECT string_agg(abs(r.amount)::int::text, '+') FROM finance.fn_recurring_due_open(pg_temp.m(k), pg_temp.m(k + 1) - 1) o
                                 JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
                                WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp))), '-'), ' ' ORDER BY k) FROM generate_series(1, 7) k $$;
CREATE FUNCTION pg_temp.links(p_rp int) RETURNS int LANGUAGE sql AS $$ SELECT count(*)::int FROM finance.fn_recurring_lineage(p_rp) $$;
CREATE FUNCTION pg_temp.notes(p_r jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(replace(l->>'value', 'finance.note.', '') || '@' || (l->'params'->'date'->>'value') || '=' || (l->'params'->'amount'->>'value')::numeric::int, ' '), '')
      FROM jsonb_array_elements(COALESCE(p_r->'card_lines', '[]')) l $$;

DO $$
DECLARE
    k text; a int; i int; r jsonb; v_prev text; v_from text;
BEGIN
    a := (finance.fn_create_account('{"name":"__t_cot_giro__","account_type":"cash","opening_balance":"5000"}'::jsonb)->>'account_id')::int;
    FOREACH k IN ARRAY ARRAY['loan', 'insurance', 'pension'] LOOP
        v_prev := CASE k WHEN 'loan' THEN 'previous_amount' WHEN 'insurance' THEN 'previous_premium_amount' ELSE 'previous_contribution_amount' END;
        v_from := CASE k WHEN 'pension' THEN 'first_due' ELSE 'effective_from' END;
        i := pg_temp.mk(k, '__t_cot_' || k || '__', a, 20);

        -- A1 geplant 25 ab m3, "doch 20" ohne Datum: die Aenderung ist weg, die Karte nennt 25 -> 20
        r := pg_temp.setx(k, i, 25, pg_temp.m(3));
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>v_prev)::numeric IS DISTINCT FROM 20 OR r ? 'previous_planned' OR pg_temp.due(pg_temp.rp(k, i)) <> '20 20 25 25 25 25 25' THEN
            RAISE EXCEPTION 'FAIL % A1 Setup: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        r := pg_temp.setx(k, i, 20);
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp(k, i)) <> '20 20 20 20 20 20 20' OR pg_temp.links(pg_temp.rp(k, i)) <> 1
           OR (r->>v_prev)::numeric IS DISTINCT FROM 25 OR (r->>'previous_planned')::boolean IS DISTINCT FROM true OR (r->>v_from)::date IS DISTINCT FROM pg_temp.m(3)
           OR (r->>'recurring_payment_id')::int IS DISTINCT FROM pg_temp.rp(k, i)
           OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_change_dropped@' || pg_temp.m(3) || '=20' THEN
            RAISE EXCEPTION 'FAIL % A1 zurueck auf 20: % | % | % Glieder | %', k, r, pg_temp.due(pg_temp.rp(k, i)), pg_temp.links(pg_temp.rp(k, i)), pg_temp.notes(r); END IF;
        -- A2 danach geht eine fruehere Aenderung (ein Glied 20 -> 20 sperrte sie)
        r := pg_temp.setx(k, i, 30, pg_temp.m(2));
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp(k, i)) <> '20 30 30 30 30 30 30' THEN
            RAISE EXCEPTION 'FAIL % A2 fruehere Aenderung: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        -- A3 geplanten Betrag korrigieren, ohne Datum
        r := pg_temp.setx(k, i, 28);
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp(k, i)) <> '20 28 28 28 28 28 28' OR (r->>v_prev)::numeric IS DISTINCT FROM 30
           OR (r->>v_from)::date IS DISTINCT FROM pg_temp.m(2) OR pg_temp.notes(r) <> '' OR r ? 'later_planned' THEN
            RAISE EXCEPTION 'FAIL % A3 Korrektur: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        -- A4 ein Datum vor der geplanten Aenderung: ablehnen, nichts geschrieben, Tag und Betrag im Grund
        r := pg_temp.setx(k, i, 22, pg_temp.m(1));
        IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'planned_change' OR (r->>'planned_from')::date IS DISTINCT FROM pg_temp.m(2)
           OR (r->>'planned_amount')::numeric IS DISTINCT FROM 28 OR r->>'reason' NOT LIKE '%28.00 from ' || pg_temp.m(2) || '%'
           OR pg_temp.due(pg_temp.rp(k, i)) <> '20 28 28 28 28 28 28' THEN
            RAISE EXCEPTION 'FAIL % A4 Datum davor: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        -- A5 eine weitere Aenderung danach
        r := pg_temp.setx(k, i, 35, pg_temp.m(5));
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>v_prev)::numeric IS DISTINCT FROM 28 OR (r->>'previous_planned')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp(k, i)) <> '20 28 28 28 35 35 35'
           OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_planned_next@' || pg_temp.m(2) || '=28' OR r ? 'later_planned'   -- die fruehere bleibt und steht auf der Karte
           OR (r->>'earlier_planned' IS DISTINCT FROM '28.00 from ' || pg_temp.m(2)) THEN
            RAISE EXCEPTION 'FAIL % A5 zweite Aenderung: % | % | %', k, r, pg_temp.due(pg_temp.rp(k, i)), pg_temp.notes(r); END IF;
        -- A6 zwei geplant, kein Datum: fragen, beide genannt
        r := pg_temp.setx(k, i, 20);
        IF r->>'code' IS DISTINCT FROM 'planned_change' OR r->>'reason' NOT LIKE '%28.00 from ' || pg_temp.m(2) || ', 35.00 from ' || pg_temp.m(5) || '%'
           OR pg_temp.due(pg_temp.rp(k, i)) <> '20 28 28 28 35 35 35' THEN
            RAISE EXCEPTION 'FAIL % A6 zwei geplant: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        -- A7 Stammdaten gehen weiter durch
        r := pg_temp.setx(k, i, NULL, NULL, '{"notes":"x"}');
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL % A7 nur Notiz: %', k, r; END IF;
        -- A8 die fruehere der beiden: die spaetere bleibt und wird genannt
        r := pg_temp.setx(k, i, 24, pg_temp.m(2));
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp(k, i)) <> '20 24 24 24 35 35 35' OR (r->>v_prev)::numeric IS DISTINCT FROM 28
           OR (r->>v_from)::date IS DISTINCT FROM pg_temp.m(2)
           OR r->>'later_planned' IS DISTINCT FROM '35.00 from ' || pg_temp.m(5) OR r ? 'earlier_planned' OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_planned_next@' || pg_temp.m(5) || '=35'
           OR (r->>'recurring_payment_id')::int IS DISTINCT FROM pg_temp.rp(k, i) THEN
            RAISE EXCEPTION 'FAIL % A8 fruehere von zweien: % | % | %', k, r, pg_temp.due(pg_temp.rp(k, i)), pg_temp.notes(r); END IF;
        -- A9 beide zurueck auf 20, erst die fruehere: am Ende steht ein Glied
        r := pg_temp.setx(k, i, 20, pg_temp.m(2));
        IF pg_temp.due(pg_temp.rp(k, i)) <> '20 20 20 20 35 35 35' THEN RAISE EXCEPTION 'FAIL % A9 fruehere: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        r := pg_temp.setx(k, i, 20, pg_temp.m(5));
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp(k, i)) <> '20 20 20 20 20 20 20' OR pg_temp.links(pg_temp.rp(k, i)) <> 1
           OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_change_dropped@' || pg_temp.m(5) || '=20' THEN
            RAISE EXCEPTION 'FAIL % A9 spaetere: % | % | % Glieder | %', k, r, pg_temp.due(pg_temp.rp(k, i)), pg_temp.links(pg_temp.rp(k, i)), pg_temp.notes(r); END IF;

        -- A10 der erste Termin der Aenderung ist schon erledigt: mit Datum ablehnen, ohne Datum ab dem naechsten offenen Termin
        r := pg_temp.setx(k, i, 25, pg_temp.m(1));
        r := pg_temp.setx(k, i, 30, pg_temp.m(2));
        INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (pg_temp.rp(k, i), pg_temp.m(2));
        r := pg_temp.setx(k, i, 25, pg_temp.m(2));
        IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'already_booked' OR r->>'reason' NOT LIKE '%' || pg_temp.m(2) || '%'
           OR pg_temp.due(pg_temp.rp(k, i)) NOT LIKE '% - 30 30 30 30 30' THEN
            RAISE EXCEPTION 'FAIL % A10 mit Datum: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        r := pg_temp.setx(k, i, 25);
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>v_from)::date IS DISTINCT FROM pg_temp.m(3) OR (r->>v_prev)::numeric IS DISTINCT FROM 30
           OR pg_temp.due(pg_temp.rp(k, i)) NOT LIKE '% - 25 25 25 25 25' OR pg_temp.notes(r) <> '' THEN
            RAISE EXCEPTION 'FAIL % A10 ohne Datum: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        RAISE NOTICE 'PASS %: geplante Aenderung korrigiert, zurueckgenommen, zwei geplant, schon erledigt', k;
    END LOOP;
END $$;

-- B: Tag, Rhythmus, Jahresbeitrag, pausiert, gekuendigte Aenderung
DO $$
DECLARE a int; l int; i int; r jsonb;
BEGIN
    a := (finance.fn_create_account('{"name":"__t_cot_giro2__","account_type":"cash","opening_balance":"5000"}'::jsonb)->>'account_id')::int;
    l := pg_temp.mk('loan', '__t_cot_l2__', a, 20);
    -- B1 Tag 1 -> 15 geplant, "doch der 1.": je Monat eine Rate, wieder ein Glied
    r := pg_temp.setx('loan', l, NULL, pg_temp.m(3), '{"schedule_day_of_month":15}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.links(pg_temp.rp('loan', l)) <> 2 THEN RAISE EXCEPTION 'FAIL B1 Setup: %', r; END IF;
    r := pg_temp.setx('loan', l, NULL, NULL, '{"schedule_day_of_month":1}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp('loan', l)) <> '20 20 20 20 20 20 20' OR pg_temp.links(pg_temp.rp('loan', l)) <> 1 THEN
        RAISE EXCEPTION 'FAIL B1 Tag zurueck: % | % | %', r, pg_temp.due(pg_temp.rp('loan', l)), pg_temp.links(pg_temp.rp('loan', l)); END IF;
    -- B1b ein geplanter reiner Tageswechsel vor einer spaeteren Aenderung: genannt, aber nicht als neuer Betrag
    r := pg_temp.setx('loan', l, NULL, pg_temp.m(3), '{"schedule_day_of_month":15}');
    r := pg_temp.setx('loan', l, 30, pg_temp.m(5) + 14);
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR r->>'earlier_planned' !~ '^20\.00 \(unchanged\) from [0-9-]+ \(monthly, on day 15\)$'
       OR pg_temp.notes(r) !~ '^recurring_planned_dates@[0-9-]+=20$' THEN
        RAISE EXCEPTION 'FAIL B1b Tageswechsel davor: % | %', r, pg_temp.notes(r); END IF;
    r := pg_temp.setx('loan', l, 22);
    IF r->>'reason' !~ '20\.00 \(unchanged\) from [0-9-]+ \(monthly, on day 15\), 30\.00 from ' THEN RAISE EXCEPTION 'FAIL B1b Grund: %', r; END IF;
    PERFORM pg_temp.setx('loan', l, 20, pg_temp.m(5) + 14);
    r := pg_temp.setx('loan', l, NULL, NULL, '{"schedule_day_of_month":1}');
    IF pg_temp.links(pg_temp.rp('loan', l)) <> 1 THEN RAISE EXCEPTION 'FAIL B1b zurueck: %', r; END IF;
    -- B2 neuer Tag an der frueheren von zwei Aenderungen: der Tag gehoert der ganzen Zahlung
    PERFORM pg_temp.setx('loan', l, 25, pg_temp.m(3));
    PERFORM pg_temp.setx('loan', l, 30, pg_temp.m(5));
    r := pg_temp.setx('loan', l, NULL, pg_temp.m(3), '{"schedule_day_of_month":15}');
    IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'has_successor' OR pg_temp.due(pg_temp.rp('loan', l)) <> '20 20 25 25 30 30 30' THEN
        RAISE EXCEPTION 'FAIL B2 Tag am mittleren Glied: % | %', r, pg_temp.due(pg_temp.rp('loan', l)); END IF;
    -- B3 pausiert: die Korrektur geht durch, der Kredit bleibt pausiert
    r := finance.fn_set_loan(jsonb_build_object('loan_id', l, 'status', 'paused'));
    r := pg_temp.setx('loan', l, 25, pg_temp.m(5));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.links(pg_temp.rp('loan', l)) <> 2 OR (r->>'previous_amount')::numeric IS DISTINCT FROM 30
       OR EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp('loan', l))) AND status = 'active') THEN
        RAISE EXCEPTION 'FAIL B3 pausiert: % | %', r, pg_temp.links(pg_temp.rp('loan', l)); END IF;

    -- B4 Jahresbeitrag: 20 im Monat, 25 geplant, "240 im Jahr" -> Karte 300 -> 240 und 25 -> 20
    i := pg_temp.mk('insurance', '__t_cot_i2__', a, 20);
    PERFORM pg_temp.setx('insurance', i, 25, pg_temp.m(3));
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'annual_premium', 240));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'previous_annual_premium')::numeric IS DISTINCT FROM 300 OR (r->>'annual_premium')::numeric IS DISTINCT FROM 240
       OR (r->>'previous_premium_amount')::numeric IS DISTINCT FROM 25 OR (r->>'premium_amount')::numeric IS DISTINCT FROM 20
       OR pg_temp.links(pg_temp.rp('insurance', i)) <> 1 THEN RAISE EXCEPTION 'FAIL B4 Jahresbeitrag: %', r; END IF;
    -- B5 Rhythmus: alle 3 Monate 60 geplant, zurueck auf 20 monatlich -> wieder ein Glied
    r := pg_temp.setx('insurance', i, 60, pg_temp.m(3), '{"schedule_interval":3}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp('insurance', i)) <> '20 20 60 - - 60 -' THEN
        RAISE EXCEPTION 'FAIL B5 Setup: % | %', r, pg_temp.due(pg_temp.rp('insurance', i)); END IF;
    r := pg_temp.setx('insurance', i, 20, NULL, '{"schedule_interval":1}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp('insurance', i)) <> '20 20 20 20 20 20 20' OR pg_temp.links(pg_temp.rp('insurance', i)) <> 1 THEN
        RAISE EXCEPTION 'FAIL B5 Rhythmus zurueck: % | %', r, pg_temp.due(pg_temp.rp('insurance', i)); END IF;
    -- B6 gleicher Betrag, anderer Rhythmus ist eine echte Aenderung und bleibt
    r := pg_temp.setx('insurance', i, 60, pg_temp.m(3), '{"schedule_interval":3}');
    r := pg_temp.setx('insurance', i, 20);
    IF pg_temp.due(pg_temp.rp('insurance', i)) <> '20 20 20 - - 20 -' OR pg_temp.links(pg_temp.rp('insurance', i)) <> 2 THEN
        RAISE EXCEPTION 'FAIL B6 anderer Rhythmus: % | %', r, pg_temp.due(pg_temp.rp('insurance', i)); END IF;
    -- B7 Vertrag endet vor der geplanten Aenderung: ein neuer Beitrag gilt fuer das laufende Glied, die Aenderung faellt weg
    i := pg_temp.mk('insurance', '__t_cot_i3__', a, 20);
    PERFORM pg_temp.setx('insurance', i, 25, pg_temp.m(5));
    PERFORM finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'cancelled', 'valid_to', pg_temp.m(4) - 1));
    r := pg_temp.setx('insurance', i, 22, pg_temp.m(2));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp('insurance', i)) <> '20 22 22 - - - -'
       OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_change_dropped@' || pg_temp.m(5) || '=22' THEN
        RAISE EXCEPTION 'FAIL B7 Ende vor der Aenderung: % | % | %', r, pg_temp.due(pg_temp.rp('insurance', i)), pg_temp.notes(r); END IF;
    -- B8 der Rat fuer einen frueheren Stichtag fuehrt auch bei geaendertem Tag oder Rhythmus ans Ziel: die spaeteste zuerst (sonst has_successor),
    -- je Betrag, Rhythmus und Tag wie davor
    l := pg_temp.mk('loan', '__t_cot_l8__', a, 20);
    PERFORM pg_temp.setx('loan', l, NULL, pg_temp.m(3), '{"schedule_day_of_month":15}');
    PERFORM pg_temp.setx('loan', l, 30, pg_temp.m(5) + 14);
    r := pg_temp.setx('loan', l, 25, pg_temp.m(2));
    IF r->>'code' IS DISTINCT FROM 'planned_change' OR r->>'reason' NOT LIKE '%the latest first%amount, rhythm and debit day before it.' THEN RAISE EXCEPTION 'FAIL B8 Rat: %', r; END IF;
    PERFORM pg_temp.setx('loan', l, 20, pg_temp.m(5) + 14, '{"schedule_day_of_month":15}');
    PERFORM pg_temp.setx('loan', l, 20, (SELECT valid_from FROM finance.recurring_payments WHERE id = pg_temp.rp('loan', l)), '{"schedule_day_of_month":1}');
    r := pg_temp.setx('loan', l, 25, pg_temp.m(2));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp('loan', l)) <> '20 25 25 25 25 25 25' THEN
        RAISE EXCEPTION 'FAIL B8 Kredit: % | %', r, pg_temp.due(pg_temp.rp('loan', l)); END IF;
    i := pg_temp.mk('insurance', '__t_cot_i8__', a, 20);
    PERFORM pg_temp.setx('insurance', i, 60, pg_temp.m(3), '{"schedule_interval":3}');
    PERFORM pg_temp.setx('insurance', i, 20, pg_temp.m(3), '{"schedule_interval":1,"schedule_unit":"month"}');
    r := pg_temp.setx('insurance', i, 25, pg_temp.m(2));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp('insurance', i)) <> '20 25 25 25 25 25 25' THEN
        RAISE EXCEPTION 'FAIL B8 Versicherung: % | %', r, pg_temp.due(pg_temp.rp('insurance', i)); END IF;
    RAISE NOTICE 'PASS Tag, Rhythmus, Jahresbeitrag, pausiert, Ende vor der geplanten Aenderung';
END $$;

-- C: nur die Einheit genannt, derselbe Tag, Ablehnung nach dem Aufraeumen, "geplant" am bisherigen Betrag
CREATE FUNCTION pg_temp.snap(p_rp int) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(concat_ws('|', r.id, r.valid_from, r.valid_to, r.amount, r.status, r.predecessor_id), ' ' ORDER BY r.id)
      FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp)) $$;
DO $$
DECLARE a int; i int; k text; r jsonb; v_snap text;
BEGIN
    a := (finance.fn_create_account('{"name":"__t_cot_giro3__","account_type":"cash","opening_balance":"5000"}'::jsonb)->>'account_id')::int;
    FOREACH k IN ARRAY ARRAY['insurance', 'pension'] LOOP
        -- C1 20 im Monat, 60 alle 3 Monate geplant, "doch 20 monatlich" nur mit der Einheit: monatlich, die Aenderung entfaellt
        i := pg_temp.mk(k, '__t_cot_c1_' || k || '__', a, 20);
        r := pg_temp.setx(k, i, 60, pg_temp.m(3), '{"schedule_interval":3,"schedule_unit":"month"}');
        IF pg_temp.due(pg_temp.rp(k, i)) <> '20 20 60 - - 60 -' OR (r->>'schedule_interval')::int IS DISTINCT FROM 3 OR r->>'schedule_unit' IS DISTINCT FROM 'month' THEN
            RAISE EXCEPTION 'FAIL % C1 Setup: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        r := pg_temp.setx(k, i, 20, NULL, '{"schedule_unit":"month"}');
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp(k, i)) <> '20 20 20 20 20 20 20' OR pg_temp.links(pg_temp.rp(k, i)) <> 1
           OR (r->>'schedule_interval')::int IS DISTINCT FROM 1 OR r->>'schedule_unit' IS DISTINCT FROM 'month' OR (r->>'previous_planned')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'FAIL % C1 nur die Einheit: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        -- C2 laeuft alle 3 Monate, "ab jetzt 20 monatlich"; ohne genannten Rhythmus bleibt der bisherige
        r := pg_temp.setx(k, i, 60, NULL, '{"schedule_interval":3,"schedule_unit":"month"}');
        r := pg_temp.setx(k, i, 66);
        IF pg_temp.due(pg_temp.rp(k, i)) <> '66 - - 66 - - 66' OR (r->>'schedule_interval')::int IS DISTINCT FROM 3 OR r ? 'previous_planned' THEN
            RAISE EXCEPTION 'FAIL % C2 Rhythmus bleibt: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        r := pg_temp.setx(k, i, 20, NULL, '{"schedule_unit":"month"}');
        IF pg_temp.due(pg_temp.rp(k, i)) <> '20 20 20 20 20 20 20' OR (r->>'schedule_interval')::int IS DISTINCT FROM 1 THEN
            RAISE EXCEPTION 'FAIL % C2 monatlich: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
    END LOOP;

    -- C3 derselbe Abbuchungstag ist keine Aenderung: kein Glied 20 -> 20, auch neben einem neuen Betrag nicht im Weg
    FOREACH k IN ARRAY ARRAY['loan', 'insurance'] LOOP
        i := pg_temp.mk(k, '__t_cot_c3_' || k || '__', a, 20);
        UPDATE finance.recurring_payments SET schedule_day_of_month = NULL WHERE id = pg_temp.rp(k, i);   -- der Tag steht nur im ersten Termin
        r := pg_temp.setx(k, i, NULL, pg_temp.m(3), '{"schedule_day_of_month":1}');
        IF pg_temp.links(pg_temp.rp(k, i)) <> 1 OR pg_temp.due(pg_temp.rp(k, i)) <> '20 20 20 20 20 20 20' OR r ? 'effective_from'
           OR (r->>'ok')::boolean IS DISTINCT FROM false OR (r->>'no_change')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'FAIL % C3 derselbe Tag: % | % Glieder', k, r, pg_temp.links(pg_temp.rp(k, i)); END IF;
        PERFORM pg_temp.setx(k, i, 25, pg_temp.m(3));
        PERFORM pg_temp.setx(k, i, 30, pg_temp.m(5));
        r := pg_temp.setx(k, i, 26, pg_temp.m(3), '{"schedule_day_of_month":1}');
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp(k, i)) <> '20 20 26 26 30 30 30' OR (r->>'previous_planned')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'FAIL % C3 Betrag mit demselben Tag: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        -- ein anderer Tag bleibt eine Aenderung
        r := pg_temp.setx(k, i, NULL, pg_temp.m(5), '{"schedule_day_of_month":15}');
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT schedule_day_of_month FROM finance.recurring_payments WHERE id = pg_temp.rp(k, i)) IS DISTINCT FROM 15 THEN
            RAISE EXCEPTION 'FAIL % C3 anderer Tag: %', k, r; END IF;
    END LOOP;

    -- C5 240 im Jahr zum 15., "20 monatlich, am 15." ab einem Monatsersten: der genannte Tag gilt, auch wenn er bisher schon galt
    i := (finance.fn_create_insurance(jsonb_build_object('name', '__t_cot_c5__', 'premium_amount', 240, 'schedule_unit', 'year',
            'valid_from', pg_temp.m(-2), 'first_payment_date', pg_temp.m(2) + 14, 'debit_account_id', a))->>'insurance_id')::int;
    r := pg_temp.setx('insurance', i, 20, pg_temp.m(1), '{"schedule_unit":"month","schedule_day_of_month":15}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT string_agg(o.due_date::text, ' ' ORDER BY o.due_date) FROM finance.fn_recurring_due_open(pg_temp.m(1), pg_temp.m(4) - 1) o
            WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp('insurance', i))))
          IS DISTINCT FROM concat_ws(' ', pg_temp.m(1) + 14, pg_temp.m(2) + 14, pg_temp.m(3) + 14) THEN
        RAISE EXCEPTION 'FAIL C5 Tag beim Rhythmuswechsel: % | %', r, pg_temp.due(pg_temp.rp('insurance', i)); END IF;

    -- C6 geplante Aenderung auf einen anderen Rhythmus korrigiert: der erste Termin liegt am Stichtag, nicht im alten Raster
    FOREACH k IN ARRAY ARRAY['insurance', 'pension'] LOOP
        i := pg_temp.mk(k, '__t_cot_c6_' || k || '__', a, 20);
        PERFORM pg_temp.setx(k, i, 25, pg_temp.m(3));
        r := pg_temp.setx(k, i, 60, NULL, '{"schedule_interval":3,"schedule_unit":"month"}');
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(pg_temp.rp(k, i)) <> '20 20 60 - - 60 -' THEN
            RAISE EXCEPTION 'FAIL % C6 alle 3 Monate: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        -- gleicher Rhythmus: der Anker bleibt
        v_snap := (SELECT first_payment_date FROM finance.recurring_payments WHERE id = pg_temp.rp(k, i))::text;
        PERFORM pg_temp.setx(k, i, 66, NULL, '{"schedule_interval":3,"schedule_unit":"month"}');
        IF (SELECT first_payment_date::text FROM finance.recurring_payments WHERE id = pg_temp.rp(k, i)) IS DISTINCT FROM v_snap THEN
            RAISE EXCEPTION 'FAIL % C6 Anker bei gleichem Rhythmus verschoben', k; END IF;
        r := pg_temp.setx(k, i, 240, NULL, '{"schedule_unit":"year"}');
        IF pg_temp.due(pg_temp.rp(k, i)) <> '20 20 240 - - - -' THEN RAISE EXCEPTION 'FAIL % C6 jaehrlich: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
        -- kurz nach der Anlage, noch nichts faellig: der genannte erste Termin bleibt
        i := pg_temp.mk(k, '__t_cot_c6b_' || k || '__', a, 20);
        UPDATE finance.recurring_payments SET first_payment_date = pg_temp.m(2) WHERE id = pg_temp.rp(k, i);
        r := pg_temp.setx(k, i, 60, NULL, '{"schedule_interval":3,"schedule_unit":"month"}');
        IF pg_temp.due(pg_temp.rp(k, i)) <> '- 60 - - 60 - -' OR pg_temp.links(pg_temp.rp(k, i)) <> 1 THEN
            RAISE EXCEPTION 'FAIL % C6 nach der Anlage: % | %', k, r, pg_temp.due(pg_temp.rp(k, i)); END IF;
    END LOOP;
    -- mit neuem Tag: 25 monatlich geplant, "doch 240 im Jahr, am 15." -> am 15. des Stichtag-Monats; ebenso kurz nach der Anlage
    i := pg_temp.mk('insurance', '__t_cot_c6c__', a, 20);
    PERFORM pg_temp.setx('insurance', i, 25, pg_temp.m(3));
    r := pg_temp.setx('insurance', i, 240, NULL, '{"schedule_unit":"year","schedule_day_of_month":15}');
    IF finance.fn_recurring_first_due(pg_temp.rp('insurance', i)) IS DISTINCT FROM pg_temp.m(3) + 14 OR pg_temp.due(pg_temp.rp('insurance', i)) <> '20 20 240 - - - -' THEN
        RAISE EXCEPTION 'FAIL C6 jaehrlich am 15.: % | %', r, finance.fn_recurring_first_due(pg_temp.rp('insurance', i)); END IF;
    i := pg_temp.mk('insurance', '__t_cot_c6d__', a, 20);
    r := pg_temp.setx('insurance', i, 240, NULL, '{"schedule_unit":"year","schedule_day_of_month":15}');
    IF finance.fn_recurring_first_due(pg_temp.rp('insurance', i)) IS DISTINCT FROM pg_temp.m(1) + 14 THEN
        RAISE EXCEPTION 'FAIL C6 nach der Anlage am 15.: % | %', r, finance.fn_recurring_first_due(pg_temp.rp('insurance', i)); END IF;

    -- C7 ein Glied, das nichts mehr aendert (28 geplant, zurueck auf 20, danach kommt 35), steht nicht als geplante Aenderung auf der Karte
    FOREACH k IN ARRAY ARRAY['loan', 'insurance', 'pension'] LOOP
        i := pg_temp.mk(k, '__t_cot_c7_' || k || '__', a, 20);
        PERFORM pg_temp.setx(k, i, 28, pg_temp.m(2));
        PERFORM pg_temp.setx(k, i, 35, pg_temp.m(5));
        PERFORM pg_temp.setx(k, i, 20, pg_temp.m(2));
        r := pg_temp.setx(k, i, 40, pg_temp.m(5));
        IF pg_temp.due(pg_temp.rp(k, i)) <> '20 20 20 20 40 40 40' OR pg_temp.notes(r) <> '' THEN
            RAISE EXCEPTION 'FAIL % C7 wirkungsloses Glied: % | %', k, pg_temp.due(pg_temp.rp(k, i)), pg_temp.notes(r); END IF;
    END LOOP;

    -- C4 Ende vor der geplanten Aenderung und eine Ablehnung (Termin schon erledigt): Glieder und Betraege unveraendert
    FOREACH k IN ARRAY ARRAY['loan', 'insurance'] LOOP
        i := pg_temp.mk(k, '__t_cot_c4_' || k || '__', a, 20);
        PERFORM pg_temp.setx(k, i, 25, pg_temp.m(5));
        PERFORM finance.fn_set_recurring_chain_end(pg_temp.rp(k, i), pg_temp.m(4));
        INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
            SELECT predecessor_id, pg_temp.m(2) FROM finance.recurring_payments WHERE id = pg_temp.rp(k, i);
        v_snap := pg_temp.snap(pg_temp.rp(k, i));
        r := pg_temp.setx(k, i, 22, pg_temp.m(2));
        IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' IS NULL OR pg_temp.snap(pg_temp.rp(k, i)) IS DISTINCT FROM v_snap OR pg_temp.links(pg_temp.rp(k, i)) <> 2 THEN
            RAISE EXCEPTION 'FAIL % C4 Ablehnung: % | % statt %', k, r, pg_temp.snap(pg_temp.rp(k, i)), v_snap; END IF;
    END LOOP;
    RAISE NOTICE 'PASS nur die Einheit, derselbe Tag, Ablehnung ohne Rest, bisheriger Betrag geplant';
END $$;
ROLLBACK;
