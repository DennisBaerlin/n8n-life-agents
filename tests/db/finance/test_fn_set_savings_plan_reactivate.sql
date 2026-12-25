-- tests/db/finance/test_fn_set_savings_plan_reactivate.sql
-- fn_set_savings_plan status=active nach fn_close_savings_plan oder einer Pause, mit und ohne geplante Betragsaenderung.
--   Der Plan laeuft mit dem Betrag weiter, der beim Schliessen galt; mit ihm gekuendigte Aenderungen entfallen und stehen auf der
--   Karte. Nur pausiert bleibt die Aenderung. Am Ende: eine geplante Aenderung korrigieren oder zuruecknehmen. Plaene: 150 am Monatsersten, geplant 200 ab heute + 100 Tage.
BEGIN;

CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
CREATE FUNCTION pg_temp.rp(p_name text) RETURNS int LANGUAGE sql AS $$ SELECT recurring_payment_id FROM finance.savings_plans WHERE name = p_name $$;
-- offene Ausfuehrungen der naechsten sieben Monate: '<Datum>=<Betrag> ...'
CREATE FUNCTION pg_temp.due(p_name text) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(o.due_date || '=' || abs(r.amount)::int, ' ' ORDER BY o.due_date), '-')
      FROM finance.fn_recurring_due_open(pg_temp.m(1), pg_temp.m(8) - 1) o JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
     WHERE r.id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(p_name))) $$;
-- Soll: am Ersten jedes Monats ab p_start, bis p_chg 150, danach 200 (NULL = keine Aenderung)
CREATE FUNCTION pg_temp.soll(p_chg date, p_start date DEFAULT NULL) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(pg_temp.m(k) || '=' || CASE WHEN pg_temp.m(k) >= p_chg THEN 200 ELSE 150 END, ' ' ORDER BY k)
      FROM generate_series(1, 7) k WHERE p_start IS NULL OR pg_temp.m(k) >= p_start $$;
CREATE FUNCTION pg_temp.notes(p_r jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(replace(l->>'value', 'finance.note.', '') || '@' || (l->'params'->'date'->>'value')
                               || '=' || (l->'params'->'amount'->>'value')::numeric::int, ' '), '')
      FROM jsonb_array_elements(COALESCE(p_r->'card_lines', '[]')) l WHERE l->>'value' LIKE 'finance.note.recurring_%' $$;
