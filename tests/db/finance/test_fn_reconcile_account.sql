-- tests/db/finance/test_fn_reconcile_account.sql
-- Testet fn_reconcile_account: ohne Differenz (kein TX), mit Differenz (+/- Korrekturbuchung)
BEGIN;

DO $$
DECLARE
  v_result      JSONB;
  v_acct_id     INT;
  v_got_bal     NUMERIC;
  v_got_ts      DATE;
  v_got_last    NUMERIC;
  v_tx_id       INT;
BEGIN

  -- Setup: Konto
  SELECT finance.fn_create_account(
    '{"name":"__test_reconcile_acct__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_acct_id := (v_result->>'account_id')::int;

  -- Setup: Transaktion -> Balance = 1000
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
  VALUES (v_acct_id, 1000, CURRENT_DATE, 'other', 'Test-Einlage');

  -- TEST 1: Abgleich ohne Differenz (confirmed = db_balance = 1000)
  SELECT finance.fn_reconcile_account(jsonb_build_object(
    'account_id',         v_acct_id,
    'confirmed_balance',  1000,
    'reconciliation_date', CURRENT_DATE::text,
    'notes',              ''
  )) INTO v_result;

  IF (v_result->>'difference')::numeric IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account [kein Diff]: erwartet 0, got %', v_result->>'difference';
  END IF;
  IF (v_result->>'reconciliation_tx_id') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account [kein TX]: kein TX erwartet, aber einer angelegt';
  END IF;
  IF (v_result->>'currency') IS DISTINCT FROM 'EUR' THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account [currency]: erwartet EUR, got %', v_result->>'currency';
  END IF;
  RAISE NOTICE 'PASS fn_reconcile_account [kein Diff, kein TX, currency=EUR]';

  -- Assert: last_reconciled_balance + last_reconciled_at gesetzt
  SELECT last_reconciled_balance, last_reconciled_at
  INTO v_got_last, v_got_ts
  FROM finance.accounts WHERE id = v_acct_id;
  IF v_got_last IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account [last_reconciled_balance]: erwartet 1000, got %', v_got_last;
  END IF;
  RAISE NOTICE 'PASS fn_reconcile_account [last_reconciled_balance=%]', v_got_last;

  -- TEST 2: Abgleich mit positivem Drift (+20)
  SELECT finance.fn_reconcile_account(jsonb_build_object(
    'account_id',         v_acct_id,
    'confirmed_balance',  1020,
    'reconciliation_date', CURRENT_DATE::text,
    'notes',              'Zinsgutschrift vergessen'
  )) INTO v_result;

  IF (v_result->>'difference')::numeric IS DISTINCT FROM 20 THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account [+drift]: erwartet 20, got %', v_result->>'difference';
  END IF;
  v_tx_id := (v_result->>'reconciliation_tx_id')::int;
  IF v_tx_id IS NULL THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account [+drift TX]: TX-ID erwartet, aber NULL';
  END IF;
  RAISE NOTICE 'PASS fn_reconcile_account [+drift: TX angelegt, id=%]', v_tx_id;

  -- Assert: Balance nach Korrekturbuchung = 1020
  SELECT finance.fn_get_balance(v_acct_id) INTO v_got_bal;
  IF v_got_bal IS DISTINCT FROM 1020 THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account [+drift Balance]: erwartet 1020, got %', v_got_bal;
  END IF;
  RAISE NOTICE 'PASS fn_reconcile_account [+drift Balance=%]', v_got_bal;

  -- Assert: Korrektur-TX hat category='reconciliation'
  IF NOT EXISTS (
    SELECT 1 FROM finance.transactions
    WHERE id = v_tx_id AND category = 'reconciliation' AND amount = 20
  ) THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account: Korrektur-TX category/amount falsch';
  END IF;
  RAISE NOTICE 'PASS fn_reconcile_account [Korrektur-TX category korrekt]';

  -- TEST 3: Negativer Drift (-50): Balance ist 1020, confirmed = 970
  SELECT finance.fn_reconcile_account(jsonb_build_object(
    'account_id',         v_acct_id,
    'confirmed_balance',  970,
    'reconciliation_date', CURRENT_DATE::text,
    'notes',              'Buchungsfehler'
  )) INTO v_result;

  IF (v_result->>'difference')::numeric IS DISTINCT FROM -50 THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account [-drift]: erwartet -50, got %', v_result->>'difference';
  END IF;
  SELECT finance.fn_get_balance(v_acct_id) INTO v_got_bal;
  IF v_got_bal IS DISTINCT FROM 970 THEN
    RAISE EXCEPTION 'FAIL fn_reconcile_account [-drift Balance]: erwartet 970, got %', v_got_bal;
  END IF;
  RAISE NOTICE 'PASS fn_reconcile_account [-drift: Balance=%]', v_got_bal;

  -- TEST 4-9: Abgleich zum Stichtag. Beispiel: 1000 bis D-10, +300 am D-3; der Nutzer
  -- sagt "am D-5 waren es 1000" -> Differenz 0 (nicht Vergleich mit dem heutigen Saldo 1300 -> Korrektur -300).
  DECLARE v_a INT; v_b INT; BEGIN
    SELECT (finance.fn_create_account('{"name":"__test_rca_asof__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_a;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category)
    VALUES (v_a, 1000, CURRENT_DATE - 10, 'other'), (v_a, 300, CURRENT_DATE - 3, 'other');
    IF finance.fn_get_balance_as_of(v_a, CURRENT_DATE - 5) IS DISTINCT FROM 1000.00
       OR finance.fn_get_balance_as_of(v_a, CURRENT_DATE - 3) IS DISTINCT FROM 1300.00 THEN
      RAISE EXCEPTION 'FAIL get_balance_as_of: D-5=% D-3=%', finance.fn_get_balance_as_of(v_a, CURRENT_DATE - 5),
        finance.fn_get_balance_as_of(v_a, CURRENT_DATE - 3); END IF;

    -- Vorschau (Batch) = Buchung: beide vergleichen mit dem Saldo zum Stichtag
    SELECT finance.fn_reconcile_accounts_preview(jsonb_build_object('accounts', jsonb_build_array(jsonb_build_object(
      'account_name','__test_rca_asof__','confirmed_balance','1000','reconciliation_date',(CURRENT_DATE - 5)::text)))) INTO v_result;
    IF (v_result->'rows'->0->>'diff')::numeric IS DISTINCT FROM 0 OR (v_result->'rows'->0->>'db_balance')::numeric IS DISTINCT FROM 1000 THEN
      RAISE EXCEPTION 'FAIL reconcile [Vorschau Stichtag]: erwartet db_balance 1000 / diff 0, got %', v_result; END IF;
    SELECT finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 1000,
      'reconciliation_date', (CURRENT_DATE - 5)::text)) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR (v_result->>'difference')::numeric IS DISTINCT FROM 0
       OR v_result->>'reconciliation_tx_id' IS NOT NULL OR (v_result->>'balance_after')::numeric IS DISTINCT FROM 1300 THEN
      RAISE EXCEPTION 'FAIL reconcile [Stichtag]: erwartet ok/diff 0/kein TX/balance_after 1300, got %', v_result; END IF;
    RAISE NOTICE 'PASS reconcile [Stichtag D-5: Saldo damals 1000 -> keine Korrektur; Vorschau = Buchung]';

    -- Stichtag vor dem letzten Abgleich -> ok:false (verschoebe einen schon bestaetigten Saldo); Zukunft -> ok:false
    SELECT finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 900,
      'reconciliation_date', (CURRENT_DATE - 8)::text)) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL reconcile [vor letztem Abgleich]: erwartet ok=false, got %', v_result; END IF;
    SELECT finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 900,
      'reconciliation_date', (CURRENT_DATE + 1)::text)) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL reconcile [Zukunft]: erwartet ok=false, got %', v_result; END IF;
    IF finance.fn_get_balance(v_a) IS DISTINCT FROM 1300.00 THEN
      RAISE EXCEPTION 'FAIL reconcile [Guards ohne Write]: Saldo %', finance.fn_get_balance(v_a); END IF;
    RAISE NOTICE 'PASS reconcile [Stichtag vor letztem Abgleich / in der Zukunft -> ok:false, kein Write]';

    -- Rundung: bestaetigter Saldo 1300.005 -> 1300.01 (Differenz 0.01, gespeichert 1300.01); fehlendes Datum -> heute
    SELECT finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 1300.005)) INTO v_result;
    IF (v_result->>'difference')::numeric IS DISTINCT FROM 0.01
       OR (SELECT last_reconciled_balance FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM 1300.01
       OR (SELECT last_reconciled_at FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM CURRENT_DATE THEN
      RAISE EXCEPTION 'FAIL reconcile [Rundung/Datum]: %', v_result; END IF;
    RAISE NOTICE 'PASS reconcile [1300.005 -> 1300.01, ohne Datum = heute]';

    -- <=-Grenze: Buchung am Stichtag zaehlt mit
    SELECT (finance.fn_create_account('{"name":"__test_rca_edge__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_b;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category)
    VALUES (v_b, 1000, CURRENT_DATE - 10, 'other'), (v_b, 200, CURRENT_DATE - 5, 'other');
    SELECT finance.fn_reconcile_account(jsonb_build_object('account_id', v_b, 'confirmed_balance', 1200,
      'reconciliation_date', (CURRENT_DATE - 5)::text)) INTO v_result;
    IF (v_result->>'difference')::numeric IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'FAIL reconcile [<=-Grenze]: erwartet diff 0, got %', v_result; END IF;
    RAISE NOTICE 'PASS reconcile [Buchung am Stichtag zaehlt mit]';

    -- Doppeltes Konto im Batch -> ok:false in Vorschau und Buchung (sonst wiche die Vorschau von der Buchung ab)
    SELECT finance.fn_reconcile_accounts_preview(jsonb_build_object('accounts', jsonb_build_array(
      jsonb_build_object('account_name','__test_rca_edge__','confirmed_balance','1200'),
      jsonb_build_object('account_name','__test_rca_edge__','confirmed_balance','1250')))) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL reconcile [Batch doppelt Vorschau]: %', v_result; END IF;
    SELECT finance.fn_reconcile_accounts(jsonb_build_object('accounts', jsonb_build_array(
      jsonb_build_object('account_name','__test_rca_edge__','confirmed_balance','1200'),
      jsonb_build_object('account_name','__test_rca_edge__','confirmed_balance','1250')))) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR finance.fn_get_balance(v_b) IS DISTINCT FROM 1200.00 THEN
      RAISE EXCEPTION 'FAIL reconcile [Batch doppelt Buchung]: % Saldo %', v_result, finance.fn_get_balance(v_b); END IF;
    RAISE NOTICE 'PASS reconcile [doppeltes Konto im Batch -> ok:false in Vorschau und Buchung]';
  END;

END $$;

-- fehlender / leerer bestaetigter Saldo -> {ok:false} vor jedem Write (sonst stuende NULL als Abgleichsstand).
DO $$
DECLARE v_res JSONB; v_a INT; v_case JSONB;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__test_rca_nobal__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_a;
  FOREACH v_case IN ARRAY ARRAY[jsonb_build_object('account_id', v_a),
                                jsonb_build_object('account_id', v_a, 'confirmed_balance', ''),
                                jsonb_build_object('account_id', v_a, 'confirmed_balance', NULL)] LOOP
    v_res := finance.fn_reconcile_account(v_case);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' IS NULL THEN
      RAISE EXCEPTION 'FAIL reconcile [ohne Saldo %]: erwartet ok=false mit Grund, got %', v_case, v_res; END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM finance.accounts WHERE id = v_a AND last_reconciled_at IS NOT NULL) THEN
    RAISE EXCEPTION 'FAIL reconcile [ohne Saldo]: Abgleichsstand trotzdem gestempelt'; END IF;
  RAISE NOTICE 'PASS reconcile [fehlender/leerer Saldo -> ok:false, nichts gestempelt]';
END $$;

-- Abgleich-Zeile (finance.reconciliations): reconciliation_id zeigt auf die Zeile mit Stand davor, Skips und Korrektur;
-- ohne Differenz eine Zeile ohne Buchung. Ruecknahme-Faelle: test_reconcile_undo.sql.
DO $$
DECLARE v_a INT; v_r1 JSONB; v_r2 JSONB; v_row finance.reconciliations%ROWTYPE;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_rca_row__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 250, core.fn_today() - 9, 'other');
  v_r1 := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 240, 'reconciliation_date', (core.fn_today() - 5)::text));
  SELECT * INTO v_row FROM finance.reconciliations WHERE id = (v_r1->>'reconciliation_id')::int;
  IF v_row.id IS NULL OR v_row.reconciliation_tx_id IS DISTINCT FROM (v_r1->>'reconciliation_tx_id')::int
     OR v_row.confirmed_balance IS DISTINCT FROM 240.00 OR v_row.prev_last_reconciled_at IS NOT NULL
     OR v_row.prev_last_reconciled_balance IS NOT NULL OR NOT v_row.prev_known THEN
    RAISE EXCEPTION 'FAIL reconcile [Abgleich-Zeile 1]: % / %', to_jsonb(v_row), v_r1; END IF;
  v_r2 := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 240));
  SELECT * INTO v_row FROM finance.reconciliations WHERE id = (v_r2->>'reconciliation_id')::int;
  IF v_row.id IS NULL OR v_row.id <= (v_r1->>'reconciliation_id')::int OR v_row.reconciliation_tx_id IS NOT NULL
     OR v_row.prev_last_reconciled_at IS DISTINCT FROM core.fn_today() - 5 OR v_row.prev_last_reconciled_balance IS DISTINCT FROM 240.00 THEN
    RAISE EXCEPTION 'FAIL reconcile [Abgleich-Zeile 2]: % / %', to_jsonb(v_row), v_r2; END IF;
  RAISE NOTICE 'PASS reconcile [reconciliation_id: Zeile mit Stand davor und Korrektur]';
