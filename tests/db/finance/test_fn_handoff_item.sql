-- tests/db/finance/test_fn_handoff_item.sql
-- finance.fn_handoff_item(task): eine Zeile der Eintrags-Liste im Bild (Zeilenform der Listen-Karte v1). Name, Betrag und
-- Rhythmus kommen aus dem gepruefte Aufruf wanted.input, nie aus dem Freitext der Aufgabe; fehlt der Betrag, steht "Betrag fehlt noch"
-- statt einer Zahl. Betrag in der Waehrung des Kontos. Werte erfunden.
BEGIN;

DO $$
DECLARE
  r jsonb;
  v_acc int;
  v_tool text;
BEGIN
  v_acc := (finance.fn_create_account('{"name":"__hi_acc__","account_type":"cash","currency":"CHF","opening_balance":10}'::jsonb)->>'account_id')::int;

  -- 1) Dauerauftrag mit Betrag: Name und Betrag aus wanted.input, Waehrung des Kontos, Rhythmus als Baustein
  r := finance.fn_handoff_item(jsonb_build_object('kind', 'recurring_payment', 'text', 'Freitext darf nie den Namen liefern',
         'wanted', jsonb_build_object('tool', 'create_recurring_payment', 'input', jsonb_build_object(
           'name', '__hi_stream__', 'account_name', '__hi_acc__', 'direction', 'expense', 'amount', 12.99,
           'schedule_unit', 'month', 'first_payment_date', '2027-01-15'))));
  IF r->>'name' IS DISTINCT FROM '__hi_stream__' THEN RAISE EXCEPTION 'FAIL [1 name]: %', r; END IF;
  IF r->'value'->>'kind' IS DISTINCT FROM 'money' OR (r->'value'->>'value')::numeric IS DISTINCT FROM 12.99
     OR r->'value'->>'currency' IS DISTINCT FROM 'CHF' THEN RAISE EXCEPTION 'FAIL [1 value]: %', r; END IF;
  IF r->'note'->>'value' IS DISTINCT FROM 'finance.price_up.per_month' THEN RAISE EXCEPTION 'FAIL [1 note]: %', r; END IF;
  IF COALESCE(r->>'symbol', '') = '' THEN RAISE EXCEPTION 'FAIL [1 symbol]: %', r; END IF;
  IF jsonb_array_length(r->'detail') IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'FAIL [1 detail: ab-Datum und Konto]: %', r; END IF;

  -- 2) Sparziel ohne Betrag: Name aus goal_name, kein Betrag, "Betrag noch offen", nie eine erfundene Zahl
  r := finance.fn_handoff_item(jsonb_build_object('kind', 'savings_goal', 'text', 'Ruecklage anlegen',
         'wanted', jsonb_build_object('tool', 'create_savings_goal', 'input', jsonb_build_object('goal_name', '__hi_goal__'))));
  IF r->>'name' IS DISTINCT FROM '__hi_goal__' THEN RAISE EXCEPTION 'FAIL [2 name]: %', r; END IF;
  IF r->'value' IS NOT NULL AND r->'value' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [2 kein Betrag]: %', r; END IF;
  IF r->'note'->>'value' IS DISTINCT FROM 'finance.handoff.amount_open' THEN RAISE EXCEPTION 'FAIL [2 note]: %', r; END IF;

  -- 3) Aufgabe ohne Aufruf (Art other): Name aus dem Text der Aufgabe, Betrag offen
  r := finance.fn_handoff_item(jsonb_build_object('kind', 'other', 'text', 'Notgroschen planen'));
  IF r->>'name' IS DISTINCT FROM 'Notgroschen planen' THEN RAISE EXCEPTION 'FAIL [3 name]: %', r; END IF;
  IF r->'note'->>'value' IS DISTINCT FROM 'finance.handoff.amount_open' THEN RAISE EXCEPTION 'FAIL [3 note]: %', r; END IF;
  IF COALESCE(r->>'symbol', '') = '' THEN RAISE EXCEPTION 'FAIL [3 symbol]: %', r; END IF;

  -- 4) Betrag kein Zahlwert (Modell-Ausreisser): keine Zahl erfunden, Betrag offen; Text ueber 60 Zeichen wird gekuerzt
  r := finance.fn_handoff_item(jsonb_build_object('kind', 'other', 'text', repeat('x', 200),
         'wanted', jsonb_build_object('tool', 'set_savings_plan', 'input', jsonb_build_object('savings_plan_name', '__hi_plan__', 'new_amount', 'etwas mehr'))));
  IF r->>'name' IS DISTINCT FROM '__hi_plan__' THEN RAISE EXCEPTION 'FAIL [4 name]: %', r; END IF;
  IF r->'note'->>'value' IS DISTINCT FROM 'finance.handoff.amount_open' THEN RAISE EXCEPTION 'FAIL [4 note]: %', r; END IF;
  -- Betrag als Text wie beim Buchen gelesen: "1.200" sind 1200, nicht 1,20; negativ ist kein Betrag
  FOR v_tool IN SELECT unnest(ARRAY['1.200=1200', '1.200,50=1200.50', '1200 €=1200', '1200.5=1200.5', '-5=']) LOOP
    r := finance.fn_handoff_item(jsonb_build_object('kind', 'savings_plan', 'text', 'x', 'wanted', jsonb_build_object('tool', 'set_savings_plan',
           'input', jsonb_build_object('savings_plan_name', '__hi_plan__', 'new_amount', split_part(v_tool, '=', 1)))));
    IF (r->'value'->>'value')::numeric IS DISTINCT FROM NULLIF(split_part(v_tool, '=', 2), '')::numeric THEN RAISE EXCEPTION 'FAIL [4 Text-Betrag %]: %', v_tool, r; END IF;
  END LOOP;
  r := finance.fn_handoff_item(jsonb_build_object('kind', 'other', 'text', repeat('x', 200)));
  IF char_length(r->>'name') > 60 THEN RAISE EXCEPTION 'FAIL [4 kuerzen]: %', r; END IF;

  -- 5) Symbol: jede Art, jedes Werkzeug der Vorpruefung und die Aufgabe ohne Aufruf tragen ein Zeichen aus dem Satz des Malers
  --    (core.fn_picture_emoji: nur diese Zeichen kennt die Bild-Karte; ein anderes bliebe als leeres Feld im Bild stehen)
  FOR v_tool IN SELECT k FROM jsonb_object_keys(finance.fn_handoff_tool_spec()) k LOOP
    r := finance.fn_handoff_item(jsonb_build_object('kind', 'other', 'text', 'x', 'wanted', jsonb_build_object('tool', v_tool, 'input', '{}'::jsonb)));
    IF NOT (r->>'symbol') = ANY (core.fn_picture_emoji()) THEN RAISE EXCEPTION 'FAIL [5 Symbol Werkzeug %]: %', v_tool, r; END IF;
  END LOOP;
  FOR v_tool IN SELECT unnest(ARRAY['other','savings_goal','savings_plan','recurring_payment','recurring_transfer','unbekannt','']) LOOP
    r := finance.fn_handoff_item(jsonb_build_object('kind', v_tool, 'text', 'x'));
    IF NOT (r->>'symbol') = ANY (core.fn_picture_emoji()) THEN RAISE EXCEPTION 'FAIL [5 Symbol Art %]: %', v_tool, r; END IF;
  END LOOP;
  IF (SELECT count(*) FROM jsonb_object_keys(finance.fn_handoff_tool_spec())) < 5 THEN RAISE EXCEPTION 'FAIL [5 Selbst-Assert: Werkzeugliste leer]'; END IF;

  RAISE NOTICE 'PASS [handoff_item]';
END $$;

ROLLBACK;
