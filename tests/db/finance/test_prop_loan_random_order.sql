-- tests/db/finance/test_prop_loan_random_order.sql
-- Eigenschafts-Test: Rate, Sondertilgung (mit und ohne genannte Tilgung), Kontoabgleich, Umschuldung, Abloesung, Storno und Storno mit
-- Neubuchung in beliebiger Reihenfolge (feste Zufallsfolge). Er prueft, dass alle Zahlen zusammenpassen, und rechnet keinen Zins nach:
-- Ein Nachbau der Regel teilte deren Fehler. Die Hoehe pruefen test_fn_loan_reallocate.sql (von Hand) und test_prop_loan_resplit_vs_fresh.sql.
--   Z1 nach jedem Schritt: Restschuld jedes Kredits = Eroeffnung minus aller noch gebuchten Tilgungen, an Kreditkonto und loan_overview
--   Z2 nach jedem Schritt: Girokonto und Vermoegen haben sich genau um Zahlungen bzw. Zinsen veraendert, eine Umschuldung aendert beide nicht
--   Z3 nach jedem Schritt: ohne Restschuld ist der Kredit abbezahlt oder umgeschuldet und fordert keine Rate; mit Restschuld laeuft er
--   Z4 ohne Zins ist die Summe der Raten in der Vorschau genau die Restschuld
--   Z5 abgelehnt wird ein Storno nur bei einem umgeschuldeten Kredit; eine abgelehnte Buchung aendert nichts, und der Betrag, den sie nennt,
--      geht; am Ende laesst sich alles zuruecknehmen, Stand wie am Anfang
--   Z6 nach jedem Schritt: jeder Betrag bleibt, eine genannte Tilgung auch; keine Zahlung traegt mehr Zins als ihren Betrag oder weniger als 0,
--      ein Kredit ohne Zins gar keinen
--   Z7 nach jedem Schritt: noch einmal neu aufteilen aendert keine Buchung
-- Werte erfunden.
BEGIN;

CREATE TEMP TABLE led (tx int PRIMARY KEY, loan int, kind text, principal numeric, paid numeric, due date, named numeric);   -- noch gebuchte Vorgaenge
CREATE TEMP TABLE lo (loan int PRIMARY KEY, acc int, opening numeric, pct numeric, rate numeric);                             -- vorhandene Kredite

CREATE FUNCTION pg_temp.worth() RETURNS numeric LANGUAGE sql AS $$ SELECT COALESCE(sum(value_eur), 0) FROM finance.networth_items $$;
CREATE FUNCTION pg_temp.debt(p_loan int) RETURNS numeric LANGUAGE sql AS $$
    SELECT lo.opening - COALESCE((SELECT sum(principal) FROM led WHERE led.loan = lo.loan), 0) FROM lo WHERE lo.loan = p_loan $$;
-- Tilgung jeder Zahlung, wie sie jetzt gespeichert ist: das Bein auf dem Kreditkonto
CREATE FUNCTION pg_temp.sync() RETURNS void LANGUAGE sql AS $$
    UPDATE led SET principal = COALESCE((SELECT sum(x.amount) FROM finance.transactions t JOIN finance.transactions x ON x.group_id = t.group_id
                                          WHERE t.id = led.tx AND x.account_id = lo.acc), 0) FROM lo WHERE lo.loan = led.loan AND led.kind IN ('rate', 'extra') $$;
-- now() steht in der Transaktion still: Buchungen und Abgleiche bekommen ihre echte Reihenfolge, alle in der Vergangenheit
CREATE SEQUENCE pg_temp.takt;
CREATE FUNCTION pg_temp.stamp() RETURNS void LANGUAGE plpgsql AS $$
DECLARE v timestamptz := now() - interval '1 day' + nextval('pg_temp.takt') * interval '1 second';
BEGIN
    UPDATE finance.transactions SET created_at = v WHERE created_at = now() AND loan_id IN (SELECT loan FROM lo);
    UPDATE finance.recurring_payment_skips SET skipped_at = v WHERE skipped_at = now();
END $$;

CREATE FUNCTION pg_temp.legs() RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(t.id || ':' || t.amount || ':' || COALESCE(t.description, ''), ',' ORDER BY t.id) FROM finance.transactions t WHERE t.loan_id IN (SELECT loan FROM lo) $$;

