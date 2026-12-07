-- tests/db/finance/test_fn_set_savings_plan.sql
-- Testet fn_set_savings_plan: Notiz-Update, Pause, Resume, Betrag-Validity-Split (neues RP,
--   altes RP beendet, plan.recurring_payment_id aktualisiert)
BEGIN;

DO $$
DECLARE
  v_result       JSONB;
  v_settle_id    INT;
  v_depot_id     INT;
  v_plan_id      INT;
  v_rp_id_old    INT;
  v_rp_id_new    INT;
  v_rp_status    TEXT;
  v_plan_status  TEXT;
  v_plan_rp      INT;
  v_old_valid_to DATE;
  v_new_amount   NUMERIC;
BEGIN

  -- Setup: Verrechnungskonto + Aktiendepot
  SELECT finance.fn_create_account(
    '{"name":"__test_ssp_settle__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_settle_id := (v_result->>'account_id')::int;

  SELECT finance.fn_create_account(jsonb_build_object(
    'name', '__test_ssp_depot__',
    'account_type', 'stocks_depot',
    'currency', 'EUR',
    'settlement_id', v_settle_id
  )) INTO v_result;
  v_depot_id := (v_result->>'account_id')::int;
  -- Depot-Kalender: echte 7-Tage-Abstaende (sonst fragt fn_resolve_plan_schedule beim Wechsel auf woechentlich nach)
  UPDATE finance.accounts SET plan_execution_days = '{}' WHERE id = v_depot_id;

  -- Setup: Sparplan
  SELECT finance.fn_create_savings_plan(jsonb_build_object(
    'name',              '__test_ssp_plan__',
    'depot_name',        '__test_ssp_depot__',
    'isin',              'IE00B3RBWM25',
    'symbol',            'VWCE',
    'security_name',     'Vanguard FTSE All-World',
    'amount',            100,
    'schedule_interval', 1,
    'schedule_unit',     'month',
    'first_payment_date', '2026-05-01'
  )) INTO v_result;
  IF NOT (v_result->>'ok')::boolean THEN
    RAISE EXCEPTION 'SETUP FAIL fn_create_savings_plan: %', v_result->>'reason';
  END IF;
  v_plan_id  := (v_result->>'savings_plan_id')::int;
  v_rp_id_old := (v_result->>'recurring_payment_id')::int;

  -- TEST 1: Notiz-Update (in-place, kein Betragsänderung)
  SELECT finance.fn_set_savings_plan(jsonb_build_object(
    'savings_plan_name', '__test_ssp_plan__',
    'notes',             'Aktualisierte Notiz'
  )) INTO v_result;
  IF NOT (v_result->>'ok')::boolean THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [notes]: ok=false, reason=%', v_result->>'reason';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM finance.savings_plans
    WHERE id = v_plan_id AND notes = 'Aktualisierte Notiz'
  ) THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [notes]: Notiz nicht gespeichert';
  END IF;
  -- rp_id darf sich nicht geändert haben
  SELECT recurring_payment_id INTO v_plan_rp
  FROM finance.savings_plans WHERE id = v_plan_id;
  IF v_plan_rp IS DISTINCT FROM v_rp_id_old THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [notes]: rp_id geändert trotz notes-only-Update';
  END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [notes-Update, rp_id unverändert]';

  -- TEST 2: Pause -> plan.status=paused, rp.status=paused
  SELECT finance.fn_set_savings_plan(jsonb_build_object(
    'savings_plan_name', '__test_ssp_plan__',
    'status',            'paused'
  )) INTO v_result;
  IF NOT (v_result->>'ok')::boolean THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [pause]: ok=false, reason=%', v_result->>'reason';
  END IF;

  SELECT status::text INTO v_plan_status
  FROM finance.savings_plans WHERE id = v_plan_id;
  IF v_plan_status IS DISTINCT FROM 'paused' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [pause plan.status]: erwartet paused, got %',
      v_plan_status;
  END IF;

  SELECT status::text INTO v_rp_status
  FROM finance.recurring_payments WHERE id = v_rp_id_old;
  IF v_rp_status IS DISTINCT FROM 'paused' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [pause rp.status]: erwartet paused, got %',
      v_rp_status;
  END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [pause -> plan.status=paused, rp.status=paused]';

  -- TEST 3: Resume -> plan.status=active, rp.status=active
  SELECT finance.fn_set_savings_plan(jsonb_build_object(
    'savings_plan_name', '__test_ssp_plan__',
    'status',            'active'
  )) INTO v_result;
  IF NOT (v_result->>'ok')::boolean THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [resume]: ok=false, reason=%', v_result->>'reason';
  END IF;

  SELECT status::text INTO v_plan_status
  FROM finance.savings_plans WHERE id = v_plan_id;
  IF v_plan_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [resume plan.status]: erwartet active, got %',
      v_plan_status;
  END IF;

  SELECT status::text INTO v_rp_status
  FROM finance.recurring_payments WHERE id = v_rp_id_old;
  IF v_rp_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [resume rp.status]: erwartet active, got %',
      v_rp_status;
  END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [resume -> plan.status=active, rp.status=active]';

  -- TEST 4: Betrag-Änderung -> Validity-Split: neues RP, altes RP beendet,
  --   plan.recurring_payment_id zeigt auf neues RP
  -- Offene Alt-Vorkommen vor dem Stichtag blockieren den Split -> vorher ueberspringen
  --   (sonst buchte die Erinnerung sie spaeter als nackte Abbuchung ohne Kauf). Nur VOR heute: ein heute faelliges
  --   Vorkommen uebernimmt der Split selbst (Stichtag heute); uebersprungen sperrte es den Split (Flake am Faelligkeitstag).
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) SELECT o.recurring_payment_id, (o.due_date::text)::date
  FROM finance.fn_recurring_due_open(CURRENT_DATE) o WHERE o.recurring_payment_id = v_rp_id_old AND o.due_date < CURRENT_DATE ON CONFLICT DO NOTHING;
  SELECT finance.fn_set_savings_plan(jsonb_build_object(
    'savings_plan_name', '__test_ssp_plan__',
    'new_amount',        150
  )) INTO v_result;
  IF NOT (v_result->>'ok')::boolean THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [amount-split]: ok=false, reason=%',
      v_result->>'reason';
  END IF;
  v_rp_id_new := (v_result->>'recurring_payment_id')::int;
  IF v_rp_id_new IS NULL OR v_rp_id_new = v_rp_id_old THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [amount-split]: neue rp_id fehlt oder identisch mit alter, got %',
      v_result;
  END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [amount-split]: neue rp_id=%', v_rp_id_new;

  -- Assert: altes RP hat valid_to gesetzt (beendet)
  SELECT valid_to INTO v_old_valid_to
  FROM finance.recurring_payments WHERE id = v_rp_id_old;
  IF v_old_valid_to IS NULL THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [amount-split altes RP]: valid_to nicht gesetzt';
  END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [altes RP beendet: valid_to=%]', v_old_valid_to;

  -- Assert: neues RP hat korrekten Betrag (negativ, -150)
  SELECT amount INTO v_new_amount
  FROM finance.recurring_payments WHERE id = v_rp_id_new;
  IF v_new_amount IS DISTINCT FROM -150 THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [neues RP amount]: erwartet -150, got %', v_new_amount;
  END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [neues RP amount: %]', v_new_amount;

  -- Assert: plan.recurring_payment_id zeigt auf neues RP
  SELECT recurring_payment_id INTO v_plan_rp
  FROM finance.savings_plans WHERE id = v_plan_id;
  IF v_plan_rp IS DISTINCT FROM v_rp_id_new THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [plan.rp_id nach Split]: erwartet %, got %',
      v_rp_id_new, v_plan_rp;
  END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [plan.recurring_payment_id aktualisiert -> %]', v_rp_id_new;

  -- TEST 5: Betrag <= 0 -> {ok:false}
  SELECT finance.fn_set_savings_plan(jsonb_build_object(
    'savings_plan_name', '__test_ssp_plan__',
    'new_amount',        0
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [amount=0]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [amount=0 -> ok:false]';

  -- TEST 6: Kadenz-Aenderung (schedule_unit) -> Validity-Split, neue RP traegt die
  --   neue Kadenz; der Betrag bleibt erhalten (kein new_amount uebergeben). Ein
  --   Sparplan "50 €/Woche" muss auf "monatlich" umstellbar sein, ohne den Betrag neu nennen zu muessen.
  DECLARE
    v_rp_before INT;
    v_rp_after  INT;
    v_unit      TEXT;
    v_amt       NUMERIC;
  BEGIN
    SELECT recurring_payment_id INTO v_rp_before FROM finance.savings_plans WHERE id = v_plan_id;
    -- Eine heute faellige Ausfuehrung (Test laeuft am Monatsersten) blockiert den Split -> ueberspringen.
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) SELECT o.recurring_payment_id, (o.due_date::text)::date
    FROM finance.fn_recurring_due_open(CURRENT_DATE) o WHERE o.recurring_payment_id = v_rp_before ON CONFLICT DO NOTHING;

    SELECT finance.fn_set_savings_plan(jsonb_build_object(
      'savings_plan_name', '__test_ssp_plan__',
      'schedule_unit',     'week',
      'valid_from',        (CURRENT_DATE + 1)::text
    )) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [schedule_unit-split ok]: %', v_result->>'reason'; END IF;
    IF (v_result->>'split')::boolean IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [schedule_unit]: erwartet split=true, got %', v_result; END IF;

    SELECT recurring_payment_id INTO v_rp_after FROM finance.savings_plans WHERE id = v_plan_id;
    IF v_rp_after IS DISTINCT FROM v_rp_before THEN
      NULL;  -- neue RP erwartet
    ELSE
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [schedule_unit]: rp_id unveraendert trotz Kadenz-Split';
    END IF;

    SELECT schedule_unit::text, amount INTO v_unit, v_amt
    FROM finance.recurring_payments WHERE id = v_rp_after;
    IF v_unit IS DISTINCT FROM 'week' THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [schedule_unit]: neue RP erwartet week, got %', v_unit; END IF;
    -- Betrag bleibt erhalten (TEST 4 setzte -150; Kadenz-Aenderung darf ihn nicht aendern)
    IF v_amt IS DISTINCT FROM -150 THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [schedule_unit Betrag-Erhalt]: erwartet -150, got %', v_amt; END IF;
    RAISE NOTICE 'PASS fn_set_savings_plan [schedule_unit week-Split, Betrag erhalten]';
  END;

  -- TEST 7: asset_class korrigierbar (orthogonal, in-place; kein Split, keine neue RP).
  DECLARE v_cls TEXT; v_rp_pre INT; v_rp_post INT; BEGIN
    SELECT recurring_payment_id INTO v_rp_pre FROM finance.savings_plans WHERE id = v_plan_id;
    SELECT finance.fn_set_savings_plan(jsonb_build_object(
      'savings_plan_name','__test_ssp_plan__','asset_class','commodities')) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [asset_class ok]: %', v_result->>'reason'; END IF;
    SELECT asset_class, recurring_payment_id INTO v_cls, v_rp_post FROM finance.savings_plans WHERE id = v_plan_id;
    IF v_cls IS DISTINCT FROM 'commodities' THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [asset_class set]: erwartet commodities, got %', v_cls; END IF;
    -- reine Anlageklasse-Aenderung darf keinen Validity-Split ausloesen (rp_id unveraendert)
    IF v_rp_post IS DISTINCT FROM v_rp_pre THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [asset_class split]: rp_id geaendert trotz reiner Tag-Aenderung'; END IF;
    RAISE NOTICE 'PASS fn_set_savings_plan [asset_class in-place korrigiert, kein Split]';

    -- ungueltiges Format -> {ok:false}, Tag bleibt 'commodities'
    SELECT finance.fn_set_savings_plan(jsonb_build_object(
      'savings_plan_name','__test_ssp_plan__','asset_class','S&P 500')) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [asset_class bad format]: erwartet ok=false, got %', v_result; END IF;
    SELECT asset_class INTO v_cls FROM finance.savings_plans WHERE id = v_plan_id;
    IF v_cls IS DISTINCT FROM 'commodities' THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [asset_class bad format]: Tag trotz ok=false veraendert, got %', v_cls; END IF;
    RAISE NOTICE 'PASS fn_set_savings_plan [ungueltiges asset_class-Format -> ok:false, Tag unveraendert]';

    -- Atomaritaet: kombinierter Aufruf new_amount<=0 + asset_class -> {ok:false} ohne Teil-Mutation.
    -- Die orthogonale asset_class darf nicht geschrieben werden, obwohl die fn das Feld kennt (Split-Vorbedingung
    -- wird vor den orthogonalen UPDATEs geprueft -> der korrigierbare {ok:false}-Pfad mutiert nichts). Tag bleibt 'commodities'.
    SELECT finance.fn_set_savings_plan(jsonb_build_object(
      'savings_plan_name','__test_ssp_plan__','new_amount',-5,'asset_class','momentum')) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [atomar combined]: erwartet ok=false (new_amount<=0), got %', v_result; END IF;
    SELECT asset_class INTO v_cls FROM finance.savings_plans WHERE id = v_plan_id;
    IF v_cls IS DISTINCT FROM 'commodities' THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [atomar combined]: asset_class bei {ok:false} mutiert (Teil-Write), erwartet commodities, got %', v_cls; END IF;
    RAISE NOTICE 'PASS fn_set_savings_plan [Atomaritaet: new_amount<=0 + asset_class -> ok:false, kein Teil-Write]';
  END;

  -- TEST 8-9: offene Alt-Vorkommen blockieren den Split; ein pausierter Plan bleibt nach dem Split pausiert.
  DECLARE v_rp2 INT; v_new2 INT; v_st TEXT; BEGIN
    SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_ssp_plan2__','depot_name','__test_ssp_depot__',
      'isin','IE00B4L5Y983','symbol','IUSQ','security_name','iShares MSCI World','amount',50,'schedule_interval',1,
      'schedule_unit','month','first_payment_date',(CURRENT_DATE - 10)::text)) INTO v_result;
    v_rp2 := (v_result->>'recurring_payment_id')::int;
    SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_plan2__','new_amount',60)) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [offene Alt-Vorkommen]: erwartet ok=false, got %', v_result; END IF;
    RAISE NOTICE 'PASS fn_set_savings_plan [offenes Vorkommen vor Stichtag -> ok:false]';

    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp2, ((CURRENT_DATE - 10)::text)::date) ON CONFLICT DO NOTHING;
    PERFORM finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_plan2__','status','paused'));
    SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_plan2__','new_amount',60)) INTO v_result;
    v_new2 := (v_result->>'recurring_payment_id')::int;
    SELECT status::text INTO v_st FROM finance.recurring_payments WHERE id = v_new2;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR v_st IS DISTINCT FROM 'paused' THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [pausiert bleibt pausiert]: ok=% rp.status=%', v_result->>'ok', v_st; END IF;
    RAISE NOTICE 'PASS fn_set_savings_plan [Split eines pausierten Plans -> neue Rate bleibt paused]';
  END;

  -- TEST 9b: die Sperre prueft genau die offenen Ausfuehrungen, die Erinnerung und Buchen/Ueberspringen anbieten
  -- (fn_recurring_due_open(CURRENT_DATE), 90-Tage-Fenster). Woechentlich ab heute - 91: nach dem Ueberspringen aller
  -- angebotenen bleibt nur die Ausfuehrung von vor 91 Tagen offen, die niemand mehr angeboten bekommt -> sie darf den
  -- Split nicht sperren.
  DECLARE v_rp3 INT; BEGIN
    SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_ssp_plan3__','depot_name','__test_ssp_depot__',
      'isin','IE00B5BMR087','symbol','CSPX','security_name','iShares Core S&P 500','amount',20,'schedule_interval',1,
      'schedule_unit','week','first_payment_date',(CURRENT_DATE - 91)::text)) INTO v_result;
    v_rp3 := (v_result->>'recurring_payment_id')::int;
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) SELECT o.recurring_payment_id, (o.due_date::text)::date
    FROM finance.fn_recurring_due_open(CURRENT_DATE) o WHERE o.recurring_payment_id = v_rp3 AND o.due_date < CURRENT_DATE ON CONFLICT DO NOTHING;
    SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_plan3__','new_amount',25)) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [Sperre = angebotene Vorkommen]: erwartet ok=true, got %', v_result; END IF;
    RAISE NOTICE 'PASS fn_set_savings_plan [Vorkommen ausserhalb des Erinnerungs-Fensters sperrt den Split nicht]';
  END;

