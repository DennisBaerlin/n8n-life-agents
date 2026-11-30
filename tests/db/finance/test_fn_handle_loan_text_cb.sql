-- tests/db/finance/test_fn_handle_loan_text_cb.sql
-- Knopf „Als Text zeigen“ unter dem Bild „Kredit bald abbezahlt“ (loan:text:<loan_id>): der Text kommt frisch aus
-- finance.fn_loan_runoff_message (gleicher Wortlaut und gleiche Knoepfe wie die Text-Fassung des Crons) als result.reply;
-- Gruppenchat, kaputte Daten, unbekannter oder nicht mehr auslaufender Kredit -> nur ein Toast, nie RAISE. Werte erfunden.
BEGIN;
CREATE FUNCTION pg_temp.cb(d text, chat text, ct text DEFAULT 'private') RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_handle_loan_text_cb(jsonb_build_object('data', d, 'chat_id', chat, 'chat_type', ct));
$$;
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__lt_o__', 'Olli Muster', 'owner')
ON CONFLICT (person_id) DO UPDATE SET full_name = excluded.full_name, role = excluded.role;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'lt', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__lt_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7911,'language','de','as_of','2026-11-28')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
-- Toast-Texte (die Test-DB seedet den Katalog nicht): Marker je Sprache
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT 'finance.dialog.loan_end_text_' || v.k, x.l, x.l || ':' || v.k, 'finance' FROM (VALUES ('toast'), ('gone'), ('private')) v(k)
CROSS JOIN (VALUES ('de'), ('en'), ('ko')) x(l)
ON CONFLICT DO NOTHING;

DO $$
DECLARE
  t date := core.fn_today();
  v_id int; v_giro int; r jsonb; m jsonb;
BEGIN
  -- Kredit mit absehbarem Ende: Rest 500, Rate 300, erste Rate in 5 Tagen (wie test_fn_loan_runoff_message [1])
  v_giro := (finance.fn_create_account('{"name":"__lt_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lt Autokredit', 'lender', 'Beispielbank', 'current_balance', 500,
            'interest_rate', 0, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id, 'lang', 'de'));
  IF NOT (m->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [Vorbedingung: Kredit laeuft aus]: %', m; END IF;

  -- [1] Owner tippt im Einzelchat: derselbe Text und dieselben Knoepfe wie fn_loan_runoff_message, dazu ein Toast
  r := pg_temp.cb('loan:text:' || v_id, '7911');
  IF NOT (r->>'ok')::boolean OR r->'reply'->>'text' IS DISTINCT FROM m->>'text' OR r->'reply'->'buttons' IS DISTINCT FROM m->'buttons'
     OR r->>'toast' <> 'de:toast' THEN RAISE EXCEPTION 'FAIL [1 Text]: %', r; END IF;

  -- [2] Gruppenchat: kein Text, Toast
  r := pg_temp.cb('loan:text:' || v_id, '7911', 'group');
  IF (r->>'ok')::boolean OR r ? 'reply' OR r->>'toast' <> 'de:private' THEN RAISE EXCEPTION 'FAIL [2 Gruppe]: %', r; END IF;

  -- [3] kaputte Daten / unbekannter Kredit: Toast gone, nie RAISE
  FOREACH m IN ARRAY ARRAY[to_jsonb('loan:text:abc'::text), to_jsonb('loan:text:'::text), to_jsonb(('loan:text:' || v_id || ':x')::text),
                           to_jsonb('loan:edit:1'::text), to_jsonb('loan:text:999999999'::text), to_jsonb('loan:text:99999999999999999999'::text)] LOOP
    r := pg_temp.cb(m #>> '{}', '7911');
    IF (r->>'ok')::boolean OR r ? 'reply' OR r->>'toast' <> 'de:gone' THEN RAISE EXCEPTION 'FAIL [3 kaputt %]: %', m, r; END IF;
  END LOOP;

  -- [4] Kredit laeuft nicht mehr aus (pausiert): Toast gone statt veraltetem Text
  UPDATE finance.loans SET status = 'paused' WHERE id = v_id;
  r := pg_temp.cb('loan:text:' || v_id, '7911');
  IF (r->>'ok')::boolean OR r ? 'reply' OR r->>'toast' <> 'de:gone' THEN RAISE EXCEPTION 'FAIL [4 pausiert]: %', r; END IF;
  RAISE NOTICE 'OK test_fn_handle_loan_text_cb';
END $$;
ROLLBACK;
