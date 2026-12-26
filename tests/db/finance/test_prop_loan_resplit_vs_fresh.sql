-- tests/db/finance/test_prop_loan_resplit_vs_fresh.sql
-- Eigenschafts-Test: ein Kredit nach Loeschen, Neubuchen und Nachtragen gegen einen zweiten, auf dem es nie anders war. Beide laufen Schritt fuer Schritt
-- parallel auf einem Girokonto. Der Test kennt keine Zins-Regel; er vergleicht nur die beiden Kredite (Zahlen von Hand: test_fn_loan_reallocate.sql).
--   V1 A bucht alles und loescht ausgeloste Zahlungen, B bucht nur die uebrigen: gleiche Restschuld, gleiche Aufteilung je Zahlung
--   V2 dieselben Zahlungen, die Termine in zufaelliger Reihenfolge eingetragen (A) oder nach Datum (B): gleicher Stand
--   V3 Zahlung loeschen und genauso wieder buchen: gleiche Restschuld (Zinssatz unveraendert)
-- Dabei: Nachtraege, frueh gebuchte Raten, ausgelassene Raten, Pause, Quartalsrate, genannte und nicht genannte Tilgung, Zahlungen vor der ersten Rate, in V1
-- auch eine Zinsaenderung. Nicht dabei, weil dort die Eintragung bewusst zaehlt: Zahlung unter dem Zins, Abloesung, abgeglichene Termine. Werte erfunden.
BEGIN;

CREATE TEMP TABLE plan (id int PRIMARY KEY, art text, termin int, tag date, betrag numeric, tilgung numeric, weg boolean, o numeric, txa int, txb int);
CREATE TEMP TABLE kr (seite text PRIMARY KEY, loan int, acc int, rp int);

CREATE FUNCTION pg_temp.kredit(p_seite text, p_giro int, p_zins numeric, p_rate numeric, p_erste date, p_monate int, p_pause date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE a int; l int; r int;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__plr_' || p_seite, 'loan', 'EUR', 'active') RETURNING id INTO a;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_interval, first_payment_date, valid_from)
    VALUES ('__plr_' || p_seite, p_giro, -p_rate, 'month', p_monate, p_erste, p_erste) RETURNING id INTO r;
  INSERT INTO finance.loans (name, interest_rate, status, loan_account_id, debit_account_id, recurring_payment_id)
    VALUES ('__plr_' || p_seite, p_zins, 'active', a, p_giro, r) RETURNING id INTO l;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, loan_id) VALUES (a, -90000, p_erste - 90, 'disbursement', l);
  INSERT INTO kr VALUES (p_seite, l, a, r);
  IF p_pause IS NOT NULL THEN   -- Termine ab p_pause fielen aus
    PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', l, 'status', 'paused')); UPDATE finance.recurring_payments SET paused_since = p_pause WHERE id = r;
    PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', l, 'status', 'active'));
  END IF;
END $$;
CREATE FUNCTION pg_temp.buche(p_id int, p_seite text, p_giro int, p_log text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE i plan%ROWTYPE; k kr%ROWTYPE; r jsonb; t int;
BEGIN
  SELECT * INTO i FROM plan WHERE id = p_id; SELECT * INTO k FROM kr WHERE seite = p_seite;
  IF i.art = 'rate' THEN
    r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', k.rp, 'due_date',
           (SELECT (first_payment_date + make_interval(months => (i.termin - 1) * schedule_interval))::date FROM finance.recurring_payments WHERE id = k.rp), 'transaction_date', i.tag));
  ELSE
    r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', k.loan, 'loan_account_id', k.acc, 'debit_account_id', p_giro, 'payment_amount', i.betrag,
           'principal_amount', i.tilgung, 'payment_date', i.tag));
  END IF;
  t := COALESCE(r->>'transaction_id', r->>'loan_payment_tx_id')::int;
  IF t IS NULL THEN RAISE EXCEPTION 'FAIL Buchung % auf %: % | %', i, p_seite, r, p_log; END IF;
  IF (r->>'matched_due_date') IS NOT NULL AND i.art <> 'rate' THEN RAISE EXCEPTION 'SETUP Sondertilgung als Rate zugeordnet: % | %', r, p_log; END IF;
  RETURN t;