END $$;


-- TEST 10: savings_squeeze-Fold auch auf dem set-Pfad. Die Fold-fn liest die globale
-- Single-Row-View monthly_cashflow_summary -> alle rp neutralisieren (Dateiende, das ROLLBACK raeumt), kontrollierten Cashflow setzen.
-- Einnahmen 2000, Miete 500; Sparplan 1800 pausiert -> gesund (kein Fold); wieder aktiv -> Kontoveraenderung -300
-- -> savings_squeeze im {ok:true}-Return.
DO $$
DECLARE
  v_result jsonb; v_giro int;
BEGIN
  UPDATE finance.recurring_payments SET status = 'paused';   -- kontrollierter Cashflow (Dateiende -> ROLLBACK raeumt)
  PERFORM core.fn_notify_resolve('finance', 'savings_squeeze');
  SELECT (finance.fn_create_account('{"name":"__test_ssp_fold_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_giro;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from) VALUES
    ('__test_ssp_fold_salary__', v_giro, 2000, 'month', current_date, current_date),
    ('__test_ssp_fold_rent__',   v_giro, -500, 'month', current_date, current_date);
  SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_ssp_fold_plan__','depot_name','__test_ssp_depot__',
    'isin','IE00B4L5Y983','symbol','IUSQ','security_name','iShares MSCI World','amount',1800,'schedule_interval',1,
    'schedule_unit','month','first_payment_date',CURRENT_DATE::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL Sparplan: %', v_result; END IF;
  -- auch das ANLEGEN eines Sparplans faltet den Hinweis (fn_create_savings_plan)
  IF (v_result->'savings_squeeze'->>'account_change')::numeric IS DISTINCT FROM -300.00 THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_plan [fold]: neuer Sparplan muss savings_squeeze (-300) falten, got %', v_result; END IF;
  RAISE NOTICE 'PASS fn_create_savings_plan [neuer Sparplan leert das Girokonto -> savings_squeeze]';

  -- reine Notiz-Aenderung aendert keine Rate -> kein Fold, auch bei frei gegebenem Latch
  PERFORM core.fn_notify_resolve('finance', 'savings_squeeze');
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_fold_plan__','notes','nur Notiz')) INTO v_result;
  IF v_result ? 'savings_squeeze' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [fold notiz]: Notiz-Edit darf nicht warnen, got %', v_result; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [Notiz-Edit -> kein Fold]';

  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_fold_plan__','status','paused')) INTO v_result;
  IF v_result ? 'savings_squeeze' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [fold gesund]: pausierter Plan darf nicht warnen, got %', v_result; END IF;

  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_fold_plan__','status','active')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true
     OR (v_result->'savings_squeeze'->>'account_change')::numeric IS DISTINCT FROM -300.00 THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [fold]: Reaktivierung muss savings_squeeze (-300) falten, got %', v_result; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [Reaktivierung leert das Girokonto -> savings_squeeze im Return]';

  -- beendeter Plan, Neustart im Fenster der Monatsrechnung (fn_recurring_starts_within_cycle): zaehlt sofort -> Hinweis
  -- sofort wie beim Anlegen; Neustart ausserhalb des Fensters zaehlt noch nicht -> erst der Cron
  UPDATE finance.recurring_payments SET valid_to = current_date - 1
   WHERE id = (SELECT recurring_payment_id FROM finance.savings_plans WHERE name = '__test_ssp_fold_plan__');
  PERFORM core.fn_notify_resolve('finance', 'savings_squeeze');
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_fold_plan__','status','active',
    'valid_from',(current_date + 60)::text)) INTO v_result;
  IF (v_result->>'reopened')::boolean IS DISTINCT FROM true OR v_result ? 'savings_squeeze' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [Neustart weit]: kein Sofort-Hinweis erwartet, got %', v_result; END IF;
  UPDATE finance.recurring_payments SET valid_to = current_date - 1
   WHERE id = (SELECT recurring_payment_id FROM finance.savings_plans WHERE name = '__test_ssp_fold_plan__');
  PERFORM core.fn_notify_resolve('finance', 'savings_squeeze');
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_fold_plan__','status','active',
    'valid_from',(current_date + 10)::text)) INTO v_result;
  IF (v_result->>'reopened')::boolean IS DISTINCT FROM true
     OR (v_result->'savings_squeeze'->>'account_change')::numeric IS DISTINCT FROM -300.00 THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [Neustart im Fenster]: Sofort-Hinweis erwartet, got %', v_result; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [Neustart: Sofort-Hinweis folgt der Regel der Monatsrechnung]';
