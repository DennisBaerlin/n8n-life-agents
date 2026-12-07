-- tests/db/finance/test_fn_recurring_label.sql
-- Zahlungs-Zeilen mit Besitzer (Kredit, Versicherung, Vorsorge, Sparziel, Sparplan) und Gebuehren-Zeilen tragen keinen
-- festen Namen: name NULL, die Anzeige baut ihn aus Art + Bezugsname (finance.fn_recurring_label_source,
-- finance.fn_recurring_label). Der Constraint-Trigger finance_recurring_label_guard setzt das am Commit durch:
-- namenlose Kette ohne Bezugs-Quelle -> Fehler (S9); neuer oder geaenderter Name an einer Besitzer-Kette -> Fehler,
-- nur ein geerbter Altname bleibt erlaubt (S11).
-- db_test faehrt jede Datei in BEGIN ... ROLLBACK, ein verzoegerter Trigger feuerte dort nie: jeder Sperr-Fall prueft in
-- einem Unterblock mit SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE (feuert die offenen Ereignisse sofort).
BEGIN;

DO $$
DECLARE
  v_res   jsonb;
  v_giro  int;
  v_pot   int;
  v_settle int;
  v_depot int;
  v_loan  int;
  v_rp_loan int;
  v_rp    int;
  v_new   int;
  v_free  int;
  v_fee_acct int;
  v_fee_rp int;
  v_src   jsonb;
  v_lbl   jsonb;
  r       record;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__zrl_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_pot  := (finance.fn_create_account('{"name":"__zrl_topf__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_settle := (finance.fn_create_account('{"name":"__zrl_verr__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name', '__zrl_wertpapiere__', 'account_type', 'stocks_depot',
      'currency', 'EUR', 'settlement_id', v_settle))->>'account_id')::int;

  -- 1 Erzeuger: je Besitzer-Art eine namenlose Zeile, Art und Bezugsname kommen aus dem Besitzer.
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__zrl_kuechenkredit__', 'lender', 'Buchenbank',
      'original_amount', 9000, 'disbursement_date', '2026-01-01', 'interest_rate', 2.5, 'monthly_annuity', 310,
      'schedule_day_of_month', 3, 'first_payment_date', '2026-02-03', 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Kredit: %', v_res; END IF;
  v_loan := (v_res->>'loan_id')::int;
  v_rp_loan := (v_res->>'recurring_payment_id')::int;

  v_res := finance.fn_create_insurance(jsonb_build_object('name', '__zrl_glasbruch__', 'insurance_company', 'Wiesenversicherung',
      'premium_amount', 7, 'schedule_unit', 'month', 'first_payment_date', '2026-03-01', 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Versicherung: %', v_res; END IF;
  v_res := finance.fn_create_pension(jsonb_build_object('name', '__zrl_rente__', 'pension_type', 'private',
      'contribution_amount', 40, 'debit_account_id', v_giro, 'first_payment_date', '2026-03-05'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Vorsorge: %', v_res; END IF;
  v_res := finance.fn_create_savings_goal(jsonb_build_object('name', '__zrl_fahrrad__', 'target_amount', 1800,
      'monthly_savings_rate', 60, 'account_id', v_giro, 'reserve_account_id', v_pot, 'schedule_day_of_month', 1,
      'first_payment_date', '2027-01-01'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Sparziel: %', v_res; END IF;
  v_res := finance.fn_create_savings_plan(jsonb_build_object('name', '__zrl_weltfonds__', 'depot_name', '__zrl_wertpapiere__',
      'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'security_name', 'Erdball Index', 'amount', 25, 'schedule_interval', 1,
      'schedule_unit', 'month', 'schedule_day_of_month', 2, 'first_payment_date', '2026-07-02'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Sparplan: %', v_res; END IF;
  v_res := finance.fn_create_account(jsonb_build_object('name', '__zrl_gebuehrkonto__', 'account_type', 'cash',
      'currency', 'EUR', 'fee_amount', '3,10', 'fee_unit', 'month', 'fee_day_of_month', '1'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Gebuehr Konto: %', v_res; END IF;
  v_fee_acct := (v_res->>'account_id')::int;
  v_fee_rp := (v_res->>'fee_recurring_payment_id')::int;
  v_res := finance.fn_create_account(jsonb_build_object('name', '__zrl_depot2__', 'account_type', 'stocks_depot',
      'currency', 'EUR', 'settlement_id', v_settle, 'fee_amount', 2, 'fee_unit', 'month', 'fee_day_of_month', '1'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Gebuehr Depot: %', v_res; END IF;

  FOR r IN
    SELECT 'loan' AS art, '__zrl_kuechenkredit__' AS bezug, l.recurring_payment_id AS rp FROM finance.loans l WHERE l.name = '__zrl_kuechenkredit__'
    UNION ALL SELECT 'insurance', '__zrl_glasbruch__', i.recurring_payment_id FROM finance.insurances i WHERE i.name = '__zrl_glasbruch__'
    UNION ALL SELECT 'pension', '__zrl_rente__', p.recurring_payment_id FROM finance.pension p WHERE p.name = '__zrl_rente__'
    UNION ALL SELECT 'savings_goal', '__zrl_fahrrad__', g.recurring_payment_id FROM finance.savings_goals g WHERE g.name = '__zrl_fahrrad__'
    UNION ALL SELECT 'savings_plan', '__zrl_weltfonds__', s.recurring_payment_id FROM finance.savings_plans s WHERE s.name = '__zrl_weltfonds__'
    UNION ALL SELECT 'account_fee', '__zrl_gebuehrkonto__', a.fee_recurring_payment_id FROM finance.accounts a WHERE a.name = '__zrl_gebuehrkonto__'
    UNION ALL SELECT 'depot_fee', '__zrl_depot2__', a.fee_recurring_payment_id FROM finance.accounts a WHERE a.name = '__zrl_depot2__'
  LOOP
    IF r.rp IS NULL THEN RAISE EXCEPTION 'FAIL recurring_label [1 %]: keine Zahlungs-Zeile angelegt', r.art; END IF;
    IF (SELECT name FROM finance.recurring_payments WHERE id = r.rp) IS NOT NULL THEN
      RAISE EXCEPTION 'FAIL recurring_label [1 %]: Name gespeichert statt NULL: %', r.art,
        (SELECT name FROM finance.recurring_payments WHERE id = r.rp);
    END IF;
    v_src := finance.fn_recurring_label_source(r.rp);
    IF v_src->>'art' IS DISTINCT FROM r.art OR v_src->>'name' IS DISTINCT FROM r.bezug THEN
      RAISE EXCEPTION 'FAIL recurring_label [1 % Quelle]: erwartet %/%, got %', r.art, r.art, r.bezug, v_src;
    END IF;
    -- 2 Anzeige: tpl mit vollem Key je Art und dem Bezugsnamen als Parameter; ein Konto nur mit Zeichen (label).
    v_lbl := finance.fn_recurring_label(r.rp);
    IF v_lbl->>'kind' IS DISTINCT FROM 'tpl' OR v_lbl->>'value' IS DISTINCT FROM 'finance.recurring_name.' || r.art
       OR v_lbl->'params'->>'name' IS DISTINCT FROM
          (CASE WHEN r.art IN ('account_fee', 'depot_fee')
                THEN (SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) FROM finance.accounts a WHERE a.name = r.bezug)
                ELSE r.bezug END)
       OR (r.art IN ('account_fee', 'depot_fee') AND v_lbl->'params'->>'name' = r.bezug) THEN
      RAISE EXCEPTION 'FAIL recurring_label [2 % Anzeige]: %', r.art, v_lbl;
    END IF;
  END LOOP;
  SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
  SET CONSTRAINTS finance.finance_recurring_label_guard DEFERRED;
  RAISE NOTICE 'PASS recurring_label [1-2 sieben Arten namenlos, Quelle und Anzeige aus dem Besitzer, Erzeuger-Reihenfolge laeuft durch]';

  -- 2b Freistehende Zahlung: Nutzer-Name woertlich als Text.
  v_free := finance.fn_add_recurring_payment(v_giro, -15, 'Pacht Stellplatz', 1::smallint, 'month'::finance.schedule_unit,
      4::smallint, '2026-02-04'::date, NULL, NULL, NULL, NULL);
  v_lbl := finance.fn_recurring_label(v_free);
  IF v_lbl IS DISTINCT FROM jsonb_build_object('kind', 'text', 'value', 'Pacht Stellplatz') THEN
    RAISE EXCEPTION 'FAIL recurring_label [2b freistehend]: %', v_lbl; END IF;
  IF finance.fn_recurring_label_source(v_free) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL recurring_label [2b freistehend ohne Quelle]: %', finance.fn_recurring_label_source(v_free); END IF;
  RAISE NOTICE 'PASS recurring_label [2b freistehende Zahlung zeigt den Nutzer-Namen]';

  -- 3 Besitzer umbenannt: jedes Kettenglied zeigt den neuen Namen, ohne dass recurring_payments geschrieben wird.
  v_new := (finance.fn_split_recurring_payment(v_rp_loan, '2026-06-03'::date, -320, NULL, NULL, NULL, NULL, NULL, NULL)
            ->>'recurring_payment_id')::int;
  UPDATE finance.loans SET name = '__zrl_kueche_neu__' WHERE id = v_loan;
  IF (SELECT count(*) FROM finance.recurring_payments WHERE id IN (v_rp_loan, v_new) AND name IS NULL) <> 2 THEN
    RAISE EXCEPTION 'FAIL recurring_label [3]: Kettenglieder tragen einen Namen'; END IF;
  IF finance.fn_recurring_label(v_rp_loan)->'params'->>'name' IS DISTINCT FROM '__zrl_kueche_neu__'
     OR finance.fn_recurring_label(v_new)->'params'->>'name' IS DISTINCT FROM '__zrl_kueche_neu__' THEN
    RAISE EXCEPTION 'FAIL recurring_label [3]: alt % / neu %', finance.fn_recurring_label(v_rp_loan), finance.fn_recurring_label(v_new);
  END IF;
  SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
  SET CONSTRAINTS finance.finance_recurring_label_guard DEFERRED;
  RAISE NOTICE 'PASS recurring_label [3 Umbenennung wirkt auf alle Glieder ohne Schreibvorgang, Split repointet]';

  -- 4 S9: namenlose Zahlung ohne Besitzer oder Gebuehren-Konto -> Fehler am Commit.
  BEGIN
    PERFORM finance.fn_add_recurring_payment(v_giro, -9, NULL, 1::smallint, 'month'::finance.schedule_unit,
        6::smallint, '2026-02-06'::date, NULL, NULL, NULL, NULL);
    SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
    RAISE EXCEPTION 'FAIL recurring_label [4 S9]: namenlose freistehende Zahlung angenommen';
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM NOT LIKE 'recurring_label_no_source%' THEN RAISE; END IF;
  END;
  -- 4b Besitzer geloescht, Kette bleibt namenlos stehen -> Fehler.
  BEGIN
    DELETE FROM finance.insurances WHERE name = '__zrl_glasbruch__';
    SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
    RAISE EXCEPTION 'FAIL recurring_label [4b S9]: Besitzer weg, namenlose Kette angenommen';
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM NOT LIKE 'recurring_label_no_source%' THEN RAISE; END IF;
  END;
  -- 4c Gebuehren-Verweis entfernt -> Fehler.
  BEGIN
    UPDATE finance.accounts SET fee_recurring_payment_id = NULL WHERE id = v_fee_acct;
    SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
    RAISE EXCEPTION 'FAIL recurring_label [4c S9]: Gebuehren-Verweis weg, namenlose Kette angenommen';
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM NOT LIKE 'recurring_label_no_source%' THEN RAISE; END IF;
  END;
  RAISE NOTICE 'PASS recurring_label [4 S9: namenlos ohne Quelle, Besitzer geloescht, Gebuehren-Verweis entfernt -> abgelehnt]';

  -- 5 S11: Name an einer Besitzer-Kette.
  BEGIN
    UPDATE finance.recurring_payments SET name = 'Kreditrate Kueche' WHERE id = v_new;
    SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
    RAISE EXCEPTION 'FAIL recurring_label [5a S11]: Name an Besitzer-Kette angenommen';
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM NOT LIKE 'recurring_label_owner_named%' THEN RAISE; END IF;
  END;
  -- 5b neue Kette mit Namen, danach mit einem Besitzer verknuepft (fremde Kette).
  BEGIN
    UPDATE finance.loans SET recurring_payment_id = v_free WHERE id = v_loan;
    SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
    RAISE EXCEPTION 'FAIL recurring_label [5b S11]: Besitzer uebernimmt fremde Kette mit Namen';
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM NOT LIKE 'recurring_label_owner_named%' THEN RAISE; END IF;
  END;
  RAISE NOTICE 'PASS recurring_label [5 S11: Name an Besitzer-Kette und Uebernahme einer benannten Kette -> abgelehnt]';

  -- 6 Geerbter Altname (Rueckfuellung liess einen abweichenden Namen stehen): bleibt, wandert beim Split mit, darf NULL
  -- werden, aber nie zu einem anderen Text. Der Altname entsteht hier ohne Trigger, wie bei einem Restore.
  SET LOCAL session_replication_role = replica;
  UPDATE finance.recurring_payments SET name = 'Abtrag Kuechenzeile' WHERE id = v_new;
  SET LOCAL session_replication_role = origin;
  v_rp := (finance.fn_split_recurring_payment(v_new, '2026-09-03'::date, -330, NULL, NULL, NULL, NULL, NULL, NULL)
           ->>'recurring_payment_id')::int;
  IF (SELECT name FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM 'Abtrag Kuechenzeile' THEN
    RAISE EXCEPTION 'FAIL recurring_label [6a]: Split vererbt den Altnamen nicht'; END IF;
  IF finance.fn_recurring_label(v_rp) IS DISTINCT FROM jsonb_build_object('kind', 'text', 'value', 'Abtrag Kuechenzeile') THEN
    RAISE EXCEPTION 'FAIL recurring_label [6a Anzeige Altname]: %', finance.fn_recurring_label(v_rp); END IF;
  SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
  SET CONSTRAINTS finance.finance_recurring_label_guard DEFERRED;
  BEGIN
    UPDATE finance.recurring_payments SET name = 'Abtrag Kueche anders' WHERE id = v_rp;
    SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
    RAISE EXCEPTION 'FAIL recurring_label [6b]: Altname in anderen Text geaendert';
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM NOT LIKE 'recurring_label_owner_named%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM finance.fn_split_recurring_payment(v_rp, '2026-12-03'::date, NULL, NULL, NULL, NULL, 'Kreditrate Kueche', NULL, NULL);
    SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
    RAISE EXCEPTION 'FAIL recurring_label [6c]: Split mit neuem Namen an Besitzer-Kette angenommen';
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM NOT LIKE 'recurring_label_owner_named%' THEN RAISE; END IF;
  END;
  UPDATE finance.recurring_payments SET name = NULL WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp));
  SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
  SET CONSTRAINTS finance.finance_recurring_label_guard DEFERRED;
  RAISE NOTICE 'PASS recurring_label [6 Altname: Split erbt, Anzeige woertlich, anderer Text abgelehnt, NULL angenommen]';

  -- 7 Freie Namen: freistehende Zahlung und Gebuehren-Kette duerfen denselben Text tragen; Split einer namenlosen
  -- Gebuehren-Kette behaelt ihre Quelle (Repoint des Konto-Verweises).
  v_res := finance.fn_split_recurring_payment(v_fee_rp,
      (SELECT valid_from + 40 FROM finance.recurring_payments WHERE id = v_fee_rp), -3.5, NULL, NULL, NULL, NULL, NULL, NULL);
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Split Gebuehr: %', v_res; END IF;
  v_new := (v_res->>'recurring_payment_id')::int;
  IF finance.fn_recurring_label_source(v_new)->>'art' IS DISTINCT FROM 'account_fee' THEN
    RAISE EXCEPTION 'FAIL recurring_label [7a Gebuehr nach Split]: %', finance.fn_recurring_label_source(v_new); END IF;
  SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
  SET CONSTRAINTS finance.finance_recurring_label_guard DEFERRED;
  UPDATE finance.recurring_payments SET name = 'Bank-Abbuchung' WHERE id IN (SELECT finance.fn_recurring_lineage(v_new));
  UPDATE finance.recurring_payments SET name = 'Bank-Abbuchung' WHERE id = v_free;
  IF finance.fn_recurring_label(v_new) IS DISTINCT FROM jsonb_build_object('kind', 'text', 'value', 'Bank-Abbuchung') THEN
    RAISE EXCEPTION 'FAIL recurring_label [7b Gebuehr mit Nutzer-Name]: %', finance.fn_recurring_label(v_new); END IF;
  SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
  SET CONSTRAINTS finance.finance_recurring_label_guard DEFERRED;
  RAISE NOTICE 'PASS recurring_label [7 Nutzer-Name an Gebuehr und freistehender Zahlung angenommen, Gebuehr-Split behaelt Quelle]';

  -- 8 Ganze Kette samt Besitzer geloescht (Hard-Delete der close_*-fns): nichts bleibt, kein Fehler.
  PERFORM finance.fn_close_pension(jsonb_build_object('name', '__zrl_rente__'));
  SET CONSTRAINTS finance.finance_recurring_label_guard IMMEDIATE;
  SET CONSTRAINTS finance.finance_recurring_label_guard DEFERRED;
  RAISE NOTICE 'PASS recurring_label [8 Hard-Delete von Besitzer und Kette laeuft durch]';
END $$;

ROLLBACK;
