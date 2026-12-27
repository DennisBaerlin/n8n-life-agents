-- ============================================================
-- test_bank_statement_after_period -- Datei-Import mit Zeilen vom Importtag: der Ausgang trennt die zwei Tage
--   fn_apply_bank_statement (source:'file', N26-Profil, App-Kontostand des Owners). Der Zeitraum endet gestern, die
--   Zeile von heute bucht erst der naechste Export. Der Ausgang muss beide Tage nennen, damit das Modell nie den
--   gebuchten Stand (gestern) mit der Owner-Zahl (heute) vergleicht: period_end (schon im Ausgang der Kette),
--   balance_at_period_end = bestaetigter Stand, after_period = Summe der Datei-Zeilen danach (DB-Rechnung der Prepare).
--   Die App-Zahl selbst kommt nicht zurueck (kein Echo einer Eingabe). Gedruckter Auszug: beide Felder NULL (test_bank_statement B1).
--   Werte erfunden, Daten relativ zu core.fn_today().
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.n26_row(p_d date, p_partner text, p_type text, p_amt text)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(p_d::text, p_d::text, p_partner, '', p_type, '', 'Hauptkonto', p_amt, '', '', '');
$$;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_hdr  JSONB := '["Booking Date","Value Date","Partner Name","Partner Iban","Type","Payment Reference","Account Name","Amount (EUR)","Original Amount","Original Currency","Exchange Rate"]';
    v_acc  INT;
    v_p    JSONB;
    v_prep JSONB;
    v_app  JSONB;
