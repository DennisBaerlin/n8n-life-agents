-- tests/db/finance/test_fn_app_action.sql
-- Mini-App-Aktion (docs/package-contract.md §3.12): Ein Tipp im Raster schickt {init_data, action:"acem:<id>:<zeichen>"} an
-- denselben Eingang core.fn_app_screen. Gepruefte Kette: initData mit dem engeren Alter app.action_max_age_s, Person
-- selbst aufgeloest (chat_id/person_id im Body zaehlen nie), Praefix nur mit core.callback_handlers.app_allowed, dann
-- derselbe Registry-Handler wie der Chat-Knopf (finance.fn_handle_account_emoji_cb). Dazu der Rollen-Helfer
-- core.fn_app_can_act und das Tipp-Feld tap im Konto-Wert (nur wer tippen darf). Nie ein RAISE. Alle Namen erfunden.
BEGIN;

DELETE FROM core.app_secret;
INSERT INTO core.app_secret (id, webapp_key) VALUES (TRUE, decode(repeat('ab', 32), 'hex'));

-- initData fuer eine Telegram-id, auth_date = jetzt minus p_age Sekunden
CREATE FUNCTION pg_temp.mk_init(p_uid bigint, p_age int DEFAULT 0) RETURNS text LANGUAGE sql AS $f$
  WITH f AS (
    SELECT (extract(epoch FROM now())::bigint - p_age)::text AS ad,
           '{"id":' || p_uid || ',"first_name":"Test","language_code":"de"}' AS u
  )
  SELECT 'auth_date=' || ad || '&user=' || u || '&hash='
         || encode(public.hmac(convert_to('auth_date=' || ad || E'\nuser=' || u, 'UTF8'),
                               decode(repeat('ab', 32), 'hex'), 'sha256'), 'hex')
  FROM f;
$f$;
CREATE FUNCTION pg_temp.act(p_uid bigint, p_action jsonb, p_age int DEFAULT 0, p_extra jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT core.fn_app_screen((jsonb_build_object('init_data', pg_temp.mk_init(p_uid, p_age), 'action', p_action) || p_extra)::text);
$f$;

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'app-action test', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__aa_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7801,'language','de','as_of','2026-11-29'),
    jsonb_build_object('person_id','__aa_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7802,'language','de','as_of','2026-11-29'),
    jsonb_build_object('person_id','__aa_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2015-01-01','telegram_user_id',7803,'language','de','as_of','2026-11-29')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;

INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'app', 'enabled', 'true'), ('core', 'app', 'audience', 'household'),
  ('core', 'app', 'init_data_max_age_s', '3600'), ('core', 'app', 'action_max_age_s', '300')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

-- Registry wie der Seeder sie aus den Manifesten schreibt; ein zweiter, nicht freigegebener Praefix als Gegenprobe
INSERT INTO core.package_registry (package, version, status) VALUES ('finance', '0.1.0', 'active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
DELETE FROM core.callback_handlers WHERE prefix IN ('acem', 'zzaa');
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed) VALUES
  ('acem', 'finance.fn_handle_account_emoji_cb', 'finance', FALSE, TRUE),
  ('zzaa', 'finance.fn_handle_account_emoji_cb', 'finance', TRUE, FALSE);

