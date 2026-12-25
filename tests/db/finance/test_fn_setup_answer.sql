-- tests/db/finance/test_fn_setup_answer.sql
-- ============================================================
-- test_fn_setup_answer -- Zweige von finance.fn_setup_answer, die test_fn_setup_flow nicht deckt:
--   confirm_account yes/no/ungueltig, Lesart per_share/total, automatisch aufgeloeste Lesart, Rueckfrage ask
--   (fn_resolve_cost_basis ohne Referenzkurs), nicht ableitbare Punkte (nur skip), fremde Frage, keine offene Einrichtung.
--   Die Sitzung wird direkt angelegt (ephemerer Einrichtungs-Zustand, kein Stammdatum; wie E1 in test_fn_setup_flow).
-- ============================================================
BEGIN;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_chat TEXT := '990000222';
    v_sid  UUID;
    v_acct INT;
    v_r    JSONB;
    v_dec  JSONB;
    v_type TEXT;
BEGIN
    v_r := finance.fn_create_account(jsonb_build_object('name', '__test_sa_cash__', 'account_type', 'cash', 'currency', 'EUR',
        'opening_balance', 1000, 'opening_balance_date', (T - 20)::text));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP account: %', v_r; END IF;
    v_acct := (v_r->>'account_id')::int;
    INSERT INTO finance.setup_session (profile, chat_id, file_id, file_hash, cash_account_id)
    VALUES ('trade_republic_v1', v_chat, '__test_sa_file__', '__test_sa_hash__', v_acct) RETURNING id INTO v_sid;

    -- ---------- keine offene Einrichtung ----------
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', '__test_sa_none__', 'question_key', 'confirm_account', 'answer', 'yes'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r ? 'saved' THEN RAISE EXCEPTION 'FAIL [N1 keine Einrichtung]: %', v_r; END IF;
    -- abgelaufen (aelter als 7 Tage) zaehlt nicht als offen
    INSERT INTO finance.setup_session (profile, chat_id, file_id, file_hash, created_at)
    VALUES ('trade_republic_v1', '__test_sa_old__', 'x', 'y', now() - interval '8 days');
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', '__test_sa_old__', 'question_key', 'confirm_account', 'answer', 'yes'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [N2 abgelaufen]: %', v_r; END IF;
    IF (SELECT decisions FROM finance.setup_session WHERE chat_id = '__test_sa_old__') <> '{}'::jsonb THEN
        RAISE EXCEPTION 'FAIL [N2b abgelaufen unveraendert]'; END IF;
    RAISE NOTICE 'PASS [N1-N2] keine offene Einrichtung';

    -- ---------- confirm_account ----------
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'confirm_account', 'answer', 'vielleicht'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [A1 ungueltig]: %', v_r; END IF;
    IF (SELECT decisions FROM finance.setup_session WHERE id = v_sid) <> '{}'::jsonb THEN RAISE EXCEPTION 'FAIL [A1b nichts gespeichert]'; END IF;

    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'confirm_account', 'answer', ' YES '));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'saved')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [A2 ja]: %', v_r; END IF;
    SELECT decisions INTO v_dec FROM finance.setup_session WHERE id = v_sid;
    IF (v_dec->>'account_confirmed')::boolean IS DISTINCT FROM true
       OR (SELECT cash_account_id FROM finance.setup_session WHERE id = v_sid) IS DISTINCT FROM v_acct THEN
        RAISE EXCEPTION 'FAIL [A2b ja bindet Konto]: %', v_dec; END IF;

    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'confirm_account', 'answer', 'no', 'account_id', v_acct));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'saved')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [A3 nein]: %', v_r; END IF;
    SELECT decisions INTO v_dec FROM finance.setup_session WHERE id = v_sid;
    IF (v_dec->>'rejected_account')::int IS DISTINCT FROM v_acct
       OR (SELECT cash_account_id FROM finance.setup_session WHERE id = v_sid) IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL [A3b nein loest Konto]: %', v_dec; END IF;
    RAISE NOTICE 'PASS [A1-A3] confirm_account';

    -- ---------- nicht die offene Frage ----------
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_a', 'answer', 'skip'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [Q1 ohne item]: %', v_r; END IF;
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_a', 'answer', 'skip',
        'item', jsonb_build_object('key', 'pos_b', 'type', 'spin_off', 'shares', 2)));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [Q2 anderes item]: %', v_r; END IF;
    IF (SELECT decisions FROM finance.setup_session WHERE id = v_sid) ? 'pos_a' THEN RAISE EXCEPTION 'FAIL [Q3 nichts gespeichert]'; END IF;
    RAISE NOTICE 'PASS [Q1-Q3] nicht die offene Frage';

    -- ---------- per_share / total nach der Rueckfrage ----------
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_ps', 'answer', 'per_share', 'amount', '50',
        'item', jsonb_build_object('key', 'pos_ps', 'type', 'spin_off', 'shares', 2)));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'saved')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [L1 per_share]: %', v_r; END IF;
    IF ((SELECT decisions FROM finance.setup_session WHERE id = v_sid)->'pos_ps'->>'amount')::numeric IS DISTINCT FROM 100 THEN
        RAISE EXCEPTION 'FAIL [L1b per_share = Betrag x Stueck]'; END IF;

    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_tot', 'answer', 'total', 'amount', '100',
        'item', jsonb_build_object('key', 'pos_tot', 'type', 'spin_off', 'shares', 2)));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'saved')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [L2 total]: %', v_r; END IF;
    IF ((SELECT decisions FROM finance.setup_session WHERE id = v_sid)->'pos_tot'->>'amount')::numeric IS DISTINCT FROM 100 THEN
        RAISE EXCEPTION 'FAIL [L2b total = Betrag]'; END IF;
    RAISE NOTICE 'PASS [L1-L2] per_share/total';

    -- ---------- Lesart aus dem Referenzkurs eindeutig: ohne Rueckfrage gespeichert ----------
    -- 100 je Stueck passt zum Kurs 100, 100 gesamt (10 je Stueck) nicht -> per_share -> 1000
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_auto', 'amount', '100',
        'item', jsonb_build_object('key', 'pos_auto', 'type', 'free_receipt', 'shares', 10, 'ref_price', 100)));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'saved')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [L3 eindeutig]: %', v_r; END IF;
    IF ((SELECT decisions FROM finance.setup_session WHERE id = v_sid)->'pos_auto'->>'amount')::numeric IS DISTINCT FROM 1000 THEN
        RAISE EXCEPTION 'FAIL [L3b Lesart je Stueck]: %', (SELECT decisions FROM finance.setup_session WHERE id = v_sid); END IF;
    RAISE NOTICE 'PASS [L3] Lesart aus Referenzkurs';

    -- ---------- Rueckfrage: kein Referenzkurs -> ask, nichts gespeichert ----------
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_ask', 'amount', '100',
        'item', jsonb_build_object('key', 'pos_ask', 'type', 'free_receipt', 'shares', 10)));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'saved')::boolean IS DISTINCT FROM false
       OR v_r->'ask'->>'key' IS DISTINCT FROM 'pos_ask'
       OR (v_r->'ask'->>'as_per_share')::numeric IS DISTINCT FROM 1000
       OR (v_r->'ask'->>'as_total')::numeric IS DISTINCT FROM 100
       OR NULLIF(v_r->>'say', '') IS NULL THEN RAISE EXCEPTION 'FAIL [K1 Rueckfrage]: %', v_r; END IF;
    IF (SELECT decisions FROM finance.setup_session WHERE id = v_sid) ? 'pos_ask' THEN RAISE EXCEPTION 'FAIL [K2 Rueckfrage speichert nichts]'; END IF;
    RAISE NOTICE 'PASS [K1-K2] Rueckfrage ask';

    -- ---------- Stueckzahl von vor einem Split (row_date): nur ein ausdruecklicher Gesamtbetrag ----------
    -- der Preis je Stueck aus der heutigen Bank-App gehoert zu einer anderen Stueckzahl, auch bei genau 1 Stueck
    FOREACH v_type IN ARRAY ARRAY['per_share', '', 'accept'] LOOP
        v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_split', 'answer', v_type, 'amount', '5',
            'item', jsonb_build_object('key', 'pos_split', 'type', 'free_receipt', 'shares', CASE WHEN v_type = '' THEN 1 ELSE 2 END, 'row_date', '2026-01-05')));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r ? 'ask' OR v_r->>'reason' NOT LIKE '%total%'
           OR (SELECT decisions FROM finance.setup_session WHERE id = v_sid) ? 'pos_split' THEN RAISE EXCEPTION 'FAIL [R1 "%" vor Split]: %', v_type, v_r; END IF;
    END LOOP;
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_split', 'answer', 'total', 'amount', '100',
        'item', jsonb_build_object('key', 'pos_split', 'type', 'free_receipt', 'shares', 2, 'row_date', '2026-01-05')));
    IF ((SELECT decisions FROM finance.setup_session WHERE id = v_sid)->'pos_split'->>'amount')::numeric IS DISTINCT FROM 100 THEN
        RAISE EXCEPTION 'FAIL [R2 Gesamtbetrag]: %', v_r; END IF;
    RAISE NOTICE 'PASS [R1-R2] Einstand vor einem Split';

    -- ---------- nicht ableitbare Punkte kennen nur skip ----------
    FOREACH v_type IN ARRAY ARRAY['mixed_currency', 'position_incomplete', 'merger_unclear', 'shares_unclear'] LOOP
        v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_' || v_type, 'answer', 'total', 'amount', '100',
            'item', jsonb_build_object('key', 'pos_' || v_type, 'type', v_type, 'shares', 2)));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [M1 % nur skip]: %', v_type, v_r; END IF;
        v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_' || v_type, 'answer', 'accept',
            'item', jsonb_build_object('key', 'pos_' || v_type, 'type', v_type, 'shares', 2, 'suggested_amount', 100)));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [M2 % kein accept]: %', v_type, v_r; END IF;
        IF (SELECT decisions FROM finance.setup_session WHERE id = v_sid) ? ('pos_' || v_type) THEN
            RAISE EXCEPTION 'FAIL [M3 % nichts gespeichert]', v_type; END IF;
        v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_' || v_type, 'answer', 'skip',
            'item', jsonb_build_object('key', 'pos_' || v_type, 'type', v_type, 'shares', 2)));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM true
           OR ((SELECT decisions FROM finance.setup_session WHERE id = v_sid)->('pos_' || v_type)->>'skip')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'FAIL [M4 % skip]: %', v_type, v_r; END IF;
    END LOOP;
    RAISE NOTICE 'PASS [M1-M4] nicht ableitbare Punkte nur skip';
