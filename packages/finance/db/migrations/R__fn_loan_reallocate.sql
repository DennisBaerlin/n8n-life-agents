-- ============================================================
-- fn_loan_reallocate (ATOMIC WRITE) -- die Zahlungen eines Kredits neu in Zins und Tilgung aufteilen
--   Gerufen nach jeder Buchung (fn_book_loan_payment), Ruecknahme (fn_loan_recompute) und Aenderung der Raten-Kette (fn_set_loan); der Aufrufer haelt die Sperre auf dem Saldo des Kreditkontos.
--   Schreibt nur, was sich aendert: das Tilgungs-Bein, faellt es auf 0, geht es ins Audit, entsteht es neu, traegt es group_id, Tag und Auszug der Zahlung;
--   dazu den Text. Betraege, Tage, Termine und Geldkonten bleiben. Zu jeder Zahlung gilt der Satz, der an ihr steht (transactions.loan_interest_rate).
--   Eingabe: p_loan_id; p_adopt = true vor der Aenderung: nur den Satz an Altbestand eintragen, den das System aufgeteilt hat (fn_loan_allocate).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_reallocate(p_loan_id int, p_adopt boolean DEFAULT FALSE)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    r RECORD;
BEGIN
    IF p_adopt THEN
        UPDATE finance.transactions t SET loan_interest_rate = a.rate_pct FROM finance.fn_loan_allocate(p_loan_id) a WHERE a.adopted AND t.id = a.tx_id;
        RETURN;
    END IF;
    FOR r IN SELECT * FROM finance.fn_loan_allocate(p_loan_id, '[]', false) a WHERE a.interest <> a.stored_interest LOOP
        IF r.principal = 0 THEN
            INSERT INTO finance.transaction_audit (transaction_id, payload) SELECT t.id, to_jsonb(t.*) FROM finance.transactions t WHERE t.id = r.leg_id;
            DELETE FROM finance.transactions WHERE id = r.leg_id;
        ELSIF r.leg_id IS NULL THEN
            INSERT INTO finance.transactions (account_id, amount, transaction_date, category, loan_id, description, group_id, bank_statement_id)
            SELECT l.loan_account_id, r.principal, t.transaction_date, 'principal', l.id, 'Tilgung Kreditrate ' || t.transaction_date, t.group_id, t.bank_statement_id
              FROM finance.transactions t JOIN finance.loans l ON l.id = t.loan_id WHERE t.id = r.tx_id;
        ELSE
            UPDATE finance.transactions SET amount = r.principal WHERE id = r.leg_id;
        END IF;
        UPDATE finance.transactions SET description = 'Kreditrate ' || r.amount || ' EUR (Tilgung ' || r.principal || ' + Zins ' || r.interest || ')'
         WHERE id = r.tx_id AND description LIKE 'Kreditrate %(Tilgung %';
    END LOOP;
END;
$$;

-- ============================================================
-- fn_loan_recompute (ATOMIC WRITE) -- nach einer Ruecknahme: Kredite neu aufteilen, erst dann ihr Status
--   Erst nach dem Neurechnen steht die Restschuld fest: Ein abbezahlter Kredit, der wieder welche traegt, laeuft wieder (fn_loan_reopen). Truege ein
--   umgeschuldeter Kredit wieder Schuld, die der neue schon uebernommen hat: RAISE FN001 mit dem Weg; der Aufrufer rollt zurueck.
--   Eingabe: p_loans, p_account (Konto des zurueckgenommenen Abgleichs, sonst NULL). Rueckgabe: [{loan_id, status}] der wieder geoeffneten. Gerufen von fn_void_transaction und fn_void_bank_statement.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_recompute(p_loans int[], p_account int)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_bad JSONB;
BEGIN
    PERFORM finance.fn_loan_reallocate(l) FROM unnest(p_loans) l;
    v_bad := finance.fn_loan_replaced_refusal(ARRAY(SELECT l.id FROM finance.loans l JOIN finance.account_balances b ON b.account_id = l.loan_account_id
                                                     WHERE l.id = ANY (p_loans) AND b.balance < 0), '{}', 'take this reconciliation back', p_account);
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = v_bad->>'reason';
    END IF;
    RETURN finance.fn_loan_reopen(p_loans);
END;
$$;

