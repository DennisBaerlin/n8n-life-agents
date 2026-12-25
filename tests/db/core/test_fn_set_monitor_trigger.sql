-- tests/db/core/test_fn_set_monitor_trigger.sql
-- Testet fn_set_monitor_trigger: partielles Update + Lifecycle (disable, Re-Arm, reset_peak).
-- Vertrag: Aufloesung per domain+label (fn_resolve_monitor_trigger, 0/>1 -> {ok:false} mit
--   Kandidaten); partielles UPDATE via COALESCE(NULLIF) inkl. Prompt/SQL-Edit (re-validiert);
--   new_label = Rename (unique_violation -> {ok:false}); status armed|disabled; Re-Arm
--   (fired->armed) resettet fired_at/fail_streak + re-anker next_check_at; reset_peak=true
--   nullt reference_value (neue Ratchet-Epoche); Typ-Wechsel abgelehnt; Cadence-Aenderung
--   re-anker next_check_at; Web-Cadence < 12h abgelehnt.
BEGIN;

DO $$
DECLARE
  v      JSONB;
  v_id   INT;
  v_row  agent.monitor_triggers%ROWTYPE;
  v_old_next TIMESTAMPTZ;
BEGIN

  -- Fixture
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4000',
    'trigger_type', 'threshold', 'acquisition_method', 'web_search',
    'acquisition_prompt', 'aluminium usd per tonne', 'comparator', 'gte', 'threshold_value', 4000,
    'expected_unit', 'USD/t', 'check_interval', '1 day', 'action_note', 'alt'
  ));
  v_id := (v->>'trigger_id')::int;

  -- TEST 1: partielles Update — nur threshold_value + action_note, Rest unveraendert
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4000',
    'threshold_value', 4200, 'action_note', 'neu'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set [partial]: got %', v;
  END IF;
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF v_row.threshold_value IS DISTINCT FROM 4200 OR v_row.action_note IS DISTINCT FROM 'neu'
     OR v_row.comparator IS DISTINCT FROM 'gte'
     OR v_row.acquisition_spec->>'prompt' IS DISTINCT FROM 'aluminium usd per tonne' THEN
    RAISE EXCEPTION 'FAIL set [partial]: Zeile falsch (thr=%, note=%, cmp=%)',
      v_row.threshold_value, v_row.action_note, v_row.comparator;
  END IF;
  RAISE NOTICE 'PASS set [partielles Update]';

  -- TEST 2: Prompt-Edit (Quellen driften -> Repair-Flow)
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4000',
    'acquisition_prompt', 'NEW aluminium spot price USD per tonne from LME'
  ));
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF v_row.acquisition_spec->>'prompt' NOT LIKE 'NEW aluminium%' THEN
    RAISE EXCEPTION 'FAIL set [prompt edit]: spec=%', v_row.acquisition_spec;
  END IF;
  RAISE NOTICE 'PASS set [Prompt-Edit]';

  -- TEST 3: Rename + Rename auf bestehendes Label -> {ok:false}
  v := agent.fn_create_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Other Trigger', 'trigger_type', 'date',
    'due_date', (CURRENT_DATE + 400)::text, 'check_interval', '1 day'));
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4000', 'new_label', 'Aluminium over 4200'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set [rename]: got %', v;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE id = v_id AND label = 'Aluminium over 4200') THEN
    RAISE EXCEPTION 'FAIL set [rename]: Label nicht geaendert';
  END IF;
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4200', 'new_label', 'other trigger'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set [rename dup]: got %', v;
  END IF;
  RAISE NOTICE 'PASS set [Rename + Dubletten-Schutz]';

  -- TEST 3b: due_date relativ rechnet die DB; neu gesendete Vergangenheit -> {ok:false}
  v := agent.fn_set_monitor_trigger(jsonb_build_object('domain', '__test__', 'label', 'Other Trigger', 'due_date', 'in 3 weeks'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true OR (v->>'due_date')::date IS DISTINCT FROM core.fn_today() + 21
     OR (SELECT due_date FROM agent.monitor_triggers WHERE label = 'Other Trigger') IS DISTINCT FROM core.fn_today() + 21 THEN
    RAISE EXCEPTION 'FAIL set [due_date relativ]: got %', v;
  END IF;
  v := agent.fn_set_monitor_trigger(jsonb_build_object('domain', '__test__', 'label', 'Other Trigger', 'due_date', 'yesterday'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%past%' THEN
    RAISE EXCEPTION 'FAIL set [due_date Vergangenheit]: got %', v;
  END IF;
  RAISE NOTICE 'PASS set [due_date relativ von der DB, Vergangenheit abgelehnt]';

  -- TEST 4: not found -> {ok:false} mit Kandidaten-Hinweis
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'No Such Trigger', 'threshold_value', 1
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set [not found]: got %', v;
  END IF;
  RAISE NOTICE 'PASS set [not found -> ok:false]';

  -- TEST 5: disable + Re-Arm (fired->armed: fired_at/fail_streak weg, next_check_at frisch)
  UPDATE agent.monitor_triggers
     SET status = 'fired', fired_at = NOW() - INTERVAL '1 day', fail_streak = 3,
         reference_value = 110, next_check_at = NOW() - INTERVAL '2 days'
   WHERE id = v_id;
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4200', 'status', 'armed'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set [re-arm]: got %', v;
  END IF;
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF v_row.status IS DISTINCT FROM 'armed' OR v_row.fired_at IS NOT NULL
     OR v_row.fail_streak IS DISTINCT FROM 0 OR v_row.next_check_at < NOW() - INTERVAL '1 minute' THEN
    RAISE EXCEPTION 'FAIL set [re-arm]: status=%, fired_at=%, streak=%, next=%',
      v_row.status, v_row.fired_at, v_row.fail_streak, v_row.next_check_at;
  END IF;
  -- reference_value bleibt ohne reset_peak erhalten
  IF v_row.reference_value IS DISTINCT FROM 110 THEN
    RAISE EXCEPTION 'FAIL set [re-arm]: reference_value ohne reset_peak geaendert: %', v_row.reference_value;
  END IF;
  RAISE NOTICE 'PASS set [Re-Arm: fired_at/fail_streak weg, Ratchet bleibt]';

  -- TEST 6: reset_peak -> reference_value NULL (neue Ratchet-Epoche)
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4200', 'reset_peak', true
  ));
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF v_row.reference_value IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL set [reset_peak]: ref=%', v_row.reference_value;
  END IF;
  RAISE NOTICE 'PASS set [reset_peak nullt Ratchet]';

  -- TEST 7: disable
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4200', 'status', 'disabled'
  ));
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF v_row.status IS DISTINCT FROM 'disabled' THEN
    RAISE EXCEPTION 'FAIL set [disable]: status=%', v_row.status;
  END IF;
  RAISE NOTICE 'PASS set [disable]';

  -- TEST 7b: Tool-Payload-Form — das Werkzeug schickt nicht genannte Felder als '' (n8n-$fromAI-Default).
  -- Ein leeres reset_peak ('') darf nicht mit "invalid input syntax for type boolean" abbrechen,
  -- sonst liesse sich kein Trigger aendern, ohne reset_peak ausdruecklich zu senden.
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4200', 'status', 'armed', 'reset_peak', '',
    'new_label', '', 'check_interval', '', 'action_note', '', 'min_plausible', '', 'max_plausible', ''
  ));
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF (v->>'ok')::boolean IS DISTINCT FROM true OR v_row.status IS DISTINCT FROM 'armed' THEN
    RAISE EXCEPTION 'FAIL set [tool payload, leere Felder]: got % / status=%', v, v_row.status;
  END IF;
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4200', 'status', 'disabled', 'reset_peak', ''
  ));
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF v_row.status IS DISTINCT FROM 'disabled' THEN
    RAISE EXCEPTION 'FAIL set [tool payload disable]: status=%', v_row.status;
  END IF;
  RAISE NOTICE 'PASS set [Tool-Payload: leere Felder = unveraendert, auch reset_peak]';

  -- TEST 8: Typ-Wechsel abgelehnt
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4200', 'trigger_type', 'date'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%type%' THEN
    RAISE EXCEPTION 'FAIL set [type change]: got %', v;
  END IF;
  RAISE NOTICE 'PASS set [Typ-Wechsel abgelehnt]';

  -- TEST 9: Cadence-Aenderung re-anker next_check_at; Web < 12h abgelehnt
  SELECT next_check_at INTO v_old_next FROM agent.monitor_triggers WHERE id = v_id;
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4200', 'check_interval', '2 days'
  ));
  SELECT * INTO v_row FROM agent.monitor_triggers WHERE id = v_id;
  IF v_row.check_interval IS DISTINCT FROM INTERVAL '2 days' THEN
    RAISE EXCEPTION 'FAIL set [cadence]: interval=%', v_row.check_interval;
  END IF;
  v := agent.fn_set_monitor_trigger(jsonb_build_object(
    'domain', '__test__', 'label', 'Aluminium over 4200', 'check_interval', '4 hours'
  ));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%12%' THEN
    RAISE EXCEPTION 'FAIL set [web cadence]: got %', v;
  END IF;
  RAISE NOTICE 'PASS set [Cadence-Aenderung + Web-Rate-Limit-Guard]';