END $$;

-- Herkunft (user_message = aktuelle Nachricht): Stand und Einstand muessen darin stehen; ein genannter Stand wird ein
-- Sitzungs-Angebot mit Herkunft message; nach der Rueckfrage pro Stueck/gesamt kommt der Betrag aus der Sitzung.
DO $$
DECLARE
    v_chat TEXT := '990000223';
    v_sid  UUID;
    v_r    JSONB;
    v_off  finance.import_staging%ROWTYPE;
BEGIN
    INSERT INTO finance.setup_session (profile, chat_id, file_id, file_hash)
    VALUES ('n26_v1', v_chat, '__test_sa_vo_file__', '__test_sa_vo_hash__') RETURNING id INTO v_sid;

    -- current_balance nicht in der Nachricht -> Rueckfrage, nichts gespeichert, kein Angebot
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'current_balance', 'answer', '1250',
        'user_message', 'Hier ist mein Export [attachment file_id=__test_sa_vo_file__ type=document ext=csv]'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'balance_not_stated' THEN
        RAISE EXCEPTION 'FAIL [V1 Stand nicht genannt]: %', v_r; END IF;
    IF (SELECT decisions FROM finance.setup_session WHERE id = v_sid) ? 'current_balance'
       OR EXISTS (SELECT 1 FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = v_chat) THEN
        RAISE EXCEPTION 'FAIL [V1b nichts gespeichert, kein Angebot]'; END IF;

    -- genannt -> gespeichert und Sitzungs-Angebot (Herkunft message, Betrag 1250, an diese Sitzung gebunden)
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'current_balance', 'answer', '1250',
        'user_message', 'Laut App gerade 1.250 Euro.'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'saved')::boolean IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'FAIL [V2 Stand genannt]: %', v_r; END IF;
    SELECT * INTO v_off FROM finance.import_staging WHERE origin = 'value_offer' AND chat_id = v_chat;
    IF v_off.id IS NULL OR v_off.payload->>'value_origin' IS DISTINCT FROM 'message'
       OR (v_off.payload->>'amount')::numeric IS DISTINCT FROM 1250 OR v_off.payload->>'setup_session_id' IS DISTINCT FROM v_sid::text THEN
        RAISE EXCEPTION 'FAIL [V2b Sitzungs-Angebot]: %', to_jsonb(v_off); END IF;
    RAISE NOTICE 'PASS [V1-V2] current_balance nur aus der Nachricht, Angebot an die Sitzung';

    -- Einstand eines offenen Punkts nicht in der Nachricht -> Rueckfrage; accept braucht keine Zahl (Wert aus der DB)
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_vo', 'answer', 'total', 'amount', '80',
        'item', jsonb_build_object('key', 'pos_vo', 'type', 'spin_off', 'shares', 2), 'user_message', 'Weiter bitte.'));
    IF v_r->>'code' IS DISTINCT FROM 'balance_not_stated' THEN RAISE EXCEPTION 'FAIL [V3 Einstand nicht genannt]: %', v_r; END IF;
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_vo', 'answer', 'accept',
        'item', jsonb_build_object('key', 'pos_vo', 'type', 'spin_off', 'shares', 2, 'suggested_amount', 64), 'user_message', 'Passt so.'));
    IF (v_r->>'saved')::boolean IS DISTINCT FROM true
       OR ((SELECT decisions FROM finance.setup_session WHERE id = v_sid)->'pos_vo'->>'amount')::numeric IS DISTINCT FROM 64 THEN
        RAISE EXCEPTION 'FAIL [V4 accept ohne Zahl]: %', v_r; END IF;

    -- Rueckfrage pro Stueck/gesamt: Betrag aus der Sitzung, ein anderer Betrag des Modells zaehlt nicht
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_vask', 'amount', '100',
        'item', jsonb_build_object('key', 'pos_vask', 'type', 'free_receipt', 'shares', 10), 'user_message', 'Das hat 100 gekostet.'));
    IF (v_r->>'saved')::boolean IS DISTINCT FROM false OR v_r->'ask'->>'key' IS DISTINCT FROM 'pos_vask' THEN
        RAISE EXCEPTION 'FAIL [V5 Rueckfrage]: %', v_r; END IF;
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_vask', 'answer', 'total', 'amount', '999',
        'item', jsonb_build_object('key', 'pos_vask', 'type', 'free_receipt', 'shares', 10), 'user_message', 'insgesamt'));
    IF (v_r->>'saved')::boolean IS DISTINCT FROM true
       OR ((SELECT decisions FROM finance.setup_session WHERE id = v_sid)->'pos_vask'->>'amount')::numeric IS DISTINCT FROM 100 THEN
        RAISE EXCEPTION 'FAIL [V6 Betrag aus der Sitzung]: % / %', v_r, (SELECT decisions FROM finance.setup_session WHERE id = v_sid); END IF;
    RAISE NOTICE 'PASS [V3-V6] Einstand nur aus der Nachricht oder der Sitzung';

    -- Stand eines anderen Tags: die Einrichtung braucht den heutigen (sie bucht heute) -> Rueckfrage nach heute, ohne Tag-Eingabe
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'current_balance', 'answer', '1250',
        'user_message', 'Stand vorgestern: 1.250 Euro.'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'date_not_stated'
       OR v_r->>'ask' IS DISTINCT FROM 'balance_today' THEN
        RAISE EXCEPTION 'FAIL [V7 Stand eines anderen Tags]: %', v_r; END IF;
    -- Einstand mit Kaufdatum in der Nachricht: ein Tag zaehlt beim Einstand nicht
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'pos_vdate', 'answer', 'total', 'amount', '100',
        'item', jsonb_build_object('key', 'pos_vdate', 'type', 'free_receipt', 'shares', 10),
        'user_message', 'Gekauft am 03.06.2026 fuer 100 Euro insgesamt.'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'saved')::boolean IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'FAIL [V8 Einstand mit Kaufdatum]: %', v_r; END IF;
    RAISE NOTICE 'PASS [V7-V8] Stand nur von heute, Einstand ohne Tag-Pruefung';
END $$;
ROLLBACK;