-- ============================================================
-- fn_loan_lock_account (ATOMIC WRITE, nur Sperren) -- die Kredite, deren Zahlungen ueber ein Geldkonto laufen
--   Sperrt die Salden ihrer Kreditkonten. Vor der Sperre des Geldkontos rufen: Eine Kredit-Buchung sperrt in dieser Reihenfolge, andersherum verklemmten
--   sich beide. Eingabe: p_account_id. Rueckgabe: Kredit-ids mit einer Buchung oder einem Glied der Raten-Kette auf diesem Konto.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_lock_account(p_account_id int)
RETURNS int[] LANGUAGE plpgsql AS $$
DECLARE
    v_loans INT[] := ARRAY(SELECT l.id FROM finance.loans l
                            WHERE EXISTS (SELECT 1 FROM finance.transactions t WHERE t.loan_id = l.id AND t.account_id = p_account_id)
                               OR EXISTS (SELECT 1 FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(l.recurring_payment_id))
                                                                                       AND r.account_id = p_account_id)
                            ORDER BY l.id);
BEGIN
    PERFORM 1 FROM finance.account_balances b WHERE b.account_id IN (SELECT l.loan_account_id FROM finance.loans l WHERE l.id = ANY (v_loans))
      ORDER BY b.account_id FOR UPDATE;
    RETURN v_loans;
END;
$$;

-- ============================================================
-- fn_loan_interest_term (READ HELPER, STABLE) -- zu welchem Termin gehoert der Zins einer Zahlung ohne Termin-Stempel an diesem Tag?
--   Der juengste Termin der Raten-Kette in der Periode bis p_on, sonst der naechste in der Periode danach; die Periode ist die des Glieds, dem der
--   Termin gehoert. Gefragt wird der Rhythmus, nicht der Zustand: Auch ein uebersprungener (Kontoabgleich, Pause) oder pausierter Termin zaehlt, und
--   ein abgeloester Kredit rechnet mit den Enden seiner Kette davor (settled_from), sonst wechselte eine Zahlung nachtraeglich den Termin.
--   Eingabe: p_loan_id, p_on. Rueckgabe: (due_date, months = Monate je Raten-Periode); keine Zeile ohne Termin in der Naehe.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_interest_term(p_loan_id int, p_on date)
RETURNS TABLE(due_date date, months numeric) LANGUAGE sql STABLE AS $$
    WITH link AS (
        SELECT r.*, finance.fn_loan_period_months(r.id) AS per, CASE WHEN c.id IS NULL THEN r.valid_to ELSE c.valid_to END AS ends
          FROM finance.loans l
          JOIN finance.recurring_payments r ON r.id IN (SELECT finance.fn_recurring_lineage(l.recurring_payment_id))
          LEFT JOIN LATERAL (SELECT (e->>'id')::int AS id, (e->>'valid_to')::date AS valid_to
                               FROM jsonb_array_elements(COALESCE(l.settled_from->'chain', '[]'::jsonb)) e WHERE (e->>'id')::int = r.id) c ON true
         WHERE l.id = p_loan_id
    ), win AS (
        SELECT k.*, (p_on - k.per * interval '1 month')::date AS after, (p_on + k.per * interval '1 month')::date AS until FROM link k
    )
    SELECT x.d, x.per
      FROM (SELECT o.d, w.per
              FROM win w
             CROSS JOIN LATERAL finance.fn_schedule_occurrences(w.first_payment_date, w.schedule_interval, w.schedule_unit, w.schedule_day_of_month,
                           w.schedule_days_of_month, GREATEST(w.after + 1, w.valid_from), LEAST(w.until, w.ends - 1)) AS o(d)
             WHERE w.first_payment_date <= w.until
            UNION
            SELECT t.recurring_due_date, w.per FROM win w JOIN finance.transactions t ON t.recurring_payment_id = w.id
             WHERE t.recurring_due_date > w.after AND t.recurring_due_date <= w.until) x
     ORDER BY x.d > p_on, abs(x.d - p_on), x.per
     LIMIT 1;
$$;
DROP FUNCTION IF EXISTS finance.fn_loan_interest_due(int, date, numeric);
DROP FUNCTION IF EXISTS finance.fn_loan_interest_due_date(int, date, numeric);

