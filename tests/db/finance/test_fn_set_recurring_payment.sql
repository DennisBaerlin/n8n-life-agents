-- tests/db/finance/test_fn_set_recurring_payment.sql
-- Testet fn_set_recurring_payment: Validity-Split (Vorzeichen erhalten), In-Place-Pause,
-- Standalone-Guard (entitaets-besessen -> {ok:false}), Stichtag-Guard
BEGIN;

DO $$
DECLARE
  v_res JSONB; v_acct INT; v_rp INT; v_new INT;
  v_oldto DATE; v_newamt NUMERIC; v_newfrom DATE; v_status TEXT;
  v_ins_rp INT;
BEGIN
  SELECT finance.fn_create_account('{"name":"__test_srp_acct__","account_type":"cash"}'::jsonb) INTO v_res;
  v_acct := (v_res->>'account_id')::int;

  -- Standalone-Ausgabe 'Miete' (gespeichert -900), valid_from 2026-01-01
  SELECT finance.fn_create_recurring_payment(jsonb_build_object(
    'name','__test_srp_miete__','account_id',v_acct,'direction','expense','amount',900,
    'schedule_unit','month','first_payment_date','2026-01-01')) INTO v_res;
  v_rp := (v_res->>'recurring_payment_id')::int;

  -- TEST 1: Betrag 900 -> 1000 zum Stichtag 2026-06-01 -> Split (Vorzeichen negativ erhalten)
  SELECT finance.fn_set_recurring_payment(jsonb_build_object(
    'recurring_payment_id', v_rp, 'amount', 1000, 'valid_from', '2026-06-01')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'split')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set_recurring_payment [split]: %', v_res; END IF;
  v_new := (v_res->>'recurring_payment_id')::int;
  SELECT valid_to INTO v_oldto FROM finance.recurring_payments WHERE id = v_rp;
  SELECT amount, valid_from INTO v_newamt, v_newfrom FROM finance.recurring_payments WHERE id = v_new;
  IF v_oldto IS DISTINCT FROM DATE '2026-06-01' THEN
    RAISE EXCEPTION 'FAIL set_recurring_payment [alte beendet]: valid_to=% (erwartet 2026-06-01)', v_oldto; END IF;
  IF v_newamt IS DISTINCT FROM -1000 OR v_newfrom IS DISTINCT FROM DATE '2026-06-01' THEN
    RAISE EXCEPTION 'FAIL set_recurring_payment [neue Zeile]: amount=% from=% (erwartet -1000/2026-06-01)', v_newamt, v_newfrom; END IF;
  RAISE NOTICE 'PASS set_recurring_payment [Split: alte beendet, neue -1000 ab 2026-06-01]';

  -- TEST 2: In-Place Pause der neuen Zeile (kein amount)
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_new, 'status', 'paused')) INTO v_res;
  IF (v_res->>'split')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_recurring_payment [in-place]: split sollte false sein, got %', v_res; END IF;
  SELECT status::text INTO v_status FROM finance.recurring_payments WHERE id = v_new;
  IF v_status IS DISTINCT FROM 'paused' THEN
    RAISE EXCEPTION 'FAIL set_recurring_payment [pause]: status=% (erwartet paused)', v_status; END IF;
  RAISE NOTICE 'PASS set_recurring_payment [In-Place pause]';

  -- TEST 3: Stichtag nicht nach valid_from -> {ok:false}
  SELECT finance.fn_set_recurring_payment(jsonb_build_object(
    'recurring_payment_id', v_new, 'amount', 1100, 'valid_from', '2026-05-01')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_recurring_payment [stichtag]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS set_recurring_payment [Stichtag <= valid_from -> ok:false]';

  -- TEST 4: Standalone-Guard -- entitaets-besessene Zeile (Versicherung) -> {ok:false}
  SELECT finance.fn_create_insurance(jsonb_build_object(
    'name','__test_srp_ins__','annual_premium',120,'schedule_unit','month','valid_from','2026-01-01','first_payment_date','2026-01-01',
    'debit_account_id',v_acct,'recurring_amount',-10,'policyholder','Test')) INTO v_res;
  v_ins_rp := (v_res->>'recurring_payment_id')::int;
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_ins_rp, 'status', 'paused')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_recurring_payment [standalone-guard]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS set_recurring_payment [entitaets-besessen -> ok:false]';
END $$;

-- TEST 6-11: Split ohne Doppel-Faelligkeit, Anker/Ziel/Ende/Status geerbt, Guards, inklusives Ende.
DO $$
DECLARE
  v_res JSONB; v_acct INT; v_kid INT; v_rp INT; v_new INT; c INT; v_txt TEXT;
  v_to DATE; v_status TEXT; v_target INT; v_first DATE;
