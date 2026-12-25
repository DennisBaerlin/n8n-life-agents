-- tests/db/core/test_fn_create_monitor_trigger.sql
-- Testet fn_create_monitor_trigger: HITL-gegatetes Anlegen eines Monitor-Triggers.
-- Vertrag: Eingabe jsonb (domain default 'general', label, trigger_type, acquisition_method,
--   acquisition_prompt|acquisition_sql|acquisition_params (Paket-Methode), comparator, threshold_value,
--   drawdown_pct, reference_value (optionaler Seed), due_date, warn_days_before,
--   expected_unit, min/max_plausible, max_jump_pct, check_interval (String), action_note,
--   probe_observation (optional: validierte Probe -> erste Observation + Ratchet-Seed)).
--   Erfolg -> {ok:true, trigger_id, status:'armed', next_check_at, check_interval, armed_count}.
--   Korrigierbar -> {ok:false, reason} ohne Write (alle CHECKs als freundliche Guards gespiegelt).
BEGIN;

DO $$
DECLARE
  v      JSONB;
  v_id   INT;
  v_row  agent.monitor_triggers%ROWTYPE;
  v_cnt  INT;
BEGIN

  -- TEST 1: threshold/web happy path
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4000',
    'trigger_type', 'threshold', 'acquisition_method', 'web_search',
    'acquisition_prompt', 'Current spot price of aluminium in USD per tonne.',
    'comparator', 'gte', 'threshold_value', 4000,
    'expected_unit', 'USD/t', 'min_plausible', 1000, 'max_plausible', 10000,
    'check_interval', '1 day', 'action_note', 'Rebalancing pruefen'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM true OR (v->>'trigger_id') IS NULL
     OR v->>'status' IS DISTINCT FROM 'armed'
     OR (v->>'armed_count')::int < 1 THEN
    RAISE EXCEPTION 'FAIL create [happy web]: got %', v;
  END IF;
  v_id := (v->>'trigger_id')::int;
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF v_row.acquisition_spec->>'prompt' NOT LIKE '%per tonne%'
     OR v_row.check_interval IS DISTINCT FROM INTERVAL '1 day' THEN
    RAISE EXCEPTION 'FAIL create [happy web]: Zeile falsch (spec=%, interval=%)',
      v_row.acquisition_spec, v_row.check_interval;
  END IF;
  RAISE NOTICE 'PASS create [threshold/web happy, trigger_id=%]', v_id;

  -- TEST 2: Dublette (case-insensitiv) -> {ok:false}, kein zweiter Write
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'ALUMINIUM OVER 4000',
    'trigger_type', 'threshold', 'acquisition_method', 'web_search',
    'acquisition_prompt', 'x', 'comparator', 'gte', 'threshold_value', 1,
    'expected_unit', 'USD', 'check_interval', '1 day'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%exist%' THEN
    RAISE EXCEPTION 'FAIL create [duplicate]: got %', v;
  END IF;
  RAISE NOTICE 'PASS create [Dublette case-insensitiv abgelehnt]';

  -- TEST 3: date happy path (acquisition none)
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Zinsbindung Ende',
    'trigger_type', 'date', 'due_date', (CURRENT_DATE + 400)::text, 'warn_days_before', 60,
    'check_interval', '7 days', 'action_note', 'Anschlussfinanzierung'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL create [date]: got %', v;
  END IF;
  RAISE NOTICE 'PASS create [date happy]';

  -- TEST 3b: relative Faelligkeit rechnet die DB; Vergangenheit/Freitext -> {ok:false}
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Rente pruefen relativ', 'trigger_type', 'date', 'due_date', '+6 months', 'check_interval', '7 days'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true
     OR (v->>'due_date')::date IS DISTINCT FROM (core.fn_today() + interval '6 months')::date
     OR (SELECT due_date FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int)
        IS DISTINCT FROM (core.fn_today() + interval '6 months')::date THEN
    RAISE EXCEPTION 'FAIL create [date relativ +6 months]: got %', v;
  END IF;
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Vergangen', 'trigger_type', 'date', 'due_date', '-1 day', 'check_interval', '7 days'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%past%' THEN
    RAISE EXCEPTION 'FAIL create [date Vergangenheit]: got %', v;
  END IF;
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Freitext', 'trigger_type', 'date', 'due_date', 'in sechs Monaten', 'check_interval', '7 days'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%relative%' THEN
    RAISE EXCEPTION 'FAIL create [date Freitext]: got %', v;
  END IF;
  RAISE NOTICE 'PASS create [date relativ von der DB gerechnet, Vergangenheit/Freitext abgelehnt]';

  -- TEST 4: recurring_info/sql happy + Shape-Validierung
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Monatlicher Kontostand',
    'trigger_type', 'recurring_info', 'acquisition_method', 'sql',
    'acquisition_sql', 'SELECT COALESCE(SUM(balance), 0) FROM finance.account_balances',
    'expected_unit', 'EUR', 'check_interval', '1 month'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL create [recurring sql]: got %', v;
  END IF;
  RAISE NOTICE 'PASS create [recurring_info/sql happy]';

  -- TEST 5: drawdown mit probe_observation -> Ratchet-Seed + erste Observation + last_value
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'MSCI Crash 20',
    'trigger_type', 'drawdown', 'acquisition_method', 'web_search',
    'acquisition_prompt', 'iShares Core MSCI World close in EUR',
    'drawdown_pct', 20, 'expected_unit', 'EUR', 'min_plausible', 10, 'max_plausible', 1000,
    'check_interval', '1 day',
    'probe_observation', jsonb_build_object('ok', true, 'value', 112.34, 'unit', 'EUR',
      'as_of', '2026-06-09', 'source_url', 'https://example.com')
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL create [dd probe]: got %', v;
  END IF;
  v_id := (v->>'trigger_id')::int;
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF v_row.reference_value IS DISTINCT FROM 112.34 OR v_row.last_value IS DISTINCT FROM 112.34 THEN
    RAISE EXCEPTION 'FAIL create [dd probe]: Seed fehlt (ref=%, last=%)',
      v_row.reference_value, v_row.last_value;
  END IF;
  SELECT COUNT(*) INTO v_cnt FROM agent.monitor_observations WHERE trigger_id = v_id AND ok = true;
  IF v_cnt IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL create [dd probe]: Probe nicht als Observation geloggt';
  END IF;
  RAISE NOTICE 'PASS create [drawdown: Probe-Seed (Ratchet/last_value/Observation)]';

  -- TEST 6: Guards — jede Verletzung freundlich {ok:false}, kein Write
  -- leeres Label
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', '  ', 'trigger_type', 'date',
    'due_date', (CURRENT_DATE + 400)::text, 'check_interval', '1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL create [empty label]: got %', v; END IF;
  -- threshold ohne comparator
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'g1', 'trigger_type', 'threshold',
    'acquisition_method', 'web_search', 'acquisition_prompt', 'x',
    'threshold_value', 5, 'expected_unit', 'X', 'check_interval', '1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL create [no comparator]: got %', v; END IF;
  -- drawdown_pct >= 100
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'g2', 'trigger_type', 'drawdown',
    'acquisition_method', 'web_search', 'acquisition_prompt', 'x',
    'drawdown_pct', 150, 'expected_unit', 'X', 'check_interval', '1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL create [dd>=100]: got %', v; END IF;
  -- Web-Cadence unter 12h (Rate-Limit)
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'g3', 'trigger_type', 'threshold',
    'acquisition_method', 'web_search', 'acquisition_prompt', 'x',
    'comparator', 'gte', 'threshold_value', 5, 'expected_unit', 'X',
    'check_interval', '6 hours'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%12%' THEN
    RAISE EXCEPTION 'FAIL create [web < 12h]: got %', v; END IF;
  -- web ohne expected_unit
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'g4', 'trigger_type', 'threshold',
    'acquisition_method', 'web_search', 'acquisition_prompt', 'x',
    'comparator', 'gte', 'threshold_value', 5, 'check_interval', '1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%unit%' THEN
    RAISE EXCEPTION 'FAIL create [web ohne unit]: got %', v; END IF;
  -- SQL-Shape: non-SELECT / Multi-Statement
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'g5', 'trigger_type', 'recurring_info',
    'acquisition_method', 'sql', 'acquisition_sql', 'UPDATE agent.core_contexts SET content = NULL',
    'check_interval', '1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL create [sql non-select]: got %', v; END IF;
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'g6', 'trigger_type', 'recurring_info',
    'acquisition_method', 'sql', 'acquisition_sql', 'SELECT 1; DROP TABLE agent.monitor_triggers',
    'check_interval', '1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL create [sql multi]: got %', v; END IF;
  -- unbekannte (nicht registrierte) Beschaffungs-Methode (Registry-Lookup statt IN-Liste)
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'g7', 'trigger_type', 'threshold',
    'acquisition_method', 'zz_unknown', 'acquisition_params', jsonb_build_object('a', 1),
    'comparator', 'gte', 'threshold_value', 5, 'check_interval', '1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%unknown acquisition_method%' THEN
    RAISE EXCEPTION 'FAIL create [unknown method]: got %', v; END IF;
  -- unparsebare check_interval
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'g8', 'trigger_type', 'date',
    'due_date', (CURRENT_DATE + 400)::text, 'check_interval', 'oft'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%interval%' THEN
    RAISE EXCEPTION 'FAIL create [bad interval]: got %', v; END IF;
  -- warn_days_before keine ganze Zahl -> freundliche Ablehnung (kein Cast-Fehler)
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'g8', 'trigger_type', 'date',
    'due_date', (CURRENT_DATE + 400)::text, 'check_interval', '1 day', 'warn_days_before', '7 days'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%warn_days_before%' THEN
    RAISE EXCEPTION 'FAIL create [warn_days_before Text]: got %', v; END IF;
  -- kein Guard-Write passiert
  SELECT COUNT(*) INTO v_cnt FROM agent.monitor_triggers
   WHERE domain = '__test__' AND label IN ('g1','g2','g3','g4','g5','g6','g7','g8');
  IF v_cnt IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL create [guards]: % Guard-Faelle wurden trotzdem geschrieben', v_cnt;
  END IF;
  RAISE NOTICE 'PASS create [alle Guards: {ok:false} ohne Write]';

  -- TEST 7 (DB-Gesetz-Backstop): Direkt-INSERT mit Typ-Inkonsistenz -> check_violation
  BEGIN
    INSERT INTO agent.monitor_triggers
      (domain, label, trigger_type, acquisition_method, due_date, check_interval)
    VALUES ('__test__', 'backstop1', 'threshold', 'none', NULL, INTERVAL '1 day');
    RAISE EXCEPTION 'FAIL monitor_triggers [type CHECK]: inkonsistenter INSERT akzeptiert';
  EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'PASS monitor_triggers [CHECK: Typ-Konsistenz ist DB-Gesetz]';
  END;
  BEGIN
    INSERT INTO agent.monitor_triggers
      (domain, label, trigger_type, acquisition_method, acquisition_spec, comparator,
       threshold_value, expected_unit, check_interval)
    VALUES ('__test__', 'backstop2', 'threshold', 'web_search', '{"prompt":"x"}', 'gte',
            5, 'X', INTERVAL '6 hours');
    RAISE EXCEPTION 'FAIL monitor_triggers [web rate CHECK]: 6h-Web-INSERT akzeptiert';
  EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'PASS monitor_triggers [CHECK: Web-Rate-Limit ist DB-Gesetz]';
  END;

  -- TEST 8 (package-Ownership, Advisor<->Monitor): expliziter Wert wird gespeichert, Default = 'core',
  -- Format-Verstoss -> freundlich {ok:false} (kein $fromAI; CHECK = Backstop).
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'package', 'finance', 'label', 'Pkg explicit finance',
    'trigger_type', 'date', 'due_date', (CURRENT_DATE + 400)::text, 'check_interval', '7 days'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL create [package explicit]: got %', v; END IF;
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int;
  IF v_row.package IS DISTINCT FROM 'finance' THEN
    RAISE EXCEPTION 'FAIL create [package explicit]: package=% (erwartet finance)', v_row.package; END IF;
  -- Default 'core', wenn nicht uebergeben
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Pkg default core',
    'trigger_type', 'date', 'due_date', (CURRENT_DATE + 400)::text, 'check_interval', '7 days'));
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int;
  IF v_row.package IS DISTINCT FROM 'core' THEN
    RAISE EXCEPTION 'FAIL create [package default]: package=% (erwartet core)', v_row.package; END IF;
  -- Format-Verstoss -> {ok:false}, kein Write
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'package', 'Fin-ance!', 'label', 'Pkg bad fmt',
    'trigger_type', 'date', 'due_date', (CURRENT_DATE + 400)::text, 'check_interval', '7 days'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%package%' THEN
    RAISE EXCEPTION 'FAIL create [package bad fmt]: got %', v; END IF;
  RAISE NOTICE 'PASS create [package: explizit gespeichert / Default core / Format-Guard]';

