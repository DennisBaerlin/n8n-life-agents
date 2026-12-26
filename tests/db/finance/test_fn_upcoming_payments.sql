-- tests/db/finance/test_fn_upcoming_payments.sql
-- finance.fn_upcoming_payments(p_from, p_until) — offene Dauerauftrags-Vorkommen eines Zeitraums mit dem Betrag, den die
-- Buchung nehmen wuerde (eine Quelle fuer Kontovorschau fn_account_outlook und den Mini-App-Bildschirm „Zahlungen“).
--   1) offen ja, gebucht (Faelligkeit) / uebersprungen nein; Fenstergrenzen inklusiv; p_from in der Vergangenheit bleibt
--   2) Uebertrag: account_id = Quelle, target_account_id = Ziel, amount signiert wie die Zeile, planned_amount roh
--   3) Kreditrate: letzte, kleinere Rate = Abloesebetrag (fn_recurring_occurrence_amount), planned_amount = geplante Rate
--   5) Kredit ueber mehrere Raten: jede Rate zehrt vom Rest der vorigen, die letzte ist kleiner, danach kommt nichts mehr
--   4) pausiert / ausserhalb der Gueltigkeit -> keine Zeile
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  t DATE := CURRENT_DATE;
  v_a INT; v_b INT; v_rp_abo INT; v_rp_tr INT; v_rp_p INT; v_loan JSONB; v_rp_loan INT; v_n INT; v_amt NUMERIC; v_plan NUMERIC;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__t_up_a__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__t_up_b__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_rp_abo := finance.fn_add_recurring_payment(v_a, -20, 'Up Abo', 7::smallint, 'day'::finance.schedule_unit, NULL, t - 7, t - 7, NULL, NULL, NULL);
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_interval, schedule_unit,
                                          first_payment_date, valid_from)
  VALUES ('Up Uebertrag', v_a, v_b, -75, 30, 'day', t + 5, t + 5) RETURNING id INTO v_rp_tr;
  v_rp_p := finance.fn_add_recurring_payment(v_a, -999, 'Up pausiert', 1::smallint, 'day'::finance.schedule_unit, NULL, t, t, NULL,
                                              'paused'::finance.payment_status, NULL);
  -- Abo: t-7 gebucht (Faelligkeit, am Folgetag abgebucht), t uebersprungen -> offen bleiben t+7, t+14 (und t-? keins)
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date)
  VALUES (v_a, -20, t - 6, 'other', v_rp_abo, t - 7);
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp_abo, t);

  -- ===== 1) offen / gebucht / uebersprungen / Grenzen / Vergangenheit =====
  SELECT count(*) INTO v_n FROM finance.fn_upcoming_payments(t - 7, t + 14) u WHERE u.recurring_payment_id = v_rp_abo;
  IF v_n <> 2 OR NOT EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(t - 7, t + 14) u
                             WHERE u.recurring_payment_id = v_rp_abo AND u.due_date = t + 14) THEN
    RAISE EXCEPTION 'FAIL [1a] Abo: erwartet offen t+7 und t+14 (t-7 gebucht, t uebersprungen), got %', v_n; END IF;
  IF EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(t + 8, t + 13) u WHERE u.recurring_payment_id = v_rp_abo) THEN
    RAISE EXCEPTION 'FAIL [1b] Fenster ohne Termin liefert eine Zeile'; END IF;
  DELETE FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_rp_abo;
  IF NOT EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(t - 3, t) u WHERE u.recurring_payment_id = v_rp_abo AND u.due_date = t) THEN
    RAISE EXCEPTION 'FAIL [1c] p_from in der Vergangenheit / Grenze inklusiv'; END IF;
  RAISE NOTICE 'PASS [1] offen ja, gebucht/uebersprungen nein, Grenzen inklusiv';

  -- ===== 2) Uebertrag =====
  SELECT u.amount, u.planned_amount INTO v_amt, v_plan FROM finance.fn_upcoming_payments(t, t + 30) u
   WHERE u.recurring_payment_id = v_rp_tr AND u.account_id = v_a AND u.target_account_id = v_b AND u.due_date = t + 5;
  IF v_amt IS DISTINCT FROM -75 OR v_plan IS DISTINCT FROM -75 THEN
    RAISE EXCEPTION 'FAIL [2] Uebertrag Quelle/Ziel/Betrag: % / %', v_amt, v_plan; END IF;
  RAISE NOTICE 'PASS [2] Uebertrag Quelle -> Ziel, Betrag signiert';

  -- ===== 3) Kreditrate: Rest 300 < Rate 500 -> Abloesebetrag =====
  v_loan := finance.fn_create_loan(jsonb_build_object('name', '__t_up_kredit__', 'lender', 'B', 'original_amount', 5000, 'current_balance', 300, 'disbursement_date', (t - 60)::text, 'interest_rate', 3,
    'monthly_annuity', 500, 'first_payment_date', (t + 3)::text, 'debit_account_id', v_a));
  SELECT recurring_payment_id INTO v_rp_loan FROM finance.loans WHERE id = (v_loan->>'loan_id')::int;
  SELECT u.amount, u.planned_amount INTO v_amt, v_plan FROM finance.fn_upcoming_payments(t, t + 10) u
   WHERE u.recurring_payment_id = v_rp_loan AND u.due_date = t + 3;
  IF v_plan IS DISTINCT FROM -500 OR v_amt IS DISTINCT FROM finance.fn_recurring_occurrence_amount(v_rp_loan, t + 3)
     OR NOT (v_amt > -500 AND v_amt < -300) THEN
    RAISE EXCEPTION 'FAIL [3] Kredit-Schlussrate: amount % (erwartet Abloese zwischen -300 und -500), planned %', v_amt, v_plan; END IF;
  RAISE NOTICE 'PASS [3] Kredit-Schlussrate = Abloesebetrag %, geplant -500', v_amt;

  -- ===== 4) pausiert / ausserhalb der Gueltigkeit =====
  IF EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(t, t + 30) u WHERE u.recurring_payment_id = v_rp_p) THEN
    RAISE EXCEPTION 'FAIL [4a] pausierte Zahlung geliefert'; END IF;
  UPDATE finance.recurring_payments SET valid_to = t + 6 WHERE id = v_rp_abo;
  IF EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(t + 1, t + 30) u WHERE u.recurring_payment_id = v_rp_abo) THEN
    RAISE EXCEPTION 'FAIL [4b] Vorkommen nach valid_to geliefert'; END IF;
  RAISE NOTICE 'PASS [4] pausiert / beendet -> keine Zeile';
