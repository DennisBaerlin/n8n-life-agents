-- tests/db/finance/test_fn_handle_cash_cb.sql
-- Knopf cash:yes|no unter der Bargeld-Frage: Nein merkt sich der Haushalt (idempotent, Mitglied -> Hinweis an den Owner),
-- Ja nimmt das Nein zurueck und fragt nach dem Bestand, ein vorhandenes Bargeld-Konto -> Hinweis-Zeile, Kind/Unbekannt/kaputt
-- schreiben nichts. Haushalt erfunden.
BEGIN;
CREATE FUNCTION pg_temp.cb(d text, chat text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_handle_cash_cb(jsonb_build_object('data', d, 'chat_id', chat, 'chat_type', 'group'));
$$;
CREATE FUNCTION pg_temp.declined() RETURNS text LANGUAGE sql AS $$
  SELECT value FROM core.config WHERE package = 'finance' AND category = 'finance' AND key = 'cash_tracking_declined';
$$;
INSERT INTO agent.persons (person_id, full_name, role) VALUES
    ('__cc_o__', 'Olli Muster', 'owner'), ('__cc_p__', 'Petra Muster', 'partner'), ('__cc_c__', 'Lea Muster', 'child')
ON CONFLICT (person_id) DO UPDATE SET full_name = excluded.full_name, role = excluded.role;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'cc', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__cc_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7901,'language','de','as_of','2026-11-28'),
    jsonb_build_object('person_id','__cc_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7902,'language','en','as_of','2026-11-28'),
    jsonb_build_object('person_id','__cc_c__','first_name','Lea','last_name','Muster','role','child','birth_date','2015-01-01','telegram_user_id',7903,'language','de','as_of','2026-11-28')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
-- Texte (die Test-DB seedet den Katalog nicht): Marker je Sprache, nur die Platzhalter, deren Werte der Test prueft
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT 'finance.cash.' || v.k, x.l, x.l || ':' || v.t, 'finance' FROM (VALUES
    ('ask_first', 'first {amount} {description}'), ('ask_again', 'again'), ('btn_yes', 'yes'), ('btn_no', 'no'),
    ('btn_no_again', 'noagain'), ('done_no', 'done'), ('ask_amount', 'amount'), ('exists', 'exists {name}'),
    ('owner_notice', 'notice {person}'), ('toast_not_allowed', 'adult'), ('toast_expired', 'expired')) v(k, t)
CROSS JOIN (VALUES ('de'), ('en'), ('ko')) x(l)
ON CONFLICT DO NOTHING;
UPDATE core.config SET value = 'false' WHERE package = 'finance' AND category = 'finance' AND key = 'cash_tracking_declined';

DO $$
DECLARE r jsonb; v_n bigint;
BEGIN
    SELECT count(*) INTO v_n FROM finance.accounts WHERE account_type::text = 'wallet';
    -- Mitglied tippt Nein: Haushalt merkt es, die Erklaerung ist die Zeile unter der Frage (keine zweite Nachricht mit
    -- derselben Tatsache), Owner bekommt den Hinweis in seiner Sprache
    r := pg_temp.cb('cash:no', '7902');
    IF NOT (r->>'ok')::boolean OR pg_temp.declined() <> 'true' OR r ? 'toast'
       OR r->'edit'->>'append' <> 'en:done' OR r ? 'reply' THEN RAISE EXCEPTION 'FAIL [Nein Mitglied]: %', r; END IF;
    IF r->>'owner_notice' <> 'de:notice Petra' THEN
        RAISE EXCEPTION 'FAIL [Owner-Hinweis]: %', r; END IF;
    -- Doppel-Tipp: gleich, kein Fehler
    r := pg_temp.cb('cash:no', '7902');
    IF NOT (r->>'ok')::boolean OR pg_temp.declined() <> 'true' THEN RAISE EXCEPTION 'FAIL [Nein doppelt]: %', r; END IF;
    -- Owner tippt Nein: kein Hinweis an sich selbst
    r := pg_temp.cb('cash:no', '7901');
    IF NOT (r->>'ok')::boolean OR r ? 'owner_notice' OR r->'edit'->>'append' <> 'de:done' OR r ? 'reply' THEN
        RAISE EXCEPTION 'FAIL [Nein Owner]: %', r; END IF;

    -- Kind, Unbekannte, kaputte Daten: nichts geschrieben, immer ein Toast
    UPDATE core.config SET value = 'false' WHERE package = 'finance' AND category = 'finance' AND key = 'cash_tracking_declined';
    r := pg_temp.cb('cash:no', '7903');
    IF (r->>'ok')::boolean OR r->>'reason' <> 'not_allowed' OR NULLIF(r->>'toast', '') IS NULL OR pg_temp.declined() <> 'false' THEN
        RAISE EXCEPTION 'FAIL [Kind]: %', r; END IF;
    r := pg_temp.cb('cash:no', '1');
    IF (r->>'ok')::boolean OR pg_temp.declined() <> 'false' THEN RAISE EXCEPTION 'FAIL [unbekannt]: %', r; END IF;
    r := pg_temp.cb('cash:maybe', '7901');
    IF (r->>'ok')::boolean OR r->>'reason' <> 'unknown' OR NULLIF(r->>'toast', '') IS NULL THEN RAISE EXCEPTION 'FAIL [kaputt]: %', r; END IF;
    r := pg_temp.cb('cash:no:x', '7901');
    IF (r->>'ok')::boolean OR pg_temp.declined() <> 'false' THEN RAISE EXCEPTION 'FAIL [zu viele Teile]: %', r; END IF;

    -- Ja: nimmt das Nein zurueck, fragt als neue Nachricht nach dem Bestand (Knopf-Ausgang markiert die Frage), legt nichts an
    UPDATE core.config SET value = 'true' WHERE package = 'finance' AND category = 'finance' AND key = 'cash_tracking_declined';
    r := pg_temp.cb('cash:yes', '7901');
    IF NOT (r->>'ok')::boolean OR pg_temp.declined() <> 'false' OR r->'reply'->>'text' <> 'de:amount' OR r ? 'edit'
       OR r ? 'owner_notice' THEN RAISE EXCEPTION 'FAIL [Ja]: %', r; END IF;
    IF (SELECT count(*) FROM finance.accounts WHERE account_type::text = 'wallet') <> v_n THEN RAISE EXCEPTION 'FAIL [Ja legt an]'; END IF;

    -- Ja mit vorhandenem Bargeld-Konto: Hinweis mit Namen als Zeile unter der Frage, keine zweite Nachricht
    INSERT INTO finance.accounts (name, account_type, owner_person_id) VALUES ('__cc Bargeld', 'wallet', '__cc_o__');
    r := pg_temp.cb('cash:yes', '7901');
    IF NOT (r->>'ok')::boolean OR r->'edit'->>'append' <> 'de:exists ' || finance.fn_account_label_by_name('__cc Bargeld') OR r ? 'reply' THEN
        RAISE EXCEPTION 'FAIL [Ja vorhanden]: %', r; END IF;
END $$;
ROLLBACK;
