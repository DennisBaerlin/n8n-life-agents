-- ============================================================
-- test_fn_setup_session_cutoff -- finance.fn_setup_session_cutoff(): Frist der Einrichtungs-Sitzung aus finance.setup_session_days
--   Eine Frist fuer alle Stellen, die eine offene Sitzung suchen oder abgelaufene loeschen: fn_setup_begin (Sweep),
--   fn_setup_answer, fn_setup_next, fn_setup_reanchor, fn_import_positions_from_export und das Sitzungs-Angebot beim
--   Konto-Anlegen (fn_create_account). Mit dem Standard 7 gilt eine 3 Tage alte Sitzung, mit 2 an keiner Stelle mehr.
--   Erfundene Zeilen gleicher Form wie ein Trade-Republic-Export (Muster test_fn_setup_flow.sql).
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.tr_row(p_d date, p_cat text, p_typ text, p_cls text, p_name text, p_sym text, p_sh text,
                               p_px text, p_amt text, p_fee text, p_id text, p_ccy text DEFAULT 'EUR')
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(p_d::text || 'T10:00:00Z', p_d::text, 'DEFAULT', p_cat, p_typ, p_cls, p_name, p_sym, p_sh,
                             p_px, p_amt, p_fee, '', p_ccy, '', '', '', '', p_id, '', '', '', '');
$$;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_hdr  JSONB := '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]';
    v_tbl  JSONB;
    v_chat TEXT := '990000331';
    v_vo   TEXT := '990000332';
    v_r    JSONB;
    v_acct INT;
