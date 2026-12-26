-- tests/db/finance/test_prop_statement_shares_vs_holding.sql
-- Eigenschafts-Test: fn_statement_write_shares (genaue Stueckzahl der Bank) gegen die lesenden Seiten Bestand, Einstand, Kontostand.
--   S1 Bestand danach = vorher + Summe (neu - alt); Kontostand und Kaufkosten (Stueck x Durchschnittspreis, ohne Verkauf) bleiben
--   S2 zuruecknehmen(schreiben(x)) = x: Bestand, Durchschnittspreis, Stueck und Schaetz-Kennzeichen je Buchung
--   S3 fiele der Bestand unter null, kommt ein Grund zurueck und nichts aendert sich, in beiden Richtungen
--   S4 fn_statement_replace_shares gibt ok genau dann, wenn kein gerundeter Verkauf an der Position haengt und der Bestand an keinem Tag
--      unter null faellt (bis auf eine letzte Stelle je Zugang), hier Tag fuer Tag nachgerechnet; mit ok geht auch das Schreiben
-- Zufaellige Kaeufe (1 bis 4, mit und ohne Schaetzung) x Verkauf (keiner, ein Teil, alles). Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.snap(p_cash int, p_depot int) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('saldo', finance.fn_get_balance(p_cash),
    'bestand', (SELECT jsonb_agg(jsonb_build_array(h.shares, h.average_purchase_price) ORDER BY h.id) FROM finance.depot_holdings h WHERE h.account_id = p_depot),
    'tx', (SELECT jsonb_agg(jsonb_build_array(t.id, t.shares, t.shares_estimated, t.amount) ORDER BY t.id)
           FROM finance.transactions t WHERE t.account_id = p_cash));
$f$;

DO $$
DECLARE
  v_cash INT; v_depot INT; v_h INT; v_r JSONB; v_ch JSONB; v_s0 JSONB; v_s1 JSONB; v_grund TEXT; v_n INT; v_st NUMERIC; v_neu NUMERIC;
  v_delta NUMERIC; v_vor NUMERIC; v_nach NUMERIC; v_avg0 NUMERIC; v_avg1 NUMERIC; v_art INT; v_ja INT := 0; v_nein INT := 0; v_undo_nein INT := 0;
