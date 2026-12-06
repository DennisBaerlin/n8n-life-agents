-- tests/db/finance/test_fn_app_networth_history.sql
-- finance.fn_app_networth_history(p_pid, p_hh, p_total, p_gap) — Zeile des Abschnitts „Verlauf“ der Mini-App-Startseite.
--   1) Haushalts-Sicht: Tagesstaende ohne Kinder und ohne Zeilen entfernter Personen, Haushalts-Zeilen (NULL) zaehlen;
--      Veraenderung = Live-Wert - erster Punkt; Punkte x nach Datum, y zwischen Tief und Hoch inkl. Live-Wert;
--      der heutige Tagesstand ist kein eigener Punkt (der Live-Wert ersetzt ihn).
--   2) Kind (p_hh false) sieht nur eigene Zeilen.
--   3) Rundung je bucket wie der Kopf: Tagesstand = Live-Wert -> Veraenderung exakt 0, alle y = 50.
--   4) Kurs-Luecke: Tage mit Luecke sind keine Punkte; Luecke im Kopf (p_gap) -> NULL.
--   5) Zu kurz (< app_history_min_days) oder keine Daten -> NULL; Tage vor dem Fenster app_history_days zaehlen nicht.
-- Alle Namen und Zahlen erfunden. Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  v jsonb; v_it jsonb; v_pts jsonb; d date := core.fn_today();
BEGIN
  UPDATE core.config SET value = '14' WHERE package = 'finance' AND category = 'finance' AND key = 'app_history_min_days';
  UPDATE core.config SET value = '60' WHERE package = 'finance' AND category = 'finance' AND key = 'app_history_days';
  DELETE FROM finance.networth_snapshots;

  INSERT INTO agent.persons (person_id, full_name, role) VALUES
    ('nwh_owner', 'Owner Verlauf', 'owner'),
    ('nwh_kid',   'Kind Verlauf',  'child');

  -- ===== 5a) keine Daten =====
  IF finance.fn_app_networth_history('nwh_owner', true, 1000, false) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [5a] ohne Tagesstaende keine Zeile'; END IF;

  -- Tagesstaende: d-70 (vor dem Fenster), d-30 (Luecke), d-20, d-10, heute (wird ersetzt)
  INSERT INTO finance.networth_snapshots (snapshot_date, item_kind, item_id, bucket, asset_class, owner_person_id, value_eur, has_fx_gap) VALUES
    (d - 70, 'account', 1, 'cash', NULL, 'nwh_owner', 50,   false),
    (d - 30, 'account', 1, 'cash', NULL, 'nwh_owner', 700,  false),
    (d - 30, 'account', 2, 'cash', NULL, NULL,        NULL, true),
    (d - 20, 'account', 1, 'cash', NULL, 'nwh_owner', 600,  false),
    (d - 20, 'account', 2, 'cash', NULL, NULL,        200,  false),
    (d - 20, 'account', 3, 'cash', NULL, 'nwh_kid',   90,   false),
    (d - 20, 'account', 4, 'cash', NULL, 'nwh_gone',  5000, false),
    (d - 10, 'account', 1, 'cash', NULL, 'nwh_owner', 650,  false),
    (d - 10, 'account', 2, 'cash', NULL, NULL,        250,  false),
    (d - 10, 'account', 3, 'cash', NULL, 'nwh_kid',   95,   false),
    (d,      'account', 1, 'cash', NULL, 'nwh_owner', 9999, false);

  -- ===== 1) Haushalt: erster Punkt d-20 = 800 (600 + 200; Kind, entfernte Person, Luecken-Tag und d-70 nicht) =====
  v := finance.fn_app_networth_history('nwh_owner', true, 1000, false);
  IF v IS NULL OR jsonb_typeof(v) <> 'object' THEN
    RAISE EXCEPTION 'FAIL [1a] Zeile Verlauf erwartet, got %', v; END IF;
  v_it := v;
  IF v_it->'label' <> core.fn_ui_tpl('finance.app.overview.history_since', jsonb_build_object('date', core.fn_ui_date(d - 20))) THEN
    RAISE EXCEPTION 'FAIL [1b] Zeile „Vermoegen seit d-20“, got %', v_it->'label'; END IF;
  IF v_it->'value' <> core.fn_ui_money(200, 'EUR', true) THEN
    RAISE EXCEPTION 'FAIL [1c] Veraenderung 1000 - 800 = +200, got %', v_it->'value'; END IF;
  v_pts := v_it->'chart'->'points';
  IF jsonb_array_length(v_pts) <> 3 THEN RAISE EXCEPTION 'FAIL [1d] drei Punkte (d-20, d-10, Live), got %', v_pts; END IF;
  -- x: 0 / 50 / 100; y: 800 -> 0, 900 -> 50, 1000 -> 100
  IF v_pts->0 <> '{"x": 0, "y": 0}'::jsonb OR v_pts->1 <> '{"x": 50.0, "y": 50.0}'::jsonb OR v_pts->2 <> '{"x": 100, "y": 100.0}'::jsonb THEN
    RAISE EXCEPTION 'FAIL [1e] Punkte x nach Datum, y zwischen Tief und Hoch inkl. Live-Wert, got %', v_pts; END IF;
  IF v_it->'chart'->'from' <> jsonb_build_object('label', core.fn_ui_date(d - 20), 'value', core.fn_ui_money(800, 'EUR'))
     OR v_it->'chart'->'to' <> jsonb_build_object('label', core.fn_ui_tpl('finance.app.overview.history_today'), 'value', core.fn_ui_money(1000, 'EUR')) THEN
    RAISE EXCEPTION 'FAIL [1f] Linien-Enden Datum + Betrag, got %', v_it->'chart'; END IF;
  IF jsonb_typeof(v_it->'details') <> 'array' OR jsonb_array_length(v_it->'details') <> 0 OR v_it->'pill' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [1g] keine Detailzeilen, keine Pille, got %', v_it; END IF;
  -- gesunken: Minus, Linie endet unten
  v := finance.fn_app_networth_history('nwh_owner', true, 700, false);
  IF v->'value' <> core.fn_ui_money(-100, 'EUR', true) OR (v->'chart'->'points'->2->>'y')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [1h] gesunken: -100, letzter Punkt y = 0, got %', v; END IF;
  RAISE NOTICE 'PASS [1] Haushalt ohne Kind/entfernte Person/Luecken-Tag, Veraenderung und Punkte aus der DB';

  -- ===== 2) Kind sieht nur Eigenes: d-20 = 90, d-10 = 95 =====
  v := finance.fn_app_networth_history('nwh_kid', false, 100, false);
  IF v->'value' <> core.fn_ui_money(10, 'EUR', true)
     OR v->'chart'->'from'->'value' <> core.fn_ui_money(90, 'EUR') THEN
    RAISE EXCEPTION 'FAIL [2] Kind: 100 - 90 = +10 aus eigenen Zeilen, got %', v; END IF;
  RAISE NOTICE 'PASS [2] Kind sieht nur eigene Tagesstaende';

  -- ===== 3) Rundung je bucket wie der Kopf =====
  DELETE FROM finance.networth_snapshots;
  INSERT INTO finance.networth_snapshots (snapshot_date, item_kind, item_id, bucket, asset_class, owner_person_id, value_eur, has_fx_gap) VALUES
    (d - 15, 'account', 1, 'cash', NULL, NULL, 100.004, false),
    (d - 15, 'account', 2, 'cash', NULL, NULL, 100.004, false),
    (d - 15, 'depot_holding', 3, 'depot', 'sp500', NULL, 50.004, false),
    (d - 15, 'depot_holding', 4, 'depot', 'gold',  NULL, 50.004, false);
  -- je bucket: cash round(200.008) = 200.01, depot round(100.008) = 100.01 -> 300.02
  v := finance.fn_app_networth_history('nwh_owner', true, 300.02, false);
  IF v->'value' <> core.fn_ui_money(0, 'EUR', true)
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v->'chart'->'points') q WHERE (q->>'y')::numeric <> 50) THEN
    RAISE EXCEPTION 'FAIL [3] gleicher Stand: Veraenderung 0,00 und alle y = 50 (Rundung je bucket), got %', v; END IF;
  RAISE NOTICE 'PASS [3] Rundung je bucket wie der Kopf';

  -- ===== 4) Luecke im Kopf =====
  IF finance.fn_app_networth_history('nwh_owner', true, 300.02, true) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [4] Kurs-Luecke im Kopf -> kein Abschnitt'; END IF;
  RAISE NOTICE 'PASS [4] Luecke im Kopf -> kein Abschnitt';

  -- ===== 5b) zu kurz =====
  DELETE FROM finance.networth_snapshots;
  INSERT INTO finance.networth_snapshots (snapshot_date, item_kind, item_id, bucket, asset_class, owner_person_id, value_eur, has_fx_gap) VALUES
    (d - 13, 'account', 1, 'cash', NULL, NULL, 100, false);
  IF finance.fn_app_networth_history('nwh_owner', true, 120, false) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [5b] 13 Tage < 14 -> kein Abschnitt'; END IF;
  RAISE NOTICE 'PASS [5] keine Daten / zu kurz / vor dem Fenster -> kein Abschnitt';
END $$;
ROLLBACK;