CREATE FUNCTION pg_temp.verify(p_giro int, p_worth0 numeric, p_log text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record; v_paid numeric; v_sum numeric; v_legs text := pg_temp.legs();
BEGIN
    PERFORM finance.fn_loan_reallocate(loan) FROM lo;
    IF pg_temp.legs() IS DISTINCT FROM v_legs THEN RAISE EXCEPTION 'FAIL Z7 vorher %, nachher % | %', v_legs, pg_temp.legs(), p_log; END IF;
    PERFORM pg_temp.sync(); v_paid := COALESCE((SELECT sum(paid) FROM led), 0);
    IF finance.fn_get_balance(p_giro) IS DISTINCT FROM -v_paid THEN
        RAISE EXCEPTION 'FAIL Z2 Giro % statt % | %', finance.fn_get_balance(p_giro), -v_paid, p_log; END IF;
    v_sum := p_worth0 - v_paid - (SELECT sum(pg_temp.debt(loan)) FROM lo);
    IF pg_temp.worth() IS DISTINCT FROM v_sum THEN RAISE EXCEPTION 'FAIL Z2 Vermoegen % statt % | %', pg_temp.worth(), v_sum, p_log; END IF;
    FOR r IN SELECT lo.*, pg_temp.debt(lo.loan) AS debt, l.status::text AS status, l.replaced_by_loan_id, l.recurring_payment_id AS rp, o.current_remaining_debt AS shown
               FROM lo JOIN finance.loans l ON l.id = lo.loan JOIN finance.loan_overview o ON o.id = lo.loan LOOP
        IF -finance.fn_get_balance(r.acc) IS DISTINCT FROM r.debt OR abs(r.shown) IS DISTINCT FROM r.debt THEN
            RAISE EXCEPTION 'FAIL Z1 Kredit %: Konto %, Uebersicht %, erwartet % | %', r.loan, finance.fn_get_balance(r.acc), r.shown, r.debt, p_log; END IF;
        IF (r.debt > 0) IS DISTINCT FROM (r.status = 'active') OR (r.status = 'refinanced') IS DISTINCT FROM (r.replaced_by_loan_id IS NOT NULL) THEN
            RAISE EXCEPTION 'FAIL Z3 Kredit %: Restschuld %, Status %, ersetzt durch % | %', r.loan, r.debt, r.status, r.replaced_by_loan_id, p_log; END IF;
        SELECT COALESCE(sum(-u.amount), 0) INTO v_sum FROM finance.fn_upcoming_payments(core.fn_today() - 89, core.fn_today() + 900) u
         WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(r.rp));
        IF (r.debt = 0 AND v_sum <> 0) OR (r.pct = 0 AND v_sum <> r.debt) THEN
            RAISE EXCEPTION 'FAIL Z4 Kredit %: Vorschau %, Restschuld % | %', r.loan, v_sum, r.debt, p_log; END IF;
    END LOOP;
    FOR r IN SELECT led.*, lo.pct, -t.amount AS booked FROM led JOIN lo USING (loan) JOIN finance.transactions t ON t.id = led.tx WHERE kind IN ('rate', 'extra') LOOP
        IF r.booked IS DISTINCT FROM r.paid OR r.principal NOT BETWEEN 0 AND r.paid OR (r.pct = 0 AND r.principal <> r.paid)
           OR (r.named IS NOT NULL AND r.principal <> r.named) THEN
            RAISE EXCEPTION 'FAIL Z6 % K% Termin %: Betrag %, gebucht %, Tilgung %, genannt % | %', r.kind, r.loan, r.due, r.paid, r.booked, r.principal, r.named, p_log; END IF;
    END LOOP;
END $$;

