-- tests/db/finance/test_fn_account_label_of.sql
-- finance.fn_account_label_of / fn_account_label_by_name: Anzeige eines Kontos aus Id bzw. Name. Namen erfunden.
BEGIN;
DO $$
DECLARE v_a int; v_b int; v_old int;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, emoji) VALUES ('__lo_giro__', 'cash', 'EUR', 'active', '🐷') RETURNING id INTO v_a;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__lo_p2p__', 'p2p', 'EUR', 'active') RETURNING id INTO v_b;
  INSERT INTO finance.accounts (name, account_type, currency, status, emoji) VALUES ('__lo_zu__', 'cash', 'EUR', 'closed', '🌴') RETURNING id INTO v_old;

  IF finance.fn_account_label_of(v_a) <> '🐷 __lo_giro__' THEN RAISE EXCEPTION 'FAIL [of: gewaehltes Zeichen] %', finance.fn_account_label_of(v_a); END IF;
  IF finance.fn_account_label_of(v_b) <> '🤝 __lo_p2p__' THEN RAISE EXCEPTION 'FAIL [of: Ersatz je Art]'; END IF;
  IF finance.fn_account_label_of(v_old) <> '🌴 __lo_zu__' THEN RAISE EXCEPTION 'FAIL [of: geschlossenes Konto]'; END IF;
  IF finance.fn_account_label_of(-1, 'roh') <> 'roh' THEN RAISE EXCEPTION 'FAIL [of: ohne Konto Ersatzwert]'; END IF;
  IF finance.fn_account_label_of(NULL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [of: NULL]'; END IF;
  RAISE NOTICE 'PASS [1] fn_account_label_of';

  IF finance.fn_account_label_by_name('__lo_giro__') <> '🐷 __lo_giro__' THEN RAISE EXCEPTION 'FAIL [by_name: Treffer]'; END IF;
  IF finance.fn_account_label_by_name('__lo_zu__') <> '__lo_zu__' THEN RAISE EXCEPTION 'FAIL [by_name: nur aktive]'; END IF;
  IF finance.fn_account_label_by_name('🐷 __lo_giro__') <> '🐷 __lo_giro__' THEN RAISE EXCEPTION 'FAIL [by_name: Label bleibt]'; END IF;
  IF finance.fn_account_label_by_name(NULL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [by_name: NULL]'; END IF;
  RAISE NOTICE 'PASS [2] fn_account_label_by_name';
END $$;
ROLLBACK;
