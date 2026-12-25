-- tests/db/finance/test_prop_tax_assessment_vs_preview.sql
-- Eigenschafts-Test: Steuerbescheid uebernehmen (fn_import_tax_assessment) gegen die lesende Seite der Kontovorschau
-- (fn_account_planned_flows, fn_account_projection).
--   T1 Vorschau danach = Vorschau davor ohne die alten Vorauszahlungen + Termine des Bescheids + Nachzahlung am gedruckten Tag;
--      eine Erstattung und die uebrigen Dauerauftraege aendern nichts
--   T2 Endstand der Tagesreihe aendert sich genau um die Summe dieser Unterschiede
--   T3 derselbe Bescheid noch einmal aendert nichts
-- Varianten: Stichtag (auch am Vorauszahlungstag selbst) x bisheriger Dauerauftrag x neuer Betrag x Ergebnis. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.flows(p_acct int, p_from date, p_until date) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT COALESCE(jsonb_object_agg(x.due_date, x.s), '{}'::jsonb)
  FROM (SELECT f.due_date, sum(f.amount)::numeric(12,2) AS s FROM finance.fn_account_planned_flows(p_acct, p_from, p_until) f GROUP BY 1) x;
$f$;
CREATE FUNCTION pg_temp.last_bal(p_acct int, p_from date, p_until date) RETURNS numeric LANGUAGE sql AS $f$
  SELECT x.bal FROM finance.fn_account_projection(p_acct, p_from, p_until, 0) x ORDER BY x.day DESC LIMIT 1;
$f$;

DO $$
DECLARE
  r RECORD; v_a INT; v_p JSONB; v_res JSONB; v_until DATE; v_terms DATE[]; v_want JSONB; v_got JSONB;
  v_b0 NUMERIC; v_b1 NUMERIC; v_diff NUMERIC; v_f0 JSONB; v_n INT := 0;
BEGIN
  FOR r IN SELECT * FROM (VALUES (DATE '2027-03-20'), (DATE '2027-06-10'), (DATE '2027-12-11')) s(as_of),
                         (VALUES (NULL::numeric), (330)) o(old_amt),
                         (VALUES (NULL::numeric), (330), (410), (0)) w(new_amt),
                         (VALUES ('pay'), ('refund'), ('none')) k(kind)
           WHERE NOT (w.new_amt IS NULL AND k.kind = 'none') LOOP
    BEGIN
      v_until := r.as_of + 600;
      INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__t_prop_tax__', 'cash', 'EUR', 'active') RETURNING id INTO v_a;
      PERFORM finance.fn_add_recurring_payment(v_a, -640, 'Miete Test', 1::smallint, 'month'::finance.schedule_unit, 3::smallint,
                DATE '2027-01-03', DATE '2027-01-03', NULL, NULL, NULL);
      SELECT array_agg(g::date ORDER BY g) INTO v_terms
        FROM generate_series(TIMESTAMP '2027-03-10', v_until::timestamp, interval '3 months') g WHERE g::date >= r.as_of;
      IF r.old_amt IS NOT NULL THEN
        PERFORM finance.fn_add_recurring_payment(v_a, -r.old_amt, 'Einkommensteuer Vorauszahlung', 3::smallint, 'month'::finance.schedule_unit,
                  10::smallint, v_terms[1], v_terms[1], NULL, NULL, NULL);
      END IF;
      v_f0 := pg_temp.flows(v_a, r.as_of, v_until);
      v_b0 := pg_temp.last_bal(v_a, r.as_of, v_until);

      -- Bescheid von gestern: der erwartete Eingang liegt im Zeitraum der Vorschau und darf dort trotzdem fehlen
      v_p := jsonb_build_object('person', 'joint', 'recipients', jsonb_build_array('Erika Mustermann', 'Max Mustermann'),
               'assessment_date', r.as_of - 1, 'as_of', r.as_of, 'account_name', '__t_prop_tax__');
      IF r.kind <> 'none' THEN
        v_p := v_p || jsonb_build_object('income_tax', jsonb_build_object('tax_year', 2025, 'assessed', jsonb_build_object('total', 1000),
                 'paid', jsonb_build_array(CASE r.kind WHEN 'pay' THEN 715 ELSE 1285 END), 'refunded', 0, 'result_amount', 285,
                 'result_kind', r.kind, 'due_date', CASE r.kind WHEN 'pay' THEN r.as_of + 17 END));
      END IF;
      IF r.new_amt IS NOT NULL THEN
        v_p := v_p || jsonb_build_object('prepayment', jsonb_build_object(
                 'dates', jsonb_build_array(jsonb_build_object('date', v_terms[1], 'total', r.new_amt)),
                 'ongoing', jsonb_build_object('from_date', v_terms[2], 'total', r.new_amt)));
      END IF;

      -- Soll aus den Eingaben, nicht aus der fn: Miete + Termine (neu, sonst alt) + Nachzahlung
      SELECT COALESCE(jsonb_object_agg(z.d, z.s), '{}'::jsonb) INTO v_want FROM (
        SELECT q.d, sum(q.a)::numeric(12,2) AS s FROM (
          SELECT g::date AS d, -640::numeric AS a FROM generate_series(TIMESTAMP '2027-01-03', v_until::timestamp, interval '1 month') g WHERE g::date >= r.as_of
          UNION ALL SELECT t, -COALESCE(r.new_amt, r.old_amt) FROM unnest(v_terms) t WHERE COALESCE(r.new_amt, r.old_amt, 0) <> 0
          UNION ALL SELECT r.as_of + 17, -285 WHERE r.kind = 'pay') q GROUP BY q.d) z;

      v_res := finance.fn_import_tax_assessment(v_p);
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'FAIL %: abgelehnt %', r, left(v_res::text, 500); END IF;
      v_got := pg_temp.flows(v_a, r.as_of, v_until);
      IF v_got IS DISTINCT FROM v_want THEN RAISE EXCEPTION E'FAIL T1 %:\n ist  %\n soll %', r, v_got, v_want; END IF;

      v_b1 := pg_temp.last_bal(v_a, r.as_of, v_until);
      v_diff := (SELECT COALESCE(sum(value::numeric), 0) FROM jsonb_each_text(v_want)) - (SELECT COALESCE(sum(value::numeric), 0) FROM jsonb_each_text(v_f0));
      IF v_b1 - v_b0 IS DISTINCT FROM v_diff THEN RAISE EXCEPTION 'FAIL T2 %: Endstand % -> %, erwartet Unterschied %', r, v_b0, v_b1, v_diff; END IF;

      v_res := finance.fn_import_tax_assessment(v_p);
      IF v_res->>'code' IS DISTINCT FROM 'already_imported' OR pg_temp.flows(v_a, r.as_of, v_until) IS DISTINCT FROM v_want THEN
        RAISE EXCEPTION 'FAIL T3 %: %', r, left(v_res::text, 500); END IF;
      v_n := v_n + 1;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;
  IF v_n <> 66 THEN RAISE EXCEPTION 'FAIL: % statt 66 Varianten gelaufen', v_n; END IF;
  RAISE NOTICE 'PASS prop Steuerbescheid vs Kontovorschau [% Varianten, T1-T3]', v_n;
END $$;

ROLLBACK;
