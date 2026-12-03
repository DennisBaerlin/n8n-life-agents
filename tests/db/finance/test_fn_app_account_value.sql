-- tests/db/finance/test_fn_app_account_value.sql
-- finance.fn_app_account_value: typisierter Konto-Wert der Mini-App {kind:'account', symbol, badge, name}
-- (docs/package-contract.md §3.12). Zeichen wie im Chat (finance.fn_account_emoji), ein Name, der schon mit einem
-- Listen-Zeichen beginnt, gibt sein Zeichen ab statt ein zweites zu bekommen; Kuerzel aus finance.fn_bank_initials an
-- jeder Kachel mit Bank bzw. Kreditgeber, auch wenn der Name sie schon nennt. Alle Namen erfunden.
BEGIN;
DO $$
DECLARE
  v_id int; v jsonb;
BEGIN
  v := finance.fn_app_account_value(NULL, 'cash', 'Girokonto', 'Lindenhof Kasse');
  IF v <> jsonb_build_object('kind', 'account', 'symbol', '🏦', 'badge', 'LK', 'name', 'Girokonto') THEN
    RAISE EXCEPTION 'FAIL [Standard-Zeichen + Kuerzel]: %', v; END IF;

  v := finance.fn_app_account_value('🐷', 'cash', 'Tagesgeld', 'Lindenbank eG');
  IF v->>'symbol' <> '🐷' OR v->>'badge' <> 'LI' OR v->>'name' <> 'Tagesgeld' THEN
    RAISE EXCEPTION 'FAIL [gewaehltes Zeichen]: %', v; END IF;

  v := finance.fn_app_account_value(NULL, 'stocks_depot', 'ETF-Depot', NULL);
  IF v->>'symbol' <> '📈' OR jsonb_typeof(v->'badge') <> 'null' OR NOT v ? 'badge' THEN
    RAISE EXCEPTION 'FAIL [ohne Bank kein Kuerzel, Schluessel bleibt]: %', v; END IF;

  v := finance.fn_app_account_value('🐷', 'cash', '🏠 Altkonto', NULL);
  IF v->>'symbol' <> '🏠' OR v->>'name' <> 'Altkonto' THEN
    RAISE EXCEPTION 'FAIL [Name beginnt mit Zeichen]: %', v; END IF;

  -- Name nur aus einem Listen-Zeichen: das Zeichen ist das Zeichen, der Name bleibt sichtbar
  v := finance.fn_app_account_value(NULL, 'cash', '🏠', NULL);
  IF v->>'symbol' <> '🏠' OR v->>'name' <> '🏠' THEN RAISE EXCEPTION 'FAIL [nur Zeichen im Namen]: %', v; END IF;
  -- Zeichen im Namen: kein tap, denn ein gespeichertes Zeichen wuerde vom Namen ueberdeckt (Wahl ohne Wirkung)
  IF finance.fn_app_account_value('🐷', 'cash', '🏠 Altkonto', NULL, 42) ? 'tap' THEN
    RAISE EXCEPTION 'FAIL [kein tap bei Zeichen im Namen]'; END IF;

  -- Bank steht schon im Namen -> Kuerzel trotzdem: jede Kachel mit Bank traegt es
  v := finance.fn_app_account_value(NULL, 'cash', 'Girokonto Sparkasse', 'Sparkasse Musterstadt');
  IF v->>'badge' IS DISTINCT FROM 'SM' OR v->>'name' <> 'Girokonto Sparkasse' THEN
    RAISE EXCEPTION 'FAIL [Bank im Namen]: %', v; END IF;
  v := finance.fn_app_account_value(NULL, 'cash', 'lindenbank giro', 'Lindenbank eG');
  IF v->>'badge' IS DISTINCT FROM 'LI' THEN RAISE EXCEPTION 'FAIL [Bank im Namen, klein]: %', v; END IF;
  IF finance.fn_app_account_value(NULL, 'cash', 'Bankkonto', 'Bank Muster')->>'badge' IS DISTINCT FROM 'BM' THEN
    RAISE EXCEPTION 'FAIL [Teilwort]'; END IF;
  v := finance.fn_app_account_value(NULL, 'cash', 'Girokonto', 'GmbH & Co. KG');
  IF jsonb_typeof(v->'badge') <> 'null' THEN RAISE EXCEPTION 'FAIL [nur Rechtsform -> kein Kuerzel]: %', v; END IF;

  -- Kredit: Kreditgeber als Bank, auch eine Person, auch wenn der Kreditname ihn nennt
  v := finance.fn_app_account_value(NULL, 'loan', 'Autokredit', 'Oma Muster');
  IF v->>'symbol' <> '🧾' OR v->>'badge' <> 'OM' OR v->>'name' <> 'Autokredit' THEN
    RAISE EXCEPTION 'FAIL [Kredit]: %', v; END IF;
  v := finance.fn_app_account_value(NULL, 'loan', 'Eichenbank Kredit', 'Eichenbank');
  IF v->>'badge' IS DISTINCT FROM 'EI' THEN RAISE EXCEPTION 'FAIL [Kreditgeber im Namen]: %', v; END IF;

  IF (SELECT provolatile FROM pg_proc
       WHERE oid = 'finance.fn_app_account_value(text,finance.account_type,text,text,integer)'::regprocedure) <> 'i' THEN
    RAISE EXCEPTION 'FAIL [IMMUTABLE]'; END IF;
  INSERT INTO finance.accounts (name, account_type, currency, status, emoji, bank)
    VALUES ('__ref_konto__', 'cash', 'EUR', 'active', '🚗', 'Oma Muster') RETURNING id INTO v_id;
  IF finance.fn_app_account_ref(v_id) IS DISTINCT FROM finance.fn_app_account_value('🚗', 'cash', '__ref_konto__', 'Oma Muster')
     OR finance.fn_app_account_ref(-1) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [fn_app_account_ref]: %', finance.fn_app_account_ref(v_id); END IF;
  IF finance.fn_app_bank_row(' Eichenbank ') IS DISTINCT FROM jsonb_build_object('label',
       core.fn_ui_tpl('finance.app.accounts.d_bank'), 'value', 'Eichenbank')
     OR finance.fn_app_bank_row(NULL) IS NOT NULL OR finance.fn_app_bank_row('GmbH & Co. KG') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [fn_app_bank_row]: %', finance.fn_app_bank_row(' Eichenbank '); END IF;
  RAISE NOTICE 'PASS fn_app_account_value';
END $$;
ROLLBACK;