DO $$
DECLARE v_id int; v_closed int; r jsonb;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__aa_giro__','cash','EUR','active') RETURNING id INTO v_id;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__aa_alt__','cash','EUR','closed') RETURNING id INTO v_closed;

  -- [1] Owner: Zeichen gesetzt, Toast als Text, derselbe Handler wie der Chat-Knopf
  r := pg_temp.act(7801, to_jsonb('acem:' || v_id || ':🐷'));
  IF (r->>'ok')::boolean IS NOT TRUE OR NULLIF(r->>'toast', '') IS NULL OR jsonb_typeof(r->'toast') <> 'string'
     OR (SELECT emoji FROM finance.accounts WHERE id = v_id) IS DISTINCT FROM '🐷' THEN
    RAISE EXCEPTION 'FAIL [1] Owner setzt Zeichen: %', r; END IF;
  RAISE NOTICE 'PASS [1] Owner setzt das Zeichen ueber den Registry-Handler';

  -- [2] Partner und Kind: nichts geschrieben (Gate owner-only bzw. Handler), Antwort ok:false
  r := pg_temp.act(7802, to_jsonb('acem:' || v_id || ':🏠'));
  IF (r->>'ok')::boolean IS NOT FALSE OR (SELECT emoji FROM finance.accounts WHERE id = v_id) IS DISTINCT FROM '🐷' THEN
    RAISE EXCEPTION 'FAIL [2a] Partner darf nicht: %', r; END IF;
  r := pg_temp.act(7803, to_jsonb('acem:' || v_id || ':🏠'));
  IF (r->>'ok')::boolean IS NOT FALSE OR (SELECT emoji FROM finance.accounts WHERE id = v_id) IS DISTINCT FROM '🐷' THEN
    RAISE EXCEPTION 'FAIL [2b] Kind darf nicht: %', r; END IF;
  RAISE NOTICE 'PASS [2] Partner/Kind schreiben nichts';

  -- [3] Zero-Trust: chat_id / person_id im Body zaehlen nie (Partner gibt sich als Owner aus)
  r := pg_temp.act(7802, to_jsonb('acem:' || v_id || ':🌴'), 0, jsonb_build_object('chat_id', '7801', 'person_id', '__aa_o__'));
  IF (r->>'ok')::boolean IS NOT FALSE OR (SELECT emoji FROM finance.accounts WHERE id = v_id) IS DISTINCT FROM '🐷' THEN
    RAISE EXCEPTION 'FAIL [3] Body-Identitaet uebernommen: %', r; END IF;
  RAISE NOTICE 'PASS [3] chat_id/person_id im Body wirkungslos';

  -- [4] Aktions-Alter: 10 Minuten alte initData reicht zum Lesen (3600 s), nicht zum Schreiben (300 s)
  r := pg_temp.act(7801, to_jsonb('acem:' || v_id || ':🌴'), 600);
  IF r->>'code' IS DISTINCT FROM 'expired' OR (SELECT emoji FROM finance.accounts WHERE id = v_id) IS DISTINCT FROM '🐷' THEN
    RAISE EXCEPTION 'FAIL [4a] alte initData schreibt: %', r; END IF;
  IF (core.fn_app_screen(jsonb_build_object('init_data', pg_temp.mk_init(7801, 600))::text)->>'ok')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [4b] Lesen mit 10 Minuten alter initData muss gehen'; END IF;
  -- fehlt die Einstellung, wird nicht geschrieben (kein Ersatzwert im Code)
  DELETE FROM core.config WHERE category = 'app' AND key = 'action_max_age_s';
  r := pg_temp.act(7801, to_jsonb('acem:' || v_id || ':🌴'));
  IF (r->>'ok')::boolean IS NOT FALSE OR (SELECT emoji FROM finance.accounts WHERE id = v_id) IS DISTINCT FROM '🐷' THEN
    RAISE EXCEPTION 'FAIL [4c] ohne action_max_age_s geschrieben: %', r; END IF;
  INSERT INTO core.config (package, category, key, value) VALUES ('core', 'app', 'action_max_age_s', '300')
  ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
  RAISE NOTICE 'PASS [4] engeres Alter fuer Aktionen, fail-closed ohne Einstellung';

  -- [5] Allow-List: Praefix ohne app_allowed wird abgelehnt, ohne den Handler zu rufen; unbekannter Praefix ebenso
  r := pg_temp.act(7801, to_jsonb('zzaa:' || v_id || ':🌴'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'not_allowed'
     OR (SELECT emoji FROM finance.accounts WHERE id = v_id) IS DISTINCT FROM '🐷' THEN
    RAISE EXCEPTION 'FAIL [5a] Praefix ohne app_allowed: %', r; END IF;
  r := pg_temp.act(7801, to_jsonb('nope:1:🌴'::text));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'not_allowed' THEN
    RAISE EXCEPTION 'FAIL [5b] unbekannter Praefix: %', r; END IF;
  RAISE NOTICE 'PASS [5] nur app_allowed-Praefixe';

  -- [6] Handler-Ablehnungen kommen als ok:false mit Toast: fremdes Zeichen, geschlossenes Konto
  r := pg_temp.act(7801, to_jsonb('acem:' || v_id || ':🦄'));
  IF (r->>'ok')::boolean IS NOT FALSE OR NULLIF(r->>'toast', '') IS NULL THEN RAISE EXCEPTION 'FAIL [6a] fremdes Zeichen: %', r; END IF;
  r := pg_temp.act(7801, to_jsonb('acem:' || v_closed || ':🌴'));
  IF (r->>'ok')::boolean IS NOT FALSE OR (SELECT emoji FROM finance.accounts WHERE id = v_closed) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [6b] geschlossenes Konto: %', r; END IF;
  RAISE NOTICE 'PASS [6] Handler-Ablehnung mit Toast';

  -- [7] kaputte Aktion: kein Text, kein Praefix -> malformed; action hat Vorrang vor screen
  r := pg_temp.act(7801, '42'::jsonb);
  IF r->>'code' IS DISTINCT FROM 'malformed' THEN RAISE EXCEPTION 'FAIL [7a] action keine Zeichenkette: %', r; END IF;
  r := pg_temp.act(7801, to_jsonb('ohne-praefix'::text));
  IF r->>'code' IS DISTINCT FROM 'malformed' THEN RAISE EXCEPTION 'FAIL [7b] ohne Praefix: %', r; END IF;
  r := pg_temp.act(7801, to_jsonb('acem:' || v_id || ':🌴'), 0, '{"screen":"accounts"}'::jsonb);
  IF r ? 'view' OR (SELECT emoji FROM finance.accounts WHERE id = v_id) IS DISTINCT FROM '🌴' THEN
    RAISE EXCEPTION 'FAIL [7c] action vor screen: %', r; END IF;
  RAISE NOTICE 'PASS [7] kaputte Aktion, Vorrang';

  -- [8] Rollen-Helfer: die eine Antwort auf „darf diese Person diesen Praefix aus der App tippen?"
  IF core.fn_app_can_act('__aa_o__', 'acem') IS NOT TRUE OR core.fn_app_can_act('__aa_p__', 'acem') IS NOT FALSE
     OR core.fn_app_can_act('__aa_k__', 'acem') IS NOT FALSE OR core.fn_app_can_act('__aa_o__', 'zzaa') IS NOT FALSE
     OR core.fn_app_can_act('__aa_o__', 'nope') IS NOT FALSE OR core.fn_app_can_act(NULL, 'acem') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [8] fn_app_can_act'; END IF;
  -- inaktives Paket: keine Aktion (wie ein Bildschirm eines inaktiven Pakets)
  UPDATE core.package_registry SET status = 'inactive' WHERE package = 'finance';
  IF core.fn_app_can_act('__aa_o__', 'acem') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [8b] inaktives Paket'; END IF;
  UPDATE core.package_registry SET status = 'active' WHERE package = 'finance';
  RAISE NOTICE 'PASS [8] fn_app_can_act';

  -- [9] Tipp-Feld im Konto-Wert: nur mit uebergebener Konto-ID (der Handler gibt sie nur Personen, die tippen duerfen)
  IF finance.fn_app_account_value(NULL, 'cash', 'Giro', NULL, v_id)->>'tap' IS DISTINCT FROM 'acem:' || v_id
     OR finance.fn_app_account_value(NULL, 'cash', 'Giro', NULL) ? 'tap' THEN
    RAISE EXCEPTION 'FAIL [9] tap im Konto-Wert'; END IF;
  RAISE NOTICE 'PASS [9] tap nur mit Konto-ID';

  -- [10] Rechte: kein EXECUTE fuer PUBLIC
  IF has_function_privilege('public', 'core.fn_app_action(text,text,text)', 'EXECUTE')
     OR has_function_privilege('public', 'core.fn_app_can_act(text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL [10] PUBLIC darf ausfuehren'; END IF;
  RAISE NOTICE 'PASS [10] nicht oeffentlich';
END $$;
ROLLBACK;