END $$;

-- ===== 5) Kredit: die Restschuld laeuft ueber die offenen Raten mit =====
CREATE FUNCTION pg_temp.k(p_name text, p_rest numeric, p_zins numeric, p_rate numeric, p_erste date) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_g int; r jsonb;
BEGIN
  v_g := (finance.fn_create_account(jsonb_build_object('name', p_name || '_giro', 'account_type', 'cash', 'currency', 'EUR'))->>'account_id')::int;
  r := finance.fn_create_loan(jsonb_build_object('name', p_name, 'lender', 'B', 'original_amount', p_rest, 'interest_rate', p_zins,
         'disbursement_date', (LEAST(p_erste, current_date) - 28)::text, 'monthly_annuity', p_rate, 'first_payment_date', p_erste::text, 'debit_account_id', v_g));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP [5] %: %', p_name, r; END IF;
  RETURN r || jsonb_build_object('giro', v_g);
END $$;
CREATE FUNCTION pg_temp.raten(p_k jsonb, p_from date, p_until date) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(trim_scale(-u.amount)::text, ' ' ORDER BY u.due_date), '-') FROM finance.fn_upcoming_payments(p_from, p_until) u
   WHERE u.account_id = (p_k->>'giro')::int
$$;
DO $$
DECLARE
  t date := current_date; k jsonb; r jsonb; v text; v_sum numeric; v_soll text; o record; v_f date; v_i int := 0;