BEGIN
  SELECT finance.fn_create_account('{"name":"__test_srp2_acct__","account_type":"cash","currency":"EUR"}'::jsonb) INTO v_res;
  v_acct := (v_res->>'account_id')::int;
  SELECT finance.fn_create_account('{"name":"__test_srp2_kid__","account_type":"cash","currency":"EUR"}'::jsonb) INTO v_res;
  v_kid := (v_res->>'account_id')::int;

  -- TEST 6: Miete -900 ab 2026-01-01, Erhoehung auf 1000 ab 2026-06-01 -> am 06-01 nur die neue Rate faellig
  SELECT finance.fn_create_recurring_payment(jsonb_build_object('name','__test_srp2_miete__','account_id',v_acct,
    'direction','expense','amount',900,'schedule_unit','month','first_payment_date','2026-01-01')) INTO v_res;
  v_rp := (v_res->>'recurring_payment_id')::int;
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'amount',1000,'valid_from','2026-06-01')) INTO v_res;
  v_new := (v_res->>'recurring_payment_id')::int;
  SELECT string_agg(CASE WHEN o.recurring_payment_id = v_rp THEN 'alt' ELSE 'neu' END, ',') INTO v_txt
  FROM finance.fn_recurring_due_open('2026-06-15') o
  WHERE o.recurring_payment_id IN (v_rp, v_new) AND o.due_date = '2026-06-01';
  IF v_txt IS DISTINCT FROM 'neu' THEN
    RAISE EXCEPTION 'FAIL split [Doppel-Faelligkeit 06-01]: erwartet nur neu, got %', v_txt; END IF;
  RAISE NOTICE 'PASS split [am Stichtag nur die neue Rate faellig]';

  -- TEST 7: Gehalt am 28. (dom NULL), Erhoehung ab 2026-06-01 -> Rhythmus bleibt am 28. (Anker geerbt)
  SELECT finance.fn_create_recurring_payment(jsonb_build_object('name','__test_srp2_gehalt__','account_id',v_acct,
    'direction','income','amount',3000,'schedule_unit','month','first_payment_date','2026-01-28')) INTO v_res;
  v_rp := (v_res->>'recurring_payment_id')::int;
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'amount',3200,'valid_from','2026-06-01')) INTO v_res;
  v_new := (v_res->>'recurring_payment_id')::int;
  SELECT string_agg(o.due_date::text, ',' ORDER BY o.due_date) INTO v_txt
  FROM finance.fn_recurring_due_open('2026-06-30') o WHERE o.recurring_payment_id = v_new;
  IF v_txt IS DISTINCT FROM '2026-06-28' THEN
    RAISE EXCEPTION 'FAIL split [Anker]: neue Zeile erwartet nur 2026-06-28, got %', v_txt; END IF;
  RAISE NOTICE 'PASS split [Rhythmus-Anker geerbt: weiter am 28.]';

  -- TEST 8: Dauer-Uebertrag -200 -> 250: neue Zeile bleibt Uebertrag (target_account_id geerbt)
  SELECT finance.fn_create_recurring_transfer(jsonb_build_object('name','__test_srp2_transfer__','from_account_id',v_acct,
    'to_account_id',v_kid,'amount',200,'schedule_unit','month','schedule_day_of_month',1,'first_payment_date','2026-01-01')) INTO v_res;
  v_rp := (v_res->>'recurring_payment_id')::int;
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'amount',250,'valid_from','2026-06-01')) INTO v_res;
  v_new := (v_res->>'recurring_payment_id')::int;
  SELECT target_account_id, amount::text INTO v_target, v_txt FROM finance.recurring_payments WHERE id = v_new;
  IF v_target IS DISTINCT FROM v_kid OR v_txt IS DISTINCT FROM '-250.00' THEN
    RAISE EXCEPTION 'FAIL split [Transfer]: target=% amount=% (erwartet %/-250.00)', v_target, v_txt, v_kid; END IF;
  RAISE NOTICE 'PASS split [Dauer-Uebertrag bleibt Uebertrag]';

  -- TEST 9: pausierte Zeile mit Ende -> neue Zeile erbt Status + Ende; bereits beendete Zeile -> ok:false
  SELECT finance.fn_create_recurring_payment(jsonb_build_object('name','__test_srp2_abo__','account_id',v_acct,
    'direction','expense','amount',10,'schedule_unit','month','first_payment_date','2026-01-01')) INTO v_res;
  v_rp := (v_res->>'recurring_payment_id')::int;
  PERFORM finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'valid_to','2026-12-31'));
  PERFORM finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'status','paused'));
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'amount',12,'valid_from','2026-06-01')) INTO v_res;
  v_new := (v_res->>'recurring_payment_id')::int;
  SELECT status::text, valid_to INTO v_status, v_to FROM finance.recurring_payments WHERE id = v_new;
  IF v_status IS DISTINCT FROM 'paused' OR v_to IS DISTINCT FROM DATE '2027-01-01' THEN
    RAISE EXCEPTION 'FAIL split [Status/Ende geerbt]: status=% valid_to=% (erwartet paused/2027-01-01)', v_status, v_to; END IF;
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_new,'amount',15,'valid_from','2027-03-01')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL split [bereits beendet]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS split [Status + Ende geerbt; Split nach Ende -> ok:false]';

  -- TEST 10: rueckwirkender Stichtag vor einer bereits gebuchten Rate -> ok:false (last_booked)
  SELECT finance.fn_create_recurring_payment(jsonb_build_object('name','__test_srp2_strom__','account_id',v_acct,
    'direction','expense','amount',80,'schedule_unit','month','first_payment_date','2026-03-01')) INTO v_res;
  v_rp := (v_res->>'recurring_payment_id')::int;
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_rp,'due_date','2026-05-01'));
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'amount',90,'valid_from','2026-04-15')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR (v_res->>'last_booked')::date IS DISTINCT FROM DATE '2026-05-01' THEN
    RAISE EXCEPTION 'FAIL split [rueckwirkend]: erwartet ok=false last_booked=2026-05-01, got %', v_res; END IF;
  RAISE NOTICE 'PASS split [Stichtag vor gebuchter Rate -> ok:false]';

  -- TEST 11: Ende-Eingabe ist inklusiv (letzter gueltiger Tag) -> gespeichert +1 Tag; Ende <= Stichtag -> ok:false
  SELECT finance.fn_create_recurring_payment(jsonb_build_object('name','__test_srp2_kita__','account_id',v_acct,
    'direction','expense','amount',300,'schedule_unit','month','first_payment_date','2026-01-01')) INTO v_res;
  v_rp := (v_res->>'recurring_payment_id')::int;
  PERFORM finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'valid_to','2026-12-01'));
  SELECT valid_to INTO v_to FROM finance.recurring_payments WHERE id = v_rp;
  IF v_to IS DISTINCT FROM DATE '2026-12-02' THEN
    RAISE EXCEPTION 'FAIL ende [inklusiv]: gespeichert erwartet 2026-12-02, got %', v_to; END IF;
  IF NOT EXISTS (SELECT 1 FROM finance.fn_recurring_due_open('2026-12-15') WHERE recurring_payment_id = v_rp AND due_date = '2026-12-01') THEN
    RAISE EXCEPTION 'FAIL ende [inklusiv]: letzte Rate 2026-12-01 nicht mehr faellig'; END IF;
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'amount',320,
    'valid_from','2026-09-01','valid_to','2026-08-31')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL ende [vor Stichtag]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS ende [inklusive Eingabe -> +1 gespeichert, letzte Rate faellig; Ende vor Stichtag -> ok:false]';

  -- TEST 12: "laeuft wieder + neuer Betrag" in einem Aufruf -> neue Zeile uebernimmt den genannten Status
  SELECT finance.fn_create_recurring_payment(jsonb_build_object('name','__test_srp2_gehalt2__','account_id',v_acct,
    'direction','income','amount',3000,'schedule_unit','month','first_payment_date','2026-01-28')) INTO v_res;
  v_rp := (v_res->>'recurring_payment_id')::int;
  PERFORM finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'status','paused'));
  SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'amount',3200,
    'valid_from','2026-11-01','status','active')) INTO v_res;
  SELECT status::text INTO v_status FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int;
  IF v_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL split [Status-Eingabe]: neue Zeile erwartet active, got %', v_status; END IF;
  RAISE NOTICE 'PASS split [genannter Status gilt fuer die neue Zeile]';
