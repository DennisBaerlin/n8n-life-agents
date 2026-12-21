-- tests/db/finance/test_fn_import_stage.sql
-- Testet die Staging-Schicht der Bulk-Import-Pipeline:
--   * fn_import_stage      (Batch anlegen/erweitern + Auto-Validate; {ok:false} fuer Korrigierbares)
--   * fn_import_validate   (per-Row: Pflichtfelder, Enum-/Datums-/Zahlen-Casts, Dubletten-Backstop,
--                           Referenz-Aufloesung inkl. In-Batch-Konten)
--   * fn_import_update_row (Korrektur VOR dem Gate: Key-Merge/Row-Delete + Revalidate)
-- Alles BEGIN...ROLLBACK; Namen tragen __test_imp als Marker.
BEGIN;

DO $$
DECLARE
  v_result  JSONB;
  v_batch   UUID;
  v_status  TEXT;
  v_err     TEXT;
  v_acct_id INT;
BEGIN

  -- Fixture: ein bestehendes Konto fuer den Dubletten-Backstop
  INSERT INTO finance.accounts (name, account_type)
  VALUES ('__test_imp Bestandskonto', 'cash')
  RETURNING id INTO v_acct_id;

  -- ---------- TEST 1: happy path — 2 Konten + 1 Dauerauftrag (In-Batch-Referenz) ----------
  SELECT finance.fn_import_stage(jsonb_build_object(
    'source', 'chat',
    'rows', jsonb_build_array(
      jsonb_build_object('entity_type','account','name','__test_imp Giro','account_type','cash',
                         'bank','Lindenbank','opening_balance',1000),
      jsonb_build_object('entity_type','account','name','__test_imp Depot','account_type','stocks_depot',
                         'settlement_account','__test_imp Giro'),
      jsonb_build_object('entity_type','recurring_payment','name','__test_imp Gehalt','direction','income',
                         'amount',3000,'account','__test_imp Giro','schedule_unit','month',
                         'first_payment_date','2026-01-01')
    ))) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true
     OR (v_result->>'staged')::int IS DISTINCT FROM 3
     OR (v_result->>'valid')::int  IS DISTINCT FROM 3
     OR (v_result->>'invalid')::int IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL fn_import_stage [happy]: erwartet 3/3 valid, got %', v_result;
  END IF;
  v_batch := (v_result->>'batch_id')::uuid;
  RAISE NOTICE 'PASS fn_import_stage [3 Rows staged+valid, In-Batch-Settlement-Referenz erkannt]';

  -- ---------- TEST 2: korrigierbar — unbekannter entity_type -> {ok:false}, kein Insert ----------
  SELECT finance.fn_import_stage(jsonb_build_object(
    'rows', jsonb_build_array(jsonb_build_object('entity_type','spaceship','name','x'))
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_import_stage [unknown type]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_import_stage [unbekannter entity_type -> ok:false]';

  -- ---------- TEST 3: Dubletten-Backstop — bestehende Entitaet gleichen Namens -> Row invalid ----------
  SELECT finance.fn_import_stage(jsonb_build_object(
    'batch_id', v_batch,
    'rows', jsonb_build_array(
      jsonb_build_object('entity_type','account','name','__test_imp Bestandskonto','account_type','cash'))
  )) INTO v_result;
  IF (v_result->>'invalid')::int IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL Dubletten-Backstop: erwartet 1 invalid, got %', v_result;
  END IF;
  SELECT validation_error INTO v_err FROM finance.import_staging
  WHERE batch_id = v_batch AND row_no = 4;
  IF v_err NOT ILIKE '%exist%' THEN
    RAISE EXCEPTION 'FAIL Dubletten-Backstop: Fehlertext unklar: %', v_err;
  END IF;
  RAISE NOTICE 'PASS fn_import_validate [Dubletten-Backstop gegen Bestand: %]', v_err;

  -- ---------- TEST 4: fehlende Pflichtfelder + kaputte Referenz -> invalid mit klarem Grund ----------
  SELECT finance.fn_import_stage(jsonb_build_object(
    'batch_id', v_batch,
    'rows', jsonb_build_array(
      jsonb_build_object('entity_type','insurance','name','__test_imp Haftpflicht','premium_amount',10,
                         'schedule_unit','month','first_payment_date','2026-01-01'),                  -- Beitrag ohne debit_account
      jsonb_build_object('entity_type','recurring_payment','name','__test_imp Miete','direction','expense',
                         'amount',900,'account','__test_imp GIBTSNICHT','schedule_unit','month',
                         'first_payment_date','2026-01-01'),                                          -- Referenz unaufloesbar
      jsonb_build_object('entity_type','recurring_payment','name','__test_imp Bonus','direction','sideways',
                         'amount',100,'account','__test_imp Giro','schedule_unit','month',
                         'first_payment_date','2026-01-01')                                           -- direction-Enum kaputt
    ))) INTO v_result;
  -- Summary ist batch-weit: 3 neue invalid + die Dublette aus TEST 3 = 4
  IF (v_result->>'invalid')::int IS DISTINCT FROM 4 THEN
    RAISE EXCEPTION 'FAIL Pflichtfeld-/Referenz-Validierung: erwartet 4 invalid (3 neu + Dublette), got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_import_validate [Pflichtfelder/Referenz/Enum -> invalid je Row, Summary batch-weit]';

  -- ---------- TEST 5: savings_goal braucht genau eines von target_date/monthly_savings_rate ----------
  SELECT finance.fn_import_stage(jsonb_build_object(
    'batch_id', v_batch,
    'rows', jsonb_build_array(
      jsonb_build_object('entity_type','savings_goal','name','__test_imp Urlaub','target_amount',5000,
                         'account','__test_imp Giro','first_payment_date','2026-07-01'))
  )) INTO v_result;
  SELECT validation_error INTO v_err FROM finance.import_staging
  WHERE batch_id = v_batch AND row_no = 8;
  IF v_err IS NULL THEN
    RAISE EXCEPTION 'FAIL savings_goal-Validierung: weder target_date noch rate, aber Row valid';
  END IF;
  RAISE NOTICE 'PASS fn_import_validate [savings_goal ohne Datum/Rate -> invalid]';

  -- ---------- TEST 5b: savings_goal ohne reserve_account bleibt invalid (Sparkonto ist Pflicht) ----------
  SELECT finance.fn_import_update_row(jsonb_build_object(
    'batch_id', v_batch, 'row_no', 8,
    'payload_merge', jsonb_build_object('target_date','2027-12-31')
  )) INTO v_result;
  SELECT validation_error INTO v_err FROM finance.import_staging WHERE batch_id = v_batch AND row_no = 8;
  IF COALESCE(v_err, '') NOT ILIKE '%reserve_account%' THEN
    RAISE EXCEPTION 'FAIL savings_goal-Validierung: ohne reserve_account erwartet Zeilenfehler, got %', v_err;
  END IF;
  RAISE NOTICE 'PASS fn_import_validate [savings_goal ohne Sparkonto -> invalid]';

  -- ---------- TEST 5c (Sparziel-Zweckbindung): Depot als Topf ohne Startbestand/Sparplan -> invalid ----------
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__test_imp Settle5c', 'cash', 'EUR', 'active');
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
    VALUES ('__test_imp Depot5c', 'stocks_depot', 'EUR', 'active', (SELECT max(id) FROM finance.accounts WHERE name = '__test_imp Settle5c'));
  SELECT finance.fn_import_update_row(jsonb_build_object(
    'batch_id', v_batch, 'row_no', 8,
    'payload_merge', jsonb_build_object('reserve_account','__test_imp Depot5c')
  )) INTO v_result;
  SELECT validation_error INTO v_err FROM finance.import_staging WHERE batch_id = v_batch AND row_no = 8;
  IF COALESCE(v_err, '') NOT ILIKE '%is a depot%' THEN
    RAISE EXCEPTION 'FAIL savings_goal-Validierung: Depot-Topf ohne already_saved/savings_plan erwartet Zeilenfehler, got %', v_err;
  END IF;
  RAISE NOTICE 'PASS fn_import_validate [Depot-Topf ohne Startbestand/Sparplan -> invalid]';   -- TEST 6 setzt den Topf neu

  -- ---------- TEST 5d: Topf mit bestehendem Dauerauftrag -> replace_transfer noetig ----------
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__test_imp Quelle5d', 'cash', 'EUR', 'active');
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__test_imp Topf5d', 'cash', 'EUR', 'active');
  PERFORM finance.fn_create_recurring_transfer(jsonb_build_object('name','__test_imp Uebertrag5d',
    'from_account_id',(SELECT max(id) FROM finance.accounts WHERE name = '__test_imp Quelle5d'),
    'to_account_id',(SELECT max(id) FROM finance.accounts WHERE name = '__test_imp Topf5d'),
    'amount',100,'schedule_unit','month','schedule_day_of_month',1,
    'first_payment_date',(date_trunc('month', current_date) + interval '1 month')::date));
  SELECT finance.fn_import_update_row(jsonb_build_object(
    'batch_id', v_batch, 'row_no', 8,
    'payload_merge', jsonb_build_object('reserve_account','__test_imp Topf5d','account','__test_imp Quelle5d')
  )) INTO v_result;
  SELECT validation_error INTO v_err FROM finance.import_staging WHERE batch_id = v_batch AND row_no = 8;
  IF COALESCE(v_err, '') NOT ILIKE '%replace_transfer%' THEN
    RAISE EXCEPTION 'FAIL savings_goal-Validierung: Topf mit Dauerauftrag erwartet replace_transfer-Fehler, got %', v_err;
  END IF;
  SELECT finance.fn_import_update_row(jsonb_build_object(
    'batch_id', v_batch, 'row_no', 8,
    'payload_merge', jsonb_build_object('replace_transfer','false')
  )) INTO v_result;
  SELECT validation_error INTO v_err FROM finance.import_staging WHERE batch_id = v_batch AND row_no = 8;
  IF COALESCE(v_err, '') ILIKE '%standing transfer%' THEN
    RAISE EXCEPTION 'FAIL savings_goal-Validierung: replace_transfer=false muss den Fehler aufloesen, got %', v_err;
  END IF;
  -- ein im Batch neues Abbuchungskonto hat noch keinen Dauerauftrag -> kein Fehler (der Commit filtert nach ihm)
  SELECT finance.fn_import_update_row(jsonb_build_object(
    'batch_id', v_batch, 'row_no', 8,
    'payload_merge', jsonb_build_object('account','__test_imp Giro','replace_transfer','')
  )) INTO v_result;
  SELECT validation_error INTO v_err FROM finance.import_staging WHERE batch_id = v_batch AND row_no = 8;
  IF COALESCE(v_err, '') ILIKE '%standing transfer%' THEN
    RAISE EXCEPTION 'FAIL savings_goal-Validierung: Batch-neues Abbuchungskonto darf keinen Dauerauftrag-Fehler geben, got %', v_err;
  END IF;
  RAISE NOTICE 'PASS fn_import_validate [Topf mit Dauerauftrag -> replace_transfer noetig, Antwort loest den Fehler]';

  -- ---------- TEST 6: fn_import_update_row — Korrektur macht Row valid ----------
  SELECT finance.fn_import_update_row(jsonb_build_object(
    'batch_id', v_batch, 'row_no', 8,
    'payload_merge', jsonb_build_object('reserve_account','__test_imp Bestandskonto')
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL fn_import_update_row [merge]: got %', v_result;
  END IF;
  SELECT status INTO v_status FROM finance.import_staging
  WHERE batch_id = v_batch AND row_no = 8;
  IF v_status IS DISTINCT FROM 'valid' THEN
    RAISE EXCEPTION 'FAIL fn_import_update_row [merge]: Row nicht valid nach Korrektur, status=%', v_status;
  END IF;
  RAISE NOTICE 'PASS fn_import_update_row [Key-Merge -> revalidiert -> valid]';

  -- ---------- TEST 7: fn_import_update_row — Row loeschen ----------
  SELECT finance.fn_import_update_row(jsonb_build_object(
    'batch_id', v_batch, 'row_no', 4, 'delete_row', true
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL fn_import_update_row [delete]: got %', v_result;
  END IF;
  IF EXISTS (SELECT 1 FROM finance.import_staging WHERE batch_id = v_batch AND row_no = 4) THEN
    RAISE EXCEPTION 'FAIL fn_import_update_row [delete]: Row existiert noch';
  END IF;
  RAISE NOTICE 'PASS fn_import_update_row [delete_row]';

  -- ---------- TEST 8: update auf unbekannte Row -> {ok:false} ----------
  SELECT finance.fn_import_update_row(jsonb_build_object(
    'batch_id', v_batch, 'row_no', 999, 'payload_merge', '{}'::jsonb
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_import_update_row [missing row]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_import_update_row [unbekannte Row -> ok:false]';

  -- ---------- TEST 9: In-Batch-Dublette (zweimal derselbe Konto-Name im Batch) -> invalid ----------
  SELECT finance.fn_import_stage(jsonb_build_object(
    'batch_id', v_batch,
    'rows', jsonb_build_array(
      jsonb_build_object('entity_type','account','name','__test_imp Giro','account_type','cash'))
  )) INTO v_result;
  SELECT validation_error INTO v_err FROM finance.import_staging
  WHERE batch_id = v_batch AND row_no = (SELECT MAX(row_no) FROM finance.import_staging WHERE batch_id = v_batch);
  IF v_err IS NULL THEN
    RAISE EXCEPTION 'FAIL In-Batch-Dublette: doppelter Name im Batch wurde valid';
  END IF;
  RAISE NOTICE 'PASS fn_import_validate [In-Batch-Dublette -> invalid]';

END $$;

-- ============================================================
-- Modell-Eingaben -> {ok:false} statt Absturz (Build-Sentinel statt rows-Array, kaputte batch_id /
-- row_no, Sentinel statt payload_merge-Objekt).
-- ============================================================
DO $$
DECLARE r jsonb;
BEGIN
  r := finance.fn_import_stage('{"rows": "__invalid_json__"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT ILIKE '%non-empty array%' THEN
    RAISE EXCEPTION 'FAIL guards [stage Sentinel]: %', r; END IF;
  r := finance.fn_import_stage('{"batch_id": "batch-7", "rows": [{"entity_type": "account", "name": "x", "account_type": "cash"}]}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT ILIKE '%UUID%' THEN
    RAISE EXCEPTION 'FAIL guards [stage batch_id kaputt]: %', r; END IF;
  r := finance.fn_import_update_row('{"batch_id": "nope", "row_no": 1, "payload_merge": {}}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT ILIKE '%UUID%' THEN
    RAISE EXCEPTION 'FAIL guards [update batch_id kaputt]: %', r; END IF;
  r := finance.fn_import_update_row('{"batch_id": "00000000-0000-0000-0000-000000000000", "row_no": "sieben"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT ILIKE '%row_no%' THEN
    RAISE EXCEPTION 'FAIL guards [update row_no kaputt]: %', r; END IF;
  RAISE NOTICE 'PASS import guards [Sentinel/batch_id/row_no -> ok:false, kein Absturz]';
END $$;

-- ============================================================
-- Feld-Allow-List — eine Zeile traegt nur Felder, die die Bestaetigungskarte ihrer Art zeigt
-- (fn_import_bundle reicht den Payload sonst ungesehen an fn_create_*/fn_book_* weiter, z. B. order_fee_eur).
-- provider_symbol ist erlaubt: tool_commit_import setzt es aus der Yahoo-Aufloesung der ISIN
-- und die Karte zeigt es.
-- ============================================================
DO $$
DECLARE r jsonb; v_err text;
BEGIN
  r := finance.fn_import_stage(jsonb_build_object('rows', jsonb_build_array(
    jsonb_build_object('entity_type','account','name','__test_imp_al Giro','account_type','cash','iban','DE00'),
    jsonb_build_object('entity_type','account','name','__test_imp_al Depot','account_type','stocks_depot',
                       'settlement_account','__test_imp_al Giro2'),
    jsonb_build_object('entity_type','account','name','__test_imp_al Giro2','account_type','cash','bank','Lindenbank',
                       'account_number','DE02','currency','EUR','opening_balance',5,'interest_rate',1,
                       'interest_credit_unit','month','interest_valid_from','2026-01-01'),
    jsonb_build_object('entity_type','stock_buy','depot','__test_imp_al Depot','symbol','X','isin','IE0000000001',
                       'shares',1,'price_per_share',1,'order_fee_eur',1))));
  SELECT validation_error INTO v_err FROM finance.import_staging WHERE batch_id = (r->>'batch_id')::uuid AND row_no = 1;
  IF v_err IS NULL OR v_err NOT ILIKE '%iban%' THEN
    RAISE EXCEPTION 'FAIL allow-list [account iban]: %', v_err; END IF;
  SELECT validation_error INTO v_err FROM finance.import_staging WHERE batch_id = (r->>'batch_id')::uuid AND row_no = 4;
  IF v_err IS NULL OR v_err NOT ILIKE '%order_fee_eur%' THEN
    RAISE EXCEPTION 'FAIL allow-list [stock_buy order_fee_eur]: %', v_err; END IF;
  IF (SELECT status FROM finance.import_staging WHERE batch_id = (r->>'batch_id')::uuid AND row_no = 3) <> 'valid' THEN
    RAISE EXCEPTION 'FAIL allow-list [erlaubte Felder]: %',
      (SELECT validation_error FROM finance.import_staging WHERE batch_id = (r->>'batch_id')::uuid AND row_no = 3); END IF;
  -- jede Art hat eine Liste; der Typ-Schluessel ist immer erlaubt (fn_import_stage trennt ihn ab)
  IF EXISTS (SELECT 1 FROM unnest(ARRAY['account','stock_buy','insurance','pension','pension_statement',
               'recurring_payment','real_estate','savings_goal','loan']) t
             WHERE COALESCE(cardinality(finance.fn_import_allowed_keys(t)), 0) = 0) THEN
    RAISE EXCEPTION 'FAIL allow-list: eine Art ohne Feldliste'; END IF;
  RAISE NOTICE 'PASS import allow-list [unbekanntes Feld -> invalid mit Feldname, erlaubte Felder valid]';

  -- Typ-Pruefung erlaubter Felder: was die Karte (fn_import_card_rows) und der Commit casten, muss schon hier
  -- als Zeilenfehler auffallen — sonst bricht der Kartenbau einer "gueltigen" Zeile ab.
  r := finance.fn_import_stage(jsonb_build_object('rows', jsonb_build_array(
    jsonb_build_object('entity_type','account','name','__test_imp_ty A','account_type','cash','interest_rate',1,'interest_valid_from','ab sofort'),
    jsonb_build_object('entity_type','account','name','__test_imp_ty B','account_type','cash','interest_rate',1,'interest_auto_post','ja'),
    jsonb_build_object('entity_type','account','name','__test_imp_ty C','account_type','cash','interest_rate',1,'interest_credit_unit','quartal'),
    jsonb_build_object('entity_type','insurance','name','__test_imp_ty D','annual_premium',100,'debit_account','__test_imp_ty A',
                       'first_payment_date','2026-01-01','schedule_interval','2.5'))));
  IF (SELECT COUNT(*) FROM finance.import_staging WHERE batch_id = (r->>'batch_id')::uuid AND status = 'invalid') <> 4 THEN
    RAISE EXCEPTION 'FAIL typ-pruefung: erwartet 4 invalid, got %',
      (SELECT jsonb_agg(jsonb_build_object('row', row_no, 'status', status, 'err', validation_error)) FROM finance.import_staging WHERE batch_id = (r->>'batch_id')::uuid);
  END IF;
  IF finance.fn_import_card_rows((r->>'batch_id')::uuid) IS DISTINCT FROM '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL typ-pruefung: ungueltige Zeilen erscheinen auf der Karte'; END IF;
  RAISE NOTICE 'PASS import typ-pruefung [Datum/Ja-Nein/Kadenz/Ganzzahl falsch -> invalid, Karte bleibt leer]';
END $$;

-- Herkunft (user_message = aktuelle Nachricht): Betraege, Staende, Stueckzahl, Kurs und Stichtage einer Chat-Zeile muessen
-- darin stehen; Rhythmus-Felder, erster Zahltag und Gueltig-ab uebersetzt das Modell aus Worten und bleiben frei;
-- Vision-Zeilen nimmt fn_import_stage ohne Pruefung, jede Korrektur per fn_import_update_row wird geprueft.
DO $$
DECLARE
  r       JSONB;
  v_batch UUID;
  v_n     INT;
  v_first DATE := (date_trunc('month', core.fn_today()) + interval '1 month')::date;
BEGIN
  -- Liste nur in einer frueheren Nachricht -> nichts eingestellt
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'user_message', 'Ja, importier das jetzt bitte.',
    'rows', jsonb_build_array(
      jsonb_build_object('entity_type', 'account', 'name', '__test_imp_vo Giro', 'account_type', 'cash', 'opening_balance', 1250),
      jsonb_build_object('entity_type', 'account', 'name', '__test_imp_vo Tagesgeld', 'account_type', 'cash', 'opening_balance', 3400))));
  SELECT count(*) INTO v_n FROM finance.import_staging WHERE payload->>'name' LIKE '__test_imp_vo%';
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'field' IS DISTINCT FROM 'opening_balance' OR v_n <> 0 THEN
    RAISE EXCEPTION 'FAIL import origin [I1 Werte nicht in der Nachricht]: % / % Zeilen', r, v_n; END IF;

  -- Werte genannt; Versicherung "zum Monatsende, ab naechstem Monat": Rhythmus und erster Zahltag frei, Betrag genannt
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat',
    'user_message', 'Giro mit 1.250 Euro, Tagesgeld mit 3.400 Euro, Hausrat 12,50 Euro monatlich zum Monatsende ab naechstem Monat vom Giro.',
    'rows', jsonb_build_array(
      jsonb_build_object('entity_type', 'account', 'name', '__test_imp_vo Giro', 'account_type', 'cash', 'opening_balance', 1250),
      jsonb_build_object('entity_type', 'account', 'name', '__test_imp_vo Tagesgeld', 'account_type', 'cash', 'opening_balance', 3400),
      jsonb_build_object('entity_type', 'insurance', 'name', '__test_imp_vo Hausrat', 'premium_amount', 12.50, 'schedule_unit', 'month',
                         'schedule_day_of_month', -1, 'first_payment_date', v_first::text, 'debit_account', '__test_imp_vo Giro'))));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'staged')::int <> 3 THEN
    RAISE EXCEPTION 'FAIL import origin [I2 genannt, Rhythmus frei]: %', r; END IF;
  v_batch := (r->>'batch_id')::uuid;
  -- source setzt das Werkzeug fest; ein Vision-Stapel wird nicht gegen die Nachricht geprueft
  r := finance.fn_import_stage(jsonb_build_object('source', 'vision', 'user_message', 'Hier die Police [attachment file_id=x type=photo]',
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'account', 'name', '__test_imp_vo Vision', 'account_type', 'cash', 'opening_balance', 777))));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL import origin [I3 Vision ungeprueft]: %', r; END IF;
  RAISE NOTICE 'PASS import origin [I1-I3 Feldliste aus der Nachricht, Rhythmus frei, Vision ungeprueft]';

  -- Korrektur: neuer Stand nicht in der Nachricht -> abgelehnt, Zeile unveraendert; genannt -> uebernommen
  r := finance.fn_import_update_row(jsonb_build_object('batch_id', v_batch, 'row_no', 1,
         'payload_merge', jsonb_build_object('opening_balance', 5230), 'user_message', 'Beim Giro stimmt der Stand nicht.'));
  IF (r->>'ok')::boolean IS DISTINCT FROM false
     OR (SELECT (payload->>'opening_balance')::numeric FROM finance.import_staging WHERE batch_id = v_batch AND row_no = 1) <> 1250 THEN
    RAISE EXCEPTION 'FAIL import origin [U1 Korrektur nicht genannt]: %', r; END IF;
  r := finance.fn_import_update_row(jsonb_build_object('batch_id', v_batch, 'row_no', 1,
         'payload_merge', jsonb_build_object('opening_balance', 5230), 'user_message', 'Beim Giro sind es 5.230 Euro.'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT (payload->>'opening_balance')::numeric FROM finance.import_staging WHERE batch_id = v_batch AND row_no = 1) <> 5230 THEN
    RAISE EXCEPTION 'FAIL import origin [U2 Korrektur genannt]: %', r; END IF;
  RAISE NOTICE 'PASS import origin [U1-U2 Korrektur nur mit Wert in der Nachricht]';
END $$;

-- Feldliste je Art (finance.fn_import_value_fields): Betraege, Staende, Stueckzahl, Kurs und die Stichtage
-- transaction_date/value_updated_at/statement_date muessen in der Nachricht stehen; 0 ist kein Nutzer-Wert ("ohne Gebuehr").
DO $$
DECLARE
  r   JSONB;
  v_n INT;
BEGIN
  IF finance.fn_import_value_fields('stock_buy') IS DISTINCT FROM ARRAY['shares','price_per_share','order_fee','transaction_date']
     OR finance.fn_import_value_fields('account') IS DISTINCT FROM ARRAY['opening_balance']
     OR finance.fn_import_value_fields('recurring_payment') IS DISTINCT FROM ARRAY['amount']
     OR finance.fn_import_value_fields('loan') IS DISTINCT FROM ARRAY['original_amount','current_balance','monthly_annuity']
     OR finance.fn_import_value_fields('insurance') IS DISTINCT FROM ARRAY['premium_amount','annual_premium','coverage_amount'] THEN
    RAISE EXCEPTION 'FAIL import origin [F0 Feldliste]: %', finance.fn_import_value_fields('stock_buy'); END IF;
  -- jedes Feld der Liste ist ein erlaubtes Feld seiner Art
  IF EXISTS (SELECT 1 FROM unnest(ARRAY['account','stock_buy','reward','insurance','pension','pension_statement','recurring_payment',
                                        'real_estate','savings_goal','loan']) t, unnest(finance.fn_import_value_fields(t)) f
             WHERE f <> ALL (finance.fn_import_allowed_keys(t))) THEN
    RAISE EXCEPTION 'FAIL import origin [F0 Feldliste nicht erlaubt]'; END IF;

  -- Stueckzahl aus einer frueheren Nachricht -> value_not_stated, nichts eingestellt
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'user_message', 'Leg die Position bitte an, Kurs 120 Euro.',
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'stock_buy', 'depot', '__test_imp_vf Depot', 'isin', 'US0378331005',
      'name', '__test_imp_vf Aktie', 'shares', 2.5, 'price_per_share', 120, 'order_fee', 0))));
  SELECT count(*) INTO v_n FROM finance.import_staging WHERE payload->>'name' LIKE '__test_imp_vf%';
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'value_not_stated' OR r->>'field' IS DISTINCT FROM 'shares'
     OR r->>'name' IS DISTINCT FROM '__test_imp_vf Aktie' OR v_n <> 0 THEN
    RAISE EXCEPTION 'FAIL import origin [F1 Stueckzahl nicht genannt]: % / %', r, v_n; END IF;
  -- Kauftag nicht in der Nachricht -> date_not_stated
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'user_message', '2,5 Stueck zu 120 Euro gekauft.',
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'stock_buy', 'depot', '__test_imp_vf Depot', 'isin', 'US0378331005',
      'name', '__test_imp_vf Aktie', 'shares', 2.5, 'price_per_share', 120, 'transaction_date', '2000-01-14'))));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'date_not_stated' OR r->>'field' IS DISTINCT FROM 'transaction_date' THEN
    RAISE EXCEPTION 'FAIL import origin [F2 Kauftag nicht genannt]: %', r; END IF;
  -- alles genannt, Gebuehr 0 ohne Nennung -> eingestellt
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'user_message', 'Am 14.01.2000 2,5 Stueck zu 120 Euro gekauft, ohne Gebuehr.',
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'stock_buy', 'depot', '__test_imp_vf Depot', 'isin', 'US0378331005',
      'name', '__test_imp_vf Aktie', 'shares', 2.5, 'price_per_share', 120, 'order_fee', 0, 'transaction_date', '2000-01-14'))));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'staged')::int <> 1 THEN
    RAISE EXCEPTION 'FAIL import origin [F3 genannt, 0 frei]: %', r; END IF;
  -- Gebuehr 0, die Nachricht erwaehnt keine Gebuehr -> eingestellt (0 gilt ohne Nennung)
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'user_message', 'Am 14.01.2000 2,5 Stueck zu 120 Euro gekauft.',
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'stock_buy', 'depot', '__test_imp_vf Depot', 'isin', 'US0378331005',
      'name', '__test_imp_vf Aktie', 'shares', 2.5, 'price_per_share', 120, 'order_fee', 0, 'transaction_date', '2000-01-14'))));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'staged')::int <> 1 THEN
    RAISE EXCEPTION 'FAIL import origin [F3b 0 ohne Erwaehnung]: %', r; END IF;
  -- dieselbe Zeile mit Gebuehr 3, die die Nachricht nicht nennt -> value_not_stated an order_fee
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'user_message', 'Am 14.01.2000 2,5 Stueck zu 120 Euro gekauft.',
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'stock_buy', 'depot', '__test_imp_vf Depot', 'isin', 'US0378331005',
      'name', '__test_imp_vf Aktie', 'shares', 2.5, 'price_per_share', 120, 'order_fee', 3, 'transaction_date', '2000-01-14'))));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'value_not_stated' OR r->>'field' IS DISTINCT FROM 'order_fee' THEN
    RAISE EXCEPTION 'FAIL import origin [F3c Gebuehr 3 nicht genannt]: %', r; END IF;
  -- Kredit-Restschuld als deutsche Zahl im Text, Rate nicht genannt -> value_not_stated an monthly_annuity
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'user_message', 'Kredit ueber 20.000, Restschuld 12.345,67.',
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'loan', 'name', '__test_imp_vf Kredit', 'original_amount', 20000,
      'current_balance', '12.345,67', 'monthly_annuity', 350))));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'field' IS DISTINCT FROM 'monthly_annuity' THEN
    RAISE EXCEPTION 'FAIL import origin [F4 Rate nicht genannt]: %', r; END IF;
  RAISE NOTICE 'PASS import origin [F0-F4 Feldliste je Art, Stichtag, 0 frei, anderer Wert nicht]';
