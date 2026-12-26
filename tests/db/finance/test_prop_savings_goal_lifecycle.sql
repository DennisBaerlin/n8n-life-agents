-- tests/db/finance/test_prop_savings_goal_lifecycle.sql
-- Beliebige Reihenfolge aus einzahlen, entnehmen, umbuchen, zuordnen, einem anderen Ziel geben, Rate buchen, Sparplan-Kauf,
-- abbrechen, wieder oeffnen, Geld ohne Ziel ausgeben und stornieren an zwei Zielen mit zwei gemeinsamen Toepfen und einem Depot.
-- Der Test fuehrt ein eigenes Buch (Anteil je Ziel und Konto, Saldo je Topf) allein aus den Betraegen der Schritte, nie aus
-- savings_goal_account_share oder fn_account_free_balance. Nach jedem Schritt gilt: jedes aktive Ziel haelt auf jedem Konto genau
-- den Betrag aus dem Buch (nichts doppelt, nichts verschwunden), der Saldo stimmt, und kein Topf ist ueberplant, ausser das Geld der
-- Ziele wurde ausgegeben (bal.over). Jedes abgelehnte Storno fuehrt auf dem genannten Weg zum Ziel, ohne ein anderes Ziel umsonst zu senken. Nach dem
-- Oeffnen hat das Ziel denselben Stand wie vor dem Abbrechen, oder genau den gemeldeten gekuerzten.
-- Die Folge ist fest (setseed), die Fehlermeldung nennt Lauf und Schritte.
BEGIN;
CREATE TEMP TABLE led (goal int, acct int, amt numeric NOT NULL, PRIMARY KEY (goal, acct)) ON COMMIT DROP;   -- Buch: Anteil je Ziel und Konto
CREATE TEMP TABLE bal (acct int PRIMARY KEY, amt numeric NOT NULL, over boolean NOT NULL DEFAULT FALSE) ON COMMIT DROP;   -- Buch: Saldo je Topf; over = zu Recht ueberplant
CREATE TEMP TABLE live (goal int PRIMARY KEY, active boolean NOT NULL, before numeric, voided boolean) ON COMMIT DROP;   -- before = Stand beim Abbrechen
CREATE TEMP TABLE booked (tx int PRIMARY KEY, goal int, journal boolean) ON COMMIT DROP;                       -- noch stehende Buchungen; journal = haengt am Journal
CREATE TEMP TABLE weg (tx int) ON COMMIT DROP;                                                                 -- Stornos, die ueber Abbrechen und Oeffnen gingen
CREATE TEMP TABLE leg (tx int, acct int, share numeric, money numeric) ON COMMIT DROP;                         -- was eine Buchung am Anteil und am Saldo aenderte
CREATE FUNCTION pg_temp.has(p_goal int, p_acct int) RETURNS numeric LANGUAGE sql AS $$ SELECT COALESCE((SELECT amt FROM led WHERE goal = p_goal AND acct = p_acct), 0) $$;
CREATE FUNCTION pg_temp.free(p_acct int) RETURNS numeric LANGUAGE sql AS $$
  SELECT b.amt - COALESCE((SELECT sum(GREATEST(l.amt, 0)) FROM led l JOIN live g ON g.goal = l.goal AND g.active WHERE l.acct = p_acct), 0) FROM bal b WHERE b.acct = p_acct $$;
CREATE FUNCTION pg_temp.put(p_goal int, p_acct int, p_share numeric, p_money numeric) RETURNS void LANGUAGE sql AS $$
  INSERT INTO led VALUES (p_goal, p_acct, p_share) ON CONFLICT (goal, acct) DO UPDATE SET amt = led.amt + EXCLUDED.amt;
  UPDATE bal SET amt = amt + p_money WHERE acct = p_acct $$;
CREATE FUNCTION pg_temp.book(p_tx int, p_goal int, p_acct int, p_share numeric, p_money numeric, p_journal boolean DEFAULT FALSE) RETURNS void LANGUAGE sql AS $$
  INSERT INTO booked VALUES (p_tx, p_goal, p_journal) ON CONFLICT DO NOTHING;
  INSERT INTO leg VALUES (p_tx, p_acct, p_share, p_money);
  SELECT pg_temp.put(p_goal, p_acct, p_share, p_money) $$;
