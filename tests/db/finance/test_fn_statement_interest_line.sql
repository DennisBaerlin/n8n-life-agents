-- ============================================================
-- test_fn_statement_interest_line -- Zinszeile der Bank (kind interest) im Monats-Check
--   Die Bank kennzeichnet die Zeile als Zins (Trade-Republic-Export INTEREST_PAYMENT ohne Wertpapier): sie ist Zins mit
--   dem Bankbetrag, auch wenn er vom erwarteten Zins abweicht (fn_statement_match Stufe B ohne Betrags-Toleranz), schliesst
--   das offene Zins-Vorkommen und nennt die Abweichung (matched.interest_deviation, Karte "Anderer Betrag als geplant").
--   Ohne offenes Vorkommen: generische Zinseinnahme (kind interest_income, interest_period_end NULL) statt Rest.
--   Gedruckter Auszug (kind NULL, nur "zins" im Text) behaelt die 5-%-Toleranz. Werte erfunden, Daten relativ zu heute.
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.zl_row(p_d date, p_amt numeric, p_id text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(p_d::text || 'T10:00:00Z', p_d::text, 'DEFAULT', 'CASH', 'INTEREST_PAYMENT', '', '', '', '',
                             '', p_amt::text, '', '', 'EUR', '', '', '', 'Zinsen', p_id, '', '', '', '');
$$;
CREATE FUNCTION pg_temp.zl_file(p_name text, p_balance numeric, p_rows jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('source', 'file', 'account_name', p_name, 'closing_balance', p_balance::text,
        'table', jsonb_build_object('rows', jsonb_build_array('["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb) || p_rows));
$$;

-- ---------- Zinszeile mit abweichendem Betrag: Zins, Vorkommen zu, Abweichung als Hinweis ----------
DO $$
DECLARE
    T       DATE := core.fn_today();
    v_due   DATE := CASE WHEN extract(day FROM T - 10) <= 28 THEN T - 10 ELSE T - 13 END;
    v_res   JSONB;
    v_id    INT;
    v_exp   NUMERIC;
    v_p     JSONB;
    v_prep  JSONB;
    v_m     JSONB;
    v_app   JSONB;
BEGIN
    v_res := finance.fn_create_account(jsonb_build_object('name', '__t_zl_tr__', 'account_type', 'cash', 'currency', 'EUR',
                 'bank', 'Trade Republic', 'opening_balance', 8000, 'opening_balance_date', (T - 60)::text,
                 'interest_rate', 3.25, 'interest_credit_unit', 'month', 'interest_credit_day_of_month', extract(day FROM v_due)::int,
                 'interest_auto_post', false, 'interest_valid_from', (v_due - interval '1 month')::date::text));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP account: %', v_res; END IF;
    v_id := (v_res->>'account_id')::int;
    IF NOT EXISTS (SELECT 1 FROM finance.fn_interest_due_open(T) o WHERE o.account_id = v_id AND o.period_end = v_due) THEN
        RAISE EXCEPTION 'SETUP: kein offenes Zins-Vorkommen am %: %', v_due,
            (SELECT jsonb_agg(to_jsonb(o)) FROM finance.fn_interest_due_open(T) o WHERE o.account_id = v_id);
    END IF;
    v_exp := finance.fn_interest_amount_due(v_id, v_due);
    IF v_exp < 19 THEN RAISE EXCEPTION 'SETUP: erwarteter Zins % (Abweichung zu 17,40 waere zu klein)', v_exp; END IF;

    -- gedruckter Auszug (kind NULL, "Zinsen" im Text): 5-%-Toleranz bleibt
    v_res := finance.fn_statement_match(v_id, T - 60, T - 1, jsonb_build_array(
                 jsonb_build_object('date', v_due, 'amount', 17.40, 'purpose', 'Zinsen')));
    IF jsonb_array_length(v_res->'matched') <> 0 THEN RAISE EXCEPTION 'FAIL [Z1 gedruckt, Abweichung > 5 %%: offen]: %', v_res; END IF;
    v_res := finance.fn_statement_match(v_id, T - 60, T - 1, jsonb_build_array(
                 jsonb_build_object('date', v_due, 'amount', v_exp, 'purpose', 'Zinsen')));
    IF jsonb_array_length(v_res->'matched') <> 1 OR v_res->'matched'->0->>'kind' <> 'interest' THEN
        RAISE EXCEPTION 'FAIL [Z1 gedruckt, Betrag passt: Zins]: %', v_res;
    END IF;
    RAISE NOTICE 'PASS [Z1 gedruckter Auszug behaelt die Toleranz]';

    -- Bank-Export: die Bank sagt Zins, der Betrag weicht ab -> Zins mit dem Bankbetrag
    v_p := pg_temp.zl_file('__t_zl_tr__', 8017.40, jsonb_build_array(pg_temp.zl_row(v_due, 17.40, 'zl-1')));
    v_prep := finance.fn_statement_prepare(v_p);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Z2 prepare ok]: %', v_prep; END IF;
    v_m := v_prep->'matched'->0;
    IF jsonb_array_length(v_prep->'matched') <> 1 OR v_m->>'kind' <> 'interest'
       OR (v_m->>'interest_period_end')::date <> v_due OR (v_m->>'amount')::numeric <> 17.40
       OR (v_m->>'expected')::numeric <> v_exp OR (v_m->>'interest_deviation')::numeric <> 17.40 - v_exp THEN
        RAISE EXCEPTION 'FAIL [Z2 Zins mit Bankbetrag + Abweichung]: %', v_prep->'matched';
    END IF;
    IF (v_prep->>'unmatched_in')::numeric <> 0 OR (v_prep->>'lump')::numeric <> 0
       OR v_prep->>'rest_kind' = 'unexplained_in' THEN
        RAISE EXCEPTION 'FAIL [Z3 kein unerklaerter Eingang]: in % lump % kind %', v_prep->>'unmatched_in', v_prep->>'lump', v_prep->>'rest_kind';
    END IF;
    -- Karte: Zeile unter "Anderer Betrag als geplant", Name als Text-Key (nie der Code-Name "interest")
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') c WHERE c->>'label' = 'finance.label.statement_changed')
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') c
                      WHERE c->'value'->>'value' = 'finance.tpl.statement_changed_row'
                        AND c->'value'->'params'->'name'->>'value' = 'finance.label.interest'
                        AND (c->'value'->'params'->'planned'->>'value')::numeric = v_exp)
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') c WHERE c->'value'->'params'->>'name' = 'interest') THEN
        RAISE EXCEPTION 'FAIL [Z4 Karte nennt die Abweichung]: %', v_prep->'card_lines';
    END IF;
    RAISE NOTICE 'PASS [Z2-Z4 Zinszeile mit Abweichung ist Zins]';

    v_app := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true OR (v_app->>'balance_after')::numeric <> 8017.40
       OR (v_app->>'unmatched_in')::numeric <> 0 OR (v_app->>'booked_count')::int <> 1 THEN
        RAISE EXCEPTION 'FAIL [Z5 apply]: %', v_app;
    END IF;
    IF (SELECT count(*) FROM finance.transactions WHERE account_id = v_id AND category = 'interest'
          AND interest_period_end = v_due AND amount = 17.40) <> 1
       OR EXISTS (SELECT 1 FROM finance.fn_interest_due_open(T) o WHERE o.account_id = v_id AND o.period_end = v_due) THEN
        RAISE EXCEPTION 'FAIL [Z6 Vorkommen mit Bankbetrag gebucht und zu]';
    END IF;
    RAISE NOTICE 'PASS [Z5-Z6 Buchung schliesst das Zins-Vorkommen]';
END $$;

-- ---------- Zinszeile ohne offenes Vorkommen (Konto ohne Zins-Kondition): generische Zinseinnahme ----------
DO $$
DECLARE
    T       DATE := core.fn_today();
    v_res   JSONB;
    v_id    INT;
    v_p     JSONB;
    v_prep  JSONB;
    v_app   JSONB;
BEGIN
    v_res := finance.fn_create_account(jsonb_build_object('name', '__t_zl_plain__', 'account_type', 'cash', 'currency', 'EUR',
                 'bank', 'Trade Republic', 'opening_balance', 1000, 'opening_balance_date', (T - 20)::text));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP account: %', v_res; END IF;
    v_id := (v_res->>'account_id')::int;
    v_p := pg_temp.zl_file('__t_zl_plain__', 1012, jsonb_build_array(pg_temp.zl_row(T - 5, 12, 'zl-2')));
    v_prep := finance.fn_statement_prepare(v_p);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(v_prep->'matched') <> 1
       OR v_prep->'matched'->0->>'kind' <> 'interest_income' OR (v_prep->'matched'->0->>'amount')::numeric <> 12
       OR v_prep->'matched'->0->>'interest_period_end' IS NOT NULL
       OR (v_prep->>'unmatched_in')::numeric <> 0 OR (v_prep->>'lump')::numeric <> 0 THEN
        RAISE EXCEPTION 'FAIL [Z7 generische Zinseinnahme statt Rest]: %', v_prep;
    END IF;
    v_app := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true OR (v_app->>'balance_after')::numeric <> 1012 OR (v_app->>'booked_count')::int <> 1
       OR (SELECT count(*) FROM finance.transactions WHERE account_id = v_id AND category = 'interest'
             AND interest_period_end IS NULL AND amount = 12 AND transaction_date = T - 5
             AND bank_statement_id = (v_app->>'statement_id')::int) <> 1
       OR EXISTS (SELECT 1 FROM finance.transactions WHERE account_id = v_id AND category = 'reconciliation') THEN
        RAISE EXCEPTION 'FAIL [Z8 gebucht als Zinseinnahme, kein Rest]: %', v_app;
    END IF;
    RAISE NOTICE 'PASS [Z7-Z8 Zinszeile ohne Vorkommen = Zinseinnahme]';
END $$;

-- ---------- Spaete Zinszeile, Bankdatum im bestaetigten Zeitraum: die Abgleich-Sperre der freien Buchung (der Weg dieser
-- Zeile) trifft den Import nicht, er bucht sie nach dem Schnitt ----------
DO $$
DECLARE
    T       DATE := core.fn_today();
    v_res   JSONB;
    v_id    INT;
    v_p     JSONB;
    v_prep  JSONB;
    v_app   JSONB;
BEGIN
    v_res := finance.fn_create_account(jsonb_build_object('name', '__t_zl_late__', 'account_type', 'cash', 'currency', 'EUR',
                 'bank', 'Trade Republic', 'opening_balance', 1000, 'opening_balance_date', (T - 20)::text));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP account: %', v_res; END IF;
    v_id := (v_res->>'account_id')::int;
    v_p := pg_temp.zl_file('__t_zl_late__', 1012, jsonb_build_array(pg_temp.zl_row(T - 8, 12, 'zl-3')));
    v_prep := finance.fn_statement_prepare(v_p);
    v_app := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP erster Export: % / %', v_prep, v_app; END IF;
    -- ein erster Export endet immer gestern: den Abgleich auf heute-3 zurueckdatieren
    UPDATE finance.bank_statements SET period_end = T - 3 WHERE id = (v_app->>'statement_id')::int;
    UPDATE finance.accounts SET last_reconciled_at = T - 3 WHERE id = v_id;

    v_res := finance.fn_book_transaction(jsonb_build_object('account_id', v_id, 'amount', 5, 'direction', 'inflow',
                 'category', 'interest', 'transaction_date', (T - 5)::text));
    IF v_res->>'code' IS DISTINCT FROM 'reconciled' THEN RAISE EXCEPTION 'SETUP Sperre aktiv: %', v_res; END IF;

    v_p := pg_temp.zl_file('__t_zl_late__', 1017, jsonb_build_array(
               pg_temp.zl_row(T - 8, 12, 'zl-3'), pg_temp.zl_row(T - 5, 5, 'zl-4')));
    v_prep := finance.fn_statement_prepare(v_p);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true OR (v_prep->>'late_count')::int <> 1
       OR jsonb_array_length(v_prep->'matched') <> 1 OR v_prep->'matched'->0->>'kind' <> 'interest_income'
       OR (v_prep->'matched'->0->>'line_date')::date <> T - 2 THEN
        RAISE EXCEPTION 'FAIL [Z8a spaete Zinszeile auf den Tag nach dem Schnitt]: %', v_prep;
    END IF;
    v_app := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true OR (v_app->>'balance_after')::numeric <> 1017
       OR (SELECT count(*) FROM finance.transactions WHERE account_id = v_id AND category = 'interest'
             AND amount = 5 AND transaction_date = T - 2) <> 1
       OR EXISTS (SELECT 1 FROM finance.transactions WHERE account_id = v_id AND category = 'reconciliation') THEN
        RAISE EXCEPTION 'FAIL [Z8b apply trotz Abgleich-Sperre]: %', v_app;
    END IF;
    RAISE NOTICE 'PASS [Z8a-Z8b spaete Zinszeile: Import bucht trotz Abgleich-Sperre]';
END $$;

-- ---------- Erste Periode nach valid_from (Monatsende): angebrochene Periode ab valid_from, dann voller Monat ----------
DO $$
DECLARE
    v_res JSONB;
    v_id  INT;
BEGIN
    v_res := finance.fn_create_account(jsonb_build_object('name', '__t_zl_first__', 'account_type', 'cash', 'currency', 'EUR',
                 'opening_balance', 8000, 'opening_balance_date', '2026-03-01',
                 'interest_rate', 3.25, 'interest_credit_unit', 'month', 'interest_credit_day_of_month', -1,
                 'interest_day_count_convention', 'ACT/365', 'interest_valid_from', '2026-03-17'));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP account: %', v_res; END IF;
    v_id := (v_res->>'account_id')::int;
    IF finance.fn_interest_effective_period_start(v_id, '2026-03-31') <> '2026-03-17'
       OR finance.fn_interest_amount_due(v_id, '2026-03-31') <> round(8000 * 0.0325 * 14 / 365, 2)
       OR finance.fn_interest_effective_period_start(v_id, '2026-04-30') <> '2026-03-31'
       OR finance.fn_interest_amount_due(v_id, '2026-04-30') <> round(8000 * 0.0325 * 30 / 365, 2) THEN
        RAISE EXCEPTION 'FAIL [Z9 erste Periode ab valid_from]: ps1 % due1 % ps2 % due2 %',
            finance.fn_interest_effective_period_start(v_id, '2026-03-31'), finance.fn_interest_amount_due(v_id, '2026-03-31'),
            finance.fn_interest_effective_period_start(v_id, '2026-04-30'), finance.fn_interest_amount_due(v_id, '2026-04-30');
    END IF;
    RAISE NOTICE 'PASS [Z9 angebrochene erste Periode, Folgeperiode voll]';
END $$;
ROLLBACK;