END $$;

-- Herkunft (Schluessel user_message = aktuelle Nachricht): Betrag und Stichtag muessen darin stehen, sonst Rueckfrage vor
-- jeder Zeile; die Abgleich-Zeile ohne Auszug traegt value_origin message. Ohne den Schluessel wie bisher (interne Aufrufer).
DO $$
DECLARE v_a INT; v_r JSONB; v_n INT; v_row finance.reconciliations%ROWTYPE;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_rca_origin__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 1200, core.fn_today() - 9, 'other');

  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 1250,
           'user_message', 'Gleich jetzt bitte das Konto ab.'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'balance_not_stated'
     OR v_r->>'ask' IS DISTINCT FROM 'balance_in_digits' THEN
    RAISE EXCEPTION 'FAIL reconcile origin [Betrag nicht in der Nachricht]: %', v_r; END IF;
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 2000,
           'user_message', 'Es sind zweitausend Euro.'));
  IF v_r->>'code' IS DISTINCT FROM 'balance_not_stated' OR v_r->>'ask' IS DISTINCT FROM 'balance_in_digits' THEN
    RAISE EXCEPTION 'FAIL reconcile origin [Stand nur in Worten]: %', v_r; END IF;
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 1250,
           'reconciliation_date', (core.fn_today() - 10)::text, 'user_message', 'Es sind 1.250 Euro.'));
  IF v_r->>'code' IS DISTINCT FROM 'date_not_stated' THEN
    RAISE EXCEPTION 'FAIL reconcile origin [Stichtag nicht in der Nachricht]: %', v_r; END IF;
  SELECT count(*) INTO v_n FROM finance.reconciliations WHERE account_id = v_a;
  IF v_n <> 0 OR (SELECT last_reconciled_at FROM finance.accounts WHERE id = v_a) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL reconcile origin [Ablehnung hat geschrieben]: % Zeilen', v_n; END IF;

  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 1250,
           'reconciliation_date', (core.fn_today() - 1)::text, 'user_message', 'Gestern waren es 1.250 Euro.'));
  SELECT * INTO v_row FROM finance.reconciliations WHERE id = (v_r->>'reconciliation_id')::int;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_row.value_origin IS DISTINCT FROM 'message'
     OR v_row.confirmed_balance IS DISTINCT FROM 1250.00 OR v_row.reconciled_at IS DISTINCT FROM core.fn_today() - 1 THEN
    RAISE EXCEPTION 'FAIL reconcile origin [genannt -> value_origin message]: % / %', to_jsonb(v_row), v_r; END IF;

  -- ohne user_message (interner Aufrufer): keine Pruefung, value_origin bleibt NULL
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 1260));
  SELECT * INTO v_row FROM finance.reconciliations WHERE id = (v_r->>'reconciliation_id')::int;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_row.value_origin IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL reconcile origin [ohne user_message wie bisher]: % / %', to_jsonb(v_row), v_r; END IF;
  RAISE NOTICE 'PASS reconcile origin [nicht genannt -> Rueckfrage, genannt -> message, intern unveraendert]';
