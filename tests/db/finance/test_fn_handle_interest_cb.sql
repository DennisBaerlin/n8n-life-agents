-- tests/db/finance/test_fn_handle_interest_cb.sql
-- Knoepfe der Zins-Frage: Rechte, falsche Daten, gezeigter Betrag wird gebucht, zweiter Tipp, Betrag anders, morgen, ueberspringen, nie RAISE.
BEGIN;
-- Katalog-Fixture: Text = Sprach-Marker + Key + Platzhalter, damit die Zeile samt eingesetztem Wert pruefbar ist.
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT 'finance.dialog.' || k, l, upper(l) || ':' || k || ':{name}{account}', 'finance'
  FROM unnest(ARRAY['interest_booked', 'already_booked', 'book_failed', 'interest_defer', 'remind_tomorrow', 'skipped']) k
 CROSS JOIN (VALUES ('de'), ('en'), ('ko')) ls(l)
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'int', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__int_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7701,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__int_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7702,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
CREATE FUNCTION pg_temp.cb(p_data text, p_chat text DEFAULT '7701') RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_handle_interest_cb(jsonb_build_object('data', p_data, 'chat_id', p_chat, 'chat_type', 'private'));
$$;
-- Zeile unter der Frage in der Sprache des Tippenden
CREATE FUNCTION pg_temp.line(p_key text, p_params jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT core.fn_ui_text('finance.dialog.' || p_key, agent.fn_person_lang('__int_o__')->>'lang', p_params);
$$;

DO $$
DECLARE v_acct int; v_label text; v_name jsonb; v_d text; r jsonb; v_row record;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__int_konto__','cash','EUR','active') RETURNING id INTO v_acct;
  SELECT finance.fn_account_label(emoji, account_type, name) INTO v_label FROM finance.accounts WHERE id = v_acct;
  v_name := jsonb_build_object('name', v_label);

  FOREACH v_d IN ARRAY ARRAY['7702', '7799', '', 'x'] LOOP
    r := pg_temp.cb('int:skip:' || v_acct || ':2026-03-31', v_d);
    IF (r->>'ok')::boolean OR r->>'reason' <> 'not_allowed' OR COALESCE(r->>'toast', '') = '' OR r ? 'edit' OR r ? 'reply' THEN
      RAISE EXCEPTION 'FAIL [fremder Absender %]: %', v_d, r; END IF;
  END LOOP;

  FOREACH v_d IN ARRAY ARRAY['int', 'int:book:' || v_acct || ':2026-03-31', 'int:book:' || v_acct || ':2026-03-31:2026-04-01:12,34',
      'int:book:' || v_acct || ':2026-03-31:2026-04-01:-5', 'int:book:' || v_acct || ':2026-02-31:2026-04-01:5.00', 'int:skip:' || v_acct || ':2026-13-01',
      'int:skip:' || v_acct || ':2026-03-31:x', 'int:weg:' || v_acct || ':2026-03-31', 'int:skip:999999999:2026-03-31', 'int:skip:9999999999:2026-03-31'] LOOP
    r := pg_temp.cb(v_d);
    IF (r->>'ok')::boolean OR r->>'reason' <> 'bad_data' OR COALESCE(r->>'toast', '') = '' THEN RAISE EXCEPTION 'FAIL [falsche Daten %]: %', v_d, r; END IF;
  END LOOP;
  r := finance.fn_handle_interest_cb(NULL);
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [ohne Payload]: %', r; END IF;
  IF EXISTS (SELECT 1 FROM finance.transactions WHERE account_id = v_acct) OR EXISTS (SELECT 1 FROM finance.interest_skips WHERE account_id = v_acct) THEN
    RAISE EXCEPTION 'FAIL [abgelehnt und doch geschrieben]'; END IF;

  -- Das Konto hat keine Zinszeile, die DB rechnete also keinen Betrag: gebucht ist der gezeigte.
  r := pg_temp.cb('int:book:' || v_acct || ':2026-03-31:2026-04-02:12.34');
  SELECT amount, transaction_date, interest_period_end INTO v_row FROM finance.transactions WHERE account_id = v_acct;
  IF NOT (r->>'ok')::boolean OR v_row.amount <> 12.34 OR v_row.transaction_date <> '2026-04-02' OR v_row.interest_period_end <> '2026-03-31'
     OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('interest_booked', jsonb_build_object('account', v_label)) THEN
    RAISE EXCEPTION 'FAIL [gezeigter Betrag]: % / %', r, v_row; END IF;

  -- zweiter Tipp, auch auf die anderen Knoepfe derselben Periode
  FOREACH v_d IN ARRAY ARRAY['int:book:' || v_acct || ':2026-03-31:2026-04-02:12.34', 'int:other:' || v_acct || ':2026-03-31',
      'int:later:' || v_acct || ':2026-03-31', 'int:skip:' || v_acct || ':2026-03-31'] LOOP
    r := pg_temp.cb(v_d);
    IF (r->>'ok')::boolean OR r->>'reason' <> 'already_booked' OR r ? 'reply'
       OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('already_booked', v_name) THEN RAISE EXCEPTION 'FAIL [zweiter Tipp %]: %', v_d, r; END IF;
  END LOOP;
  IF (SELECT count(*) FROM finance.transactions WHERE account_id = v_acct) <> 1 OR EXISTS (SELECT 1 FROM finance.interest_skips WHERE account_id = v_acct) THEN
    RAISE EXCEPTION 'FAIL [zweiter Tipp hat geschrieben]'; END IF;

  -- anderer Betrag: neue Nachricht mit zwei Knoepfen, deren Daten der Handler wieder annimmt
  r := pg_temp.cb('int:other:' || v_acct || ':2026-04-30');
  IF NOT (r->>'ok')::boolean OR r->'reply'->>'text' IS DISTINCT FROM pg_temp.line('interest_defer', jsonb_build_object('account', v_label))
     OR r->'reply'->'buttons'->0->0->>'data' <> 'int:later:' || v_acct || ':2026-04-30' OR r->'reply'->'buttons'->0->1->>'data' <> 'int:skip:' || v_acct || ':2026-04-30' THEN
    RAISE EXCEPTION 'FAIL [anderer Betrag]: %', r; END IF;
  r := pg_temp.cb('int:later:' || v_acct || ':2026-04-30');
  IF NOT (r->>'ok')::boolean OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('remind_tomorrow', v_name)
     OR EXISTS (SELECT 1 FROM finance.interest_skips WHERE account_id = v_acct) THEN RAISE EXCEPTION 'FAIL [morgen]: %', r; END IF;
  FOR i IN 1..2 LOOP
    r := pg_temp.cb('int:skip:' || v_acct || ':2026-04-30');
    IF NOT (r->>'ok')::boolean OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('skipped', v_name)
       OR (SELECT count(*) FROM finance.interest_skips WHERE account_id = v_acct AND period_end = '2026-04-30') <> 1 THEN
      RAISE EXCEPTION 'FAIL [ueberspringen %]: %', i, r; END IF;
  END LOOP;

  -- Buchung abgelehnt (Betrag 0): Zeile statt Buchung, der Knopf geht weg
  r := pg_temp.cb('int:book:' || v_acct || ':2026-05-31:2026-06-01:0');
  IF (r->>'ok')::boolean OR r->>'reason' <> 'not_booked' OR r->'edit'->>'append' IS DISTINCT FROM pg_temp.line('book_failed', v_name)
     OR (SELECT count(*) FROM finance.transactions WHERE account_id = v_acct) <> 1 THEN RAISE EXCEPTION 'FAIL [abgelehnt]: %', r; END IF;
  RAISE NOTICE 'PASS Zins-Knoepfe';
END $$;
ROLLBACK;
