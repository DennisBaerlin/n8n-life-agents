-- tests/db/finance/test_prop_loan_random_order.sql
-- Eigenschafts-Test: Rate, Sondertilgung (mit und ohne genannte Tilgung), Kontoabgleich und seine Ruecknahme, Umschuldung, Abloesung, Storno und
-- Storno mit Neubuchung in beliebiger Reihenfolge (feste Zufallsfolge). Er prueft, dass alle Zahlen zusammenpassen und jeder Termin seinen Zins genau
-- einmal traegt; dafuer fuehrt er ein eigenes Buch (led, skp) und fragt keine fn_loan_*. Die Aufteilung je Zahlung pruefen
-- test_fn_loan_reallocate.sql (von Hand) und test_prop_loan_resplit_vs_fresh.sql.
--   Z1 nach jedem Schritt: Restschuld jedes Kredits = Eroeffnung minus aller noch gebuchten Tilgungen, an Kreditkonto und loan_overview
--   Z2 nach jedem Schritt: Girokonto und Vermoegen haben sich genau um Zahlungen bzw. Zinsen veraendert, eine Umschuldung aendert beide nicht
--   Z3 nach jedem Schritt: ohne Restschuld ist der Kredit abbezahlt oder umgeschuldet und fordert keine Rate; mit Restschuld laeuft er
--   Z4 ohne Zins ist die Summe der Raten in der Vorschau genau die Restschuld
--   Z5 abgelehnt wird ein Storno nur bei einem umgeschuldeten Kredit, eine Ruecknahme nur, wenn er danach wieder Schuld truege; Abgelehntes aendert nichts, und der Betrag, den sie nennt,
--      geht; am Ende laesst sich alles zuruecknehmen, Stand wie am Anfang
--   Z6 nach jedem Schritt: jeder Betrag bleibt, eine genannte Tilgung auch; keine Zahlung traegt mehr Zins als ihren Betrag oder weniger als 0,
--      ein Kredit ohne Zins gar keinen
--   Z7 nach jedem Schritt: noch einmal neu aufteilen aendert keine Buchung, noch einmal oeffnen keinen Status
--   Z8 nach jedem Schritt: Zins aller Zahlungen eines Termins zusammen = ein Monatszins auf die Schuld am Termin (pg_temp.term_interest)
-- Werte erfunden.
BEGIN;

CREATE TEMP TABLE led (tx int PRIMARY KEY, loan int, kind text, principal numeric, paid numeric, due date, named numeric);   -- noch gebuchte Vorgaenge
CREATE TEMP TABLE lo (loan int PRIMARY KEY, acc int, opening numeric, pct numeric, rate numeric, first date);                 -- vorhandene Kredite
CREATE TEMP TABLE skp (loan int, term date, rec int, after_tx int);   -- von einem Abgleich erledigte Raten-Termine; Zahlungen mit id > after_tx kamen danach

-- Termin einer Sondertilgung an p_day: der juengste bis dahin, vor der ersten Rate diese
CREATE FUNCTION pg_temp.term_of(p_first date, p_day date) RETURNS date LANGUAGE sql AS $$
    SELECT COALESCE(max(d) FILTER (WHERE d <= p_day), min(d)) FROM (SELECT (p_first + make_interval(months => i))::date AS d FROM generate_series(0, 12) i) x $$;

-- Raten und Sondertilgungen mit ihrem Termin
CREATE TEMP VIEW buch AS
    SELECT led.*, t.transaction_date AS day, coalesce(led.due, pg_temp.term_of(lo.first, t.transaction_date)) AS term
      FROM led JOIN lo ON lo.loan = led.loan JOIN finance.transactions t ON t.id = led.tx WHERE led.kind IN ('rate', 'extra');

CREATE FUNCTION pg_temp.worth() RETURNS numeric LANGUAGE sql AS $$ SELECT COALESCE(sum(value_eur), 0) FROM finance.networth_items $$;
CREATE FUNCTION pg_temp.debt(p_loan int) RETURNS numeric LANGUAGE sql AS $$
    SELECT lo.opening - COALESCE((SELECT sum(principal) FROM led WHERE led.loan = lo.loan), 0) FROM lo WHERE lo.loan = p_loan $$;