END $$;

-- Re-arm eines gefeuerten Termin-Triggers ohne neues Datum, solange due_date vorbei ist -> {ok:false} (feuerte sonst sofort).
DO $$
DECLARE v jsonb;
BEGIN
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_s29_frist__',
         'trigger_type','date','acquisition_method','none','due_date',(CURRENT_DATE + 5)::text,'check_interval','1 day'));
  IF NOT (v->>'ok')::boolean THEN RAISE EXCEPTION 'SETUP [S2.9] %', v; END IF;
  -- Zeitablauf simulieren: Frist vorbei, Trigger hat gefeuert
  UPDATE agent.monitor_triggers SET due_date = CURRENT_DATE - 3, status = 'fired', fired_at = now() - interval '3 days'
   WHERE label = '__t_mon_s29_frist__';
  v := agent.fn_set_monitor_trigger('{"domain":"__t_mon__","label":"__t_mon_s29_frist__","status":"armed"}'::jsonb);
  IF (v->>'ok')::boolean THEN
    RAISE EXCEPTION 'FAIL [S2.9] Re-arm mit vergangenem due_date angenommen (feuert sofort wieder), erwartet ok:false, got %', v;
  END IF;
  RAISE NOTICE 'PASS [S2.9]';
END $$;

-- Unbekannter comparator (">=" statt gte) -> {ok:false} statt still den alten Wert zu behalten.
DO $$
DECLARE v jsonb; v_cmp text;
BEGIN
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_s210_kurs__',
         'trigger_type','threshold','acquisition_method','web_search','acquisition_prompt','Beispielkurs in EUR',
         'comparator','lte','threshold_value',50,'expected_unit','EUR','check_interval','1 day'));
  IF NOT (v->>'ok')::boolean THEN RAISE EXCEPTION 'SETUP [S2.10] %', v; END IF;
  v := agent.fn_set_monitor_trigger('{"domain":"__t_mon__","label":"__t_mon_s210_kurs__","comparator":">="}'::jsonb);
  SELECT comparator INTO v_cmp FROM agent.monitor_triggers WHERE label = '__t_mon_s210_kurs__';
  IF (v->>'ok')::boolean THEN
    RAISE EXCEPTION 'FAIL [S2.10] comparator ">=" still ignoriert (gespeichert %), erwartet ok:false, got %', v_cmp, v;
  END IF;
  RAISE NOTICE 'PASS [S2.10]';
