-- tests/db/finance/test_fn_handle_price_gap_cb.sql
-- Knoepfe des Notierungs-Vorschlags: Rechte, falsche Daten, uebernehmen, zweiter Tipp, in 7 Tagen, Schreiben scheitert, nie RAISE.
BEGIN;
-- Katalog-Fixture: Text = Sprach-Marker + Key + Platzhalter, damit die Zeile samt eingesetztem Wert pruefbar ist.
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT 'finance.dialog.' || k, l, upper(l) || ':' || k || CASE k WHEN 'price_gap_applied_noprice' THEN ':{name}:{symbol}' ELSE ':{name}' END, 'finance'
  FROM unnest(ARRAY['price_gap_applied_noprice', 'price_gap_already', 'price_gap_failed', 'price_gap_later']) k
 CROSS JOIN (VALUES ('de'), ('en'), ('ko')) ls(l)
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'pgap', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pg_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7711,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__pg_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7712,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
CREATE FUNCTION pg_temp.cb(p_data text, p_chat text DEFAULT '7711') RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_handle_price_gap_cb(jsonb_build_object('data', p_data, 'chat_id', p_chat, 'chat_type', 'private'));
$$;
CREATE FUNCTION pg_temp.line(p_key text, p_params jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT core.fn_ui_text('finance.dialog.price_gap_' || p_key, agent.fn_person_lang('__pg_o__')->>'lang', p_params);
$$;

CREATE FUNCTION pg_temp.broken() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'kaputt'; END $$;
CREATE TRIGGER trg_test_broken BEFORE UPDATE ON finance.depot_holdings FOR EACH ROW WHEN (new.provider_symbol = 'KAPUTT') EXECUTE FUNCTION pg_temp.broken();

DO $$
DECLARE v_cash int; v_depot int; v_h int; v_h2 int; v_d text; r jsonb; v_feed text; v_ccy text; v_name jsonb := '{"name": "Fonds Pg"}';
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__pg_cash__','cash','EUR','active') RETURNING id INTO v_cash;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
  VALUES ('__pg_depot__','stocks_depot','EUR','active', v_cash) RETURNING id INTO v_depot;
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency, provider_symbol)
  VALUES (v_depot,'IE00TESTPG01','PGX','Fonds Pg', 2, 50, 'EUR', 'X:PGX') RETURNING id INTO v_h;
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency)
  VALUES (v_depot,'IE00TESTPG02','PGW','Fonds Weg', 0, 10, 'EUR') RETURNING id INTO v_h2;

  FOREACH v_d IN ARRAY ARRAY['7712', '7799', ''] LOOP
    r := pg_temp.cb('pgap:a:' || v_h || ':PGX.DE:EUR:X:PGX', v_d);
    IF (r->>'ok')::boolean OR r->>'reason' <> 'not_allowed' OR COALESCE(r->>'toast', '') = '' OR r ? 'edit' THEN RAISE EXCEPTION 'FAIL [fremder Absender %]: %', v_d, r; END IF;
  END LOOP;
  FOREACH v_d IN ARRAY ARRAY['pgap', 'pgap:a:' || v_h, 'pgap:a:' || v_h || ':PGX.DE:EURO:X:PGX', 'pgap:a:' || v_h || ':PGX.DE:EUR:', 'pgap:l:x',
      'pgap:l:' || v_h || ':1', 'pgap:l:999999999', 'pgap:l:9999999999'] LOOP
    r := pg_temp.cb(v_d);
    IF (r->>'ok')::boolean OR r->>'reason' <> 'bad_data' OR COALESCE(r->>'toast', '') = '' THEN RAISE EXCEPTION 'FAIL [falsche Daten %]: %', v_d, r; END IF;
  END LOOP;
  r := finance.fn_handle_price_gap_cb(NULL);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [ohne Payload]: %', r; END IF;

  r := pg_temp.cb('pgap:l:' || v_h);
  IF NOT (r->>'ok')::boolean OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('later', v_name) THEN RAISE EXCEPTION 'FAIL [in 7 Tagen]: %', r; END IF;

  -- Schreiben scheitert: eine Zeile statt eines Fehlers, gespeichert ist nichts
  r := pg_temp.cb('pgap:a:' || v_h || ':KAPUTT:EUR:X:PGX');
  IF (r->>'ok')::boolean OR r->>'reason' <> 'not_saved' OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('failed', v_name) THEN
    RAISE EXCEPTION 'FAIL [Schreiben scheitert]: %', r; END IF;
  SELECT provider_symbol INTO v_feed FROM finance.depot_holdings WHERE id = v_h;
  IF v_feed <> 'X:PGX' THEN RAISE EXCEPTION 'FAIL [halb geschrieben]: %', v_feed; END IF;

  r := pg_temp.cb('pgap:a:' || v_h || ':PGX.DE:EUR:X:PGX');
  SELECT provider_symbol, quote_currency INTO v_feed, v_ccy FROM finance.depot_holdings WHERE id = v_h;
  IF NOT (r->>'ok')::boolean OR v_feed <> 'PGX.DE' OR v_ccy <> 'EUR'
     OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('applied_noprice', v_name || '{"symbol": "PGX.DE"}') THEN
    RAISE EXCEPTION 'FAIL [uebernehmen]: % / %/%', r, v_feed, v_ccy; END IF;

  -- zweiter Tipp: das Symbol ist nicht mehr das der Frage; verkaufte Position ebenso
  r := pg_temp.cb('pgap:a:' || v_h || ':PGX.DE:EUR:X:PGX');
  IF (r->>'ok')::boolean OR r->>'reason' <> 'already_resolved' OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('already', v_name) THEN
    RAISE EXCEPTION 'FAIL [zweiter Tipp]: %', r; END IF;
  r := pg_temp.cb('pgap:a:' || v_h2 || ':PGW.DE:EUR:PGW');
  IF (r->>'ok')::boolean OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('already', '{"name": "Fonds Weg"}') THEN RAISE EXCEPTION 'FAIL [verkauft]: %', r; END IF;
  RAISE NOTICE 'PASS Kurs-Knoepfe';
END $$;
ROLLBACK;