END $$;

-- Optionaler Start first_check (Datum) setzt den Anker eines Rhythmus-Triggers ("jeden Montag").
DO $$
DECLARE v jsonb; v_first date := CURRENT_DATE + (8 - extract(isodow FROM CURRENT_DATE)::int); v_next timestamptz;
BEGIN
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_s28_montag__',
         'trigger_type','recurring_info','acquisition_method','none','check_interval','7 days',
         'action_note','Wochenplan ansehen','first_check',v_first::text));
  IF NOT (v->>'ok')::boolean THEN RAISE EXCEPTION 'SETUP [S2.8] %', v; END IF;
  v_next := (v->>'next_check_at')::timestamptz;
  IF v_next::date IS DISTINCT FROM v_first THEN
    RAISE EXCEPTION 'FAIL [S2.8] first_check % ignoriert, next_check_at = % (Anker = Anlegezeitpunkt)', v_first, v_next;
  END IF;
  RAISE NOTICE 'PASS [S2.8]';
END $$;

-- Drawdown-Hoechststand: kommt aus der Reihe (fn_monitor_drawdown_reference), nie aus einer Modell-Zahl und nicht aus
-- dem heutigen Probe-Wert, wenn es eine Reihe gibt. Karte (card_lines), Rueckgabe und gespeicherte Zeile tragen denselben Wert.
DO $$
DECLARE
  v jsonb; v_row agent.monitor_triggers%ROWTYPE; v_peak jsonb; v_alarm jsonb;
  c_hist CONSTANT text := 'SELECT d, v FROM (VALUES (''2026-10-05''::date, 21.80), (''2026-10-14''::date, 23.47), '
                       || '(''2026-11-26''::date, 20.95)) x(d, v)';