BEGIN
    UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key = 'setup_session_days';
    IF finance.fn_setup_session_cutoff() IS DISTINCT FROM now() - interval '7 days' THEN
        RAISE EXCEPTION 'FAIL [K1 Standard 7 Tage]: %', finance.fn_setup_session_cutoff(); END IF;

    v_tbl := jsonb_build_object('rows', jsonb_build_array(v_hdr,
        pg_temp.tr_row(T-400,'CASH','CUSTOMER_INPAYMENT','','','','','','5000.00','','k0'),
        pg_temp.tr_row(T-300,'TRADING','BUY','FUND','Frist ETF','IE00TESTFRI1','2.0000000000','50.00','-100.00','-1.00','k1'),
        pg_temp.tr_row(T,'CASH','CARD_TRANSACTION','','','','','','-5.00','','k2')));

    -- Einrichtung bis zur Phase Positionen, danach 3 Tage alt
    v_r := finance.fn_setup_begin(jsonb_build_object('chat_id', v_chat, 'file_id', 'kf1', 'table', v_tbl));
    IF v_r->>'phase' IS DISTINCT FROM 'cash_account' THEN RAISE EXCEPTION 'SETUP Start: %', v_r; END IF;
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', 'current_balance', 'answer', '1.234,56'));
    v_acct := (finance.fn_create_account(v_r->'card'->'params')->>'account_id')::int;
    IF v_acct IS NULL THEN RAISE EXCEPTION 'SETUP Konto: %', v_r; END IF;
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'phase' IS DISTINCT FROM 'depot' THEN RAISE EXCEPTION 'SETUP Depot: %', v_r; END IF;
    PERFORM finance.fn_create_account(jsonb_build_object('name', '__t_sc_dep__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_acct));
    UPDATE finance.setup_session SET created_at = now() - interval '3 days' WHERE chat_id = v_chat;

    -- Sitzungs-Angebot einer zweiten, ebenfalls 3 Tage alten Sitzung (Stand in der Antwort genannt)
    INSERT INTO finance.setup_session (profile, chat_id, file_id, file_hash, created_at)
    VALUES ('n26_v1', v_vo, '__t_sc_vo_file__', '__t_sc_vo_hash__', now() - interval '3 days');
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_vo, 'question_key', 'current_balance', 'answer', '1250',
             'user_message', 'Laut App 1.250 Euro.'));
    IF (v_r->>'saved')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Sitzungs-Angebot: %', v_r; END IF;

    -- ---------- Standard 7: die 3 Tage alte Sitzung gilt an allen Stellen ----------
    v_r := finance.fn_setup_next(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'phase' IS DISTINCT FROM 'positions' THEN RAISE EXCEPTION 'FAIL [G1 fn_setup_next findet die Sitzung]: %', v_r; END IF;
    v_r := finance.fn_import_positions_from_export(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'reason' IS NOT DISTINCT FROM 'The setup has no positions to stage right now.' THEN
        RAISE EXCEPTION 'FAIL [G2 fn_import_positions_from_export findet die Sitzung]: %', v_r; END IF;
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'confirm_account', 'answer', 'yes'));
    IF v_r->>'reason' IS NOT DISTINCT FROM 'There is no open first-time setup.' THEN
        RAISE EXCEPTION 'FAIL [G3 fn_setup_answer findet die Sitzung]: %', v_r; END IF;
    v_r := finance.fn_setup_reanchor(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'reason' IS NOT DISTINCT FROM 'There is no open setup with an account.' THEN
        RAISE EXCEPTION 'FAIL [G4 fn_setup_reanchor findet die Sitzung]: %', v_r; END IF;
    PERFORM finance.fn_setup_begin(jsonb_build_object('chat_id', '990000333', 'file_id', 'kf2', 'table', '{}'::jsonb));
    IF NOT EXISTS (SELECT 1 FROM finance.setup_session WHERE chat_id = v_chat) THEN
        RAISE EXCEPTION 'FAIL [G5 fn_setup_begin laesst die Sitzung stehen]'; END IF;
    RAISE NOTICE 'PASS [K1, G1-G5] Standard 7 Tage: 3 Tage alte Sitzung gilt';

    -- ---------- Wert 2: dieselbe Sitzung ist an allen Stellen abgelaufen ----------
    UPDATE core.config SET value = '2' WHERE package = 'finance' AND category = 'finance' AND key = 'setup_session_days';
    IF finance.fn_setup_session_cutoff() IS DISTINCT FROM now() - interval '2 days' THEN
        RAISE EXCEPTION 'FAIL [K2 Wert 2]: %', finance.fn_setup_session_cutoff(); END IF;
    v_r := finance.fn_setup_next(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'code' IS DISTINCT FROM 'no_open_setup' THEN RAISE EXCEPTION 'FAIL [A1 fn_setup_next]: %', v_r; END IF;
    v_r := finance.fn_import_positions_from_export(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'reason' IS DISTINCT FROM 'The setup has no positions to stage right now.' THEN
        RAISE EXCEPTION 'FAIL [A2 fn_import_positions_from_export]: %', v_r; END IF;
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_chat, 'question_key', 'confirm_account', 'answer', 'yes'));
    IF v_r->>'reason' IS DISTINCT FROM 'There is no open first-time setup.' THEN RAISE EXCEPTION 'FAIL [A3 fn_setup_answer]: %', v_r; END IF;
    v_r := finance.fn_setup_reanchor(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'reason' IS DISTINCT FROM 'There is no open setup with an account.' THEN RAISE EXCEPTION 'FAIL [A4 fn_setup_reanchor]: %', v_r; END IF;
    v_r := finance.fn_create_account(jsonb_build_object('name', '__t_sc_vo1__', 'account_type', 'cash', 'currency', 'EUR', 'bank', 'N26',
             'opening_balance', 1250, 'chat_id', v_vo, 'user_message', 'Keine Zinsen, leg es an.'));
    IF v_r->>'code' IS DISTINCT FROM 'balance_not_stated' THEN RAISE EXCEPTION 'FAIL [A5 fn_create_account nimmt das Angebot nicht]: %', v_r; END IF;
    PERFORM finance.fn_setup_begin(jsonb_build_object('chat_id', '990000334', 'file_id', 'kf3', 'table', '{}'::jsonb));
    IF EXISTS (SELECT 1 FROM finance.setup_session WHERE chat_id IN (v_chat, v_vo)) THEN
        RAISE EXCEPTION 'FAIL [A6 fn_setup_begin loescht die abgelaufenen Sitzungen]'; END IF;
    RAISE NOTICE 'PASS [K2, A1-A6] Wert 2: 3 Tage alte Sitzung an allen Stellen abgelaufen';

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

-- Gegenprobe Angebot: mit dem Standard 7 nimmt fn_create_account das Sitzungs-Angebot der 3 Tage alten Sitzung
DO $$
DECLARE
    v_vo TEXT := '990000335';
    v_r  JSONB;
BEGIN
    UPDATE core.config SET value = default_value WHERE package = 'finance' AND category = 'finance' AND key = 'setup_session_days';
    INSERT INTO finance.setup_session (profile, chat_id, file_id, file_hash, created_at)
    VALUES ('n26_v1', v_vo, '__t_sc_vo2_file__', '__t_sc_vo2_hash__', now() - interval '3 days');
    v_r := finance.fn_setup_answer(jsonb_build_object('chat_id', v_vo, 'question_key', 'current_balance', 'answer', '1250',
             'user_message', 'Laut App 1.250 Euro.'));
    IF (v_r->>'saved')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Sitzungs-Angebot: %', v_r; END IF;
    v_r := finance.fn_create_account(jsonb_build_object('name', '__t_sc_vo2__', 'account_type', 'cash', 'currency', 'EUR', 'bank', 'N26',
             'opening_balance', 1250, 'chat_id', v_vo, 'user_message', 'Keine Zinsen, leg es an.'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_r->>'value_origin' IS DISTINCT FROM 'message' THEN
        RAISE EXCEPTION 'FAIL [G6 fn_create_account nimmt das Angebot]: %', v_r; END IF;
    RAISE NOTICE 'PASS [G6] Standard 7 Tage: Sitzungs-Angebot gilt';
END $$;

ROLLBACK;
