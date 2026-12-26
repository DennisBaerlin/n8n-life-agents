-- ============================================================
-- test_fn_book_corporate_action -- Split, Zusammenlegung mit Barausgleich, wertlos, Abspaltung; Ablehnungen; Storno
--   Werte erfunden.
-- ============================================================
BEGIN;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_set  INT;
    v_dep  INT;
    v_h    INT;
    v_n    INT;
    v_r    JSONB;
    v_x    RECORD;
    v_bal  NUMERIC;
    v_buy  JSONB;
BEGIN
    v_set := (finance.fn_create_account('{"name":"__t_ca_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
    v_dep := (finance.fn_create_account(jsonb_build_object('name', '__t_ca_dep__', 'account_type', 'stocks_depot',
                 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_buy := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTAA1', 'symbol', 'MUSA', 'name', 'Muster AG',
                 'shares', '10', 'price_per_share', '100', 'price_currency_confirmed', true, 'transaction_date', (T - 40)::text));
    v_h := (v_buy->>'holding_id')::int;
    v_bal := finance.fn_get_balance(v_set);

    -- CA1 Split 10:1: 100 Stueck zu 10, Konto unveraendert, eine Buchung mit Gruppe
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', (T - 20)::text));
    SELECT shares, average_purchase_price AS avg, isin, name INTO v_x FROM finance.depot_holdings WHERE id = v_h;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_x.shares <> 100 OR v_x.avg <> 10 OR finance.fn_get_balance(v_set) <> v_bal
       OR (v_r->>'shares_before')::numeric <> 10 OR (v_r->>'shares_after')::numeric <> 100 OR (v_r->>'avg_before')::numeric <> 100
       OR (v_r->>'avg_after')::numeric <> 10 OR (v_r->>'settlement_change')::numeric <> 0 OR (v_r->>'settlement_balance')::numeric <> v_bal
       OR (v_r->>'fraction_shares')::numeric <> 0 OR v_r->>'cash_tx_id' IS NOT NULL OR (v_r->>'holding_id')::int <> v_h OR v_r->>'kind' <> 'split'
       OR v_r->'effective'->>'action_date' <> (T - 20)::text
       OR NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.id = (v_r->>'transaction_id')::int AND t.amount = 0 AND t.shares = 90
                      AND t.group_id = (v_r->>'group_id')::uuid AND t.category::text = 'corporate_action' AND t.account_id = v_set)
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_r->'card_lines') l WHERE l->>'value' = 'finance.note.corporate_price_follows') THEN
        RAISE EXCEPTION 'FAIL [CA1 Split 10:1]: % %', v_r, v_x; END IF;

    -- CA2 nie doppelt, auch mit anderem Verhaeltnis und anderem Tag
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '5', 'ratio_old', '1', 'action_date', (T - 10)::text));
    IF v_r->>'code' IS DISTINCT FROM 'already_booked' OR (SELECT count(*) FROM finance.corporate_actions WHERE holding_id = v_h) <> 1 THEN
        RAISE EXCEPTION 'FAIL [CA2 doppelt]: %', v_r; END IF;

    -- CA3 Kauf und Verkauf nach dem Split laufen in neuen Stuecken; CA4 Barausgleich 1:4 mit 2,5 -> 2 Stueck
    v_r := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_set, 'holding_id', v_h, 'shares', '50', 'price_per_share', '12',
               'price_currency_confirmed', true, 'transaction_date', (T - 5)::text));
    SELECT shares, average_purchase_price AS avg INTO v_x FROM finance.depot_holdings WHERE id = v_h;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_x.shares <> 50 OR v_x.avg <> 10 THEN
        RAISE EXCEPTION 'FAIL [CA3 Verkauf nach Split]: % %', v_r, v_x; END IF;

    v_buy := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTBB9', 'symbol', 'MUSB', 'name', 'Muster Bau AG',
                 'shares', '10', 'price_per_share', '100', 'price_currency_confirmed', true, 'transaction_date', (T - 40)::text));
    v_n := (v_buy->>'holding_id')::int;
    v_bal := finance.fn_get_balance(v_set);
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_n, 'kind', 'split', 'ratio_new', '1', 'ratio_old', '4', 'cash_amount', '200', 'action_date', (T - 3)::text));
    SELECT shares, average_purchase_price AS avg INTO v_x FROM finance.depot_holdings WHERE id = v_n;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_x.shares <> 2 OR v_x.avg <> 400 OR finance.fn_get_balance(v_set) <> v_bal + 200
       OR (v_r->>'settlement_change')::numeric <> 200 OR (v_r->>'fraction_shares')::numeric <> 0.5
       OR (SELECT count(*) FROM finance.transactions t WHERE t.group_id = (v_r->>'group_id')::uuid) <> 2
       OR NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.id = (v_r->>'cash_tx_id')::int AND t.category::text = 'sell' AND t.shares = -0.5 AND t.amount = 200) THEN
        RAISE EXCEPTION 'FAIL [CA4 Zusammenlegung mit Barausgleich]: % %', v_r, v_x; END IF;

    -- CA5 ein Storno nimmt alles zurueck
    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', (v_r->>'cash_tx_id')::int));
    SELECT shares, average_purchase_price AS avg INTO v_x FROM finance.depot_holdings WHERE id = v_n;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_x.shares <> 10 OR v_x.avg <> 100 OR finance.fn_get_balance(v_set) <> v_bal
       OR EXISTS (SELECT 1 FROM finance.corporate_actions WHERE holding_id = v_n) THEN
        RAISE EXCEPTION 'FAIL [CA5 Storno]: % %', v_r, v_x; END IF;

    -- CA5b ein Betrag als echte Zahl behaelt seinen Wert, auch mit drei Nachkommastellen
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_n, 'kind', 'split', 'ratio_new', '1', 'ratio_old', '4', 'cash_amount', 1.250, 'action_date', (T - 3)::text));
    IF (v_r->>'settlement_change')::numeric IS DISTINCT FROM 1.25 OR (v_r->'effective'->>'ratio_old')::numeric IS DISTINCT FROM 4 THEN RAISE EXCEPTION 'FAIL [CA5b Betrag als Zahl]: %', v_r; END IF;
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', (v_r->>'cash_tx_id')::int));

    -- CA6 ohne Betrag bleibt das Bruchstueck, die Karte sagt es
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_n, 'kind', 'split', 'ratio_new', '1', 'ratio_old', '4', 'action_date', (T - 3)::text));
    IF (v_r->>'shares_after')::numeric <> 2.5 OR (v_r->>'fraction_shares')::numeric <> 0.5
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_r->'card_lines') l WHERE l->>'value' = 'finance.note.corporate_fraction') THEN
        RAISE EXCEPTION 'FAIL [CA6 Bruchstueck]: %', v_r; END IF;

    -- CA7 wertlos: 0 Stueck, kein Geld; ein spaeterer Kauf startet neu
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_n, 'kind', 'write_off', 'action_date', (T - 1)::text));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'shares_after')::numeric <> 0 OR finance.fn_get_balance(v_set) <> v_bal THEN
        RAISE EXCEPTION 'FAIL [CA7 wertlos]: %', v_r; END IF;
    v_buy := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTBB9', 'symbol', 'MUSB', 'name', 'Muster Bau AG',
                 'shares', '1', 'price_per_share', '3', 'price_currency_confirmed', true, 'transaction_date', T::text));
    IF (v_buy->>'avg_purchase_price')::numeric IS DISTINCT FROM 3 THEN
        RAISE EXCEPTION 'FAIL [CA7b Kauf nach wertlos]: %', v_buy; END IF;

    -- CA8 Abspaltung: neue Position mit Einstand 0, die alte unveraendert
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'spin_off', 'new_shares', '2,5', 'new_name', 'Muster Tochter AG',
               'new_isin', 'DE000TESTCC7', 'action_date', (T - 2)::text));
    SELECT shares, average_purchase_price AS avg, isin, symbol, name INTO v_x FROM finance.depot_holdings WHERE id = (v_r->>'holding_id')::int;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'holding_id')::int = v_h OR v_x.shares <> 2.5 OR v_x.avg <> 0 OR v_x.isin <> 'DE000TESTCC7'
       OR v_x.symbol <> 'DE000TESTCC7' OR v_x.name <> 'Muster Tochter AG'
       OR (SELECT average_purchase_price FROM finance.depot_holdings WHERE id = v_h) <> 10
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_r->'card_lines') l WHERE l->>'value' = 'finance.note.corporate_spin_off_cost') THEN
        RAISE EXCEPTION 'FAIL [CA8 Abspaltung]: % %', v_r, v_x; END IF;
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'spin_off', 'ratio_new', '1', 'ratio_old', '4', 'new_name', 'Muster Tochter AG',
               'new_isin', 'DE000TESTCC7', 'action_date', (T - 2)::text));
    IF v_r->>'code' IS DISTINCT FROM 'already_booked' THEN RAISE EXCEPTION 'FAIL [CA8b Abspaltung doppelt]: %', v_r; END IF;
    RAISE NOTICE 'PASS [CA1-CA8]';
