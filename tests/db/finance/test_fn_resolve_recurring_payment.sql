-- tests/db/finance/test_fn_resolve_recurring_payment.sql
-- Testet fn_resolve_recurring_payment: 1 / 0 / >1 Treffer (active-only); Ketten ohne gespeicherten Namen ueber den
--   Anzeige-Namen in jeder Katalog-Sprache und den nackten Bezugsnamen
BEGIN;

DO $$
DECLARE
  v_res JSONB; v_acct INT; v_id1 INT; v_id INT; v_count INT;
BEGIN
  SELECT finance.fn_create_account('{"name":"__zrp_acct__","account_type":"cash"}'::jsonb) INTO v_res;
  v_acct := (v_res->>'account_id')::int;

  -- zwei aktive 'Gehalt' (Ambiguitaet) + ein eindeutiges 'Miete'
  SELECT finance.fn_create_recurring_payment(jsonb_build_object('name','__zrp_dup__','account_id',v_acct,'direction','income','amount',3000,'schedule_unit','month','first_payment_date','2026-01-01')) INTO v_res;
  -- Bestandspaar (vor der Namenssperre in fn_create_recurring_payment entstanden): anders anlegen, dann umbenennen
  SELECT finance.fn_create_recurring_payment(jsonb_build_object('name','__zrp_dup2__','account_id',v_acct,'direction','income','amount',3200,'schedule_unit','month','first_payment_date','2026-02-01')) INTO v_res;
  UPDATE finance.recurring_payments SET name = '__zrp_dup__' WHERE id = (v_res->>'recurring_payment_id')::int;
  SELECT finance.fn_create_recurring_payment(jsonb_build_object('name','__zrp_uniq__','account_id',v_acct,'direction','expense','amount',900,'schedule_unit','month','first_payment_date','2026-01-01')) INTO v_res;
  v_id1 := (v_res->>'recurring_payment_id')::int;

  SELECT id, hit_count INTO v_id, v_count FROM finance.fn_resolve_recurring_payment('__zrp_uniq__');
  IF v_count IS DISTINCT FROM 1 OR v_id IS DISTINCT FROM v_id1 THEN
    RAISE EXCEPTION 'FAIL resolve_recurring_payment [unique]: count=% id=%', v_count, v_id; END IF;
  RAISE NOTICE 'PASS resolve_recurring_payment [unique]';

  SELECT id, hit_count INTO v_id, v_count FROM finance.fn_resolve_recurring_payment('__zrp_none__');
  IF v_count IS DISTINCT FROM 0 OR v_id IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL resolve_recurring_payment [none]: count=% id=%', v_count, v_id; END IF;
  RAISE NOTICE 'PASS resolve_recurring_payment [none]';

  SELECT id, hit_count INTO v_id, v_count FROM finance.fn_resolve_recurring_payment('__zrp_dup__');
  IF v_count IS DISTINCT FROM 2 OR v_id IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL resolve_recurring_payment [dup]: count=% id=%', v_count, v_id; END IF;
  RAISE NOTICE 'PASS resolve_recurring_payment [dup]';
END $$;

-- Texte (die Test-DB seedet den Katalog nicht): Marker je Sprache, ko mit dem Namen vorn wie im Katalog
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT 'finance.recurring_name.' || v.k, x.l, CASE WHEN x.l = 'ko' THEN '{name} ko-' || v.k ELSE x.l || '-' || v.k || ' {name}' END, 'finance'
  FROM (VALUES ('loan'), ('insurance')) v(k) CROSS JOIN (VALUES ('de'), ('en'), ('ko')) x(l)
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

