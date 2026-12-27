-- tests/db/finance/test_fn_account_everyday_source.sql
-- Herkunft des Alltags je Konto (finance.fn_account_everyday_per_day.source): eigener Betrag (account) vor Schaetzung
--   (estimate, ab finance.everyday_min_months gezaehlter Auszugs-Monate zu je 28 Tagen), darunter collecting mit 0;
--   Fenster finance.everyday_window_months; bis dahin provisional. Und die Leser: Kontovorschau, Spar-Deckung, View,
--   Haushalt. Werte erfunden.
BEGIN;

-- Grenze 55/56 Tage, Fenster, vorlaeufig
DO $$
DECLARE
  t DATE := CURRENT_DATE;
  v_a INT; r record; i INT;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_src_a__', 'cash', 'EUR', 'active') RETURNING id INTO v_a;
  SELECT * INTO r FROM finance.fn_account_everyday_per_day(v_a);
  IF r.source IS DISTINCT FROM 'none' OR r.per_day <> 0 OR r.days_counted <> 0 OR r.spends IS NOT NULL OR r.provisional THEN
    RAISE EXCEPTION 'FAIL [S1] ohne Auszug none: %', r; END IF;

  -- nur der frueheste Auszug: zaehlt nicht, auch wenn er lang ist
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_a, t - 460, t - 361, 9000, 4000, 'EUR', 5, 0, -5000, 0);
  SELECT * INTO r FROM finance.fn_account_everyday_per_day(v_a);
  IF r.source IS DISTINCT FROM 'collecting' OR r.per_day <> 0 OR r.per_day_net <> 0 OR r.per_month <> 0 OR r.days_counted <> 0
     OR r.spends IS DISTINCT FROM true OR NOT r.has_history OR r.provisional THEN
    RAISE EXCEPTION 'FAIL [S2] nur der frueheste -> collecting mit 0, Ausgaben gemessen: %', r; END IF;
  SELECT * INTO r FROM finance.fn_account_everyday_basis(v_a);
  IF r.counted OR r.reason IS DISTINCT FROM 'earliest' THEN RAISE EXCEPTION 'FAIL [S2b] frueheste allein zaehlt nicht: %', r; END IF;

  -- 55 gezaehlte Tage: noch nicht
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_a, t - 360, t - 306, 4000, 3450, 'EUR', 5, 0, -560, 10);
  SELECT * INTO r FROM finance.fn_account_everyday_per_day(v_a);
  IF r.source IS DISTINCT FROM 'collecting' OR r.days_counted <> 55 OR r.per_day <> 0 THEN
    RAISE EXCEPTION 'FAIL [S3] 55 Tage -> collecting: %', r; END IF;

  -- 56 Tage: Schaetzung -560 / 56 = -10, netto -550 / 56 = -9.82, vorlaeufig
  UPDATE finance.bank_statements SET period_start = t - 361 WHERE account_id = v_a AND period_end = t - 306;
  SELECT * INTO r FROM finance.fn_account_everyday_per_day(v_a);
  IF r.source IS DISTINCT FROM 'estimate' OR r.days_counted <> 56 OR r.per_day <> -10 OR r.per_day_net <> -9.82
     OR r.per_month <> -304.38 OR NOT r.provisional THEN
    RAISE EXCEPTION 'FAIL [S4] 56 Tage -> vorlaeufige Schaetzung: %', r; END IF;

  -- je 30 Tage mit -300 dazu: 56+30x3 = 146 vorlaeufig, +30 = 176 >= 168 voll; der naechste schiebt den aeltesten hinaus
  FOR i IN 1..4 LOOP
    INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                         line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (v_a, t - 305 + (i - 1) * 30, t - 276 + (i - 1) * 30, 3000, 2700, 'EUR', 5, 0, -600, 0);
    IF i = 3 THEN
      SELECT * INTO r FROM finance.fn_account_everyday_per_day(v_a);
      IF r.days_counted <> 146 OR NOT r.provisional THEN RAISE EXCEPTION 'FAIL [S5] 146 Tage noch vorlaeufig: %', r; END IF;
    END IF;
  END LOOP;
  SELECT * INTO r FROM finance.fn_account_everyday_per_day(v_a);
  IF r.days_counted <> 176 OR r.provisional OR r.per_day <> round(-2960 / 176.0, 2) THEN
    RAISE EXCEPTION 'FAIL [S6] Fenster voll, nicht mehr vorlaeufig: %', r; END IF;
  FOR i IN 5..6 LOOP
    INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                         line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (v_a, t - 305 + (i - 1) * 30, t - 276 + (i - 1) * 30, 3000, 2700, 'EUR', 5, 0, -600, 0);
  END LOOP;
  -- 6 x 30 = 180 Tage decken das Fenster: der 56-Tage-Auszug faellt heraus -> -600 / 30 = -20
  SELECT * INTO r FROM finance.fn_account_everyday_per_day(v_a);
  IF r.days_counted <> 180 OR r.per_day <> -20 THEN RAISE EXCEPTION 'FAIL [S7] aeltere Auszuege fallen aus dem Fenster: %', r; END IF;
  RAISE NOTICE 'PASS [S1-S7] Start ab 56 Tagen, Fenster 168 Tage, vorlaeufig bis dahin, frueheste zaehlt nie';