-- Buchung stornieren und bei einer Ablehnung den Weg gehen, den der Grund nennt (spaetere Buchung zuerst, anderes Ziel senken, Reserve
-- wiederherstellen; ist das Geld ausgegeben: abbrechen, stornieren, oeffnen), jeden Schritt im Buch mitgefuehrt. Rueckgabe NULL = gelungen,
-- sonst woran der Weg endete.
CREATE FUNCTION pg_temp.ohne(p_tx int) RETURNS void LANGUAGE sql AS $$   -- storniert: Buchung aus dem Buch nehmen
  SELECT pg_temp.put(b.goal, e.acct, -e.share, -e.money) FROM leg e JOIN booked b ON b.tx = e.tx WHERE e.tx = p_tx;
  UPDATE live SET voided = true WHERE goal = (SELECT goal FROM booked WHERE tx = p_tx);
  DELETE FROM leg WHERE tx = p_tx; DELETE FROM booked WHERE tx = p_tx;
  UPDATE bal SET over = true WHERE pg_temp.free(acct) < 0 $$;
CREATE FUNCTION pg_temp.offen(p_goal int, p_depot int) RETURNS void LANGUAGE sql AS $$   -- geoeffnet: je Topf hoechstens das Freie, nie unter 0
  UPDATE led l SET amt = GREATEST(CASE WHEN l.acct = p_depot THEN l.amt ELSE LEAST(l.amt, pg_temp.free(l.acct)) END, 0) WHERE l.goal = p_goal;
  UPDATE live SET active = true WHERE goal = p_goal $$;
CREATE FUNCTION pg_temp.storno_weg(p_tx int, p_depth int DEFAULT 0) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r jsonb; v_tx int; v_goal int; v_amt numeric; v_acct int; m text[]; n text[]; v_end text; v_moved boolean; v_before boolean := false;
BEGIN
  IF p_depth > 15 THEN RETURN 'zu tief'; END IF;
  FOR i IN 1 .. 15 LOOP
    r := finance.fn_void_transaction(jsonb_build_object('transaction_id', p_tx));
    IF (r->>'ok')::boolean THEN
      PERFORM pg_temp.ohne(p_tx);
      RETURN NULL;
    END IF;
    IF r ? 'later_transaction_id' THEN
      SELECT b.tx INTO v_tx FROM booked b JOIN finance.transactions t ON t.id = b.tx
       WHERE t.id = (r->>'later_transaction_id')::int OR t.group_id = (SELECT group_id FROM finance.transactions WHERE id = (r->>'later_transaction_id')::int);
      IF v_tx IS NULL OR v_tx = p_tx THEN RETURN 'nennt keine stehende andere Buchung: ' || r::text; END IF;
      IF (SELECT (t.transaction_date, t.created_at, t.id) FROM finance.transactions t WHERE t.id = (r->>'later_transaction_id')::int)
         <= (SELECT (t.transaction_date, t.created_at, t.id) FROM finance.transactions t WHERE t.id = p_tx) THEN RETURN 'nennt eine aeltere Buchung: ' || r::text; END IF;
      v_end := pg_temp.storno_weg(v_tx, p_depth + 1);
      IF v_end IS NOT NULL THEN RETURN v_end; END IF;
      v_before := true;
      CONTINUE;
    END IF;
    m := regexp_match(r->>'reason', 'cancel savings goal "([^"]+)"');
    IF m IS NOT NULL THEN
      IF v_before THEN RETURN 'erst ein anderer Schritt, dann doch abbrechen: ' || (r->>'reason'); END IF;
      SELECT id INTO v_goal FROM finance.savings_goals WHERE name = m[1];
      SELECT id INTO v_acct FROM finance.accounts WHERE account_type = 'stocks_depot' AND id IN (SELECT acct FROM led);
      r := finance.fn_close_savings_goal(jsonb_build_object('savings_goal_name', m[1]));
      IF r->>'action' IS DISTINCT FROM 'closed' THEN RETURN 'abbrechen: ' || r::text; END IF;
      UPDATE live SET active = false WHERE goal = v_goal; UPDATE booked SET journal = true WHERE goal = v_goal;
      r := finance.fn_void_transaction(jsonb_build_object('transaction_id', p_tx));
      IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RETURN 'nach dem Abbrechen stornieren: ' || r::text; END IF;
      PERFORM pg_temp.ohne(p_tx);
      r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_goal, 'status', 'active'));
      IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RETURN 'wieder oeffnen: ' || r::text; END IF;
      PERFORM pg_temp.offen(v_goal, v_acct);
      INSERT INTO weg VALUES (p_tx);
      RETURN NULL;
    END IF;
    n := regexp_match(r->>'reason', 'estore the reserve of "([^"]+)" on "([^"]+)" to ([0-9.]+)');
    IF n IS NULL THEN RETURN 'ohne Betrag: ' || (r->>'reason'); END IF;
    SELECT id INTO v_acct FROM finance.accounts WHERE finance.fn_account_label_of(id) = n[2];
    m := regexp_match(r->>'reason', 'lower the earmark of "([^"]+)" there to ([0-9.]+)');
    v_moved := false; v_before := true;
    IF m IS NOT NULL THEN
      SELECT id INTO v_goal FROM finance.savings_goals WHERE name = m[1];
      v_amt := m[2]::numeric - pg_temp.has(v_goal, v_acct);
      r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_acct, 'amount', m[2]::numeric));
      IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RETURN 'anderes Ziel senken: ' || r::text; END IF;
      PERFORM pg_temp.put(v_goal, v_acct, v_amt, 0); v_moved := true;
    END IF;
    SELECT id INTO v_goal FROM finance.savings_goals WHERE name = n[1];
    v_amt := n[3]::numeric - pg_temp.has(v_goal, v_acct);
    r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_acct, 'amount', n[3]::numeric));
    IF (r->>'ok')::boolean THEN PERFORM pg_temp.put(v_goal, v_acct, v_amt, 0);
    ELSE RETURN 'Reserve wiederherstellen' || CASE WHEN v_moved THEN ' nach dem Senken' ELSE '' END || ': ' || r::text;
    END IF;
  END LOOP;
  RETURN 'kein Ende';
