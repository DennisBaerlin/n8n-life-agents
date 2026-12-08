-- tests/db/finance/test_fn_import_fixed_deposit.sql
-- Import-Pfad "Festgeld ohne Zinssatz oder Faelligkeit" (Spiegel von fn_create_account, eine Regel fn_fixed_deposit_reason):
--   [F1] fn_import_validate_row: fixed_deposit ohne interest_rate, mit interest_rate 0, ohne Faelligkeit -> Zeilenfehler
--        = Grund aus fn_fixed_deposit_reason; vollstaendige Zeile -> NULL (gueltig)
--   [F2] fn_import_stage markiert die drei Zeilen invalid; fn_import_bundle lehnt den Batch ab ({ok:false}), kein Konto
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  v_batch  UUID := gen_random_uuid();
  v_reason TEXT := finance.fn_fixed_deposit_reason(NULL, NULL);
  v_err    TEXT;
  v_case   JSONB;
  v_res    JSONB;
  v_cnt    INT;
BEGIN
  IF v_reason IS NULL THEN RAISE EXCEPTION 'SETUP fn_fixed_deposit_reason liefert keinen Grund'; END IF;

  -- ---------- [F1] Zeilen-Validierung ----------
  FOR v_case IN SELECT e FROM jsonb_array_elements(jsonb_build_array(
      '{"name":"__test_ifd_norate__","account_type":"fixed_deposit","interest_credit_unit":"year","fixed_deposit_maturity_date":"2030-12-31"}'::jsonb,
      '{"name":"__test_ifd_zero__","account_type":"fixed_deposit","interest_rate":0,"interest_credit_unit":"year","fixed_deposit_maturity_date":"2030-12-31"}'::jsonb,
      '{"name":"__test_ifd_nodate__","account_type":"fixed_deposit","interest_rate":3,"interest_credit_unit":"year"}'::jsonb)) AS x(e) LOOP
    v_err := finance.fn_import_validate_row(v_batch, 1, 'account', v_case);
    IF v_err IS DISTINCT FROM v_reason THEN
      RAISE EXCEPTION 'FAIL [F1 %]: erwartet Grund aus fn_fixed_deposit_reason, got %', v_case->>'name', v_err; END IF;
  END LOOP;
  v_err := finance.fn_import_validate_row(v_batch, 1, 'account',
    '{"name":"__test_ifd_ok__","account_type":"fixed_deposit","interest_rate":3,"interest_credit_unit":"year","fixed_deposit_maturity_date":"2030-12-31"}'::jsonb);
  IF v_err IS NOT NULL THEN RAISE EXCEPTION 'FAIL [F1 vollstaendig]: erwartet gueltig, got %', v_err; END IF;
  RAISE NOTICE 'PASS [F1 fn_import_validate_row: Festgeld ohne Zins/0 %%/ohne Faelligkeit -> Zeilenfehler, vollstaendig gueltig]';

  -- ---------- [F2] Batch: Stage + Commit ----------
  SELECT count(*) INTO v_cnt FROM finance.accounts;
  v_res := finance.fn_import_stage(jsonb_build_object('rows', jsonb_build_array(
    jsonb_build_object('entity_type','account','name','__test_ifd_norate__','account_type','fixed_deposit',
                       'interest_credit_unit','year','fixed_deposit_maturity_date','2030-12-31'),
    jsonb_build_object('entity_type','account','name','__test_ifd_zero__','account_type','fixed_deposit',
                       'interest_rate',0,'interest_credit_unit','year','fixed_deposit_maturity_date','2030-12-31'),
    jsonb_build_object('entity_type','account','name','__test_ifd_nodate__','account_type','fixed_deposit',
                       'interest_rate',3,'interest_credit_unit','year'),
    jsonb_build_object('entity_type','account','name','__test_ifd_ok__','account_type','fixed_deposit',
                       'interest_rate',3,'interest_credit_unit','year','fixed_deposit_maturity_date','2030-12-31'))));
  IF (v_res->>'valid')::int IS DISTINCT FROM 1 OR (v_res->>'invalid')::int IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'FAIL [F2 stage]: erwartet 1 valid + 3 invalid, got %', v_res; END IF;
  IF (SELECT count(*) FROM jsonb_array_elements(v_res->'errors') e WHERE e->>'error' = v_reason) <> 3 THEN
    RAISE EXCEPTION 'FAIL [F2 stage errors]: erwartet 3 Zeilen mit dem Festgeld-Grund, got %', v_res->'errors'; END IF;
  v_batch := (v_res->>'batch_id')::uuid;
  v_res := finance.fn_import_bundle(jsonb_build_object('batch_id', v_batch));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [F2 bundle]: erwartet ok=false, got %', v_res; END IF;
  IF (SELECT count(*) FROM finance.accounts) <> v_cnt
     OR EXISTS (SELECT 1 FROM finance.import_staging WHERE batch_id = v_batch AND status = 'committed') THEN
    RAISE EXCEPTION 'FAIL [F2]: trotz ok:false Konto angelegt oder Zeile committed'; END IF;
  RAISE NOTICE 'PASS [F2 fn_import_stage/fn_import_bundle: 3 invalid, Commit ok:false, kein Konto]';
END $$;

ROLLBACK;
