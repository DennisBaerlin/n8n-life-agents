-- tests/db/finance/test_fn_app_account_calendar.sql
-- finance.fn_app_account_calendar(p_account_id, p_ls, p_hh, p_person) — Kalender „Zahlungen je Konto“ der Mini-App.
--   1) Konto ohne Vorschau (source none): Start heute, Monate laufender + naechster (app_calendar_months = 2), je Tag Summe rein/raus ohne Cent,
--      Zahlungen des Tages mit Cent, nur Tage mit Zahlungen, heutiger Tag im laufenden Monat, keine Markierung.
--   2) Konto mit Auszug (outlook, nicht stale): Start Tag nach dem Auszug -> offene, ueberfaellige Zahlung an ihrem Tag;
--      Markierung nur bei verdict buffer mit state warn/alert und Tief-Tag im Fenster, dazu „Tiefster Stand am …“.
--   3) verdict goals / stale: keine Markierung, stale startet heute.
--   4) Fremdwaehrung: Betraege in Kontowaehrung.
--   p_ls wird hier von Hand gebaut: die Rechnung des Tiefsten Stands testet test_fn_account_low_state.
-- Alle Namen und Zahlen erfunden. Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  t date := current_date; v_a int; v_b int; v_u int; v jsonb; v_m jsonb; v_d jsonb; v_ls jsonb;
  v_m0 date := date_trunc('month', current_date)::date;