BEGIN
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_dd_reihe__',
         'trigger_type','drawdown','acquisition_method','sql','acquisition_sql','SELECT 20.95','history_sql',c_hist,
         'drawdown_pct','20','expected_unit','EUR','check_interval','1 day','reference_value','99',
         'probe_observation', jsonb_build_object('ok', true, 'value', 20.95, 'as_of', '2026-11-26', 'source_url', 'sql')));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL create [dd Reihe]: got %', v; END IF;
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int;
  IF v_row.reference_value IS DISTINCT FROM 23.47 OR v_row.last_value IS DISTINCT FROM 20.95 THEN
    RAISE EXCEPTION 'FAIL create [dd Reihe]: reference=% last=% (erwartet 23.47 / 20.95; Modell-Zahl 99 und Probe-Wert duerfen nicht gewinnen)',
      v_row.reference_value, v_row.last_value;
  END IF;
  IF (v->>'reference_value')::numeric IS DISTINCT FROM 23.47 OR v->>'reference_as_of' IS DISTINCT FROM '2026-10-14'
     OR v->>'reference_since' IS DISTINCT FROM '2026-10-05' OR v->>'reference_basis' IS DISTINCT FROM 'history' THEN
    RAISE EXCEPTION 'FAIL create [dd Reihe]: Rueckgabe ohne Hoechststand: %', v;
  END IF;
  IF v_row.acquisition_spec IS DISTINCT FROM jsonb_build_object('query', 'SELECT 20.95') THEN
    RAISE EXCEPTION 'FAIL create [dd Reihe]: Spec traegt mehr als die Abfrage (Reihe gilt nur fuer den Start): %', v_row.acquisition_spec;
  END IF;
  SELECT l INTO v_peak FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'label' = 'core.label.peak';
  SELECT l INTO v_alarm FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'label' = 'core.label.alarm_at';
  IF v_peak->>'value' IS DISTINCT FROM 'core.tpl.monitor_peak_history'
     OR (v_peak#>>'{params,value,value}')::numeric IS DISTINCT FROM 23.47
     OR v_peak#>>'{params,date,value}' IS DISTINCT FROM '2026-10-14'
     OR v_peak#>>'{params,since,value}' IS DISTINCT FROM '2026-10-05' THEN
    RAISE EXCEPTION 'FAIL create [dd Reihe]: Karten-Zeile Hoechststand falsch: %', v->'card_lines';
  END IF;
  -- 23.47 - 20 % = 18.776; bei 18.78 meldet die Regel (19.98 %) noch nicht, darum steht 18.77 auf der Karte
  IF (v_alarm#>>'{params,value,value}')::numeric IS DISTINCT FROM 18.77 THEN
    RAISE EXCEPTION 'FAIL create [dd Reihe]: Karten-Zeile Meldung-bei falsch (erwartet 18.77): %', v->'card_lines';
  END IF;
  RAISE NOTICE 'PASS create [dd: Hoechststand aus der Reihe in Zeile, Rueckgabe und Karte]';

  -- sql-Drawdown ohne Reihe: korrigierbare Ablehnung (sonst gaelte still der heutige Wert als Hoechststand)
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_dd_ohne__',
         'trigger_type','drawdown','acquisition_method','sql','acquisition_sql','SELECT 20.95',
         'drawdown_pct','20','check_interval','1 day',
         'probe_observation', jsonb_build_object('ok', true, 'value', 20.95, 'as_of', '2026-11-26')));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%history_sql%' THEN
    RAISE EXCEPTION 'FAIL create [dd sql ohne Reihe]: got %', v;
  END IF;
  RAISE NOTICE 'PASS create [dd sql ohne history_sql abgelehnt]';

  -- history_sql nur bei sql-Drawdown: sonst Ablehnung (kein stilles Ignorieren)
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_th_reihe__',
         'trigger_type','threshold','acquisition_method','sql','acquisition_sql','SELECT 20.95','history_sql',c_hist,
         'comparator','lte','threshold_value','10','check_interval','1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%history_sql%' THEN
    RAISE EXCEPTION 'FAIL create [history_sql bei threshold]: got %', v;
  END IF;
  RAISE NOTICE 'PASS create [history_sql ausserhalb sql-Drawdown abgelehnt]';

  -- Web-Drawdown: keine Reihe -> heutiger Probe-Wert, Karte sagt es ausdruecklich
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_dd_web__',
         'trigger_type','drawdown','acquisition_method','web_search','acquisition_prompt','Beispiel-Index Schlusskurs in EUR',
         'drawdown_pct','20','expected_unit','EUR','check_interval','1 day',
         'probe_observation', jsonb_build_object('ok', true, 'value', 112.34, 'unit', 'EUR', 'as_of', '2026-06-09')));
  SELECT l INTO v_peak FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'label' = 'core.label.peak';
  IF (v->>'reference_value')::numeric IS DISTINCT FROM 112.34 OR v->>'reference_basis' IS DISTINCT FROM 'current'
     OR v_peak->>'value' IS DISTINCT FROM 'core.tpl.monitor_peak_current' THEN
    RAISE EXCEPTION 'FAIL create [dd web]: got %', v;
  END IF;
  RAISE NOTICE 'PASS create [dd web: heutiger Wert, Karte sagt ab heute]';

  -- Nicht-Drawdown: keine Hoechststand-Zeile
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_th_keine__',
         'trigger_type','threshold','acquisition_method','sql','acquisition_sql','SELECT 20.95',
         'comparator','lte','threshold_value','10','check_interval','1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true OR v ? 'reference_value'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(v->'card_lines', '[]')) l WHERE l->>'label' = 'core.label.peak') THEN
    RAISE EXCEPTION 'FAIL create [threshold ohne Hoechststand]: got %', v;
  END IF;
  RAISE NOTICE 'PASS create [threshold ohne Hoechststand-Zeile]';
