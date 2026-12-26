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
--     Wegen einer Pause ausgefallene Termine zaehlen nur nahe am genannten Kauftag dazu (I, J).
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

-- G) genannter Kauftag gegen offene und gebuchte Termine, naechste Faelligkeit, begrenzte Liste. Tage vor heute, Takt in Wochen
DO $$
DECLARE
  T DATE := CURRENT_DATE;
  v_settle INT; v_rp INT; v_res JSONB; v_in JSONB; v_n INT := 0; v_x INT; r RECORD; v_reason TEXT;
BEGIN
  v_settle := (finance.fn_create_account(jsonb_build_object('name','__test_spn_g_k__','account_type','cash','currency','EUR','opening_balance',5000,
    'opening_balance_date',(T - 200)::text))->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name','__test_spn_g_d__','account_type','stocks_depot','currency','EUR','settlement_id', v_settle));
  -- gebucht/skip = Termine; teilung = Beginn der Folge-rp. soll_ok = genommener offener Termin; soll_code sonst; soll_dup = genannter
  -- gebuchter Termin; text/nie = muss/darf nicht im reason stehen (Tage als <n>); soll_liste/soll_mehr = booked_due_dates/booked_more
  FOR r IN SELECT * FROM (VALUES
      ('zwei offen, heute genannt',                 1,  7, '{}'::int[], '{}'::int[], NULL::int, 'today'::text, 0::int, NULL::text, NULL::int, NULL::text, NULL::text, NULL::int[], NULL::int),
      ('zwei offen, Tag beim aelteren',             1,  7, '{}', '{}', NULL, '-6 days',  7, NULL, NULL, NULL, NULL, NULL, NULL),
      ('zwei offen, kein Tag',                      1,  7, '{}', '{}', NULL, NULL,       7, NULL, NULL, NULL, NULL, NULL, NULL),
      ('zwei offen, gleicher Abstand',              2, 14, '{}', '{}', NULL, '-7 days', 14, NULL, NULL, NULL, NULL, NULL, NULL),
      ('gebuchter Kauf noch einmal gemeldet',       1,  7, '{7}', '{}', NULL, '-7 days', NULL, 'occurrence_booked', 7, '%due <0> (only if the user means that one, call again without execution_date)%', NULL, NULL, NULL),
      ('gebucht, Tag naeher am offenen',            1,  7, '{7}', '{}', NULL, '-3 days', 0, NULL, NULL, NULL, NULL, NULL, NULL),
      ('gebucht und offen, gleicher Abstand',       2, 14, '{14}', '{}', NULL, '-7 days', 0, NULL, NULL, NULL, NULL, NULL, NULL),
      ('gebucht, danach zwei offen: der frueheste', 1, 14, '{14}', '{}', NULL, '-14 days', NULL, 'occurrence_booked', 14, '%due <7> (only if%', NULL, NULL, NULL),
      ('gebucht naeher als uebersprungen',          1, 14, '{7}', '{14}', NULL, '-7 days', NULL, 'occurrence_booked', 7, '%due <0> (only if%', NULL, NULL, NULL),
      ('uebersprungen naeher als gebucht',          1, 14, '{7}', '{14}', NULL, '-13 days', NULL, 'occurrence_skipped', NULL, '%due <0> (only if%', NULL, '{7}', 0),
      ('nichts offen, Tag beim gebuchten',          1,  9, '{9}', '{2}', NULL, '-9 days', NULL, 'occurrence_booked', 9, '%next one is due <-5>%without execution_date to see the skipped%', NULL, NULL, NULL),
      ('uebersprungen, naechster noch nicht faellig', 1, 5, '{}', '{5}', NULL, NULL, NULL, 'occurrence_skipped', NULL, '%is open; the next one is due <-2>.%', NULL, '{}', 0),
      ('alles gebucht: naechster Termin',           1,  5, '{5}', '{}', NULL, NULL, NULL, '-', NULL, '%The next one is due <-2>.%', NULL, NULL, NULL),
      ('noch nicht faellig: erster Termin',         1, -5, '{}', '{}', NULL, NULL, NULL, '-', NULL, '%The next one is due <-5>.%', NULL, NULL, NULL),
      ('naechster Termin auf der alten rp',         1,  5, '{5}', '{}', -3, NULL, NULL, '-', NULL, '%The next one is due <-2>.%', NULL, NULL, NULL),
      ('acht gebucht: die sechs juengsten',         1, 57, '{50,43,36,29,22,15,8,1}', '{57}', NULL, NULL, NULL, 'occurrence_skipped', NULL, '%Already booked%due <1>, %<36> and 2 more.%', '%<43>%', '{1,8,15,22,29,36}', 2),
      ('acht gebucht: die sechs um den Tag',        1, 57, '{50,43,36,29,22,15,8,1}', '{57}', NULL, '-57 days', NULL, 'occurrence_skipped', NULL, '%Already booked%<50> and 2 more.%', '%<8>%', '{15,22,29,36,43,50}', 2)
    ) x(fall, wochen, erster, gebucht, skip, teilung, tag, soll_ok, soll_code, soll_dup, text_soll, text_nie, soll_liste, soll_mehr) LOOP
    v_n := v_n + 1;
    v_res := finance.fn_create_savings_plan(jsonb_build_object('name','__test_spn_g' || v_n,'depot_name','__test_spn_g_d__',
      'isin','DE00SPNGST' || lpad(v_n::text, 2, '0'),'symbol','SPG' || v_n,'security_name','Papier ' || v_n,'amount',90,'schedule_interval',r.wochen,
      'schedule_unit','week','depot_execution_days','none','first_payment_date',(T - r.erster)::text));
    v_rp := (v_res->>'recurring_payment_id')::int;
    IF v_rp IS NULL THEN RAISE EXCEPTION 'SETUP %: %', r.fall, v_res; END IF;
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) SELECT v_rp, T - d FROM unnest(r.skip) d;
    FOREACH v_x IN ARRAY r.gebucht LOOP
      v_res := finance.fn_book_savings_plan_execution(jsonb_build_object('recurring_payment_id',v_rp,'due_date',(T - v_x)::text,'shares',1,'price_per_share',90));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP % Buchung: %', r.fall, v_res; END IF;
    END LOOP;
    IF r.teilung IS NOT NULL THEN PERFORM finance.fn_split_recurring_payment(v_rp, T - r.teilung, -100, NULL, NULL, NULL, NULL, NULL, NULL); END IF;

    v_in := jsonb_strip_nulls(jsonb_build_object('savings_plan_name','__test_spn_g' || v_n,'shares',1,'price_per_share',90,'execution_date',r.tag));
    v_res := finance.fn_savings_plan_next_execution(v_in);
    IF r.soll_ok IS NOT NULL THEN
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'due_date')::date IS DISTINCT FROM T - r.soll_ok THEN
        RAISE EXCEPTION 'FAIL next_exec [G %]: Termin T-% erwartet, got %', r.fall, r.soll_ok, v_res; END IF;
      -- die Buchung nimmt den Termin der Karte
      v_res := finance.fn_book_savings_plan_execution(v_in);
      IF (v_res->>'due_date')::date IS DISTINCT FROM T - r.soll_ok
         OR NOT EXISTS (SELECT 1 FROM finance.transactions b WHERE b.recurring_payment_id = v_rp AND b.recurring_due_date = T - r.soll_ok) THEN
        RAISE EXCEPTION 'FAIL next_exec [G % gebucht]: %', r.fall, v_res; END IF;
      CONTINUE;
    END IF;
    v_reason := v_res->>'reason';
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR COALESCE(v_res->>'code', '-') <> r.soll_code
       OR (v_res->>'booked_due_date')::date IS DISTINCT FROM T - r.soll_dup
       OR r.soll_dup IS NOT NULL AND v_reason NOT LIKE '%due ' || (T - r.soll_dup) || ', which is already booked; never enter it again%' THEN
      RAISE EXCEPTION 'FAIL next_exec [G %]: % erwartet, got %', r.fall, r.soll_code, v_res; END IF;
    -- <n> -> Datum
    FOR v_x IN SELECT (m[1])::int FROM regexp_matches(r.text_soll || COALESCE(r.text_nie, ''), '<(-?\d+)>', 'g') m LOOP
      r.text_soll := replace(r.text_soll, '<' || v_x || '>', (T - v_x)::text);
      r.text_nie  := replace(r.text_nie,  '<' || v_x || '>', (T - v_x)::text);
    END LOOP;
    IF v_reason NOT LIKE r.text_soll OR v_reason LIKE r.text_nie THEN
      RAISE EXCEPTION 'FAIL next_exec [G % Grund]: % erwartet, got %', r.fall, r.text_soll, v_reason; END IF;
    IF r.soll_liste IS NOT NULL AND (v_res->'booked_due_dates' IS DISTINCT FROM (SELECT COALESCE(jsonb_agg(T - d ORDER BY o), '[]'::jsonb)
           FROM unnest(r.soll_liste) WITH ORDINALITY u(d, o)) OR (v_res->>'booked_more')::int IS DISTINCT FROM r.soll_mehr) THEN
      RAISE EXCEPTION 'FAIL next_exec [G % Liste]: %', r.fall, v_res; END IF;
    IF finance.fn_book_savings_plan_execution(v_in) IS DISTINCT FROM v_res THEN RAISE EXCEPTION 'FAIL next_exec [G % durchgereicht]', r.fall; END IF;
    -- keine Schleife: der genannte Ausweg (ohne execution_date) fuehrt zu einer anderen Auskunft
    IF r.soll_dup IS NOT NULL AND finance.fn_savings_plan_next_execution(v_in - 'execution_date')->>'code' IS NOT DISTINCT FROM 'occurrence_booked' THEN
      RAISE EXCEPTION 'FAIL next_exec [G % Schleife]', r.fall; END IF;
  END LOOP;
  RAISE NOTICE 'PASS next_exec [G: genannter Kauftag, naechste Faelligkeit, Liste (% Faelle)]', v_n;