-- ============================================================
-- fn_loan_term_interest (INTERNAL HELPER, IMMUTABLE — not tool-facing) -- wer traegt den Zins eines Termins?
--   Der Zins faellt genau einmal an. Zuerst zaehlt, was Zahlungen mit genannter Aufteilung schon tragen; die uebrigen tragen den Rest in der Reihenfolge
--   ihrer Eintragung. Hat die Rate stattgefunden (mit Tilgung gebucht oder beim Kontoabgleich erledigt), ist eine Sondertilgung reine Tilgung. Ausnahme: Die
--   Zahlung, die den Kredit samt Monatszins abloest, traegt diesen; sie zaehlt immer als letzte, sonst waere eine geloeschte Rate davor nicht neu buchbar.
--   Eingabe: p_base (Schuld am Termin), p_debt (Schuld vor den Zahlungen des Termins), p_months, je Zahlung in der Reihenfolge der Eintragung: p_amt,
--   p_named (genannter Zins, sonst NULL), p_pct, p_rate (ist die Rate), p_done (Termin war bei der Eintragung abgeglichen), p_off_base/p_off (davor
--   eingetragene Abloesungen bis zum Termin / alle); p_last (danach kommt keine Zahlung mehr).
--   Rueckgabe: o_int (Zins je Zahlung, hoechstens ihr Betrag), o_due (dasselbe ohne diese Grenze).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_term_interest(p_base numeric, p_debt numeric, p_months numeric, p_amt numeric[], p_named numeric[], p_pct numeric[],
    p_rate boolean[], p_done boolean[], p_off_base numeric[], p_off numeric[], p_last boolean, OUT o_int numeric[], OUT o_due numeric[])
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_n     INT := cardinality(p_amt);
    v_auto  INT[] := ARRAY(SELECT i FROM generate_series(1, cardinality(p_amt)) i WHERE p_named[i] IS NULL ORDER BY i);
    v_try   INT[];
    c       INT;   -- Kandidat fuer die abloesende Zahlung, 0 = keiner
    i       INT;
    v_paid  NUMERIC;
    v_prin  NUMERIC;
    v_held  BOOLEAN;
    v_rest  NUMERIC;
    v_month NUMERIC;
BEGIN
    v_try := CASE WHEN p_last THEN ARRAY(SELECT x FROM unnest(v_auto) x WHERE NOT p_rate[x] AND x < v_auto[cardinality(v_auto)] ORDER BY x DESC) ELSE '{}' END || 0;
    FOREACH c IN ARRAY v_try LOOP
        o_int := p_named; o_due := p_named;
        SELECT COALESCE(sum(p_named[x]), 0), COALESCE(sum(p_amt[x] - p_named[x]) FILTER (WHERE p_named[x] IS NOT NULL), 0),
               COALESCE(bool_or(p_rate[x] AND p_amt[x] > p_named[x]), false)
          INTO v_paid, v_prin, v_held FROM generate_series(1, v_n) x;
        FOREACH i IN ARRAY array_remove(v_auto, c) || CASE WHEN c > 0 THEN ARRAY[c] ELSE '{}'::int[] END LOOP
            o_due[i] := GREATEST(0, finance.fn_loan_monthly_interest(p_base - p_off_base[i], p_pct[i], p_months) - v_paid);
            v_rest := p_debt - v_prin - p_off[i];
            v_month := finance.fn_loan_monthly_interest(v_rest, p_pct[i], p_months);
            IF NOT p_rate[i] AND (v_held OR p_done[i]) THEN
                o_due[i] := CASE WHEN v_rest > 0 AND p_amt[i] >= v_rest + v_month THEN v_month ELSE 0 END;
            END IF;
            o_int[i] := LEAST(o_due[i], p_amt[i]);
            v_paid := v_paid + o_int[i];
            v_prin := v_prin + p_amt[i] - o_int[i];
            v_held := v_held OR (p_rate[i] AND p_amt[i] > o_int[i]);
        END LOOP;
        -- v_rest und v_month gehoeren hier noch zum Kandidaten
        EXIT WHEN c > 0 AND v_rest > 0 AND p_amt[c] >= v_rest + v_month;
    END LOOP;
END;
$$;