END $$;
CREATE FUNCTION pg_temp.loesche(p_tx int, p_log text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb := finance.fn_void_transaction(jsonb_build_object('transaction_id', p_tx));
BEGIN IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Storno: % | %', r, p_log; END IF; END $$;
CREATE FUNCTION pg_temp.rest(p_seite text) RETURNS numeric LANGUAGE sql AS $$ SELECT -finance.fn_get_balance(acc) FROM kr WHERE seite = p_seite $$;
CREATE FUNCTION pg_temp.tilgung(p_tx int) RETURNS numeric LANGUAGE sql AS $$
  SELECT COALESCE(sum(x.amount), 0) FROM finance.transactions t JOIN finance.transactions x ON x.group_id = t.group_id AND x.category = 'principal' WHERE t.id = p_tx $$;

DO $$
DECLARE
  v_run int; v_art text; v_giro int; v_log text; i record; n int; k int; v_erste date; v_mon int; v_rate numeric; v_pause date; v_wechsel int; v_i int; v_id int; v_b numeric;
  v_faelle jsonb := '{}'; v_txt text; x int;
BEGIN
  PERFORM setseed(0.2718);
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__plr_giro', 'cash', 'EUR', 'active') RETURNING id INTO v_giro;
  FOR v_run IN 1..60 LOOP
    v_art := (ARRAY['V1', 'V1', 'V2', 'V3'])[v_run % 4 + 1];
    BEGIN
      TRUNCATE plan, kr;
      n := 3 + floor(random() * 3)::int; v_mon := CASE WHEN v_run % 5 = 0 THEN 3 ELSE 1 END; v_rate := CASE v_mon WHEN 3 THEN 2700 ELSE 800 END;
      v_erste := (current_date - make_interval(months => n * v_mon))::date; v_pause := CASE WHEN v_run % 7 = 0 THEN (v_erste + make_interval(months => v_mon * 2))::date - 1 END;
      PERFORM pg_temp.kredit('a', v_giro, 3.6, v_rate, v_erste, v_mon, v_pause); PERFORM pg_temp.kredit('b', v_giro, 3.6, v_rate, v_erste, v_mon, v_pause);
      v_id := 0;
      FOR k IN 1..n LOOP
        IF random() < 0.9 AND (v_pause IS NULL OR k <= 2) THEN
          v_id := v_id + 1;
          INSERT INTO plan (id, art, termin, tag) VALUES (v_id, 'rate', k, (v_erste + make_interval(months => (k - 1) * v_mon))::date - CASE WHEN random() < 0.3 THEN floor(random() * 11)::int ELSE 0 END);
        END IF;
        FOR x IN 1..floor(random() * 3)::int LOOP
          v_id := v_id + 1; v_b := round((900 + random() * 1700)::numeric, 2);
          INSERT INTO plan (id, art, termin, tag, betrag, tilgung) VALUES (v_id, 'extra', k,
            (v_erste + make_interval(months => (k - 1) * v_mon))::date + CASE WHEN k = 1 AND random() < 0.4 THEN -1 - floor(random() * 20)::int ELSE floor(random() * 25)::int END,
            v_b, CASE WHEN random() < 0.6 THEN NULL WHEN random() < 0.6 THEN v_b ELSE v_b - round((1 + random() * 200)::numeric, 2) END);
        END LOOP;
      END LOOP;
      UPDATE plan SET weg = v_art = 'V1' AND random() < 0.35, o = CASE WHEN v_art = 'V1' AND v_run % 3 = 0 THEN random() * 1000 ELSE tag - v_erste + 100 + random() / 2 END;
      IF v_art = 'V2' THEN   -- Termine mischen, innerhalb eines Termins bleibt die Reihenfolge
        UPDATE plan p SET o = q.pos * 1000 + p.o FROM (SELECT termin, row_number() OVER (ORDER BY random()) AS pos FROM (SELECT DISTINCT termin FROM plan) d) q WHERE q.termin = p.termin;
      END IF;
      -- Zinsaenderung nur bei Eintragung nach Datum: ein Nachtrag nimmt bewusst den Satz der naechsten spaeteren Zahlung
      v_wechsel := CASE WHEN v_art = 'V1' AND v_run % 3 <> 0 AND random() < 0.6 THEN 1 + floor(random() * v_id)::int END; v_i := 0;
      SELECT string_agg(concat_ws(' ', id, art, termin, tag, betrag, tilgung, CASE WHEN weg THEN 'WEG' END), '; ' ORDER BY o) INTO v_txt FROM plan;
      v_log := format('Lauf %s %s, %s Monate, Pause %s, Zinsaenderung nach %s: %s', v_run, v_art, v_mon, v_pause, v_wechsel, v_txt);
      FOR i IN SELECT * FROM plan ORDER BY o LOOP
        UPDATE plan SET txa = pg_temp.buche(i.id, 'a', v_giro, v_log) WHERE id = i.id;
        IF NOT i.weg AND v_art <> 'V2' THEN UPDATE plan SET txb = pg_temp.buche(i.id, 'b', v_giro, v_log) WHERE id = i.id; END IF;
        v_i := v_i + 1;
        IF v_i = v_wechsel THEN UPDATE finance.loans SET interest_rate = 2.4 WHERE id IN (SELECT loan FROM kr); END IF;
        IF random() < 0.4 THEN
          SELECT txa INTO x FROM plan WHERE weg AND txa IS NOT NULL ORDER BY random() LIMIT 1;
          IF FOUND THEN PERFORM pg_temp.loesche(x, v_log); UPDATE plan SET txa = NULL WHERE txa = x; v_faelle := v_faelle || jsonb_build_object('weg', COALESCE((v_faelle->>'weg')::int, 0) + 1); END IF;
        END IF;
        IF v_art = 'V3' AND random() < 0.6 THEN
          FOR x, v_id IN SELECT txa, id FROM plan WHERE txa IS NOT NULL ORDER BY random() LIMIT 1 LOOP
            PERFORM pg_temp.loesche(x, v_log); UPDATE plan SET txa = pg_temp.buche(v_id, 'a', v_giro, v_log || ' | neu ' || v_id) WHERE id = v_id;
            v_faelle := v_faelle || jsonb_build_object('neu', COALESCE((v_faelle->>'neu')::int, 0) + 1);
          END LOOP;
          IF pg_temp.rest('a') IS DISTINCT FROM pg_temp.rest('b') THEN RAISE EXCEPTION 'FAIL V3 Restschuld % statt % nach % | %', pg_temp.rest('a'), pg_temp.rest('b'), v_id, v_log; END IF;
        END IF;
      END LOOP;
      IF v_art = 'V2' THEN FOR i IN SELECT * FROM plan ORDER BY termin, o LOOP UPDATE plan SET txb = pg_temp.buche(i.id, 'b', v_giro, v_log) WHERE id = i.id; END LOOP; END IF;
      FOR x IN SELECT txa FROM plan WHERE weg AND txa IS NOT NULL ORDER BY random() LOOP PERFORM pg_temp.loesche(x, v_log); END LOOP;
      IF pg_temp.rest('a') IS DISTINCT FROM pg_temp.rest('b') THEN RAISE EXCEPTION 'FAIL % Restschuld % statt % | %', v_art, pg_temp.rest('a'), pg_temp.rest('b'), v_log; END IF;
      IF v_art <> 'V3' THEN
        FOR i IN SELECT * FROM plan WHERE NOT weg LOOP
          IF pg_temp.tilgung(i.txa) IS DISTINCT FROM pg_temp.tilgung(i.txb) THEN
            RAISE EXCEPTION 'FAIL % Zahlung %: Tilgung % statt % | %', v_art, i.id, pg_temp.tilgung(i.txa), pg_temp.tilgung(i.txb), v_log; END IF;
        END LOOP;
      END IF;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
    v_faelle := v_faelle || jsonb_build_object(v_art, COALESCE((v_faelle->>v_art)::int, 0) + 1);
  END LOOP;
  IF (v_faelle->>'weg')::int < 10 OR (v_faelle->>'neu')::int < 10 THEN RAISE EXCEPTION 'FAIL zu wenig Faelle: %', v_faelle; END IF;
  RAISE NOTICE 'PASS prop loan resplit vs fresh [%]', v_faelle;
END $$;

ROLLBACK;