CREATE FUNCTION pg_temp.setplan(p_name text, p_more jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name', p_name) || p_more) $$;
CREATE FUNCTION pg_temp.closeplan(p_name text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  r := finance.fn_close_savings_plan(jsonb_build_object('savings_plan_name', p_name));
  IF r->>'action' IS DISTINCT FROM 'closed' OR pg_temp.due(p_name) <> '-' THEN RAISE EXCEPTION 'SETUP FAIL [% schliessen]: % | %', p_name, r, pg_temp.due(p_name); END IF;
END $$;
-- Plan mit einer gebuchten Ausfuehrung (sonst loescht fn_close_savings_plan ihn ganz), nichts ueberfaellig
CREATE FUNCTION pg_temp.mkplan(p_name text, p_planned boolean, p_close boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  r := finance.fn_create_savings_plan(jsonb_build_object('name', p_name, 'depot_name', '__ssr_depot__', 'isin', 'IE00B4L5Y983', 'symbol', 'IUSQ',
         'security_name', 'Testfonds', 'amount', 150, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', pg_temp.m(-1)));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [% anlegen]: %', p_name, r; END IF;
  r := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name', p_name, 'shares', 1.5, 'price_per_share', 100));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [% buchen]: %', p_name, r; END IF;
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
    SELECT o.recurring_payment_id, o.due_date FROM finance.fn_recurring_due_open(core.fn_today()) o WHERE o.recurring_payment_id = pg_temp.rp(p_name) ON CONFLICT DO NOTHING;
  IF p_planned THEN r := pg_temp.setplan(p_name, jsonb_build_object('new_amount', 200, 'valid_from', core.fn_today() + 100)); END IF;
  IF pg_temp.due(p_name) IS DISTINCT FROM pg_temp.soll(CASE WHEN p_planned THEN core.fn_today() + 100 END) THEN
    RAISE EXCEPTION 'SETUP FAIL [% geplant]: % | %', p_name, r, pg_temp.due(p_name); END IF;
  IF p_close THEN PERFORM pg_temp.closeplan(p_name); END IF;
END $$;

DO $$
DECLARE a int; g int; r jsonb; v_n int; v_chg date := core.fn_today() + 100; v_row text; v_old int;
BEGIN
  a := (finance.fn_create_account(jsonb_build_object('name', '__ssr_giro__', 'account_type', 'cash', 'opening_balance', '9000', 'opening_balance_date', pg_temp.m(-3)))->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__ssr_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', a));

  -- P1 geschlossen ohne geplante Aenderung: laeuft wieder, die naechste Ausfuehrung steht in der Antwort
  PERFORM pg_temp.mkplan('__ssr_p1__', false, true);
  r := pg_temp.setplan('__ssr_p1__', '{"status":"active"}');
  IF (r->>'reopened')::boolean IS DISTINCT FROM true OR pg_temp.due('__ssr_p1__') IS DISTINCT FROM pg_temp.soll(NULL)
     OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) OR pg_temp.notes(r) <> '' THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P1 geschlossen]: % | %', r, pg_temp.due('__ssr_p1__'); END IF;

  -- P2 mit geplanter Aenderung, an ein Sparziel gebunden: 150 laeuft weiter (nicht sofort 200), die Bindung bleibt
  PERFORM pg_temp.mkplan('__ssr_p2__', true, false);
  INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('__ssr_ziel__', 5000, pg_temp.m(24)) RETURNING id INTO g;
  UPDATE finance.savings_plans SET savings_goal_id = g WHERE name = '__ssr_p2__';
  PERFORM pg_temp.closeplan('__ssr_p2__');
  r := pg_temp.setplan('__ssr_p2__', '{"status":"active"}');
  IF (r->>'reopened')::boolean IS DISTINCT FROM true OR pg_temp.due('__ssr_p2__') IS DISTINCT FROM pg_temp.soll(NULL)
     OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_change_dropped@' || v_chg || '=150' THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P2 geplante Aenderung]: % | % | %', r, pg_temp.due('__ssr_p2__'), pg_temp.notes(r); END IF;
  IF NOT EXISTS (SELECT 1 FROM finance.savings_plans s JOIN finance.recurring_payments x ON x.id = s.recurring_payment_id
                  WHERE s.name = '__ssr_p2__' AND s.savings_goal_id = g AND s.status = 'active' AND x.id = (r->>'recurring_payment_id')::int
                    AND x.predecessor_id = (r->>'previous_rp_id')::int AND x.valid_from = GREATEST(core.fn_today(), pg_temp.m(0) + 1)) THEN   -- am Ersten ist heute schon erledigt
    RAISE EXCEPTION 'FAIL savings plan reactivate [P2 Sparziel und Kette]: %', r; END IF;

  -- P3 nur pausiert: die geplante Aenderung kommt wie geplant und wird genannt
  PERFORM pg_temp.mkplan('__ssr_p3__', true, false);
  r := pg_temp.setplan('__ssr_p3__', '{"status":"paused"}');
  r := pg_temp.setplan('__ssr_p3__', '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR r ? 'reopened' OR pg_temp.due('__ssr_p3__') IS DISTINCT FROM pg_temp.soll(v_chg)
     OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) OR r->>'later_planned' IS DISTINCT FROM '200.00 from ' || v_chg
     OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_planned_next@' || v_chg || '=200' THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P3 pausiert]: % | % | %', r, pg_temp.due('__ssr_p3__'), pg_temp.notes(r); END IF;
  -- laeuft schon, nur Notiz: keine Hinweise
  r := pg_temp.setplan('__ssr_p3__', '{"status":"active","notes":"x"}');
  IF r ? 'first_due' OR pg_temp.notes(r) <> '' OR pg_temp.due('__ssr_p3__') IS DISTINCT FROM pg_temp.soll(v_chg) THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P3 laeuft schon]: %', r; END IF;

  -- P4 neuer Betrag im selben Aufruf: abgelehnt, nichts geschrieben; nacheinander gilt er ab der naechsten Ausfuehrung
  PERFORM pg_temp.mkplan('__ssr_p4__', true, true);
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  SELECT s::text INTO v_row FROM finance.savings_plans s WHERE name = '__ssr_p4__';
  r := pg_temp.setplan('__ssr_p4__', '{"status":"active","new_amount":180}');
  IF r->>'code' IS DISTINCT FROM 'status_separately' OR r->>'reason' NOT LIKE '%status active first%first_due%' OR (SELECT count(*) FROM finance.recurring_payments) <> v_n
     OR (SELECT s::text FROM finance.savings_plans s WHERE name = '__ssr_p4__') IS DISTINCT FROM v_row OR pg_temp.due('__ssr_p4__') <> '-' THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P4 zusammen]: %', r; END IF;
  r := pg_temp.setplan('__ssr_p4__', '{"status":"active"}');
  r := pg_temp.setplan('__ssr_p4__', jsonb_build_object('new_amount', 180, 'valid_from', r->>'first_due'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__ssr_p4__') IS DISTINCT FROM replace(pg_temp.soll(NULL), '=150', '=180') THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P4 nacheinander]: % | %', r, pg_temp.due('__ssr_p4__'); END IF;

  -- P5 Ablehnungen schreiben nichts, auch nicht die uebrigen Felder des Aufrufs: keine Ausfuehrung mehr vor dem Ende; falsches Format
  PERFORM pg_temp.mkplan('__ssr_p5__', false, false);
  r := pg_temp.setplan('__ssr_p5__', '{"status":"paused"}');
  UPDATE finance.recurring_payments SET valid_to = core.fn_today() + 1 WHERE id = pg_temp.rp('__ssr_p5__');
  SELECT s::text INTO v_row FROM finance.savings_plans s WHERE name = '__ssr_p5__';
  IF pg_temp.m(1) > core.fn_today() + 1 THEN
    r := pg_temp.setplan('__ssr_p5__', '{"status":"active","asset_class":"world","notes":"neu"}');
    IF r->>'code' IS DISTINCT FROM 'no_payment_left' OR (SELECT s::text FROM finance.savings_plans s WHERE name = '__ssr_p5__') IS DISTINCT FROM v_row
       OR (SELECT status::text FROM finance.recurring_payments WHERE id = pg_temp.rp('__ssr_p5__')) <> 'paused' THEN
      RAISE EXCEPTION 'FAIL savings plan reactivate [P5 Ablehnung]: % | %', r, (SELECT s::text FROM finance.savings_plans s WHERE name = '__ssr_p5__'); END IF;
  END IF;
  PERFORM pg_temp.mkplan('__ssr_p5b__', true, true);
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.setplan('__ssr_p5b__', '{"status":"active","asset_class":"MSCI World"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR (SELECT count(*) FROM finance.recurring_payments) <> v_n OR pg_temp.due('__ssr_p5b__') <> '-' THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P5 Format]: %', r; END IF;

  -- P6 Neustart an einem spaeteren Tag: vor dem Stichtag der Aenderung entfaellt sie, danach gilt ihr Betrag
  r := pg_temp.setplan('__ssr_p5b__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(2)));
  IF pg_temp.due('__ssr_p5b__') IS DISTINCT FROM pg_temp.soll(NULL, pg_temp.m(2)) OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(2)
     OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_change_dropped@' || v_chg || '=150' THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P6 davor]: % | %', r, pg_temp.due('__ssr_p5b__'); END IF;
  PERFORM pg_temp.mkplan('__ssr_p6__', true, true);
  r := pg_temp.setplan('__ssr_p6__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5)));
  IF pg_temp.due('__ssr_p6__') IS DISTINCT FROM pg_temp.soll(v_chg, pg_temp.m(5)) OR pg_temp.notes(r) <> '' OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(5)
     OR (r->>'first_due_amount')::numeric IS DISTINCT FROM 200 THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P6 danach]: % | %', r, pg_temp.due('__ssr_p6__'); END IF;
  -- pausiert mit kuenftigem Ende, Neustart erst nach diesem Ende: bis dahin bleibt er pausiert
  PERFORM pg_temp.mkplan('__ssr_p6b__', false, false);
  r := pg_temp.setplan('__ssr_p6b__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  r := pg_temp.setplan('__ssr_p6b__', '{"status":"paused"}');
  r := pg_temp.setplan('__ssr_p6b__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  IF (r->>'reopened')::boolean IS DISTINCT FROM true OR pg_temp.due('__ssr_p6b__') IS DISTINCT FROM pg_temp.soll(NULL, pg_temp.m(4)) THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P6 Pause bis zum Ende]: % | %', r, pg_temp.due('__ssr_p6b__'); END IF;

  -- P7 feste Ausfuehrungstage des Depots bleiben: 2./9./16./23. zu 150
  UPDATE finance.accounts SET plan_execution_days = '{2,9,16,23}' WHERE name = '__ssr_depot__';
  r := finance.fn_create_savings_plan(jsonb_build_object('name', '__ssr_p7__', 'depot_name', '__ssr_depot__', 'isin', 'IE00B3RBWM25', 'symbol', 'VWCE',
         'security_name', 'Testfonds Zwei', 'amount', 150, 'schedule_interval', 1, 'schedule_unit', 'week', 'first_payment_date', pg_temp.m(-1) + 1));
  v_old := (r->>'recurring_payment_id')::int;
  r := finance.fn_book_savings_plan_execution('{"savings_plan_name":"__ssr_p7__","shares":1.5,"price_per_share":100}');
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
    SELECT o.recurring_payment_id, o.due_date FROM finance.fn_recurring_due_open(core.fn_today()) o WHERE o.recurring_payment_id = v_old ON CONFLICT DO NOTHING;
  v_row := pg_temp.due('__ssr_p7__');
  r := pg_temp.setplan('__ssr_p7__', jsonb_build_object('new_amount', 200, 'valid_from', v_chg));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR v_row NOT LIKE '%-02=150 %-09=150 %-16=150 %-23=150%' THEN RAISE EXCEPTION 'SETUP FAIL [P7]: % | %', r, v_row; END IF;
  PERFORM pg_temp.closeplan('__ssr_p7__');
  r := pg_temp.setplan('__ssr_p7__', '{"status":"active"}');
  IF pg_temp.due('__ssr_p7__') IS DISTINCT FROM v_row OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_change_dropped@' || v_chg || '=150'
     OR (SELECT schedule_days_of_month FROM finance.recurring_payments WHERE id = (r->>'recurring_payment_id')::int) IS DISTINCT FROM '{2,9,16,23}'::smallint[] THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P7 Ausfuehrungstage]: % | %', r, pg_temp.due('__ssr_p7__'); END IF;
  -- P8 am Ausfuehrungstag geschlossen und wieder aktiv: beginnt morgen, das ist keine geplante Aenderung
  UPDATE finance.accounts SET plan_execution_days = NULL WHERE name = '__ssr_depot__';
  r := finance.fn_create_savings_plan(jsonb_build_object('name', '__ssr_p8__', 'depot_name', '__ssr_depot__', 'isin', 'IE00B3RBWM25', 'symbol', 'VWCE',
         'security_name', 'Testfonds Zwei', 'amount', 150, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', core.fn_today()));
  r := finance.fn_book_savings_plan_execution('{"savings_plan_name":"__ssr_p8__","shares":1.5,"price_per_share":100}');
  PERFORM pg_temp.closeplan('__ssr_p8__');
  r := pg_temp.setplan('__ssr_p8__', '{"status":"active"}');
  IF (r->>'reopened')::boolean IS DISTINCT FROM true OR pg_temp.notes(r) <> '' OR r ? 'later_planned' OR (r->>'first_due')::date <= core.fn_today() THEN
    RAISE EXCEPTION 'FAIL savings plan reactivate [P8 am Ausfuehrungstag]: %', r; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [wieder aktiv: geschlossen, geplante Aenderung, Sparziel, pausiert, neuer Betrag, Ablehnung, spaeterer Start, Ausfuehrungstage]';
END $$;
-- Geplante Betragsaenderung korrigieren oder zuruecknehmen (150, geplant 200 ab heute + 100 Tage), wie das Werkzeug: Probelauf, dann
-- Schreiben mit dessen effective-Werten
CREATE FUNCTION pg_temp.viacard(p_name text, p_more jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE p jsonb := jsonb_build_object('savings_plan_name', p_name) || p_more; d jsonb; r jsonb;
BEGIN
  d := core.fn_dry_run('finance.fn_set_savings_plan(jsonb)'::regprocedure, p);
  IF (d->>'ok')::boolean IS DISTINCT FROM true THEN RETURN d; END IF;
  r := finance.fn_set_savings_plan(p || COALESCE(d->'effective', '{}'));
  IF (r - 'recurring_payment_id' - 'previous_rp_id') IS DISTINCT FROM (d - 'recurring_payment_id' - 'previous_rp_id' - 'dry_run') THEN
    RAISE EXCEPTION 'FAIL savings plan planned [Karte und Buchung verschieden, %]: % | %', p_name, d, r; END IF;
  RETURN r;
END $$;

DO $$
DECLARE r jsonb; v_chg date := core.fn_today() + 100; v_chg2 date := core.fn_today() + 170; v_name text; v_more jsonb;
BEGIN
  -- G1 "doch 150" ohne Tag: die geplante Aenderung faellt weg, die Karte nennt ihren Tag
  PERFORM pg_temp.mkplan('__ssr_g1__', true, false);
  r := pg_temp.viacard('__ssr_g1__', '{"new_amount":"150"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__ssr_g1__') IS DISTINCT FROM pg_temp.soll(NULL)
     OR (r->'effective'->>'valid_from')::date IS DISTINCT FROM v_chg OR (r->>'planned_from')::date IS DISTINCT FROM v_chg
     OR (r->>'previous_amount')::numeric IS DISTINCT FROM 200 OR pg_temp.notes(r) NOT LIKE '%@' || v_chg || '=150%' THEN
    RAISE EXCEPTION 'FAIL savings plan planned [G1 doch 150]: % | %', r, pg_temp.due('__ssr_g1__'); END IF;
  -- G2/G3 "doch 180", ohne Tag und mit dem geplanten Tag: gilt ab dem geplanten Tag, davor bleibt 150
  FOR v_name, v_more IN VALUES ('__ssr_g2__', '{}'::jsonb), ('__ssr_g3__', jsonb_build_object('valid_from', v_chg)) LOOP
    PERFORM pg_temp.mkplan(v_name, true, false);
    r := pg_temp.viacard(v_name, '{"new_amount":"180"}'::jsonb || v_more);
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(v_name) IS DISTINCT FROM replace(pg_temp.soll(v_chg), '=200', '=180')
       OR (r->'effective'->>'valid_from')::date IS DISTINCT FROM v_chg OR (r->>'monthly_amount')::numeric IS DISTINCT FROM 180
       OR (r->>'split')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL savings plan planned [% doch 180]: % | %', v_name, r, pg_temp.due(v_name); END IF;
  END LOOP;
  -- G4 derselbe Betrag wie geplant: nichts zu aendern; mit einer Notiz wird nur sie gespeichert
  r := pg_temp.viacard('__ssr_g3__', '{"new_amount":"180"}');
  IF r->>'code' IS DISTINCT FROM 'no_change' OR (r->>'amount_per_execution')::numeric IS DISTINCT FROM 180 THEN
    RAISE EXCEPTION 'FAIL savings plan planned [G4 gleich]: %', r; END IF;
  r := pg_temp.viacard('__ssr_g3__', '{"new_amount":"180","notes":"so bleibt es"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT notes FROM finance.savings_plans WHERE name = '__ssr_g3__') IS DISTINCT FROM 'so bleibt es'
     OR pg_temp.due('__ssr_g3__') IS DISTINCT FROM replace(pg_temp.soll(v_chg), '=200', '=180') THEN
    RAISE EXCEPTION 'FAIL savings plan planned [G4 mit Notiz]: %', r; END IF;
  -- G5 eine spaetere zweite Aenderung geht dazu; danach ohne Tag -> welche? (mit dem Feldnamen dieses Werkzeugs), nichts geschrieben
  r := pg_temp.viacard('__ssr_g3__', jsonb_build_object('new_amount', '250', 'valid_from', v_chg2));
  IF (r->>'split')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL savings plan planned [G5 zweite]: %', r; END IF;
  FOR v_more IN VALUES ('{}'::jsonb), (jsonb_build_object('valid_from', core.fn_today() + 40)) LOOP
    r := pg_temp.viacard('__ssr_g3__', '{"new_amount":"150"}'::jsonb || v_more);
    IF r->>'code' IS DISTINCT FROM 'planned_change' OR position('valid_from = its date' IN r->>'reason') = 0 OR position('effective_from' IN r->>'reason') > 0
       OR position(v_chg::text IN r->>'reason') = 0 OR position(v_chg2::text IN r->>'reason') = 0 THEN
      RAISE EXCEPTION 'FAIL savings plan planned [G5 welche, %]: %', v_more, r; END IF;
  END LOOP;
  -- G6 die erste von zweien: nur sie aendert sich, die spaetere wird genannt
  r := pg_temp.viacard('__ssr_g3__', jsonb_build_object('new_amount', '190', 'valid_from', v_chg));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR r->>'later_planned' NOT LIKE '%250%' || v_chg2 || '%' OR (r->>'previous_amount')::numeric IS DISTINCT FROM 180
     OR (SELECT string_agg(abs(x.amount)::int || '@' || x.valid_from, ' ' ORDER BY x.valid_from) FROM finance.recurring_payments x
          WHERE x.id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp('__ssr_g3__'))) AND x.valid_from > core.fn_today())
        IS DISTINCT FROM '190@' || v_chg || ' 250@' || v_chg2 THEN
    RAISE EXCEPTION 'FAIL savings plan planned [G6 erste von zweien]: %', r; END IF;
  -- G7 ungueltiger Betrag bleibt eine Ablehnung ohne Write
  r := pg_temp.viacard('__ssr_g2__', '{"new_amount":"0"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT LIKE '%positive%' THEN RAISE EXCEPTION 'FAIL savings plan planned [G7 Betrag 0]: %', r; END IF;
  RAISE NOTICE 'PASS fn_set_savings_plan [geplante Aenderung: zuruecknehmen, korrigieren, gleich, mehrere, erste von zweien]';
END $$;

ROLLBACK;
