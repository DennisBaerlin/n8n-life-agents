-- tests/db/finance/test_prop_savings_goal_lifecycle.sql
-- Beliebige Reihenfolge aus einzahlen, umbuchen, zuordnen, abbrechen, wieder oeffnen und stornieren an zwei Zielen mit zwei
-- gemeinsamen Toepfen. Nach jedem Schritt gilt: auf keinem Topf ist mehr verplant, als dort liegt, kein aktives Ziel hat dort
-- weniger als 0, und kein Ziel zaehlt mehr, als ihm eingezahlt oder zugeordnet wurde (nichts doppelt).
-- Die Folge ist fest (setseed), die Fehlermeldung nennt Lauf und Schritte.
BEGIN;
DO $$
DECLARE
  v_giro INT; v_pot INT[]; v_goal INT[]; v_in NUMERIC[]; v_log TEXT; r JSONB; x RECORD; op TEXT; g INT; a INT; v_amt NUMERIC; v_run INT; v_step INT; v_done INT := 0; v_cuts INT := 0; v_voids INT := 0;
BEGIN
  CREATE TEMP TABLE booked (tx INT, goal INT, amt NUMERIC) ON COMMIT DROP;   -- Einzahlungen, die noch stehen (Storno: weg), Umbuchungen mit 0
  FOR v_run IN 1 .. 20 LOOP
    PERFORM setseed(v_run / 25.0);
    v_log := ''; DELETE FROM booked;
    v_giro := (finance.fn_create_account(jsonb_build_object('name', '__pgl_giro' || v_run, 'account_type', 'cash', 'opening_balance', 90000))->>'account_id')::int;
    v_pot := ARRAY[(finance.fn_create_account(jsonb_build_object('name', '__pgl_a' || v_run, 'account_type', 'cash', 'opening_balance', 300))->>'account_id')::int,
                   (finance.fn_create_account(jsonb_build_object('name', '__pgl_b' || v_run, 'account_type', 'cash'))->>'account_id')::int];
    v_goal := ARRAY[]::int[]; v_in := ARRAY[0, 0]::numeric[];
    FOR g IN 1 .. 2 LOOP
      r := finance.fn_create_savings_goal(jsonb_build_object('name', '__pgl_z' || g || '_' || v_run, 'target_amount', 20000, 'target_date', core.fn_today() + 700, 'account_id', v_giro, 'reserve_account_id', v_pot[g]));
      v_goal := v_goal || (r->>'goal_id')::int;
      r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal[g], 'direction', 'deposit', 'from_account_id', v_giro, 'to_account_id', v_pot[g], 'amount', 100));
      INSERT INTO booked VALUES ((r->>'credit_tx_id')::int, g, 100);   -- damit Abbrechen das Ziel behaelt
    END LOOP;
    FOR v_step IN 1 .. 30 LOOP
      op := (ARRAY['einzahlen', 'umbuchen', 'zuordnen', 'zuordnen', 'abbrechen', 'oeffnen', 'oeffnen', 'stornieren'])[1 + floor(random() * 8)::int];
      g := 1 + floor(random() * 2)::int; a := 1 + floor(random() * 2)::int; v_amt := 10 * (1 + floor(random() * 30)::int);
      r := NULL;
      IF op = 'einzahlen' THEN
        r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal[g], 'direction', 'deposit', 'from_account_id', v_giro, 'to_account_id', v_pot[a], 'amount', v_amt));
        IF (r->>'ok')::boolean THEN INSERT INTO booked VALUES ((r->>'credit_tx_id')::int, g, v_amt); END IF;
      ELSIF op = 'umbuchen' THEN
        r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal[g], 'direction', 'relocate', 'from_account_id', v_pot[a], 'to_account_id', v_pot[3 - a], 'amount', v_amt));
        IF (r->>'ok')::boolean THEN INSERT INTO booked VALUES ((r->>'credit_tx_id')::int, g, 0); END IF;
      ELSIF op = 'zuordnen' THEN   -- die Zuordnung setzt den Anteil auf diesem Topf: gutgeschrieben wird nur der Zuwachs
        SELECT COALESCE(max(share_native), 0) AS s INTO x FROM finance.savings_goal_account_share WHERE goal_id = v_goal[g] AND account_id = v_pot[a];
        r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal[g], 'account_id', v_pot[a], 'amount', x.s + v_amt));
        IF (r->>'ok')::boolean THEN v_in[g] := v_in[g] + v_amt; END IF;
      ELSIF op = 'abbrechen' AND EXISTS (SELECT 1 FROM booked WHERE goal = g)   -- ohne Buchung wuerde das Ziel geloescht
            AND EXISTS (SELECT 1 FROM finance.savings_goals WHERE id = v_goal[g] AND status = 'active') THEN
        r := finance.fn_close_savings_goal(jsonb_build_object('savings_goal_name', '__pgl_z' || g || '_' || v_run));
        IF r->>'action' IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'FAIL lifecycle [abbrechen] Lauf %:% -> %', v_run, v_log, r; END IF;
      ELSIF op = 'oeffnen' AND EXISTS (SELECT 1 FROM finance.savings_goals WHERE id = v_goal[g] AND status = 'cancelled') THEN
        r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_goal[g], 'status', 'active'));
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL lifecycle [oeffnen] Lauf %:% -> %', v_run, v_log, r; END IF;
        IF r ? 'reopened_amount' THEN v_cuts := v_cuts + 1; END IF;
      ELSIF op = 'stornieren' THEN
        -- nur Buchungen, deren Geld noch da ist (beim Ziel, bei abgebrochenem Ziel frei): Fehlt es dem Konto danach selbst, ist es
        -- zu Recht ueberplant, das Storno berichtigt dann nur den Stand
        SELECT b.* INTO x FROM booked b JOIN finance.transactions t ON t.id = b.tx
         WHERE t.amount <= CASE WHEN EXISTS (SELECT 1 FROM finance.savings_goals WHERE id = v_goal[b.goal] AND status = 'active')
                                THEN (SELECT s.share_native FROM finance.savings_goal_account_share s WHERE s.goal_id = v_goal[b.goal] AND s.account_id = t.account_id)
                                ELSE finance.fn_account_free_balance(t.account_id) END
         ORDER BY random() LIMIT 1;
        IF FOUND THEN
          r := finance.fn_void_transaction(jsonb_build_object('transaction_id', x.tx));
          IF (r->>'ok')::boolean THEN DELETE FROM booked WHERE tx = x.tx; v_voids := v_voids + 1; END IF;
        END IF;
      END IF;
      CONTINUE WHEN r IS NULL;
      v_log := v_log || format(' %s(Ziel %s, Topf %s, %s)%s', op, g, a, v_amt, CASE WHEN (r->>'ok')::boolean THEN '' ELSE '=abgelehnt' END);
      IF (r->>'ok')::boolean THEN v_done := v_done + 1; END IF;
      FOR x IN SELECT p.id, b.balance, COALESCE((SELECT sum(s.share_native) FROM finance.savings_goal_account_share s WHERE s.account_id = p.id AND s.goal_status = 'active'), 0) AS plan,
                      COALESCE((SELECT min(s.share_native) FROM finance.savings_goal_account_share s WHERE s.account_id = p.id AND s.goal_status = 'active'), 0) AS low
                 FROM unnest(v_pot) p(id) JOIN finance.account_balances b ON b.account_id = p.id LOOP
        IF x.plan > x.balance OR x.low < 0 THEN RAISE EXCEPTION 'FAIL lifecycle [verplant % (kleinster Anteil %) auf Saldo %] Lauf %:%', x.plan, x.low, x.balance, v_run, v_log; END IF;
      END LOOP;
      FOR x IN SELECT n AS g, COALESCE((SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_goal[n]), 0) AS cur,
                      v_in[n] + COALESCE((SELECT sum(amt) FROM booked WHERE booked.goal = n), 0) AS got FROM generate_series(1, 2) n
                WHERE EXISTS (SELECT 1 FROM finance.savings_goals WHERE id = v_goal[n] AND status = 'active') LOOP
        IF x.cur > x.got THEN RAISE EXCEPTION 'FAIL lifecycle [Ziel % zaehlt %, bekommen hat es %] Lauf %:%', x.g, x.cur, x.got, v_run, v_log; END IF;
      END LOOP;
    END LOOP;
  END LOOP;
  IF v_done < 150 OR v_cuts < 3 OR v_voids < 15 THEN RAISE EXCEPTION 'FAIL lifecycle [zu wenig geprueft]: % Schritte, % Kuerzungen, % Stornos', v_done, v_cuts, v_voids; END IF;
  RAISE NOTICE 'PASS lifecycle [% Schritte, % Kuerzungen, % Stornos]', v_done, v_cuts, v_voids;
END $$;
ROLLBACK;
