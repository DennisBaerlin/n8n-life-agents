-- tests/db/finance/test_fn_account_funding.sql
-- finance.fn_account_funding(acct) — Spar-Deckung eines Kontos: reicht das Geld fuer seine Dauerauftraege und Sparplaene?
--   Tagesreihe aus fn_account_projection (nur Dauerauftraege + Buchungen, keine Alltags-Hochrechnung), Schwelle =
--   Ziel-Geld des Kontos je Tag ([l]-[o]; ohne Ziel-Geld 0),
--   Auswertung ab heute ueber finance.funding_horizon_months (24). Ampel: alert = unter 0 innerhalb von
--   funding_alert_months (3), warn = innerhalb des Horizonts, ok sonst; fehlender Kurs -> neutral + fx_gap.
--   monthly_in/out je Kette ueber das massgebliche Glied (fn_recurring_effective), Kette zaehlt nicht doppelt.
-- Werte erfunden.
BEGIN;
DO $$
DECLARE
  t DATE := CURRENT_DATE;
  v_giro INT; v_kid INT; v_drain INT; v_warn INT; v_alert INT; v_feed INT; v_chain INT; v_rec INT; v_chf INT; v_loan INT;
  v_depot INT; v_spend INT; v_rp INT; v JSONB;
BEGIN
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('CHF', 2) ON CONFLICT (code) DO NOTHING;
  DELETE FROM finance.fx_rates WHERE quote_currency = 'CHF' OR base_currency = 'CHF';
  UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key IN ('funding_horizon_months', 'funding_alert_months');

  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_giro__', 'cash', 'EUR', 'active') RETURNING id INTO v_giro;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_kid__', 'cash', 'EUR', 'active') RETURNING id INTO v_kid;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_drain__', 'cash', 'EUR', 'active') RETURNING id INTO v_drain;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_warn__', 'p2p', 'EUR', 'active') RETURNING id INTO v_warn;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_alert__', 'cash', 'EUR', 'active') RETURNING id INTO v_alert;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_feed__', 'cash', 'EUR', 'active') RETURNING id INTO v_feed;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_chain__', 'cash', 'EUR', 'active') RETURNING id INTO v_chain;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_rec__', 'cash', 'EUR', 'active') RETURNING id INTO v_rec;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_chf__', 'cash', 'CHF', 'active') RETURNING id INTO v_chf;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_loan__', 'loan', 'EUR', 'active') RETURNING id INTO v_loan;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES
    (v_giro, 50000, t - 40, 'other'), (v_kid, 150, t - 40, 'other'), (v_drain, 3000, t - 40, 'other'),
    (v_warn, 10000, t - 40, 'other'), (v_alert, 100, t - 40, 'other'), (v_feed, 1500, t - 40, 'other'),
    (v_chain, 100000, t - 40, 'other');

  -- monatlich (dom NULL = Tag des Ankers): Zubringer vom Giro + externer Eingang (ohne Quellkonto) gegen den Sparplan
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, first_payment_date, valid_from) VALUES
    ('fu Zubringer Kind', v_giro, v_kid,   -150, 'month', t + 1, t + 1),
    ('fu Zuwendung Kind', v_kid,  NULL,      50, 'month', t + 1, t + 1),
    ('fu Sparplan Kind',  v_kid,  NULL,    -200, 'month', t + 2, t + 2),
    ('fu Zubringer Abbau', v_giro, v_drain, -200, 'month', t + 1, t + 1),
    ('fu Sparplan Abbau', v_drain, NULL,   -240, 'month', t + 2, t + 2),
    ('fu Abfluss warn',   v_warn,  NULL,  -2000, 'month', t + 3, t + 3),
    ('fu Abfluss alert',  v_alert, NULL,   -200, 'month', t + 10, t + 10),
    ('fu Sparplan feed',  v_feed,  NULL,  -1000, 'month', t + 2, t + 2),
    ('fu Zubringer feed', v_giro, v_feed, -1000, 'month', t + 20, t + 20),
    ('fu CHF',            v_giro, v_chf,   -100, 'month', t + 5, t + 5);
  -- die Abfluesse sind Sparplaene (sonst waeren die Konten Ausgabenkonten mit unbekannten Alltagsausgaben, Fall [k])
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
    VALUES ('__t_fu_depot__', 'stocks_depot', 'EUR', 'active', v_giro) RETURNING id INTO v_depot;
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id)
  SELECT r.name, v_depot, 'FU' || r.id, 'Welt ETF', r.id FROM finance.recurring_payments r
   WHERE r.name LIKE 'fu %' AND r.target_account_id IS NULL AND r.amount < 0;

  -- [a] Zufluss = Abfluss (Zubringer 150 + externer Eingang 50 gegen 200) -> ok, Tief = heute 150
  v := finance.fn_account_funding(v_kid);
  IF (v->>'state') <> 'ok' OR (v->>'monthly_in')::numeric <> 200 OR (v->>'monthly_out')::numeric <> -200
     OR (v->>'balance')::numeric <> 150 OR (v->>'min_projected')::numeric <> 150 OR (v->>'min_date')::date <> t
     OR jsonb_typeof(v->'runs_out_on') <> 'null' OR (v->>'fx_gap')::boolean THEN
    RAISE EXCEPTION 'FAIL [a] Zufluss = Abfluss, got %', v; END IF;
  RAISE NOTICE 'PASS [a] externer Eingang zaehlt, gedeckt';

  -- [b] gewollter Abbau 40/Monat bei 3000 -> ueber 24 Monate nie unter 0 -> ok, Tief = 3000 - 24*40
  v := finance.fn_account_funding(v_drain);
  IF (v->>'state') <> 'ok' OR (v->>'monthly_in')::numeric <> 200 OR (v->>'monthly_out')::numeric <> -240
     OR (v->>'min_projected')::numeric <> 2040 OR jsonb_typeof(v->'runs_out_on') <> 'null' THEN
    RAISE EXCEPTION 'FAIL [b] Abbau ohne Luecke, got %', v; END IF;
  RAISE NOTICE 'PASS [b] Abbau aus Guthaben ist ok';

  -- [c] 10000 bei -2000/Monat ab t+3: der 6. Abzug (t+3 + 5 Monate) geht unter 0 -> warn (p2p-Konto zaehlt)
  v := finance.fn_account_funding(v_warn);
  IF (v->>'state') <> 'warn' OR (v->>'runs_out_on')::date <> (t + 3 + interval '5 months')::date THEN
    RAISE EXCEPTION 'FAIL [c] warn reicht bis, got %', v; END IF;
  RAISE NOTICE 'PASS [c] warn mit Datum';

  -- [d] 100 bei -200 ab t+10 -> unter 0 in 10 Tagen -> alert
  v := finance.fn_account_funding(v_alert);
  IF (v->>'state') <> 'alert' OR (v->>'runs_out_on')::date <> t + 10 THEN RAISE EXCEPTION 'FAIL [d] alert, got %', v; END IF;
  RAISE NOTICE 'PASS [d] alert';

  -- [e] Zubringer kommt nach der Abbuchung (t+20 nach t+2): erster Monat lebt vom Guthaben -> Tief 500 am t+2, ok
  v := finance.fn_account_funding(v_feed);
  IF (v->>'state') <> 'ok' OR (v->>'min_projected')::numeric <> 500 OR (v->>'min_date')::date <> t + 2 THEN
    RAISE EXCEPTION 'FAIL [e] Erster-Monat-Effekt, got %', v; END IF;
  RAISE NOTICE 'PASS [e] spaeter Zubringer -> Tiefpunkt im ersten Monat';

  -- [f] Kette (Split): laufendes Glied -100 bis t+15, Nachfolger -150 ab t+15 -> monthly_out = -100 (nicht -250)
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from, valid_to)
    VALUES ('fu Kette alt', v_chain, -100, 'month', t - 30, t - 30, t + 15) RETURNING id INTO v_rp;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from, predecessor_id)
    VALUES ('fu Kette neu', v_chain, -150, 'month', t - 30, t + 15, v_rp) RETURNING id INTO v_rp;
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id)
    VALUES ('fu Kette', v_depot, 'FUK1', 'Welt ETF', v_rp);
  v := finance.fn_account_funding(v_chain);
  IF (v->>'monthly_out')::numeric <> -100 OR (v->>'monthly_in')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [f] Kette doppelt gezaehlt, got %', v; END IF;
  -- erst kuenftig startende Kette: das erste kommende Glied zaehlt
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from, valid_to)
    VALUES ('fu Zukunft alt', v_chain, -10, 'month', t + 40, t + 40, t + 100) RETURNING id INTO v_rp;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from, predecessor_id)
    VALUES ('fu Zukunft neu', v_chain, -20, 'month', t + 40, t + 100, v_rp) RETURNING id INTO v_rp;
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id)
    VALUES ('fu Zukunft', v_depot, 'FUK2', 'Welt ETF', v_rp);
  v := finance.fn_account_funding(v_chain);
  IF (v->>'monthly_out')::numeric <> -110 THEN RAISE EXCEPTION 'FAIL [f2] kommende Kette = erstes Glied, got %', v; END IF;
  RAISE NOTICE 'PASS [f] Ketten: massgebliches Glied, nicht doppelt';

  -- [g] Abgleich vor 21 Tagen (Stand 1000), danach ein Tief unter 0 vor heute -> zaehlt nicht, ok
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_rec, 1000, t - 40, 'other');
  PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_rec, 'confirmed_balance', 1000,
                                                          'reconciliation_date', (t - 21)::text));
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_rec, -1100, t - 10, 'other'),
                                                                                         (v_rec, 1200, t - 5, 'other');
  v := finance.fn_account_funding(v_rec);
  IF (v->>'state') <> 'ok' OR (v->>'min_projected')::numeric <> 1100 OR jsonb_typeof(v->'runs_out_on') <> 'null' THEN
    RAISE EXCEPTION 'FAIL [g] Tief vor heute zaehlt nicht, got %', v; END IF;
  RAISE NOTICE 'PASS [g] Auswertung erst ab heute';

  -- [h] Ziel in CHF ohne Kurs -> neutral + fx_gap
  v := finance.fn_account_funding(v_chf);
  IF (v->>'state') <> 'neutral' OR NOT (v->>'fx_gap')::boolean THEN RAISE EXCEPTION 'FAIL [h] fx, got %', v; END IF;
  RAISE NOTICE 'PASS [h] ohne Kurs neutral';

  -- [i] Config: Horizont 2 Monate -> warn-Konto (leer nach ~5 Monaten) ist ok; alert-Fenster wird auf den Horizont gedeckelt
  UPDATE core.config SET value = '2' WHERE category = 'finance' AND key = 'funding_horizon_months';
  UPDATE core.config SET value = '12' WHERE category = 'finance' AND key = 'funding_alert_months';
  v := finance.fn_account_funding(v_warn);
  IF (v->>'state') <> 'ok' THEN RAISE EXCEPTION 'FAIL [i] Horizont 2 Monate, got %', v; END IF;
  v := finance.fn_account_funding(v_alert);
  IF (v->>'state') <> 'alert' THEN RAISE EXCEPTION 'FAIL [i2] alert im gedeckelten Fenster, got %', v; END IF;
  -- probe: nur das (gedeckelte) alert-Fenster = 2 Monate
  v := finance.fn_account_funding(v_warn, true);
  IF (v->>'horizon_end')::date <> (t + interval '2 months')::date THEN RAISE EXCEPTION 'FAIL [i3] p_alert_only, got %', v; END IF;
  UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key IN ('funding_horizon_months', 'funding_alert_months');
  RAISE NOTICE 'PASS [i] Config + probe-Fenster';

  -- [k] Ausgabenkonto (Miete ohne Ziel, kein Sparplan): ohne Auszug Alltagsausgaben unbekannt -> neutral statt „gedeckt";
  --     mit genug Auszuegen netto (-800 raus, +200 rein auf 60 Tage = -10 je Tag) eingerechnet
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_spend__', 'cash', 'EUR', 'active') RETURNING id INTO v_spend;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_spend, 30000, t - 100, 'other');
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('fu Miete', v_spend, -500, 'month', t + 4, t + 4);
  v := finance.fn_account_funding(v_spend);
  IF (v->>'state') <> 'neutral' OR (v->>'everyday') <> 'unknown' OR (v->>'fx_gap')::boolean THEN
    RAISE EXCEPTION 'FAIL [k] Ausgabenkonto ohne Auszug -> neutral/unknown, got %', v; END IF;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in, prev_last_reconciled_at)
  VALUES (v_spend, t - 124, t - 95, 30000, 30000, 'EUR', 5, 0, 0, 0, NULL),
         (v_spend, t - 94, t - 35, 30600, 30000, 'EUR', 5, 0, -800, 200, NULL);
  v := finance.fn_account_funding(v_spend);
  IF (v->>'state') <> 'ok' OR (v->>'everyday') <> 'estimated' OR (v->>'everyday_per_day')::numeric <> -10 THEN
    RAISE EXCEPTION 'FAIL [k2] Ausgabenkonto mit Auszug -> netto -10 je Tag eingerechnet, got %', v; END IF;
  -- Sammelphase: ohne Alltag gedeckt -> neutral; schon ohne Alltag zu knapp -> Warnung bleibt, auch in der Konten-Ampel
  DELETE FROM finance.bank_statements WHERE account_id = v_spend AND period_end = t - 95;
  v := finance.fn_account_funding(v_spend);
  IF (v->>'state') <> 'neutral' OR (v->>'everyday') <> 'unknown' THEN RAISE EXCEPTION 'FAIL [k3] Sammelphase gedeckt -> neutral, got %', v; END IF;
  UPDATE finance.recurring_payments SET amount = -29000 WHERE account_id = v_spend;
  v := finance.fn_account_funding(v_spend);
  IF (v->>'state') <> 'alert' OR (v->>'everyday') <> 'unknown' THEN RAISE EXCEPTION 'FAIL [k4] Sammelphase, Geld reicht nicht -> alert, got %', v; END IF;
  DELETE FROM finance.bank_statements WHERE account_id = v_spend;
  v := finance.fn_account_funding(v_spend);
  IF (v->>'state') <> 'neutral' THEN RAISE EXCEPTION 'FAIL [k5] ohne Auszug bleibt neutral, got %', v; END IF;
  -- Sammelphase, bisher ging nur eine Sonderausgabe ab: der Alltag ist nicht „bekannt 0“ -> kein falsches „gedeckt“
  UPDATE finance.recurring_payments SET amount = -500 WHERE account_id = v_spend;
  WITH b AS (INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                                  line_count, matched_count, unmatched_out, unmatched_in, oneoff_out, oneoff_threshold, expense_threshold)
             VALUES (v_spend, t - 34, t - 5, 30000, 29200, 'EUR', 5, 0, -800, 0, -800, 250, 100) RETURNING id)
  INSERT INTO finance.statement_expenses (statement_id, expense_date, payee, amount, is_oneoff)
  SELECT b.id, t - 20, 'Moebelhaus', -800, true FROM b;
  v := finance.fn_account_funding(v_spend);
  IF (SELECT e.spends FROM finance.fn_account_everyday_per_day(v_spend) e) IS DISTINCT FROM false
     OR (v->>'state') <> 'neutral' OR (v->>'everyday') <> 'unknown' THEN
    RAISE EXCEPTION 'FAIL [k6] nur Sonderausgaben in der Sammelphase -> neutral, got %', v; END IF;
  -- der frueheste Auszug zaehlt nicht mehr, sobald ein gezaehlter da ist: dort ging nichts ab -> bekannt 0
  UPDATE finance.bank_statements SET period_start = t - 64, period_end = t - 35 WHERE account_id = v_spend;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_spend, t - 34, t - 5, 29200, 29200, 'EUR', 1, 1, 0, 0);
  v := finance.fn_account_funding(v_spend);
  IF (v->>'state') <> 'ok' OR (v->>'everyday') <> 'estimated' THEN RAISE EXCEPTION 'FAIL [k7] gezaehlter Auszug ohne Abgang -> bekannt 0, got %', v; END IF;
  RAISE NOTICE 'PASS [k] Alltagsausgaben: unbekannt -> neutral, mit Auszug netto eingerechnet, Warnung bleibt in der Sammelphase';

  -- ===== Schwelle = Ziel-Geld des Kontos (Ziel-Geld ist nicht frei), je Tag =====
  -- [l] 10000 Saldo, 6000 fuer ein Ziel zurueckgelegt, Sparplan -1000/Monat ab t+3 (nicht ziel-verknuepft): frei 4000 ->
  --     der 5. Abzug (t+3 + 4 Monate) geht unter das Ziel-Geld -> warn; frueher (Schwelle 0) erst der 11.
  DECLARE v_res INT; v_g INT; v_pot INT; v_over INT; BEGIN
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_res__', 'p2p', 'EUR', 'active') RETURNING id INTO v_res;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_res, 10000, t - 40, 'other');
    INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('fu Ziel res', 6000, t + 300) RETURNING id INTO v_g;
    INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_g, v_res, 6000, 'manual');
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
      VALUES ('fu Plan res', v_res, -1000, 'month', t + 3, t + 3) RETURNING id INTO v_rp;
    INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id) VALUES ('fu Plan res', v_depot, 'FUR1', 'Welt ETF', v_rp);
    v := finance.fn_account_funding(v_res);
    IF (v->>'state') <> 'warn' OR (v->>'runs_out_on')::date <> (t + 3 + interval '4 months')::date
       OR (v->>'reserved')::numeric <> 6000 OR (v->>'balance')::numeric <> 10000 THEN
      RAISE EXCEPTION 'FAIL [l] Ziel-Geld als Schwelle, got %', v; END IF;
    -- min_free = tiefster Stand minus Schwelle (am Horizont-Ende: 10000 - n*1000 - 6000)
    IF (v->>'min_free')::numeric <> (v->>'min_projected')::numeric - 6000 THEN
      RAISE EXCEPTION 'FAIL [l2] min_free = min_projected - Ziel-Geld, got %', v; END IF;
    RAISE NOTICE 'PASS [l] Ziel-Geld ist nicht frei: reicht bis ~4 Monate statt ~10';

    -- [m] ein ziel-verknuepfter Sparplan verbraucht sein EIGENES Ziel-Geld (3000 reserviert, 100/Monat ueber 24 Monate)
    --     -> die Schwelle sinkt mit jeder Ausfuehrung, nie unter das Ziel-Geld -> ok
    UPDATE finance.savings_plans SET savings_goal_id = v_g WHERE recurring_payment_id = v_rp;
    UPDATE finance.recurring_payments SET amount = -100 WHERE id = v_rp;
    DELETE FROM finance.savings_goal_reserve_entries WHERE savings_goal_id = v_g;
    INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_g, v_res, 10000, 'manual');
    v := finance.fn_account_funding(v_res);
    IF (v->>'state') <> 'ok' OR jsonb_typeof(v->'runs_out_on') <> 'null' THEN
      RAISE EXCEPTION 'FAIL [m] Ziel-Sparplan aus Ziel-Geld ist gedeckt, got %', v; END IF;
    RAISE NOTICE 'PASS [m] Ziel-Sparplan verbraucht eigenes Ziel-Geld -> ok';

    -- [n] eine Ziel-Rate hinein zaehlt nicht als frei: Topf 1000 frei, +200 Ziel-Rate am t+1, -250 Sparplan am t+2
    --     -> frei sinkt 250 je Monat -> der 5. Abzug (t+2 + 4 Monate) unterschreitet; als frei gezaehlt erst nach 20 Monaten
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_pot__', 'p2p', 'EUR', 'active') RETURNING id INTO v_pot;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_pot, 1000, t - 40, 'other');
    INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, first_payment_date, valid_from)
      VALUES ('fu Ziel-Rate', v_giro, v_pot, -200, 'month', t + 1, t + 1) RETURNING id INTO v_rp;
    INSERT INTO finance.savings_goals (name, target_amount, target_date, recurring_payment_id) VALUES ('fu Ziel Rate', 9000, t + 900, v_rp);
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
      VALUES ('fu Plan pot', v_pot, -250, 'month', t + 2, t + 2) RETURNING id INTO v_rp;
    INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id) VALUES ('fu Plan pot', v_depot, 'FUP1', 'Welt ETF', v_rp);
    v := finance.fn_account_funding(v_pot);
    IF (v->>'state') <> 'warn' OR (v->>'runs_out_on')::date <> (t + 2 + interval '4 months')::date THEN
      RAISE EXCEPTION 'FAIL [n] Ziel-Rate hinein ist nicht frei, got %', v; END IF;
    RAISE NOTICE 'PASS [n] Ziel-Rate hinein zaehlt nicht als frei';

    -- [n2] timing_fixable zaehlt nur freie Eingaenge: Stand 100, einmal -550 am t+2, danach monatlich am t+20 +100 frei
    --      und +400 Ziel-Rate. Die Ziel-Rate hebt Stand und Schwelle gleich, vorgezogen behebt sie die Luecke nicht:
    --      frei am t+2 = -450, mit dem freien Eingang -350 -> nicht behebbar.
    DECLARE v_dip INT; BEGIN
      INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_dip__', 'cash', 'EUR', 'active') RETURNING id INTO v_dip;
      INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_dip, 100, t - 40, 'other');
      INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, first_payment_date, valid_from)
        VALUES ('fu dip frei', v_giro, v_dip, -100, 'month', t + 20, t + 20);
      INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, first_payment_date, valid_from)
        VALUES ('fu dip Ziel-Rate', v_giro, v_dip, -400, 'month', t + 20, t + 20) RETURNING id INTO v_rp;
      INSERT INTO finance.savings_goals (name, target_amount, target_date, recurring_payment_id) VALUES ('fu Ziel dip', 20000, t + 1500, v_rp);
      INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from, valid_to)
        VALUES ('fu Plan dip', v_dip, -550, 'month', t + 2, t + 2, t + 10) RETURNING id INTO v_rp;
      INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id) VALUES ('fu Plan dip', v_depot, 'FUD1', 'Welt ETF', v_rp);
      v := finance.fn_account_funding(v_dip);
      IF (v->>'runs_out_on')::date IS DISTINCT FROM t + 2 OR (v->>'min_free')::numeric IS DISTINCT FROM -450
         OR (v->>'timing_fixable')::boolean IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'FAIL [n2] Ziel-Rate ist kein vorziehbarer freier Eingang, got %', v; END IF;
      RAISE NOTICE 'PASS [n2] timing_fixable ohne Ziel-Raten';
    END;

    -- [o] schon heute mehr verplant als vorhanden (800 fuer Ziele auf 500), keine Abfluesse -> ok (die Luecke traegt die
    --     Pille „mehr verplant“ am Stand, kein Dauer-alert mit taeglich neuem Datum)
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_over__', 'cash', 'EUR', 'active') RETURNING id INTO v_over;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_over, 500, t - 40, 'other');
    INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_g, v_over, 800, 'manual');
    v := finance.fn_account_funding(v_over);
    IF (v->>'state') <> 'ok' OR jsonb_typeof(v->'runs_out_on') <> 'null' OR (v->>'reserved')::numeric <> 500 THEN
      RAISE EXCEPTION 'FAIL [o] Ueber-Zuordnung ohne Abfluss -> ok, Schwelle auf den Saldo gedeckelt, got %', v; END IF;
    RAISE NOTICE 'PASS [o] Ueber-Zuordnung: kein Dauer-alert';
  END;

  -- [j] Kreditkonto / unbekannt -> ok:false
  IF (finance.fn_account_funding(v_loan)->>'ok')::boolean OR (finance.fn_account_funding(-1)->>'ok')::boolean THEN
    RAISE EXCEPTION 'FAIL [j] Kreditkonto/unbekannt'; END IF;
  RAISE NOTICE 'PASS [j] Kredit/unbekannt -> ok:false';