END $$;

DO $$
DECLARE v JSONB; v_id INT;
BEGIN
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, due_date, check_interval, status, retired_by_plan_at)
  VALUES ('__t_ret__', 'Vom Plan weg', 'date', core.fn_today() + 5, interval '1 day', 'disabled', now()) RETURNING id INTO v_id;
  v := agent.fn_set_monitor_trigger('{"domain":"__t_ret__","label":"Vom Plan weg","action_note":"x"}'::jsonb);
  IF (SELECT retired_by_plan_at FROM agent.monitor_triggers WHERE id = v_id) IS NULL THEN RAISE EXCEPTION 'FAIL [retired] Stempel ohne Statusaenderung verloren'; END IF;
  v := agent.fn_set_monitor_trigger('{"domain":"__t_ret__","label":"Vom Plan weg","status":"armed"}'::jsonb);
  IF (SELECT retired_by_plan_at FROM agent.monitor_triggers WHERE id = v_id) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [retired] Statusaenderung loescht den Stempel nicht'; END IF;
END $$;

-- Absturz-Waechter: eine nachtraeglich gesetzte Sprung-Grenze wird mit verstaendlichem Grund abgelehnt (nicht als rohe
-- Constraint-Meldung), weil sie den Alarm stumm schalten wuerde.
DO $$
DECLARE v jsonb; v_jump numeric;
BEGIN
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_dd_set__',
         'trigger_type','drawdown','acquisition_method','web_search','acquisition_prompt','Beispiel-Index Schlusskurs in EUR',
         'drawdown_pct',20,'expected_unit','EUR','check_interval','1 day'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [dd+jump set] Fixture: %', v; END IF;
  v := agent.fn_set_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_dd_set__','max_jump_pct','5'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%max_jump_pct%drawdown%'
     OR v->>'reason' ILIKE 'constraint violation%' THEN
    RAISE EXCEPTION 'FAIL [dd+jump set] erwartet {ok:false} mit verstaendlichem Grund, got %', v;
  END IF;
  SELECT max_jump_pct INTO v_jump FROM agent.monitor_triggers WHERE label = '__t_mon_dd_set__';
  IF v_jump IS NOT NULL THEN RAISE EXCEPTION 'FAIL [dd+jump set] max_jump_pct wurde trotzdem gesetzt (%)', v_jump; END IF;
  RAISE NOTICE 'PASS [dd+jump set] Sprung-Grenze am Absturz-Waechter abgelehnt';

  -- Zahl- und Schalter-Eingaben, die keine sind: freundliche Ablehnung statt Cast-Fehler, nichts geaendert
  v := agent.fn_set_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_dd_set__','warn_days_before','bald'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%warn_days_before%' THEN
    RAISE EXCEPTION 'FAIL [set warn_days_before Text]: got %', v; END IF;
  v := agent.fn_set_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_dd_set__','reset_peak','vielleicht'));
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' NOT ILIKE '%reset_peak%' THEN
    RAISE EXCEPTION 'FAIL [set reset_peak Text]: got %', v; END IF;
  -- nur Leerzeichen = nicht genannt: kein Cast-Fehler, Wert bleibt
  BEGIN
    v := agent.fn_set_monitor_trigger(jsonb_build_object('domain','__t_mon__','label','__t_mon_dd_set__','warn_days_before','  ','expected_unit','EUR'));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [set warn_days_before nur Leerzeichen wirft]: %', SQLERRM;
  END;
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [set warn_days_before nur Leerzeichen]: got %', v; END IF;
  RAISE NOTICE 'PASS [set] warn_days_before/reset_peak ohne lesbaren Wert abgelehnt';
