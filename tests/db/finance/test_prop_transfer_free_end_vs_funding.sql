-- tests/db/finance/test_prop_transfer_free_end_vs_funding.sql
-- Eigenschafts-Test: Umschichtung "bis das freie Geld reicht" (until_free_money an fn_create_recurring_transfer ->
-- finance.fn_transfer_free_end) gegen die Spar-Deckung der Quelle (fn_account_funding, Horizont 120 Monate) und die
-- Tagesreihe (fn_account_projection). Quellen mit Ziel-Geld, mit und ohne Alltag (Gehalt, Miete, Auszug), mit und ohne
-- spaeteren grossen Abgang, der sich das freie Geld teilt.
--   T0 vor dem Auftrag: erster Tag unter dem Ziel-Geld laut Tagesreihe = runs_out_on laut fn_account_funding
--   T1 ok:true; gespeichertes Ende = last_execution + 1 (exklusiv), fn_recurring_last_due = last_execution
--   T2 mit dem Auftrag faellt die Quelle nie frueher unter das Ziel-Geld als ohne (Funding und Tagesreihe)
--   T3 die Vorschau (fn_upcoming_payments) zeigt als letzten Termin genau last_execution
--   T4 erneuter Aufruf von fn_transfer_free_end auf dieselbe Kette ergibt dasselbe Ende (Fixpunkt)
--   T5 Gegenprobe: ein Termin mehr (Ende per fn_set_recurring_payment valid_to) laesst die Quelle frueher unter das
--      Ziel-Geld fallen als ohne den Auftrag
--   E1 no_free_money (alles Ziel-Geld), E2 source_short (faellt auch ohne den Auftrag am selben Tag darunter),
--   E3 free_money_beyond_horizon (kleine Rate), E4 Alltag zehrt die Quelle ohnehin auf -> no_free_money;
--      jeweils kein Insert und unveraenderte Deckung
-- Jede Variante in einem eigenen Savepoint. Werte erfunden.
BEGIN;

-- erster Tag unter der Schwelle laut Tagesreihe (NULL = nie bis p_until)
CREATE FUNCTION pg_temp.first_below(p_acc int, p_thr numeric, p_per_day numeric, p_until date) RETURNS date LANGUAGE sql AS $f$
  SELECT min(pr.day) FROM finance.fn_account_projection(p_acc, current_date, p_until, p_per_day) pr WHERE pr.bal < p_thr;
$f$;

-- Quelle anlegen: Konto mit Startsaldo, Ziel-Geld per Sparziel (already_saved), optional Alltag (Gehalt, Miete, Auszug)
CREATE FUNCTION pg_temp.make_source(p_tag text, p_type text, p_balance numeric, p_goal numeric, p_alltag boolean) RETURNS int
LANGUAGE plpgsql AS $f$
DECLARE v_acc INT; v_r JSONB; v_m1 DATE := (date_trunc('month', current_date) + interval '1 month')::date;
BEGIN
  -- Alltag: Stichtag des Saldos vor dem Auszug (sonst zaehlt der Auszug 0 Tage, fn_account_everyday_basis)
  v_r := finance.fn_create_account(jsonb_build_object('name', '__prop_tfe_src_' || p_tag || '__', 'account_type', p_type,
           'opening_balance', p_balance) || CASE WHEN p_alltag THEN jsonb_build_object('opening_balance_date', current_date - 130) ELSE '{}'::jsonb END);
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup Konto %: %', p_tag, v_r; END IF;
  v_acc := (v_r->>'account_id')::int;
  IF p_goal > 0 THEN
    v_r := finance.fn_create_savings_goal(jsonb_build_object('name', '__prop_tfe_goal_' || p_tag || '__', 'goal_type', 'other',
             'target_amount', p_goal, 'target_date', (current_date + interval '2 years')::date, 'already_saved', p_goal,
             'reserve_account_id', v_acc));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup Ziel %: %', p_tag, v_r; END IF;
  END IF;
  IF p_alltag THEN
    IF p_balance > 15000 THEN
      v_r := finance.fn_create_recurring_payment(jsonb_build_object('name', '__prop_tfe Gehalt ' || p_tag, 'account_id', v_acc,
               'direction', 'income', 'amount', 2000, 'schedule_unit', 'month', 'schedule_day_of_month', 1, 'first_payment_date', v_m1));
      IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup Gehalt %: %', p_tag, v_r; END IF;
    END IF;
    v_r := finance.fn_create_recurring_payment(jsonb_build_object('name', '__prop_tfe Miete ' || p_tag, 'account_id', v_acc,
             'direction', 'expense', 'amount', 500, 'schedule_unit', 'month', 'schedule_day_of_month', 3, 'first_payment_date', v_m1));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup Miete %: %', p_tag, v_r; END IF;
    -- Alltag nur aus Auszuegen schaetzbar: Auszuege als Aggregat (nach dem fruehesten -600 raus auf 60 Tage = -10 je Tag), wie in
    -- test_fn_account_funding [k]; der echte Weg (fn_apply_bank_statement) braeuchte einen ganzen Monats-Check.
    INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                         line_count, matched_count, unmatched_out, unmatched_in, prev_last_reconciled_at)
    VALUES (v_acc, current_date - 124, current_date - 95, p_balance, p_balance, 'EUR', 5, 0, 0, 0, NULL),
           (v_acc, current_date - 94, current_date - 35, p_balance + 600, p_balance, 'EUR', 5, 0, -600, 0, NULL);
  END IF;
  RETURN v_acc;