-- ============================================================
-- fn_loan_allocate (READ, STABLE) -- Zins und Tilgung aller Zahlungen eines Kredits, der Reihe nach gerechnet
--   Die eine Stelle, die den Zins einer Kredit-Zahlung entscheidet: Vorschau und Buchung (fn_get_loan_payment_split), Neurechnen (fn_loan_reallocate) und
--   kommende Raten (fn_upcoming_payments) fragen sie. Das Ergebnis haengt davon ab, welche Zahlungen es gibt, nicht wann sie eingetragen wurden; die
--   Eintragung zaehlt nur innerhalb eines Termins (fn_loan_term_interest).
--   Basis eines Termins = Eroeffnung minus aller Tilgungen davor (Rate mit ihrem Termin, sonst mit ihrem Tag). Eine vom System aufgeteilte Zahlung vor der
--   ersten Rate mindert deren Basis nicht (sie traegt deren Zins), eine Abloesung nur die Basis spaeter eingetragener Zahlungen. Ohne Termin in der Naehe
--   traegt jede Zahlung einen Monatszins auf die Schuld davor; am selben Tag zaehlt die groessere zuerst, damit die Eintragung nichts aendert.
--   Fest bleibt eine Zahlung ohne gespeicherten Satz: Aufteilung genannt (transactions.loan_split_named) oder Altbestand; p_adopt erkennt Altbestand, den das System aufgeteilt hat:
--   sein Zins ist genau der, den die Regel heute zum heutigen Satz ergibt (bei Zins 0 nur Raten).
--   Eingabe: p_loan_id; p_add = gedachte Zahlungen [{amount, date, due_date?, recurring_payment_id?, principal?, cap?}] in der Reihenfolge ihrer Eintragung,
--   nach allen vorhandenen (cap: hoechstens bis zur Restschuld samt Zins). Sie rechnen mit dem Satz der naechsten spaeteren Zahlung, sonst dem heutigen.
--   Rueckgabe je Zahlung, nach Termin: tx_id (Geld-Bein) + leg_id oder add_no, term_date, amount, interest, interest_due (ohne Grenze durch den Betrag),
--   principal, rate_pct (NULL = fest), stored_interest, adopted, is_rate, debt_left (Restschuld bis hier neu, danach gespeichert; letzte Zeile = am Ende).
--   Tests: tests/db/finance/test_fn_loan_reallocate.sql, test_prop_loan_resplit_vs_fresh.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_allocate(p_loan_id int, p_add jsonb DEFAULT '[]', p_adopt boolean DEFAULT TRUE)
RETURNS TABLE(tx_id int, leg_id int, add_no int, term_date date, amount numeric, interest numeric, interest_due numeric, principal numeric, rate_pct numeric,
              stored_interest numeric, adopted boolean, is_rate boolean, debt_left numeric)
-- jit = off: Die Kostenschaetzung der verschachtelten Mengen-Funktionen liegt weit ueber der Schwelle, das Uebersetzen dauerte Sekunden je Aufruf statt Millisekunden;
-- fester Plan: sonst plant jeder Aufruf die grosse Abfrage neu, die Haelfte der Laufzeit
LANGUAGE plpgsql STABLE ROWS 100 SET jit = off SET plan_cache_mode = force_generic_plan AS $$
DECLARE
    v_acc INT; v_pct NUMERIC; v_head INT; v_chain INT[]; v_open NUMERIC; v_run NUMERIC; v_opening NUMERIC;
    s_id INT[]; s_day DATE[]; s_amt NUMERIC[];                                  -- Abloesungen und Umschuldungen
    a_id INT[]; a_leg INT[]; a_no INT[]; a_term DATE[]; a_key DATE[]; a_amt NUMERIC[]; a_prin NUMERIC[]; a_pct NUMERIC[]; a_mon NUMERIC[];
    a_rate BOOLEAN[]; a_at TIMESTAMPTZ[]; a_cap BOOLEAN[]; a_cand BOOLEAN[]; a_named BOOLEAN[];
    n INT; a INT; b INT; e INT; i INT; v_pass INT; v_skip TIMESTAMPTZ; v_base NUMERIC; v_again BOOLEAN; v_off NUMERIC[]; v_offb NUMERIC[]; r RECORD;
