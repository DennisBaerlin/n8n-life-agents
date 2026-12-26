-- tests/db/finance/test_fn_get_loan_payment_split.sql
-- Testet fn_get_loan_payment_split: die eine Zins/Tilgungs-Formel fuer HITL-Vorschau und Buchung.
--   Read-only (kein Write), dieselben Zahlen wie fn_book_loan_payment, korrigierbare Faelle als {ok:false}.
--   Die Restschuld wird positiv gefuehrt; mit der negativen Restschuld ergaebe sich Zins negativ / Tilgung zu gross.
BEGIN;

-- Tilgung > Rate / negativ -> {ok:false}; reine Zinsrate bucht nur das Giro-Bein (ein 0-EUR-Tilgungsbein loeste
-- den CHECK aus); Quartalsrate traegt drei Monatszinsen.
DO $$
DECLARE
  v_res  JSONB;
  v_giro INT;
  v_loan INT;
  v_lacc INT;
  v_rp   INT;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_lps2_giro__','account_type','cash',
    'currency','EUR'))->>'account_id')::int INTO v_giro;
  SELECT finance.fn_create_loan(jsonb_build_object('name','__test_lps2_kredit__','lender','B','original_amount',1000,'current_balance',1000,'disbursement_date',(CURRENT_DATE - 30)::text,'interest_rate',12,
    'monthly_annuity',100,'first_payment_date',(CURRENT_DATE + 20)::text,'debit_account_id',v_giro)) INTO v_res;
  v_loan := (v_res->>'loan_id')::int;
  v_lacc := (v_res->>'loan_account_id')::int;

  -- Tilgung 600 > Rate 500 -> ok:false (Zins waere -100); Tilgung negativ -> ok:false
  v_res := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',500,'principal_amount',600));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL split [Tilgung > Rate]: %', v_res; END IF;
  v_res := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',500,'principal_amount',-1));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL split [Tilgung < 0]: %', v_res; END IF;
  RAISE NOTICE 'PASS split [Tilgung > Rate / < 0 -> ok:false]';

  -- reine Zinsrate: Restschuld 1000, 12 % -> Monatszins 10, Rate 10 -> nur Giro-Bein, kein Tilgungsbein
  v_res := finance.fn_book_loan_payment(jsonb_build_object('loan_id',v_loan,'loan_account_id',v_lacc,
    'debit_account_id',v_giro,'payment_amount',10,'payment_date',CURRENT_DATE::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'principal_tx_id' IS NOT NULL
     OR (v_res->>'interest_portion')::numeric IS DISTINCT FROM 10 OR (v_res->>'principal_amount')::numeric IS DISTINCT FROM 0
     OR finance.fn_get_balance(v_lacc) IS DISTINCT FROM -1000.00 OR finance.fn_get_balance(v_giro) IS DISTINCT FROM -10.00
     OR v_res->>'loan_status' IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL book [reine Zinsrate]: % (Kredit %, Giro %)', v_res, finance.fn_get_balance(v_lacc), finance.fn_get_balance(v_giro); END IF;
  RAISE NOTICE 'PASS book [reine Zinsrate: nur Giro-Bein 10, Restschuld unveraendert]';

  -- Quartalsrate: Kadenz der Kredit-rp alle 3 Monate -> Zins 1000 x 12 % / 12 x 3 = 30
  SELECT recurring_payment_id INTO v_rp FROM finance.loans WHERE id = v_loan;
  UPDATE finance.recurring_payments SET schedule_interval = 3 WHERE id = v_rp;
  -- die 10 Zins von eben gehoeren zu derselben offenen Periode und gehen davon ab; nach ihrem Storno sind es wieder 30
  IF (finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',300))->>'interest_portion')::numeric IS DISTINCT FROM 20 THEN
    RAISE EXCEPTION 'FAIL split [Quartal, 10 schon gezahlt]'; END IF;
  PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', v_res->'loan_payment_tx_id'));
  v_res := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',300));
  IF (v_res->>'interest_portion')::numeric IS DISTINCT FROM 30 OR (v_res->>'principal_amount')::numeric IS DISTINCT FROM 270 THEN
    RAISE EXCEPTION 'FAIL split [Quartal]: erwartet Zins 30 / Tilgung 270, got %', v_res; END IF;
  RAISE NOTICE 'PASS split [Quartalsrate: Zins 30 = 3 Monatszinsen]';
END $$;

DO $$
DECLARE
  v_res   JSONB;
  v_book  JSONB;
  v_giro  INT;
  v_loan  INT;
  v_lacc  INT;
  v_due   DATE := CURRENT_DATE - 5;
  v_cnt0  INT;
  v_cnt1  INT;
BEGIN
  SELECT finance.fn_create_account('{"name":"__test_lps_giro__","account_type":"cash","currency":"EUR"}'::jsonb) INTO v_res;
  v_giro := (v_res->>'account_id')::int;
  SELECT finance.fn_create_loan(jsonb_build_object('name','__test_lps_kredit__','lender','B','original_amount',10000,'current_balance',10000,'disbursement_date',(v_due - 30)::text,'interest_rate',3,
    'monthly_annuity',500,'first_payment_date',v_due::text,'debit_account_id',v_giro)) INTO v_res;
  v_loan := (v_res->>'loan_id')::int;
  v_lacc := (v_res->>'loan_account_id')::int;

  -- TEST 1: Vorschau = positive Zahlen aus der positiven Restschuld + gematchtes Vorkommen, kein Write
  SELECT count(*) INTO v_cnt0 FROM finance.transactions;
  v_res := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',500,
    'payment_date',CURRENT_DATE::text));
  SELECT count(*) INTO v_cnt1 FROM finance.transactions;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (v_res->>'remaining_debt')::numeric IS DISTINCT FROM 10000
     OR (v_res->>'interest_portion')::numeric IS DISTINCT FROM 25
     OR (v_res->>'principal_amount')::numeric IS DISTINCT FROM 475
     OR (v_res->>'matched_due_date')::date IS DISTINCT FROM v_due
     OR (v_res->>'booking_date')::date IS DISTINCT FROM v_due THEN
    RAISE EXCEPTION 'FAIL split [Vorschau]: erwartet Rest 10000 / Zins 25 / Tilgung 475 / due % / booking %, got %', v_due, v_due, v_res; END IF;
  IF v_cnt1 <> v_cnt0 THEN RAISE EXCEPTION 'FAIL split [read-only]: % Zeilen geschrieben', v_cnt1 - v_cnt0; END IF;
  RAISE NOTICE 'PASS split [Vorschau: Zins 25, Tilgung 475, faellig %; kein Write]', v_due;

  -- TEST 2: die Buchung liefert exakt dieselben Zahlen (eine Formel)
  v_book := finance.fn_book_loan_payment(jsonb_build_object('loan_id',v_loan,'loan_account_id',v_lacc,
    'debit_account_id',v_giro,'payment_amount',500,'payment_date',CURRENT_DATE::text));
  IF (v_book->>'interest_portion')::numeric IS DISTINCT FROM (v_res->>'interest_portion')::numeric
     OR (v_book->>'principal_amount')::numeric IS DISTINCT FROM (v_res->>'principal_amount')::numeric
     OR (v_book->>'matched_due_date')::date IS DISTINCT FROM (v_res->>'matched_due_date')::date THEN
    RAISE EXCEPTION 'FAIL split [= Buchung]: Vorschau % vs Buchung %', v_res, v_book; END IF;
  RAISE NOTICE 'PASS split [Vorschau = Buchung]';

  -- TEST 3: Ueberzahlung -> {ok:false} mit payoff_amount (Restschuld 9525 + Zins 23.81)
  v_res := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',20000,
    'payment_date',CURRENT_DATE::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR (v_res->>'payoff_amount')::numeric IS DISTINCT FROM 9548.81 THEN
    RAISE EXCEPTION 'FAIL split [Ueberzahlung]: erwartet ok=false payoff 9548.81, got %', v_res; END IF;
  RAISE NOTICE 'PASS split [Ueberzahlung -> ok:false, payoff 9548.81]';

  -- TEST 4: Tilgung negativ (Rate < Zins) -> {ok:false}
  v_res := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',10,
    'payment_date',CURRENT_DATE::text,'principal_amount',-50));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL split [Unterzahlung]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS split [Unterzahlung -> ok:false]';