-- Tilgung jeder Zahlung, wie sie jetzt gespeichert ist: das Bein auf dem Kreditkonto
CREATE FUNCTION pg_temp.sync() RETURNS void LANGUAGE sql AS $$
    UPDATE led SET principal = COALESCE((SELECT sum(x.amount) FROM finance.transactions t JOIN finance.transactions x ON x.group_id = t.group_id
                                          WHERE t.id = led.tx AND x.account_id = lo.acc), 0) FROM lo WHERE lo.loan = led.loan AND led.kind IN ('rate', 'extra') $$;
-- now() steht in der Transaktion still: Buchungen und Abgleiche bekommen ihre echte Reihenfolge, alle in der Vergangenheit
CREATE SEQUENCE pg_temp.takt;
CREATE SEQUENCE pg_temp.neu_geteilt;   -- Ruecknahmen, nach denen ein Zins wandert
CREATE SEQUENCE pg_temp.abgelehnt;     -- Ruecknahmen, die zu Recht abgelehnt sind
CREATE FUNCTION pg_temp.stamp() RETURNS void LANGUAGE plpgsql AS $$
DECLARE v timestamptz := now() - interval '1 day' + nextval('pg_temp.takt') * interval '1 second';
BEGIN
    UPDATE finance.transactions SET created_at = v WHERE created_at = now() AND loan_id IN (SELECT loan FROM lo);
    UPDATE finance.recurring_payment_skips SET skipped_at = v WHERE skipped_at = now();
END $$;

CREATE FUNCTION pg_temp.legs() RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(t.id || ':' || t.amount || ':' || COALESCE(t.description, ''), ',' ORDER BY t.id) FROM finance.transactions t WHERE t.loan_id IN (SELECT loan FROM lo) $$;

-- Was der Termin an Zins traegt, einfach nachgerechnet: Monatszins auf Eroeffnung minus aller Tilgungen davor, getragen der Reihe nach. Nichts traegt
-- eine Sondertilgung, wenn die Rate gebucht ist oder ein Abgleich den Termin vor ihr erledigt hat. p_payoff: Diese Zahlung loest den Kredit samt
-- Monatszins ab, sie zaehlt als letzte und traegt dann den Zins auf das, was sie tilgt.
CREATE FUNCTION pg_temp.term_interest(p_loan int, p_term date, p_payoff int DEFAULT NULL) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE k lo%ROWTYPE; r record; v_base numeric; v_paid numeric := 0; v_due numeric; v_held boolean;
BEGIN
    SELECT * INTO k FROM lo WHERE loan = p_loan;
    SELECT k.opening - COALESCE(sum(b.principal), 0) INTO v_base FROM buch b
     WHERE b.loan = p_loan AND (b.term < p_term OR (b.term = p_term AND b.named IS NOT NULL AND b.day < p_term));
    v_held := EXISTS (SELECT 1 FROM buch b WHERE b.loan = p_loan AND b.term = p_term AND b.kind = 'rate' AND b.principal > 0);
    FOR r IN SELECT b.*, EXISTS (SELECT 1 FROM skp x WHERE x.loan = p_loan AND x.term = p_term AND x.after_tx < b.tx) AS late,
                    COALESCE((SELECT sum(o.principal) FROM led o WHERE o.loan = p_loan AND o.kind IN ('payoff', 'refi') AND o.tx < b.tx AND core.fn_today() < p_term), 0) AS off
               FROM buch b WHERE b.loan = p_loan AND b.term = p_term AND b.named IS NULL ORDER BY b.tx IS NOT DISTINCT FROM p_payoff, b.tx LOOP
        v_due := GREATEST(0, round((v_base - r.off) * k.pct / 1200, 2) - v_paid);
        IF r.kind = 'extra' AND (r.late OR v_held) THEN v_due := CASE WHEN r.tx = p_payoff THEN round(r.principal * k.pct / 1200, 2) ELSE 0 END; END IF;
        v_paid := v_paid + LEAST(v_due, r.paid);
    END LOOP;
    RETURN v_paid;
END $$;

