-- tests/db/finance/test_fn_set_real_estate.sql
-- Testet fn_set_real_estate: Neubewertung (value_updated_at auto), Status, partielles Update, neg-Wert
BEGIN;

DO $$
DECLARE
  v_res    JSONB;
  v_id     INT;
  v_val    NUMERIC;
  v_vdate  DATE;
  v_status TEXT;
  v_person TEXT;
BEGIN

  -- Fixture: eine Person als typisierter Eigentuemer (owner_person_id)
  INSERT INTO agent.persons (person_id, full_name, role)
  VALUES ('__test_setre_p', 'Test Eigentuemer', 'owner') ON CONFLICT (person_id) DO NOTHING;

  SELECT finance.fn_create_real_estate(
    '{"name":"__test_set_re__","current_value":300000,"owner_person_id":"__test_setre_p","status":"active"}'::jsonb
  ) INTO v_res;
  v_id := (v_res->>'real_estate_id')::int;

  -- TEST 1: Neubewertung ohne value_updated_at -> Wert gesetzt + value_updated_at = heute; owner_person_id stabil
  SELECT finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_id, 'current_value', 350000)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set_real_estate [ok]: %', v_res;
  END IF;
  SELECT current_value, value_updated_at, owner_person_id INTO v_val, v_vdate, v_person
  FROM finance.real_estate WHERE id = v_id;
  IF v_val IS DISTINCT FROM 350000 THEN
    RAISE EXCEPTION 'FAIL set_real_estate [value]: erwartet 350000, got %', v_val;
  END IF;
  IF v_vdate IS DISTINCT FROM CURRENT_DATE THEN
    RAISE EXCEPTION 'FAIL set_real_estate [value_updated_at auto]: erwartet heute, got %', v_vdate;
  END IF;
  IF v_person IS DISTINCT FROM '__test_setre_p' THEN
    RAISE EXCEPTION 'FAIL set_real_estate [partial]: owner_person_id duerfte nicht geaendert sein, got %', v_person;
  END IF;
  RAISE NOTICE 'PASS set_real_estate [Neubewertung: value=350000, value_updated_at=heute, owner_person_id stabil]';

  -- TEST 2: Status auf sold -> {ok:false} (Verkauf nur ueber tool_sell_real_estate), Zeile unveraendert
  SELECT finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_id, 'status', 'sold')) INTO v_res;
  SELECT status::text, current_value INTO v_status, v_val FROM finance.real_estate WHERE id = v_id;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_status IS DISTINCT FROM 'active' OR v_val IS DISTINCT FROM 350000 THEN
    RAISE EXCEPTION 'FAIL set_real_estate [sold]: res=% status=% value=%', v_res, v_status, v_val;
  END IF;
  RAISE NOTICE 'PASS set_real_estate [status=sold -> ok:false, Zeile stabil]';

  -- TEST 3: negativer Wert -> {ok:false}
  SELECT finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_id, 'current_value', -5)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_real_estate [neg]: erwartet ok=false, got %', v_res;
  END IF;
  RAISE NOTICE 'PASS set_real_estate [neg value -> ok:false]';

END $$;

-- Verkauf nur ueber tool_sell_real_estate (Erloes + Rueckgaengig): status=sold hier -> {ok:false}; Geldfelder als deutscher
-- Text ("350.000") werden als Betrag gelesen, Unlesbares -> {ok:false} statt Cast-Fehler.
DO $$
DECLARE r jsonb; v_re int;
BEGIN
  r := finance.fn_create_real_estate('{"name":"__t_re_parse__","current_value":"350.000"}'::jsonb);
  v_re := (r->>'real_estate_id')::int;
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT current_value FROM finance.real_estate WHERE id = v_re) IS DISTINCT FROM 350000 THEN
    RAISE EXCEPTION 'FAIL [create "350.000" -> 350000]: %', r; END IF;
  r := finance.fn_create_real_estate('{"name":"__t_re_junk__","current_value":"viel"}'::jsonb);
  IF (r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [create unlesbarer Wert -> ok:false]: %', r; END IF;

  r := finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_re, 'current_value', '360.000'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT current_value FROM finance.real_estate WHERE id = v_re) IS DISTINCT FROM 360000 THEN
    RAISE EXCEPTION 'FAIL [set "360.000" -> 360000]: %', r; END IF;
  r := finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_re, 'status', 'sold'));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT LIKE '%tool_sell_real_estate%'
     OR (SELECT status::text FROM finance.real_estate WHERE id = v_re) IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL [status sold -> ok:false mit Verweis aufs Verkaufs-Tool]: %', r; END IF;
  -- verkaufte Immobilie: nichts mehr per set aenderbar, auch nicht zurueck auf active (Verkauf rueckgaengig = Buchung stornieren)
  UPDATE finance.real_estate SET status = 'sold' WHERE id = v_re;
  r := finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_re, 'status', 'active'));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'property_sold'
     OR (SELECT status::text FROM finance.real_estate WHERE id = v_re) IS DISTINCT FROM 'sold' THEN
    RAISE EXCEPTION 'FAIL [verkauft -> active]: %', r; END IF;
  r := finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_re, 'current_value', '370.000'));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'property_sold' THEN
    RAISE EXCEPTION 'FAIL [verkauft -> Wert geaendert]: %', r; END IF;
  RAISE NOTICE 'PASS [Immobilie: deutsche Betraege, Verkauf nur ueber das Verkaufs-Tool]';
END $$;

-- Die Karte liest den Wert aus dem Probelauf: effective.current_value = der gespeicherte Betrag, nur wenn einer kam.
DO $$
DECLARE r jsonb; v_re int;
BEGIN
  r := finance.fn_create_real_estate('{"name":"__t_re_eff__","current_value":"350.000"}'::jsonb);
  v_re := (r->>'real_estate_id')::int;
  IF (r->'effective'->>'current_value')::numeric IS DISTINCT FROM 350000 THEN
    RAISE EXCEPTION 'FAIL [create effective.current_value]: %', r; END IF;
  r := finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_re, 'current_value', '360.000'));
  IF (r->'effective'->>'current_value')::numeric IS DISTINCT FROM 360000 THEN
    RAISE EXCEPTION 'FAIL [set effective.current_value]: %', r; END IF;
  -- derselbe Wert geht mit in den echten Write und liest sich dort gleich
  r := finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_re) || (r->'effective'));
  IF (SELECT current_value FROM finance.real_estate WHERE id = v_re) IS DISTINCT FROM 360000 THEN
    RAISE EXCEPTION 'FAIL [effective noch einmal gelesen]: %', r; END IF;
  r := finance.fn_set_real_estate(jsonb_build_object('real_estate_id', v_re, 'notes', 'Dach neu'));
  IF r->'effective' ? 'current_value' THEN RAISE EXCEPTION 'FAIL [ohne Wert kein effective.current_value]: %', r; END IF;
  RAISE NOTICE 'PASS [Immobilie: effective.current_value = gespeicherter Betrag]';
END $$;

ROLLBACK;