END $$;

-- eigener Betrag hat Vorrang, 0 erlaubt, NULL = zurueck zur Schaetzung; CHECK nur Geld-Konto und >= 0
DO $$
DECLARE
  t DATE := CURRENT_DATE;
  v_a INT; v_p INT; r record; v_o jsonb; v_f jsonb; v_h record; v_h0 record; v_v record;
BEGIN
  SELECT * INTO v_h0 FROM finance.fn_household_everyday_month();
  INSERT INTO finance.accounts (name, account_type, currency, status, opening_balance_date) VALUES ('__t_src_b__', 'cash', 'EUR', 'active', NULL) RETURNING id INTO v_a;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 5000, t - 200, 'other');
  PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 5000, 'reconciliation_date', (t - 5)::text));
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_a, t - 94, t - 65, 5000, 5000, 'EUR', 5, 0, -900, 0),
         (v_a, t - 64, t - 35, 5000, 5000, 'EUR', 5, 0, -300, 0);

  -- Sammelphase in den Lesern: Vorschau rechnet mit 0, behaelt aber den Standard-Puffer; der Haushalt meldet das Konto
  v_o := finance.fn_account_outlook(v_a);
  IF v_o->>'everyday_source' IS DISTINCT FROM 'collecting' OR (v_o->>'everyday_per_day')::numeric <> 0
     OR (v_o->>'everyday_days')::int IS DISTINCT FROM 30 OR v_o->>'buffer_source' IS DISTINCT FROM 'default'
     OR (v_o->>'outflow_expected')::boolean IS DISTINCT FROM true OR (v_o->>'provisional')::boolean THEN
    RAISE EXCEPTION 'FAIL [R1] Vorschau in der Sammelphase: %', v_o; END IF;
  SELECT * INTO v_h FROM finance.fn_household_everyday_month();
  IF v_h.collecting_accounts - v_h0.collecting_accounts <> 1 OR v_h.accounts <> v_h0.accounts OR v_h.monthly_everyday <> v_h0.monthly_everyday THEN
    RAISE EXCEPTION 'FAIL [R2] Haushalt meldet das Sammel-Konto, rechnet es nicht: % / %', v_h0, v_h; END IF;
  SELECT * INTO v_v FROM finance.account_everyday_spending WHERE account_id = v_a;
  IF v_v.everyday_source IS DISTINCT FROM 'collecting' OR v_v.everyday_per_day IS NOT NULL OR v_v.everyday_per_month IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [R3] View: unbekannt, nicht 0: %', v_v; END IF;

  -- 400 im Monat festgelegt: genau 400, je Tag 13.14
  UPDATE finance.accounts SET everyday_monthly = 400 WHERE id = v_a;
  SELECT * INTO r FROM finance.fn_account_everyday_per_day(v_a);
  IF r.source IS DISTINCT FROM 'account' OR r.per_month <> -400 OR r.per_day <> -13.14 OR r.per_day_net <> -13.14
     OR r.spends IS DISTINCT FROM true OR r.provisional OR NOT r.has_history THEN
    RAISE EXCEPTION 'FAIL [V1] eigener Betrag 400: %', r; END IF;
  v_o := finance.fn_account_outlook(v_a);
  IF v_o->>'everyday_source' IS DISTINCT FROM 'account' OR (v_o->>'everyday_per_month')::numeric <> -400
     OR (v_o->'bridge'->>'everyday')::numeric <> round(-13.14 * (v_o->'bridge'->>'days')::int, 2) THEN
    RAISE EXCEPTION 'FAIL [V2] Vorschau rechnet mit dem eigenen Betrag: %', v_o; END IF;
  SELECT * INTO v_h FROM finance.fn_household_everyday_month();
  IF v_h.monthly_everyday - v_h0.monthly_everyday <> -400 OR v_h.fixed_accounts - v_h0.fixed_accounts <> 1
     OR v_h.accounts - v_h0.accounts <> 1 OR v_h.collecting_accounts <> v_h0.collecting_accounts OR v_h.provisional <> v_h0.provisional THEN
    RAISE EXCEPTION 'FAIL [V3] Haushalt mit eigenem Betrag: % / %', v_h0, v_h; END IF;
  -- Notreserve-Basis und Runway-Basis tragen die Herkunft weiter
  IF (finance.fn_liquidity_snapshot()->>'everyday_fixed_accounts')::int IS DISTINCT FROM v_h.fixed_accounts
     OR (finance.fn_emergency_reserve_status()->'basis'->>'everyday_fixed_accounts')::int IS DISTINCT FROM v_h.fixed_accounts
     OR (finance.fn_emergency_reserve_status()->'basis'->>'everyday_collecting_accounts')::int IS DISTINCT FROM v_h.collecting_accounts THEN
    RAISE EXCEPTION 'FAIL [V4] Herkunft in Snapshot und Notreserve-Basis'; END IF;

  -- Spar-Deckung: gilt auch ohne festen Konsum-Abgang (nur ein Uebertrag weg), Monatswert exakt
  v_f := finance.fn_account_funding(v_a);
  IF v_f->>'everyday' IS DISTINCT FROM 'account' OR (v_f->>'everyday_per_day')::numeric <> -13.14
     OR (finance.fn_funding_monthly_gap(v_f)->>'everyday')::numeric IS DISTINCT FROM 400 THEN
    RAISE EXCEPTION 'FAIL [V5] Spar-Deckung mit eigenem Betrag: % / %', v_f, finance.fn_funding_monthly_gap(v_f); END IF;

  -- 0 festgelegt: bekannt 0 -> kein Standard-Puffer
  PERFORM finance.fn_add_recurring_payment(v_a, -50, '__t_src_abo__', 1::smallint, 'month'::finance.schedule_unit, NULL::smallint, t + 5, t + 5, NULL, NULL, NULL);
  UPDATE finance.accounts SET everyday_monthly = 0 WHERE id = v_a;
  v_o := finance.fn_account_outlook(v_a);
  IF v_o->>'everyday_source' IS DISTINCT FROM 'account' OR v_o->>'buffer_source' IS DISTINCT FROM 'none' THEN
    RAISE EXCEPTION 'FAIL [V6] 0 festgelegt -> kein Standard-Puffer: %', v_o; END IF;

  -- zurueck: Sammelphase, Spar-Deckung unbekannt (neutral) statt falschem „gedeckt“
  UPDATE finance.accounts SET everyday_monthly = NULL WHERE id = v_a;
  v_f := finance.fn_account_funding(v_a);
  IF v_f->>'everyday' IS DISTINCT FROM 'unknown' OR v_f->>'state' IS DISTINCT FROM 'neutral' THEN
    RAISE EXCEPTION 'FAIL [V7] Sammelphase -> unknown/neutral: %', v_f; END IF;

  -- gemessen 0 in der Sammelphase: bekannt 0, kein Standard-Puffer, kein fehlender Alltag
  UPDATE finance.bank_statements SET unmatched_out = 0 WHERE account_id = v_a;
  v_o := finance.fn_account_outlook(v_a);
  v_f := finance.fn_account_funding(v_a);
  SELECT * INTO v_h FROM finance.fn_household_everyday_month();
  IF v_o->>'buffer_source' IS DISTINCT FROM 'none' OR v_f->>'everyday' IS DISTINCT FROM 'estimated'
     OR v_h.collecting_accounts <> v_h0.collecting_accounts THEN
    RAISE EXCEPTION 'FAIL [V8] gemessen 0: % / % / %', v_o->>'buffer_source', v_f->>'everyday', v_h; END IF;

  -- Backstops
  BEGIN
    UPDATE finance.accounts SET everyday_monthly = -1 WHERE id = v_a;
    RAISE EXCEPTION 'FAIL [C1] negativer Betrag angenommen';
  EXCEPTION WHEN check_violation THEN NULL; END;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_src_p2p__', 'p2p', 'EUR', 'active') RETURNING id INTO v_p;
  BEGIN
    UPDATE finance.accounts SET everyday_monthly = 10 WHERE id = v_p;
    RAISE EXCEPTION 'FAIL [C2] P2P-Konto mit Alltag angenommen';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS eigener Betrag vor Schaetzung in allen Lesern, 0 und zurueck, Backstops';