END $$;

-- TEST 5: Cashflow-Sofort-Hinweis bei Betrags-Erhoehung. Die fn liest monthly_cashflow_summary
-- (globale Single-Row-View) -> SAVEPOINT + bestehende rp neutralisieren, kontrollierten Cashflow setzen, danach
-- ROLLBACK TO SAVEPOINT. Kern: bei zukuenftig datierter Erhoehung bleibt die alte Zeile aktiv (View zeigt den
-- noch geltenden Ist-Stand) -> keine Sofort-Note; nur bei Stichtag heute spiegelt die View die neue Zeile.
SAVEPOINT srp_fold;
UPDATE finance.recurring_payments SET status = 'paused';   -- nur im Savepoint; FK-frei
DO $$
DECLARE
  v_res jsonb; v_acct int; v_exp_a int; v_exp_b int;
BEGIN
  SELECT finance.fn_create_account('{"name":"__srp_fold_acct__","account_type":"cash","currency":"EUR"}'::jsonb) INTO v_res;
  v_acct := (v_res->>'account_id')::int;

  -- Einkommen +2000 (aktiv ueber alle Sub-Tests)
  SELECT finance.fn_create_recurring_payment(jsonb_build_object(
    'name','__srp_fold_inc__','account_id',v_acct,'direction','income','amount',2000,
    'schedule_unit','month','first_payment_date',current_date::text)) INTO v_res;

  -- ===== (5a, M3) zukuenftig datierte Erhoehung -> keine Note =====
  -- Ausgabe -500, valid_from in der Vergangenheit (sauberer Split). net = 2000 - 500 = +1500.
  SELECT finance.fn_create_recurring_payment(jsonb_build_object(
    'name','__srp_fold_exp_a__','account_id',v_acct,'direction','expense','amount',500,
    'schedule_unit','month','first_payment_date',(current_date - 30)::text)) INTO v_res;
  v_exp_a := (v_res->>'recurring_payment_id')::int;
  -- Erhoehung auf 3000 mit Stichtag in 30 Tagen: alte Zeile valid_to=Stichtag (>heute -> bleibt aktiv, -500),
  -- neue Zeile valid_from=Stichtag (>heute -> raus) -> Live-View weiter +1500 -> keine Note.
  SELECT finance.fn_set_recurring_payment(jsonb_build_object(
    'recurring_payment_id', v_exp_a, 'amount', 3000, 'valid_from', (current_date + 30)::text)) INTO v_res;
  IF (v_res->>'split')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [5a setup]: erwartet split=true, got %', v_res; END IF;
  IF v_res ? 'cashflow_coverage' THEN
    RAISE EXCEPTION 'FAIL [5a M3]: zukuenftig datierte Erhoehung darf KEINEN Sofort-Hinweis ausloesen, got %', v_res; END IF;
  RAISE NOTICE 'PASS [5a M3: zukuenftig datierte Erhoehung -> kein Sofort-Hinweis (Cron faengt es)]';

  -- exp_a (alte + neue Split-Zeile, gleicher Name) pausieren -> Szenario 5b sauber
  UPDATE finance.recurring_payments SET status = 'paused' WHERE name = '__srp_fold_exp_a__';

  -- ===== (5b) heute datierte Erhoehung -> Note =====
  -- Ausgabe -500, valid_from in der Vergangenheit. net = 2000 - 500 = +1500.
  SELECT finance.fn_create_recurring_payment(jsonb_build_object(
    'name','__srp_fold_exp_b__','account_id',v_acct,'direction','expense','amount',500,
    'schedule_unit','month','first_payment_date',(current_date - 30)::text)) INTO v_res;
  v_exp_b := (v_res->>'recurring_payment_id')::int;
  -- Erhoehung auf 3000 mit Stichtag heute: alte Zeile valid_to=heute (raus, valid_to>heute=false), neue Zeile
  -- valid_from=heute aktiv (-3000) -> net = 2000 - 3000 = -1000 -> cashflow_coverage-Note.
  SELECT finance.fn_set_recurring_payment(jsonb_build_object(
    'recurring_payment_id', v_exp_b, 'amount', 3000, 'valid_from', current_date::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [5b setup]: %', v_res; END IF;
  IF NOT (v_res ? 'cashflow_coverage') OR COALESCE(v_res->'cashflow_coverage'->>'note','') = '' THEN
    RAISE EXCEPTION 'FAIL [5b]: kein cashflow_coverage-Fold bei heute-datierter Erhoehung (net<0), got %', v_res; END IF;
  RAISE NOTICE 'PASS [5b: heute datierte Erhoehung kippt net<0 -> cashflow_coverage-Fold]';

  -- ===== (5c) ETF-Sparplan ist keine Fixkosten: Einnahmen 2000, ETF 1800, Miete 500 -> 1000 =====
  -- Als Fixkosten gezaehlt waere monthly_net = 2000 - 1800 - 1000 = -800 (Fehlalarm); richtig ist frei = 2000 - 1000 = +1000 -> keine Note.
  UPDATE finance.recurring_payments SET status = 'paused' WHERE name = '__srp_fold_exp_b__';
  DECLARE v_depot int; v_etf int; v_rent int; BEGIN
    INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
      VALUES ('__srp_fold_depot__','stocks_depot','EUR','active', v_acct) RETURNING id INTO v_depot;
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
      VALUES ('__srp_fold_etf__', v_acct, -1800, 'month', current_date - 30, current_date - 30) RETURNING id INTO v_etf;
    INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id)
      VALUES ('__srp_fold_etf_plan__', v_depot, 'SRPW', 'World', v_etf);
    SELECT finance.fn_create_recurring_payment(jsonb_build_object(
      'name','__srp_fold_rent__','account_id',v_acct,'direction','expense','amount',500,
      'schedule_unit','month','first_payment_date',(current_date - 30)::text)) INTO v_res;
    v_rent := (v_res->>'recurring_payment_id')::int;
    SELECT finance.fn_set_recurring_payment(jsonb_build_object(
      'recurring_payment_id', v_rent, 'amount', 1000, 'valid_from', current_date::text)) INTO v_res;
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [5c setup]: %', v_res; END IF;
    IF v_res ? 'cashflow_coverage' THEN
      RAISE EXCEPTION 'FAIL [5c]: Sparplan darf keinen Fixkosten-Hinweis ausloesen (frei +1000), got %', v_res; END IF;
    RAISE NOTICE 'PASS [5c Paket 3: Sparplan zaehlt nicht als Fixkosten -> kein cashflow_coverage]';
  END;
END $$;
ROLLBACK TO SAVEPOINT srp_fold;

-- ===== „Bank-Hinweis nur, wo er passt": executed_by am Uebertrag setzen (In-Place, Split, Kette, Ablehnungen) =====
SAVEPOINT srp_exec;
DO $$
DECLARE
  v_res JSONB; v_a INT; v_b INT; v_rp INT; v_new INT; v_plain INT; v_first TEXT := (CURRENT_DATE + 1)::text;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__srp_x_a__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__srp_x_b__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_res := finance.fn_create_recurring_transfer(jsonb_build_object('name','__srp_x_t__','from_account_id',v_a,
             'to_account_id',v_b,'amount',100,'schedule_unit','month','first_payment_date',v_first));
  v_rp := (v_res->>'recurring_payment_id')::int;

  -- [X1] In-Place: Nutzer sagt "laeuft als Dauerauftrag bei meiner Bank" -> gespeichert, Antwort traegt execution (kein Split)
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_rp, 'executed_by', 'bank'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'split')::boolean IS DISTINCT FROM false
     OR v_res->>'execution' IS DISTINCT FROM 'bank'
     OR (SELECT executed_by FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM 'bank'
     OR (v_res->'effective') ? 'execution' OR (v_res->'effective') ? 'executed_by' THEN
    RAISE EXCEPTION 'FAIL [X1] in-place executed_by=bank, got %', v_res; END IF;
  RAISE NOTICE 'PASS [X1] set executed_by in-place: gespeichert, execution=bank';

  -- [X2] ohne executed_by bleibt der gespeicherte Wert, die Antwort nennt den aufgeloesten (bank)
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_rp, 'notes', 'nur Notiz'));
  IF v_res->>'execution' IS DISTINCT FROM 'bank'
     OR (SELECT executed_by FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM 'bank' THEN
    RAISE EXCEPTION 'FAIL [X2] ohne Angabe bleibt bank, got %', v_res; END IF;
  RAISE NOTICE 'PASS [X2] ohne executed_by bleibt der Wert';

  -- [X3] Ablehnungen: ungueltiger Wert, Zeile ohne Ziel-Konto -> {ok:false}, nichts geaendert
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_rp, 'executed_by', 'auto'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false
     OR (SELECT executed_by FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM 'bank' THEN
    RAISE EXCEPTION 'FAIL [X3a] ungueltiger Wert, got %', v_res; END IF;
  v_res := finance.fn_create_recurring_payment(jsonb_build_object('name','__srp_x_plain__','account_id',v_a,
             'direction','expense','amount',30,'schedule_unit','month','first_payment_date',v_first));
  v_plain := (v_res->>'recurring_payment_id')::int;
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_plain, 'executed_by', 'bank'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false
     OR (SELECT executed_by FROM finance.recurring_payments WHERE id = v_plain) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [X3b] Nicht-Uebertrag, got %', v_res; END IF;
  RAISE NOTICE 'PASS [X3] ungueltiger Wert und Nicht-Uebertrag -> ok:false ohne Aenderung';

  -- [X4] Betrag + executed_by zusammen (Split): die neue Zeile traegt den Wert, die noch laufende alte auch
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_rp, 'amount', 120,
             'valid_from', (CURRENT_DATE + 30)::text, 'executed_by', 'manual'));
  v_new := (v_res->>'recurring_payment_id')::int;
  IF (v_res->>'split')::boolean IS DISTINCT FROM true OR v_new = v_rp OR v_res->>'execution' IS DISTINCT FROM 'manual'
     OR (SELECT executed_by FROM finance.recurring_payments WHERE id = v_new) IS DISTINCT FROM 'manual'
     OR (SELECT executed_by FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM 'manual' THEN
    RAISE EXCEPTION 'FAIL [X4] Split mit executed_by, got % / neu=% alt=%', v_res,
      (SELECT executed_by FROM finance.recurring_payments WHERE id = v_new),
      (SELECT executed_by FROM finance.recurring_payments WHERE id = v_rp); END IF;
  RAISE NOTICE 'PASS [X4] Betrag + executed_by: neue und noch laufende alte Zeile tragen den Wert';

  -- [X5] Kette: ein spaeteres Setzen auf einem Glied erreicht alle noch laufenden Glieder (Alarm liest den Kopf,
  --      die Uebersicht das gueltige Glied: beide muessen dasselbe zeigen)
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_new, 'executed_by', 'bank'));
  IF (SELECT count(*) FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp)) AND executed_by = 'bank') <> 2 THEN
    RAISE EXCEPTION 'FAIL [X5] Kette einheitlich bank: %', (SELECT jsonb_agg(executed_by) FROM finance.recurring_payments
                                                           WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))); END IF;
  -- und ein Split ohne neue Angabe erbt (neue Zeile traegt den bisherigen Wert)
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_new, 'amount', 140,
             'valid_from', (CURRENT_DATE + 60)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT executed_by FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int) IS DISTINCT FROM 'bank' THEN
    RAISE EXCEPTION 'FAIL [X5b] Split erbt executed_by, got %', v_res; END IF;
  RAISE NOTICE 'PASS [X5] Kette einheitlich, Split ohne Angabe erbt';
