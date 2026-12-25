-- tests/db/finance/test_fn_set_loan_resume.sql
-- Kredit nach einer Pause wieder aktiv (fn_set_loan, status=active): Raten der Pause werden uebersprungen statt nachgefordert, die
-- Rueckgabe nennt sie und die naechste Rate; neuer Tag und neue Rate im selben Aufruf; eine Ablehnung laesst alles, wie es war.
-- Alle Daten relativ zu heute: m(k) = Monatserster in k Monaten.
BEGIN;

CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
-- Kredit 10.000 EUR, Rate 500 am Tag p_dom seit m(-5); Raten vor m(-2) sind erledigt, pausiert seit m(-2)
CREATE FUNCTION pg_temp.mk(p_name text, p_acc int, p_dom int, p_status text DEFAULT 'paused') RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int; v_rp int;
BEGIN
    v_id := (finance.fn_create_loan(jsonb_build_object('name', p_name, 'lender', 'Buchenbank', 'original_amount', 10000, 'disbursement_date', pg_temp.m(-6),
        'interest_rate', 1.2, 'monthly_annuity', 500, 'schedule_day_of_month', p_dom, 'first_payment_date', pg_temp.m(1) + p_dom - 1,
        'debit_account_id', p_acc))->>'loan_id')::int;
    SELECT recurring_payment_id INTO v_rp FROM finance.loans WHERE id = v_id;
    -- damals angelegt: heute nimmt fn_create_loan so alte Raten nicht mehr an
    UPDATE finance.recurring_payments SET first_payment_date = pg_temp.m(-5) + p_dom - 1, valid_from = pg_temp.m(-5) + p_dom - 1 WHERE id = v_rp;
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
        SELECT v_rp, d FROM finance.fn_recurring_link_dates(v_rp, pg_temp.m(-5)) d WHERE d < pg_temp.m(-2);
    PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', v_id, 'status', p_status));
    UPDATE finance.recurring_payments SET paused_since = pg_temp.m(-2) WHERE id = v_rp;
    RETURN v_id;