END $$;

-- [m] Konto schon heute im Minus (Saldo -50, Abo -20 monatlich): reicht nur bis heute, nicht bis morgen
DO $$
DECLARE t DATE := CURRENT_DATE; v_acc INT; v JSONB;
BEGIN
  UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key IN ('funding_horizon_months', 'funding_alert_months');
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fu_minus__', 'cash', 'EUR', 'active') RETURNING id INTO v_acc;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_acc, -50, t - 3, 'other');
  -- ein Kontoauszug ohne Alltagsausgaben macht den Alltag bekannt (sonst bleibt die Lage neutral)
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in, prev_last_reconciled_at)
  VALUES (v_acc, t - 34, t - 5, 0, 0, 'EUR', 1, 1, 0, 0, NULL);
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('__t_fu_minus_abo__', v_acc, -20, 'month', t + 5, t + 5);
  v := finance.fn_account_funding(v_acc);
  IF (v->>'runs_out_on')::date IS DISTINCT FROM t OR v->>'state' IS DISTINCT FROM 'alert' THEN
    RAISE EXCEPTION 'FAIL [m] heute im Minus -> runs_out_on heute, alert, got %', v; END IF;
  RAISE NOTICE 'PASS [m] heute im Minus';
END $$;

-- [p] Ziel-Geld Tag fuer Tag: ein Kauf verbraucht auch Geld aus frueheren Raten desselben Ziels, nie mehr als da ist
DO $$
DECLARE
  m DATE := (date_trunc('month', CURRENT_DATE) + interval '1 month')::date;   -- alle Termine ab dem naechsten Monat
  v_giro INT; v_dep INT; v_acc INT; v_g INT; v_g2 INT; v_rp INT; v JSONB; k TEXT;
