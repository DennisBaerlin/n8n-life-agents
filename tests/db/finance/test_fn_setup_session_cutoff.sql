-- ============================================================
-- test_fn_setup_session_cutoff -- finance.fn_setup_session_cutoff(): Frist der Einrichtungs-Sitzung aus finance.setup_session_days
--   Eine Frist fuer alle Stellen, die eine offene Sitzung suchen oder abgelaufene loeschen: fn_setup_begin (Sweep),
--   fn_setup_answer, fn_setup_next, fn_setup_reanchor, fn_import_positions_from_export und das Sitzungs-Angebot beim
--   Konto-Anlegen (fn_create_account), zusammen sieben Stellen (fn_setup_begin loescht Stapel und Sitzung). Mit dem
--   Standard 7 gilt eine 6 Tage alte Sitzung an allen Stellen, eine 8 Tage alte an keiner; eine 3 Tage alte gilt mit 7, mit 2
--   nicht mehr. Jeder Fall laeuft in einem eigenen, danach zurueckgerollten Block (pg_temp.sc_case).
--   Erfundene Zeilen gleicher Form wie ein Trade-Republic-Export (Muster test_fn_setup_flow.sql).
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.tr_row(p_d date, p_cat text, p_typ text, p_cls text, p_name text, p_sym text, p_sh text,
                               p_px text, p_amt text, p_fee text, p_id text, p_ccy text DEFAULT 'EUR')
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(p_d::text || 'T10:00:00Z', p_d::text, 'DEFAULT', p_cat, p_typ, p_cls, p_name, p_sym, p_sh,
                             p_px, p_amt, p_fee, '', p_ccy, '', '', '', '', p_id, '', '', '', '');
$$;
-- Ein Fall: Einrichtung bis zur Phase Positionen mit gestelltem Stapel, Sitzungs-Angebot einer zweiten Sitzung, beide
-- p_age alt, Frist p_days (NULL = Standard). p_valid: die Sitzung gilt an allen sieben Stellen bzw. an keiner.
-- Endet immer mit SQLSTATE SCOK0, damit der Aufrufer den Fall zurueckrollt.
CREATE FUNCTION pg_temp.sc_case(p_tag text, p_age interval, p_days text, p_valid boolean)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    T      DATE := core.fn_today();
    v_hdr  JSONB := '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]';
    v_tbl  JSONB;
    v_chat TEXT := '990000331';
    v_vo   TEXT := '990000332';
    v_r    JSONB;
    v_acct INT;
    v_bat  UUID;
    v_hit  BOOLEAN;