END $$;

-- Angebot an das Konto (gedruckter Stand aus einem Dokument, fn_offer_user_value mit account_id): der Abgleich nimmt
-- es ohne Stand in der Nachricht, nur bei genau gleichem Betrag und Tag; ohne Tag gilt der des Angebots; verbraucht.
DO $$
DECLARE v_a INT; v_b INT; v_r JSONB; v_n INT; v_row finance.reconciliations%ROWTYPE;
        v_msg TEXT := 'Ja, gleich das Verrechnungskonto mit dem Stand aus der Uebersicht ab.';
        v_doc_origin TEXT := 'file';   -- Herkunft eines gedruckten Stands aus einer mitgeschickten Datei (Karte: laut Datei)
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_rca_offer__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__test_rca_offer_b__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 800, core.fn_today() - 20, 'other');
  PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', 'test_rca_offer', 'account_id', v_a,
            'amount', 812.40, 'balance_date', (core.fn_today() - 5)::text, 'origin', v_doc_origin));

  -- anderer Betrag, anderer Tag, anderes Konto, anderer Chat: das Angebot passt nicht -> Rueckfrage wie ohne Angebot
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 812.41, 'chat_id', 'test_rca_offer',
           'reconciliation_date', (core.fn_today() - 5)::text, 'user_message', v_msg));
  IF v_r->>'code' IS DISTINCT FROM 'balance_not_stated' THEN RAISE EXCEPTION 'FAIL reconcile offer [anderer Betrag]: %', v_r; END IF;
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 812.40, 'chat_id', 'test_rca_offer',
           'reconciliation_date', (core.fn_today() - 4)::text, 'user_message', v_msg));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL reconcile offer [anderer Tag]: %', v_r; END IF;
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_b, 'confirmed_balance', 812.40, 'chat_id', 'test_rca_offer',
           'user_message', v_msg));
  IF v_r->>'code' IS DISTINCT FROM 'balance_not_stated' THEN RAISE EXCEPTION 'FAIL reconcile offer [anderes Konto]: %', v_r; END IF;
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 812.40, 'chat_id', 'test_rca_other',
           'user_message', v_msg));
  IF v_r->>'code' IS DISTINCT FROM 'balance_not_stated' THEN RAISE EXCEPTION 'FAIL reconcile offer [anderer Chat]: %', v_r; END IF;
  SELECT count(*) INTO v_n FROM finance.reconciliations WHERE account_id IN (v_a, v_b);
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL reconcile offer [Ablehnung hat geschrieben]: %', v_n; END IF;

  -- der Probelauf vor der Karte (core.fn_dry_run) nimmt das Angebot, verbraucht es aber nicht
  v_r := core.fn_dry_run('finance.fn_reconcile_account(jsonb)'::regprocedure, jsonb_build_object('account_id', v_a,
           'confirmed_balance', 812.40, 'chat_id', 'test_rca_offer', 'user_message', v_msg));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true
     OR NOT EXISTS (SELECT 1 FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = 'test_rca_offer') THEN
    RAISE EXCEPTION 'FAIL reconcile offer [Probelauf nimmt es, verbraucht nichts]: %', v_r; END IF;

  -- genau gleicher Betrag, ohne Tag: Tag des Angebots, Herkunft statement, Angebot verbraucht
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 812.4, 'chat_id', 'test_rca_offer',
           'user_message', v_msg));
  SELECT * INTO v_row FROM finance.reconciliations WHERE id = (v_r->>'reconciliation_id')::int;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_row.value_origin IS DISTINCT FROM v_doc_origin
     OR v_row.confirmed_balance IS DISTINCT FROM 812.40 OR v_row.reconciled_at IS DISTINCT FROM core.fn_today() - 5
     OR (v_r->>'difference')::numeric IS DISTINCT FROM 12.40 THEN
    RAISE EXCEPTION 'FAIL reconcile offer [gleich -> Herkunft des Angebots, Tag des Angebots]: % / %', to_jsonb(v_row), v_r; END IF;
  SELECT count(*) INTO v_n FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = 'test_rca_offer';
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL reconcile offer [nicht verbraucht]: %', v_n; END IF;
  -- einmal einloesbar: ein zweiter Abgleich mit demselben Betrag ohne Stand im Text fragt nach
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 812.40, 'chat_id', 'test_rca_offer',
           'user_message', v_msg));
  IF v_r->>'code' IS DISTINCT FROM 'balance_not_stated' THEN RAISE EXCEPTION 'FAIL reconcile offer [zweites Einloesen]: %', v_r; END IF;

  -- die Nachricht geht vor: derselbe Betrag heute genannt -> Herkunft message, Tag heute, das Angebot bleibt liegen
  PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', 'test_rca_offer', 'account_id', v_a,
            'amount', 900, 'balance_date', (core.fn_today() - 3)::text, 'origin', v_doc_origin));
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 900, 'chat_id', 'test_rca_offer',
           'user_message', 'Das Konto hat 900 Euro.'));
  SELECT * INTO v_row FROM finance.reconciliations WHERE id = (v_r->>'reconciliation_id')::int;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_row.value_origin IS DISTINCT FROM 'message'
     OR v_row.reconciled_at IS DISTINCT FROM core.fn_today()
     OR NOT EXISTS (SELECT 1 FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = 'test_rca_offer') THEN
    RAISE EXCEPTION 'FAIL reconcile offer [Nachricht vor Angebot]: % / %', to_jsonb(v_row), v_r; END IF;
  RAISE NOTICE 'PASS reconcile offer [Konto-Bindung, genau gleich, Tag des Angebots, Probelauf, verbraucht, Nachricht zuerst]';