END $$;
CREATE FUNCTION pg_temp.weiter(p_tx int, p_goal int) RETURNS boolean LANGUAGE sql AS $$   -- ist Geld dieser Buchung beim Ziel schon weiter?
  SELECT EXISTS (SELECT 1 FROM leg e WHERE e.tx = p_tx AND pg_temp.has(p_goal, e.acct) < e.share) $$;
DO $$
DECLARE
  v_giro INT; v_depot INT; v_pot INT[]; v_goal INT[]; v_log TEXT; r JSONB; x RECORD; op TEXT; g INT; a INT; v_g INT; v_a INT; v_o INT; v_b INT; v_amt NUMERIC; v_c NUMERIC;
  v_run INT; v_step INT; v_due DATE; v_ok BOOLEAN; v_want BOOLEAN; v_now NUMERIC; v_cnt JSONB := '{}'; k TEXT; v_weg TEXT;
BEGIN
  FOR v_run IN 1 .. 20 LOOP
   BEGIN   -- jeder Lauf wird am Ende zurueckgenommen: viele Konten und Sparplaene in einer Transaktion machten die spaeten Laeufe zaeh
    PERFORM setseed(v_run / 25.0);
    v_log := ''; v_due := core.fn_today() + 40;
    v_giro := (finance.fn_create_account(jsonb_build_object('name', '__pgl_giro' || v_run, 'account_type', 'cash', 'opening_balance', 90000, 'opening_balance_date', core.fn_today() - 30))->>'account_id')::int;
    v_pot := ARRAY[(finance.fn_create_account(jsonb_build_object('name', '__pgl_a' || v_run, 'account_type', 'cash', 'opening_balance', 300, 'opening_balance_date', core.fn_today() - 30))->>'account_id')::int,
                   (finance.fn_create_account(jsonb_build_object('name', '__pgl_b' || v_run, 'account_type', 'cash'))->>'account_id')::int];
    v_depot := (finance.fn_create_account(jsonb_build_object('name', '__pgl_depot' || v_run, 'account_type', 'stocks_depot', 'settlement_id', v_pot[1]))->>'account_id')::int;
    INSERT INTO bal VALUES (v_pot[1], 300), (v_pot[2], 0);
    v_goal := ARRAY[]::int[];
    FOR g IN 1 .. 2 LOOP
      r := finance.fn_create_savings_goal(jsonb_build_object('name', '__pgl_z' || g || '_' || v_run, 'target_amount', 20000, 'target_date', core.fn_today() + 4000, 'account_id', v_giro, 'reserve_account_id', v_pot[g]));
      v_goal := v_goal || (r->>'goal_id')::int;
      INSERT INTO live VALUES (v_goal[g], true);
      r := finance.fn_create_savings_plan(jsonb_build_object('name', '__pgl_plan' || g || '_' || v_run, 'depot_name', '__pgl_depot' || v_run, 'isin', 'IE00TESTULM' || g, 'symbol', 'ULM' || g,
             'security_name', 'Ulmen ETF ' || g, 'amount', 50, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', core.fn_today() + 20));
      IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL lifecycle [Sparplan]: %', r; END IF;
      r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal[g], 'direction', 'deposit', 'from_account_id', v_giro, 'to_account_id', v_pot[g], 'amount', 100));
      PERFORM pg_temp.book((r->>'credit_tx_id')::int, v_goal[g], v_pot[g], 100, 100);   -- damit Abbrechen das Ziel behaelt
      -- dazu 400 hinein und richtig wieder heraus, vor allem anderen: diese Entnahme darf nie als "spaetere" genannt sein (nicht im Buch)
      FOREACH k IN ARRAY ARRAY['deposit', 'withdrawal'] LOOP
        r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal[g], 'direction', k, 'from_account_id', CASE k WHEN 'deposit' THEN v_giro ELSE v_pot[g] END,
               'to_account_id', CASE k WHEN 'deposit' THEN v_pot[g] ELSE v_giro END, 'amount', 400, 'transaction_date', core.fn_today() - 9));
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL lifecycle [alte Entnahme]: %', r; END IF;
      END LOOP;
    END LOOP;
    FOR v_step IN 1 .. 40 LOOP
      op := (ARRAY['einzahlen', 'entnehmen', 'umbuchen', 'zuordnen', 'zuordnen', 'zuordnen', 'umhaengen', 'rate', 'kaufen', 'abbrechen', 'abbrechen', 'oeffnen', 'oeffnen', 'stornieren', 'stornieren', 'ausgeben', 'ausgeben'])[1 + floor(random() * 17)::int];
      IF random() < 0.4 AND EXISTS (SELECT 1 FROM booked b JOIN live l USING (goal) WHERE l.active AND NOT b.journal AND pg_temp.weiter(b.tx, b.goal)) THEN
        op := 'stornieren'; END IF;   -- selten genug: oefter gerade dann stornieren, wenn Geld einer Einzahlung schon weiter ist
      g := 1 + floor(random() * 2)::int; a := 1 + floor(random() * 2)::int; v_amt := 10 * (1 + floor(random() * 30)::int);
      IF op NOT IN ('oeffnen', 'stornieren') AND NOT (SELECT active FROM live WHERE goal = v_goal[g]) THEN g := 3 - g; END IF;   -- das andere Ziel macht weiter
      v_g := v_goal[g]; v_o := v_goal[3 - g]; v_a := v_pot[a]; v_b := v_pot[3 - a];
      r := NULL; v_want := NULL;   -- v_want = was laut Buch herauskommen muss (NULL: nur ausfuehren)
      IF op = 'abbrechen' THEN
        CONTINUE WHEN NOT (SELECT active FROM live WHERE goal = v_g) OR NOT EXISTS (SELECT 1 FROM booked WHERE goal = v_g);   -- ohne Buchung wuerde das Ziel geloescht
        r := finance.fn_close_savings_goal(jsonb_build_object('savings_goal_name', '__pgl_z' || g || '_' || v_run)); v_want := true;
        IF r->>'action' IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'FAIL lifecycle [abbrechen] Lauf %:% -> %', v_run, v_log, r; END IF;
        UPDATE live SET active = false, voided = false, before = (SELECT sum(amt) FROM led WHERE goal = v_g) WHERE goal = v_g;
        UPDATE booked SET journal = true WHERE goal = v_g;
      ELSIF op = 'oeffnen' THEN
        CONTINUE WHEN (SELECT active FROM live WHERE goal = v_g);
        r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_g, 'status', 'active')); v_want := true;
        -- im Buch: je Topf hoechstens das Freie, nie unter 0; im Depot bleibt der Anteil
        SELECT sum(GREATEST(l.amt, 0)) AS vor, sum(n.amt) AS nach INTO x
          FROM led l CROSS JOIN LATERAL (SELECT GREATEST(CASE WHEN l.acct = v_depot THEN l.amt ELSE LEAST(l.amt, pg_temp.free(l.acct)) END, 0) AS amt) n WHERE l.goal = v_g;
        SELECT current_amount INTO v_now FROM finance.savings_goal_progress WHERE id = v_g;
        IF (r->>'reopened_amount')::numeric IS DISTINCT FROM (CASE WHEN x.nach < x.vor THEN x.nach END) THEN
          RAISE EXCEPTION 'FAIL lifecycle [oeffnen meldet %, laut Buch % von %] Lauf %:%', r->>'reopened_amount', x.nach, x.vor, v_run, v_log; END IF;
        IF r ? 'reopened_amount' THEN
          v_cnt := v_cnt || jsonb_build_object('gekuerzt', COALESCE((v_cnt->>'gekuerzt')::int, 0) + 1);
          IF v_now IS DISTINCT FROM (r->>'reopened_amount')::numeric THEN RAISE EXCEPTION 'FAIL lifecycle [nach dem Oeffnen %, gemeldet %] Lauf %:%', v_now, r->>'reopened_amount', v_run, v_log; END IF;
        ELSIF NOT (SELECT voided FROM live WHERE goal = v_g) THEN
          v_cnt := v_cnt || jsonb_build_object('voll', COALESCE((v_cnt->>'voll')::int, 0) + 1);
          IF v_now IS DISTINCT FROM (SELECT before FROM live WHERE goal = v_g) THEN
            RAISE EXCEPTION 'FAIL lifecycle [nach dem Oeffnen %, vor dem Abbrechen %] Lauf %:%', v_now, (SELECT before FROM live WHERE goal = v_g), v_run, v_log; END IF;
        END IF;
        PERFORM pg_temp.offen(v_g, v_depot);
      ELSIF op = 'stornieren' THEN
        SELECT b.tx, b.goal, b.journal, l.active, bool_or(pg_temp.has(b.goal, e.acct) < e.share) AS below INTO x
          FROM (SELECT * FROM booked k ORDER BY random() * CASE WHEN pg_temp.weiter(k.tx, k.goal) THEN 0.1 ELSE 1 END LIMIT 1) b JOIN live l ON l.goal = b.goal JOIN leg e ON e.tx = b.tx GROUP BY 1, 2, 3, 4;
        CONTINUE WHEN x.tx IS NULL;
        r := finance.fn_void_transaction(jsonb_build_object('transaction_id', x.tx));
        v_want := NOT (x.active AND x.below);   -- das Geld ist beim Ziel nicht mehr da (Einzahlung oder Kauf): abgelehnt
        IF (r->>'ok')::boolean AND v_want THEN
          PERFORM pg_temp.ohne(x.tx);   -- ist das Geld eines abgebrochenen Ziels nicht mehr frei, ist das Konto danach zu Recht ueberplant
        ELSIF NOT (r->>'ok')::boolean AND NOT v_want THEN
          v_weg := pg_temp.storno_weg(x.tx);
          k := CASE WHEN EXISTS (SELECT 1 FROM weg) THEN 'weg abbrechen' WHEN x.journal THEN 'weg Kauf' ELSE 'weg Einzahlung' END;
          v_cnt := v_cnt || jsonb_build_object(k, COALESCE((v_cnt->>k)::int, 0) + 1);
          DELETE FROM weg;
          IF v_weg IS NOT NULL THEN RAISE EXCEPTION 'FAIL lifecycle [genannter Weg endet: %] Lauf %:%', v_weg, v_run, v_log; END IF;
        END IF;
      ELSE
        CONTINUE WHEN NOT (SELECT active FROM live WHERE goal = v_g);
        IF op = 'einzahlen' THEN   -- auf ein Konto ohne Geld des Ziels lehnt die fn ab
          r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_g, 'direction', 'deposit', 'from_account_id', v_giro, 'to_account_id', v_a, 'amount', v_amt, 'transaction_date', core.fn_today() - v_step % 4));   -- die Reihenfolge der Tage ist nicht die des Eintragens
          IF (r->>'ok')::boolean THEN PERFORM pg_temp.book((r->>'credit_tx_id')::int, v_g, v_a, v_amt, v_amt); END IF;
        ELSIF op = 'entnehmen' THEN
          v_want := pg_temp.has(v_g, v_a) >= v_amt;
          r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_g, 'direction', 'withdrawal', 'from_account_id', v_a, 'to_account_id', v_giro, 'amount', v_amt, 'transaction_date', core.fn_today() - v_step % 3));
          IF (r->>'ok')::boolean THEN PERFORM pg_temp.book((r->>'debit_tx_id')::int, v_g, v_a, -v_amt, -v_amt); END IF;
        ELSIF op = 'umbuchen' THEN
          v_want := pg_temp.has(v_g, v_a) >= v_amt;
          r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_g, 'direction', 'relocate', 'from_account_id', v_a, 'to_account_id', v_b, 'amount', v_amt));
          IF (r->>'ok')::boolean THEN
            PERFORM pg_temp.book((r->>'credit_tx_id')::int, v_g, v_a, -v_amt, -v_amt);
            PERFORM pg_temp.book((r->>'credit_tx_id')::int, v_g, v_b, v_amt, v_amt);
          END IF;
        ELSIF op = 'zuordnen' THEN   -- oft alles, was frei ist: dann fehlt es einem abgebrochenen Ziel beim Oeffnen
          IF random() < 0.6 AND pg_temp.free(v_a) > 0 THEN v_amt := pg_temp.free(v_a); END IF;
          v_want := pg_temp.free(v_a) >= v_amt;
          r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_g, 'account_id', v_a, 'amount', pg_temp.has(v_g, v_a) + v_amt));
          IF (r->>'ok')::boolean THEN PERFORM pg_temp.put(v_g, v_a, v_amt, 0); END IF;
        ELSIF op = 'umhaengen' THEN   -- dem anderen Ziel geben: hier senken, dort um denselben Betrag anheben
          v_amt := LEAST(v_amt, pg_temp.has(v_g, v_a)); v_want := pg_temp.free(v_a) >= 0;   -- ueberplant: Senken geht, Anheben nicht
          CONTINUE WHEN v_amt <= 0 OR NOT (SELECT active FROM live WHERE goal = v_o);
          r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_g, 'account_id', v_a, 'amount', pg_temp.has(v_g, v_a) - v_amt));
          IF (r->>'ok')::boolean THEN
            PERFORM pg_temp.put(v_g, v_a, -v_amt, 0);
            r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_o, 'account_id', v_a, 'amount', pg_temp.has(v_o, v_a) + v_amt));
            IF (r->>'ok')::boolean THEN PERFORM pg_temp.put(v_o, v_a, v_amt, 0); END IF;
          END IF;
        ELSIF op = 'ausgeben' THEN   -- eine gewoehnliche Ausgabe ohne Ziel: sie nimmt auch Geld, das ein Ziel haelt
          v_amt := LEAST(v_amt, (SELECT amt FROM bal WHERE acct = v_a));
          CONTINUE WHEN v_amt <= 0;
          INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, -v_amt, core.fn_today(), 'other');
          UPDATE bal SET amt = amt - v_amt WHERE acct = v_a;
          UPDATE bal SET over = true WHERE pg_temp.free(acct) < 0;
          r := '{"ok":true}';
        ELSIF op = 'rate' THEN   -- fliesst in den Topf der Rate, den ein Umzug verlegt
          SELECT rp.id, rp.target_account_id AS pot INTO x FROM finance.savings_goals sg JOIN finance.recurring_payments rp ON rp.id = sg.recurring_payment_id WHERE sg.id = v_g;
          v_due := v_due + 1; v_want := true;
          r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', x.id, 'due_date', v_due, 'transaction_date', core.fn_today(), 'amount', v_amt));
          IF (r->>'ok')::boolean THEN PERFORM pg_temp.book((r->>'credit_tx_id')::int, v_g, x.pot, v_amt, v_amt); END IF;
        ELSIF op = 'kaufen' THEN   -- vom ersten Topf: erst Geld des Ziels, der Rest ist frei und zaehlt neu
          v_a := v_pot[1]; v_c := LEAST(pg_temp.has(v_g, v_a), v_amt);
          CONTINUE WHEN pg_temp.free(v_a) < v_amt - v_c;
          SELECT id, recurring_payment_id AS rp, savings_goal_id AS goal INTO x FROM finance.savings_plans WHERE name = '__pgl_plan' || g || '_' || v_run;
          IF x.goal IS NULL THEN   -- Abbrechen hat den Plan geloest
            r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_g, 'link_savings_plan_name', '__pgl_plan' || g || '_' || v_run));
            IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL lifecycle [verknuepfen] Lauf %:% -> %', v_run, v_log, r; END IF;
          END IF;
          v_due := v_due + 1; v_want := true;
          r := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_a, 'isin', 'IE00TESTULM' || g, 'symbol', 'ULM' || g, 'name', 'Ulmen ETF ' || g,
                 'shares', v_amt / 10, 'price_per_share', 10, 'price_currency_confirmed', true, 'recurring_payment_id', x.rp, 'due_date', v_due));
          IF (r->>'ok')::boolean THEN
            PERFORM pg_temp.book((r->>'buy_tx_id')::int, v_g, v_depot, v_amt, 0, true);
            PERFORM pg_temp.book((r->>'buy_tx_id')::int, v_g, v_a, -v_c, -v_amt, true);
          END IF;
        END IF;
      END IF;
      v_ok  := (r->>'ok')::boolean;
      v_log := v_log || format(' %s(Ziel %s, Topf %s, %s)%s', op, g, a, v_amt, CASE WHEN v_ok THEN '' ELSE '=abgelehnt' END);
      IF v_ok IS DISTINCT FROM COALESCE(v_want, v_ok) THEN RAISE EXCEPTION 'FAIL lifecycle [% erwartet %] Lauf %:% -> %', op, v_want, v_run, v_log, r; END IF;
      k := op || CASE WHEN v_ok THEN '' ELSE ' abgelehnt' END;
      v_cnt := v_cnt || jsonb_build_object(k, COALESCE((v_cnt->>k)::int, 0) + 1);

      -- Buch gegen Datenbank
      FOR x IN SELECT v.goal, c.id AS acct, pg_temp.has(v.goal, c.id) AS want, COALESCE(CASE WHEN c.id = v_depot THEN s.share_eur ELSE s.share_native END, 0) AS got
                 FROM live v CROSS JOIN unnest(v_pot || v_depot) c(id) LEFT JOIN finance.savings_goal_account_share s ON s.goal_id = v.goal AND s.account_id = c.id
                WHERE v.active LOOP
        IF x.got <> x.want OR x.got < 0 THEN
          RAISE EXCEPTION 'FAIL lifecycle [Ziel % haelt % auf %, laut Buch %] Lauf %:%', array_position(v_goal, x.goal), x.got, (SELECT name FROM finance.accounts WHERE id = x.acct), x.want, v_run, v_log; END IF;
      END LOOP;
      FOR x IN SELECT b.acct, b.amt, b.over, ab.balance, pg_temp.free(b.acct) AS free FROM bal b JOIN finance.account_balances ab ON ab.account_id = b.acct LOOP
        IF x.balance <> x.amt OR finance.fn_account_free_balance(x.acct) <> x.free OR (x.free < 0 AND NOT x.over) THEN RAISE EXCEPTION 'FAIL lifecycle [Topf %: Saldo %, laut Buch %, frei %] Lauf %:%', x.acct, x.balance, x.amt, x.free, v_run, v_log; END IF;
      END LOOP;
      UPDATE bal SET over = false WHERE pg_temp.free(acct) >= 0;
    END LOOP;
    RAISE EXCEPTION USING ERRCODE = 'ZZ001', MESSAGE = 'Lauf fertig';
   EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL;
   END;
  END LOOP;
  FOREACH k IN ARRAY ARRAY['einzahlen', 'entnehmen', 'entnehmen abgelehnt', 'umbuchen', 'zuordnen', 'zuordnen abgelehnt', 'umhaengen', 'rate', 'kaufen', 'abbrechen', 'voll', 'gekuerzt', 'stornieren', 'stornieren abgelehnt', 'weg Einzahlung', 'ausgeben', 'weg abbrechen'] LOOP
    IF COALESCE((v_cnt->>k)::int, 0) < 3 THEN RAISE EXCEPTION 'FAIL lifecycle [zu wenig geprueft: %]: %', k, v_cnt; END IF;
  END LOOP;
  RAISE NOTICE 'PASS lifecycle %', v_cnt;
END $$;
ROLLBACK;