END $$;

-- H) zwischen Karte und Tipp wird der gezeigte Termin anderswo gebucht -> Ablehnung statt still des naechsten Termins
DO $$
DECLARE
  T DATE := CURRENT_DATE; v_in JSONB; v_dry JSONB; v_res JSONB;
BEGIN
  PERFORM finance.fn_create_savings_plan(jsonb_build_object('name','__test_spn_h','depot_name','__test_spn_g_d__','isin','DE00SPNGST99','symbol','SPH',
    'security_name','Papier H','amount',90,'schedule_interval',1,'schedule_unit','week','depot_execution_days','none','first_payment_date',(T - 7)::text));
  v_in := '{"savings_plan_name":"__test_spn_h","shares":1,"price_per_share":90}';
  v_dry := core.fn_dry_run('finance.fn_book_savings_plan_execution(jsonb)'::regprocedure, v_in);
  IF (v_dry->>'due_date')::date IS DISTINCT FROM T - 7 THEN RAISE EXCEPTION 'FAIL next_exec [H Karte]: %', v_dry; END IF;
  PERFORM finance.fn_book_savings_plan_execution(v_in);
  v_res := finance.fn_book_savings_plan_execution(v_in || (v_dry->'effective'));
  IF v_res->>'code' IS DISTINCT FROM 'occurrence_booked' OR EXISTS (SELECT 1 FROM finance.transactions b
       JOIN finance.savings_plans s ON s.recurring_payment_id = b.recurring_payment_id WHERE s.name = '__test_spn_h' AND b.recurring_due_date = T) THEN
    RAISE EXCEPTION 'FAIL next_exec [H Karte = Buchung]: %', v_res; END IF;
  RAISE NOTICE 'PASS next_exec [H: die Buchung nimmt nur den Termin der Karte]';