END $$;

-- Rate 0 bei einem zinslosen Kredit: ohne die Positiv-Pruefung waere Zins 0 = Tilgung 0 ein gueltiger Split.
DO $$
DECLARE
  v_res  JSONB;
  v_giro INT;
  v_loan INT;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_lps0_giro__','account_type','cash',
    'currency','EUR'))->>'account_id')::int INTO v_giro;
  SELECT (finance.fn_create_loan(jsonb_build_object('name','__test_lps0_kredit__','lender','B','original_amount',1200,'current_balance',1200,'disbursement_date',(CURRENT_DATE - 30)::text,'interest_rate',0,
    'monthly_annuity',100,'first_payment_date',(CURRENT_DATE + 20)::text,'debit_account_id',v_giro))->>'loan_id')::int
    INTO v_loan;
  v_res := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',0,
    'principal_amount',0));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL split [Rate 0, 0 %%]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS split [Rate 0 bei 0 %% -> ok:false]';
END $$;

-- Raten-Abgleich auf Cent: eine Zahlung mit Bruchteil-Cent trifft die faellige Rate trotzdem.
DO $$
DECLARE
  v_res  JSONB;
  v_giro INT;
  v_loan INT;
  v_due  DATE := CURRENT_DATE - 3;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_lpsc_giro__','account_type','cash',
    'currency','EUR'))->>'account_id')::int INTO v_giro;
  SELECT (finance.fn_create_loan(jsonb_build_object('name','__test_lpsc_kredit__','lender','B','original_amount',6000,'current_balance',6000,'disbursement_date',(v_due - 30)::text,'interest_rate',2,
    'monthly_annuity',300,'first_payment_date',v_due::text,'debit_account_id',v_giro))->>'loan_id')::int INTO v_loan;
  v_res := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',300.004,
    'payment_date',CURRENT_DATE::text));
  IF (v_res->>'matched_due_date')::date IS DISTINCT FROM v_due THEN
    RAISE EXCEPTION 'FAIL split [Bruchteil-Cent]: erwartet faellig %, got %', v_due, v_res; END IF;
  RAISE NOTICE 'PASS split [Rate 300.004 trifft die Rate 300]';