END $$;

-- Feste Monatstage (Depot-Kalender): Kadenzwechsel wird aus dem Kalender abgeleitet, eine reine Tage-Aenderung
-- splittet, ein Stichtag ausserhalb des Kalenders -> ok:false + naechster Tag, Kalender-Korrektur per Nutzer-Antwort.
DO $$
DECLARE
  v_result JSONB; v_settle INT; v_tr INT; v_r finance.recurring_payments%ROWTYPE;
  -- Daten relativ ab dem Ersten des naechsten Monats (m0): feste Tage liegen irgendwann zurueck und hinterlassen offene Termine.
  m0 DATE := (date_trunc('month', CURRENT_DATE) + interval '1 month')::date;
  m2 DATE := (date_trunc('month', CURRENT_DATE) + interval '3 months')::date;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status)
    VALUES ('__test_ssp_days_settle__', 'cash', 'EUR', 'active') RETURNING id INTO v_settle;
  INSERT INTO finance.accounts (name, account_type, bank, currency, status, settlement_account_id)
    VALUES ('__test_ssp_days_tr__', 'stocks_depot', 'Trade Republic', 'EUR', 'active', v_settle) RETURNING id INTO v_tr;
  SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_ssp_days__','depot_name','__test_ssp_days_tr__',
    'isin','IE00B5BMR087','symbol','CSPX','security_name','Beispiel','amount',100,'schedule_unit','week',
    'first_payment_date',(m0 + 1)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL days plan: %', v_result; END IF;

  -- Stichtag ausserhalb des Kalenders -> ok:false + naechster moeglicher Tag, kein Split
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_days__',
    'schedule_unit','week','schedule_interval',2,'valid_from',(m2 + 4)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR v_result->>'next_possible_date' IS DISTINCT FROM (m2 + 8)::text THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [days off-calendar]: %', v_result; END IF;

  -- woechentlich -> zweimal monatlich ab dem 9.: Split auf {9,23}
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_days__',
    'schedule_unit','week','schedule_interval',2,'valid_from',(m2 + 8)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR (v_result->>'split')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [days week/2]: %', v_result; END IF;
  SELECT * INTO v_r FROM finance.recurring_payments WHERE id = (v_result->>'recurring_payment_id')::int;
  IF v_r.schedule_days_of_month IS DISTINCT FROM '{9,23}'::smallint[] OR v_r.monthly_equivalent <> -200.00 THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [days week/2]: days=% me=%', v_r.schedule_days_of_month, v_r.monthly_equivalent; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [Kadenzwechsel aus dem Depot-Kalender: 9./23., 200/Monat]';

  -- nur schedule_interval genannt ("jetzt jede Woche" = interval 1): Basis-Einheit ist der Nutzer-Rhythmus der
  -- Tage-Zeile (week), nicht das gespeicherte 'month' -> 4 Tage, nie "jeden Monat einmal"
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_days__',
    'schedule_interval',1,'valid_from',(m2 + 15)::text)) INTO v_result;
  SELECT * INTO v_r FROM finance.recurring_payments WHERE id = (v_result->>'recurring_payment_id')::int;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR v_r.schedule_days_of_month IS DISTINCT FROM '{2,9,16,23}'::smallint[]
     OR v_result->>'schedule_unit' IS DISTINCT FROM 'month' OR v_result->>'schedule_days' IS DISTINCT FROM '2, 9, 16, 23' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [interval only]: % days=%', v_result, v_r.schedule_days_of_month; END IF;
  -- und zurueck auf "alle zwei Wochen" nur per Intervall, Stichtag am 23. -> jeder zweite Tag ab dem 23. = {9,23}
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_days__',
    'schedule_interval',2,'valid_from',(m2 + 22)::text)) INTO v_result;
  SELECT * INTO v_r FROM finance.recurring_payments WHERE id = (v_result->>'recurring_payment_id')::int;
  IF v_r.schedule_days_of_month IS DISTINCT FROM '{9,23}'::smallint[] THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [interval 2 only]: % days=%', v_result, v_r.schedule_days_of_month; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [nur Intervall: Basis = Nutzer-Rhythmus der Tage-Zeile]';

  -- reiner Betrag: Tage bleiben
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_days__',
    'new_amount',150,'valid_from',(m2 + interval '1 month')::date::text)) INTO v_result;
  SELECT * INTO v_r FROM finance.recurring_payments WHERE id = (v_result->>'recurring_payment_id')::int;
  IF v_r.schedule_days_of_month IS DISTINCT FROM '{9,23}'::smallint[] OR v_r.monthly_equivalent <> -300.00 THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [days amount]: days=% me=%', v_r.schedule_days_of_month, v_r.monthly_equivalent; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [Betrags-Split behaelt die Tage]';

  -- Kalender-Korrektur durch den Nutzer ({5,20}) + woechentlich -> ok:false (nur 2 Termine/Monat), kein Write
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_days__',
    'schedule_unit','week','schedule_interval',1,'valid_from',((m2 + interval '2 months')::date + 4)::text,'depot_execution_days','5,20')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false
     OR (SELECT plan_execution_days FROM finance.accounts WHERE id = v_tr) IS DISTINCT FROM '{2,9,16,23}'::smallint[] THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [calendar fix + weekly]: %', v_result; END IF;
  -- zweimal monatlich mit dem korrigierten Kalender -> {5,20}, Kalender am Depot gespeichert
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_days__',
    'schedule_unit','week','schedule_interval',2,'valid_from',((m2 + interval '2 months')::date + 4)::text,'depot_execution_days','5,20')) INTO v_result;
  SELECT * INTO v_r FROM finance.recurring_payments WHERE id = (v_result->>'recurring_payment_id')::int;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR v_r.schedule_days_of_month IS DISTINCT FROM '{5,20}'::smallint[]
     OR (SELECT plan_execution_days FROM finance.accounts WHERE id = v_tr) IS DISTINCT FROM '{5,20}'::smallint[] THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [calendar fix]: % days=%', v_result, v_r.schedule_days_of_month; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [Kalender-Korrektur per Nutzer-Antwort]';