END $$;

-- I) wegen einer Pause ausgefallene Termine sind keine uebersprungenen Ausfuehrungen: nur genannt, wenn der genannte Kauftag
--    am naechsten an ihnen liegt (hoechstens 5 Tage), und dann mit dem wahren Grund. Woechentlich ab T-30 (T-30, -23, -16, -9, -2); Pause ab T-20 ueber die echte fn
DO $$
DECLARE
  T DATE := CURRENT_DATE; v_settle INT; v_rp INT; v_n INT := 0; v_name TEXT; v_res JSONB; v_in JSONB; r RECORD; v_soll JSONB; v_bad TEXT := '';
BEGIN
  v_settle := (finance.fn_create_account('{"name":"__test_spn_g_k__","account_type":"cash","currency":"EUR"}')->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name','__test_spn_g_d__','account_type','stocks_depot','currency','EUR','settlement_id', v_settle));
  -- abgleich = T-23 beim Kontostand-Bestaetigen uebersprungen (sonst gebucht); offen = T-30 bleibt offen; soll_ok = offener Termin
  FOR r IN SELECT * FROM (VALUES
      ('nur Pause, kein Tag',               false, false, NULL::text, NULL::int[], NULL::int, NULL::int),
      ('nur Pause, genau der Tag',          false, false, '-9 days',  ARRAY[9],    NULL,      9),
      ('nur Pause, Tag danach',             false, false, '-8 days',  ARRAY[9],    NULL,      9),
      ('nur Pause, zwischen zweien: naeher am spaeteren', false, false, '-12 days', ARRAY[9], NULL, 9),
      ('nur Pause, zwischen zweien: naeher am frueheren', false, false, '-13 days', ARRAY[16], NULL, 16),
      ('nur Pause, Tag naeher am gebuchten T-23', false, false, '-20 days', NULL,  NULL,      NULL),
      ('Abgleich und Pause, kein Tag',      true,  false, NULL,       ARRAY[23],   NULL,      NULL),
      ('Abgleich und Pause, Tag der Pause', true,  false, '-16 days', ARRAY[16, 23], NULL,    16),
      ('Abgleich und Pause, Tag des Abgleichs', true, false, '-23 days', ARRAY[23], NULL,     NULL),
      ('offen und Pause, kein Tag',         false, true,  NULL,       NULL,        30,        NULL),
      ('offen und Pause, Tag danach',       false, true,  '-15 days', ARRAY[16],   NULL,      16),
      ('offen und Pause, genau der Tag',    false, true,  '-16 days', ARRAY[16],   NULL,      16)
    ) x(fall, abgleich, offen, tag, soll, soll_ok, pause) LOOP
    v_n := v_n + 1; v_name := '__test_spn_g' || v_n || '__';
    v_res := finance.fn_create_savings_plan(jsonb_build_object('name',v_name,'depot_name','__test_spn_g_d__','isin','DE00SPNTSG' || lpad(v_n::text, 2, '0'),
      'symbol','SPG' || v_n,'security_name','Papier G' || v_n,'amount',90,'schedule_interval',1,'schedule_unit','week','depot_execution_days','none',
      'first_payment_date',(T - 30)::text));
    v_rp := (v_res->>'recurring_payment_id')::int;
    IF r.abgleich THEN INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp, T - 23); END IF;
    IF NOT r.offen THEN PERFORM finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name',v_name,'shares',1,'price_per_share',90)); END IF;
    IF NOT r.abgleich THEN PERFORM finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name',v_name,'shares',1,'price_per_share',90,
      'execution_date',(T - 23)::text)); END IF;
    PERFORM finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name',v_name,'status','paused'));
    UPDATE finance.recurring_payments SET paused_since = T - 20 WHERE id = v_rp;
    v_res := finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name',v_name,'status','active'));
    IF (SELECT count(*) FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_rp AND due_date IN (T - 16, T - 9, T - 2)) <> 3 THEN
      RAISE EXCEPTION 'SETUP I %: %', r.fall, v_res; END IF;

    v_in := jsonb_strip_nulls(jsonb_build_object('savings_plan_name',v_name,'shares',1,'price_per_share',90,'execution_date',r.tag));
    v_res := finance.fn_savings_plan_next_execution(v_in);
    v_soll := (SELECT jsonb_agg(T - d ORDER BY o) FROM unnest(r.soll) WITH ORDINALITY u(d, o));
    IF v_res->'skipped_due_dates' IS DISTINCT FROM v_soll OR (v_res->>'due_date')::date IS DISTINCT FROM T - r.soll_ok
       OR (v_soll IS NULL AND v_res->>'reason' LIKE '%offer tool_book_stock_buy%')
       OR COALESCE(v_res->>'reason' LIKE '%plan was paused%due ' || (T - r.pause) || '%', false) <> (r.pause IS NOT NULL)
       OR COALESCE(v_res->>'reason' LIKE '%balance was confirmed%', false) <> (r.abgleich)
       OR v_res->>'reason' ~ ('balance was confirmed, not booked: due [^.]*(' || (T - 16) || '|' || (T - 9) || '|' || (T - 2) || ')')
       OR (r.soll_ok IS NULL AND finance.fn_book_savings_plan_execution(v_in) IS DISTINCT FROM v_res) THEN
      v_bad := v_bad || format(E'\n%s: soll %s, ist %s', r.fall, COALESCE(v_soll::text, 'T-' || r.soll_ok), v_res); END IF;
  END LOOP;
  IF v_bad <> '' THEN RAISE EXCEPTION 'FAIL next_exec [I]: %', v_bad; END IF;
  RAISE NOTICE 'PASS next_exec [I: wegen einer Pause ausgefallen (% Faelle)]', v_n;