END $$;

-- Schwelle mit deutschem Komma ("1,5") wird gelesen oder abgelehnt, nie ein Cast-RAISE.
DO $$
DECLARE v jsonb;
BEGIN
  BEGIN
    v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_s32_zins__',
           'trigger_type','threshold','acquisition_method','web_search','acquisition_prompt','Beispiel-Zinssatz in Prozent',
           'comparator','gte','threshold_value','1,5','expected_unit','%','min_plausible','0','max_plausible','20',
           'check_interval','1 day'));
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'FAIL [S3.2] threshold_value "1,5" -> RAISE (%), erwartet 1.5 oder ok:false', SQLERRM;
  END;
  RAISE NOTICE 'PASS [S3.2] %', v;
END $$;

-- Absturz-Waechter ohne Sprung-Grenze: ein Absturz IST ein grosser Sprung, die Sprung-Sperre in
-- fn_validate_observation verwirft einen abrupten Absturz (DB-Gesetz + Ablehnung als Daten).
DO $$
DECLARE v jsonb; v_cnt int;
BEGIN
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_dd_jump__',
         'trigger_type','drawdown','acquisition_method','web_search','acquisition_prompt','Beispiel-Index Schlusskurs in EUR',
         'drawdown_pct',20,'expected_unit','EUR','max_jump_pct',5,'check_interval','1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%max_jump_pct%drawdown%' THEN
    RAISE EXCEPTION 'FAIL [dd+jump] drawdown mit max_jump_pct muss {ok:false} mit Grund liefern, got %', v;
  END IF;
  SELECT count(*) INTO v_cnt FROM agent.monitor_triggers WHERE label = '__t_mon_dd_jump__';
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL [dd+jump] abgelehnter Waechter wurde trotzdem geschrieben'; END IF;
  RAISE NOTICE 'PASS [dd+jump] fn lehnt drawdown + max_jump_pct ab';

  BEGIN
    INSERT INTO agent.monitor_triggers (domain, label, trigger_type, acquisition_method, acquisition_spec,
                                        drawdown_pct, expected_unit, max_jump_pct, check_interval)
    VALUES ('__t_mon__', '__t_mon_dd_jump_raw__', 'drawdown', 'web_search', '{"prompt":"x"}'::jsonb,
            20, 'EUR', 5, interval '1 day');
    RAISE EXCEPTION 'FAIL [dd+jump] CHECK fehlt: drawdown mit max_jump_pct liess sich roh einfuegen';
  EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'PASS [dd+jump] CHECK monitor_triggers_drawdown_no_jump greift';
  END;