END $$;
CREATE FUNCTION pg_temp.go(p_id int, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_set_loan(jsonb_build_object('loan_id', p_id, 'status', 'active') || p_more) $$;
CREATE FUNCTION pg_temp.chain(p_id int) RETURNS SETOF int LANGUAGE sql AS $$
    SELECT finance.fn_recurring_lineage(recurring_payment_id) FROM finance.loans WHERE id = p_id $$;
-- offene Termine der Kette in [von, bis]
CREATE FUNCTION pg_temp.open(p_id int, p_from date, p_to date) RETURNS date[] LANGUAGE sql AS $$
    SELECT COALESCE(array_agg(o.due_date ORDER BY o.due_date), '{}') FROM finance.fn_recurring_due_open(p_from, p_to) o
     WHERE o.recurring_payment_id IN (SELECT pg_temp.chain(p_id)) $$;
CREATE FUNCTION pg_temp.paused_skips(p_id int) RETURNS date[] LANGUAGE sql AS $$
    SELECT COALESCE(array_agg(s.due_date ORDER BY s.due_date), '{}') FROM finance.recurring_payment_skips s
     WHERE s.paused AND s.recurring_payment_id IN (SELECT pg_temp.chain(p_id)) $$;
-- Abbild von Kredit, Kette und Aussetzern: nach einer Ablehnung unveraendert
CREATE FUNCTION pg_temp.snap(p_id int) RETURNS text LANGUAGE sql AS $$
    SELECT (SELECT l.status || '|' || l.recurring_payment_id || '|' || l.interest_rate FROM finance.loans l WHERE l.id = p_id)
        || (SELECT string_agg(concat_ws(',', r.id, r.amount, r.status, r.valid_from, r.valid_to, r.schedule_day_of_month, r.paused_since), ';' ORDER BY r.id)
              FROM finance.recurring_payments r WHERE r.id IN (SELECT pg_temp.chain(p_id)))
        || (SELECT count(*) FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id IN (SELECT pg_temp.chain(p_id))) $$;

DO $$
DECLARE
    a int; i int; r jsonb; t date := core.fn_today(); v_skip date[]; v_first date; v_snap text; c jsonb; v_dom int; n int := 0;
BEGIN
    a := (finance.fn_create_account('{"name":"__t_slr_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;

    -- R1 zwei Lagen (Tag 1 und Tag 28), aus pausiert und aus umgeschuldet: nichts aus der Pause offen, genannt, naechste Rate stimmt
    FOREACH v_dom IN ARRAY ARRAY[1, 28] LOOP
        n := n + 1;
        i := pg_temp.mk('__t_slr_r1_' || v_dom || '__', a, v_dom);
        UPDATE finance.loans SET status = 'refinanced' WHERE id = i AND v_dom = 28;   -- Altbestand: fn_set_loan setzt das mit Restschuld nicht mehr
        SELECT array_agg(d ORDER BY d) INTO v_skip FROM (SELECT pg_temp.m(k) + v_dom - 1 AS d FROM generate_series(-2, 0) k) x WHERE d < t;
        v_first := finance.fn_schedule_first_occurrence(t, 1, 'month', v_dom::smallint, NULL);
        r := pg_temp.go(i);
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.open(i, pg_temp.m(-5), t - 1) <> '{}' OR pg_temp.paused_skips(i) IS DISTINCT FROM v_skip
           OR (r->>'next_due')::date IS DISTINCT FROM v_first OR (r->>'next_due_amount')::numeric IS DISTINCT FROM 500
           OR jsonb_array_length(COALESCE(r->'card_lines', '[]')) = 0
           OR (SELECT status::text FROM finance.loans WHERE id = i) <> 'active' THEN
            RAISE EXCEPTION 'FAIL R1 Tag %: % | offen % | Pause % statt %', v_dom, r, pg_temp.open(i, pg_temp.m(-5), t - 1), pg_temp.paused_skips(i), v_skip; END IF;
    END LOOP;

    -- R2 vor der Pause offen bleibt offen
    i := pg_temp.mk('__t_slr_r2__', a, 1);
    DELETE FROM finance.recurring_payment_skips WHERE due_date = pg_temp.m(-3) AND recurring_payment_id IN (SELECT pg_temp.chain(i));
    r := pg_temp.go(i);
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.m(-3) = ANY (pg_temp.paused_skips(i)) OR pg_temp.open(i, pg_temp.m(-2), t - 1) <> '{}' THEN
        RAISE EXCEPTION 'FAIL R2 vor der Pause offen: % | %', r, pg_temp.paused_skips(i); END IF;

    -- R3 neuer Tag im selben Aufruf, frueher und spaeter im Monat: nichts aus der Pause, erste Rate = erster neuer Tag ab heute
    FOR c IN SELECT * FROM jsonb_array_elements('[[20,5],[1,20],[28,1],[1,-1]]') LOOP
        i := pg_temp.mk('__t_slr_r3_' || (c->>0) || '_' || (c->>1) || '__', a, (c->>0)::int);
        v_first := finance.fn_schedule_first_occurrence(t, 1, 'month', (c->>1)::smallint, NULL);
        r := pg_temp.go(i, jsonb_build_object('schedule_day_of_month', c->>1));
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.open(i, pg_temp.m(-5), t - 1) <> '{}' OR (r->>'next_due')::date IS DISTINCT FROM v_first
           OR (pg_temp.open(i, t, pg_temp.m(3) - 1))[1] IS DISTINCT FROM v_first
           OR EXISTS (SELECT 1 FROM unnest(pg_temp.open(i, t, pg_temp.m(4) - 1)) d GROUP BY date_trunc('month', d) HAVING count(*) > 1)
           OR (SELECT recurring_payment_id FROM finance.loans WHERE id = i) IS DISTINCT FROM (r->>'recurring_payment_id')::int THEN
            RAISE EXCEPTION 'FAIL R3 Tag %: % | erste % | offen % / %', c, r, v_first, pg_temp.open(i, pg_temp.m(-5), t - 1), pg_temp.open(i, t, pg_temp.m(3) - 1); END IF;
    END LOOP;

    -- R4 neue Rate ohne Datum, mit neuem Tag und ab einem spaeteren Tag
    i := pg_temp.mk('__t_slr_r4a__', a, 1);
    r := pg_temp.go(i, '{"monthly_annuity":600}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'next_due_amount')::numeric IS DISTINCT FROM 600 OR (r->>'previous_amount')::numeric IS DISTINCT FROM 500
       OR pg_temp.open(i, pg_temp.m(-2), t - 1) <> '{}' THEN RAISE EXCEPTION 'FAIL R4a neue Rate: %', r; END IF;
    i := pg_temp.mk('__t_slr_r4b__', a, 1);
    r := pg_temp.go(i, '{"monthly_annuity":600,"schedule_day_of_month":20}');
    v_first := finance.fn_schedule_first_occurrence(t, 1, 'month', 20::smallint, NULL);
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'next_due')::date IS DISTINCT FROM v_first OR (r->>'next_due_amount')::numeric IS DISTINCT FROM 600
       OR pg_temp.open(i, pg_temp.m(-2), t - 1) <> '{}' THEN RAISE EXCEPTION 'FAIL R4b neue Rate und neuer Tag: % | erste %', r, v_first; END IF;
    i := pg_temp.mk('__t_slr_r4c__', a, 1);
    r := pg_temp.go(i, jsonb_build_object('monthly_annuity', 600, 'effective_from', pg_temp.m(3)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'effective_from')::date IS DISTINCT FROM pg_temp.m(3) OR (r->>'next_due_amount')::numeric IS DISTINCT FROM 500
       THEN RAISE EXCEPTION 'FAIL R4c Rate erst spaeter: %', r; END IF;

    -- R5 Ablehnungen: Grund stimmt, nichts geschrieben
    FOR c IN SELECT * FROM jsonb_array_elements(jsonb_build_array(
        jsonb_build_array('during_pause',    jsonb_build_object('monthly_annuity', 600, 'effective_from', pg_temp.m(-1))),
        jsonb_build_array('during_pause',    jsonb_build_object('schedule_day_of_month', 15, 'effective_from', pg_temp.m(-1))),
        jsonb_build_array('during_pause',    jsonb_build_object('effective_from', pg_temp.m(-1))),   -- nur der Tag, ohne Rate
        jsonb_build_array('resumes_today',   jsonb_build_object('effective_from', pg_temp.m(2))),
        jsonb_build_array('resumes_today',   jsonb_build_object('schedule_day_of_month', 15, 'effective_from', pg_temp.m(2))),
        jsonb_build_array('resumes_today',   jsonb_build_object('monthly_annuity', 500, 'effective_from', pg_temp.m(2))),   -- dieselbe Rate
        jsonb_build_array(NULL,              jsonb_build_object('monthly_annuity', 5)))) LOOP
        n := n + 1;
        i := pg_temp.mk('__t_slr_r5_' || n || '__', a, 1);
        v_snap := pg_temp.snap(i);
        r := pg_temp.go(i, c->1);
        IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM c->>0 OR COALESCE(r->>'reason', '') = '' OR pg_temp.snap(i) IS DISTINCT FROM v_snap THEN
            RAISE EXCEPTION 'FAIL R5 %: % | % statt %', c, r, pg_temp.snap(i), v_snap; END IF;
    END LOOP;

    -- R6 keine Restschuld: nie wieder aktiv, auch nicht ueber den Umweg "pausiert"
    i := pg_temp.mk('__t_slr_r6__', a, 1);
    PERFORM pg_temp.go(i);
    r := finance.fn_settle_loan(jsonb_build_object('loan_name', '__t_slr_r6__', 'debit_account_id', a, 'settlement_date', t::text));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL R6 Setup Abloesung: %', r; END IF;
    r := pg_temp.go(i);
    IF r->>'code' IS DISTINCT FROM 'no_debt_left' THEN RAISE EXCEPTION 'FAIL R6 abbezahlt -> aktiv: %', r; END IF;
    PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', i, 'status', 'paused'));
    r := pg_temp.go(i);
    IF r->>'code' IS DISTINCT FROM 'no_debt_left' OR pg_temp.open(i, t, pg_temp.m(4)) <> '{}' THEN RAISE EXCEPTION 'FAIL R6 ueber pausiert: %', r; END IF;

    --    ... auch nicht ein Kredit ohne Raten-Kette, der mit einer Rate aktiv wuerde
    i := (finance.fn_create_loan(jsonb_build_object('name', '__t_slr_r6b__', 'lender', 'Familie', 'original_amount', 1000, 'disbursement_date', pg_temp.m(-6),
        'interest_rate', 0, 'status', 'paused', 'debit_account_id', a))->>'loan_id')::int;
    r := finance.fn_settle_loan(jsonb_build_object('loan_name', '__t_slr_r6b__', 'debit_account_id', a, 'settlement_date', t::text));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT recurring_payment_id FROM finance.loans WHERE id = i) IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL R6b Setup: %', r; END IF;
    FOREACH c IN ARRAY ARRAY['{}'::jsonb, '{"status":"active"}'::jsonb] LOOP
        r := finance.fn_set_loan(jsonb_build_object('loan_id', i, 'monthly_annuity', 100, 'effective_from', pg_temp.m(2)) || c);
        IF r->>'code' IS DISTINCT FROM 'no_debt_left' THEN RAISE EXCEPTION 'FAIL R6b ohne Kette %: %', c, r; END IF;
    END LOOP;

    -- R7 laeuft schon: "aktiv" allein aendert nichts, mit neuer Rate ist es kein Fortsetzen
    i := pg_temp.mk('__t_slr_r7__', a, 1);
    PERFORM pg_temp.go(i);
    r := pg_temp.go(i);
    IF (r->>'no_change')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL R7 schon aktiv: %', r; END IF;
    r := pg_temp.go(i, '{"monthly_annuity":650}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR r ? 'next_due' THEN RAISE EXCEPTION 'FAIL R7 schon aktiv + Rate: %', r; END IF;

    -- R8 nach der Pause rechnen Vorschau und Bestand mit derselben Kette, die geplante Rate bleibt
    i := pg_temp.mk('__t_slr_r8__', a, 1, 'active');
    r := finance.fn_set_loan(jsonb_build_object('loan_id', i, 'monthly_annuity', 700, 'effective_from', pg_temp.m(3)));
    PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', i, 'status', 'paused'));
    r := pg_temp.go(i);
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR r->>'later_planned' IS NULL OR (r->>'next_due_amount')::numeric IS DISTINCT FROM 500 THEN
        RAISE EXCEPTION 'FAIL R8 geplante Rate bleibt: %', r; END IF;
    --    ... dabei die geplante Rate bestaetigt (700) oder zurueckgenommen (500): beides ist kein spaeterer Beginn
    FOREACH v_dom IN ARRAY ARRAY[700, 500] LOOP
        PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', i, 'status', 'paused'));
        r := pg_temp.go(i, jsonb_build_object('monthly_annuity', v_dom, 'effective_from', pg_temp.m(3)));
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'next_due_amount')::numeric IS DISTINCT FROM 500
           OR (SELECT abs(x.amount) FROM finance.loans l JOIN finance.recurring_payments x ON x.id = finance.fn_recurring_current(l.recurring_payment_id, pg_temp.m(3))
                WHERE l.id = i) IS DISTINCT FROM v_dom THEN RAISE EXCEPTION 'FAIL R8 geplante Rate %: %', v_dom, r; END IF;
    END LOOP;

    -- R9 der Monat hatte seine Rate schon vor der Pause, neuer Tag spaeter: naechste Rate erst im Folgemonat, keine erfundene Planung
    FOREACH c IN ARRAY ARRAY['{}'::jsonb, '{"monthly_annuity":600}'::jsonb, jsonb_build_object('monthly_annuity', 600, 'effective_from', t)] LOOP
        n := n + 1;
        i := pg_temp.mk('__t_slr_r9_' || n || '__', a, 1);
        UPDATE finance.recurring_payments SET paused_since = GREATEST(pg_temp.m(0) + 1, LEAST(t, pg_temp.m(0) + 9)) WHERE id IN (SELECT pg_temp.chain(i));
        INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
            SELECT l.recurring_payment_id, pg_temp.m(k) FROM finance.loans l, generate_series(-2, 0) k WHERE l.id = i;
        v_snap := pg_temp.snap(i);   -- ein Tag vor heute wird genannt, nicht still uebergangen, auch wenn in der Pause keine Rate lag
        r := pg_temp.go(i, '{"schedule_day_of_month":28}' || c || jsonb_build_object('effective_from', t - 1));
        IF r->>'code' IS DISTINCT FROM 'during_pause' OR pg_temp.snap(i) IS DISTINCT FROM v_snap THEN RAISE EXCEPTION 'FAIL R9 Tag vor heute, %: %', c, r; END IF;
        r := pg_temp.go(i, '{"schedule_day_of_month":28}' || c);
        IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'next_due')::date IS DISTINCT FROM pg_temp.m(1) + 27 OR r ? 'later_planned' OR r ? 'previous_planned'
           OR EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(r->'card_lines', '[]')) l WHERE l->>'value' LIKE '%planned%')
           OR (r->>'next_due_amount')::numeric IS DISTINCT FROM COALESCE((c->>'monthly_annuity')::numeric, 500) THEN
            RAISE EXCEPTION 'FAIL R9 Monat schon bezahlt, %: %', c, r; END IF;
    END LOOP;

    -- R10 kleine Restschuld: genannt wird die Schlussrate, die auch gebucht wird
    i := (finance.fn_create_loan(jsonb_build_object('name', '__t_slr_r10__', 'lender', 'Buchenbank', 'original_amount', 300, 'disbursement_date', pg_temp.m(-1),
        'interest_rate', 0, 'monthly_annuity', 500, 'schedule_day_of_month', 1, 'first_payment_date', pg_temp.m(1), 'debit_account_id', a))->>'loan_id')::int;
    PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', i, 'status', 'paused'));
    r := pg_temp.go(i);
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'next_due_amount')::numeric IS DISTINCT FROM 300 THEN RAISE EXCEPTION 'FAIL R10 Schlussrate: %', r; END IF;
    RAISE NOTICE 'PASS set_loan resume';
END $$;
ROLLBACK;