END $$;

-- CHECK: value_origin nur ohne Auszug
DO $$
DECLARE v_a INT; v_bs INT;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_rca_vochk__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
    line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_a, core.fn_today() - 30, core.fn_today() - 1, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_bs;
  BEGIN
    INSERT INTO finance.reconciliations (account_id, reconciled_at, confirmed_balance, bank_statement_id, value_origin)
    VALUES (v_a, core.fn_today() - 1, 0, v_bs, 'message');
    RAISE EXCEPTION 'FAIL reconciliations value_origin_chk [Auszug und value_origin zugleich angenommen]';
  EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'PASS reconciliations value_origin_chk [Auszug schliesst value_origin aus]';
  END;
  -- Stand aus einem Dokument-Angebot: statement und file ohne Auszug erlaubt, mit Auszug nicht
  INSERT INTO finance.reconciliations (account_id, reconciled_at, confirmed_balance, value_origin)
  VALUES (v_a, core.fn_today() - 2, 0, 'statement'), (v_a, core.fn_today() - 1, 0, 'file');
  BEGIN
    INSERT INTO finance.reconciliations (account_id, reconciled_at, confirmed_balance, bank_statement_id, value_origin)
    VALUES (v_a, core.fn_today() - 1, 0, v_bs, 'statement');
    RAISE EXCEPTION 'FAIL reconciliations value_origin_chk [statement mit Auszug angenommen]';
  EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'PASS reconciliations value_origin_chk [statement/file nur ohne Auszug]';
  END;