END $$;

-- Eine Rhythmus-Angabe, die dem schon gespeicherten woechentlichen Plan (feste Bank-Tage) entspricht (der Agent
-- ruft week/1 auf), darf keinen identischen Split anlegen. No-Change = {ok:false, code:'no_change'} mit
-- dem gespeicherten Rhythmus + Monatsbetrag, vor den Split-Vorbedingungen (auch ohne valid_from), kein Write.
DO $$
DECLARE
  v_result JSONB; v_settle INT; v_tr INT; v_plain INT; v_rp INT; v_cnt INT;
  -- Daten relativ ab dem Ersten des naechsten Monats (m0): feste Tage liegen irgendwann zurueck und hinterlassen offene Termine.
  m0 DATE := (date_trunc('month', CURRENT_DATE) + interval '1 month')::date;
  m1 DATE := (date_trunc('month', CURRENT_DATE) + interval '2 months')::date;
  m2 DATE := (date_trunc('month', CURRENT_DATE) + interval '3 months')::date;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status)
    VALUES ('__test_ssp_nc_settle__', 'cash', 'EUR', 'active') RETURNING id INTO v_settle;
  INSERT INTO finance.accounts (name, account_type, bank, currency, status, settlement_account_id)
    VALUES ('__test_ssp_nc_tr__', 'stocks_depot', 'Trade Republic', 'EUR', 'active', v_settle) RETURNING id INTO v_tr;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
    VALUES ('__test_ssp_nc_plain__', 'stocks_depot', 'EUR', 'active', v_settle) RETURNING id INTO v_plain;
  SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_ssp_nc_weekly__','depot_name','__test_ssp_nc_tr__',
    'isin','IE00B5BMR087','symbol','CSPX','security_name','Beispiel','amount',100,'schedule_unit','week',
    'first_payment_date',(m0 + 1)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL nc weekly: %', v_result; END IF;
  v_rp := (v_result->>'recurring_payment_id')::int;
  SELECT count(*) INTO v_cnt FROM finance.recurring_payments;

  -- woechentlich auf woechentlich, ohne Stichtag -> no_change statt "Stichtag nach valid_from"
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_nc_weekly__',
    'schedule_unit','week','schedule_interval',1)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR v_result->>'code' IS DISTINCT FROM 'no_change'
     OR (v_result->>'monthly_amount')::numeric IS DISTINCT FROM 400.00
     OR v_result->>'rhythm' IS DISTINCT FROM 'weekly (4 times a month, on day 2, 9, 16, 23)' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [no_change weekly]: %', v_result; END IF;
  -- mit Stichtag und identischem Betrag ebenso
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_nc_weekly__',
    'schedule_unit','week','new_amount',100,'valid_from',(m2 + 8)::text)) INTO v_result;
  IF v_result->>'code' IS DISTINCT FROM 'no_change' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [no_change weekly + amount]: %', v_result; END IF;
  -- nur identischer Betrag
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_nc_weekly__',
    'new_amount',100)) INTO v_result;
  IF v_result->>'code' IS DISTINCT FROM 'no_change' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [no_change amount]: %', v_result; END IF;
  IF (SELECT count(*) FROM finance.recurring_payments) <> v_cnt
     OR (SELECT recurring_payment_id FROM finance.savings_plans WHERE name = '__test_ssp_nc_weekly__') <> v_rp THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [no_change]: es wurde gesplittet'; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [no_change: gleicher Rhythmus/Betrag -> ok:false mit Rhythmus + Monatsbetrag, kein Split]';

  -- gleicher Rhythmus + Notiz -> kein Split, Notiz gespeichert (In-place-Pfad)
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_nc_weekly__',
    'schedule_unit','week','schedule_interval',1,'notes','Test-Notiz')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR (v_result->>'split')::boolean IS DISTINCT FROM false
     OR (SELECT notes FROM finance.savings_plans WHERE name = '__test_ssp_nc_weekly__') IS DISTINCT FROM 'Test-Notiz'
     OR (SELECT count(*) FROM finance.recurring_payments) <> v_cnt THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [no_change + notes]: %', v_result; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [gleicher Rhythmus + Notiz -> in-place, kein Split]';

  -- monatlich (Einzeltag) auf monatlich -> no_change
  SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_ssp_nc_monthly__','depot_name','__test_ssp_nc_plain__',
    'isin','IE00B4L5Y983','symbol','IWDA','security_name','Beispiel World','amount',75,'schedule_unit','month',
    'first_payment_date',(m0 + 14)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL nc monthly: %', v_result; END IF;
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_nc_monthly__',
    'schedule_unit','month','schedule_interval',1,'valid_from',(m1 + 14)::text)) INTO v_result;
  IF v_result->>'code' IS DISTINCT FROM 'no_change' OR (v_result->>'monthly_amount')::numeric IS DISTINCT FROM 75.00 THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [no_change monthly]: %', v_result; END IF;
  -- ein anderer Betrag ist eine echte Aenderung (Split)
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_nc_monthly__',
    'new_amount',80,'valid_from',(m1 + 14)::text)) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR (v_result->>'split')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [echter Betrag]: %', v_result; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [monatlich: gleicher Rhythmus no_change, anderer Betrag splittet]';

  -- geplante Aenderung (80 ab dem 15. des Folgemonats) noch nicht gueltig am Stichtag davor (20.) -> "80" ist dort eine echte Aenderung,
  -- kein no_change (Vergleich gegen das am Stichtag gueltige Glied)
  SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_nc_monthly__',
    'new_amount',80,'valid_from',(m0 + 19)::text)) INTO v_result;
  IF v_result->>'code' IS NOT DISTINCT FROM 'no_change' THEN
    RAISE EXCEPTION 'FAIL fn_set_savings_plan [geplante Aenderung]: no_change gegen den kuenftigen Kopf: %', v_result; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [geplante Aenderung am Stichtag noch nicht gueltig -> kein no_change]';

  -- Woher kommt das Geld? (fn_savings_funding_fold): Plan 400/Monat auf 1000 -> Luecke, Frage beim Anlegen;
  --   Pausieren = kein Deckungs-Konto mehr -> nichts; Reaktivieren am selben Tag = dieselbe Lage -> Kartenzeile, keine
  --   zweite Frage; „active" auf einem laufenden Plan + Notiz = Notiz-Edit -> nichts; kuenftige Ratenaenderung ->
  --   Kartenzeile nur mit Zustand + Datum (ohne rein/raus) und, weil sich das Datum verschiebt, eine neue Frage.
  DECLARE v_sf INT; BEGIN
    DELETE FROM core.notification_state WHERE source = 'finance' AND key LIKE 'savings_funding:%';
    v_sf := (finance.fn_create_account('{"name":"__test_ssp_fund_settle__","account_type":"cash","opening_balance":1000}'::jsonb)->>'account_id')::int;
    PERFORM finance.fn_create_account(jsonb_build_object('name','__test_ssp_fund_depot__','account_type','stocks_depot',
                                                         'settlement_id', v_sf));
    v_result := finance.fn_create_savings_plan(jsonb_build_object('name','__test_ssp_fund__','depot_name','__test_ssp_fund_depot__',
      'isin','IE00B3RBWM25','symbol','VWCE','security_name','Beispiel','amount',400,'schedule_unit','month',
      'first_payment_date', (CURRENT_DATE + 3)::text));
    IF NOT (v_result->'savings_funding'->'accounts'->0->>'asked')::boolean THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [Geldquelle Setup]: %', v_result; END IF;
    v_result := finance.fn_set_savings_plan('{"savings_plan_name":"__test_ssp_fund__","status":"paused"}'::jsonb);
    -- einzige Kartenzeile beim Pausieren: der Bank-Hinweis (fn_bank_setup_note), keine Deckungs-Zeile
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR v_result ? 'savings_funding'
       OR jsonb_array_length(v_result->'card_lines') <> 1
       OR v_result->'card_lines'->0->>'value' <> 'finance.note.bank_stop_savings_plan_generic' THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [Geldquelle pausiert]: %', v_result; END IF;
    v_result := finance.fn_set_savings_plan('{"savings_plan_name":"__test_ssp_fund__","status":"active"}'::jsonb);
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR v_result ? 'savings_funding'
       OR v_result->'card_lines'->0->>'value' NOT IN ('finance.note.funding_gap', 'finance.note.funding_until') THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [Geldquelle reaktiviert, dieselbe Lage]: %', v_result; END IF;
    v_result := finance.fn_set_savings_plan('{"savings_plan_name":"__test_ssp_fund__","status":"active","notes":"x"}'::jsonb);
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR v_result ? 'savings_funding' OR v_result ? 'card_lines' THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [Geldquelle: gleicher Status = Notiz-Edit]: %', v_result; END IF;
    v_result := finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__test_ssp_fund__','new_amount',500,
      'valid_from', (CURRENT_DATE + 20)::text));
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true
       OR (v_result->'savings_funding'->'accounts'->0->>'account_id')::int <> v_sf
       OR NOT (v_result->'savings_funding'->'accounts'->0->>'asked')::boolean
       OR v_result->'savings_funding'->>'note' LIKE '%EUR a month%'
       OR v_result->'card_lines'->0->>'value' NOT IN ('finance.note.funding_gap_date', 'finance.note.funding_until_date')
       OR v_result->'card_lines'->0->'params' ? 'in' THEN
      RAISE EXCEPTION 'FAIL fn_set_savings_plan [Geldquelle kuenftige Rate]: %', v_result; END IF;
    RAISE NOTICE 'PASS fn_set_savings_plan [Geldquelle: Pause still, gleiche Lage fragt nicht doppelt, kuenftige Rate nur Datum]';
  END;