END;
$f$;

DO $$
DECLARE
  -- Varianten: Kontoart, Saldo, Ziel-Geld, Alltag, Rate, Buchungstag, spaeterer Einmal-Abgang (0 = keiner)
  v_types  TEXT[]    := ARRAY['p2p','p2p','p2p','cash','p2p','cash'];
  v_bal    NUMERIC[] := ARRAY[10000, 10000, 10000, 20000, 10000, 20000];
  v_goal   NUMERIC[] := ARRAY[4000, 4000, 3500, 4000, 4000, 6000];
  v_alltag BOOLEAN[] := ARRAY[false, false, false, true, false, true];
  v_amt    NUMERIC[] := ARRAY[1000, 700, 2500, 2500, 1000, 3000];
  v_day    INT[]     := ARRAY[25, 10, 1, 25, 25, 15];
  v_extra  NUMERIC[] := ARRAY[0, 0, 0, 0, 3000, 0];
  v_m1 DATE := (date_trunc('month', current_date) + interval '1 month')::date;
  i INT; v_n INT := 0;
  v_src INT; v_dst INT; v_rp INT; v_r JSONB; v_r2 JSONB; v_fb JSONB; v_fa JSONB; v_fg JSONB;
  v_base DATE; v_thr NUMERIC; v_pd NUMERIC; v_hend DATE; v_proj_base DATE; v_proj DATE;
  v_last DATE; v_next DATE; v_upc DATE; v_head finance.recurring_payments%ROWTYPE;