BEGIN
  UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key IN ('funding_horizon_months', 'funding_alert_months');
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fd_giro__', 'cash', 'EUR', 'active') RETURNING id INTO v_giro;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('__t_fd_depot__', 'stocks_depot', 'EUR', 'active', v_giro) RETURNING id INTO v_dep;
  FOREACH k IN ARRAY ARRAY['p1', 'p2', 'p3', 'p4'] LOOP
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fd_' || k, 'cash', 'EUR', 'active') RETURNING id INTO v_acc;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_acc, CASE k WHEN 'p1' THEN 100 WHEN 'p4' THEN 300 ELSE 200 END, CURRENT_DATE - 40, 'other');
    INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('fd Ziel ' || k, 50000, CURRENT_DATE + 3000) RETURNING id INTO v_g;
    INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('fd anderes ' || k, 50000, CURRENT_DATE + 3000) RETURNING id INTO v_g2;
    -- Rate 120 ins Konto: p1/p3 am 3. (vor dem Kauf), p2 am 18. (nach dem Kauf)
    INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
      VALUES ('fd Rate ' || k, v_giro, v_acc, -120, 'month', CASE k WHEN 'p2' THEN 18 ELSE 3 END, m, m) RETURNING id INTO v_rp;
    UPDATE finance.savings_goals SET recurring_payment_id = v_rp WHERE id = CASE k WHEN 'p3' THEN v_g2 ELSE v_g END;   -- p3: die Rate gehoert einem anderen Ziel
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
      VALUES ('fd Plan ' || k, v_acc, -120, 'month', CASE k WHEN 'p2' THEN 3 ELSE 18 END, m, m) RETURNING id INTO v_rp;
    INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id, savings_goal_id) VALUES ('fd Plan ' || k, v_dep, 'FD' || k, 'Welt ETF', v_rp, v_g);
    IF k = 'p2' THEN   -- freies Geld: 100 weg am 20., 100 zurueck am 28.
      INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
        VALUES ('fd ab', v_acc, v_giro, -100, 'month', 20, m, m), ('fd zu', v_giro, v_acc, -100, 'month', 28, m, m);
    END IF;
    IF k = 'p4' THEN   -- 400 zugeordnet auf 300 (schon heute zu viel): davon wird nichts zur Luecke der Zukunft
      INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_g2, v_acc, 400, 'manual');
    END IF;
    v := finance.fn_account_funding(v_acc);
    IF k IN ('p1', 'p4') AND (v->>'state' IS DISTINCT FROM 'ok' OR v->>'runs_out_on' IS NOT NULL
                              OR (v->>'min_free')::numeric IS DISTINCT FROM (CASE k WHEN 'p1' THEN 100 ELSE 0 END)::numeric) THEN
      RAISE EXCEPTION 'FAIL [%] der Kauf nimmt das Geld der Rate davor: %', k, v; END IF;
    -- p2: der Kauf vor der Rate nimmt 120 freies Geld, die Rate danach ist wieder Ziel-Geld -> am 20. fehlen 20
    IF k = 'p2' AND ((v->>'runs_out_on')::date IS DISTINCT FROM m + 19 OR (v->>'min_free')::numeric IS DISTINCT FROM -20) THEN
      RAISE EXCEPTION 'FAIL [p2] Kauf vor der Rate, 20 fehlen am 20.: %', v; END IF;
    -- p3: die Rate gehoert einem anderen Ziel -> der Kauf darf sie nicht nehmen: 200 - 2 x 120 < 0 im zweiten Monat
    IF k = 'p3' AND (v->>'runs_out_on')::date IS DISTINCT FROM (m + interval '1 month 17 days')::date THEN
      RAISE EXCEPTION 'FAIL [p3] Rate eines anderen Ziels bleibt dort: %', v; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [p1-p4] Ziel-Geld Tag fuer Tag';