-- p_full = false: ohne Vermoegen und Vorschau (Z2 bis Z4), die kosten fast die ganze Laufzeit
CREATE FUNCTION pg_temp.verify(p_giro int, p_worth0 numeric, p_log text, p_full boolean DEFAULT TRUE) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record; v_paid numeric; v_sum numeric; v_legs text := pg_temp.legs();
BEGIN
    PERFORM finance.fn_loan_reallocate(loan) FROM lo;
    IF pg_temp.legs() IS DISTINCT FROM v_legs THEN RAISE EXCEPTION 'FAIL Z7 vorher %, nachher % | %', v_legs, pg_temp.legs(), p_log; END IF;
    IF finance.fn_loan_reopen(ARRAY(SELECT loan FROM lo)) <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL Z7 ein erledigter Kredit trug noch Schuld | %', p_log; END IF;
    PERFORM pg_temp.sync();
    IF p_full THEN
    v_paid := COALESCE((SELECT sum(paid) FROM led), 0);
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
    END IF;
    FOR r IN SELECT led.*, lo.pct, -t.amount AS booked FROM led JOIN lo USING (loan) JOIN finance.transactions t ON t.id = led.tx WHERE kind IN ('rate', 'extra') LOOP
        IF r.booked IS DISTINCT FROM r.paid OR r.principal NOT BETWEEN 0 AND r.paid OR (r.pct = 0 AND r.principal <> r.paid)
           OR (r.named IS NOT NULL AND r.principal <> r.named) THEN
            RAISE EXCEPTION 'FAIL Z6 % K% Termin %: Betrag %, gebucht %, Tilgung %, genannt % | %', r.kind, r.loan, r.due, r.paid, r.booked, r.principal, r.named, p_log; END IF;
    END LOOP;
    FOR r IN SELECT b.loan, b.term, sum(b.paid - b.principal) AS booked, pg_temp.term_interest(b.loan, b.term) AS due FROM buch b GROUP BY b.loan, b.term LOOP
        IF r.booked IS DISTINCT FROM r.due AND NOT (pg_temp.debt(r.loan) = 0 AND NOT EXISTS (SELECT 1 FROM buch b WHERE b.loan = r.loan AND b.term > r.term)
               AND EXISTS (SELECT 1 FROM buch b WHERE b.loan = r.loan AND b.term = r.term AND b.kind = 'extra' AND b.named IS NULL
                                                  AND r.booked = pg_temp.term_interest(r.loan, r.term, b.tx))) THEN
            RAISE EXCEPTION 'FAIL Z8 K% Termin %: Zins gebucht %, einmal faellig % | %', r.loan, r.term, r.booked, r.due, p_log; END IF;
    END LOOP;
END $$;