END $$;

ROLLBACK;

-- Rhythmus-Wechsel setzt den Anker-Tag neu: auf Monate -> heutiger Tag (Start ist jetzt), auf Tage oder Stunden -> leer; Termin-Trigger bekommen keinen.
BEGIN;

DO $$
DECLARE
  v jsonb;
BEGIN
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain', '__t_mon__', 'label', '__t_mon_set_a__',
         'trigger_type', 'recurring_info', 'acquisition_method', 'none', 'check_interval', '7 days', 'action_note', 'x'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [set-anchor Fixture]: %', v; END IF;
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE label = '__t_mon_set_a__') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [set-anchor: Wochen ohne Anker]'; END IF;

  v := agent.fn_set_monitor_trigger(jsonb_build_object('domain', '__t_mon__', 'label', '__t_mon_set_a__', 'check_interval', '1 month'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [set-anchor: auf Monate]: %', v; END IF;
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE label = '__t_mon_set_a__') IS DISTINCT FROM extract(day FROM core.fn_today())::int THEN
    RAISE EXCEPTION 'FAIL [set-anchor: heutiger Tag]'; END IF;

  -- andere Aenderung (ohne Rhythmus) laesst den Anker stehen
  v := agent.fn_set_monitor_trigger(jsonb_build_object('domain', '__t_mon__', 'label', '__t_mon_set_a__', 'action_note', 'neu'));
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE label = '__t_mon_set_a__') IS DISTINCT FROM extract(day FROM core.fn_today())::int THEN
    RAISE EXCEPTION 'FAIL [set-anchor: bleibt bei anderer Aenderung]'; END IF;

  v := agent.fn_set_monitor_trigger(jsonb_build_object('domain', '__t_mon__', 'label', '__t_mon_set_a__', 'check_interval', '2 weeks'));
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE label = '__t_mon_set_a__') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [set-anchor: auf Wochen wieder leer]'; END IF;

  -- Termin-Trigger: nie ein Anker
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain', '__t_mon__', 'label', '__t_mon_set_d__', 'trigger_type', 'date',
         'due_date', (core.fn_today() + 90)::text, 'check_interval', '7 days', 'action_note', 'x'));
  v := agent.fn_set_monitor_trigger(jsonb_build_object('domain', '__t_mon__', 'label', '__t_mon_set_d__', 'check_interval', '1 month'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [set-anchor: Termin auf Monate]: %', v; END IF;
  IF (SELECT anchor_day FROM agent.monitor_triggers WHERE label = '__t_mon_set_d__') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [set-anchor: Termin ohne Anker]'; END IF;

  RAISE NOTICE 'PASS set [Anker-Tag: Rhythmus-Wechsel setzt ihn neu, Termine nie]';
END $$;

-- Neues Datum oder neue Vorwarnzeit zieht den naechsten Pruef-Zeitpunkt vor: sonst meldet ein langer Rhythmus zu spaet.
DO $$
DECLARE
  c RECORD; v JSONB; v_id INT; v_next TIMESTAMPTZ; v_want TIMESTAMPTZ; v_fail TEXT[] := '{}'; t DATE := core.fn_today();
BEGIN
  -- vorher: Frist in 200 Tagen, Vorwarnung 0, Rhythmus 30 Tage, naechste Pruefung in 25 Tagen; erwartet: Tage ab heute ('now' = sofort)
  FOR c IN SELECT * FROM (VALUES
      ('Frist vor der naechsten Pruefung',          jsonb_build_object('due_date', t + 10),                          '10'),
      ('Frist vorher, Vorwarnung beginnt spaeter',  jsonb_build_object('due_date', t + 10, 'warn_days_before', 3),   '7'),
      ('Vorwarnung laeuft schon',                   jsonb_build_object('due_date', t + 10, 'warn_days_before', 14),  'now'),
      ('Vorwarnung beginnt heute',                  jsonb_build_object('due_date', t + 10, 'warn_days_before', 10),  'now'),
      ('nur Vorwarnung, Beginn vor der Pruefung',   jsonb_build_object('warn_days_before', 180),                     '20'),
      ('nur Vorwarnung, Beginn danach',             jsonb_build_object('warn_days_before', 5),                       '25'),
      ('Frist nach der naechsten Pruefung',         jsonb_build_object('due_date', t + 90),                          '25'),
      ('dasselbe Datum noch einmal',                jsonb_build_object('due_date', t + 200),                         '25'),
      ('anderes Feld',                              jsonb_build_object('action_note', 'x'),                          '25')
    ) AS x(name, args, want) LOOP
    DELETE FROM agent.monitor_triggers WHERE label = 'Frist vorziehen';
    INSERT INTO agent.monitor_triggers (domain, label, trigger_type, due_date, check_interval, next_check_at)
    VALUES ('__test__', 'Frist vorziehen', 'date', t + 200, interval '30 days', (t + 25)::timestamptz) RETURNING id INTO v_id;
    v := agent.fn_set_monitor_trigger(jsonb_build_object('domain', '__test__', 'label', 'Frist vorziehen') || c.args);
    SELECT next_check_at INTO v_next FROM agent.monitor_triggers WHERE id = v_id;
    v_want := CASE WHEN c.want = 'now' THEN now() ELSE (t + c.want::int)::timestamptz END;
    IF NOT (v->>'ok')::boolean OR v_next IS DISTINCT FROM v_want THEN v_fail := v_fail || format('%s: %s statt %s (%s)', c.name, v_next, v_want, v); END IF;
  END LOOP;
  IF cardinality(v_fail) > 0 THEN RAISE EXCEPTION 'FAIL set [Pruefung vorziehen]: %', array_to_string(v_fail, ' ||| '); END IF;
  RAISE NOTICE 'PASS set [neue Frist/Vorwarnung zieht die Pruefung vor]';
END $$;
ROLLBACK;