-- ein Storno: true = zurueckgenommen, false = zu Recht abgelehnt
CREATE FUNCTION pg_temp.undo(p_tx int, p_log text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE r jsonb := finance.fn_void_transaction(jsonb_build_object('transaction_id', p_tx)); v led%ROWTYPE; v_code text;
BEGIN
    SELECT * INTO v FROM led WHERE tx = p_tx;
    v_code := CASE WHEN v.kind <> 'refi' AND EXISTS (SELECT 1 FROM led WHERE loan = v.loan AND kind = 'refi') THEN 'loan_replaced' END;
    IF (r->>'ok')::boolean IS DISTINCT FROM (v_code IS NULL) OR r->>'code' IS DISTINCT FROM v_code THEN
        RAISE EXCEPTION 'FAIL Z5 Storno von %: % statt % | %', v.kind, r, v_code, p_log; END IF;
    IF v_code IS NULL THEN DELETE FROM led WHERE tx = p_tx; END IF;
    RETURN v_code IS NULL;
END $$;

DO $$
DECLARE
    v_run int; v_step int; v_giro int; v_worth0 numeric; v_worth numeric; r jsonb; c record; d record; v_log text; v_dice numeric; v_x numeric; v_n int := 0;
    v_t date := core.fn_today(); v_first int; v_new int; v_cnt jsonb := '{}'; v_kind text;
    v_due date; v_rec date; v_again led%ROWTYPE; v_max numeric; v_tx int;
BEGIN
    PERFORM setseed(0.4711);
    FOR v_run IN 1..16 LOOP
        TRUNCATE led, lo; v_rec := v_t - 6;
        v_giro := (finance.fn_create_account(jsonb_build_object('name', '__prop_lro_giro' || v_run || '__', 'account_type', 'cash'))->>'account_id')::int;
        v_worth0 := pg_temp.worth();
        r := finance.fn_create_loan(jsonb_build_object('name', '__prop_lro_' || v_run || '_0__', 'lender', 'Buchenbank', 'original_amount', 6000,
                 'disbursement_date', v_t - 80, 'interest_rate', CASE v_run % 4 WHEN 0 THEN 0 ELSE 14.2 END, 'monthly_annuity', 700,
                 'first_payment_date', v_t - 50, 'debit_account_id', v_giro));
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL: %', r; END IF;
        v_first := (r->>'loan_id')::int; v_log := 'Lauf ' || v_run || ':';
        INSERT INTO lo VALUES (v_first, (r->>'loan_account_id')::int, 6000, CASE v_run % 4 WHEN 0 THEN 0 ELSE 14.2 END, 700);
        FOR v_step IN 1..14 LOOP
            v_dice := random();
            v_again := NULL;
            SELECT lo.*, l.recurring_payment_id AS rp, l.name, pg_temp.debt(lo.loan) AS debt INTO c FROM lo JOIN finance.loans l ON l.id = lo.loan
             WHERE pg_temp.debt(lo.loan) > 0 ORDER BY random() LIMIT 1;
            v_kind := CASE WHEN v_dice > 0.94 AND v_rec < v_t - 1 THEN 'check' WHEN c.loan IS NULL OR v_dice > 0.76 THEN 'void' WHEN v_dice < 0.27 THEN 'rate'
                           WHEN v_dice < 0.4 THEN 'extra' WHEN v_dice < 0.58 THEN 'auto' WHEN v_dice < 0.64 THEN 'refi' WHEN v_dice < 0.67 THEN 'payoff' ELSE 'again' END;
            IF v_kind = 'again' THEN   -- eine Zahlung stornieren und gleich noch einmal buchen
                SELECT * INTO v_again FROM led WHERE kind IN ('rate', 'extra') AND pg_temp.debt(loan) > 0 AND named IS NULL ORDER BY random() LIMIT 1;
                CONTINUE WHEN NOT FOUND;
                v_log := v_log || ' again ' || v_again.kind || ' K' || v_again.loan;
                CONTINUE WHEN NOT pg_temp.undo(v_again.tx, v_log);
                CONTINUE WHEN v_again.kind = 'rate' AND v_again.due IS NULL;
                PERFORM pg_temp.verify(v_giro, v_worth0, v_log);
                v_cnt := v_cnt || jsonb_build_object('again', COALESCE((v_cnt->>'again')::int, 0) + 1);
                SELECT lo.*, l.recurring_payment_id AS rp, l.name, pg_temp.debt(lo.loan) AS debt INTO c FROM lo JOIN finance.loans l ON l.id = lo.loan WHERE lo.loan = v_again.loan;
                v_kind := CASE v_again.kind WHEN 'rate' THEN 'rate' ELSE 'auto' END;
            END IF;
            IF v_kind = 'rate' THEN
                SELECT * INTO d FROM finance.fn_recurring_due_open(v_t - 89, v_t + 95) o
                 WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(c.rp))
                   AND (v_again.tx IS NULL OR o.due_date = v_again.due) ORDER BY random() LIMIT 1;
                CONTINUE WHEN NOT FOUND;
                r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', d.recurring_payment_id, 'due_date', d.due_date, 'transaction_date', v_t));
                v_log := v_log || ' rate ' || d.due_date || ' K' || c.loan;
                v_due := d.due_date;
            ELSIF v_kind = 'extra' THEN
                v_x := LEAST(c.debt, round((50 + random() * 900)::numeric, 2));
                r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', c.loan, 'loan_account_id', c.acc, 'debit_account_id', v_giro,
                         'payment_amount', v_x, 'principal_amount', v_x, 'payment_date', v_t));
                v_log := v_log || ' extra ' || v_x || ' K' || c.loan;
                IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'principal_amount')::numeric IS DISTINCT FROM v_x THEN
                    RAISE EXCEPTION 'FAIL Sondertilgung: % | %', r, v_log; END IF;
                v_due := NULL;
            ELSIF v_kind = 'auto' THEN
                v_x := COALESCE(v_again.paid, round((75 + random() * 900)::numeric, 2));
                CONTINUE WHEN v_x >= c.debt OR v_x = c.rate;
                r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', c.loan, 'loan_account_id', c.acc, 'debit_account_id', v_giro,
                         'payment_amount', v_x, 'payment_date', v_t));
                v_log := v_log || ' auto ' || v_x || ' K' || c.loan;
                v_due := NULL;
            ELSIF v_kind = 'check' THEN   -- Kontoabgleich ohne Differenz: Termine bis 10 Tage davor gelten als erledigt
                v_rec := v_rec + 1;
                r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_giro, 'confirmed_balance', finance.fn_get_balance_as_of(v_giro, v_rec),
                         'reconciliation_date', v_rec));
                v_log := v_log || ' check';
                IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'difference')::numeric <> 0 THEN RAISE EXCEPTION 'FAIL Abgleich: % | %', r, v_log; END IF;
            ELSIF v_kind = 'refi' THEN
                v_n := v_n + 1; v_worth := pg_temp.worth();
                r := finance.fn_create_loan(jsonb_build_object('name', '__prop_lro_neu_' || v_n || '__', 'lender', 'Lindenbank', 'original_amount', c.debt,
                         'disbursement_date', v_t, 'interest_rate', c.pct, 'monthly_annuity', 650, 'first_payment_date', v_t + 20, 'debit_account_id', v_giro));
                IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL neuer Kredit: % | %', r, v_log; END IF;
                INSERT INTO lo VALUES ((r->>'loan_id')::int, (r->>'loan_account_id')::int, c.debt, c.pct, 650);
                v_log := v_log || ' refi K' || c.loan || '->K' || (r->>'loan_id');
                r := finance.fn_settle_loan(jsonb_build_object('loan_name', c.name, 'new_loan_name', '__prop_lro_neu_' || v_n || '__'));
                IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.worth() IS DISTINCT FROM v_worth THEN
                    RAISE EXCEPTION 'FAIL Z2 Umschuldung: % | %', r, v_log; END IF;
                INSERT INTO led VALUES ((r->>'principal_tx_id')::int, c.loan, 'refi', c.debt, 0, NULL, NULL);
            ELSIF v_kind = 'payoff' THEN
                r := finance.fn_settle_loan(jsonb_build_object('loan_name', c.name, 'debit_account_id', v_giro));
                v_log := v_log || ' payoff K' || c.loan;
                IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Abloesung: % | %', r, v_log; END IF;
                INSERT INTO led VALUES ((r->>'settlement_tx_id')::int, c.loan, 'payoff', c.debt, c.debt, NULL, NULL);
            ELSE
                SELECT * INTO d FROM led ORDER BY random() LIMIT 1;
                CONTINUE WHEN NOT FOUND;
                v_log := v_log || ' void ' || d.kind || ' K' || d.loan;
                PERFORM pg_temp.undo(d.tx, v_log);
            END IF;
            IF v_kind IN ('rate', 'extra', 'auto') THEN
                IF (r->>'ok')::boolean IS DISTINCT FROM true THEN   -- nur, weil der Kredit sonst ins Guthaben kaeme: nichts gebucht, der genannte Betrag geht
                    PERFORM pg_temp.verify(v_giro, v_worth0, v_log);
                    v_max := (r->>'payoff_amount')::numeric;
                    IF v_max IS NULL AND r->>'code' IS DISTINCT FROM 'payoff_first' THEN RAISE EXCEPTION 'FAIL Z5 Ablehnung ohne Weg: % | %', r, v_log; END IF;
                    v_cnt := v_cnt || jsonb_build_object('zu_viel', COALESCE((v_cnt->>'zu_viel')::int, 0) + 1);
                    CONTINUE WHEN v_max IS NULL;
                    v_log := v_log || ' -> ' || v_max;
                    r := CASE v_kind WHEN 'rate' THEN finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', d.recurring_payment_id,
                                                          'due_date', d.due_date, 'transaction_date', v_t, 'amount', v_max))
                                     ELSE finance.fn_book_loan_payment(jsonb_build_object('loan_id', c.loan, 'loan_account_id', c.acc, 'debit_account_id', v_giro,
                                                          'payment_amount', v_max, 'payment_date', v_t)) END;
                    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Z5 genannter Betrag geht nicht: % | %', r, v_log; END IF;
                END IF;
                SELECT max(t.id) INTO v_tx FROM finance.transactions t WHERE t.loan_id = c.loan AND t.account_id = v_giro;
                INSERT INTO led SELECT t.id, c.loan, CASE v_kind WHEN 'auto' THEN 'extra' ELSE v_kind END, 0, -t.amount, t.recurring_due_date,
                                       CASE v_kind WHEN 'extra' THEN v_x END FROM finance.transactions t WHERE t.id = v_tx;
            END IF;
            PERFORM pg_temp.stamp();
            v_cnt := v_cnt || jsonb_build_object(v_kind, COALESCE((v_cnt->>v_kind)::int, 0) + 1);
            PERFORM pg_temp.verify(v_giro, v_worth0, v_log);
        END LOOP;

        -- Z5 alles zuruecknehmen: in zufaelliger Reihenfolge, Abgelehntes nach seiner Umschuldung noch einmal; neue Kredite loeschen
        v_log := v_log || ' | zurueck:';
        WHILE EXISTS (SELECT 1 FROM led) LOOP
            v_step := (SELECT count(*) FROM led);
            FOR d IN SELECT * FROM led ORDER BY random() LOOP
                v_log := v_log || ' ' || d.kind || ' K' || d.loan;
                IF pg_temp.undo(d.tx, v_log) THEN PERFORM pg_temp.verify(v_giro, v_worth0, v_log); END IF;
            END LOOP;
            IF (SELECT count(*) FROM led) = v_step THEN RAISE EXCEPTION 'FAIL Z5 nichts laesst sich mehr stornieren | %', v_log; END IF;
        END LOOP;
        FOR d IN SELECT l.name, lo.loan FROM lo JOIN finance.loans l ON l.id = lo.loan WHERE lo.loan <> v_first LOOP
            r := finance.fn_delete_loan(jsonb_build_object('loan_name', d.name));
            IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Z5 neuen Kredit loeschen: % | %', r, v_log; END IF;
            DELETE FROM lo WHERE loan = d.loan;
        END LOOP;
        PERFORM pg_temp.verify(v_giro, v_worth0, v_log);
        IF pg_temp.debt(v_first) <> 6000 OR finance.fn_get_balance(v_giro) <> 0 THEN RAISE EXCEPTION 'FAIL Z5 Stand am Ende | %', v_log; END IF;
        PERFORM finance.fn_delete_loan(jsonb_build_object('loan_name', '__prop_lro_' || v_run || '_0__'));
    END LOOP;
    -- ohne diese Zaehlung bliebe unbemerkt, wenn eine Art nie vorkaeme
    IF (SELECT count(*) FROM jsonb_each_text(v_cnt) WHERE value::int >= 5) < 8 THEN RAISE EXCEPTION 'FAIL zu wenig Faelle: %', v_cnt; END IF;
    RAISE NOTICE 'PASS prop loan random order [%]', v_cnt;
END $$;

ROLLBACK;