-- Ruecknahme des juengsten Abgleichs: true = zurueckgenommen, false = zu Recht abgelehnt. Zu Recht nur, wenn ein umgeschuldeter Kredit danach wirklich wieder
-- Schuld truege: Ohne diesen Abgleich faellt an einem seiner Termine mehr Zins an, als dort gebucht ist
CREATE FUNCTION pg_temp.uncheck(p_giro int, p_log text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE r jsonb; v_old skp[]; v_no boolean; v_legs text := pg_temp.legs();
BEGIN
    WITH d AS (DELETE FROM skp WHERE rec = (SELECT max(rec) FROM skp) RETURNING skp) SELECT array_agg(d.skp) INTO v_old FROM d;
    v_no := EXISTS (SELECT 1 FROM buch b JOIN led f ON f.loan = b.loan AND f.kind = 'refi' GROUP BY b.loan, b.term HAVING pg_temp.term_interest(b.loan, b.term) > sum(b.paid - b.principal));
    r := finance.fn_void_bank_statement(jsonb_build_object('account_id', p_giro));
    IF (r->>'ok')::boolean IS NOT DISTINCT FROM v_no OR (v_no AND (r->>'reason' NOT LIKE '%was refinanced%take this reconciliation back%' OR pg_temp.legs() IS DISTINCT FROM v_legs)) THEN
        RAISE EXCEPTION 'FAIL Z5 Ruecknahme, Ablehnung erwartet %: % | %', v_no, r, p_log; END IF;
    IF v_no THEN INSERT INTO skp SELECT * FROM unnest(v_old); PERFORM nextval('pg_temp.abgelehnt'); RETURN false; END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'card_lines') e WHERE e->>'value' LIKE 'finance.note.loan_resplit_%') THEN PERFORM nextval('pg_temp.neu_geteilt'); END IF;
    RETURN true;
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
    PERFORM setseed(0.22);
    FOR v_run IN 1..82 LOOP
        TRUNCATE led, lo, skp; v_rec := v_t - 6;
        v_giro := (finance.fn_create_account(jsonb_build_object('name', '__prop_lro_giro' || v_run || '__', 'account_type', 'cash'))->>'account_id')::int;
        v_worth0 := pg_temp.worth();
        r := finance.fn_create_loan(jsonb_build_object('name', '__prop_lro_' || v_run || '_0__', 'lender', 'Buchenbank', 'original_amount', 6000,
                 'disbursement_date', v_t - 80, 'interest_rate', CASE v_run % 4 WHEN 0 THEN 0 ELSE 14.2 END, 'monthly_annuity', 700,
                 'first_payment_date', v_t - 50, 'debit_account_id', v_giro));
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL: %', r; END IF;
        v_first := (r->>'loan_id')::int; v_log := 'Lauf ' || v_run || ':';
        INSERT INTO lo VALUES (v_first, (r->>'loan_account_id')::int, 6000, CASE v_run % 4 WHEN 0 THEN 0 ELSE 14.2 END, 700, v_t - 50);
        FOR v_step IN 1..14 LOOP
            -- ab Lauf 17 dreht sich alles um Sondertilgungen vor und nach einem Abgleich, der zurueckgenommen wird
            -- ab Lauf 67 beginnt es mit Abgleich, Sondertilgung (abwechselnd ohne und mit genannter Tilgung), Umschuldung, Ruecknahme: mal zu Recht abgelehnt, mal nicht
            v_dice := CASE WHEN v_run > 66 AND v_step <= 4 THEN (ARRAY[0.9, 0.3 + 0.1 * (v_run % 2), 0.56, 0.82])[v_step] WHEN v_run <= 16 THEN random() ELSE (ARRAY[0.1, 0.3, 0.4, 0.45, 0.5, 0.52, 0.6, 0.75, 0.82, 0.9])[1 + floor(random() * 10)::int] END;
            v_again := NULL;
            -- gezogen wird immer aus sortierten Zeilen: sonst haengt die feste Zufallsfolge an der Lesereihenfolge (Tabellen-Statistik)
            SELECT * INTO c FROM (SELECT lo.*, l.recurring_payment_id AS rp, l.name, pg_temp.debt(lo.loan) AS debt FROM lo JOIN finance.loans l ON l.id = lo.loan
             WHERE pg_temp.debt(lo.loan) > 0 ORDER BY lo.loan) s ORDER BY random() LIMIT 1;
            v_kind := CASE WHEN v_dice > 0.88 AND v_rec < v_t - 1 THEN 'check' WHEN v_dice > 0.79 AND v_rec > v_t - 6 THEN 'uncheck' WHEN c.loan IS NULL OR v_dice > 0.7 THEN 'void' WHEN v_dice < 0.25 THEN 'rate'
                           WHEN v_dice < 0.36 THEN 'extra' WHEN v_dice < 0.54 THEN 'auto' WHEN v_dice < 0.59 THEN 'refi' WHEN v_dice < 0.62 THEN 'payoff' ELSE 'again' END;
            IF v_kind = 'again' THEN   -- eine Zahlung stornieren und gleich noch einmal buchen
                SELECT * INTO v_again FROM (SELECT * FROM led WHERE kind IN ('rate', 'extra') AND pg_temp.debt(loan) > 0 AND named IS NULL ORDER BY tx) s ORDER BY random() LIMIT 1;
                CONTINUE WHEN NOT FOUND;
                v_log := v_log || ' again ' || v_again.kind || ' K' || v_again.loan;
                CONTINUE WHEN NOT pg_temp.undo(v_again.tx, v_log);
                CONTINUE WHEN v_again.kind = 'rate' AND v_again.due IS NULL;
                PERFORM pg_temp.verify(v_giro, v_worth0, v_log, v_run <= 16);
                v_cnt := v_cnt || jsonb_build_object('again', COALESCE((v_cnt->>'again')::int, 0) + 1);
                SELECT lo.*, l.recurring_payment_id AS rp, l.name, pg_temp.debt(lo.loan) AS debt INTO c FROM lo JOIN finance.loans l ON l.id = lo.loan WHERE lo.loan = v_again.loan;
                v_kind := CASE v_again.kind WHEN 'rate' THEN 'rate' ELSE 'auto' END;
            END IF;
            IF v_kind = 'rate' THEN
                SELECT * INTO d FROM (SELECT * FROM finance.fn_recurring_due_open(v_t - 89, v_t + 95) o
                 WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(c.rp))
                   AND (v_again.tx IS NULL OR o.due_date = v_again.due) ORDER BY o.due_date, o.recurring_payment_id) s ORDER BY random() LIMIT 1;
                CONTINUE WHEN NOT FOUND;
                r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', d.recurring_payment_id, 'due_date', d.due_date, 'transaction_date', v_t));
                v_log := v_log || ' rate ' || d.due_date || ' K' || c.loan;
                v_due := d.due_date;
            ELSIF v_kind = 'extra' THEN
                v_x := LEAST(c.debt, round((50 + random() * 900)::numeric, 2));
                r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', c.loan, 'loan_account_id', c.acc, 'debit_account_id', v_giro,
                         'payment_amount', v_x, 'principal_amount', v_x, 'payment_date', v_t));
                v_log := v_log || ' extra ' || v_x || ' K' || c.loan;
                -- abgelehnt nur, wenn der Kredit abgeloest ist oder sie den Zins schon gebuchter Zahlungen senkt (Termin nach heute): Dann waere der Rest zu klein
                IF (r->>'ok')::boolean IS FALSE AND (r->>'code' = 'payoff_first' OR pg_temp.term_of(c.first, v_t) > v_t OR EXISTS (SELECT 1 FROM buch b WHERE b.loan = c.loan AND b.term > pg_temp.term_of(c.first, v_t))) THEN
                    v_kind := 'auto';
                ELSIF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'principal_amount')::numeric IS DISTINCT FROM v_x THEN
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
                -- auch ohne erledigten Termin eine Zeile: Die Ruecknahme trifft immer den juengsten Abgleich
                INSERT INTO skp SELECT lo.loan, (x->>'due_date')::date, (r->>'reconciliation_id')::int, (SELECT max(id) FROM finance.transactions)
                  FROM (SELECT NULL::jsonb AS x UNION ALL SELECT jsonb_array_elements(r->'skipped')) e
                  LEFT JOIN (lo JOIN finance.loans l ON l.id = lo.loan) ON (x->>'recurring_payment_id')::int IN (SELECT finance.fn_recurring_lineage(l.recurring_payment_id));
            ELSIF v_kind = 'uncheck' THEN
                v_log := v_log || ' uncheck';
                IF pg_temp.uncheck(v_giro, v_log) THEN v_rec := v_rec - 1; END IF;
            ELSIF v_kind = 'refi' THEN
                v_n := v_n + 1; v_worth := pg_temp.worth();
                r := finance.fn_create_loan(jsonb_build_object('name', '__prop_lro_neu_' || v_n || '__', 'lender', 'Lindenbank', 'original_amount', c.debt,
                         'disbursement_date', v_t, 'interest_rate', c.pct, 'monthly_annuity', 650, 'first_payment_date', v_t + 20, 'debit_account_id', v_giro));
                IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL neuer Kredit: % | %', r, v_log; END IF;
                INSERT INTO lo VALUES ((r->>'loan_id')::int, (r->>'loan_account_id')::int, c.debt, c.pct, 650, v_t + 20);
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
                SELECT * INTO d FROM (SELECT * FROM led ORDER BY tx) s ORDER BY random() LIMIT 1;
                CONTINUE WHEN NOT FOUND;
                v_log := v_log || ' void ' || d.kind || ' K' || d.loan;
                PERFORM pg_temp.undo(d.tx, v_log);
            END IF;
            IF v_kind IN ('rate', 'extra', 'auto') THEN
                IF (r->>'ok')::boolean IS DISTINCT FROM true THEN   -- nur, weil der Kredit sonst ins Guthaben kaeme: nichts gebucht, der genannte Betrag geht
                    PERFORM pg_temp.verify(v_giro, v_worth0, v_log, v_run <= 16);
                    v_max := (r->>'payoff_amount')::numeric;
                    IF v_max IS NULL AND r->>'code' IS DISTINCT FROM 'payoff_first' THEN RAISE EXCEPTION 'FAIL Z5 Ablehnung ohne Weg: % | %', r, v_log; END IF;
                    v_cnt := v_cnt || jsonb_build_object('zu_viel', COALESCE((v_cnt->>'zu_viel')::int, 0) + 1);
                    CONTINUE WHEN v_max IS NULL;
                    v_log := v_log || ' -> ' || v_max;
                    IF v_kind = 'rate' THEN   -- kein CASE: d ist sonst die Zeile eines Stornos ohne diese Felder
                        r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', d.recurring_payment_id,
                                 'due_date', d.due_date, 'transaction_date', v_t, 'amount', v_max));
                    ELSE
                        r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', c.loan, 'loan_account_id', c.acc, 'debit_account_id', v_giro,
                                 'payment_amount', v_max, 'payment_date', v_t));
                    END IF;
                    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Z5 genannter Betrag geht nicht: % | %', r, v_log; END IF;
                END IF;
                SELECT max(t.id) INTO v_tx FROM finance.transactions t WHERE t.loan_id = c.loan AND t.account_id = v_giro;
                INSERT INTO led SELECT t.id, c.loan, CASE v_kind WHEN 'auto' THEN 'extra' ELSE v_kind END, 0, -t.amount, t.recurring_due_date,
                                       CASE v_kind WHEN 'extra' THEN v_x END FROM finance.transactions t WHERE t.id = v_tx;
            END IF;
            PERFORM pg_temp.stamp();
            v_cnt := v_cnt || jsonb_build_object(v_kind, COALESCE((v_cnt->>v_kind)::int, 0) + 1);
            PERFORM pg_temp.verify(v_giro, v_worth0, v_log, v_run <= 16);
        END LOOP;

        -- Z5 alles zuruecknehmen: in zufaelliger Reihenfolge, Abgelehntes nach seiner Umschuldung noch einmal; neue Kredite loeschen
        v_log := v_log || ' | zurueck:';
        WHILE EXISTS (SELECT 1 FROM led) OR EXISTS (SELECT 1 FROM skp) LOOP
            v_step := (SELECT count(*) FROM led) + (SELECT count(*) FROM skp);
            FOR d IN SELECT * FROM (SELECT * FROM led ORDER BY tx) s ORDER BY random() LOOP
                v_log := v_log || ' ' || d.kind || ' K' || d.loan;
                IF pg_temp.undo(d.tx, v_log) THEN PERFORM pg_temp.verify(v_giro, v_worth0, v_log, v_run <= 16); END IF;
            END LOOP;
            IF EXISTS (SELECT 1 FROM skp) THEN
                v_log := v_log || ' uncheck';
                IF pg_temp.uncheck(v_giro, v_log) THEN PERFORM pg_temp.verify(v_giro, v_worth0, v_log, v_run <= 16); END IF;
            END IF;
            IF (SELECT count(*) FROM led) + (SELECT count(*) FROM skp) = v_step THEN RAISE EXCEPTION 'FAIL Z5 nichts laesst sich mehr stornieren | %', v_log; END IF;
        END LOOP;
        FOR d IN SELECT l.name, lo.loan FROM lo JOIN finance.loans l ON l.id = lo.loan WHERE lo.loan <> v_first LOOP
            r := finance.fn_delete_loan(jsonb_build_object('loan_name', d.name));
            IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Z5 neuen Kredit loeschen: % | %', r, v_log; END IF;
            DELETE FROM lo WHERE loan = d.loan;
        END LOOP;
        PERFORM pg_temp.verify(v_giro, v_worth0, v_log, v_run <= 16);
        IF pg_temp.debt(v_first) <> 6000 OR finance.fn_get_balance(v_giro) <> 0 THEN RAISE EXCEPTION 'FAIL Z5 Stand am Ende | %', v_log; END IF;
        PERFORM finance.fn_delete_loan(jsonb_build_object('loan_name', '__prop_lro_' || v_run || '_0__'));
    END LOOP;
    v_cnt := v_cnt || jsonb_build_object('neu_geteilt', nextval('pg_temp.neu_geteilt') - 1, 'abgelehnt', nextval('pg_temp.abgelehnt') - 1);
    -- ohne diese Zaehlung bliebe unbemerkt, wenn eine Art nie vorkaeme
    IF (SELECT count(*) FROM jsonb_each_text(v_cnt) WHERE value::int >= 5) < 12 THEN RAISE EXCEPTION 'FAIL zu wenig Faelle: %', v_cnt; END IF;
    RAISE NOTICE 'PASS prop loan random order [%]', v_cnt;
END $$;

ROLLBACK;
