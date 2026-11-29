-- tests/db/finance/test_fn_goal_progress_pct.sql
-- finance.fn_goal_progress_pct(goal_id) — Fuellstand eines Sparziel-Balkens (0..100, eine Stelle) und die
-- Gleichheit Liste ↔ Uebersicht (fn_app_screen_goals rechnet den Balken inline; der Vergleich entfaellt, sobald sie diese
-- Funktion nutzt).
--   1) Ziel mit Zielbetrag, erreicht (100), 0 %, Instandhaltung ohne Zielbetrag (NULL), nicht messbar (NULL), Notreserve
--      (aus fn_emergency_reserve_status).
--   2) Je Ziel der Uebersicht: progress.pct und Betrag der Sparziel-Liste == Uebersicht (gleicher Name).
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
\ir ../../util/util_app_household.sql
DO $$
DECLARE
  v_owner text := (SELECT id FROM pg_temp.app_fx WHERE key = 'p_owner');
  v_zero int; v_free int; v_rp int; v_nopot int; v_es jsonb; lst jsonb; app jsonb; it jsonb; v_row jsonb; v_n int := 0;
BEGIN
  INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('Neues Sofa', 1800, current_date + 400)
    RETURNING id INTO v_zero;
  -- ohne Zielbetrag geht nur eine Instandhaltungs-Ruecklage (finance_savings_goals_shape); die Fixture hat eine
  v_free := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_maint');

  IF finance.fn_goal_progress_pct(v_zero) IS DISTINCT FROM 0.0 THEN
    RAISE EXCEPTION 'FAIL [1] 0 %%: %', finance.fn_goal_progress_pct(v_zero); END IF;
  IF finance.fn_goal_progress_pct(v_free) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [1] ohne Zielbetrag: %', finance.fn_goal_progress_pct(v_free); END IF;
  IF finance.fn_goal_progress_pct((SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_vacation')) IS DISTINCT FROM 100 THEN
    RAISE EXCEPTION 'FAIL [1] erreicht: %', finance.fn_goal_progress_pct((SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_vacation')); END IF;
  v_es := finance.fn_emergency_reserve_status();
  IF finance.fn_goal_progress_pct((v_es->>'goal_id')::int) IS DISTINCT FROM
     (CASE WHEN v_es->>'state' = 'ok' THEN 100
           ELSE round(LEAST(100 * (v_es->>'covered_eur')::numeric / (v_es->>'target_eur')::numeric, 100), 1) END) THEN
    RAISE EXCEPTION 'FAIL [1] Notreserve: % (Status %)', finance.fn_goal_progress_pct((v_es->>'goal_id')::int), v_es; END IF;
  IF finance.fn_goal_progress_pct(-1) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1] unbekanntes Ziel'; END IF;
  -- Rate ohne Topf (target_account_id leer): Fortschritt nicht messbar -> kein Balken (die Uebersicht zeigt dann keinen)
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
  VALUES ('Rate ohne Topf', (SELECT id FROM finance.accounts WHERE name = 'Gemeinschaftskonto'), -50, 'month', 1, current_date + 5, current_date - 30)
    RETURNING id INTO v_rp;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, recurring_payment_id) VALUES ('Ohne Topf', 5000, current_date + 500, v_rp)
    RETURNING id INTO v_nopot;
  IF (SELECT progress_percent FROM finance.savings_goal_progress WHERE id = v_nopot) IS NULL
     AND finance.fn_goal_progress_pct(v_nopot) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [1] nicht messbar, trotzdem Balken: %', finance.fn_goal_progress_pct(v_nopot); END IF;
  RAISE NOTICE 'PASS [1] Fuellstand';

  lst := finance.fn_list_card_goals(jsonb_build_object('person_id', v_owner));
  app := finance.fn_app_screen_goals(jsonb_build_object('person_id', v_owner));
  FOR it IN SELECT i FROM jsonb_array_elements(app->'sections') s, jsonb_array_elements(s->'items') i
             WHERE i->>'label' IN (SELECT name FROM finance.savings_goals WHERE status = 'active') LOOP
    SELECT x INTO v_row FROM jsonb_array_elements(lst->'card'->'groups') g, jsonb_array_elements(g->'rows') x
     WHERE x->>'name' = it->>'label';
    IF v_row IS NULL THEN RAISE EXCEPTION 'FAIL [2] % fehlt in der Liste', it->>'label'; END IF;
    IF (v_row->'progress'->>'pct')::numeric IS DISTINCT FROM (it->'progress'->>'pct')::numeric THEN
      RAISE EXCEPTION 'FAIL [2] % Balken Liste % / Uebersicht %', it->>'label', v_row->'progress', it->'progress'; END IF;
    IF (v_row->'value'->>'value')::numeric IS DISTINCT FROM (it->'value'->>'value')::numeric THEN
      RAISE EXCEPTION 'FAIL [2] % Betrag Liste % / Uebersicht %', it->>'label', v_row->'value', it->'value'; END IF;
    v_n := v_n + 1;
  END LOOP;
  -- Fixture + Testziele: erreicht, 0 %, Notreserve, Kinder-Ziele, ein Ziel mit Kursluecke; zu wenige Treffer = Test kaputt
  IF v_n < 6 THEN RAISE EXCEPTION 'FAIL [2] nur % Ziele verglichen', v_n; END IF;
  RAISE NOTICE 'PASS [2] Liste == Uebersicht (% Ziele)', v_n;
END $$;
ROLLBACK;