BEGIN
  FOR i IN 1..array_length(v_types, 1) LOOP
    BEGIN
      v_src := pg_temp.make_source('v' || i, v_types[i], v_bal[i], v_goal[i], v_alltag[i]);
      v_dst := ((finance.fn_create_account(jsonb_build_object('name', '__prop_tfe_dst_v' || i || '__', 'account_type', 'cash')))->>'account_id')::int;
      IF v_extra[i] > 0 THEN
        -- einmaliger grosser Abgang in ~7 Monaten: teilt sich das freie Geld (die Suche muss vor dem letzten Termin halten)
        v_r := finance.fn_create_recurring_transfer(jsonb_build_object('name', '__prop_tfe gross v' || i, 'from_account_id', v_src,
                 'to_account_id', v_dst, 'amount', v_extra[i], 'schedule_unit', 'month', 'schedule_day_of_month', 5,
                 'first_payment_date', (v_m1 + interval '6 months')::date + 4, 'valid_to', (v_m1 + interval '6 months')::date + 4));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL setup Einmal-Abgang v%: %', i, v_r; END IF;
      END IF;

      -- T0 Basis ohne den Auftrag
      v_fb := finance.fn_account_funding(v_src, false, 120);
      IF v_fb->>'state' = 'neutral' THEN RAISE EXCEPTION 'FAIL T0 setup v%: Deckung neutral %', i, v_fb; END IF;
      v_base := (v_fb->>'runs_out_on')::date;
      v_thr := (v_fb->>'reserved')::numeric;
      v_pd := COALESCE((v_fb->>'everyday_per_day')::numeric, 0);
      v_hend := (v_fb->>'horizon_end')::date;
      IF v_thr IS DISTINCT FROM v_goal[i] THEN RAISE EXCEPTION 'FAIL T0 v%: Ziel-Geld % statt %', i, v_thr, v_goal[i]; END IF;
      IF v_alltag[i] AND v_pd >= 0 THEN RAISE EXCEPTION 'FAIL T0 v%: Alltag nicht eingerechnet %', i, v_fb; END IF;
      v_proj_base := pg_temp.first_below(v_src, v_thr, v_pd, v_hend);
      IF v_proj_base IS DISTINCT FROM v_base THEN
        RAISE EXCEPTION 'FAIL T0 v%: Tagesreihe unter Ziel-Geld ab %, Funding runs_out_on %', i, v_proj_base, v_base; END IF;

      -- Nutzerweg: Dauerauftrag "bis das freie Geld reicht"
      v_r := finance.fn_create_recurring_transfer(jsonb_build_object('name', '__prop_tfe umschichten v' || i, 'from_account_id', v_src,
               'to_account_id', v_dst, 'amount', v_amt[i], 'schedule_unit', 'month', 'schedule_day_of_month', v_day[i],
               'first_payment_date', v_m1 + (v_day[i] - 1), 'until_free_money', true));
      -- T1
      IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL T1 v%: %', i, v_r; END IF;
      v_rp := (v_r->>'recurring_payment_id')::int;
      v_last := (v_r->'effective'->>'last_execution')::date;
      SELECT * INTO v_head FROM finance.recurring_payments WHERE id = v_rp;
      IF v_last IS NULL OR v_head.valid_to IS DISTINCT FROM v_last + 1 OR finance.fn_recurring_last_due(v_rp) IS DISTINCT FROM v_last THEN
        RAISE EXCEPTION 'FAIL T1 v%: last_execution %, valid_to %, last_due %', i, v_last, v_head.valid_to, finance.fn_recurring_last_due(v_rp); END IF;

      -- T2
      v_fa := finance.fn_account_funding(v_src, false, 120);
      IF COALESCE((v_fa->>'runs_out_on')::date, 'infinity'::date) < COALESCE(v_base, 'infinity'::date) THEN
        RAISE EXCEPTION 'FAIL T2 v%: mit Auftrag unter Ziel-Geld ab %, ohne ab %', i, v_fa->>'runs_out_on', v_base; END IF;
      v_proj := pg_temp.first_below(v_src, v_thr, v_pd, v_hend);
      IF COALESCE(v_proj, 'infinity'::date) < COALESCE(v_proj_base, 'infinity'::date) THEN
        RAISE EXCEPTION 'FAIL T2 v% Tagesreihe: mit Auftrag unter Ziel-Geld ab %, ohne ab %', i, v_proj, v_proj_base; END IF;
      IF (v_r->'effective'->>'free_after')::numeric IS DISTINCT FROM (v_fa->>'min_free')::numeric
         OR (v_base IS NULL AND (v_fa->>'min_free')::numeric < 0) THEN
        RAISE EXCEPTION 'FAIL T2 v% free_after: Karte %, Deckung %', i, v_r->'effective'->>'free_after', v_fa->>'min_free'; END IF;

      -- T3
      SELECT max(u.due_date) INTO v_upc FROM finance.fn_upcoming_payments(current_date, v_hend) u WHERE u.recurring_payment_id = v_rp;
      IF v_upc IS DISTINCT FROM v_last THEN RAISE EXCEPTION 'FAIL T3 v%: letzter Termin der Vorschau %, last_execution %', i, v_upc, v_last; END IF;

      -- T4 Fixpunkt (direkter Helfer-Aufruf)
      v_r2 := finance.fn_transfer_free_end(v_rp);
      IF (v_r2->>'ok')::boolean IS DISTINCT FROM true OR (v_r2->>'last_execution')::date IS DISTINCT FROM v_last
         OR (SELECT valid_to FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM v_last + 1 THEN
        RAISE EXCEPTION 'FAIL T4 v%: erneut % statt %', i, v_r2, v_last; END IF;

      -- T5 Gegenprobe: ein Termin mehr
      SELECT min(o.d) INTO v_next
        FROM finance.fn_schedule_occurrences(v_head.first_payment_date, v_head.schedule_interval, v_head.schedule_unit,
                                             v_head.schedule_day_of_month, v_head.schedule_days_of_month, v_last + 1, v_last + 400) AS o(d);
      v_r2 := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_rp, 'valid_to', v_next));
      IF (v_r2->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_recurring_last_due(v_rp) IS DISTINCT FROM v_next THEN
        RAISE EXCEPTION 'FAIL T5 setup v%: % (last_due %)', i, v_r2, finance.fn_recurring_last_due(v_rp); END IF;
      v_fg := finance.fn_account_funding(v_src, false, 120);
      IF COALESCE((v_fg->>'runs_out_on')::date, 'infinity'::date) >= COALESCE(v_base, 'infinity'::date) THEN
        RAISE EXCEPTION 'FAIL T5 v%: mit Termin % bleibt die Quelle bis % ueber dem Ziel-Geld (ohne Auftrag bis %) -> Ende zu frueh',
          i, v_next, v_fg->>'runs_out_on', v_base; END IF;
      IF COALESCE(pg_temp.first_below(v_src, v_thr, v_pd, v_hend), 'infinity'::date) >= COALESCE(v_proj_base, 'infinity'::date) THEN
        RAISE EXCEPTION 'FAIL T5 v% Tagesreihe: ein Termin mehr bleibt ueber dem Ziel-Geld', i; END IF;

      v_n := v_n + 1;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;
  IF v_n <> array_length(v_types, 1) THEN RAISE EXCEPTION 'FAIL T: nur % von % Varianten geprueft', v_n, array_length(v_types, 1); END IF;
  RAISE NOTICE 'PASS [T0-T5] until_free_money gegen Spar-Deckung und Tagesreihe: % Varianten', v_n;
END $$;

-- Randfaelle der Ablehnung: kein Insert, Deckung der Quelle unveraendert
DO $$
DECLARE
  v_m1 DATE := (date_trunc('month', current_date) + interval '1 month')::date;
  v_src INT; v_dst INT; v_r JSONB; v_fb JSONB; v_fa JSONB; v_cnt INT;
  v_case TEXT; v_amt NUMERIC; v_first DATE; v_code TEXT;
BEGIN
  v_dst := ((finance.fn_create_account('{"name":"__prop_tfe_dst_e__","account_type":"cash"}'::jsonb))->>'account_id')::int;
  FOREACH v_case IN ARRAY ARRAY['E1','E2','E3','E4'] LOOP
    v_amt := 1000; v_first := v_m1 + 24;
    CASE v_case
      WHEN 'E1' THEN v_src := pg_temp.make_source('e1', 'p2p', 5000, 5000, false); v_code := 'no_free_money';
      WHEN 'E2' THEN
        v_src := pg_temp.make_source('e2', 'p2p', 1000, 800, false); v_code := 'source_short';
        v_r := finance.fn_create_recurring_transfer(jsonb_build_object('name', '__prop_tfe vorhanden', 'from_account_id', v_src,
                 'to_account_id', v_dst, 'amount', 500, 'schedule_unit', 'month', 'schedule_day_of_month', 25, 'first_payment_date', v_m1 + 24));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL E2 setup: %', v_r; END IF;
        v_amt := 10; v_first := (v_m1 + interval '1 month')::date + 24;
      WHEN 'E3' THEN v_src := pg_temp.make_source('e3', 'p2p', 20000, 4000, false); v_amt := 10; v_code := 'free_money_beyond_horizon';
      WHEN 'E4' THEN v_src := pg_temp.make_source('e4', 'cash', 10000, 4000, true); v_code := 'no_free_money';
    END CASE;
    v_fb := finance.fn_account_funding(v_src, false, 120);
    IF v_case = 'E4' AND v_fb->>'runs_out_on' IS NULL THEN RAISE EXCEPTION 'FAIL E4 setup: Alltag zehrt nicht %', v_fb; END IF;
    v_r := finance.fn_create_recurring_transfer(jsonb_build_object('name', '__prop_tfe rand ' || v_case, 'from_account_id', v_src,
             'to_account_id', v_dst, 'amount', v_amt, 'schedule_unit', 'month', 'schedule_day_of_month', 25,
             'first_payment_date', v_first, 'until_free_money', true));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM v_code THEN
      RAISE EXCEPTION 'FAIL % code: erwartet %, got %', v_case, v_code, v_r; END IF;
    IF v_case = 'E2' AND (v_r->>'on_date')::date IS DISTINCT FROM (v_fb->>'runs_out_on')::date THEN
      RAISE EXCEPTION 'FAIL E2 on_date % statt runs_out_on %', v_r->>'on_date', v_fb->>'runs_out_on'; END IF;
    IF v_case = 'E3' AND (v_r->>'horizon_end')::date IS DISTINCT FROM (v_fb->>'horizon_end')::date THEN
      RAISE EXCEPTION 'FAIL E3 horizon_end % statt %', v_r->>'horizon_end', v_fb->>'horizon_end'; END IF;
    SELECT count(*) INTO v_cnt FROM finance.recurring_payments WHERE name = '__prop_tfe rand ' || v_case;
    v_fa := finance.fn_account_funding(v_src, false, 120);
    IF v_cnt <> 0 OR v_fa->>'runs_out_on' IS DISTINCT FROM v_fb->>'runs_out_on' OR v_fa->>'min_free' IS DISTINCT FROM v_fb->>'min_free' THEN
      RAISE EXCEPTION 'FAIL % Rueckstand: % Zeilen, Deckung vorher % nachher %', v_case, v_cnt, v_fb, v_fa; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [E1-E4] no_free_money, source_short, free_money_beyond_horizon, Alltag zehrt: ohne Rueckstand';
END $$;

ROLLBACK;
