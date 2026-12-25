-- tests/db/finance/test_fn_savings_plan_next_execution.sql
-- Sparplan-Aenderung mit Stichtag nach der naechsten Ausfuehrung.
--   Beispiel: 50 EUR/Monat, Aenderung "ab +10 Tage 100 EUR", eine Ausfuehrung zu 50 EUR steht noch an.
--   * fn_set_savings_plan: der Split ist erlaubt, die naechste Ausfuehrung laeuft noch zu den alten Konditionen.
--   * fn_savings_plan_next_execution liefert das offene Vorkommen der alten rp (Kette) mit 50 EUR — dieselbe fn
--     speist Karte und Buchung; fn_book_savings_plan_execution stempelt genau diese rp, Abweichung gegen 50.
--   * Uebersprungen statt gebucht -> kein offenes Vorkommen mehr; nicht gefunden / nicht aktiv -> {ok:false}.
--   * Der Rat "als Einzelkauf eintragen" (code occurrence_skipped + skipped_due_date) kommt nur, wenn der juengste nicht mehr
--     offene Termin uebersprungen und der Kauf noch nicht eingetragen ist; sonst stuende eine Ausfuehrung doppelt im Depot.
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

-- E) uebersprungen gegen gebucht / noch nicht faellig (woechentlich, Termine T-9 und T-2)
DO $$
DECLARE
  T        DATE := CURRENT_DATE;
  v_settle INT; v_depot INT; v_rp INT; v_rp2 INT; v_res JSONB; r RECORD; v_dry JSONB; v_n INT := 0;
BEGIN
  v_settle := (finance.fn_create_account('{"name":"__test_spn_e_k__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name','__test_spn_e_d__','account_type','stocks_depot','currency','EUR',
    'settlement_id', v_settle))->>'account_id')::int;
  -- a = Termin T-9, b = Termin T-2: s uebersprungen, g gebucht, '' gibt es nicht; geteilt = b liegt auf der Folge-rp;
  -- einzel = Tag eines Einzelkaufs desselben Papiers (Tage vor heute)
  FOR r IN SELECT * FROM (VALUES
      ('gebucht',                         'g', 'g', false, NULL::int, false),
      ('juengster uebersprungen',         'g', 's', false, NULL,      true),
      ('alle uebersprungen',              's', 's', false, NULL,      true),
      ('juengster gebucht, aelterer nicht', 's', 'g', false, NULL,    false),
      ('Kette: juengster gebucht',        's', 'g', true,  NULL,      false),
      ('Kette: juengster uebersprungen',  'g', 's', true,  NULL,      true),
      ('noch nicht faellig',              '',  '',  false, NULL,      false),
      ('Einzelkauf schon eingetragen',    'g', 's', false, 1,         false),
      ('Einzelkauf vor dem Termin',       'g', 's', false, 5,         true)
    ) x(fall, a, b, geteilt, einzel, rat) LOOP
    v_n := v_n + 1;
    v_res := finance.fn_create_savings_plan(jsonb_build_object('name','__test_spn_e' || v_n,'depot_name','__test_spn_e_d__',
      'isin','DE00SPNTST' || lpad(v_n::text, 2, '0'),'symbol','SPN' || v_n,'security_name','Papier ' || v_n,'amount',90,'schedule_interval',1,'schedule_unit','week',
      'depot_execution_days','none','first_payment_date',(CASE WHEN r.a = '' THEN T + 5 ELSE T - 9 END)::text));
    v_rp := (v_res->>'recurring_payment_id')::int;
    IF v_rp IS NULL THEN RAISE EXCEPTION 'SETUP %: %', r.fall, v_res; END IF;
    v_rp2 := v_rp;
    IF r.geteilt THEN
      v_rp2 := (finance.fn_split_recurring_payment(v_rp, T - 4, -100, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;
      IF v_rp2 IS NULL OR v_rp2 = v_rp THEN RAISE EXCEPTION 'SETUP % Split', r.fall; END IF;
    END IF;
    IF r.a = 's' THEN INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp, T - 9); END IF;
    IF r.b = 's' THEN INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp2, T - 2); END IF;
    WHILE (SELECT count(*) FROM finance.fn_recurring_due_open(T) o WHERE o.recurring_payment_id IN (v_rp, v_rp2)) > 0 LOOP
      v_res := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name','__test_spn_e' || v_n,'shares',1,'price_per_share',90));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP % Buchung: %', r.fall, v_res; END IF;
    END LOOP;
    IF r.einzel IS NOT NULL THEN
      v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id',v_depot,'settlement_id',v_settle,'isin','DE00SPNTST' || lpad(v_n::text, 2, '0'),
        'symbol','SPN' || v_n,'shares',1,'price_per_share',90,'quote_currency','EUR','transaction_date',(T - r.einzel)::text));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP % Einzelkauf: %', r.fall, v_res; END IF;
    END IF;

    v_res := finance.fn_savings_plan_next_execution(jsonb_build_object('savings_plan_name','__test_spn_e' || v_n));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false
       OR (v_res->>'code' IS NOT DISTINCT FROM 'occurrence_skipped') <> r.rat
       OR (v_res->>'skipped_due_date')::date IS DISTINCT FROM (CASE WHEN r.rat THEN T - 2 END)
       OR (v_res->>'reason' LIKE '%Do not book it as a single purchase%') = r.rat
       OR (r.rat AND (v_res->>'reason' NOT LIKE '%' || (T - 2) || '%' OR v_res->>'reason' NOT LIKE '%offer tool_book_stock_buy%')) THEN
      RAISE EXCEPTION 'FAIL next_exec [E %]: Rat erwartet %, got %', r.fall, r.rat, v_res; END IF;
    -- Buchung und Probelauf reichen denselben Grund weiter
    v_dry := jsonb_build_object('savings_plan_name','__test_spn_e' || v_n,'shares',1,'price_per_share',90);
    IF finance.fn_book_savings_plan_execution(v_dry) IS DISTINCT FROM v_res
       OR core.fn_dry_run('finance.fn_book_savings_plan_execution(jsonb)'::regprocedure, v_dry)->>'code' IS DISTINCT FROM v_res->>'code' THEN
      RAISE EXCEPTION 'FAIL next_exec [E % durchgereicht]', r.fall; END IF;
  END LOOP;
  RAISE NOTICE 'PASS next_exec [E: Rat nur bei uebersprungenem, nicht gebuchtem juengsten Termin (% Faelle)]', v_n;
END $$;

ROLLBACK;
