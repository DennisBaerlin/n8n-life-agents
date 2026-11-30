-- tests/db/core/test_fn_handle_list_cb.sql
-- core.fn_handle_list_cb(p): Registry-Handler des Callback-Prefix 'list' (member_permeable) — Knoepfe „Als Text zeigen“
-- unter einem Listen-Bild und „Alles als Text-Liste“ an der Ankuendigung (list:<package>:<list>).
--   * nur Privatchat, sonst Toast core.list.unavailable in der Sprache des Tippenden;
--   * <package>:<list> muss in core.chat_lists stehen (nie Caller-Text als Identifier), sonst Toast core.list.gone;
--   * sonst {ok:true, route:'list', list, package}; die Rollen-Pruefung macht core.fn_list_card. Nie RAISE.
-- Dazu die Knopf-Grenze als DB-Gesetz: 'list:' || package || ':' || list_key hoechstens 64 Bytes (Telegram callback_data).
BEGIN;

DO $$
DECLARE r JSONB;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','lena','first_name','Lena','last_name','B','role','partner','birth_date','1985-06-21','telegram_user_id',222,'language','en')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.ui_texts (key, lang, text, package)
  SELECT k, l, upper(l) || ':' || k, 'core'
  FROM unnest(ARRAY['core.list.unavailable', 'core.list.gone']) k CROSS JOIN (VALUES ('de'), ('en'), ('ko')) ls(l)
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  DELETE FROM core.chat_lists WHERE list_key = 'tlcb';
  INSERT INTO core.chat_lists (list_key, package, handler_fn, picture) VALUES ('tlcb', 'finance', 'finance.fn_list_card_accounts', 'list');

  -- 1) Owner, Privatchat, bekannte Liste -> route list
  r := core.fn_handle_list_cb('{"data":"list:finance:tlcb","chat_id":"111","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'route' <> 'list' OR r->>'list' <> 'tlcb' OR r->>'package' <> 'finance' OR r ? 'toast' THEN
    RAISE EXCEPTION 'FAIL [1 Owner]: %', r; END IF;
  -- 2) Partner -> ebenfalls route (Rolle prueft core.fn_list_card)
  r := core.fn_handle_list_cb('{"data":"list:finance:tlcb","chat_id":"222","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'route' <> 'list' THEN RAISE EXCEPTION 'FAIL [2 Partner]: %', r; END IF;
  -- 3) Gruppenchat -> Toast in der Sprache des Tippenden, keine Route
  r := core.fn_handle_list_cb('{"data":"list:finance:tlcb","chat_id":"222","chat_type":"group"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r ? 'route' OR r->>'toast' IS DISTINCT FROM 'EN:core.list.unavailable' THEN
    RAISE EXCEPTION 'FAIL [3 Gruppe]: %', r; END IF;
  -- 4) unbekannte Liste, falsches Paket, manipulierte Daten -> Toast
  r := core.fn_handle_list_cb('{"data":"list:finance:nope","chat_id":"111","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r ? 'route' OR r->>'toast' IS DISTINCT FROM 'DE:core.list.gone' THEN
    RAISE EXCEPTION 'FAIL [4a unbekannt]: %', r; END IF;
  r := core.fn_handle_list_cb('{"data":"list:career:tlcb","chat_id":"111","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r ? 'route' THEN RAISE EXCEPTION 'FAIL [4b Paket]: %', r; END IF;
  r := core.fn_handle_list_cb('{"data":"list:finance:tlcb:x","chat_id":"111","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r ? 'route' THEN RAISE EXCEPTION 'FAIL [4c Zusatzteil]: %', r; END IF;
  r := core.fn_handle_list_cb('{"data":"list","chat_id":"111","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r ? 'route' THEN RAISE EXCEPTION 'FAIL [4d leer]: %', r; END IF;
  -- 5) fehlende Felder -> nie RAISE
  r := core.fn_handle_list_cb('{}');
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [5 leer]: %', r; END IF;

  -- 6) Knopf-Grenze: zu langer Schluessel scheitert am CHECK der Registry
  BEGIN
    INSERT INTO core.chat_lists (list_key, package, handler_fn) VALUES (repeat('a', 60), 'finance', 'finance.fn_list_card_accounts');
    RAISE EXCEPTION 'FAIL [6 Knopf-Grenze]: 72 Bytes angenommen';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;

ROLLBACK;