END $$;

-- Betrag aendern: gleicher Betrag -> Text nennt ihn positiv; ein
-- neuer Betrag meldet monthly_amount positiv.
DO $$
DECLARE v_settle INT; v_res JSONB; v_vf DATE;
BEGIN
  v_settle := (finance.fn_create_account('{"name":"__test_ssp2_settle__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__test_ssp2_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_settle));
  v_res := finance.fn_create_savings_plan(jsonb_build_object('name', '__test_ssp2_plan__', 'depot_name', '__test_ssp2_depot__',
             'isin', 'IE00SSP2A001', 'symbol', 'SSPA', 'security_name', 'A ETF', 'amount', 100, 'schedule_interval', 1,
             'schedule_unit', 'month', 'first_payment_date', CURRENT_DATE + 3));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP: %', v_res; END IF;
  SELECT valid_from INTO v_vf FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int;

  v_res := finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name', '__test_ssp2_plan__', 'new_amount', 100));
  IF v_res->>'reason' NOT LIKE '% with 100.00 EUR per execution%' THEN RAISE EXCEPTION 'FAIL [gleicher Betrag, Text]: %', v_res; END IF;

  v_res := finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name', '__test_ssp2_plan__', 'new_amount', 150,
             'valid_from', (v_vf + 10)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'monthly_amount')::numeric IS DISTINCT FROM 150 THEN
    RAISE EXCEPTION 'FAIL [neuer Betrag, monthly_amount 150]: %', v_res; END IF;
  RAISE NOTICE 'PASS [Text ohne Minus, monthly_amount positiv]';
END $$;

ROLLBACK;
