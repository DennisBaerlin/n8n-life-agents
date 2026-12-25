-- tests/db/finance/test_fn_household_everyday_month.sql
-- finance.fn_household_everyday_month() — Alltagsausgaben des Haushalts je Monat in EUR:
--   Summe der Geld-Konten mit bekanntem Alltag, ohne Kinderkonten, provisional bei noch nicht vollem Fenster; und ihre Konsumenten:
--   fn_liquidity_snapshot.monthly_expenses_eur = Pflicht + Alltag, cashflow_coverage rechnet „frei“ nach Alltag.
--   Self-contained (BEGIN..ROLLBACK), Werte erfunden.
BEGIN;
DO $$
DECLARE
  t DATE := CURRENT_DATE;
  v_a INT; v_b INT; v_kid INT; r record; v_snap jsonb; v_al jsonb; v_base record;
BEGIN
  SELECT * INTO v_base FROM finance.fn_household_everyday_month();
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__hem_kid__', 'Kind Beispiel', 'child')
    ON CONFLICT (person_id) DO UPDATE SET role = 'child';
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__hem_a__', 'cash', 'EUR', 'active') RETURNING id INTO v_a;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__hem_b__', 'cash', 'EUR', 'active') RETURNING id INTO v_b;
  INSERT INTO finance.accounts (name, account_type, currency, status, owner_person_id)
    VALUES ('__hem_kid__', 'cash', 'EUR', 'active', '__hem_kid__') RETURNING id INTO v_kid;
  -- je ein fruehester Auszug (zaehlt nie), dann 60 Tage: A -600 = -10/Tag, B -1200 = -20/Tag (beide vorlaeufig);
  -- Kind: -30/Tag, zaehlt nie
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in, prev_last_reconciled_at)
  VALUES (v_a, t - 94, t - 65, 1600, 1600, 'EUR', 5, 0, -3000, 0, NULL),
         (v_a, t - 64, t - 5, 1600, 1000, 'EUR', 5, 0, -600, 0, t - 65),
         (v_b, t - 94, t - 65, 1900, 1900, 'EUR', 5, 0, 0, 0, NULL),
         (v_b, t - 64, t - 5, 1900, 700, 'EUR', 5, 0, -1200, 0, NULL),
         (v_kid, t - 94, t - 65, 1900, 1900, 'EUR', 5, 0, 0, 0, NULL),
         (v_kid, t - 64, t - 5, 1900, 100, 'EUR', 5, 0, -1800, 0, NULL);
  SELECT * INTO r FROM finance.fn_household_everyday_month();
  -- (-10 + -20) x 30.4375 = -913.13 (je Konto gerundet: -304.38 + -608.75 = -913.13)
  IF r.monthly_everyday - v_base.monthly_everyday IS DISTINCT FROM -913.13::numeric OR r.accounts - v_base.accounts <> 2
     OR NOT r.provisional OR r.has_fx_gap THEN
    RAISE EXCEPTION 'FAIL [1] Haushalt -913.13/Monat aus 2 Konten, vorlaeufig, ohne Kind: %', r; END IF;
  RAISE NOTICE 'PASS [1] Alltag je Monat: Eltern-Konten mit Auszug, Kind raus, vorlaeufig';

  -- Notreserve/Runway-Basis: Pflicht + Alltag; Einzelteile sichtbar
  v_snap := finance.fn_liquidity_snapshot();
  IF (v_snap->>'monthly_expenses_eur')::numeric
       <> (v_snap->>'fixed_expenses_eur')::numeric + (v_snap->>'everyday_eur')::numeric
     OR (v_snap->>'everyday_eur')::numeric IS DISTINCT FROM abs(r.monthly_everyday)
     OR (v_snap->>'everyday_provisional')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [2] liquidity_snapshot Pflicht + Alltag: %', v_snap; END IF;
  RAISE NOTICE 'PASS [2] liquidity_snapshot: monthly_expenses_eur = fest + Alltag';

  -- „bleibt frei“ nach Alltag: Einnahme 1500, Miete -800 -> ohne Alltag 700 frei; mit Alltag (-913.13 + Basis) negativ
  PERFORM finance.fn_add_recurring_payment(v_a, 1500, '__hem_gehalt__', 1::smallint, 'month'::finance.schedule_unit, 1::smallint,
            t - 60, t - 60, NULL, NULL, NULL);
  PERFORM finance.fn_add_recurring_payment(v_a, -800, '__hem_miete__', 1::smallint, 'month'::finance.schedule_unit, 1::smallint,
            t - 60, t - 60, NULL, NULL, NULL);
  SELECT a INTO v_al FROM jsonb_array_elements(finance.fn_advisor_review('finance')->'alerts') a
   WHERE a->>'metric_key' = 'cashflow_coverage';
  IF v_al IS NULL OR (v_al->>'value')::numeric >= 0
     OR NOT v_al->'msg' @? '$[*] ? (@.value == "finance.advisor.cashflow_basis_everyday_provisional")'
     OR v_al->'msg'->0->>'value' <> 'finance.advisor.cashflow_deficit' THEN
    RAISE EXCEPTION 'FAIL [3] cashflow_coverage rechnet den Alltag ein und nennt die Basis: %', v_al; END IF;
  -- dieselbe Rechnung im Sofort-Hinweis eines Writes
  IF finance.fn_cashflow_coverage_fold()->'cashflow_coverage'->>'note' NOT LIKE '%everyday spending estimated%' THEN
    RAISE EXCEPTION 'FAIL [3b] Fold-Note nennt den geschaetzten Alltag: %', finance.fn_cashflow_coverage_fold(); END IF;
  RAISE NOTICE 'PASS [3] Defizit nach Alltag mit Basis-Satz, Fold gleich';

  -- [4] Herkunft in Zaehlung, Basis-Satz, Fold-Note und Notreserve-Basis: gemischt, alles festgelegt, teils/ganz fehlend
  DECLARE v_case text; v_keys text[]; v_want text; v_note text; v_bas jsonb; BEGIN
    PERFORM finance.fn_add_recurring_payment(v_a, -2000, '__hem_kredit__', 1::smallint, 'month'::finance.schedule_unit, 1::smallint,
              t - 60, t - 60, NULL, NULL, NULL);
    FOREACH v_case IN ARRAY ARRAY['mixed', 'fixed', 'collecting_part', 'collecting', 'no_everyday'] LOOP
      IF v_case = 'mixed' THEN UPDATE finance.accounts SET everyday_monthly = 400 WHERE id = v_a;
      ELSIF v_case = 'fixed' THEN UPDATE finance.accounts SET everyday_monthly = 100.55 WHERE id = v_b;
      ELSIF v_case = 'collecting_part' THEN
        UPDATE finance.accounts SET everyday_monthly = NULL WHERE id = v_b;
        DELETE FROM finance.bank_statements WHERE account_id = v_b AND period_end = t - 65;
      ELSIF v_case = 'collecting' THEN
        UPDATE finance.accounts SET everyday_monthly = NULL WHERE id = v_a;
        DELETE FROM finance.bank_statements WHERE account_id = v_a AND period_end = t - 65;
      ELSE DELETE FROM finance.bank_statements WHERE account_id IN (v_a, v_b); END IF;
      SELECT * INTO r FROM finance.fn_household_everyday_month();
      IF (v_case, r.accounts - v_base.accounts, r.fixed_accounts - v_base.fixed_accounts, r.collecting_accounts - v_base.collecting_accounts,
          r.monthly_everyday - v_base.monthly_everyday) NOT IN (('mixed', 2, 1, 0, -1008.75), ('fixed', 2, 2, 0, -500.55),
          ('collecting_part', 1, 1, 1, -400), ('collecting', 0, 0, 2, 0), ('no_everyday', 0, 0, 0, 0)) THEN
        RAISE EXCEPTION 'FAIL [4a %] Zaehlung und Betrag, got %', v_case, r; END IF;
      SELECT array_agg(m->>'value') INTO v_keys FROM jsonb_array_elements(finance.fn_advisor_review('finance')->'alerts') a, jsonb_array_elements(a->'msg') m
       WHERE a->>'metric_key' = 'cashflow_coverage' AND m->>'value' LIKE 'finance.advisor.cashflow\_basis%';
      IF v_keys IS DISTINCT FROM (CASE v_case WHEN 'collecting_part' THEN ARRAY['finance.advisor.cashflow_basis_everyday_fixed', 'finance.advisor.cashflow_basis_collecting_part']
           WHEN 'mixed' THEN ARRAY['finance.advisor.cashflow_basis_everyday_mixed'] WHEN 'fixed' THEN ARRAY['finance.advisor.cashflow_basis_everyday_fixed']
           ELSE ARRAY['finance.advisor.cashflow_basis_' || v_case] END) THEN
        RAISE EXCEPTION 'FAIL [4b %] Basis-Satz, got %', v_case, v_keys; END IF;
      PERFORM core.fn_notify_resolve('finance', 'cashflow_coverage');
      v_note := finance.fn_cashflow_coverage_fold()->'cashflow_coverage'->>'note';
      v_want := CASE v_case WHEN 'mixed' THEN 'partly set by the user' WHEN 'no_everyday' THEN 'no bank statement' WHEN 'fixed' THEN 'as set by the user'
                            ELSE 'too few bank statements' END;
      IF v_note IS NULL OR position(v_want IN v_note) = 0 THEN RAISE EXCEPTION 'FAIL [4c %] Fold-Note „%“, got %', v_case, v_want, v_note; END IF;
      v_bas := finance.fn_emergency_reserve_status()->'basis';
      IF (v_bas->>'everyday_missing')::boolean IS DISTINCT FROM (v_case NOT IN ('mixed', 'fixed')) OR (v_bas->>'everyday_fixed_accounts')::int <> r.fixed_accounts
         OR (v_bas->>'everyday_collecting_accounts')::int <> r.collecting_accounts THEN RAISE EXCEPTION 'FAIL [4d %] Notreserve-Basis, got %', v_case, v_bas; END IF;
    END LOOP;
  END;
  -- eigener Betrag nur auf einem Konto, das andere hat Miete und keinen Auszug -> der Alltag fehlt dort, das steht da
  UPDATE finance.accounts SET everyday_monthly = 100 WHERE id = v_b;
  SELECT * INTO r FROM finance.fn_household_everyday_month();
  IF r.collecting_accounts - v_base.collecting_accounts <> 1 OR NOT (finance.fn_liquidity_snapshot()->>'everyday_missing')::boolean THEN
    RAISE EXCEPTION 'FAIL [5] Ausgabenkonto ohne Auszug fehlt still: %', r; END IF;
  RAISE NOTICE 'PASS [4] Herkunft des Alltags in allen Haushalts-Saetzen';
END $$;
ROLLBACK;
