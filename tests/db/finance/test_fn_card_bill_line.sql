-- tests/db/finance/test_fn_card_bill_line.sql
-- Ist eine Auszugszeile eine Kreditkartenabrechnung, und kennt das Konto den Absender? Werte erfunden.
BEGIN;
CREATE FUNCTION pg_temp.l(p_cp text, p_purpose text DEFAULT NULL, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object('date', '2026-02-05', 'amount', -398.20, 'counterparty', p_cp, 'purpose', p_purpose)) || p_more $$;
CREATE FUNCTION pg_temp.soll(p_case text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: ist "%", soll "%"', p_case, p_got, p_want; END IF; END $$;

DO $$
DECLARE a int; b int; r record; rp int;
  c_iban text := 'DE09000000000000000001'; c_own text := 'DE89370400440532013000';
  c_mandat jsonb := '{"creditor_id":"de98 zzz0 9999999999","mandate_ref":"kk 1"}';
BEGIN
  a := (finance.fn_create_account('{"name":"__cbl_giro__","account_type":"cash","currency":"EUR"}')->>'account_id')::int;
  b := (finance.fn_create_account(jsonb_build_object('name', '__cbl_karte__', 'account_type', 'cash', 'currency', 'EUR', 'account_number', c_own))->>'account_id')::int;

  -- (1) Wortregel
  FOR r IN SELECT * FROM (VALUES
      ('Musterbank', 'Kreditkartenabrechnung', 'ask'), ('Musterbank', 'KREDITKARTE Umsatz 01/2026', 'ask'), ('Credit Card Services', NULL, 'ask'),
      ('Sample Bank', 'creditcard statement direct debit', 'ask'), ('Musterbank', 'VISA Abrechnung Januar', 'ask'), ('Musterbank', 'Mastercard-Abrechnung', 'ask'),
      ('Musterbank', 'Amex Abrechnung', 'ask'),
      ('Musterbank', 'VISA Baumarkt Nord', NULL), ('Musterbank', 'Abrechnung Januar', NULL), ('Stromwerk Muster', 'Jahresabrechnung', NULL), ('Visagistin Abrechnung', NULL, NULL),
      ('Musterbank', 'Kreditkarte Jahrespreis', NULL), ('Musterbank', 'Kreditkartengebühr', NULL), ('Musterbank', 'KREDITKARTE GEBÜHR', NULL), ('Musterbank', 'Gebuehr Kreditkarte', NULL),
      ('Musterbank', 'Entgelt Kreditkarte', NULL), ('Musterbank', 'Visa Debit Abrechnung', NULL), ('Musterbank', 'Debitkarte Visa Abrechnung', NULL),
      ('Musterbank', 'Kreditkarte Jahresbeitrag', NULL), ('Musterbank', 'Monatsbeitrag Kreditkarte', NULL), ('Musterbank', 'Kreditkarte Monatspreis', NULL),
      ('Musterbank', 'Kreditkartenabrechnung Debitorennr. 12345', 'ask'), ('Musterbank', 'Kreditkarte Debitor 12345', 'ask'), ('Musterbank', 'Visa Debit-Card Abrechnung', NULL),
      ('Musterbank', 'Kreditkartenabrechnung Rechnungsbetrag', 'ask'),
      ('Baumarkt Nord', 'Kartenzahlung Kreditkarte', NULL)) v(cp, purpose, want) LOOP
    PERFORM pg_temp.soll('1 ' || r.cp || '/' || COALESCE(r.purpose, '-'), finance.fn_card_bill_line(a, pg_temp.l(r.cp, r.purpose)), r.want);
  END LOOP;
  -- nur Ausgaben, auch als Export-Zeile
  PERFORM pg_temp.soll('1 Gutschrift', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte', '{"amount":398.20}')), NULL);
  PERFORM pg_temp.soll('1 Export', finance.fn_card_bill_line(a, (pg_temp.l('Musterbank', 'Kreditkarte') - 'amount') || '{"kind":"cash","cash_amount":-398.20}'), 'ask');
  PERFORM pg_temp.soll('1 Art Gebuehr', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte', '{"kind":"fee"}')), NULL);

  -- (2) Gegen-IBAN eines eigenen Kontos ist ein Uebertrag
  PERFORM pg_temp.soll('2 eigenes Konto', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte', jsonb_build_object('counterparty_iban', 'DE89 3704 0044 0532 0130 00'))), NULL);

  -- (3) Absender erst nur mit Namen gefragt, dann mit Namen und IBAN
  INSERT INTO finance.card_bill_senders (account_id, keys) VALUES (a, '{name:musterbank}');
  PERFORM pg_temp.soll('3 gefragt', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte')), 'ask');
  UPDATE finance.card_bill_senders SET ask_count = 2 WHERE account_id = a;
  PERFORM pg_temp.soll('3 zweimal ohne Antwort', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte')), 'ask');
  UPDATE finance.card_bill_senders SET status = 'no', answered_at = now() WHERE account_id = a;
  PERFORM pg_temp.soll('3 nein', finance.fn_card_bill_line(a, pg_temp.l(' MUSTERBANK ', 'Kreditkarte', jsonb_build_object('counterparty_iban', c_iban))), NULL);
  UPDATE finance.card_bill_senders SET status = 'yes' WHERE account_id = a;
  PERFORM pg_temp.soll('3 ja', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte', jsonb_build_object('counterparty_iban', c_iban))), 'yes');
  PERFORM pg_temp.soll('3 ja, aber Gebuehr', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Jahrespreis Kreditkarte')), NULL);
  PERFORM pg_temp.soll('3 ja, anderer Zweck', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Depot')), NULL);
  PERFORM pg_temp.soll('3 anderes Konto', finance.fn_card_bill_line(b, pg_temp.l('Musterbank', 'Kreditkarte')), 'ask');

  -- (4) mehrere Absender passen: Mandat vor IBAN vor Name
  UPDATE finance.card_bill_senders SET status = 'no' WHERE account_id = a;
  INSERT INTO finance.card_bill_senders (account_id, keys, status, answered_at) VALUES (a, ARRAY['iban:' || c_iban], 'yes', now());
  PERFORM pg_temp.soll('4 IBAN vor Name', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte', jsonb_build_object('counterparty_iban', c_iban))), 'yes');
  INSERT INTO finance.card_bill_senders (account_id, keys, status, answered_at) VALUES (a, '{mandate:DE98ZZZ09999999999|KK1}', 'no', now());
  PERFORM pg_temp.soll('4 Mandat vor IBAN', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte', jsonb_build_object('counterparty_iban', c_iban) || c_mandat)), NULL);
  DELETE FROM finance.card_bill_senders WHERE account_id = a;
  -- ein bestaetigtes Mandat genuegt ohne das Wort Kreditkarte, ein nur gefragtes oder verneintes nicht; eine Gebuehr bleibt eine
  INSERT INTO finance.card_bill_senders (account_id, keys) VALUES (a, '{mandate:DE98ZZZ09999999999|KK1,name:musterbank}');
  PERFORM pg_temp.soll('4 Mandat gefragt, ohne Kartenwort', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Abrechnung vom 03.02.', c_mandat)), NULL);
  UPDATE finance.card_bill_senders SET status = 'yes', answered_at = now() WHERE account_id = a;
  PERFORM pg_temp.soll('4 Mandat ja, ohne Kartenwort', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Abrechnung vom 03.02.', c_mandat)), 'yes');
  PERFORM pg_temp.soll('4 Mandat ja, Beitrag', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Jahresbeitrag', c_mandat)), NULL);
  PERFORM pg_temp.soll('4 nur der Name ja, ohne Kartenwort', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Abrechnung vom 03.02.')), NULL);
  UPDATE finance.card_bill_senders SET status = 'no' WHERE account_id = a;
  PERFORM pg_temp.soll('4 Mandat nein, ohne Kartenwort', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Abrechnung vom 03.02.', c_mandat)), NULL);
  DELETE FROM finance.card_bill_senders WHERE account_id = a;

  -- (5) die Abrechnung ist schon als Zahlung geplant, der Betrag spielt keine Rolle
  rp := finance.fn_add_recurring_payment(a, -100, 'Kreditkarte Musterbank', 1::smallint, 'month', 5::smallint, '2026-01-05', '2026-01-05', NULL, NULL, NULL);
  PERFORM pg_temp.soll('5 geplanter Name', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte')), NULL);
  UPDATE finance.recurring_payments SET name = 'Monatsposten' WHERE id = rp;
  UPDATE finance.recurring_payments SET name = 'Kreditkarte Jahresbeitrag' WHERE id = rp;
  PERFORM pg_temp.soll('5 geplanter Beitrag', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte')), 'ask');
  UPDATE finance.recurring_payments SET name = 'Monatsposten' WHERE id = rp;
  PERFORM pg_temp.soll('5 ohne Bezug', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte')), 'ask');
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value) VALUES (rp, 'sepa_mandate', 'DE98ZZZ09999999999|KK1');
  PERFORM pg_temp.soll('5 geplantes Mandat', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte', c_mandat)), NULL);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value) VALUES (rp, 'counterparty_iban', c_iban);
  PERFORM pg_temp.soll('5 geplante IBAN', finance.fn_card_bill_line(a, pg_temp.l('Musterbank', 'Kreditkarte', jsonb_build_object('counterparty_iban', c_iban))), NULL);

  -- (6) Monat der Abrechnung aus dem Text
  FOR r IN SELECT * FROM (VALUES ('Kreditkartenabrechnung Januar', 1), ('Kreditkartenabrechnung März 2026', 3), ('Credit card statement March', 3), ('Kreditkarte 02/2026', 2),
      ('Kreditkarte 05.02.2026', NULL), ('Kreditkarte Januar bis Februar', NULL), ('Kreditkarte', NULL), ('Kreditkarte 13/2026', NULL)) v(t, want) LOOP
    PERFORM pg_temp.soll('6 ' || r.t, finance.fn_card_bill_month(pg_temp.l('Musterbank', r.t))::text, r.want::text);
  END LOOP;
  RAISE NOTICE 'PASS [fn_card_bill_line]';
END $$;
ROLLBACK;