END $$;

-- J) Kauf einige Tage neben dem Pausen-Termin P, monatlich: A gebucht, P Pause, O offen (oder gebucht). Der Kauftag gehoert zu P, wenn
--    er hoechstens 5 Tage entfernt ist und kein anderer Termin genauso nah liegt; sonst gilt dieselbe Antwort wie ohne Pause.
DO $$
DECLARE
  T DATE := CURRENT_DATE; v_settle INT; v_rp INT; v_n INT := 0; v_name TEXT; v_res JSONB; v_in JSONB; r RECORD; v_bad TEXT := '';
  a DATE := (CURRENT_DATE - 12 - interval '2 months')::date; p DATE; o DATE; v_basis DATE;
BEGIN
  p := (a + interval '1 month')::date; o := (a + interval '2 months')::date;
  v_settle := (finance.fn_create_account('{"name":"__test_spn_j_k__","account_type":"cash","currency":"EUR"}')->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name','__test_spn_j_d__','account_type','stocks_depot','currency','EUR','settlement_id', v_settle));
  -- Kauftag = basis + tag; neben = weiterer uebersprungener Termin 4 Tage nach basis (pause/abgleich), ergibt bei tag 2 Gleichstand
  FOR r IN SELECT * FROM (VALUES
      ('Tag danach, der naechste offen',        'p',  1, false, NULL::text, 'pause'),
      ('Tag danach, der naechste gebucht',      'p',  1, true,  NULL,       'pause'),
      ('fuenf Tage danach',                     'p',  5, false, NULL,       'pause'),
      ('sechs Tage danach, der naechste offen', 'p',  6, false, NULL,       'offen'),
      ('sechs Tage danach, alles gebucht',      'p',  6, true,  NULL,       'nichts'),
      ('drei Tage davor',                       'p', -3, false, NULL,       'pause'),
      ('sechs Tage davor',                      'p', -6, false, NULL,       'gebucht'),
      ('gleich weit vom offenen',               'o', -2, false, 'pause',    'offen'),
      ('gleich weit vom gebuchten',             'a',  2, false, 'pause',    'gebucht'),
      ('gleich weit vom Abgleich',              'p',  2, false, 'abgleich', 'abgleich'),
      ('naeher am Abgleich',                    'p',  3, false, 'abgleich', 'abgleich'),
      ('naeher an der Pause als am Abgleich',   'p',  1, false, 'abgleich', 'pause und abgleich')
    ) x(fall, basis, tag, alles, neben, soll) LOOP
    v_n := v_n + 1; v_name := '__test_spn_j' || v_n || '__';
    v_basis := CASE r.basis WHEN 'a' THEN a WHEN 'p' THEN p ELSE o END;
    v_res := finance.fn_create_savings_plan(jsonb_build_object('name',v_name,'depot_name','__test_spn_j_d__','isin','DE00SPNTSJ' || lpad(v_n::text, 2, '0'),
      'symbol','SPJ' || v_n,'security_name','Papier J' || v_n,'amount',90,'schedule_interval',1,'schedule_unit','month','depot_execution_days','none',
      'first_payment_date',a::text));
    v_rp := (v_res->>'recurring_payment_id')::int;
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date, paused) VALUES (v_rp, p, true);
    IF r.neben IS NOT NULL THEN
      INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date, paused)
      VALUES (v_rp, v_basis + CASE WHEN r.basis = 'o' THEN -4 ELSE 4 END, r.neben = 'pause'); END IF;
    v_in := jsonb_build_object('savings_plan_name',v_name,'shares',1,'price_per_share',90);
    FOR i IN 1 .. CASE WHEN r.alles THEN 2 ELSE 1 END LOOP
      v_res := finance.fn_book_savings_plan_execution(v_in);
      IF (v_res->>'due_date')::date IS DISTINCT FROM (CASE i WHEN 1 THEN a ELSE o END) THEN RAISE EXCEPTION 'SETUP J %: %', r.fall, v_res; END IF;
    END LOOP;

    v_in := v_in || jsonb_build_object('execution_date', (v_basis + r.tag)::text);
    v_res := finance.fn_savings_plan_next_execution(v_in);
    IF (CASE r.soll
        WHEN 'offen'   THEN (v_res->>'ok')::boolean AND (v_res->>'due_date')::date = o
        WHEN 'nichts'  THEN v_res->>'code' IS NULL AND v_res->>'reason' LIKE 'No open occurrence%'
        WHEN 'gebucht' THEN v_res->>'code' = 'occurrence_booked' AND (v_res->>'booked_due_date')::date = a
        ELSE v_res->>'code' = 'occurrence_skipped' AND v_res->'skipped_due_dates' = (CASE r.soll WHEN 'pause' THEN jsonb_build_array(p)
                 WHEN 'abgleich' THEN jsonb_build_array(p + 4) ELSE jsonb_build_array(p + 4, p) END)
             AND (v_res->>'reason' LIKE '%plan was paused: due ' || p || ' (%') = (r.soll LIKE 'pause%')
             AND (v_res->>'reason' LIKE '%balance was confirmed, not booked: due ' || (p + 4) || '.%') = (r.soll LIKE '%abgleich')
        END) IS DISTINCT FROM true
       OR (r.soll <> 'offen' AND finance.fn_book_savings_plan_execution(v_in) IS DISTINCT FROM v_res) THEN
      v_bad := v_bad || format(E'\n%s: soll %s (a=%s p=%s o=%s), ist %s', r.fall, r.soll, a, p, o, v_res); END IF;
  END LOOP;
  IF v_bad <> '' THEN RAISE EXCEPTION 'FAIL next_exec [J]: %', v_bad; END IF;
  RAISE NOTICE 'PASS next_exec [J: Kauf einige Tage neben dem Pausen-Termin (% Faelle)]', v_n;