END $$;
ROLLBACK TO SAVEPOINT srp_exec;

-- Betrag 0 ist keine Aenderung, sondern eine korrigierbare Ablehnung (kein Split)
DO $$
DECLARE v_acc INT; v_rp INT; v_res JSONB;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"__test_srp0_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('__test_srp0_abo__', v_acc, -15, 'month', CURRENT_DATE + 5, CURRENT_DATE - 20) RETURNING id INTO v_rp;
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_rp, 'amount', 0));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false
     OR (SELECT count(*) FROM finance.recurring_payments WHERE name = '__test_srp0_abo__') <> 1 THEN
    RAISE EXCEPTION 'FAIL [Betrag 0]: %', v_res; END IF;
  RAISE NOTICE 'PASS set_recurring_payment [Betrag 0 -> ok:false ohne Split]';
END $$;

-- ---------- Zahlung mit geplanter Aenderung: 50 am 5., ab dem 1. des vierten Folgemonats 55 (Monate relativ zu heute) ----------
CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
-- alle kommenden Termine der Folgemonate 1 bis 6 als „<Monat>/<Tag>=<Betrag>“
CREATE FUNCTION pg_temp.dues(p_name text) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg((date_part('year', age(date_trunc('month', u.due_date), pg_temp.m(0))) * 12
                                + date_part('month', age(date_trunc('month', u.due_date), pg_temp.m(0))))::int
                               || '/' || extract(day FROM u.due_date)::int || '=' || abs(u.amount)::int, ' ' ORDER BY u.due_date), '')
      FROM finance.fn_upcoming_payments(pg_temp.m(1), pg_temp.m(7) - 1) u
      JOIN finance.recurring_payments r ON r.id = u.recurring_payment_id WHERE r.name = p_name $$;