END $$;

-- Fenster kleiner als der Start: die Schaetzung startet trotzdem
DO $$
DECLARE t DATE := CURRENT_DATE; v_a INT; r record;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_src_win__', 'cash', 'EUR', 'active') RETURNING id INTO v_a;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  SELECT v_a, t - 29 - 30 * i, t - 30 * i, 100, 100, 'EUR', 5, 0, -300, 0 FROM generate_series(0, 3) i;
  UPDATE core.config SET value = '1' WHERE category = 'finance' AND key = 'everyday_window_months';
  SELECT * INTO r FROM finance.fn_account_everyday_per_day(v_a);
  IF r.source IS DISTINCT FROM 'estimate' OR r.per_day <> -10 THEN RAISE EXCEPTION 'FAIL [F1] Fenster 1, Start 2: %', r; END IF;
  UPDATE core.config SET value = '6' WHERE category = 'finance' AND key = 'everyday_window_months';
  RAISE NOTICE 'PASS Fenster unter dem Start haelt die Schaetzung nicht auf';
END $$;

-- Vorwarnung: Berater-Saetze nennen die Herkunft
DO $$
DECLARE
  t DATE := CURRENT_DATE;
  v_a INT; v_al jsonb; v_c jsonb;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__t_src_warn__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 100, t - 200, 'other');
  PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 100, 'reconciliation_date', (t - 5)::text));
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_a, t - 34, t - 5, 100, 100, 'EUR', 5, 0, -300, 0);
  SELECT a INTO v_al FROM jsonb_array_elements(finance.fn_advisor_review('finance')->'alerts') a WHERE a->>'metric_key' = 'account_coverage:' || v_a;
  IF v_al->'msg'->0->'params'->'everyday'->>'value' IS DISTINCT FROM 'finance.advisor.coverage_everyday_collecting' THEN
    RAISE EXCEPTION 'FAIL [W1] Sammelphase: Alltag fehlt noch: %', v_al; END IF;
  -- dasselbe im Bild, das der Nutzer zuerst sieht
  IF ((SELECT h->'picture' FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) h WHERE h->>'key' = 'account_coverage:' || v_a) @? '$.data.rows[*] ? (@.name.value == "finance.account_short.row_no_everyday")') IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [W1b] Bild sagt nicht, dass der Alltag fehlt: %', (SELECT h->'picture' FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) h WHERE h->>'key' = 'account_coverage:' || v_a); END IF;
  UPDATE finance.accounts SET everyday_monthly = 450 WHERE id = v_a;
  SELECT a INTO v_al FROM jsonb_array_elements(finance.fn_advisor_review('finance')->'alerts') a WHERE a->>'metric_key' = 'account_coverage:' || v_a;
  IF v_al->'msg'->0->'params'->'everyday'->>'value' IS DISTINCT FROM 'finance.advisor.coverage_everyday_account'
     OR v_al->'msg'->0->'params'->'everyday'->'params'->'per_day' IS DISTINCT FROM core.fn_ui_money(14.78, 'EUR')
     OR v_al->'msg' @? '$[*] ? (@.value == "finance.advisor.account_coverage_provisional")' THEN
    RAISE EXCEPTION 'FAIL [W2] eigener Betrag: %', v_al; END IF;
  IF ((SELECT h->'picture' FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) h WHERE h->>'key' = 'account_coverage:' || v_a) @? '$.data.rows[*] ? (@.name.value starts with "finance.account_short.row_no_")') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [W2b] Bild mit eigenem Betrag: %', (SELECT h->'picture' FROM jsonb_array_elements(finance.fn_advisor_hints('finance')) h WHERE h->>'key' = 'account_coverage:' || v_a); END IF;

  -- Notreserve-Kandidat sagt, ob der Alltag bekannt ist
  SELECT c INTO v_c FROM jsonb_array_elements(finance.fn_emergency_reserve_candidates()) c WHERE c->>'name' = '__t_src_warn__';
  IF (v_c->>'everyday_known')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [W3] everyday_known true: %', v_c; END IF;
  UPDATE finance.accounts SET everyday_monthly = NULL WHERE id = v_a;
  SELECT c INTO v_c FROM jsonb_array_elements(finance.fn_emergency_reserve_candidates()) c WHERE c->>'name' = '__t_src_warn__';
  IF (v_c->>'everyday_known')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [W4] everyday_known false: %', v_c; END IF;
  RAISE NOTICE 'PASS Berater nennt die Herkunft des Alltags';
END $$;

ROLLBACK;
