-- tests/db/finance/test_fn_savings_plan_next_execution.sql
-- Sparplan-Aenderung mit Stichtag nach der naechsten Ausfuehrung.
--   Beispiel: 50 EUR/Monat, Aenderung "ab +10 Tage 100 EUR", eine Ausfuehrung zu 50 EUR steht noch an.
--   * fn_set_savings_plan: der Split ist erlaubt, die naechste Ausfuehrung laeuft noch zu den alten Konditionen.
--   * fn_savings_plan_next_execution liefert das offene Vorkommen der alten rp (Kette) mit 50 EUR — dieselbe fn
--     speist Karte und Buchung; fn_book_savings_plan_execution stempelt genau diese rp, Abweichung gegen 50.
--   * Uebersprungen statt gebucht -> kein offenes Vorkommen mehr; nicht gefunden / nicht aktiv -> {ok:false}.
--   * code occurrence_skipped nennt alle uebersprungenen, nicht gebuchten Termine (skipped_due_dates) und schon eingetragene
--     Einzelkaeufe des Papiers (single_purchases): der Agent fragt, welche Ausfuehrung gemeint ist, statt zu raten.
--     execution_date (vom Nutzer genannter Kauftag) nahe einem uebersprungenen Termin -> nicht still den offenen nehmen.
BEGIN;