END $$;

-- [q] Konto schon heute mehr verplant als vorhanden: was fehlt, war altes Ziel-Geld. Es verdeckt nie, was spaetere Raten bringen,
--     und wird auch nicht selbst zur Luecke, solange ein anderes Ziel seinen alten Anteil noch haelt
DO $$
DECLARE
  m DATE := (date_trunc('month', CURRENT_DATE) + interval '1 month')::date;
  v_giro INT; v_dep INT; v_acc INT; v_g INT; v_g2 INT; v_rp INT; v JSONB; k TEXT;
BEGIN
  UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key IN ('funding_horizon_months', 'funding_alert_months');
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fq_giro__', 'cash', 'EUR', 'active') RETURNING id INTO v_giro;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('__t_fq_depot__', 'stocks_depot', 'EUR', 'active', v_giro) RETURNING id INTO v_dep;
  FOREACH k IN ARRAY ARRAY['q1', 'q2'] LOOP
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_fq_' || k, 'cash', 'EUR', 'active') RETURNING id INTO v_acc;
    INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('fq Auto ' || k, 50000, CURRENT_DATE + 3000) RETURNING id INTO v_g;
    INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('fq Reise ' || k, 50000, CURRENT_DATE + 3000) RETURNING id INTO v_g2;
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, valid_to)
      VALUES ('fq Plan ' || k, v_acc, -100, 'month', 3, m, m, CASE k WHEN 'q2' THEN (m + interval '5 months')::date END) RETURNING id INTO v_rp;
    INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id, savings_goal_id) VALUES ('fq Plan ' || k, v_dep, 'FQ' || k, 'Welt ETF', v_rp, v_g);
    IF k = 'q1' THEN
      -- 800 fuer das Auto auf einem leeren Konto. Je Monat: 100 frei am 1., Auto kauft fuer 100 am 3., 100 fuer die Reise am 5., 50 weg am 20.
      INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_g, v_acc, 800, 'manual');
      INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
        VALUES ('fq zu', v_giro, v_acc, -100, 'month', 1, m, m), ('fq ab', v_acc, v_giro, -50, 'month', 20, m, m);
      INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
        VALUES ('fq Rate', v_giro, v_acc, -100, 'month', 5, m, m) RETURNING id INTO v_rp;
      UPDATE finance.savings_goals SET recurring_payment_id = v_rp WHERE id = v_g2;
    ELSE   -- 500 da, 500 fuer das Auto und 300 fuer die Reise; das Auto verbraucht die 500 in fuenf Kaeufen
      INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_acc, 500, CURRENT_DATE - 40, 'other');
      INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_g, v_acc, 500, 'manual'), (v_g2, v_acc, 300, 'manual');
    END IF;
    v := finance.fn_account_funding(v_acc);
    -- q1: nach dem ersten Monat liegen 50 da, 100 gehoeren der Reise
    IF k = 'q1' AND (v->>'state' IS DISTINCT FROM 'alert' OR (v->>'runs_out_on')::date IS DISTINCT FROM m + 19) THEN
      RAISE EXCEPTION 'FAIL [q1] die Raten der Reise bleiben Ziel-Geld: %', v; END IF;
    IF k = 'q2' AND (v->>'state' IS DISTINCT FROM 'ok' OR (v->>'min_free')::numeric IS DISTINCT FROM 0) THEN
      RAISE EXCEPTION 'FAIL [q2] die Ueber-Zuordnung wird keine Luecke der Zukunft: %', v; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [q1-q2] schon ueberplantes Konto';
END $$;

ROLLBACK;