END $$;
ROLLBACK;

BEGIN;
DO $$
DECLARE
    T     DATE := core.fn_today();
    v_set INT;
    v_dep INT;
    v_h   INT;
    v_r   JSONB;
    v_c   RECORD;
    v_base JSONB;
BEGIN
    v_set := (finance.fn_create_account('{"name":"__t_cb_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
    v_dep := (finance.fn_create_account(jsonb_build_object('name', '__t_cb_dep__', 'account_type', 'stocks_depot',
                 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_h := (finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTAA1', 'symbol', 'MUSA', 'name', 'Muster AG',
                 'shares', '10', 'price_per_share', '100', 'price_currency_confirmed', true, 'transaction_date', (T - 10)::text))->>'holding_id')::int;
    PERFORM finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_set, 'holding_id', v_h, 'shares', '6', 'price_per_share', '100',
                 'price_currency_confirmed', true, 'transaction_date', (T - 2)::text));
    v_base := jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '2', 'ratio_old', '1', 'action_date', (T - 5)::text);
    -- jede Ablehnung laesst alles, wie es war
    FOR v_c IN SELECT * FROM (VALUES
        ('invalid_kind',    '{"kind":"merger"}'::jsonb),
        ('date_missing',    '{"action_date":""}'),
        ('invalid_date',    jsonb_build_object('action_date', (T + 1)::text)),
        ('ratio_missing',   '{"ratio_old":""}'),
        ('ratio_missing',   '{"ratio_new":"0"}'),
        (NULL,              '{"ratio_new":"viele"}'),
        ('price_ambiguous', '{"ratio_new":"1.000"}'),
        ('price_ambiguous', '{"kind":"spin_off","ratio_new":"","ratio_old":"","new_shares":"1.500","new_name":"Muster Tochter AG","new_isin":"DE000TESTCC7"}'),
        ('ratio_unchanged', '{"ratio_new":"1"}'),
        ('invalid_isin',    '{"new_isin":"DE12"}'),
        ('isin_missing',    '{"kind":"isin_change","ratio_new":"","ratio_old":""}'),
        ('isin_unchanged',  '{"kind":"isin_change","ratio_new":"","ratio_old":"","new_isin":"de000testaa1"}'),
        ('no_shares',       jsonb_build_object('action_date', (T - 10)::text)),
        ('invalid_cash',    '{"cash_amount":"20"}'),
        ('invalid_cash',    '{"ratio_new":"1","ratio_old":"3","cash_amount":"-5"}'),
        ('later_sales',     '{"ratio_new":"1"}'::jsonb || '{"ratio_old":"2"}'::jsonb),
        ('later_sales',     '{"kind":"write_off"}'),
        ('shares_missing',  '{"kind":"spin_off","ratio_new":"","ratio_old":"","new_name":"Muster Tochter AG","new_isin":"DE000TESTCC7"}'),
        ('shares_missing',  '{"kind":"spin_off","new_shares":"3","new_name":"Muster Tochter AG","new_isin":"DE000TESTCC7"}'),
        ('name_missing',    '{"kind":"spin_off","new_isin":"DE000TESTCC7"}'),
        ('name_missing',    '{"kind":"spin_off","new_name":"Muster Tochter AG"}'),
        ('isin_unchanged',  '{"kind":"spin_off","new_name":"Muster Tochter AG","new_isin":"DE000TESTAA1"}')) AS c(code, patch) LOOP
        v_r := finance.fn_book_corporate_action(v_base || v_c.patch);
        IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM v_c.code OR COALESCE(v_r->>'reason', '') = ''
           OR EXISTS (SELECT 1 FROM finance.corporate_actions c JOIN finance.depot_holdings h ON h.id = c.holding_id WHERE h.account_id = v_dep)
           OR (SELECT count(*) FROM finance.depot_holdings WHERE account_id = v_dep) <> 1 THEN
            RAISE EXCEPTION 'FAIL [CB % %]: %', v_c.code, v_c.patch, v_r; END IF;
    END LOOP;
    RAISE NOTICE 'PASS [CB Ablehnungen]';