END $$;

-- Zwei offene Raten im Fenster: die zeitlich naechste gewinnt, nicht die aelteste.
DO $$
DECLARE
  v_res   JSONB;
  v_giro  INT;
  v_loan  INT;
  v_first DATE := CURRENT_DATE - 25;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_lpsn_giro__','account_type','cash',
    'currency','EUR'))->>'account_id')::int INTO v_giro;
  SELECT (finance.fn_create_loan(jsonb_build_object('name','__test_lpsn_kredit__','lender','B','original_amount',6000,'current_balance',6000,'disbursement_date',(v_first - 15)::text,'interest_rate',2,
    'monthly_annuity',300,'first_payment_date',v_first::text,'debit_account_id',v_giro))->>'loan_id')::int INTO v_loan;
  v_res := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id',v_loan,'payment_amount',300,
    'payment_date',CURRENT_DATE::text));
  IF (v_res->>'matched_due_date')::date IS DISTINCT FROM (v_first + interval '1 month')::date THEN
    RAISE EXCEPTION 'FAIL split [naechste Rate]: erwartet %, got %', (v_first + interval '1 month')::date, v_res; END IF;
  RAISE NOTICE 'PASS split [naechste offene Rate gewinnt]';
END $$;

-- Sondertilgung nach gebuchter Rate: der Zins der Periode ist mit der Rate bezahlt -> die Zusatzzahlung ohne
-- principal_amount ist reine Tilgung (100.000 zu 3 %, Rate 800 heute gebucht, dann 5.000 extra: Zins 0, Tilgung 5.000).
DO $$
DECLARE
  v_giro int; v_la int; v_rp int; v_l int; r jsonb;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__lpsx_giro__', 'cash', 'EUR', 'active') RETURNING id INTO v_giro;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__lpsx_loan__', 'loan', 'EUR', 'active') RETURNING id INTO v_la;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('__lpsx_rate__', v_giro, -800, 'month', current_date - 2, current_date - 2) RETURNING id INTO v_rp;
  INSERT INTO finance.loans (name, interest_rate, status, loan_account_id, debit_account_id, recurring_payment_id)
    VALUES ('__lpsx_kredit__', 3.0, 'active', v_la, v_giro, v_rp) RETURNING id INTO v_l;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, loan_id) VALUES (v_la, -100000, current_date - 40, 'disbursement', v_l);
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_giro, 20000, current_date - 40, 'other');
  r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_l, 'loan_account_id', v_la, 'debit_account_id', v_giro,
                                                      'payment_amount', 800, 'payment_date', current_date::text));
  IF (r->>'ok')::boolean IS NOT TRUE OR (r->>'remaining_debt')::numeric IS DISTINCT FROM 99450.00 OR r->>'matched_due_date' IS NULL THEN
    RAISE EXCEPTION 'SETUP split [regulaere Rate]: %', r; END IF;
  r := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id', v_l, 'payment_amount', 5000, 'payment_date', current_date::text));
  IF (r->>'principal_amount')::numeric IS DISTINCT FROM 5000.00 OR (r->>'interest_portion')::numeric IS DISTINCT FROM 0
     OR r->>'matched_due_date' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL split [Sondertilgung nach gebuchter Rate: Zins 0, Tilgung 5000]: %', r; END IF;
  RAISE NOTICE 'PASS split [Sondertilgung nach gebuchter Rate ist reine Tilgung]';