END $$;


-- K) ein Kauf, den ein spaeterer Split sperrt, laesst seinen Termin offen (bank_statements.kept_open): er steht hinten, solange der Auszug
--    ihn traegt, und bleibt mit seinem Tag erreichbar. Termine T-9 und T-2
DO $$
DECLARE
  T DATE := CURRENT_DATE;
  v_settle INT; v_rp INT; v_ist TEXT;
BEGIN
  v_settle := (finance.fn_create_account(jsonb_build_object('name','__test_spn_h_k__','account_type','cash','currency','EUR','opening_balance',5000,
    'opening_balance_date',(T - 200)::text))->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name','__test_spn_h_d__','account_type','stocks_depot','currency','EUR','settlement_id', v_settle));
  v_rp := (finance.fn_create_savings_plan(jsonb_build_object('name','__test_spn_h__','depot_name','__test_spn_h_d__','isin','DE00SPNHST01','symbol','SPNH',
    'security_name','Papier H','amount',90,'schedule_interval',1,'schedule_unit','week','depot_execution_days','none','first_payment_date',(T - 9)::text))->>'recurring_payment_id')::int;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in, kept_open)
  VALUES (v_settle, T - 30, T - 3, 5000, 5000, 'EUR', 1, 0, 0, 0, jsonb_build_array(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', T - 9)));
  SELECT string_agg(COALESCE((T - (finance.fn_savings_plan_next_execution(jsonb_strip_nulls(jsonb_build_object('savings_plan_name','__test_spn_h__','execution_date',x.tag)))->>'due_date')::date)::text, '-'), ' ' ORDER BY x.o)
  INTO v_ist FROM (VALUES (1, NULL), (2, '-9 days'), (3, 'today')) x(o, tag);
  IF v_ist IS DISTINCT FROM '2 9 2' THEN RAISE EXCEPTION 'FAIL next_exec [K gesperrter Termin]: soll 2 9 2, ist %', v_ist; END IF;
  -- der Kauf am gebuchten Termin noch einmal gemeldet: der Rat nennt denselben Termin, den die fn ohne Tag naehme
  PERFORM finance.fn_book_savings_plan_execution(jsonb_build_object('recurring_payment_id',v_rp,'due_date',(T - 2)::text,'shares',1,'price_per_share',90));
  v_ist := finance.fn_savings_plan_next_execution('{"savings_plan_name":"__test_spn_h__"}')->>'due_date';
  IF v_ist IS DISTINCT FROM (T - 9)::text THEN RAISE EXCEPTION 'FAIL next_exec [K nur der gesperrte offen]: %', v_ist; END IF;
  RAISE NOTICE 'PASS next_exec [K: gesperrter Termin steht hinten]';
END $$;
ROLLBACK;