END $$;

-- ---------- CB Grenzfaelle ----------
CREATE FUNCTION pg_temp.gleich(p_was text, ist text, soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF ist IS DISTINCT FROM soll THEN RAISE EXCEPTION 'FAIL [%]: soll %, ist %', p_was, soll, ist; END IF;
    RAISE NOTICE 'PASS [%]', p_was;
END $$;
SELECT finance.fn_create_account('{"name":"__t_cb_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'ok';
-- neues Depot je Fall; Kauf in alten Stuecken
CREATE FUNCTION pg_temp.depot(k text) RETURNS int LANGUAGE sql AS $$
    SELECT (finance.fn_create_account(jsonb_build_object('name', '__t_cb_' || k || '__', 'account_type', 'stocks_depot', 'currency', 'EUR',
               'settlement_id', (SELECT id FROM finance.accounts WHERE name = '__t_cb_set__')))->>'account_id')::int $$;
CREATE FUNCTION pg_temp.kauf(p_dep int, p_vor int, p_stk text, p_preis numeric, p_isin text DEFAULT 'DE000TESTAA1') RETURNS int LANGUAGE sql AS $$
    SELECT (finance.fn_book_stock_buy(jsonb_build_object('depot_id', p_dep, 'settlement_id', (SELECT settlement_account_id FROM finance.accounts WHERE id = p_dep), 'isin', p_isin,
               'symbol', right(p_isin, 6), 'name', 'Muster ' || right(p_isin, 3), 'shares', p_stk, 'price_per_share', p_preis, 'price_currency_confirmed', true,
               'transaction_date', (core.fn_today() - p_vor)::text))->>'holding_id')::int $$;
CREATE FUNCTION pg_temp.tu(p_h int, p_vor int, p jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_book_corporate_action(p || jsonb_build_object('holding_id', p_h, 'action_date', (core.fn_today() - p_vor)::text)) $$;
CREATE FUNCTION pg_temp.stand(p_h int) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(isin, symbol) || ' ' || trim_scale(shares) || ' zu ' || trim_scale(round(average_purchase_price, 4)) FROM finance.depot_holdings WHERE id = p_h $$;
CREATE FUNCTION pg_temp.weg(p_tx int) RETURNS text LANGUAGE sql AS $$ SELECT COALESCE(r->>'reason', 'weg') FROM finance.fn_void_transaction(jsonb_build_object('transaction_id', p_tx)) r $$;
DO $$
DECLARE T date := core.fn_today(); d int; h int; h2 int; v jsonb; x int; v_w text;
BEGIN
    -- CB1 zwei Toechter derselben Mutter binnen Tagen sind zwei Abspaltungen; dieselbe noch einmal nicht, auch nicht ohne ISIN
    h := pg_temp.kauf(pg_temp.depot('1'), 40, '10', 100);
    v := pg_temp.tu(h, 6, '{"kind":"spin_off","new_shares":"2","new_isin":"DE000TESTCC7","new_name":"Tochter Eins"}');
    PERFORM pg_temp.gleich('CB1 erste Tochter', v->>'ok', 'true');
    v := pg_temp.tu(h, 4, '{"kind":"spin_off","new_shares":"3","new_isin":"DE000TESTDD5","new_name":"Tochter Zwei"}');
    PERFORM pg_temp.gleich('CB1 zweite Tochter', COALESCE(v->>'code', v->>'shares_after'), '3.00000000');
    v := pg_temp.tu(h, 3, '{"kind":"spin_off","new_shares":"3","new_isin":"DE000TESTDD5","new_name":"Tochter Zwei"}');
    PERFORM pg_temp.gleich('CB1 noch einmal', v->>'code', 'already_booked');
    v := pg_temp.tu(h, 3, '{"kind":"spin_off","new_shares":"3","new_symbol":"TOZW","new_name":"Tochter Zwei"}');
    PERFORM pg_temp.gleich('CB1 ohne ISIN', v->>'code', 'already_booked');

    -- CB2 Stuecke mit altem Kaufdatum, erst nach dem Split eingetragen: vielleicht schon neue
    h := pg_temp.kauf(pg_temp.depot('2'), 40, '100', 10);
    v := pg_temp.tu(h, 6, '{"kind":"split","ratio_new":"10","ratio_old":"1"}');
    PERFORM pg_temp.gleich('CB2 Hinweis', (SELECT l->'params'->'shares'->>'value' FROM jsonb_array_elements(v->'card_lines') l WHERE l->>'value' = 'finance.note.corporate_entered_later'), '100.00000000');
    PERFORM pg_temp.weg((v->>'transaction_id')::int);
    UPDATE finance.transactions SET created_at = now() - interval '39 days' WHERE holding_id = h;
    v := pg_temp.tu(h, 6, '{"kind":"split","ratio_new":"10","ratio_old":"1"}');
    PERFORM pg_temp.gleich('CB2 davor eingetragen: kein Hinweis', (v->>'ok') || (v->'card_lines' @> '[{"value":"finance.note.corporate_entered_later"}]')::text, 'truefalse');

    -- CB3 unter der neuen ISIN schon gekauft: der genannte Weg fuehrt ans Ziel
    d := pg_temp.depot('3'); h := pg_temp.kauf(d, 40, '10', 100); h2 := pg_temp.kauf(d, 5, '2', 110, 'DE000TESTBB9');
    v := pg_temp.tu(h, 6, '{"kind":"isin_change","new_isin":"DE000TESTBB9"}');
    x := (SELECT id FROM finance.transactions WHERE holding_id = h2);
    PERFORM pg_temp.gleich('CB3 abgelehnt, mit Weg', (v->>'code') || ' ' || (v->>'transaction_ids') || ' ' || (v->>'reason' LIKE '%transaction id ' || x || '%tool_delete_holding%')::text, 'isin_taken [' || x || '] true');
    PERFORM pg_temp.gleich('CB3 Kauf zurueck', pg_temp.weg(x), 'weg');
    PERFORM pg_temp.gleich('CB3 Position weg', finance.fn_delete_holding(jsonb_build_object('holding_id', h2))->>'ok', 'true');
    PERFORM pg_temp.gleich('CB3 Kennung', pg_temp.tu(h, 6, '{"kind":"isin_change","new_isin":"DE000TESTBB9"}')->>'ok', 'true');
    PERFORM pg_temp.gleich('CB3 Kauf neu: dieselbe Position', (pg_temp.kauf(d, 5, '2', 110, 'DE000TESTBB9') = h) || ' ' || pg_temp.stand(h), 'true DE000TESTBB9 12 zu 101.6667');

    -- dort wurde schon zusammengelegt, mit Geld fuer das Bruchstueck: ein Vorgang, eine Nummer, und der Weg geht ohne Fehlschritt auf
    d := pg_temp.depot('3b'); h := pg_temp.kauf(d, 40, '10', 100); h2 := pg_temp.kauf(d, 20, '15', 10, 'DE000TESTBB9');
    PERFORM pg_temp.tu(h2, 15, '{"kind":"split","ratio_new":"1","ratio_old":"10","cash_amount":"50"}');
    v := pg_temp.tu(h, 6, '{"kind":"isin_change","new_isin":"DE000TESTBB9"}');
    PERFORM pg_temp.gleich('CB3 je Vorgang eine Nummer', (v->>'code') || ' ' || jsonb_array_length(v->'transaction_ids'), 'isin_taken 2');
    PERFORM pg_temp.gleich('CB3 alle Schritte', (SELECT string_agg(pg_temp.weg(i::int), ' ' ORDER BY o) FROM jsonb_array_elements_text(v->'transaction_ids') WITH ORDINALITY AS q(i, o)), 'weg weg');
    PERFORM pg_temp.gleich('CB3 leere Position weg', finance.fn_delete_holding(jsonb_build_object('holding_id', h2))->>'ok', 'true');

    -- CB4 wertlos am Tag eines Splits und eines Kaufs: nichts bleibt uebrig, wie die Karte sagt
    h := pg_temp.kauf(pg_temp.depot('4'), 40, '10', 100);
    PERFORM pg_temp.tu(h, 6, '{"kind":"split","ratio_new":"10","ratio_old":"1"}'), pg_temp.kauf((SELECT account_id FROM finance.depot_holdings WHERE id = h), 6, '5', 12);
    v_w := pg_temp.stand(h);
    v := pg_temp.tu(h, 6, '{"kind":"write_off"}');
    PERFORM pg_temp.gleich('CB4 wertlos', COALESCE(v->>'code', (v->>'shares_before') || ' ' || (v->>'shares_after')) || ' ' || split_part(pg_temp.stand(h), ' ', 2), '105.00000000 0.00000000 0');
    PERFORM pg_temp.gleich('CB4 zurueck', pg_temp.weg((v->>'transaction_id')::int) || ' ' || pg_temp.stand(h), 'weg ' || v_w);
    -- danach wieder gekauft: der alte Einstand zaehlt nicht mit
    v := pg_temp.tu(h, 6, '{"kind":"write_off"}');
    PERFORM pg_temp.kauf((SELECT account_id FROM finance.depot_holdings WHERE id = h), 2, '4', 3);
    PERFORM pg_temp.gleich('CB4 Neukauf', pg_temp.stand(h), 'DE000TESTAA1 4 zu 3');
END $$;
ROLLBACK;