BEGIN
  PERFORM setseed(0.4);
  FOR i IN 1..120 LOOP
    BEGIN
      v_cash := (finance.fn_create_account('{"name":"__t_psh_cash__","account_type":"cash","currency":"EUR","opening_balance":"5000"}')->>'account_id')::int;
      v_depot := (finance.fn_create_account(jsonb_build_object('name', '__t_psh_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR',
                    'settlement_id', v_cash))->>'account_id')::int;
      v_ch := '[]'; v_n := 1 + floor(random() * 4)::int; v_art := i % 3;
      FOR k IN 1..v_n LOOP
        v_st := round((0.2 + random() * 3)::numeric, 2);
        v_r := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_cash, 'quote_currency', 'EUR',
                 'isin', 'IE00TESTULM1', 'name', 'Ulmen ETF', 'shares', v_st::text, 'price_per_share', 100));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Kauf: %', v_r; END IF;
        UPDATE finance.transactions SET shares_estimated = (k % 2 = 0) WHERE id = (v_r->>'buy_tx_id')::int;
        v_neu := round(v_st + ((random() - 0.5) * 0.1)::numeric, 6);
        v_ch := v_ch || jsonb_build_object('transaction_id', (v_r->>'buy_tx_id')::int, 'old', v_st, 'new', v_neu, 'estimated', k % 2 = 0);
      END LOOP;
      SELECT id, shares INTO v_h, v_vor FROM finance.depot_holdings WHERE account_id = v_depot;
      IF v_art > 0 THEN
        v_r := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_cash, 'holding_id', v_h, 'quote_currency', 'EUR', 'price_per_share', 110,
                 'shares', (CASE WHEN v_art = 1 THEN round(v_vor / 2, 2) ELSE v_vor END)::text));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Verkauf: %', v_r; END IF;
      END IF;
      v_s0 := pg_temp.snap(v_cash, v_depot);
      SELECT shares, average_purchase_price INTO v_vor, v_avg0 FROM finance.depot_holdings WHERE id = v_h;
      SELECT sum((c->>'new')::numeric - (c->>'old')::numeric) INTO v_delta FROM jsonb_array_elements(v_ch) c;

      v_grund := finance.fn_statement_write_shares(v_ch);
      v_s1 := pg_temp.snap(v_cash, v_depot);
      IF (v_grund IS NOT NULL) IS DISTINCT FROM (v_vor + v_delta < 0) THEN RAISE EXCEPTION 'FAIL S3 %: Bestand % Aenderung %, Grund %', i, v_vor, v_delta, v_grund; END IF;
      IF v_grund IS NOT NULL THEN
        v_nein := v_nein + 1;
        IF v_s1 IS DISTINCT FROM v_s0 THEN RAISE EXCEPTION 'FAIL S3 % trotz Ablehnung geaendert: % / %', i, v_s0, v_s1; END IF;
      ELSE
        v_ja := v_ja + 1;
        SELECT shares, average_purchase_price INTO v_nach, v_avg1 FROM finance.depot_holdings WHERE id = v_h;
        IF v_nach IS DISTINCT FROM v_vor + v_delta OR v_s1->'saldo' IS DISTINCT FROM v_s0->'saldo' THEN
          RAISE EXCEPTION 'FAIL S1 %: Bestand % statt %, Saldo % / %', i, v_nach, v_vor + v_delta, v_s0->'saldo', v_s1->'saldo'; END IF;
        IF v_art = 0 AND abs(v_nach * v_avg1 - v_vor * v_avg0) > 0.01 THEN
          RAISE EXCEPTION 'FAIL S1 % Kaufkosten: % statt %', i, v_nach * v_avg1, v_vor * v_avg0; END IF;
        IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_ch) c JOIN finance.transactions t ON t.id = (c->>'transaction_id')::int WHERE t.shares_estimated) THEN
          RAISE EXCEPTION 'FAIL S1 % noch als geschaetzt gekennzeichnet', i; END IF;
        -- Rueckweg: moeglich, solange der alte Bestand reicht
        IF finance.fn_statement_write_shares(v_ch, true) IS NOT NULL OR pg_temp.snap(v_cash, v_depot) IS DISTINCT FROM v_s0 THEN
          RAISE EXCEPTION 'FAIL S2 %: % statt %', i, pg_temp.snap(v_cash, v_depot), v_s0; END IF;
        -- alles mit der neuen Zahl verkauft: der Rueckweg geht nur noch, wenn die alte Zahl mindestens so hoch war
        IF v_nach > 0 AND v_delta <> 0 THEN
          PERFORM finance.fn_statement_write_shares(v_ch);
          v_r := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_cash, 'holding_id', v_h, 'quote_currency', 'EUR', 'price_per_share', 110, 'shares', v_nach::text));
          IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Verkauf danach: %', v_r; END IF;
          v_s1 := pg_temp.snap(v_cash, v_depot);
          v_grund := finance.fn_statement_write_shares(v_ch, true);
          IF (v_grund IS NOT NULL) IS DISTINCT FROM (v_delta > 0) OR (v_grund IS NOT NULL AND pg_temp.snap(v_cash, v_depot) IS DISTINCT FROM v_s1) THEN
            RAISE EXCEPTION 'FAIL S3 % Rueckweg nach Verkauf: Aenderung %, Grund %', i, v_delta, v_grund; END IF;
          v_undo_nein := v_undo_nein + (v_grund IS NOT NULL)::int;
        END IF;
      END IF;
      RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL;
    END;
  END LOOP;
  IF v_ja < 40 OR v_nein < 10 OR v_undo_nein < 10 THEN RAISE EXCEPTION 'FAIL zu wenig Faelle: % ja, % nein, % Rueckweg nein', v_ja, v_nein, v_undo_nein; END IF;
  RAISE NOTICE 'PASS S1-S3 (% geschrieben, % abgelehnt, % Rueckwege abgelehnt)', v_ja, v_nein, v_undo_nein;
END $$;

DO $$
DECLARE
  v_cash INT; v_depot INT; v_h INT; v_r JSONB; v_pairs JSONB; v_lines JSONB; v_out JSONB; v_tage JSONB; v_st NUMERIC; v_bank NUMERIC; v_rund BOOLEAN; v_zug INT;
  v_tag DATE; v_soll BOOLEAN; v_ist BOOLEAN; v_alt NUMERIC; v_neu NUMERIC; v_summe NUMERIC; v_paar BOOLEAN; v_ja INT := 0; v_nein INT := 0; v_tief INT := 0; z JSONB; d DATE;