BEGIN
    v_acc := (finance.fn_create_account(jsonb_build_object('name', '__t_ap_n26__', 'account_type', 'cash', 'currency', 'EUR',
                 'bank', 'N26', 'opening_balance', 1000, 'opening_balance_date', (T - 20)::text))->>'account_id')::int;
    IF v_acc IS NULL THEN RAISE EXCEPTION 'SETUP account'; END IF;

    -- Zeitraum heute-19..gestern: -30 -> Stand gestern 970; heute -10 (Importtag) -> die App zeigt 960
    v_p := jsonb_build_object('source', 'file', 'account_name', '__t_ap_n26__', 'closing_balance', '960,00',
                              'table', jsonb_build_object('rows', jsonb_build_array(v_hdr) || jsonb_build_array(
                                  pg_temp.n26_row(T - 10, 'Baeckerei Test', 'Presentment', '-30.00'),
                                  pg_temp.n26_row(T, 'Kiosk Heute', 'Presentment', '-10.00'))));

    v_prep := finance.fn_statement_prepare(v_p);
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true OR (v_prep->>'closing_balance')::numeric <> 970
       OR (v_prep->>'after_period')::numeric <> -10 THEN
        RAISE EXCEPTION 'FAIL [AP1 Vorschau: Stand gestern 970, Zeile von heute -10]: %', v_prep;
    END IF;

    -- Vorn steht, was nach dem Buchen gespeichert ist, danach die Buchungen und zuletzt, was von heute noch fehlt; sonst verspricht die Karte 960
    IF (SELECT jsonb_agg(jsonb_build_array(c->>'label', COALESCE(c->'params'->'amount'->>'value', c->>'value')) ORDER BY o)
          FROM jsonb_array_elements(v_prep->'card_lines') WITH ORDINALITY x(c, o)
         WHERE (c->>'detail')::boolean IS NOT TRUE AND c->>'label' IN ('finance.label.statement_new_balance', 'finance.label.statement_after_period', 'finance.label.statement_owner_balance', 'finance.label.statement_open', 'finance.label.statement_everything_else'))
       IS DISTINCT FROM '[["finance.label.statement_new_balance","970.00"],["finance.label.statement_everything_else","-30.00"],["finance.label.statement_after_period","-10.00"],["finance.label.statement_owner_balance","960.00"]]'::jsonb THEN
        RAISE EXCEPTION 'FAIL [AP1b Karte: 970 bis gestern, -10 von heute]: %', v_prep->'card_lines';
    END IF;

    v_app := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [AP2 apply]: %', v_app; END IF;
    -- Bestand: gebuchter Stand heute = Stand gestern (die Zeile von heute ist nicht gebucht)
    IF (v_app->>'balance_after')::numeric IS DISTINCT FROM 970 THEN
        RAISE EXCEPTION 'FAIL [AP3 balance_after = 970]: %', v_app->>'balance_after';
    END IF;
    -- Stand am period_end und die Zeilen danach im Ausgang, jede Zahl aus der DB
    IF (v_app->>'balance_at_period_end')::numeric IS DISTINCT FROM 970 THEN
        RAISE EXCEPTION 'FAIL [AP4 balance_at_period_end = 970]: %', v_app->>'balance_at_period_end';
    END IF;
    IF (v_app->>'after_period')::numeric IS DISTINCT FROM -10 THEN
        RAISE EXCEPTION 'FAIL [AP5 after_period = -10]: %', v_app->>'after_period';
    END IF;
    IF v_app ? 'owner_balance' THEN
        RAISE EXCEPTION 'FAIL [AP6 kein Echo der App-Zahl]: %', v_app->>'owner_balance';
    END IF;
    IF v_app#>>'{report,0,key}' IS DISTINCT FROM 'finance.note.statement_done_today' OR (v_app#>>'{report,0,params,amount,value}')::numeric IS DISTINCT FROM -10 THEN
        RAISE EXCEPTION 'FAIL [AP7 Antwort erklaert den Unterschied zur App]: %', v_app->'report';
    END IF;
    -- Den Einkauf von heute hat die Person schon selbst eingetragen: nichts fehlt, also weder Zeile noch Zusatz
    v_acc := (finance.fn_create_account(jsonb_build_object('name', '__t_ap_hand__', 'account_type', 'cash', 'currency', 'EUR',
                 'bank', 'N26', 'opening_balance', 1000, 'opening_balance_date', (T - 20)::text))->>'account_id')::int;
    PERFORM finance.fn_book_transaction(jsonb_build_object('account_id', v_acc, 'amount', 10, 'direction', 'outflow', 'category', 'other',
                 'description', 'Kiosk', 'transaction_date', T::text));
    v_p := v_p || '{"account_name":"__t_ap_hand__"}';
    v_prep := finance.fn_statement_prepare(v_p);
    IF (v_prep->>'after_period')::numeric IS DISTINCT FROM -10 OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') c
         WHERE (c->>'detail')::boolean IS NOT TRUE AND c->>'label' = 'finance.label.statement_after_period') THEN
        RAISE EXCEPTION 'FAIL [AP8 Karte: von heute fehlt nichts]: %', v_prep;
    END IF;
    v_app := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'balance_after')::numeric IS DISTINCT FROM 960 OR v_app#>>'{report,0,key}' IS DISTINCT FROM 'finance.note.statement_done' THEN
        RAISE EXCEPTION 'FAIL [AP9 schon eingetragen, Stand 960]: % %', v_app->>'balance_after', v_app->'report';
    END IF;
    -- Heute bestaetigte Miete, laut Bank von gestern: Start 1000 - 300 = 700 bis gestern, heute -10 -> die App zeigt 690; Karte und Antwort sagen dasselbe
    v_acc := (finance.fn_create_account(jsonb_build_object('name', '__t_ap_rent__', 'account_type', 'cash', 'currency', 'EUR',
                 'bank', 'N26', 'opening_balance', 1000, 'opening_balance_date', (T - 20)::text))->>'account_id')::int;
    PERFORM finance.fn_create_recurring_payment(jsonb_build_object('name', '__t_ap_miete__', 'account_id', v_acc, 'direction', 'expense',
                 'amount', 300, 'schedule_unit', 'month', 'first_payment_date', T::text));
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',
                 (SELECT id FROM finance.recurring_payments WHERE name = '__t_ap_miete__'), 'due_date', T::text));
    IF (SELECT balance FROM finance.account_balances WHERE account_id = v_acc) IS DISTINCT FROM 700 THEN RAISE EXCEPTION 'SETUP Miete'; END IF;
    v_p := jsonb_build_object('source', 'file', 'account_name', '__t_ap_rent__', 'closing_balance', '690,00',
                              'table', jsonb_build_object('rows', jsonb_build_array(v_hdr) || jsonb_build_array(
                                  pg_temp.n26_row(T - 1, '__t_ap_miete__', 'Direct Debit', '-300.00'),
                                  pg_temp.n26_row(T, 'Kiosk Heute', 'Presentment', '-10.00'))));
    v_prep := finance.fn_statement_prepare(v_p);
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_prep->'card_lines') c WHERE (c->>'detail')::boolean IS NOT TRUE
                    AND c->>'label' = 'finance.label.statement_after_period') THEN
        RAISE EXCEPTION 'FAIL [AP10 Karte nennt die -10 von heute]: %', v_prep;
    END IF;
    v_app := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
    IF (v_app->>'balance_after')::numeric IS DISTINCT FROM 700 OR v_app#>>'{report,0,key}' IS DISTINCT FROM 'finance.note.statement_done_today' OR (v_app#>>'{report,0,params,amount,value}')::numeric IS DISTINCT FROM -10 THEN
        RAISE EXCEPTION 'FAIL [AP11 Antwort 700, -10, 690]: % %', v_app->>'balance_after', v_app->'report';
    END IF;
    RAISE NOTICE 'PASS [AP1-AP11 Datei-Import trennt Stand gestern und Zeilen von heute]';
END $$;
ROLLBACK;