DO $$
DECLARE
  v_n INT := 0; v_acct INT; v_loan_rp INT; v_ins_rp INT; v_id INT; v_count INT; v_c JSONB; v_txt TEXT;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__zrp_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_loan_rp := (finance.fn_create_loan(jsonb_build_object('name','__zrp_haus__','lender','B','original_amount',1000,'current_balance',1000,
    'disbursement_date',CURRENT_DATE::text,'interest_rate',1,'monthly_annuity',100,'first_payment_date',(CURRENT_DATE + 10)::text,
    'debit_account_id',v_acct))->>'recurring_payment_id')::int;
  v_ins_rp := (finance.fn_create_insurance(jsonb_build_object('name','__zrp_haus__','premium_amount',29.90,'schedule_unit','month',
    'first_payment_date',(CURRENT_DATE + 10)::text,'debit_account_id',v_acct))->>'recurring_payment_id')::int;
  IF v_loan_rp IS NULL OR v_ins_rp IS NULL THEN RAISE EXCEPTION 'FAIL resolve_recurring_payment [Setup]: % %', v_loan_rp, v_ins_rp; END IF;

  -- Anzeige-Name in jeder Katalog-Sprache trifft genau die Kreditrate, auch ohne Gross-/Kleinschreibung
  FOR v_txt IN SELECT replace(u.text, '{name}', '__zrp_haus__') FROM core.ui_texts u
                WHERE u.key = 'finance.recurring_name.loan' AND u.lang IN ('de', 'en', 'ko') LOOP
    v_n := v_n + 1;
    SELECT id, hit_count INTO v_id, v_count FROM finance.fn_resolve_recurring_payment(v_txt);
    IF v_count IS DISTINCT FROM 1 OR v_id IS DISTINCT FROM v_loan_rp THEN
      RAISE EXCEPTION 'FAIL resolve_recurring_payment [Anzeige-Name "%"]: count=% id=%', v_txt, v_count, v_id; END IF;
    SELECT id, hit_count INTO v_id, v_count FROM finance.fn_resolve_recurring_payment(upper(v_txt));
    IF v_count IS DISTINCT FROM 1 OR v_id IS DISTINCT FROM v_loan_rp THEN
      RAISE EXCEPTION 'FAIL resolve_recurring_payment [Anzeige-Name gross "%"]: count=% id=%', v_txt, v_count, v_id; END IF;
  END LOOP;
  IF v_n <> 3 THEN RAISE EXCEPTION 'FAIL resolve_recurring_payment [Sprachen geprueft: %]', v_n; END IF;

  -- nackter Bezugsname: Kredit und Versicherung gleichen Namens -> Rueckfrage, Kandidaten mit Art und Anzeige-Name
  SELECT id, hit_count, candidates INTO v_id, v_count, v_c FROM finance.fn_resolve_recurring_payment('__zrp_haus__');
  IF v_count IS DISTINCT FROM 2 OR v_id IS NOT NULL
     OR (SELECT array_agg(e->>'kind' ORDER BY e->>'kind') FROM jsonb_array_elements(v_c) e) IS DISTINCT FROM ARRAY['insurance', 'loan']
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_c) e WHERE position('__zrp_haus__' IN e->>'name') = 0 OR e->>'name' = '__zrp_haus__') THEN
    RAISE EXCEPTION 'FAIL resolve_recurring_payment [nackter Bezugsname]: count=% id=% c=%', v_count, v_id, v_c; END IF;
  -- Kandidaten-Name in der Sprache des Absenders
  SELECT candidates INTO v_c FROM finance.fn_resolve_recurring_payment('__zrp_haus__', TRUE,
    (SELECT (p->>'telegram_user_id') FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') p
      WHERE c.name = 'family' AND p->>'role' = 'owner' LIMIT 1));
  IF v_c IS NULL OR jsonb_array_length(v_c) <> 2 THEN RAISE EXCEPTION 'FAIL resolve_recurring_payment [mit chat_id]: %', v_c; END IF;
  RAISE NOTICE 'PASS resolve_recurring_payment [Anzeige-Name je Sprache, nackter Bezugsname, Kandidaten mit Art]';
END $$;

ROLLBACK;
