-- tests/db/finance/test_prop_real_estate_register_vs_networth.sql
-- Eigenschafts-Test der Immobilien-Stammdaten gegen die lesende Seite (Vermoegen, Uebersicht, Ruecklagen-Empfehlung).
--   R1 fn_create_real_estate: das Vermoegen waechst um genau den Wert, Uebersicht und Rueckgabe nennen dasselbe,
--      die Ruecklagen-Empfehlung passt zu Flaeche und Baujahr
--   R2 fn_set_real_estate: das Vermoegen aendert sich um die Wertdifferenz, nicht gesendete Felder bleiben
--   R3 fn_delete_real_estate: danach ist alles wieder wie vor dem Anlegen; mit verknuepftem Kredit bleibt alles stehen
-- Gemessen als Differenz zum Vorzustand. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.nw(p_bucket text) RETURNS numeric LANGUAGE sql AS $f$
  SELECT COALESCE(round(sum(value_eur), 2), 0) FROM finance.networth_items WHERE p_bucket IS NULL OR bucket = p_bucket;
$f$;
CREATE FUNCTION pg_temp.row_sig(p_id int) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT to_jsonb(v) - 'id' FROM finance.real_estate_overview v WHERE v.id = p_id;
$f$;

DO $$
DECLARE
  v_r JSONB; v_id INT; v_base NUMERIC; v_base_all NUMERIC; v_val NUMERIC; v_new NUMERIC; v_area NUMERIC; v_year INT;
  v_sig JSONB; v_after JSONB; v_rec NUMERIC; v_want NUMERIC; v_n INT := 0; v_debit INT; v_loan JSONB; v_facts JSONB;