BEGIN
    SELECT l.loan_account_id, l.interest_rate, l.recurring_payment_id, -COALESCE(ab.balance, 0) INTO v_acc, v_pct, v_head, v_open
      FROM finance.loans l LEFT JOIN finance.account_balances ab ON ab.account_id = l.loan_account_id WHERE l.id = p_loan_id;
    v_chain := ARRAY(SELECT finance.fn_recurring_lineage(v_head));
    SELECT array_agg(t.id ORDER BY t.id), array_agg(t.transaction_date ORDER BY t.id), array_agg(t.amount ORDER BY t.id) INTO s_id, s_day, s_amt
      FROM finance.transactions t WHERE t.account_id = v_acc AND t.category = 'settlement' AND t.amount > 0;

    WITH pay AS (
        SELECT t.id, g.id AS leg, NULL::int AS no, COALESCE(t.recurring_due_date, k.due_date) AS term, COALESCE(t.recurring_due_date, t.transaction_date) AS key,
               -t.amount AS amt, COALESCE(g.amount, 0) AS prin, t.loan_interest_rate AS pct,
               CASE WHEN t.recurring_due_date IS NULL THEN COALESCE(k.months, finance.fn_loan_period_months(v_head)) ELSE finance.fn_loan_period_months(t.recurring_payment_id) END AS mon,
               t.recurring_due_date IS NOT NULL AS rate, t.created_at AS at, false AS cap,
               p_adopt AND t.loan_interest_rate IS NULL AND NOT t.loan_split_named AND t.group_id IS NOT NULL AND (t.recurring_due_date IS NOT NULL OR -t.amount > COALESCE(g.amount, 0)) AS cand,
               t.loan_interest_rate IS NULL AS named
          FROM finance.transactions t
          -- Altbestand ohne group_id: das Tilgungs-Bein desselben Tages, das nach der Abbuchung geschrieben wurde
          LEFT JOIN LATERAL (SELECT x.id, x.amount FROM finance.transactions x
                              WHERE x.account_id = v_acc AND x.category = 'principal'
                                AND CASE WHEN t.group_id IS NOT NULL THEN x.group_id = t.group_id ELSE x.group_id IS NULL AND x.transaction_date = t.transaction_date END
                              ORDER BY x.id < t.id, abs(x.id - t.id) LIMIT 1) g ON true
          LEFT JOIN LATERAL finance.fn_loan_interest_term(p_loan_id, t.transaction_date) k ON t.recurring_due_date IS NULL
         WHERE t.loan_id = p_loan_id AND t.category = 'loan_payment'
    ), alle AS (
        SELECT * FROM pay
        UNION ALL   -- Tilgung ohne Abbuchung: zaehlt an ihrem Tag, traegt keinen Zins
        SELECT t.id, t.id, NULL, NULL, t.transaction_date, t.amount, t.amount, NULL, 1, false, t.created_at, false, false, true
          FROM finance.transactions t WHERE t.account_id = v_acc AND t.category = 'principal' AND NOT EXISTS (SELECT 1 FROM pay p WHERE p.leg = t.id)
        UNION ALL
        SELECT NULL, NULL, x.no::int, COALESCE((x.j->>'due_date')::date, k.due_date), COALESCE(x.j->>'due_date', x.j->>'date')::date, (x.j->>'amount')::numeric,
               (x.j->>'principal')::numeric, NULL,
               CASE WHEN x.j->>'due_date' IS NULL THEN COALESCE(k.months, finance.fn_loan_period_months(v_head)) ELSE finance.fn_loan_period_months((x.j->>'recurring_payment_id')::int) END,
               x.j->>'due_date' IS NOT NULL, NULL, COALESCE((x.j->>'cap')::boolean, false), false, x.j->>'principal' IS NOT NULL
          FROM jsonb_array_elements(COALESCE(p_add, '[]'::jsonb)) WITH ORDINALITY x(j, no)
          LEFT JOIN LATERAL finance.fn_loan_interest_term(p_loan_id, (x.j->>'date')::date) k ON x.j->>'due_date' IS NULL
    ), o AS (
        SELECT q.*, row_number() OVER (ORDER BY COALESCE(q.term, q.key), q.term IS NULL, CASE WHEN q.term IS NULL THEN NOT q.named END, CASE WHEN q.term IS NULL THEN -q.amt END,
                                                q.id NULLS LAST, q.no) AS pos FROM alle q
    )
    SELECT count(*), array_agg(o.id ORDER BY pos), array_agg(o.leg ORDER BY pos), array_agg(o.no ORDER BY pos), array_agg(o.term ORDER BY pos), array_agg(o.key ORDER BY pos),
           array_agg(o.amt ORDER BY pos), array_agg(o.prin ORDER BY pos), array_agg(o.pct ORDER BY pos), array_agg(o.mon ORDER BY pos), array_agg(o.rate ORDER BY pos),
           array_agg(o.at ORDER BY pos), array_agg(o.cap ORDER BY pos), array_agg(o.cand ORDER BY pos), array_agg(o.named AND NOT o.cand ORDER BY pos),
           v_open + COALESCE(sum(o.prin) FILTER (WHERE o.no IS NULL), 0) + COALESCE((SELECT sum(u) FROM unnest(s_amt) u), 0)
      INTO n, a_id, a_leg, a_no, a_term, a_key, a_amt, a_prin, a_pct, a_mon, a_rate, a_at, a_cap, a_cand, a_named, v_opening FROM o;

    FOR i IN 1..n LOOP
        IF a_no[i] IS NOT NULL THEN
            a_pct[i] := (SELECT a_pct[x] FROM generate_series(i + 1, n) x
                          WHERE a_no[x] IS NULL AND a_pct[x] IS NOT NULL AND COALESCE(a_term[x], a_key[x]) > COALESCE(a_term[i], a_key[i]) ORDER BY x LIMIT 1);
        END IF;
        a_pct[i] := COALESCE(a_pct[i], v_pct);
    END LOOP;

    -- Lauf 1 (nur mit Altbestand) erkennt an den gespeicherten Werten, was das System aufgeteilt hat; Lauf 2 rechnet
    FOR v_pass IN 1..2 LOOP
        CONTINUE WHEN v_pass = 1 AND NOT COALESCE(true = ANY (a_cand), false);
        v_run := v_opening; a := 1;
        WHILE a <= n LOOP
            b := a;
            WHILE b < n AND a_term[b + 1] = a_term[a] LOOP b := b + 1; END LOOP;
            e := b;
            WHILE v_pass = 1 AND e >= a AND a_no[e] IS NOT NULL LOOP e := e - 1; END LOOP;   -- gedachte Zahlungen stehen im Termin hinten
            IF e >= a THEN
                SELECT max(s.skipped_at) INTO v_skip FROM finance.recurring_payment_skips s
                 WHERE s.recurring_payment_id = ANY (v_chain) AND s.due_date = a_term[a] AND NOT s.paused;
                v_offb := array_fill(0::numeric, ARRAY[e - a + 1]); v_off := v_offb;
                IF s_id IS NOT NULL THEN
                    SELECT array_agg(COALESCE((SELECT sum(z.amt) FROM unnest(s_id, s_day, s_amt) z(id, day, amt) WHERE (a_no[x] IS NOT NULL OR z.id < a_id[x]) AND z.day < COALESCE(a_term[a], a_key[a])), 0) ORDER BY x),
                           array_agg(COALESCE((SELECT sum(z.amt) FROM unnest(s_id, s_day, s_amt) z(id, day, amt) WHERE a_no[x] IS NOT NULL OR z.id < a_id[x]), 0) ORDER BY x)
                      INTO v_offb, v_off FROM generate_series(a, e) x;
                END IF;
                LOOP
                    v_base := v_run - COALESCE((SELECT sum(a_prin[x]) FROM generate_series(a, e) x WHERE a_named[x] AND a_key[x] < a_term[a]), 0);
                    SELECT * INTO r FROM finance.fn_loan_term_interest(v_base, v_run, a_mon[a], a_amt[a:e],
                        ARRAY(SELECT CASE WHEN a_named[x] THEN a_amt[x] - a_prin[x] END FROM generate_series(a, e) x ORDER BY x), a_pct[a:e], a_rate[a:e],
                        ARRAY(SELECT v_skip IS NOT NULL AND (a_no[x] IS NOT NULL OR v_skip < a_at[x]) FROM generate_series(a, e) x ORDER BY x), v_offb, v_off,
                        a_term[a] IS NOT NULL AND NOT EXISTS (SELECT 1 FROM generate_series(b + 1, n) x WHERE NOT a_cap[x]));
                    EXIT WHEN v_pass = 2;
                    v_again := false;
                    FOR i IN a..e LOOP
                        IF a_cand[i] AND NOT a_named[i] AND r.o_int[i - a + 1] <> a_amt[i] - a_prin[i] THEN a_named[i] := true; v_again := true; END IF;
                    END LOOP;
                    EXIT WHEN NOT v_again;
                END LOOP;
                FOR i IN a..e LOOP
                    IF v_pass = 1 THEN v_run := v_run - a_prin[i]; CONTINUE; END IF;
                    tx_id := a_id[i]; leg_id := a_leg[i]; add_no := a_no[i]; term_date := COALESCE(a_term[i], a_key[i]); is_rate := a_rate[i];
                    interest_due := r.o_due[i - a + 1];
                    amount := CASE WHEN a_cap[i] THEN CASE WHEN v_open > 0 THEN LEAST(a_amt[i], v_open + interest_due) ELSE 0 END ELSE a_amt[i] END;
                    interest := LEAST(r.o_int[i - a + 1], amount); principal := amount - interest;
                    rate_pct := CASE WHEN NOT a_named[i] THEN a_pct[i] END; adopted := a_cand[i] AND NOT a_named[i];
                    stored_interest := CASE WHEN a_no[i] IS NULL THEN a_amt[i] - a_prin[i] END;
                    v_run := v_run - principal; v_open := v_open - principal + CASE WHEN a_no[i] IS NULL THEN a_prin[i] ELSE 0 END;
                    debt_left := v_open;
                    RETURN NEXT;
                END LOOP;
            END IF;
            a := b + 1;
        END LOOP;
    END LOOP;