END $$;

-- Zins einer Rate, wenn seit ihrer Faelligkeit schon getilgt wurde: in jeder Reihenfolge einmal, nie doppelt, nie zu wenig.
-- 90.000 zu 3,6 % = 270,00 Zins, Rate 800 vor 10 Tagen faellig, 15.000 Sondertilgung vor 5 Tagen -> Rest 74.470,00.
CREATE FUNCTION pg_temp.kredit(p_name text, p_rest numeric, p_zins numeric, p_rate numeric, p_erste date) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_g int; r jsonb;
BEGIN
  v_g := (finance.fn_create_account(jsonb_build_object('name', p_name || '_giro', 'account_type', 'cash', 'currency', 'EUR'))->>'account_id')::int;
  r := finance.fn_create_loan(jsonb_build_object('name', p_name, 'lender', 'B', 'original_amount', p_rest, 'disbursement_date', (p_erste - 28)::text,
         'interest_rate', p_zins, 'monthly_annuity', p_rate, 'first_payment_date', p_erste::text, 'debit_account_id', v_g));
  RETURN jsonb_build_object('loan_id', r->'loan_id', 'loan_account_id', r->'loan_account_id', 'debit_account_id', v_g);
END $$;
CREATE FUNCTION pg_temp.zahl(p_k jsonb, p_betrag numeric, p_tag date, p_mehr jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  r := finance.fn_book_loan_payment(p_k || jsonb_build_object('payment_amount', p_betrag, 'payment_date', p_tag::text) || p_mehr);
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL split [Buchung %]: %', p_betrag, r; END IF;
  RETURN r;
END $$;
CREATE FUNCTION pg_temp.rest(p_k jsonb) RETURNS numeric LANGUAGE sql AS $$ SELECT -finance.fn_get_balance((p_k->>'loan_account_id')::int) $$;

DO $$
DECLARE
  t date := current_date; k jsonb; r jsonb; r2 jsonb; r3 jsonb; v_due date;
BEGIN
  -- [Z1] erst die Rate, dann die Sondertilgung
  k := pg_temp.kredit('__lpz1__', 90000, 3.6, 800, t - 10);
  r := pg_temp.zahl(k, 800, t - 10); r2 := pg_temp.zahl(k, 15000, t - 5);
  IF (r->>'interest_portion')::numeric <> 270 OR (r2->>'interest_portion')::numeric <> 0 OR pg_temp.rest(k) <> 74470 THEN
    RAISE EXCEPTION 'FAIL split [Z1]: % / % / %', r, r2, pg_temp.rest(k); END IF;
  -- [Z2] umgekehrt, Tilgung ausdruecklich
  k := pg_temp.kredit('__lpz2__', 90000, 3.6, 800, t - 10);
  PERFORM pg_temp.zahl(k, 15000, t - 5, '{"principal_amount":15000}');
  r := pg_temp.zahl(k, 800, t - 10);
  IF (r->>'interest_portion')::numeric <> 270 OR pg_temp.rest(k) <> 74470 THEN RAISE EXCEPTION 'FAIL split [Z2]: % / %', r, pg_temp.rest(k); END IF;
  -- [Z3] umgekehrt, ohne genannte Tilgung: die Sondertilgung traegt den Zins der offenen Rate, die Rate dann keinen mehr
  k := pg_temp.kredit('__lpz3__', 90000, 3.6, 800, t - 10);
  r2 := pg_temp.zahl(k, 15000, t - 5); r := pg_temp.zahl(k, 800, t - 10);
  IF (r2->>'interest_portion')::numeric <> 270 OR (r->>'interest_portion')::numeric <> 0 OR pg_temp.rest(k) <> 74470 THEN
    RAISE EXCEPTION 'FAIL split [Z3]: % / % / %', r2, r, pg_temp.rest(k); END IF;
  -- [Z4] zwei Sondertilgungen ohne genannte Tilgung, dann die Rate ueber ihren Termin (Weg der Erinnerung)
  k := pg_temp.kredit('__lpz4__', 90000, 3.6, 800, t - 10);
  PERFORM pg_temp.zahl(k, 10000, t - 6); r2 := pg_temp.zahl(k, 5000, t - 5);
  r := pg_temp.zahl(k, 800, t, jsonb_build_object('due_date', (t - 10)::text));
  IF (r2->>'interest_portion')::numeric <> 0 OR (r->>'interest_portion')::numeric <> 0 OR pg_temp.rest(k) <> 74470 THEN
    RAISE EXCEPTION 'FAIL split [Z4]: % / % / %', r2, r, pg_temp.rest(k); END IF;
  -- [Z5] vor der ersten Rate: ein Monatszins, nicht zwei
  k := pg_temp.kredit('__lpz5__', 90000, 3.6, 800, t + 20);
  r2 := pg_temp.zahl(k, 15000, t); r := pg_temp.zahl(k, 800, t, jsonb_build_object('due_date', (t + 20)::text));
  IF (r2->>'interest_portion')::numeric <> 270 OR (r->>'interest_portion')::numeric <> 0 OR pg_temp.rest(k) <> 74470 THEN
    RAISE EXCEPTION 'FAIL split [Z5]: % / % / %', r2, r, pg_temp.rest(k); END IF;
  -- [Z6] zwei offene Raten, Sondertilgung ohne genannte Tilgung: ihr Zins gehoert zur juengeren, die aeltere traegt ihren selbst
  k := pg_temp.kredit('__lpz6__', 90000, 3.6, 800, (t - interval '1 month')::date - 5);
  v_due := (SELECT max(o.due_date) FROM finance.fn_recurring_due_open(t) o JOIN finance.loans l ON l.recurring_payment_id = o.recurring_payment_id
            WHERE l.id = (k->>'loan_id')::int);
  r2 := pg_temp.zahl(k, 15000, t);
  r := pg_temp.zahl(k, 800, t, jsonb_build_object('due_date', ((t - interval '1 month')::date - 5)::text));
  r3 := pg_temp.zahl(k, 800, t, jsonb_build_object('due_date', v_due::text));
  IF (r2->>'interest_portion')::numeric <> 270 OR (r->>'interest_portion')::numeric <> 270 OR (r3->>'interest_portion')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL split [Z6]: % / % / %', r2, r, r3; END IF;
  -- [Z7] eine frueher faellige, erst nach dem naechsten Termin abgebuchte Rate zaehlt nicht zur Basis der naechsten
  k := pg_temp.kredit('__lpz7__', 90000, 3.6, 800, (t - interval '1 month')::date - 5);
  PERFORM pg_temp.zahl(k, 800, t, jsonb_build_object('due_date', ((t - interval '1 month')::date - 5)::text, 'transaction_date', t::text));
  r := finance.fn_get_loan_payment_split(k || jsonb_build_object('payment_amount', 800, 'due_date', v_due::text));
  IF (r->>'interest_portion')::numeric <> 268.41 THEN RAISE EXCEPTION 'FAIL split [Z7]: %', r; END IF;   -- 89.470 x 3,6 % / 12
  RAISE NOTICE 'PASS split [Z1-Z7 Zins in jeder Reihenfolge einmal]';

  -- [L] letzte, kleinere Rate: 5.500, 5.000 Sondertilgung, Rest 500, Zins der Periode 16,50 -> 516,50, mit und ohne genannten Betrag
  k := pg_temp.kredit('__lpl__', 5500, 3.6, 800, t - 10);
  PERFORM pg_temp.zahl(k, 5000, t - 5, '{"principal_amount":5000}');
  r := finance.fn_get_loan_payment_split(k || jsonb_build_object('payment_date', t::text));
  r2 := finance.fn_get_loan_payment_split(k || jsonb_build_object('payment_amount', 516.50, 'payment_date', t::text));
  IF (r->>'payment_amount')::numeric IS DISTINCT FROM 516.50 OR (r->>'matched_due_date')::date IS DISTINCT FROM t - 10
     OR r2->>'matched_due_date' IS DISTINCT FROM r->>'matched_due_date' OR (r2->>'interest_portion')::numeric IS DISTINCT FROM 16.50 THEN
    RAISE EXCEPTION 'FAIL split [letzte Rate]: % / %', r, r2; END IF;
  r := finance.fn_get_loan_payment_split(k || jsonb_build_object('payment_amount', 800, 'payment_date', t::text));
  IF (r->>'payoff_amount')::numeric IS DISTINCT FROM 516.50 THEN RAISE EXCEPTION 'FAIL split [Abloesebetrag]: %', r; END IF;
  r := pg_temp.zahl(k, 516.50, t);
  IF r->>'loan_status' IS DISTINCT FROM 'paid_off' OR (r->>'remaining_debt')::numeric <> 0 THEN RAISE EXCEPTION 'FAIL split [abbezahlt]: %', r; END IF;
  RAISE NOTICE 'PASS split [letzte Rate mit genanntem Betrag]';

  -- [S] Sondertilgung genau in Hoehe der Rate, ausdruecklich volle Tilgung: bucht heute, die naechste Rate bleibt offen
  k := pg_temp.kredit('__lps__', 20000, 3, 400, t + 10);
  r := finance.fn_get_loan_payment_split(k || jsonb_build_object('payment_amount', 400, 'principal_amount', 400, 'payment_date', t::text));
  IF r->>'matched_due_date' IS NOT NULL OR (r->>'booking_date')::date IS DISTINCT FROM t OR (r->>'interest_portion')::numeric <> 0
     OR (r->>'principal_amount')::numeric <> 400 THEN RAISE EXCEPTION 'FAIL split [Sondertilgung = Rate]: %', r; END IF;
  -- frueh bezahlte Rate ohne genannte Tilgung und die Rate eines Kredits ohne Zins bleiben zugeordnet
  r := finance.fn_get_loan_payment_split(k || jsonb_build_object('payment_amount', 400, 'payment_date', t::text));
  IF (r->>'matched_due_date')::date IS DISTINCT FROM t + 10 THEN RAISE EXCEPTION 'FAIL split [frueh bezahlt]: %', r; END IF;
  k := pg_temp.kredit('__lps0__', 20000, 0, 400, t + 10);
  r := finance.fn_get_loan_payment_split(k || jsonb_build_object('payment_amount', 400, 'principal_amount', 400, 'payment_date', t::text));
  IF (r->>'matched_due_date')::date IS DISTINCT FROM t + 10 THEN RAISE EXCEPTION 'FAIL split [ohne Zins]: %', r; END IF;
  RAISE NOTICE 'PASS split [Sondertilgung in Hoehe der Rate]';
END $$;

-- Zins genau einmal, auch wenn danach storniert, abgeglichen oder pausiert wird.
CREATE FUNCTION pg_temp.storno(p_tx jsonb) RETURNS jsonb LANGUAGE sql AS $$ SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', p_tx)) $$;

DO $$
DECLARE
  t date := current_date; k jsonb; r jsonb; a jsonb; b jsonb; v jsonb; v_due date; v_rp int; v_amt numeric;
BEGIN
  -- [Z8] Die Zahlung mit dem Zins der Rate wird storniert, nachdem die Rate gebucht ist: Der Zins geht auf die Rate ueber, neu gebucht
  -- ist die Zahlung reine Tilgung. 90.000 - 530 = 89.470, danach wieder 74.470. Alle Faelle dazu: test_fn_loan_reallocate.sql
  k := pg_temp.kredit('__lpz8__', 90000, 3.6, 800, t - 10);
  a := pg_temp.zahl(k, 15000, t - 5); r := pg_temp.zahl(k, 800, t - 10);
  v := pg_temp.storno(a->'loan_payment_tx_id');
  IF (v->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rest(k) <> 89470 THEN RAISE EXCEPTION 'FAIL split [Z8 Storno]: % / %', pg_temp.rest(k), v; END IF;
  IF NOT jsonb_path_exists(v, '$.card_lines[*] ? (@.value == "finance.note.loan_resplit_more")')
     OR (SELECT description FROM finance.transactions WHERE id = (r->>'loan_payment_tx_id')::int) NOT LIKE '%Tilgung 530.00 + Zins 270.00%' THEN
    RAISE EXCEPTION 'FAIL split [Z8 Karte, Text der Rate]: %', v; END IF;
  a := pg_temp.zahl(k, 15000, t - 5);
  IF (a->>'interest_portion')::numeric <> 0 OR pg_temp.rest(k) <> 74470 THEN RAISE EXCEPTION 'FAIL split [Z8 neu gebucht]: % / %', a, pg_temp.rest(k); END IF;
  v := pg_temp.storno(a->'loan_payment_tx_id');
  IF pg_temp.rest(k) <> 89470 OR jsonb_path_exists(v, '$.card_lines[*] ? (@.value starts with "finance.note.loan_resplit")') THEN
    RAISE EXCEPTION 'FAIL split [Z8 ohne eigenen Zins]: % / %', pg_temp.rest(k), v; END IF;
  v := pg_temp.storno(r->'loan_payment_tx_id');
  IF pg_temp.rest(k) <> 90000 THEN RAISE EXCEPTION 'FAIL split [Z8 alles zurueck]: %', pg_temp.rest(k); END IF;
  -- ein ausdruecklich genannter Zins nach der Rate gehoert der Zahlung selbst: die Rate behaelt ihren
  k := pg_temp.kredit('__lpz8b__', 90000, 3.6, 800, t - 10);
  PERFORM pg_temp.zahl(k, 800, t - 10); a := pg_temp.zahl(k, 1000, t - 5, '{"principal_amount":990}');
  v := pg_temp.storno(a->'loan_payment_tx_id');
  IF pg_temp.rest(k) <> 89470 THEN RAISE EXCEPTION 'FAIL split [Z8 Rate zuerst]: %', pg_temp.rest(k); END IF;
  -- die letzte Rate traegt den Zins nachtraeglich, der Kredit laeuft wieder: 5.500 - (516,50 - 16,50)
  k := pg_temp.kredit('__lpz8c__', 5500, 3.6, 800, t - 10);
  a := pg_temp.zahl(k, 5000, t - 5); r := pg_temp.zahl(k, 516.50, t - 10);
  v := pg_temp.storno(a->'loan_payment_tx_id');
  IF r->>'loan_status' IS DISTINCT FROM 'paid_off' OR pg_temp.rest(k) <> 5000
     OR (SELECT status::text FROM finance.loans WHERE id = (k->>'loan_id')::int) <> 'active' THEN
    RAISE EXCEPTION 'FAIL split [Z8 letzte Rate]: % / % / %', r, pg_temp.rest(k), v; END IF;
  -- [Z9] Rate kleiner als der Zins, den sie danach traegt: Das Storno geht, sie tilgt nichts, die Karte nennt die fehlenden 170
  k := pg_temp.kredit('__lpz9__', 90000, 3.6, 800, t - 10);
  a := pg_temp.zahl(k, 90170, t - 5); r := pg_temp.zahl(k, 100, t, jsonb_build_object('due_date', (t - 10)::text));
  IF pg_temp.rest(k) <> 0 THEN RAISE EXCEPTION 'SETUP split [Z9]: % / %', r, pg_temp.rest(k); END IF;
  v := pg_temp.storno(a->'loan_payment_tx_id');
  IF (v->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.rest(k) <> 90000
     OR NOT jsonb_path_exists(v, '$.card_lines[*] ? (@.value == "finance.note.loan_rate_short" && @.params.amount.value == 170)') THEN
    RAISE EXCEPTION 'FAIL split [Z9]: % / %', v, pg_temp.rest(k); END IF;
  RAISE NOTICE 'PASS split [Z8-Z9 Storno einer Zahlung mit Zins]';

  -- [Z10] Zahlung, dann Kontoabgleich (der Termin gilt als erledigt), dann die naechste Rate: Sie traegt ihren eigenen Zins.
  -- 5.500 zu 12 %: 55 Zins, 4.945 Tilgung, Rest 555, naechste Rate 555 + 5,55. Vorschau und Buchung gleich.
  k := pg_temp.kredit('__lpz10__', 5500, 12, 800, t - 20);
  a := pg_temp.zahl(k, 5000, t - 15);
  v := finance.fn_reconcile_account(jsonb_build_object('account_id', k->'debit_account_id', 'confirmed_balance', -5000, 'reconciliation_date', (t - 2)::text));
  IF (a->>'interest_portion')::numeric <> 55 OR (v->>'skipped_occurrences')::int IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'SETUP split [Z10]: % / %', a, v; END IF;
  SELECT l.recurring_payment_id, (t - 20 + interval '1 month')::date INTO v_rp, v_due FROM finance.loans l WHERE l.id = (k->>'loan_id')::int;
  SELECT u.amount INTO v_amt FROM finance.fn_upcoming_payments(t, t + 70) u WHERE u.recurring_payment_id = v_rp ORDER BY u.due_date LIMIT 1;
  r := finance.fn_get_loan_payment_split(k || jsonb_build_object('due_date', v_due::text));
  IF v_amt IS DISTINCT FROM -560.55 OR (r->>'payment_amount')::numeric IS DISTINCT FROM 560.55 OR (r->>'interest_portion')::numeric IS DISTINCT FROM 5.55 THEN
    RAISE EXCEPTION 'FAIL split [Z10]: Vorschau % / %', v_amt, r; END IF;
  -- [Z11] Zahlung nach dem Abgleich: Die erledigte Rate hat den Zins gezahlt, die Zahlung ist reine Tilgung, die naechste Rate traegt ihren
  b := pg_temp.zahl(k, 100, t); r := finance.fn_get_loan_payment_split(k || jsonb_build_object('due_date', v_due::text));
  IF (b->>'interest_portion')::numeric <> 0 OR (r->>'interest_portion')::numeric <> 4.55 THEN RAISE EXCEPTION 'FAIL split [Z11]: % / %', b, r; END IF;

  -- [Z12] Pause: zwei Zahlungen in der Pause tragen zusammen einen Monatszins; nach dem Fortsetzen traegt die naechste Rate ihren eigenen
  k := pg_temp.kredit('__lpz12__', 5500, 12, 800, t - 20);
  PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', k->'loan_id', 'status', 'paused'));
  SELECT l.recurring_payment_id INTO v_rp FROM finance.loans l WHERE l.id = (k->>'loan_id')::int;
  UPDATE finance.recurring_payments SET paused_since = t - 21 WHERE id = v_rp;
  a := pg_temp.zahl(k, 4000, t - 5); b := pg_temp.zahl(k, 1000, t - 4);
  v := finance.fn_set_loan(jsonb_build_object('loan_id', k->'loan_id', 'status', 'active'));
  r := finance.fn_get_loan_payment_split(k || jsonb_build_object('due_date', v_due::text));
  IF NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_rp AND due_date = t - 20 AND paused) THEN
    RAISE EXCEPTION 'SETUP split [Z12]: %', v; END IF;
  IF (a->>'interest_portion')::numeric <> 55 OR (b->>'interest_portion')::numeric <> 0 OR (r->>'interest_portion')::numeric <> 5.55 THEN
    RAISE EXCEPTION 'FAIL split [Z12]: % / % / %', a, b, r; END IF;
  RAISE NOTICE 'PASS split [Z10-Z12 Abgleich und Pause]';
END $$;

ROLLBACK;
