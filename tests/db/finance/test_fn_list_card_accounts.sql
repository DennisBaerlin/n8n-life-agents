-- tests/db/finance/test_fn_list_card_accounts.sql
-- finance.fn_list_card_accounts(p) — Liste „Konten“ (Listen-Karte v1, §3.13), auf dem Fixture-Haushalt.
--   1) Haushalts-Zeilen = genau finance.fn_app_accounts_listed (die eine Konten-Regel), Kinder-Konten derselben Arten in
--      der Gruppe kids; keine Depots, keine Kreditkonten, kein geschlossenes Konto.
--   2) Zeile: Zeichen = fn_account_emoji, Wert = Saldo in Kontowaehrung; Inhaber leer -> „gemeinsam“, nie der Festtext.
--   3) Kopfzeile „{n} Konten“ (alle Zeilen), Note „zusammen {sum} (ohne Kinder)“ = Summe balance_eur der Haushalts-Zeilen.
--   4) Fremdwaehrungs-Konto ohne Kurs -> Zeile in Kontowaehrung, Note entfaellt.
--   5) Partner = Owner; Kind/Gast -> forbidden.
--   6) Bargeld-Konto (wallet) steht unter Konten und zaehlt in die Summe.
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
\ir ../../util/util_app_household.sql
DO $$
DECLARE
  v_owner text := (SELECT id FROM pg_temp.app_fx WHERE key = 'p_owner');
  r jsonb; v_rows jsonb; v_kids jsonb; v_names text[]; v_want text[]; v_sum numeric; v_row jsonb;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__lca_zu__', 'cash', 'EUR', 'closed');

  r := finance.fn_list_card_accounts(jsonb_build_object('person_id', v_owner));
  IF (r->>'ok') IS DISTINCT FROM 'true' OR (r->>'v')::int <> 1 THEN RAISE EXCEPTION 'FAIL [0] %', r; END IF;
  SELECT g->'rows' INTO v_rows FROM jsonb_array_elements(r->'card'->'groups') g WHERE g->>'key' = 'accounts';
  SELECT g->'rows' INTO v_kids FROM jsonb_array_elements(r->'card'->'groups') g WHERE g->>'key' = 'kids';

  SELECT array_agg(x->>'name' ORDER BY x->>'name') INTO v_names FROM jsonb_array_elements(v_rows) x;
  SELECT array_agg(a.name ORDER BY a.name) INTO v_want FROM finance.accounts a WHERE a.id IN (SELECT finance.fn_app_accounts_listed(v_owner));
  IF v_names IS DISTINCT FROM v_want THEN RAISE EXCEPTION 'FAIL [1] Haushalt % <> %', v_names, v_want; END IF;
  SELECT array_agg(x->>'name' ORDER BY x->>'name') INTO v_names FROM jsonb_array_elements(v_kids) x;
  IF v_names IS DISTINCT FROM ARRAY['Taschengeld Lea', 'Taschengeld Tom'] THEN RAISE EXCEPTION 'FAIL [1] Kinder %', v_names; END IF;
  IF r::text LIKE '%Depot%' OR r::text LIKE '%__lca_zu__%' OR r::text ~ '"name": "Kredit' THEN RAISE EXCEPTION 'FAIL [1] Depot/geschlossen/Kredit gezeigt'; END IF;
  RAISE NOTICE 'PASS [1] Auswahl';

  SELECT x INTO v_row FROM jsonb_array_elements(v_rows) x WHERE x->>'name' = 'Gemeinschaftskonto';
  IF v_row->>'symbol' IS DISTINCT FROM finance.fn_account_emoji(NULL, 'cash')
     OR (v_row->'value'->>'value')::numeric IS DISTINCT FROM (SELECT balance FROM finance.account_overview WHERE name = 'Gemeinschaftskonto')
     OR NOT (v_row->'detail' @> jsonb_build_array(core.fn_ui_tpl('core.list.joint'))) OR v_row::text LIKE '%Haushalt%' THEN
    RAISE EXCEPTION 'FAIL [2] Zeile: %', v_row;
  END IF;
  RAISE NOTICE 'PASS [2] Zeile';

  IF (r->'card'->'headline'->'params'->'n'->>'value')::int <> jsonb_array_length(v_rows) + jsonb_array_length(v_kids)
     OR r->'card'->'headline'->>'value' IS DISTINCT FROM 'finance.list.count.account_other' THEN
    RAISE EXCEPTION 'FAIL [3] Kopfzeile: %', r->'card'->'headline';
  END IF;
  SELECT sum(balance_eur) INTO v_sum FROM finance.account_overview WHERE id IN (SELECT finance.fn_app_accounts_listed(v_owner));
  IF r->'card'->'headline_note'->>'value' IS DISTINCT FROM 'core.list.without_kids'
     OR (r->'card'->'headline_note'->'params'->'note'->'params'->'sum'->>'value')::numeric <> v_sum THEN
    RAISE EXCEPTION 'FAIL [3] Note % (Summe %)', r->'card'->'headline_note', v_sum;
  END IF;
  RAISE NOTICE 'PASS [3] Kopfzeile';

  IF finance.fn_list_card_accounts(jsonb_build_object('person_id', (SELECT id FROM pg_temp.app_fx WHERE key = 'p_partner')))->'card'
       IS DISTINCT FROM r->'card'
     OR finance.fn_list_card_accounts(jsonb_build_object('person_id', (SELECT id FROM pg_temp.app_fx WHERE key = 'p_lea')))->>'code' IS DISTINCT FROM 'forbidden'
     OR finance.fn_list_card_accounts(jsonb_build_object('person_id', (SELECT id FROM pg_temp.app_fx WHERE key = 'p_guest')))->>'code' IS DISTINCT FROM 'forbidden' THEN
    RAISE EXCEPTION 'FAIL [5] Rolle';
  END IF;
  RAISE NOTICE 'PASS [5] Rolle';

  -- 6) Bargeld (wallet, gemeinsam): eigene Zeile mit Konto-Zeichen, zaehlt in die Summe (fn_app_accounts_listed fuehrt den
  --    Typ nicht, die Liste nimmt ihn ausdruecklich auf).
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__lca_bargeld__', 'wallet', 'EUR', 'active');
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
    SELECT id, 60, CURRENT_DATE, 'other', 'Startbetrag' FROM finance.accounts WHERE name = '__lca_bargeld__';
  r := finance.fn_list_card_accounts(jsonb_build_object('person_id', v_owner));
  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') g, jsonb_array_elements(g->'rows') x
   WHERE g->>'key' = 'accounts' AND x->>'name' = '__lca_bargeld__';
  IF v_row IS NULL OR v_row->>'symbol' IS DISTINCT FROM finance.fn_account_emoji(NULL, 'wallet')
     OR (v_row->'value'->>'value')::numeric <> 60 OR (v_row->>'kid')::boolean THEN
    RAISE EXCEPTION 'FAIL [6] Bargeld-Zeile: %', v_row;
  END IF;
  IF (r->'card'->'headline_note'->'params'->'note'->'params'->'sum'->>'value')::numeric IS DISTINCT FROM v_sum + 60 THEN
    RAISE EXCEPTION 'FAIL [6] Bargeld nicht in der Summe: % (erwartet %)', r->'card'->'headline_note', v_sum + 60;
  END IF;
  RAISE NOTICE 'PASS [6] Bargeld in Liste und Summe';

  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__lca_chf__', 'cash', 'CHF', 'active');
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
    SELECT id, 50, CURRENT_DATE, 'other', 'Startbetrag' FROM finance.accounts WHERE name = '__lca_chf__';
  r := finance.fn_list_card_accounts(jsonb_build_object('person_id', v_owner));
  IF r->'card'->'headline_note' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [4] Summe trotz Kurs-Luecke: %', r->'card'->'headline_note'; END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups'->0->'rows') x WHERE x->>'name' = '__lca_chf__';
  IF v_row->'value'->>'currency' IS DISTINCT FROM 'CHF' OR (v_row->'value'->>'value')::numeric <> 50 THEN RAISE EXCEPTION 'FAIL [4] Zeile: %', v_row; END IF;
  RAISE NOTICE 'PASS [4] Fremdwaehrung';
END $$;
ROLLBACK;