END;
$$;

-- ============================================================
-- fn_loan_try (READ, STABLE) -- eine gedachte Zahlung: ihr Zins und die Restschuld, die danach bleibt
--   Eingabe: p_loan_id, p_add (eine Zahlung wie in fn_loan_allocate). Rueckgabe: {interest, interest_due, principal, rate_pct, debt (alle anderen Zahlungen
--   neu gerechnet; negativ = der Kredit kaeme ins Guthaben)}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_try(p_loan_id int, p_add jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('interest', max(a.interest) FILTER (WHERE a.add_no = 1), 'interest_due', max(a.interest_due) FILTER (WHERE a.add_no = 1),
               'principal', max(a.principal) FILTER (WHERE a.add_no = 1), 'rate_pct', max(a.rate_pct) FILTER (WHERE a.add_no = 1),
               'debt', (array_agg(a.debt_left ORDER BY a.ordinality DESC))[1])
      FROM finance.fn_loan_allocate(p_loan_id, jsonb_build_array(p_add)) WITH ORDINALITY a;
$$;

-- ============================================================
-- fn_loan_max_payment (READ, STABLE) -- der hoechste Betrag, den diese Zahlung haben kann, ohne dass der Kredit ins Guthaben kaeme
--   Meist Restschuld + Zins. Gerechnet wird mit allen anderen Zahlungen, weil ein Nachtrag auch deren Tilgung erhoeht.
--   Eingabe: p_loan_id, p_add (wie fn_loan_try, amount zu hoch; ein genannter Zins bleibt). Rueckgabe: numeric, NULL = kein Betrag passt.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_max_payment(p_loan_id int, p_add jsonb)
RETURNS numeric LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_amt   NUMERIC := round((p_add->>'amount')::numeric, 2);
    v_named NUMERIC := v_amt - (p_add->>'principal')::numeric;
    v_debt  NUMERIC;
    v_best  NUMERIC;
BEGIN
    FOR i IN 1..40 LOOP   -- je Runde faellt der Fehler auf den Zins des Rests, wenige reichen
        v_debt := (finance.fn_loan_try(p_loan_id, p_add || jsonb_build_object('amount', v_amt, 'principal', v_amt - v_named))->>'debt')::numeric;
        IF v_debt >= 0 THEN v_best := GREATEST(v_best, v_amt); END IF;
        v_amt := v_amt + v_debt;
        EXIT WHEN v_debt = 0 OR v_amt <= COALESCE(v_named, 0);
    END LOOP;
    RETURN v_best;
END;
$$;

-- ============================================================
-- fn_loan_split_state (READ HELPER, STABLE) -- Aufteilung aller Zahlungen vor einer Aenderung, fuer fn_loan_resplit
--   Eingabe: p_loans (Kredit-ids). Rueckgabe: {"<tx_id>": {loan, interest, term}}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_split_state(p_loans int[])
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_object_agg(a.tx_id::text, jsonb_build_object('loan', l, 'interest', a.stored_interest, 'term', a.term_date)), '{}'::jsonb)
      FROM unnest(p_loans) l CROSS JOIN LATERAL finance.fn_loan_allocate(l, '[]', false) a;