BEGIN
  PERFORM setseed(0.7);
  FOR i IN 1..200 LOOP
    BEGIN
      v_cash := (finance.fn_create_account('{"name":"__t_psh_cash__","account_type":"cash","currency":"EUR","opening_balance":"9000"}')->>'account_id')::int;
      v_depot := (finance.fn_create_account(jsonb_build_object('name', '__t_psh_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR',
                    'settlement_id', v_cash))->>'account_id')::int;
      v_pairs := '[]'; v_lines := '[]'; v_tage := '[]'; v_rund := false; v_zug := 0; v_summe := 0; v_h := NULL;
      -- 2 bis 5 Bewegungen, je Tag eine: Kauf (gerundet eingetragen), Verkauf von Hand (genau, gerundet oder ohne Zeile in der Datei), Verkauf der Datei
      FOR k IN 1..2 + floor(random() * 4)::int LOOP
        v_tag := core.fn_today() - 20 + k;
        IF k = 1 OR random() < 0.45 THEN
          v_bank := round((0.2 + random())::numeric, 8); v_st := round(v_bank, 2);
          v_r := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_cash, 'quote_currency', 'EUR',
                   'isin', 'IE00TESTULM1', 'name', 'Ulmen ETF', 'shares', v_st::text, 'price_per_share', 100, 'transaction_date', v_tag));
          IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Kauf: %', v_r; END IF;
          v_pairs := v_pairs || jsonb_build_object('transaction_id', v_r->'buy_tx_id', 'row_no', k, 'shares', v_bank);
          v_lines := v_lines || jsonb_build_object('row_no', k, 'kind', 'buy', 'isin', 'IE00TESTULM1', 'date', v_tag, 'shares', v_bank);
          v_tage := v_tage || jsonb_build_object('d', v_tag, 'alt', v_st, 'neu', v_bank);
          v_zug := v_zug + 1; v_summe := v_summe + v_bank;
          SELECT id INTO v_h FROM finance.depot_holdings WHERE account_id = v_depot;
        ELSE
          SELECT shares INTO v_alt FROM finance.depot_holdings WHERE id = v_h;
          CONTINUE WHEN v_alt <= 0.02 OR v_summe <= 0.02;
          v_bank := CASE WHEN random() < 0.5 THEN v_summe ELSE round(v_summe / 2, 8) END;   -- alles oder die Haelfte
          IF random() < 0.5 THEN   -- von Hand
            v_st := CASE WHEN random() < 0.4 THEN LEAST(v_bank, v_alt) ELSE LEAST(round(v_bank, 2), v_alt) END; v_paar := random() < 0.6;
            v_r := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_cash, 'holding_id', v_h, 'quote_currency', 'EUR', 'price_per_share', 110, 'shares', v_st::text, 'transaction_date', v_tag));
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Verkauf: %', v_r; END IF;
            v_tage := v_tage || jsonb_build_object('d', v_tag, 'alt', -v_st, 'neu', -v_st);
            IF v_paar THEN
              v_pairs := v_pairs || jsonb_build_object('transaction_id', v_r->'sell_tx_id', 'row_no', k, 'shares', v_bank);
              v_lines := v_lines || jsonb_build_object('row_no', k, 'kind', 'sell', 'isin', 'IE00TESTULM1', 'date', v_tag, 'shares', v_bank);
              v_rund := v_rund OR v_st <> v_bank;
            END IF;
            v_summe := v_summe - v_st;
          ELSE                      -- bucht erst die Datei; die Bank rundet ihre Summe auf ihre Weise
            v_bank := v_bank + (floor(random() * 3)::int - 1) * 0.00000001;
            v_lines := v_lines || jsonb_build_object('row_no', k, 'kind', 'sell', 'isin', 'IE00TESTULM1', 'date', v_tag, 'shares', v_bank);
            v_tage := v_tage || jsonb_build_object('d', v_tag, 'alt', -v_bank, 'neu', -v_bank);
            v_summe := v_summe - v_bank;
          END IF;
        END IF;
      END LOOP;
      -- Bestand am Ende jedes Tages mit den neuen Zahlen; ein Tag, der schon vorher nicht aufging, zaehlt nur, wenn er schlechter wird
      v_soll := NOT v_rund;
      FOR d IN SELECT DISTINCT (e->>'d')::date FROM jsonb_array_elements(v_tage) e LOOP
        SELECT sum((e->>'alt')::numeric), sum((e->>'neu')::numeric) INTO v_alt, v_neu FROM jsonb_array_elements(v_tage) e WHERE (e->>'d')::date <= d;
        IF v_neu < -v_zug * 0.00000001 AND v_neu < v_alt THEN
          v_soll := false; v_tief := v_tief + (NOT v_rund)::int; END IF;
      END LOOP;
      v_out := finance.fn_statement_replace_shares(v_cash, v_pairs, v_lines);
      SELECT bool_and((e->>'ok')::boolean) INTO v_ist FROM jsonb_array_elements(v_out) e;
      IF v_ist IS NOT NULL THEN
        IF v_ist IS DISTINCT FROM v_soll THEN RAISE EXCEPTION 'FAIL S4 %: ok %, nachgerechnet % (gerundeter Verkauf %): %', i, v_ist, v_soll, v_rund, v_tage; END IF;
        IF v_ist AND finance.fn_statement_write_shares(v_out) IS NOT NULL THEN RAISE EXCEPTION 'FAIL S4 %: ok, aber nicht schreibbar: %', i, v_tage; END IF;
        v_ja := v_ja + v_ist::int; v_nein := v_nein + (NOT v_ist)::int;
      END IF;
      RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL;
    END;
  END LOOP;
  IF v_ja < 40 OR v_nein < 20 OR v_tief < 5 THEN RAISE EXCEPTION 'FAIL zu wenig Faelle: % ja, % nein, davon % wegen des Bestands', v_ja, v_nein, v_tief; END IF;
  RAISE NOTICE 'PASS S4 (% ja, % nein, davon % wegen des Bestands)', v_ja, v_nein, v_tief;
END $$;
ROLLBACK;