CREATE FUNCTION pg_temp.head(p_name text) RETURNS int LANGUAGE sql AS $$
    SELECT id FROM finance.recurring_payments r WHERE name = p_name
       AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments s WHERE s.predecessor_id = r.id) $$;
CREATE FUNCTION pg_temp.setrp(p_name text, p_args jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', pg_temp.head(p_name)) || p_args) $$;
CREATE FUNCTION pg_temp.planned(p_name text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_acc int; v_r jsonb;
BEGIN
    v_acc := (finance.fn_create_account(jsonb_build_object('name', p_name || 'konto', 'account_type', 'cash'))->>'account_id')::int;
    v_r := finance.fn_create_recurring_payment(jsonb_build_object('name', p_name, 'account_id', v_acc, 'direction', 'expense', 'amount', 50,
             'schedule_unit', 'month', 'schedule_day_of_month', 5, 'first_payment_date', pg_temp.m(1) + 4));
    v_r := pg_temp.setrp(p_name, jsonb_build_object('amount', 55, 'valid_from', pg_temp.m(4)));
    IF (v_r->>'split')::boolean IS DISTINCT FROM true OR pg_temp.dues(p_name) <> '1/5=50 2/5=50 3/5=50 4/5=55 5/5=55 6/5=55' THEN
        RAISE EXCEPTION 'FAIL [Aufbau %]: % %', p_name, v_r, pg_temp.dues(p_name); END IF;
END $$;

SAVEPOINT planned_change;
-- [E1] Beenden vor dem Stichtag gilt fuer die ganze Zahlung; ein spaeteres Ende holt die geplante Aenderung zurueck
DO $$
DECLARE v_r jsonb;
BEGIN
  PERFORM pg_temp.planned('__pc_end__');
  v_r := pg_temp.setrp('__pc_end__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.dues('__pc_end__') <> '1/5=50 2/5=50'
     OR finance.fn_recurring_last_due(pg_temp.head('__pc_end__')) IS DISTINCT FROM pg_temp.m(2) + 4 THEN
    RAISE EXCEPTION 'FAIL [E1 vor dem Stichtag]: % letzter %', pg_temp.dues('__pc_end__'), finance.fn_recurring_last_due(pg_temp.head('__pc_end__')); END IF;
  v_r := pg_temp.setrp('__pc_end__', jsonb_build_object('valid_to', pg_temp.m(6) - 1));
  IF pg_temp.dues('__pc_end__') <> '1/5=50 2/5=50 3/5=50 4/5=55 5/5=55'
     OR finance.fn_recurring_last_due(pg_temp.head('__pc_end__')) IS DISTINCT FROM pg_temp.m(5) + 4 THEN
    RAISE EXCEPTION 'FAIL [E1 verschoben]: %', pg_temp.dues('__pc_end__'); END IF;
  -- drei Glieder: 60 ab dem fuenften Folgemonat, Ende im zweiten, dann wieder im sechsten
  v_r := pg_temp.setrp('__pc_end__', jsonb_build_object('amount', 60, 'valid_from', pg_temp.m(5)));
  v_r := pg_temp.setrp('__pc_end__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  IF pg_temp.dues('__pc_end__') <> '1/5=50 2/5=50' THEN RAISE EXCEPTION 'FAIL [E1 drei Glieder]: %', pg_temp.dues('__pc_end__'); END IF;
  v_r := pg_temp.setrp('__pc_end__', jsonb_build_object('valid_to', pg_temp.m(7) - 1));
  IF pg_temp.dues('__pc_end__') <> '1/5=50 2/5=50 3/5=50 4/5=55 5/5=60 6/5=60' THEN
    RAISE EXCEPTION 'FAIL [E1 drei Glieder verschoben]: %', pg_temp.dues('__pc_end__'); END IF;
  RAISE NOTICE 'PASS [E1: Ende vor dem Stichtag, verschoben, drei Glieder]';
END $$;
ROLLBACK TO SAVEPOINT planned_change;

-- [E2] Schutz: Ende nach dem Stichtag kuerzt nur das neue Glied
DO $$
BEGIN
  PERFORM pg_temp.planned('__pc_late__');
  PERFORM pg_temp.setrp('__pc_late__', jsonb_build_object('valid_to', pg_temp.m(5) - 1));
  IF pg_temp.dues('__pc_late__') <> '1/5=50 2/5=50 3/5=50 4/5=55' THEN RAISE EXCEPTION 'FAIL [E2]: %', pg_temp.dues('__pc_late__'); END IF;
  RAISE NOTICE 'PASS [E2: Ende nach dem Stichtag]';
END $$;
ROLLBACK TO SAVEPOINT planned_change;

-- [E3] fn_set_recurring_chain_end: sind alle Glieder leer, zaehlt ab dem ersten
DO $$
DECLARE v_h int;
BEGIN
  PERFORM pg_temp.planned('__pc_empty__');
  v_h := pg_temp.head('__pc_empty__');
  UPDATE finance.recurring_payments SET valid_to = valid_from WHERE name = '__pc_empty__';
  PERFORM finance.fn_set_recurring_chain_end(v_h, pg_temp.m(5));
  IF pg_temp.dues('__pc_empty__') <> '1/5=50 2/5=50 3/5=50 4/5=55' THEN RAISE EXCEPTION 'FAIL [E3]: %', pg_temp.dues('__pc_empty__'); END IF;
  RAISE NOTICE 'PASS [E3: alle Glieder leer]';
END $$;
ROLLBACK TO SAVEPOINT planned_change;

-- [R1] Pausieren und Fortsetzen ueber den Namen (Kopf) stellt beide Glieder wieder her
DO $$
BEGIN
  PERFORM pg_temp.planned('__pc_pause__');
  PERFORM pg_temp.setrp('__pc_pause__', '{"status":"paused"}');
  IF pg_temp.dues('__pc_pause__') <> '' THEN RAISE EXCEPTION 'FAIL [R1 Pause]: %', pg_temp.dues('__pc_pause__'); END IF;
  PERFORM pg_temp.setrp('__pc_pause__', '{"status":"active"}');
  IF pg_temp.dues('__pc_pause__') <> '1/5=50 2/5=50 3/5=50 4/5=55 5/5=55 6/5=55' THEN
    RAISE EXCEPTION 'FAIL [R1 Fortsetzen]: %', pg_temp.dues('__pc_pause__'); END IF;
  -- Schutz: „laeuft wieder ab dem Stichtag mit 54“ laesst das alte Glied pausiert
  PERFORM pg_temp.setrp('__pc_pause__', '{"status":"paused"}');
  PERFORM pg_temp.setrp('__pc_pause__', jsonb_build_object('status', 'active', 'amount', 54, 'valid_from', pg_temp.m(4)));
  IF pg_temp.dues('__pc_pause__') <> '4/5=54 5/5=54 6/5=54' THEN RAISE EXCEPTION 'FAIL [R1 ab Stichtag]: %', pg_temp.dues('__pc_pause__'); END IF;
  RAISE NOTICE 'PASS [R1: Fortsetzen gilt fuer die Zahlung]';
END $$;
ROLLBACK TO SAVEPOINT planned_change;

-- [K1] Korrektur der geplanten Aenderung am selben Stichtag: Betrag, Ende, Name und Notiz in place, kein drittes Glied
DO $$
DECLARE v_r jsonb; v_h int; v_row record;
BEGIN
  PERFORM pg_temp.planned('__pc_fix__');
  v_h := pg_temp.head('__pc_fix__');
  v_r := pg_temp.setrp('__pc_fix__', jsonb_build_object('amount', 54, 'valid_from', pg_temp.m(4), 'valid_to', pg_temp.m(4) - 1));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR pg_temp.dues('__pc_fix__') NOT LIKE '%4/5=55%' THEN
    RAISE EXCEPTION 'FAIL [K1 Ende vor dem Stichtag]: %', v_r; END IF;
  v_r := pg_temp.setrp('__pc_fix__', jsonb_build_object('amount', 54, 'valid_from', pg_temp.m(4), 'valid_to', pg_temp.m(6) - 1, 'notes', 'neuer Tarif'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'split')::boolean IS DISTINCT FROM false OR v_r ? 'previous_id'
     OR (v_r->>'recurring_payment_id')::int IS DISTINCT FROM v_h OR (v_r->>'first_due')::date IS DISTINCT FROM pg_temp.m(4) + 4 THEN
    RAISE EXCEPTION 'FAIL [K1 Rueckgabe]: %', v_r; END IF;
  IF pg_temp.dues('__pc_fix__') <> '1/5=50 2/5=50 3/5=50 4/5=54 5/5=54' THEN RAISE EXCEPTION 'FAIL [K1 Termine]: %', pg_temp.dues('__pc_fix__'); END IF;
  SELECT count(*) AS n, max(notes) AS notes INTO v_row FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_h));
  IF v_row.n <> 2 OR v_row.notes IS DISTINCT FROM 'neuer Tarif' THEN RAISE EXCEPTION 'FAIL [K1 Glieder/Notiz]: %', v_row; END IF;
  v_r := pg_temp.setrp('__pc_fix__', jsonb_build_object('amount', 53, 'valid_from', pg_temp.m(4), 'name', '__pc_fix_neu__'));
  IF NOT EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id = v_h AND name = '__pc_fix_neu__' AND amount = -53) THEN
    RAISE EXCEPTION 'FAIL [K1 Name]: %', v_r; END IF;
  RAISE NOTICE 'PASS [K1: Korrektur mit Ende, Notiz und Name]';
END $$;
ROLLBACK TO SAVEPOINT planned_change;

-- [K2] Korrektur mit neuem Tag: zwei Glieder, jeder Monat genau ein Termin (frueherer und spaeterer Tag)
DO $$
DECLARE v_r jsonb;
BEGIN
  PERFORM pg_temp.planned('__pc_day__');
  v_r := pg_temp.setrp('__pc_day__', jsonb_build_object('amount', 54, 'valid_from', pg_temp.m(4), 'schedule_day_of_month', 12));
  IF pg_temp.dues('__pc_day__') <> '1/5=50 2/5=50 3/5=50 4/12=54 5/12=54 6/12=54'
     OR (SELECT count(*) FROM finance.recurring_payments WHERE name = '__pc_day__') <> 2 THEN
    RAISE EXCEPTION 'FAIL [K2 spaeter]: % %', v_r, pg_temp.dues('__pc_day__'); END IF;
  v_r := pg_temp.setrp('__pc_day__', jsonb_build_object('amount', 56, 'valid_from', pg_temp.m(4), 'schedule_day_of_month', 2));
  IF pg_temp.dues('__pc_day__') <> '1/5=50 2/5=50 3/5=50 4/2=56 5/2=56 6/2=56' THEN
    RAISE EXCEPTION 'FAIL [K2 frueher]: % %', v_r, pg_temp.dues('__pc_day__'); END IF;
  RAISE NOTICE 'PASS [K2: Korrektur mit neuem Tag]';
END $$;
ROLLBACK TO SAVEPOINT planned_change;

-- [K3] frueheres oder kein Datum neben einer spaeteren Aenderung, schon gekuendigt: planned_change mit Stichtag und Betrag
DO $$
DECLARE v_r jsonb; v_before text;
BEGIN
  PERFORM pg_temp.planned('__pc_early__');
  v_before := pg_temp.dues('__pc_early__');
  v_r := pg_temp.setrp('__pc_early__', jsonb_build_object('amount', 52, 'valid_from', pg_temp.m(2)));
  IF v_r->>'code' IS DISTINCT FROM 'planned_change' OR (v_r->>'planned_from')::date IS DISTINCT FROM pg_temp.m(4)
     OR (v_r->>'planned_amount')::numeric IS DISTINCT FROM 55 OR pg_temp.dues('__pc_early__') <> v_before THEN
    RAISE EXCEPTION 'FAIL [K3 frueher]: %', v_r; END IF;
  v_r := pg_temp.setrp('__pc_early__', '{"amount":52}');
  IF v_r->>'code' IS DISTINCT FROM 'planned_change' THEN RAISE EXCEPTION 'FAIL [K3 ohne Datum]: %', v_r; END IF;
  PERFORM pg_temp.setrp('__pc_early__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  v_r := pg_temp.setrp('__pc_early__', jsonb_build_object('amount', 52, 'valid_from', pg_temp.m(4)));
  IF v_r->>'code' IS DISTINCT FROM 'planned_change' OR pg_temp.dues('__pc_early__') <> '1/5=50 2/5=50' THEN
    RAISE EXCEPTION 'FAIL [K3 gekuendigt]: % %', v_r, pg_temp.dues('__pc_early__'); END IF;
  -- Schutz: spaeteres Datum bleibt ein eigener Schritt
  PERFORM pg_temp.setrp('__pc_early__', jsonb_build_object('valid_to', pg_temp.m(7) - 1));
  v_r := pg_temp.setrp('__pc_early__', jsonb_build_object('amount', 60, 'valid_from', pg_temp.m(6)));
  IF (v_r->>'split')::boolean IS DISTINCT FROM true OR pg_temp.dues('__pc_early__') <> '1/5=50 2/5=50 3/5=50 4/5=55 5/5=55 6/5=60' THEN
    RAISE EXCEPTION 'FAIL [K3 spaeter]: % %', v_r, pg_temp.dues('__pc_early__'); END IF;
  RAISE NOTICE 'PASS [K3: planned_change]';
END $$;
ROLLBACK TO SAVEPOINT planned_change;

-- [K4] Aenderung ab heute, Korrektur ohne Datum
DO $$
DECLARE v_acc int; v_r jsonb;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"__pc_today_konto__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('__pc_today__', v_acc, -50, 'month', 5, pg_temp.m(-2) + 4, pg_temp.m(-2) + 4);
  PERFORM pg_temp.setrp('__pc_today__', '{"amount":55}');
  v_r := pg_temp.setrp('__pc_today__', '{"amount":54}');
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'split')::boolean IS DISTINCT FROM false
     OR (SELECT string_agg(amount::int::text, ',' ORDER BY id) FROM finance.recurring_payments WHERE name = '__pc_today__') IS DISTINCT FROM '-50,-54' THEN
    RAISE EXCEPTION 'FAIL [K4]: %', v_r; END IF;
  RAISE NOTICE 'PASS [K4: Aenderung ab heute, Korrektur ohne Datum]';
END $$;

ROLLBACK TO SAVEPOINT planned_change;

-- [K5] vor dem Stichtag gekuendigt, dann neuer Tag: wirkte nicht, darum planned_change wie beim Betrag; derselbe Tag geht durch
DO $$
DECLARE v_r jsonb;
BEGIN
  PERFORM pg_temp.planned('__pc_dayend__');
  PERFORM pg_temp.setrp('__pc_dayend__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  v_r := pg_temp.setrp('__pc_dayend__', '{"schedule_day_of_month":12}');
  IF v_r->>'code' IS DISTINCT FROM 'planned_change' OR (v_r->>'planned_from')::date IS DISTINCT FROM pg_temp.m(4)
     OR EXISTS (SELECT 1 FROM finance.recurring_payments WHERE name = '__pc_dayend__' AND schedule_day_of_month <> 5) THEN
    RAISE EXCEPTION 'FAIL [K5]: %', v_r; END IF;
  v_r := pg_temp.setrp('__pc_dayend__', '{"schedule_day_of_month":5}');
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [K5 derselbe Tag]: %', v_r; END IF;
  RAISE NOTICE 'PASS [K5: neuer Tag nach der Kuendigung]';
END $$;
ROLLBACK TO SAVEPOINT planned_change;

-- [N1] Name und Notiz gelten fuer die Zahlung: alle nicht beendeten Glieder, auch wenn der Kopf leer ist; beendete behalten ihre
DO $$
DECLARE v_h int; v_first int;
BEGIN
  PERFORM pg_temp.planned('__pc_name__');
  v_h := pg_temp.head('__pc_name__');
  SELECT predecessor_id INTO v_first FROM finance.recurring_payments WHERE id = v_h;
  PERFORM pg_temp.setrp('__pc_name__', '{"name":"__pc_name2__","notes":"Vertrag 1"}');
  IF (SELECT count(*) FROM finance.recurring_payments WHERE name = '__pc_name2__' AND notes = 'Vertrag 1') <> 2 THEN
    RAISE EXCEPTION 'FAIL [N1 alle Glieder]'; END IF;
  PERFORM pg_temp.setrp('__pc_name2__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  PERFORM pg_temp.setrp('__pc_name2__', '{"name":"__pc_name3__","notes":"Vertrag 2"}');
  IF (SELECT count(*) FROM finance.recurring_payments WHERE id IN (v_h, v_first) AND name = '__pc_name3__' AND notes = 'Vertrag 2') <> 2 THEN
    RAISE EXCEPTION 'FAIL [N1 leerer Kopf]'; END IF;
  UPDATE finance.recurring_payments SET valid_from = core.fn_today() - 40, valid_to = core.fn_today() - 1 WHERE id = v_first;
  UPDATE finance.recurring_payments SET valid_from = core.fn_today() - 1, valid_to = NULL WHERE id = v_h;
  PERFORM pg_temp.setrp('__pc_name3__', '{"name":"__pc_name4__","notes":"Vertrag 3"}');
  IF (SELECT name || notes FROM finance.recurring_payments WHERE id = v_first) IS DISTINCT FROM '__pc_name3__Vertrag 2' THEN
    RAISE EXCEPTION 'FAIL [N1 beendetes Glied bleibt]'; END IF;
  RAISE NOTICE 'PASS [N1: Name und Notiz fuer alle laufenden Glieder]';
END $$;

ROLLBACK TO SAVEPOINT planned_change;

-- [A7] Ende vor dem allerersten Termin: abgelehnt mit dem ersten Termin, unveraendert; Ende am ersten Termin geht
DO $$
DECLARE v_r jsonb; v_before text;
BEGIN
  PERFORM pg_temp.planned('__pc_never__');
  v_before := pg_temp.dues('__pc_never__');
  v_r := pg_temp.setrp('__pc_never__', jsonb_build_object('valid_to', pg_temp.m(1) + 3));
  IF v_r->>'code' IS DISTINCT FROM 'end_before_first_payment' OR (v_r->>'first_payment')::date IS DISTINCT FROM pg_temp.m(1) + 4
     OR pg_temp.dues('__pc_never__') <> v_before THEN RAISE EXCEPTION 'FAIL [A7]: % %', v_r, pg_temp.dues('__pc_never__'); END IF;
  v_r := pg_temp.setrp('__pc_never__', jsonb_build_object('valid_to', pg_temp.m(1) + 4));
  IF pg_temp.dues('__pc_never__') <> '1/5=50' THEN RAISE EXCEPTION 'FAIL [A7 Ende am ersten Termin]: %', v_r; END IF;
  RAISE NOTICE 'PASS [A7: Ende vor dem ersten Termin]';
END $$;

ROLLBACK;