BEGIN
  UPDATE core.config SET value = '2' WHERE package = 'finance' AND category = 'finance' AND key = 'app_calendar_months';
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2) ON CONFLICT (code) DO NOTHING;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__cal_a__', 'cash', 'EUR', 'active') RETURNING id INTO v_a;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__cal_b__', 'cash', 'EUR', 'active') RETURNING id INTO v_b;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__cal_u__', 'cash', 'USD', 'active') RETURNING id INTO v_u;
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('__cal_a_to_b__', v_a, v_b, -212.35, 'month', t + 3, t + 3);
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('__cal_strom__', v_a, -47.25, 'month', t + 3, t + 3),
           ('__cal_usd__', v_u, -18.45, 'month', t + 2, t + 2);

  -- ===== 1) ohne Vorschau =====
  v_ls := jsonb_build_object('ok', true, 'source', 'none', 'state', 'neutral');
  v := finance.fn_app_account_calendar(v_a, v_ls, true, 'owner');
  IF v->'open' <> core.fn_ui_tpl('finance.app.accounts.cal_open') OR v->'back' <> core.fn_ui_tpl('finance.app.accounts.cal_back')
     OR v->'note' <> core.fn_ui_tpl('finance.app.accounts.cal_note') OR v->'hint' <> core.fn_ui_tpl('finance.app.accounts.cal_hint')
     OR v->'empty_day' <> core.fn_ui_tpl('finance.app.accounts.cal_empty_day')
     OR v->'prev' <> core.fn_ui_tpl('finance.app.accounts.cal_prev') OR v->'next' <> core.fn_ui_tpl('finance.app.accounts.cal_next')
     OR jsonb_typeof(v->'mark_text') <> 'null' THEN
    RAISE EXCEPTION 'FAIL [1a] Texte als Keys, ohne Markierung keine Legende, got %', v; END IF;
  IF jsonb_array_length(v->'months') <> 2 THEN RAISE EXCEPTION 'FAIL [1b] laufender + naechster Monat, got %', v->'months'; END IF;
  v_m := v->'months'->0;
  IF v_m->'month' <> core.fn_ui_month(v_m0, true) OR (v_m->>'offset')::int <> extract(isodow FROM v_m0)::int - 1
     OR (v_m->>'length')::int <> extract(day FROM (v_m0 + interval '1 month' - interval '1 day'))::int
     OR (v_m->>'today')::int <> extract(day FROM t)::int OR jsonb_typeof(v_m->'mark') <> 'null' THEN
    RAISE EXCEPTION 'FAIL [1c] Monatskopf: Name, Versatz Montag-basiert, Laenge, heute, keine Markierung, got %', v_m; END IF;
  IF jsonb_typeof(v->'months'->1->'today') <> 'null'
     OR v->'months'->1->'month' <> core.fn_ui_month((v_m0 + interval '1 month')::date, true) THEN
    RAISE EXCEPTION 'FAIL [1d] naechster Monat ohne heute, got %', v->'months'->1; END IF;
  -- Tag t+3: zwei Abgaenge, Summe -259,60 -> -260 ohne Cent; Zahlungen mit Cent
  SELECT d INTO v_d FROM jsonb_array_elements(v->'months') m, jsonb_array_elements(m->'days') d
   WHERE d->'date' = core.fn_ui_date(t + 3);
  IF v_d IS NULL OR (v_d->>'day')::int <> extract(day FROM t + 3)::int
     OR v_d->'out' <> core.fn_ui_num(-260, 0, true) OR jsonb_typeof(v_d->'in') <> 'null' THEN
    RAISE EXCEPTION 'FAIL [1e] Tagessumme raus ohne Cent, rein leer, got %', v_d; END IF;
  IF jsonb_array_length(v_d->'rows') <> 2
     OR NOT (v_d->'rows' @> jsonb_build_array(jsonb_build_object('label', '__cal_strom__', 'value', core.fn_ui_money(-47.25, 'EUR', true)))) THEN
    RAISE EXCEPTION 'FAIL [1f] Zahlungen des Tages mit Cent, got %', v_d->'rows'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v->'months') m, jsonb_array_elements(m->'days') d
              WHERE jsonb_array_length(d->'rows') = 0)
     OR (SELECT count(*) FROM jsonb_array_elements(v->'months') m, jsonb_array_elements(m->'days') d)
        <> (SELECT count(DISTINCT x->>'date') FROM jsonb_array_elements(finance.fn_app_payment_occurrences(
              v_a, t, (date_trunc('month', t) + interval '2 months - 1 day')::date, true, 'owner')->'rows') x) THEN
    RAISE EXCEPTION 'FAIL [1g] nur Tage mit Zahlungen, je Tag ein Eintrag, got %', v; END IF;
  -- Ziel-Konto: Eingang
  v := finance.fn_app_account_calendar(v_b, v_ls, true, 'owner');
  SELECT d INTO v_d FROM jsonb_array_elements(v->'months') m, jsonb_array_elements(m->'days') d
   WHERE d->'date' = core.fn_ui_date(t + 3);
  IF v_d->'in' <> core.fn_ui_num(212, 0, true) OR jsonb_typeof(v_d->'out') <> 'null' THEN
    RAISE EXCEPTION 'FAIL [1h] Ziel-Konto: Eingang +212, got %', v_d; END IF;
  RAISE NOTICE 'PASS [1] ohne Vorschau: Start heute, Tagessummen, Zahlungen mit Cent';

  -- ===== 2) mit Auszug: Start Tag nach dem Auszug, ueberfaellige Zahlung, Markierung =====
  UPDATE finance.accounts SET last_reconciled_at = t - 10, last_reconciled_balance = 1735 WHERE id = v_a;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('__cal_offen__', v_a, -36, 'month', t - 5, t - 5);
  v_ls := jsonb_build_object('ok', true, 'source', 'outlook', 'verdict', 'buffer', 'state', 'alert', 'low_date', t + 3);
  v := finance.fn_app_account_calendar(v_a, v_ls, true, 'owner');
  IF v->'months'->0->'month' <> core.fn_ui_month(date_trunc('month', t - 9)::date, true) THEN
    RAISE EXCEPTION 'FAIL [2a] erster Monat = Monat des Tags nach dem Auszug, got %', v->'months'->0->'month'; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v->'months') m, jsonb_array_elements(m->'days') d
                  WHERE d->'date' = core.fn_ui_date(t - 5) AND d->'out' = core.fn_ui_num(-36, 0, true)) THEN
    RAISE EXCEPTION 'FAIL [2b] offene, ueberfaellige Zahlung an ihrem Tag, got %', v; END IF;
  SELECT m INTO v_m FROM jsonb_array_elements(v->'months') m WHERE m->'month' = core.fn_ui_month(date_trunc('month', t + 3)::date, true);
  IF v_m->'mark' <> jsonb_build_object('day', extract(day FROM t + 3)::int, 'state', 'alert')
     OR v->'mark_text' <> core.fn_ui_tpl('finance.app.accounts.low_result', jsonb_build_object('date', core.fn_ui_date(t + 3))) THEN
    RAISE EXCEPTION 'FAIL [2c] Markierung am Tief-Tag und Legende, got %', v; END IF;
  IF (SELECT count(*) FROM jsonb_array_elements(v->'months') m WHERE jsonb_typeof(m->'mark') = 'object') <> 1 THEN
    RAISE EXCEPTION 'FAIL [2d] genau eine Markierung, got %', v; END IF;
  RAISE NOTICE 'PASS [2] mit Auszug: Start nach dem Auszug, Markierung buffer';

  -- ===== 3) goals / stale / ok: keine Markierung =====
  v := finance.fn_app_account_calendar(v_a, v_ls || '{"verdict": "goals", "on_date": null}'::jsonb, true, 'owner');
  IF jsonb_typeof(v->'mark_text') <> 'null'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v->'months') m WHERE jsonb_typeof(m->'mark') = 'object') THEN
    RAISE EXCEPTION 'FAIL [3a] verdict goals ohne Markierung, got %', v; END IF;
  v := finance.fn_app_account_calendar(v_a, v_ls || '{"state": "ok"}'::jsonb, true, 'owner');
  IF jsonb_typeof(v->'mark_text') <> 'null' THEN RAISE EXCEPTION 'FAIL [3b] state ok ohne Markierung, got %', v; END IF;
  v := finance.fn_app_account_calendar(v_a, v_ls || '{"verdict": "stale", "state": "warn"}'::jsonb, true, 'owner');
  IF jsonb_typeof(v->'mark_text') <> 'null' OR v->'months'->0->'month' <> core.fn_ui_month(v_m0, true)
     OR jsonb_array_length(v->'months') <> 2 THEN
    RAISE EXCEPTION 'FAIL [3c] stale: Start heute, keine Markierung, got %', v; END IF;
  RAISE NOTICE 'PASS [3] goals/ok/stale ohne Markierung';

  -- ===== 4) Fremdwaehrung =====
  v := finance.fn_app_account_calendar(v_u, jsonb_build_object('ok', true, 'source', 'none', 'state', 'neutral'), true, 'owner');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v->'months') m, jsonb_array_elements(m->'days') d
                  WHERE d->'date' = core.fn_ui_date(t + 2) AND d->'out' = core.fn_ui_num(-18, 0, true)
                    AND d->'rows' @> jsonb_build_array(jsonb_build_object('value', core.fn_ui_money(-18.45, 'USD', true)))) THEN
    RAISE EXCEPTION 'FAIL [4] Betraege in Kontowaehrung, got %', v; END IF;
  RAISE NOTICE 'PASS [4] Fremdwaehrung in Kontowaehrung';
END $$;
ROLLBACK;