DO $$
DECLARE
  v_res    JSONB;
  v_settle INT;
  v_plan   INT;
  v_rp1    INT;
  v_rp2    INT;
  v_tx     INT;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_spn_settle__','account_type','cash',
    'currency','EUR'))->>'account_id')::int INTO v_settle;
  PERFORM finance.fn_create_account(jsonb_build_object('name','__test_spn_depot__','account_type','stocks_depot',
    'currency','EUR','settlement_id', v_settle));

  -- A) Stichtag nach der naechsten (kuenftigen) Ausfuehrung -> Split jetzt erlaubt
  SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_spn_a__','depot_name','__test_spn_depot__',
    'isin','IE00B3RBWM25','symbol','VWCE','security_name','Vanguard FTSE All-World','amount',50,
    'schedule_interval',1,'schedule_unit','month','first_payment_date',(CURRENT_DATE + 5)::text)) INTO v_res;
  v_rp1 := (v_res->>'recurring_payment_id')::int;
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_spn_a__','new_amount',100,
    'valid_from',(CURRENT_DATE + 20)::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL next_exec [Split nach naechster Ausfuehrung]: erwartet ok, got %', v_res; END IF;
  -- das Vorkommen +5 bleibt auf der alten rp (50) faellig
  IF NOT EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(CURRENT_DATE + 5) o
                 WHERE o.recurring_payment_id = v_rp1 AND o.due_date = CURRENT_DATE + 5) THEN
    RAISE EXCEPTION 'FAIL next_exec [altes Vorkommen]: +5 auf der alten rp nicht mehr faellig'; END IF;
  RAISE NOTICE 'PASS next_exec [Split mit Stichtag nach der naechsten Ausfuehrung erlaubt]';

  -- B) faelliges Vorkommen der alten rp: Lese-fn + Buchung (Split direkt ueber den Helfer, Vorkommen schon faellig)
  SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_spn_b__','depot_name','__test_spn_depot__',
    'isin','IE00B4L5Y983','symbol','IUSQ','security_name','iShares MSCI World','amount',50,
    'schedule_interval',1,'schedule_unit','month','first_payment_date',(CURRENT_DATE - 2)::text)) INTO v_res;
  v_plan := (v_res->>'savings_plan_id')::int;
  v_rp1  := (v_res->>'recurring_payment_id')::int;
  SELECT finance.fn_split_recurring_payment(v_rp1, CURRENT_DATE + 10, -100, NULL, NULL, NULL, NULL, NULL, NULL) INTO v_res;
  v_rp2 := (v_res->>'recurring_payment_id')::int;
  IF (SELECT recurring_payment_id FROM finance.savings_plans WHERE id = v_plan) IS DISTINCT FROM v_rp2 THEN
    RAISE EXCEPTION 'FAIL next_exec [Kopf-Regel Sparplan]'; END IF;

  SELECT finance.fn_savings_plan_next_execution(jsonb_build_object('savings_plan_name','__test_spn_b__')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (v_res->>'due_date')::date IS DISTINCT FROM CURRENT_DATE - 2
     OR (v_res->>'recurring_payment_id')::int IS DISTINCT FROM v_rp1
     OR (v_res->>'plan_amount')::numeric IS DISTINCT FROM 50
     OR (v_res->>'settlement_account_id')::int IS DISTINCT FROM v_settle
     OR v_res->>'currency' IS DISTINCT FROM 'EUR'
     OR v_res->>'symbol' IS DISTINCT FROM 'IUSQ' THEN
    RAISE EXCEPTION 'FAIL next_exec [Lese-fn]: %', v_res; END IF;
  RAISE NOTICE 'PASS next_exec [Lese-fn: altes Vorkommen, alte rp, 50 EUR, Verrechnungskonto, EUR]';

  SELECT finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name','__test_spn_b__',
    'shares',2,'price_per_share',25)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (v_res->>'plan_amount')::numeric IS DISTINCT FROM 50
     OR (v_res->>'variance')::numeric IS DISTINCT FROM 0
     OR (v_res->>'due_date')::date IS DISTINCT FROM CURRENT_DATE - 2 THEN
    RAISE EXCEPTION 'FAIL next_exec [Buchung]: %', v_res; END IF;
  v_tx := (v_res->>'buy_tx_id')::int;
  IF (SELECT recurring_payment_id FROM finance.transactions WHERE id = v_tx) IS DISTINCT FROM v_rp1 THEN
    RAISE EXCEPTION 'FAIL next_exec [Stempel]: erwartet alte rp %', v_rp1; END IF;
  RAISE NOTICE 'PASS next_exec [Buchung stempelt die alte rp, Abweichung gegen 50 EUR = 0]';

  SELECT finance.fn_savings_plan_next_execution(jsonb_build_object('savings_plan_name','__test_spn_b__')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL next_exec [nichts offen]: erwartet ok:false, got %', v_res; END IF;
  RAISE NOTICE 'PASS next_exec [nach der Buchung nichts offen -> ok:false]';

  -- C) altes Vorkommen uebersprungen statt gebucht -> nichts offen
  SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_spn_c__','depot_name','__test_spn_depot__',
    'isin','IE00BK5BQT80','symbol','VWCE2','security_name','Vanguard 2','amount',50,
    'schedule_interval',1,'schedule_unit','month','first_payment_date',(CURRENT_DATE - 2)::text)) INTO v_res;
  v_rp1 := (v_res->>'recurring_payment_id')::int;
  PERFORM finance.fn_split_recurring_payment(v_rp1, CURRENT_DATE + 10, -100, NULL, NULL, NULL, NULL, NULL, NULL);
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp1, ((CURRENT_DATE - 2)::text)::date) ON CONFLICT DO NOTHING;
  SELECT finance.fn_savings_plan_next_execution(jsonb_build_object('savings_plan_name','__test_spn_c__')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL next_exec [uebersprungen]: erwartet ok:false, got %', v_res; END IF;
  RAISE NOTICE 'PASS next_exec [altes Vorkommen uebersprungen -> nichts offen]';

  -- D) unbekannter / pausierter Plan -> ok:false
  SELECT finance.fn_savings_plan_next_execution(jsonb_build_object('savings_plan_name','__test_spn_gibtsnicht__')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL next_exec [unbekannt]: %', v_res; END IF;
  PERFORM finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_spn_a__','status','paused'));
  SELECT finance.fn_savings_plan_next_execution(jsonb_build_object('savings_plan_name','__test_spn_a__')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL next_exec [pausiert]: %', v_res; END IF;
  RAISE NOTICE 'PASS next_exec [unbekannt/pausiert -> ok:false]';
END $$;

-- E) uebersprungene Termine nennen statt raten. Tage vor heute; Takt: w = woechentlich, m = monatlich ab p_first
DO $$
DECLARE
  T        DATE := CURRENT_DATE;
  v_settle INT; v_depot INT; v_rp INT; v_rp2 INT; v_res JSONB; r RECORD; v_in JSONB; v_n INT := 0; v_x INT; v_isin TEXT;
  v_soll   JSONB;
BEGIN
  v_settle := (finance.fn_create_account(jsonb_build_object('name','__test_spn_e_k__','account_type','cash','currency','EUR','opening_balance',5000,
    'opening_balance_date',(T - 200)::text))->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name','__test_spn_e_d__','account_type','stocks_depot','currency','EUR',
    'settlement_id', v_settle))->>'account_id')::int;
  -- skip = uebersprungen, die uebrigen faelligen Termine werden gebucht (bis auf `offen` juengste); teilung = Beginn der
  -- Folge-rp; kauf = Einzelkaeufe desselben Papiers; tag = vom Nutzer genannter Kauftag
  -- soll = genannte Termine (NULL = kein Rat), soll_kauf = genannte Einzelkaeufe, soll_ok = offener Termin wird genommen
  FOR r IN SELECT * FROM (VALUES
      ('monatlich: aelterer uebersprungen, juengerer gebucht', 'm', 45, ARRAY[45], 0, NULL::int, '{}'::int[], NULL::text, false, ARRAY[45], '{}'::int[], NULL::int),
      ('woechentlich: T-15 uebersprungen, danach gebucht',     'w', 15, ARRAY[15],      0, NULL, '{}', NULL,   false, ARRAY[15],    '{}',       NULL),
      ('juengster uebersprungen',                              'w',  9, ARRAY[2],       0, NULL, '{}', NULL,   false, ARRAY[2],     '{}',       NULL),
      ('zwei uebersprungen, juengerer als Einzelkauf',         'w',  9, ARRAY[9, 2],    0, NULL, '{2}', NULL,  false, ARRAY[2, 9],  '{2}',      NULL),
      ('unabhaengiger Zukauf danach',                          'w', 16, ARRAY[16],      0, NULL, '{1}', NULL,  false, ARRAY[16],    '{1}',      NULL),
      ('Einzelkauf einen Tag vor dem Termin',                  'w',  9, ARRAY[2],       0, NULL, '{3}', NULL,  false, ARRAY[2],     '{3}',      NULL),
      ('Einzelkauf lange vor dem Termin',                      'w',  9, ARRAY[2],       0, NULL, '{30}', NULL, false, ARRAY[2],     '{}',       NULL),
      ('alles gebucht',                                        'w',  9, '{}',           0, NULL, '{}', NULL,   false, NULL,         '{}',       NULL),
      ('noch nicht faellig',                                   'w', -5, '{}',           0, NULL, '{}', NULL,   false, NULL,         '{}',       NULL),
      ('pausiert mit uebersprungenem Termin',                  'w',  9, ARRAY[2],       0, NULL, '{}', NULL,   true,  ARRAY[2],     '{}',       NULL),
      ('pausiert ohne uebersprungenen Termin',                 'w',  9, '{}',           0, NULL, '{}', NULL,   true,  NULL,         '{}',       NULL),
      ('Kette: alte rp uebersprungen, neue gebucht',           'w',  9, ARRAY[9],       0, 4,    '{}', NULL,   false, ARRAY[9],     '{}',       NULL),
      ('Kette: alte rp gebucht, neue uebersprungen',           'w',  9, ARRAY[2],       0, 4,    '{}', NULL,   false, ARRAY[2],     '{}',       NULL),
      ('offener Termin, kein Tag genannt',                     'w',  9, ARRAY[9],       1, NULL, '{}', NULL,   false, NULL,         '{}',       2),
      ('offener Termin, Tag beim uebersprungenen',             'w',  9, ARRAY[9],       1, NULL, '{}', '-8 days', false, ARRAY[9],  '{}',       NULL),
      ('offener Termin, Tag beim offenen',                     'w',  9, ARRAY[9],       1, NULL, '{}', '-3 days', false, NULL,      '{}',       2),
      ('offener Termin, heute',                                'w',  9, ARRAY[9],       1, NULL, '{}', 'today', false, NULL,        '{}',       2),
      ('acht uebersprungen: die sechs juengsten',              'w', 51, ARRAY[51,44,37,30,23,16,9,2], 0, NULL, '{}', NULL, false, ARRAY[2,9,16,23,30,37], '{}', NULL),
      ('acht uebersprungen: die sechs um den Tag',             'w', 51, ARRAY[51,44,37,30,23,16,9,2], 0, NULL, '{}', '-50 days', false, ARRAY[16,23,30,37,44,51], '{}', NULL)
    ) x(fall, takt, erster, skip, offen, teilung, kauf, tag, pause, soll, soll_kauf, soll_ok) LOOP
    v_n := v_n + 1;
    v_isin := 'DE00SPNTST' || lpad(v_n::text, 2, '0');
    v_res := finance.fn_create_savings_plan(jsonb_build_object('name','__test_spn_e' || v_n,'depot_name','__test_spn_e_d__',
      'isin',v_isin,'symbol','SPN' || v_n,'security_name','Papier ' || v_n,'amount',90,'schedule_interval',1,
      'schedule_unit',CASE r.takt WHEN 'w' THEN 'week' ELSE 'month' END,
      'depot_execution_days','none','first_payment_date',(T - r.erster)::text));
    v_rp := (v_res->>'recurring_payment_id')::int;
    IF v_rp IS NULL THEN RAISE EXCEPTION 'SETUP %: %', r.fall, v_res; END IF;
    v_rp2 := v_rp;
    IF r.teilung IS NOT NULL THEN
      v_rp2 := (finance.fn_split_recurring_payment(v_rp, T - r.teilung, -100, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;
      IF v_rp2 IS NULL OR v_rp2 = v_rp THEN RAISE EXCEPTION 'SETUP % Split', r.fall; END IF;
    END IF;
    FOREACH v_x IN ARRAY r.skip LOOP
      INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
      VALUES (CASE WHEN v_x > COALESCE(r.teilung, 0) THEN v_rp ELSE v_rp2 END, T - v_x);
    END LOOP;
    WHILE (SELECT count(*) FROM finance.fn_recurring_due_open(T) o WHERE o.recurring_payment_id IN (v_rp, v_rp2)) > r.offen LOOP
      v_res := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name','__test_spn_e' || v_n,'shares',1,'price_per_share',90));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP % Buchung: %', r.fall, v_res; END IF;
    END LOOP;
    FOREACH v_x IN ARRAY r.kauf LOOP
      v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id',v_depot,'settlement_id',v_settle,'isin',v_isin,
        'symbol','SPN' || v_n,'shares','1.5','price_per_share',60,'quote_currency','EUR','transaction_date',(T - v_x)::text));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP % Einzelkauf: %', r.fall, v_res; END IF;
    END LOOP;
    IF r.pause THEN PERFORM finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_spn_e' || v_n,'status','paused')); END IF;

    v_in := jsonb_strip_nulls(jsonb_build_object('savings_plan_name','__test_spn_e' || v_n,'shares',1,'price_per_share',90,'execution_date',r.tag));
    v_res := finance.fn_savings_plan_next_execution(v_in);
    IF r.soll_ok IS NOT NULL THEN
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'due_date')::date IS DISTINCT FROM T - r.soll_ok THEN
        RAISE EXCEPTION 'FAIL next_exec [E %]: offener Termin T-% erwartet, got %', r.fall, r.soll_ok, v_res; END IF;
      CONTINUE;
    END IF;
    v_soll := (SELECT jsonb_agg(T - d ORDER BY o) FROM unnest(r.soll) WITH ORDINALITY u(d, o));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false
       OR (v_res->>'code' IS NOT DISTINCT FROM 'occurrence_skipped') <> (v_soll IS NOT NULL)
       OR v_res->'skipped_due_dates' IS DISTINCT FROM v_soll THEN
      RAISE EXCEPTION 'FAIL next_exec [E %]: Termine % erwartet, got %', r.fall, v_soll, v_res; END IF;
    IF v_soll IS NULL THEN
      IF v_res->>'reason' LIKE '%offer tool_book_stock_buy%' OR r.pause <> (v_res->>'reason' LIKE '%paused%')
         OR NOT r.pause AND v_res->>'reason' NOT LIKE '%Do not book it as a single purchase%' THEN
        RAISE EXCEPTION 'FAIL next_exec [E % Grund ohne Rat]: %', r.fall, v_res; END IF;
    ELSE
      IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_soll) d WHERE strpos(v_res->>'reason', d) = 0)
         OR v_res->>'reason' NOT LIKE '%Ask the user which%tool_book_stock_buy%' OR v_res->>'reason' LIKE '%lready booked for this period%'
         OR r.pause <> (v_res->>'reason' LIKE '%paused%')
         OR (cardinality(r.skip) > 6) <> (v_res->>'reason' LIKE '%2 more%') THEN
        RAISE EXCEPTION 'FAIL next_exec [E % Grund]: %', r.fall, v_res; END IF;
      -- schon eingetragene Einzelkaeufe mit Datum, Stueckzahl und Betrag
      IF v_res->'single_purchases' IS DISTINCT FROM (SELECT COALESCE(jsonb_agg(jsonb_build_object('date', T - d, 'shares', 1.5, 'amount', 90.00,
             'currency', 'EUR', 'takeover', false)), '[]'::jsonb) FROM unnest(r.soll_kauf) d)
         OR (cardinality(r.soll_kauf) > 0) <> (v_res->>'reason' LIKE '%(1.5 units, 90.00 EUR)%never enter a second one unasked%') THEN
        RAISE EXCEPTION 'FAIL next_exec [E % Einzelkauf genannt]: %', r.fall, v_res; END IF;
      -- schon gebuchte Termine seit dem aeltesten genannten: Verbot mit wahrem Grund
      IF EXISTS (SELECT 1 FROM finance.transactions b WHERE b.recurring_payment_id IN (v_rp, v_rp2) AND b.recurring_due_date > T - r.soll[cardinality(r.soll)]
                   AND v_res->>'reason' NOT LIKE '%Already booked%' || b.recurring_due_date || '%') THEN
        RAISE EXCEPTION 'FAIL next_exec [E % gebuchte Termine]: %', r.fall, v_res; END IF;
    END IF;
    IF finance.fn_book_savings_plan_execution(v_in) IS DISTINCT FROM v_res
       OR core.fn_dry_run('finance.fn_book_savings_plan_execution(jsonb)'::regprocedure, v_in)->>'code' IS DISTINCT FROM v_res->>'code' THEN
      RAISE EXCEPTION 'FAIL next_exec [E % durchgereicht]', r.fall; END IF;
  END LOOP;

  -- uebernommener Bestand steckt ebenfalls als Kauf im Depot: gekennzeichnet nennen; unlesbarer Tag -> kein Absturz
  v_res := finance.fn_create_savings_plan(jsonb_build_object('name','__test_spn_f','depot_name','__test_spn_e_d__','isin','DE00SPNTST99','symbol','SPNF',
    'security_name','Papier F','amount',90,'schedule_interval',1,'schedule_unit','week','depot_execution_days','none','first_payment_date',(T - 2)::text));
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES ((v_res->>'recurring_payment_id')::int, T - 2);
  PERFORM finance.fn_book_stock_buy(jsonb_build_object('depot_id',v_depot,'settlement_id',v_settle,'isin','DE00SPNTST99','symbol','SPNF','shares',10,
    'price_per_share',50,'existing_position','true','transaction_date',(T - 1)::text));
  v_res := finance.fn_savings_plan_next_execution('{"savings_plan_name":"__test_spn_f"}');
  IF v_res->'single_purchases'->0->>'takeover' IS DISTINCT FROM 'true' OR v_res->>'reason' NOT LIKE '%taken over%' THEN
    RAISE EXCEPTION 'FAIL next_exec [F Uebernahme]: %', v_res; END IF;
  v_res := finance.fn_savings_plan_next_execution('{"savings_plan_name":"__test_spn_f","execution_date":"irgendwann"}');
  IF v_res->>'code' IS DISTINCT FROM 'invalid_date' THEN RAISE EXCEPTION 'FAIL next_exec [F Tag unlesbar]: %', v_res; END IF;
  RAISE NOTICE 'PASS next_exec [E/F: uebersprungene Termine und Einzelkaeufe genannt (% Faelle)]', v_n;
END $$;

ROLLBACK;