END $$;

-- Stapel-Angebot (Depot neu im Stapel): der gedruckte Cash-Stand gilt als Startstand einer Konto-Zeile genau dieses
-- Stapels und Chats (Korrektur oder neue Zeile im Stapel); ein anderer Stapel, ein anderes Feld oder ein anderer Chat
-- passt nicht. Eingeloest wird vor dem ersten Write.
DO $$
DECLARE
  r      JSONB;
  v_b    UUID;
  v_b3   UUID;
  v_chat TEXT := '7799001';
  v_msg  TEXT := 'Ja, nimm den Stand aus der Uebersicht.';
BEGIN
  r := finance.fn_import_stage(jsonb_build_object('source', 'vision', 'rows', jsonb_build_array(
    jsonb_build_object('entity_type', 'account', 'name', '__test_imp_so Cash', 'account_type', 'cash'),
    jsonb_build_object('entity_type', 'account', 'name', '__test_imp_so Depot', 'account_type', 'stocks_depot', 'settlement_account', '__test_imp_so Cash'))));
  v_b := (r->>'batch_id')::uuid;
  r := finance.fn_import_stage(jsonb_build_object('source', 'vision', 'rows', jsonb_build_array(
    jsonb_build_object('entity_type', 'account', 'name', '__test_imp_so Cash3', 'account_type', 'cash'))));
  v_b3 := (r->>'batch_id')::uuid;
  PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', v_chat, 'batch_id', v_b, 'amount', 1234.56,
    'balance_date', to_char(core.fn_today() - 3, 'YYYY-MM-DD'), 'origin', 'file'));

  -- anderer Stapel: kein Treffer, Angebot bleibt
  r := finance.fn_import_update_row(jsonb_build_object('batch_id', v_b3, 'row_no', 1, 'chat_id', v_chat, 'user_message', v_msg,
         'payload_merge', jsonb_build_object('opening_balance', 1234.56)));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'balance_not_stated'
     OR NOT EXISTS (SELECT 1 FROM finance.import_staging WHERE origin = 'value_offer' AND payload->>'batch_id' = v_b::text) THEN
    RAISE EXCEPTION 'FAIL import offer [S1 anderer Stapel]: %', r; END IF;
  -- anderer Chat: kein Treffer
  r := finance.fn_import_update_row(jsonb_build_object('batch_id', v_b, 'row_no', 1, 'chat_id', '7799002', 'user_message', v_msg,
         'payload_merge', jsonb_build_object('opening_balance', 1234.56)));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'balance_not_stated' THEN
    RAISE EXCEPTION 'FAIL import offer [S2 anderer Chat]: %', r; END IF;
  -- anderes Feld im selben Stapel (Dauerauftrag mit demselben Betrag): kein Treffer
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'batch_id', v_b, 'chat_id', v_chat, 'user_message', v_msg,
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'recurring_payment', 'name', '__test_imp_so Sparplan', 'account', '__test_imp_so Cash',
      'direction', 'expense', 'amount', 1234.56, 'schedule_unit', 'month'))));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'field' IS DISTINCT FROM 'amount' THEN
    RAISE EXCEPTION 'FAIL import offer [S3 anderes Feld]: %', r; END IF;
  -- Korrektur der Cash-Zeile genau dieses Stapels: angenommen, Angebot verbraucht
  r := finance.fn_import_update_row(jsonb_build_object('batch_id', v_b, 'row_no', 1, 'chat_id', v_chat, 'user_message', v_msg,
         'payload_merge', jsonb_build_object('opening_balance', 1234.56)));
  IF (r->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT (payload->>'opening_balance')::numeric FROM finance.import_staging WHERE batch_id = v_b AND row_no = 1) IS DISTINCT FROM 1234.56 THEN
    RAISE EXCEPTION 'FAIL import offer [S4 Korrektur aus dem Angebot]: %', r; END IF;
  IF EXISTS (SELECT 1 FROM finance.import_staging WHERE origin = 'value_offer' AND payload->>'batch_id' = v_b::text) THEN
    RAISE EXCEPTION 'FAIL import offer [S4 Angebot nicht verbraucht]'; END IF;
  -- neue Konto-Zeile im Stapel mit dem angebotenen Stand: angenommen, Angebot verbraucht
  PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', v_chat, 'batch_id', v_b, 'amount', 99.5, 'origin', 'file'));
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'batch_id', v_b, 'chat_id', v_chat, 'user_message', v_msg,
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'account', 'name', '__test_imp_so Cash2', 'account_type', 'cash', 'opening_balance', 99.5))));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'staged')::int <> 1
     OR EXISTS (SELECT 1 FROM finance.import_staging WHERE origin = 'value_offer' AND payload->>'batch_id' = v_b::text) THEN
    RAISE EXCEPTION 'FAIL import offer [S5 neue Zeile aus dem Angebot]: %', r; END IF;
  -- zwei neue Depots im Stapel: je Verrechnungskonto sein gedruckter Stand (zwei Angebote, beide eingeloest)
  PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', v_chat, 'batch_id', v_b, 'depot', '__test_imp_so DepotA', 'amount', 1000, 'origin', 'file'));
  PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', v_chat, 'batch_id', v_b, 'depot', '__test_imp_so DepotB', 'amount', 2000, 'origin', 'file'));
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'batch_id', v_b, 'chat_id', v_chat, 'user_message', v_msg,
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'account', 'name', '__test_imp_so CashA', 'account_type', 'cash', 'opening_balance', 1000),
                              jsonb_build_object('entity_type', 'account', 'name', '__test_imp_so CashB', 'account_type', 'cash', 'opening_balance', 2000))));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'staged')::int <> 2
     OR EXISTS (SELECT 1 FROM finance.import_staging WHERE origin = 'value_offer' AND payload->>'batch_id' = v_b::text) THEN
    RAISE EXCEPTION 'FAIL import offer [S6 zwei Depots, zwei Angebote]: %', r; END IF;
  -- zwei Zeilen mit demselben angebotenen Stand: das eine Angebot traegt beide (keine Ablehnung "ersetzt")
  PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', v_chat, 'batch_id', v_b, 'amount', 77, 'origin', 'file'));
  r := finance.fn_import_stage(jsonb_build_object('source', 'chat', 'batch_id', v_b, 'chat_id', v_chat, 'user_message', v_msg,
    'rows', jsonb_build_array(jsonb_build_object('entity_type', 'account', 'name', '__test_imp_so CashC1', 'account_type', 'cash', 'opening_balance', 77),
                              jsonb_build_object('entity_type', 'account', 'name', '__test_imp_so CashC2', 'account_type', 'cash', 'opening_balance', 77))));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'staged')::int <> 2 THEN
    RAISE EXCEPTION 'FAIL import offer [S7 ein Angebot, zwei Zeilen]: %', r; END IF;
  RAISE NOTICE 'PASS import offer [S1-S5 Stapel-Angebot nur fuer opening_balance einer Konto-Zeile dieses Stapels und Chats]';
END $$;

ROLLBACK;