END $$;

ROLLBACK;

-- Anker-Tag eines Monats-Rhythmus (agent.monitor_triggers.anchor_day): der gewuenschte Tag, nicht der geklemmte Starttag; nur
-- reine Monats-Rhythmen und nicht fuer Termin-Trigger. Wie die Slots weiterlaufen, prueft test_fn_next_check.
BEGIN;

DO $$
DECLARE
  v        jsonb;
  v_base   jsonb := jsonb_build_object('domain', '__t_mon__', 'trigger_type', 'recurring_info',
                      'acquisition_method', 'none', 'action_note', 'Miete pruefen');
  v_anchor int;
  v_next   timestamptz;
  v_far    date := make_date(extract(year FROM core.fn_today())::int + 1, 3, 30);
BEGIN
  -- "am 31." ("next 31st"): Anker 31, auch wenn der erste Termin geklemmt ist (kurzer Monat) -- an jedem Kalendertag
  v := agent.fn_create_monitor_trigger(v_base || jsonb_build_object('label', '__t_mon_a31__', 'check_interval', '1 month', 'first_check', 'next 31st'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [next 31st]: %', v; END IF;
  SELECT anchor_day, next_check_at INTO v_anchor, v_next FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int;
  IF v_anchor IS DISTINCT FROM 31 THEN RAISE EXCEPTION 'FAIL [Anker 31 aus next 31st]: %', v_anchor; END IF;
  IF (v_next AT TIME ZONE current_setting('TimeZone'))::date IS DISTINCT FROM core.fn_resolve_date('next 31st') THEN
    RAISE EXCEPTION 'FAIL [erster Termin next 31st]: %', v_next; END IF;

  -- "end of next february": erster Termin geklemmt (28./29.02.), danach Monatsende
  v := agent.fn_create_monitor_trigger(v_base || jsonb_build_object('label', '__t_mon_afeb__', 'check_interval', '1 month', 'first_check', 'end of next february'));
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int) IS DISTINCT FROM 31 THEN RAISE EXCEPTION 'FAIL [Anker 31 aus Monatsende: %]', v; END IF;

  -- "next 28th" -> 28; ein ISO-Datum an einem 30. -> 30
  v := agent.fn_create_monitor_trigger(v_base || jsonb_build_object('label', '__t_mon_a28__', 'check_interval', '1 month', 'first_check', 'next 28th'));
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int) IS DISTINCT FROM 28 THEN RAISE EXCEPTION 'FAIL [Anker 28]'; END IF;
  v := agent.fn_create_monitor_trigger(v_base || jsonb_build_object('label', '__t_mon_a30__', 'check_interval', '1 month', 'first_check', v_far::text));
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int) IS DISTINCT FROM 30 THEN RAISE EXCEPTION 'FAIL [Anker 30 aus ISO-Datum]'; END IF;

  -- ohne first_check startet der Rhythmus heute: Anker = Tag von heute (auch ein 29.-31. wird angenommen, nichts wird abgelehnt)
  v := agent.fn_create_monitor_trigger(v_base || jsonb_build_object('label', '__t_mon_anow__', 'check_interval', '1 month'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [ohne first_check am %]: %', core.fn_today(), v; END IF;
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int) IS DISTINCT FROM extract(day FROM core.fn_today())::int THEN
    RAISE EXCEPTION 'FAIL [Anker = heute]'; END IF;

  -- Quartal ja; Tage, Mischform und Termin-Trigger nein (Anker NULL)
  v := agent.fn_create_monitor_trigger(v_base || jsonb_build_object('label', '__t_mon_aq__', 'check_interval', '3 months', 'first_check', 'next 31st'));
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int) IS DISTINCT FROM 31 THEN RAISE EXCEPTION 'FAIL [Anker bei 3 months]'; END IF;
  v := agent.fn_create_monitor_trigger(v_base || jsonb_build_object('label', '__t_mon_aw__', 'check_interval', '7 days', 'first_check', 'next 31st'));
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [kein Anker bei 7 days]'; END IF;
  v := agent.fn_create_monitor_trigger(v_base || jsonb_build_object('label', '__t_mon_am__', 'check_interval', '1 month 5 days', 'first_check', 'next 31st'));
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [kein Anker bei Monat + Tage]'; END IF;
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain', '__t_mon__', 'label', '__t_mon_ad__', 'trigger_type', 'date',
         'due_date', (core.fn_today() + 40)::text, 'check_interval', '1 month', 'action_note', 'x'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Termin mit 1 month]: %', v; END IF;
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE id = (v->>'trigger_id')::int) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [kein Anker beim Termin-Trigger]'; END IF;

  -- DB-Gesetz: der Anker liegt zwischen 1 und 31
  BEGIN
    UPDATE agent.monitor_triggers SET anchor_day = 32 WHERE label = '__t_mon_a31__';
    RAISE EXCEPTION 'FAIL [CHECK anchor_day fehlt]';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  RAISE NOTICE 'PASS create [Anker-Tag: gewuenschter Tag, nur reine Monats-Rhythmen, nicht bei Terminen]';