BEGIN
    v_tbl := jsonb_build_object('rows', jsonb_build_array(v_hdr,
        pg_temp.tr_row(T-400,'CASH','CUSTOMER_INPAYMENT','','','','','','5000.00','','k0'),
        pg_temp.tr_row(T-300,'TRADING','BUY','FUND','Frist ETF','IE00TESTFRI1','2.0000000000','50.00','-100.00','-1.00','k1'),
        pg_temp.tr_row(T,'CASH','CARD_TRANSACTION','','','','','','-5.00','','k2')));

    v_r := finance.fn_setup_begin(jsonb_build_object('chat_id', v_chat, 'file_id', 'kf1', 'table', v_tbl));
    IF v_r->>'phase' IS DISTINCT FROM 'cash_account' THEN RAISE EXCEPTION 'SETUP % Start: %', p_tag, v_r; END IF;
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', 'current_balance', 'answer', '1.234,56'));
    v_acct := (finance.fn_create_account(v_r->'card'->'params')->>'account_id')::int;
    IF v_acct IS NULL THEN RAISE EXCEPTION 'SETUP % Konto: %', p_tag, v_r; END IF;
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'phase' IS DISTINCT FROM 'depot' THEN RAISE EXCEPTION 'SETUP % Depot: %', p_tag, v_r; END IF;
    PERFORM finance.fn_create_account(jsonb_build_object('name', '__t_sc_dep__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_acct));
    -- Stapel der Sitzung, solange sie frisch ist: an ihm zeigt sich das Aufraeumen in fn_setup_begin
    v_r := finance.fn_import_positions_from_export(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    SELECT batch_id INTO v_bat FROM finance.setup_session WHERE chat_id = v_chat;
    IF v_bat IS NULL OR NOT EXISTS (SELECT 1 FROM finance.import_staging WHERE batch_id = v_bat) THEN
        RAISE EXCEPTION 'SETUP % Stapel: %', p_tag, v_r; END IF;
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));

    INSERT INTO finance.setup_session (profile, chat_id, file_id, file_hash)
    VALUES ('n26_v1', v_vo, '__t_sc_vo_file__', '__t_sc_vo_hash__');
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_vo, 'question_key', 'current_balance', 'answer', '1250',
             'user_message', 'Laut App 1.250 Euro.'));
    IF (v_r->>'saved')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP % Sitzungs-Angebot: %', p_tag, v_r; END IF;

    UPDATE finance.setup_session SET created_at = now() - p_age WHERE chat_id IN (v_chat, v_vo);
    IF p_days IS NOT NULL THEN
        UPDATE core.config SET value = p_days WHERE package = 'finance' AND category = 'finance' AND key = 'setup_session_days';
    END IF;

    v_r := finance.fn_setup_next(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF (v_r->>'code' IS DISTINCT FROM 'no_open_setup') IS DISTINCT FROM p_valid THEN
        RAISE EXCEPTION 'FAIL [% fn_setup_next, gilt=%]: %', p_tag, p_valid, v_r; END IF;
    v_r := finance.fn_import_positions_from_export(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF (v_r->>'reason' IS DISTINCT FROM 'The setup has no positions to stage right now.') IS DISTINCT FROM p_valid THEN
        RAISE EXCEPTION 'FAIL [% fn_import_positions_from_export, gilt=%]: %', p_tag, p_valid, v_r; END IF;
    SELECT batch_id INTO v_bat FROM finance.setup_session WHERE chat_id = v_chat;
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'confirm_account', 'answer', 'yes'));
    IF (v_r->>'reason' IS DISTINCT FROM 'There is no open first-time setup.') IS DISTINCT FROM p_valid THEN
        RAISE EXCEPTION 'FAIL [% fn_setup_answer, gilt=%]: %', p_tag, p_valid, v_r; END IF;
    v_r := finance.fn_setup_reanchor(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF (v_r->>'reason' IS DISTINCT FROM 'There is no open setup with an account.') IS DISTINCT FROM p_valid THEN
        RAISE EXCEPTION 'FAIL [% fn_setup_reanchor, gilt=%]: %', p_tag, p_valid, v_r; END IF;
    v_r := finance.fn_create_account(jsonb_build_object('name', '__t_sc_vo__', 'account_type', 'cash', 'currency', 'EUR', 'bank', 'N26',
             'opening_balance', 1250, 'chat_id', v_vo, 'user_message', 'Keine Zinsen, leg es an.'));
    IF ((v_r->>'ok')::boolean IS TRUE AND v_r->>'value_origin' = 'message') IS DISTINCT FROM p_valid
       OR (NOT p_valid AND v_r->>'code' IS DISTINCT FROM 'balance_not_stated') THEN
        RAISE EXCEPTION 'FAIL [% fn_create_account Sitzungs-Angebot, gilt=%]: %', p_tag, p_valid, v_r; END IF;

    -- zwei Stellen in fn_setup_begin: Stapel der Sitzung und die Sitzung selbst
    PERFORM finance.fn_setup_begin(jsonb_build_object('chat_id', '990000333', 'file_id', 'kf2', 'table', '{}'::jsonb));
    v_hit := v_bat IS NOT NULL AND EXISTS (SELECT 1 FROM finance.import_staging WHERE batch_id = v_bat);
    IF v_hit IS DISTINCT FROM p_valid THEN
        RAISE EXCEPTION 'FAIL [% fn_setup_begin Stapel, gilt=%]: Stapel %', p_tag, p_valid, v_bat; END IF;
    v_hit := EXISTS (SELECT 1 FROM finance.setup_session WHERE chat_id = v_chat);
    IF v_hit IS DISTINCT FROM p_valid THEN
        RAISE EXCEPTION 'FAIL [% fn_setup_begin Sitzung, gilt=%]', p_tag, p_valid; END IF;
    v_hit := EXISTS (SELECT 1 FROM finance.setup_session WHERE chat_id = v_vo);
    IF v_hit IS DISTINCT FROM p_valid THEN
        RAISE EXCEPTION 'FAIL [% fn_setup_begin Sitzung des Angebots, gilt=%]', p_tag, p_valid; END IF;
    RAISE NOTICE 'PASS [%] Alter %, Frist % Tage: gilt % an allen sieben Stellen', p_tag, p_age, COALESCE(p_days, 'Standard'), p_valid;
    RAISE EXCEPTION 'case done' USING ERRCODE = 'SCOK0';
END;
$$;

DO $$
BEGIN
    UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key = 'setup_session_days';
    IF finance.fn_setup_session_cutoff() IS DISTINCT FROM now() - interval '7 days' THEN
        RAISE EXCEPTION 'FAIL [K1 Standard 7 Tage]: %', finance.fn_setup_session_cutoff(); END IF;
    UPDATE core.config SET value = '2' WHERE package = 'finance' AND category = 'finance' AND key = 'setup_session_days';
    IF finance.fn_setup_session_cutoff() IS DISTINCT FROM now() - interval '2 days' THEN
        RAISE EXCEPTION 'FAIL [K2 Wert 2]: %', finance.fn_setup_session_cutoff(); END IF;
    UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key = 'setup_session_days';
    RAISE NOTICE 'PASS [K1, K2] Frist aus der Einstellung';

    SET LOCAL ROLE finance_ro;
    PERFORM finance.fn_setup_session_cutoff();
    SET LOCAL ROLE finance_rw;
    PERFORM finance.fn_setup_session_cutoff();
    RESET ROLE;
    RAISE NOTICE 'PASS [K3] beide Rollen des Dienstes duerfen die Frist lesen';

    BEGIN PERFORM pg_temp.sc_case('S6 Standard, 6 Tage alt', interval '6 days', NULL, true);
    EXCEPTION WHEN SQLSTATE 'SCOK0' THEN NULL; END;
    BEGIN PERFORM pg_temp.sc_case('S8 Standard, 8 Tage alt', interval '8 days', NULL, false);
    EXCEPTION WHEN SQLSTATE 'SCOK0' THEN NULL; END;
    BEGIN PERFORM pg_temp.sc_case('S3 Standard, 3 Tage alt', interval '3 days', NULL, true);
    EXCEPTION WHEN SQLSTATE 'SCOK0' THEN NULL; END;
    BEGIN PERFORM pg_temp.sc_case('W2 Wert 2, 3 Tage alt', interval '3 days', '2', false);
    EXCEPTION WHEN SQLSTATE 'SCOK0' THEN NULL; END;

    -- ---------- Wertebereich: 0 weist die DB ab ----------
    BEGIN
        UPDATE core.config SET value = '0' WHERE package = 'finance' AND category = 'finance' AND key = 'setup_session_days';
        RAISE EXCEPTION 'FAIL [W1 Wert 0 angenommen]';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF;
    END;
    RAISE NOTICE 'PASS [W1] Wert 0 abgewiesen';

    UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key = 'setup_session_days';
END $$;

ROLLBACK;