BEGIN
  -- 5a) 700 zu 0 %, Rate 300: 300, 300, 100 und dann nichts mehr; planned_amount bleibt die Rate
  k := pg_temp.k('__t_up_5a__', 700, 0, 300, t + 3);
  v := pg_temp.raten(k, t, (t + interval '6 months')::date);
  IF v <> '300 300 100' THEN RAISE EXCEPTION 'FAIL [5a] ohne Zins: %', v; END IF;
  IF (SELECT count(DISTINCT u.planned_amount) FROM finance.fn_upcoming_payments(t, t + 200) u WHERE u.account_id = (k->>'giro')::int) <> 1 THEN
    RAISE EXCEPTION 'FAIL [5a] planned_amount'; END IF;
  -- Fenster beginnt nach der ersten offenen Rate: sie zaehlt trotzdem mit
  v := pg_temp.raten(k, t + 10, (t + interval '6 months')::date);
  IF v <> '300 100' THEN RAISE EXCEPTION 'FAIL [5a] spaeteres Fenster: %', v; END IF;
  v := pg_temp.raten(k, t, t + 3);
  IF v <> '300' THEN RAISE EXCEPTION 'FAIL [5a] kurzes Fenster: %', v; END IF;

  -- 5b) aeltere Rate offen, spaetere schon gebucht: 1.000 zu 0 %, zweite Rate gebucht -> Rest 700 -> 300, 300, 100
  v_f := (t - interval '1 month')::date - 5;
  k := pg_temp.k('__t_up_5b__', 1000, 0, 300, v_f);
  r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', k->'loan_id', 'loan_account_id', k->'loan_account_id', 'debit_account_id', k->'giro',
         'payment_date', t::text, 'due_date', (SELECT max(d.due_date)::text FROM finance.fn_recurring_due_open(t) d
                                                WHERE d.recurring_payment_id = (k->>'recurring_payment_id')::int)));
  IF (r->>'remaining_debt')::numeric IS DISTINCT FROM 700 THEN RAISE EXCEPTION 'SETUP [5b]: %', r; END IF;
  v := pg_temp.raten(k, v_f, (t + interval '6 months')::date);
  IF v <> '300 300 100' THEN RAISE EXCEPTION 'FAIL [5b] aeltere Rate offen: %', v; END IF;
  v := pg_temp.raten(k, t, (t + interval '6 months')::date);
  IF v <> '300 100' THEN RAISE EXCEPTION 'FAIL [5b] aeltere Rate vor dem Fenster: %', v; END IF;

  -- 5c) mit Zins, geplanter neuer Rate und ueberfaelliger Rate mit Sondertilgung danach: Vorschau = Buchung, Rate fuer Rate
  k := pg_temp.k('__t_up_5c__', 4000, 6, 700, t - 10);
  r := finance.fn_set_loan(jsonb_build_object('loan_id', k->'loan_id', 'monthly_annuity', 900, 'effective_from',
         (SELECT min(d.due_date)::text FROM finance.fn_recurring_due_open(t + 40, t + 80) d WHERE d.recurring_payment_id = (k->>'recurring_payment_id')::int)));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP [5c] neue Rate: %', r; END IF;
  r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', k->'loan_id', 'loan_account_id', k->'loan_account_id', 'debit_account_id', k->'giro',
         'payment_amount', 500, 'payment_date', (t - 5)::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP [5c] Sondertilgung: %', r; END IF;
  v := pg_temp.raten(k, t - 20, (t + interval '8 months')::date);
  LOOP
    SELECT d.* INTO o FROM finance.fn_recurring_due_open(t - 20, (t + interval '8 months')::date) d JOIN finance.recurring_payments rp ON rp.id = d.recurring_payment_id
     WHERE rp.account_id = (k->>'giro')::int ORDER BY d.due_date LIMIT 1;
    EXIT WHEN o.due_date IS NULL OR v_i > 12;
    v_i := v_i + 1;
    r := finance.fn_book_loan_payment(jsonb_build_object('in_transit', 'true', 'loan_id', k->'loan_id', 'loan_account_id', k->'loan_account_id', 'debit_account_id', k->'giro',
           'payment_date', o.due_date::text, 'due_date', o.due_date::text, 'recurring_payment_id', o.recurring_payment_id));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP [5c] Rate %: %', o, r; END IF;
    v_soll := concat_ws(' ', v_soll, trim_scale((r->>'payment_amount')::numeric)::text);
  END LOOP;
  IF v IS DISTINCT FROM v_soll OR r->>'loan_status' IS DISTINCT FROM 'paid_off' OR v_i < 4 THEN
    RAISE EXCEPTION 'FAIL [5c] Vorschau % / gebucht % (%)', v, v_soll, r->>'loan_status'; END IF;

  -- 5d) pausiert -> keine Rate; Rate deckt den Zins gerade so -> jede Rate gleich, der Rest bleibt
  k := pg_temp.k('__t_up_5d__', 10000, 12, 100, t + 3);
  v := pg_temp.raten(k, t, t + 70);
  IF v NOT IN ('100 100 100', '100 100') THEN RAISE EXCEPTION 'FAIL [5d] Rate = Zins: %', v; END IF;
  r := finance.fn_set_loan(jsonb_build_object('loan_id', k->'loan_id', 'status', 'paused'));
  IF pg_temp.raten(k, t, t + 70) <> '-' THEN RAISE EXCEPTION 'FAIL [5d] pausiert: % %', r, pg_temp.raten(k, t, t + 70); END IF;
  RAISE NOTICE 'PASS [5] Kreditraten zehren den Rest auf, die letzte ist kleiner, Vorschau = Buchung';
END $$;
ROLLBACK;