END $$;

-- Karte: eine Erinnerung oefter als taeglich kommt trotzdem hoechstens einmal am Tag; das sagt die Karte.
DO $$
DECLARE
  c RECORD; v JSONB; v_fail TEXT[] := '{}';
BEGIN
  FOR c IN SELECT * FROM (VALUES
      ('alle 6 Stunden',         '{"trigger_type":"recurring_info","check_interval":"6 hours"}'::jsonb, true),
      ('taeglich',               '{"trigger_type":"recurring_info","check_interval":"1 day"}',          false),
      ('24 Stunden',             '{"trigger_type":"recurring_info","check_interval":"24 hours"}',       false),
      ('Termin mit Vorwarnung',  '{"trigger_type":"date","check_interval":"6 hours","due_date":"+30 days","warn_days_before":3}', true),
      ('Termin ohne Vorwarnung', '{"trigger_type":"date","check_interval":"6 hours","due_date":"+30 days"}', false),
      ('Schwelle',               '{"trigger_type":"threshold","check_interval":"6 hours","acquisition_method":"sql","acquisition_sql":"SELECT 1","comparator":"gte","threshold_value":5}', false)
    ) AS x(name, args, hint) LOOP
    v := agent.fn_create_monitor_trigger(jsonb_build_object('domain', '__test__', 'label', 'Takt ' || c.name) || c.args);
    IF NOT COALESCE((v->>'ok')::boolean, false)
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'value' = 'core.note.reminder_daily_max') IS DISTINCT FROM c.hint THEN
      v_fail := v_fail || format('%s: %s', c.name, v); END IF;
  END LOOP;
  IF cardinality(v_fail) > 0 THEN RAISE EXCEPTION 'FAIL create [Hinweis hoechstens taeglich]: %', array_to_string(v_fail, ' ||| '); END IF;
  RAISE NOTICE 'PASS create [Hinweis hoechstens taeglich]';