END $$;

-- Angebot zwischen Lesen und Buchen ersetzt -> keine Buchung des alten Werts. Ein neueres Dokument ersetzt das Angebot
-- derselben Bindung (ON CONFLICT ... DO UPDATE: gleiche id, anderer Stand). In einer Test-TX nicht natuerlich
-- erreichbar -> fn_stated_or_offered wird in dieser TX (ROLLBACK stellt sie wieder her) auf das gelesene alte Angebot
-- festgelegt; die Zeile traegt da schon den neuen Stand. Erwartet: kein Abgleich, Rueckfrage, das neue Angebot bleibt.
CREATE OR REPLACE FUNCTION finance.fn_stated_or_offered(p jsonb, p_amount numeric, p_date date, p_binding jsonb, p_what text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN
    RETURN jsonb_build_object('ok', true, 'value_origin', 'file', 'balance_date', core.fn_today() - 6,
        'offer_id', (SELECT id FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = 'test_rca_race'),
        'offer_amount', 500, 'offer_date', (core.fn_today() - 6)::text);
END $f$;

DO $$
DECLARE v_a INT; v_r JSONB;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_rca_race__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', 'test_rca_race', 'account_id', v_a,
            'amount', 640, 'balance_date', (core.fn_today() - 1)::text, 'origin', 'file'));
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 500, 'chat_id', 'test_rca_race',
           'user_message', 'Gleich abgleichen.'));
  IF v_r->>'code' IS DISTINCT FROM 'balance_not_stated' THEN RAISE EXCEPTION 'FAIL reconcile race [alter Wert gebucht]: %', v_r; END IF;
  IF EXISTS (SELECT 1 FROM finance.reconciliations WHERE account_id = v_a)
     OR (SELECT last_reconciled_at FROM finance.accounts WHERE id = v_a) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL reconcile race [geschrieben]'; END IF;
  IF NOT EXISTS (SELECT 1 FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = 'test_rca_race'
                   AND (payload->>'amount')::numeric = 640) THEN
    RAISE EXCEPTION 'FAIL reconcile race [neues Angebot verbraucht]'; END IF;
  RAISE NOTICE 'PASS reconcile race [ersetztes Angebot -> keine Buchung des alten Werts, Rueckfrage]';
END $$;

ROLLBACK;