$$;

-- ============================================================
-- fn_loan_resplit (READ, STABLE) -- was eine Aenderung an den uebrigen Kredit-Zahlungen bewirkt hat
--   Vergleicht die gebuchte Aufteilung davor (fn_loan_split_state) mit der jetzt gebuchten. Gerufen nach dem Neurechnen von fn_book_loan_payment,
--   fn_void_transaction, fn_set_loan und fn_void_bank_statement (dort einmal fuer den ganzen Abgleich).
--   Eingabe: p_before, p_loans. Rueckgabe: {count (andere Zahlungen mit neuer Aufteilung), from (Tag der fruehesten), interest_change (Zins zusammen
--   mehr/weniger), kept (spaetere mit fester Aufteilung, die unveraendert bleiben), card_lines}. card_lines je Kredit: loan_resplit_more/_less/_even,
--   loan_resplit_kept, je Rate, die ihren Zins nicht mehr traegt, loan_rate_short bzw. im bestaetigten Zeitraum loan_rate_short_confirmed.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_resplit(p_before jsonb, p_loans int[])
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (WITH now AS (
        SELECT l AS loan, a.* FROM unnest(p_loans) l CROSS JOIN LATERAL finance.fn_loan_allocate(l, '[]', false) a
    ), old AS (
        SELECT b.key::int AS tx_id, (b.value->>'loan')::int AS loan, (b.value->>'interest')::numeric AS interest, (b.value->>'term')::date AS term FROM jsonb_each(p_before) b
    ), cmp AS (
        SELECT COALESCE(n.loan, o.loan) AS loan, n.tx_id, o.tx_id AS old_id, COALESCE(n.term_date, o.term) AS term, n.stored_interest - o.interest AS diff, n.principal, n.interest,
               n.interest_due - n.interest AS short, n.is_rate, n.rate_pct, t.transaction_date AS day, t.account_id
          FROM now n FULL JOIN old o ON o.tx_id = n.tx_id LEFT JOIN finance.transactions t ON t.id = n.tx_id
    ), hit AS (
        SELECT c.*, min(c.term) FILTER (WHERE c.diff IS DISTINCT FROM 0) OVER (PARTITION BY c.loan) AS since FROM cmp c
    ), per AS (
        SELECT h.loan, count(*) FILTER (WHERE h.diff <> 0) AS n, min(h.day) FILTER (WHERE h.diff <> 0) AS since, COALESCE(sum(h.diff), 0) AS diff,
               count(*) FILTER (WHERE h.diff = 0 AND h.rate_pct IS NULL AND h.term > h.since AND (h.is_rate OR h.interest > 0)) AS kept
          FROM hit h GROUP BY h.loan
    ), line AS (
        SELECT p.loan, 1 AS o, NULL::date AS d, 'loan_resplit_' || CASE sign(p.diff) WHEN 1 THEN 'more' WHEN -1 THEN 'less' ELSE 'even' END AS key,
               jsonb_build_object('n', core.fn_ui_num(p.n), 'date', core.fn_ui_date(p.since), 'amount', core.fn_ui_money(abs(p.diff), ac.currency)) AS params, li.name
          FROM per p JOIN finance.loans li ON li.id = p.loan JOIN finance.accounts ac ON ac.id = li.loan_account_id WHERE p.n > 0
        UNION ALL
        SELECT p.loan, 2, NULL, 'loan_resplit_kept', jsonb_build_object('n', core.fn_ui_num(p.kept)), li.name FROM per p JOIN finance.loans li ON li.id = p.loan WHERE p.kept > 0
        UNION ALL
        SELECT h.loan, 3, h.term, 'loan_rate_short' || CASE WHEN finance.fn_reconciled_reason(h.account_id, h.day) IS NULL THEN '' ELSE '_confirmed' END,
               jsonb_build_object('date', core.fn_ui_date(h.term), 'amount', core.fn_ui_money(h.short, ac.currency)), li.name
          FROM hit h JOIN finance.loans li ON li.id = h.loan JOIN finance.accounts ac ON ac.id = li.loan_account_id
         WHERE h.is_rate AND h.diff <> 0 AND h.principal = 0 AND h.short > 0
    )
    SELECT jsonb_build_object('count', COALESCE(sum(p.n), 0), 'from', min(p.since), 'interest_change', COALESCE(sum(p.diff), 0), 'kept', COALESCE(sum(p.kept), 0),
               'card_lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.' || x.key, 'params', x.params || jsonb_build_object('loan', x.name))
                                                        ORDER BY x.loan, x.o, x.d), '[]'::jsonb) FROM line x))
      FROM per p);