END $$;
ROLLBACK;

-- Karte einer Erinnerung nennt das eingestellte Fenster statt eines Prüfrhythmus; ein Wächter mit Wert nennt keins
BEGIN;
DO $$
DECLARE v jsonb; v_t text;
BEGIN
  UPDATE core.config SET value = CASE key WHEN 'reminders_from' THEN '9' ELSE '18' END WHERE category = 'general' AND key IN ('reminders_from', 'reminders_until');
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.tpl.monitor_window', 'de', 'zwischen {from} und {until} Uhr', 'core')
    ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  FOREACH v_t IN ARRAY ARRAY['date', 'recurring_info'] LOOP
    v := agent.fn_create_monitor_trigger(jsonb_build_object('domain', 'general', 'label', '__t_win ' || v_t, 'trigger_type', v_t, 'acquisition_method', 'none',
           'due_date', CASE v_t WHEN 'date' THEN 'in 3 weeks' END, 'check_interval', '1 month', 'action_note', 'x'));
    IF v->'card_lines'->0->>'label' IS DISTINCT FROM 'core.label.reminder_window'
       OR core.fn_ui_text(v->'card_lines'->0->>'value', 'de', v->'card_lines'->0->'params') IS DISTINCT FROM 'zwischen 9 und 18 Uhr' THEN
      RAISE EXCEPTION 'FAIL [Fenster % auf der Karte: %]', v_t, v; END IF;
  END LOOP;
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain', 'general', 'label', '__t_win wert', 'trigger_type', 'threshold', 'acquisition_method', 'sql',
         'acquisition_sql', 'SELECT 1', 'comparator', 'gte', 'threshold_value', 5, 'check_interval', '1 day', 'action_note', 'x'));
  IF NOT (v->>'ok')::boolean OR COALESCE(v->'card_lines', '[]') @> '[{"label":"core.label.reminder_window"}]' THEN
    RAISE EXCEPTION 'FAIL [Wert-Wächter ohne Fenster: %]', v; END IF;
  RAISE NOTICE 'PASS [Uhrzeit-Fenster auf der Erinnerungs-Karte]';
END $$;
ROLLBACK;
