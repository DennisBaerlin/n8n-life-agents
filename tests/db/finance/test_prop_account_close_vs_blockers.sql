-- tests/db/finance/test_prop_account_close_vs_blockers.sql
-- Eigenschafts-Test finance.fn_close_account gegen die Vorpruefung und die Lese-Seiten.
--   C1 geschlossen wird genau dann, wenn fn_get_account_close_blockers nichts meldet
--   C2 nach dem Schliessen: Kontoliste 'closed', nicht mehr im Vermoegen, Vermoegenssumme gleich, nur noch ohne
--      Aktiv-Filter aufloesbar, neue Buchung scheitert
--   C3 abgelehnt: kein Leser sieht eine Aenderung
-- Jede Lage in einem eigenen Savepoint. Namen und Betraege erfunden.
BEGIN;

CREATE FUNCTION pg_temp.world() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'accounts', (SELECT jsonb_agg(to_jsonb(o) - 'balance_updated_at' ORDER BY o.id) FROM finance.account_overview o),
    'networth', (SELECT jsonb_agg(to_jsonb(n) ORDER BY n.item_kind, n.item_id, n.asset_class) FROM finance.networth_items n),
    'due', (SELECT jsonb_agg(to_jsonb(d) ORDER BY d.recurring_payment_id, d.due_date)
              FROM finance.fn_recurring_due_open(current_date - 60, current_date + 90) d));
$f$;

DO $$
DECLARE
  v_scene TEXT; v_id INT; v_r JSONB; v_blk JSONB; v_before JSONB; v_sum NUMERIC; v_hits INT; v_hits_all INT;
  v_raised BOOLEAN; v_closed INT := 0; v_kept INT := 0;
BEGIN
  PERFORM finance.fn_create_account('{"name":"Propschluss Ruecklage","account_type":"cash","opening_balance":905.14}'::jsonb);

  FOREACH v_scene IN ARRAY ARRAY['leer', 'saldo_null', 'ausgebucht', 'guthaben', 'ueberzogen', 'abbuchung', 'ziel', 'verrechnung', 'sparziel'] LOOP
    BEGIN
      v_id := (finance.fn_create_account(jsonb_build_object('name', 'Propschluss ' || v_scene, 'account_type', 'cash')
                || CASE v_scene WHEN 'saldo_null' THEN '{"opening_balance":0}'::jsonb
                                WHEN 'guthaben'   THEN '{"opening_balance":64.07}'::jsonb
                                WHEN 'ueberzogen' THEN '{"opening_balance":-18.52}'::jsonb
                                WHEN 'ausgebucht' THEN '{"opening_balance":29.31}'::jsonb
                                ELSE '{}'::jsonb END)->>'account_id')::int;
      IF v_scene = 'ausgebucht' THEN
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
        VALUES (v_id, -29.31, current_date, 'other', 'Rest abgehoben');
      ELSIF v_scene = 'abbuchung' THEN
        PERFORM finance.fn_add_recurring_payment(v_id, -17.45, 'Propschluss Abo', 1::smallint, 'month'::finance.schedule_unit,
          NULL::smallint, current_date + 6, NULL, NULL, NULL, NULL);
      ELSIF v_scene = 'ziel' THEN
        PERFORM finance.fn_add_recurring_payment((SELECT id FROM finance.accounts WHERE name = 'Propschluss Ruecklage'), -33.80,
          'Propschluss Zufluss', 1::smallint, 'month'::finance.schedule_unit, NULL::smallint, current_date + 6, NULL, NULL, NULL, NULL);
        UPDATE finance.recurring_payments SET target_account_id = v_id WHERE name = 'Propschluss Zufluss';
      ELSIF v_scene = 'sparziel' THEN   -- vorgemerkt, das Geld selbst ist schon weg: Saldo 0
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_id, 240, current_date, 'other');
        PERFORM finance.fn_create_savings_goal(jsonb_build_object('name', 'Propschluss Reise', 'target_amount', 240, 'already_saved', 240,
          'target_date', current_date + 200, 'reserve_account_id', v_id));
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_id, -240, current_date, 'other');
      ELSIF v_scene = 'verrechnung' THEN
        PERFORM finance.fn_create_account(jsonb_build_object('name','Propschluss Depot','account_type','stocks_depot','settlement_id', v_id));
      END IF;

      v_blk := finance.fn_get_account_close_blockers(v_id);
      v_before := pg_temp.world();
      SELECT COALESCE(sum(value_eur), 0) INTO v_sum FROM finance.networth_items;
      v_r := finance.fn_close_account(jsonb_build_object('account_id', v_id));

      IF (v_r->>'ok')::boolean = (v_blk->>'blocked')::boolean THEN
        RAISE EXCEPTION 'FAIL C1 [%]: Vorpruefung % Ergebnis %', v_scene, v_blk, v_r; END IF;

      IF (v_r->>'ok')::boolean THEN
        IF (SELECT status::text FROM finance.account_overview WHERE id = v_id) <> 'closed'
           OR EXISTS (SELECT 1 FROM finance.networth_items WHERE item_kind = 'account' AND item_id = v_id)
           OR (SELECT COALESCE(sum(value_eur), 0) FROM finance.networth_items) <> v_sum THEN
          RAISE EXCEPTION 'FAIL C2 [%]: Liste oder Vermoegen passt nicht', v_scene; END IF;
        SELECT r.hit_count INTO v_hits FROM finance.fn_resolve_account('Propschluss ' || v_scene, NULL, TRUE) r;
        SELECT r.hit_count INTO v_hits_all FROM finance.fn_resolve_account('Propschluss ' || v_scene, NULL, FALSE) r;
        IF v_hits <> 0 OR v_hits_all <> 1 THEN
          RAISE EXCEPTION 'FAIL C2 [%]: Aufloesung aktiv % / alle %', v_scene, v_hits, v_hits_all; END IF;
        v_raised := FALSE;
        BEGIN
          INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
          VALUES (v_id, 3.15, current_date, 'other', 'nach dem Schliessen');
        EXCEPTION WHEN raise_exception OR check_violation THEN v_raised := TRUE;
        END;
        IF NOT v_raised THEN RAISE EXCEPTION 'FAIL C2 [%]: Buchung auf geschlossenem Konto moeglich', v_scene; END IF;
        v_closed := v_closed + 1;
      ELSE
        IF pg_temp.world() IS DISTINCT FROM v_before THEN
          RAISE EXCEPTION 'FAIL C3 [%]: Ablehnung hat geschrieben', v_scene; END IF;
        v_kept := v_kept + 1;
      END IF;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;

  -- beide Seiten der Eigenschaft muessen vorgekommen sein
  IF v_closed <> 3 OR v_kept <> 6 THEN RAISE EXCEPTION 'FAIL C1 [Verteilung]: geschlossen % abgelehnt %', v_closed, v_kept; END IF;
  RAISE NOTICE 'PASS prop account close vs blockers [% geschlossen, % abgelehnt]', v_closed, v_kept;
END $$;

ROLLBACK;