END;
$$;

-- ============================================================
-- fn_loan_rate_differs (READ HELPER, STABLE) -- Kartenzeile, wenn die zuletzt geloeschte Zahlung an dieser Stelle einen anderen Zinssatz trug
--   Neu gebucht rechnet eine Zahlung mit dem Satz der naechsten spaeteren, sonst dem heutigen, nie still mit dem der geloeschten: Oft wurde sie genau
--   geloescht, weil der Zins falsch eingetragen war. Gesucht wird in transaction_audit derselbe Kredit und Termin (p_due), ohne Termin derselbe Tag (p_day).
--   Eingabe: p_loan_id, p_due, p_day, p_pct (Satz der neuen Zahlung). Rueckgabe: card_lines mit finance.note.loan_rate_differs oder [].
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_rate_differs(p_loan_id int, p_due date, p_day date, p_pct numeric)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.loan_rate_differs', 'params',
                                jsonb_build_object('now', core.fn_ui_num(p_pct, scale(trim_scale(p_pct))), 'old', core.fn_ui_num(x.pct, scale(trim_scale(x.pct))))))
                       FROM (SELECT (a.payload->>'loan_interest_rate')::numeric AS pct FROM finance.transaction_audit a
                              WHERE (a.payload->>'loan_id')::int = p_loan_id AND a.payload->>'category' = 'loan_payment'
                                AND (a.payload->>'recurring_due_date')::date IS NOT DISTINCT FROM p_due AND (p_due IS NOT NULL OR (a.payload->>'transaction_date')::date = p_day)
                              ORDER BY a.id DESC LIMIT 1) x
                      WHERE x.pct <> p_pct), '[]'::jsonb);
$$;