BEGIN
  v_base := pg_temp.nw('real_estate'); v_base_all := pg_temp.nw(NULL);

  FOR v_val, v_new, v_area, v_year IN
    VALUES (187400::numeric, 204950::numeric, 74.5::numeric, 1968), (93250, 81700, NULL, NULL), (455300, 455300, 131, 2011)
  LOOP
    v_facts := jsonb_strip_nulls(jsonb_build_object('living_area_m2', v_area, 'year_built', v_year));
    v_r := finance.fn_create_real_estate(jsonb_build_object('name','__prop_re_a__','current_value',v_val::text) || v_facts);
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R1 [%]: %', v_val, v_r; END IF;
    v_id := (v_r->>'real_estate_id')::int;
    IF pg_temp.nw('real_estate') <> v_base + v_val OR pg_temp.nw(NULL) <> v_base_all + v_val THEN
      RAISE EXCEPTION 'FAIL R1 [%]: Vermoegen % statt %', v_val, pg_temp.nw('real_estate'), v_base + v_val; END IF;
    v_sig := pg_temp.row_sig(v_id);
    IF (v_sig->>'current_value')::numeric <> v_val OR (v_sig->>'net_equity')::numeric <> v_val
       OR v_sig->>'value_updated_at' IS DISTINCT FROM v_r->'effective'->>'value_updated_at' THEN
      RAISE EXCEPTION 'FAIL R1 [%]: Uebersicht % Rueckgabe %', v_val, v_sig, v_r; END IF;
    SELECT recommended_monthly INTO v_rec FROM finance.maintenance_reserve_status WHERE real_estate_id = v_id;
    v_want := NULL;
    IF v_area IS NOT NULL THEN
      v_want := (finance.fn_maintenance_reserve_rate(v_area, v_year::smallint)->>'monthly_eur')::numeric;
    END IF;
    IF v_rec IS DISTINCT FROM v_want
       OR (v_r->'card_lines' @> '[{"value":"finance.note.maintenance_recommendation"}]') IS DISTINCT FROM (v_rec IS NOT NULL) THEN
      RAISE EXCEPTION 'FAIL R1 [%]: Empfehlung % Karte %', v_val, v_rec, v_r->'card_lines'; END IF;

    -- R2: nur der Wert
    v_r := finance.fn_set_real_estate(jsonb_build_object('real_estate_id',v_id,'current_value',v_new::text));
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R2 [%]: %', v_new, v_r; END IF;
    v_after := pg_temp.row_sig(v_id);
    IF pg_temp.nw('real_estate') <> v_base + v_new OR (v_after->>'current_value')::numeric <> v_new
       OR (v_after->>'net_equity')::numeric <> v_new
       OR v_after->>'value_updated_at' IS DISTINCT FROM v_r->'effective'->>'value_updated_at'
       OR (v_after - 'current_value' - 'net_equity' - 'value_updated_at')
          IS DISTINCT FROM (v_sig - 'current_value' - 'net_equity' - 'value_updated_at') THEN
      RAISE EXCEPTION 'FAIL R2 [% -> %]: % statt %', v_val, v_new, v_after, v_sig; END IF;

    -- R2: nur Gebaeude-Fakten -> Wert und Vermoegen bleiben, Empfehlung folgt
    v_r := finance.fn_set_real_estate(jsonb_build_object('real_estate_id',v_id,'living_area_m2','96','year_built','1987'));
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R2 [Fakten]: %', v_r; END IF;
    SELECT recommended_monthly INTO v_rec FROM finance.maintenance_reserve_status WHERE real_estate_id = v_id;
    IF pg_temp.nw('real_estate') <> v_base + v_new
       OR v_rec IS DISTINCT FROM (finance.fn_maintenance_reserve_rate(96, 1987::smallint)->>'monthly_eur')::numeric
       OR NOT (v_r->'card_lines' @> '[{"value":"finance.note.maintenance_recommendation"}]') THEN
      RAISE EXCEPTION 'FAIL R2 [Fakten %]: Empfehlung % Karte %', v_val, v_rec, v_r->'card_lines'; END IF;

    -- R3: Loeschen -> Vorzustand
    v_r := finance.fn_delete_real_estate(jsonb_build_object('real_estate_name','__prop_re_a__'));
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R3 [%]: %', v_val, v_r; END IF;
    IF pg_temp.nw('real_estate') <> v_base OR pg_temp.nw(NULL) <> v_base_all OR pg_temp.row_sig(v_id) IS NOT NULL
       OR EXISTS (SELECT 1 FROM finance.maintenance_reserve_status WHERE real_estate_id = v_id)
       OR (SELECT hit_count FROM finance.fn_resolve_real_estate('__prop_re_a__', FALSE)) <> 0 THEN
      RAISE EXCEPTION 'FAIL R3 [%]: Reste nach dem Loeschen', v_val; END IF;
    v_n := v_n + 1;
  END LOOP;

  -- R3: verknuepfter Kredit -> Ablehnung ohne Wirkung; Eigenkapital = Wert + Restschuld
  v_debit := (finance.fn_create_account('{"name":"__prop_re_debit__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_r := finance.fn_create_real_estate('{"name":"__prop_re_b__","current_value":"268900"}'::jsonb);
  v_id := (v_r->>'real_estate_id')::int;
  v_base := pg_temp.nw('real_estate');
  v_loan := finance.fn_create_loan(jsonb_build_object('name','__prop_re_loan__','lender','Probebank','original_amount','143600',
    'current_balance','143600','disbursement_date',core.fn_today()::text,'interest_rate','2.9','monthly_annuity','710',
    'schedule_day_of_month','1','first_payment_date',core.fn_today()::text,'debit_account_id',v_debit,'real_estate_id',v_id));
  IF NOT (v_loan->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL R3 setup Kredit: %', v_loan; END IF;
  v_sig := pg_temp.row_sig(v_id);
  IF (v_sig->>'associated_debt')::numeric <> -143600 OR (v_sig->>'net_equity')::numeric <> 268900 - 143600 THEN
    RAISE EXCEPTION 'FAIL R3 [Eigenkapital]: %', v_sig; END IF;
  v_r := finance.fn_delete_real_estate(jsonb_build_object('real_estate_name','__prop_re_b__'));
  IF (v_r->>'ok')::boolean OR (v_r->>'loan_count')::int <> 1 OR pg_temp.row_sig(v_id) IS DISTINCT FROM v_sig
     OR pg_temp.nw('real_estate') <> v_base THEN
    RAISE EXCEPTION 'FAIL R3 [Ablehnung]: %', v_r; END IF;

  RAISE NOTICE 'PASS prop real estate register vs networth [% Durchlaeufe + Kredit]', v_n;
END $$;

ROLLBACK;
