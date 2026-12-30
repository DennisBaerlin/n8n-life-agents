-- tests/db/finance/test_fn_resume_plan_from.sql
-- fn_set_savings_plan: "ab <Monat> pausieren" und "ab <Monat> wieder". Eine Pause beginnt immer heute; der genannte Weg fuehrt zum Ziel.
--   Fortsetzen ab einem spaeteren Tag: davor keine Ausfuehrung, die Uebersicht nennt denselben Termin wie die Karte. Plaene: 150 am Monatsersten.
BEGIN;

CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
CREATE FUNCTION pg_temp.rp(p_name text) RETURNS int LANGUAGE sql AS $$ SELECT recurring_payment_id FROM finance.savings_plans WHERE name = p_name $$;
CREATE FUNCTION pg_temp.due(p_name text) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(o.due_date || '=' || abs(r.amount)::int, ' ' ORDER BY o.due_date), '-')
      FROM finance.fn_recurring_due_open(pg_temp.m(1), pg_temp.m(8) - 1) o JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
     WHERE r.id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(p_name))) $$;
-- Monatserste p_a..p_b zu 150
CREATE FUNCTION pg_temp.soll(p_a int, p_b int) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(pg_temp.m(k) || '=150', ' ' ORDER BY k) FROM generate_series(p_a, p_b) k $$;
CREATE FUNCTION pg_temp.next_shown(p_name text) RETURNS date LANGUAGE sql AS $$ SELECT next_execution FROM finance.savings_plan_overview WHERE name = p_name $$;
CREATE FUNCTION pg_temp.viacard(p_name text, p_more jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE p jsonb := jsonb_build_object('savings_plan_name', p_name) || p_more; d jsonb; r jsonb;
BEGIN
  d := core.fn_dry_run('finance.fn_set_savings_plan(jsonb)'::regprocedure, p);
  IF (d->>'ok')::boolean IS DISTINCT FROM true THEN RETURN d; END IF;
  r := finance.fn_set_savings_plan(p || COALESCE(d->'effective', '{}'));
  IF (r - 'recurring_payment_id' - 'previous_rp_id') IS DISTINCT FROM (d - 'recurring_payment_id' - 'previous_rp_id' - 'dry_run') THEN
    RAISE EXCEPTION 'FAIL resume from [Karte und Buchung verschieden, %]: % | %', p_name, d, r; END IF;
  RETURN r;
END $$;
CREATE FUNCTION pg_temp.running(p_name text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  r := finance.fn_create_savings_plan(jsonb_build_object('name', p_name, 'depot_name', '__rpf_depot__', 'isin', 'IE00B4L5Y983', 'symbol', 'IUSQ',
         'security_name', 'Testfonds', 'amount', 150, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', pg_temp.m(-1)));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [% anlegen]: %', p_name, r; END IF;
  r := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name', p_name, 'shares', 1.5, 'price_per_share', 100));
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
    SELECT o.recurring_payment_id, o.due_date FROM finance.fn_recurring_due_open(core.fn_today()) o WHERE o.recurring_payment_id = pg_temp.rp(p_name) ON CONFLICT DO NOTHING;
END $$;

DO $$
DECLARE a int; r jsonb; v_n int;
BEGIN
  a := (finance.fn_create_account(jsonb_build_object('name', '__rpf_giro__', 'account_type', 'cash', 'opening_balance', '9000', 'opening_balance_date', pg_temp.m(-3)))->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__rpf_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', a));

  -- P1 "ab Monat 3 pausieren": nichts geschrieben, Grund nennt den letzten Tag; dieser Weg geht bis zum Ende, auch "ab Monat 5 wieder"
  PERFORM pg_temp.running('__rpf_p1__');
  r := pg_temp.viacard('__rpf_p1__', jsonb_build_object('status', 'paused', 'valid_from', pg_temp.m(3)));
  IF r->>'code' IS DISTINCT FROM 'pause_period' OR position('valid_to = ' || (pg_temp.m(3) - 1) IN r->>'reason') = 0 OR pg_temp.due('__rpf_p1__') IS DISTINCT FROM pg_temp.soll(1, 7)
     OR (SELECT status::text FROM finance.savings_plans WHERE name = '__rpf_p1__') <> 'active' THEN RAISE EXCEPTION 'FAIL resume from [P1 Pause ab]: % | %', r, pg_temp.due('__rpf_p1__'); END IF;
  r := pg_temp.viacard('__rpf_p1__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  IF pg_temp.due('__rpf_p1__') IS DISTINCT FROM pg_temp.soll(1, 2) OR (r->>'last_execution')::date IS DISTINCT FROM pg_temp.m(2) THEN RAISE EXCEPTION 'FAIL resume from [P1 Ende]: %', r; END IF;
  r := pg_temp.viacard('__rpf_p1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5)));
  IF pg_temp.due('__rpf_p1__') IS DISTINCT FROM pg_temp.soll(1, 2) || ' ' || pg_temp.soll(5, 7) THEN RAISE EXCEPTION 'FAIL resume from [P1 wieder]: % | %', r, pg_temp.due('__rpf_p1__'); END IF;
  -- P1b umentschieden, "doch erst ab Monat 6", dann "doch schon ab Monat 4": nur der Neustart wandert, die Ausfuehrungen vor dem Ende bleiben
  r := pg_temp.viacard('__rpf_p1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(6)));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__rpf_p1__') IS DISTINCT FROM pg_temp.soll(1, 2) || ' ' || pg_temp.soll(6, 7) OR (r->>'resumes_on')::date IS DISTINCT FROM pg_temp.m(6) THEN
    RAISE EXCEPTION 'FAIL resume from [P1b spaeter]: % | %', r, pg_temp.due('__rpf_p1__'); END IF;
  r := pg_temp.viacard('__rpf_p1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__rpf_p1__') IS DISTINCT FROM pg_temp.soll(1, 2) || ' ' || pg_temp.soll(4, 7) OR (r->>'resumes_on')::date IS DISTINCT FROM pg_temp.m(4)
     OR pg_temp.next_shown('__rpf_p1__') IS DISTINCT FROM pg_temp.m(1) THEN RAISE EXCEPTION 'FAIL resume from [P1b frueher]: % | %', r, pg_temp.due('__rpf_p1__'); END IF;
  -- P1c eine geplante Aenderung nach dem Pausenbeginn: der Grund nennt sie und den Weg, und der geht
  PERFORM pg_temp.running('__rpf_p1c__');
  r := pg_temp.viacard('__rpf_p1c__', jsonb_build_object('new_amount', '200', 'valid_from', pg_temp.m(5)));
  r := pg_temp.viacard('__rpf_p1c__', jsonb_build_object('status', 'paused', 'valid_from', pg_temp.m(3)));
  IF r->>'code' IS DISTINCT FROM 'pause_period' OR position('valid_from = ' || pg_temp.m(5) IN r->>'reason') = 0 THEN RAISE EXCEPTION 'FAIL resume from [P1c Grund]: %', r; END IF;
  r := pg_temp.viacard('__rpf_p1c__', jsonb_build_object('new_amount', '150', 'valid_from', pg_temp.m(5)));
  r := pg_temp.viacard('__rpf_p1c__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  IF pg_temp.due('__rpf_p1c__') IS DISTINCT FROM pg_temp.soll(1, 2) THEN RAISE EXCEPTION 'FAIL resume from [P1c Weg]: % | %', r, pg_temp.due('__rpf_p1c__'); END IF;
  -- P2 bis zum genannten Tag kommt keine Ausfuehrung mehr: der Rat ist die Pause sofort, und sie geht
  IF core.fn_today() + 1 < pg_temp.m(1) THEN
    PERFORM pg_temp.running('__rpf_p2__');
    r := pg_temp.viacard('__rpf_p2__', jsonb_build_object('status', 'paused', 'valid_from', core.fn_today() + 1));
    IF r->>'code' IS DISTINCT FROM 'pause_period' OR position('valid_to' IN r->>'reason') > 0 OR position('only status paused' IN r->>'reason') = 0 THEN RAISE EXCEPTION 'FAIL resume from [P2]: %', r; END IF;
  END IF;
  -- P2b ein Pausenbeginn heute ist die normale Pause
  PERFORM pg_temp.running('__rpf_p2b__');
  r := pg_temp.viacard('__rpf_p2b__', jsonb_build_object('status', 'paused', 'valid_from', core.fn_today()));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__rpf_p2b__') <> '-' THEN RAISE EXCEPTION 'FAIL resume from [P2b heute]: %', r; END IF;
  -- P3 bisheriges Ende: der Grund nennt es, sonst ginge es still verloren
  PERFORM pg_temp.running('__rpf_p3__');
  r := pg_temp.viacard('__rpf_p3__', jsonb_build_object('valid_to', pg_temp.m(6) - 1));
  r := pg_temp.viacard('__rpf_p3__', jsonb_build_object('status', 'paused', 'valid_from', pg_temp.m(3)));
  IF position((pg_temp.m(6) - 1)::text IN r->>'reason') = 0 THEN RAISE EXCEPTION 'FAIL resume from [P3 Ende im Grund]: %', r; END IF;
  RAISE NOTICE 'PASS resume from [Pause ab einem spaeteren Tag: abgelehnt, Weg bis zum Ende]';

  -- F1 pausiert, "ab Monat 3 wieder": davor nichts, Karte und Uebersicht nennen denselben Termin
  PERFORM pg_temp.running('__rpf_f1__');
  r := pg_temp.viacard('__rpf_f1__', '{"status":"paused"}');
  r := pg_temp.viacard('__rpf_f1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(3)));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__rpf_f1__') IS DISTINCT FROM pg_temp.soll(3, 7) OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(3)
     OR (r->>'first_due_amount')::numeric IS DISTINCT FROM 150 OR pg_temp.next_shown('__rpf_f1__') IS DISTINCT FROM pg_temp.m(3) OR r ? 'later_planned' THEN
    RAISE EXCEPTION 'FAIL resume from [F1]: % | % | %', r, pg_temp.due('__rpf_f1__'), pg_temp.next_shown('__rpf_f1__'); END IF;
  -- F1b "doch erst ab Monat 4", ohne vorher noch einmal zu pausieren
  r := pg_temp.viacard('__rpf_f1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  IF pg_temp.due('__rpf_f1__') IS DISTINCT FROM pg_temp.soll(4, 7) OR pg_temp.next_shown('__rpf_f1__') IS DISTINCT FROM pg_temp.m(4) THEN RAISE EXCEPTION 'FAIL resume from [F1b]: % | %', r, pg_temp.due('__rpf_f1__'); END IF;
  -- F2 "doch sofort": laeuft ab dem naechsten Termin, keiner doppelt
  r := pg_temp.viacard('__rpf_f1__', '{"status":"active"}');
  IF pg_temp.due('__rpf_f1__') IS DISTINCT FROM pg_temp.soll(1, 7) OR pg_temp.next_shown('__rpf_f1__') IS DISTINCT FROM pg_temp.m(1) THEN
    RAISE EXCEPTION 'FAIL resume from [F2 doch sofort]: % | %', r, pg_temp.due('__rpf_f1__'); END IF;
  -- F3 wieder ab spaeter, dann doch ganz pausieren: nichts mehr faellig
  r := pg_temp.viacard('__rpf_f1__', '{"status":"paused"}');
  r := pg_temp.viacard('__rpf_f1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  r := pg_temp.viacard('__rpf_f1__', '{"status":"paused"}');
  IF pg_temp.due('__rpf_f1__') <> '-' OR pg_temp.next_shown('__rpf_f1__') IS NOT NULL THEN RAISE EXCEPTION 'FAIL resume from [F3 Pause]: % | %', r, pg_temp.due('__rpf_f1__'); END IF;
  -- F4 laeuft schon: nichts geschrieben
  PERFORM pg_temp.running('__rpf_f4__');
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.viacard('__rpf_f4__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(3)));
  IF r->>'code' IS DISTINCT FROM 'already_active' OR (SELECT count(*) FROM finance.recurring_payments) <> v_n THEN RAISE EXCEPTION 'FAIL resume from [F4 laeuft schon]: %', r; END IF;
  -- F5 Ende nach dem Neustart, aber vor der naechsten Ausfuehrung: Ablehnung, alles bleibt pausiert
  r := pg_temp.viacard('__rpf_f4__', jsonb_build_object('valid_to', pg_temp.m(3) + 19));
  r := pg_temp.viacard('__rpf_f4__', '{"status":"paused"}');
  r := pg_temp.viacard('__rpf_f4__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(3) + 9));
  IF r->>'code' IS DISTINCT FROM 'no_payment_left' OR (SELECT count(*) FROM finance.recurring_payments) <> v_n OR pg_temp.due('__rpf_f4__') <> '-'
     OR (SELECT status::text FROM finance.savings_plans WHERE name = '__rpf_f4__') <> 'paused' THEN RAISE EXCEPTION 'FAIL resume from [F5 keine Ausfuehrung]: %', r; END IF;
  -- F6 mit geplanter Aenderung hinter dem Neustart: sie bleibt
  PERFORM pg_temp.running('__rpf_f6__');
  r := pg_temp.viacard('__rpf_f6__', jsonb_build_object('new_amount', '200', 'valid_from', pg_temp.m(5)));
  r := pg_temp.viacard('__rpf_f6__', '{"status":"paused"}');
  r := pg_temp.viacard('__rpf_f6__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(3)));
  IF pg_temp.due('__rpf_f6__') IS DISTINCT FROM pg_temp.soll(3, 4) || ' ' || replace(pg_temp.soll(5, 7), '=150', '=200') OR pg_temp.next_shown('__rpf_f6__') IS DISTINCT FROM pg_temp.m(3) THEN
    RAISE EXCEPTION 'FAIL resume from [F6 geplant]: % | % | %', r, pg_temp.due('__rpf_f6__'), pg_temp.next_shown('__rpf_f6__'); END IF;
  RAISE NOTICE 'PASS resume from [wieder ab einem spaeteren Tag]';

  -- L Neustart eingetragen, noch nicht begonnen (laeuft bis Ende Monat 2, wieder ab Monat 5): nur neuer Starttag oder Pause, sonst Sperre
  PERFORM pg_temp.running('__rpf_l1__');
  r := pg_temp.viacard('__rpf_l1__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  r := pg_temp.viacard('__rpf_l1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5)));
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  FOREACH r IN ARRAY ARRAY['{"new_amount":"200"}'::jsonb, '{"schedule_day_of_month":"15"}', jsonb_build_object('new_amount', '200', 'valid_from', pg_temp.m(5)),
                           jsonb_build_object('valid_to', pg_temp.m(7)), jsonb_build_object('status', 'paused', 'valid_from', pg_temp.m(2)), '{"status":"active"}'] LOOP
    r := pg_temp.viacard('__rpf_l1__', r) || jsonb_build_object('asked', r);
    IF r->>'code' IS DISTINCT FROM 'restart_pending' OR (r->>'restart_from')::date IS DISTINCT FROM pg_temp.m(5) OR (r->>'runs_until')::date IS DISTINCT FROM pg_temp.m(3) - 1
       OR position('valid_from = ' || pg_temp.m(3) IN r->>'reason') = 0 OR (SELECT count(*) FROM finance.recurring_payments) <> v_n
       OR pg_temp.due('__rpf_l1__') IS DISTINCT FROM pg_temp.soll(1, 2) || ' ' || pg_temp.soll(5, 7) THEN RAISE EXCEPTION 'FAIL resume from [L Sperre]: %', r; END IF;
  END LOOP;
  -- eine Notiz bleibt erlaubt; der genannte Weg ohne Luecke geht
  r := pg_temp.viacard('__rpf_l1__', '{"notes":"nur eine Notiz"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL resume from [L Notiz]: %', r; END IF;
  r := pg_temp.viacard('__rpf_l1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(3)));
  IF pg_temp.due('__rpf_l1__') IS DISTINCT FROM pg_temp.soll(1, 7) THEN RAISE EXCEPTION 'FAIL resume from [L ohne Luecke]: % | %', r, pg_temp.due('__rpf_l1__'); END IF;
  -- L2 pausieren nimmt den Neustart zurueck: "doch sofort" laeuft danach ab dem naechsten Termin, der alte Neustart kommt nicht wieder
  PERFORM pg_temp.running('__rpf_l2__');
  r := pg_temp.viacard('__rpf_l2__', '{"status":"paused"}');
  r := pg_temp.viacard('__rpf_l2__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5)));
  r := pg_temp.viacard('__rpf_l2__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(6)));
  r := pg_temp.viacard('__rpf_l2__', '{"status":"paused"}');
  IF pg_temp.due('__rpf_l2__') <> '-' OR (SELECT count(*) FROM finance.fn_recurring_lineage(pg_temp.rp('__rpf_l2__'))) <> 1 THEN RAISE EXCEPTION 'FAIL resume from [L2 Rest in der Kette]: %', r; END IF;
  -- L3 "doch sofort" laesst nichts zurueck: ein neuer Betrag ab dem naechsten Monat ist keine Rueckfrage zum verworfenen Neustart
  r := pg_temp.viacard('__rpf_l2__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  r := pg_temp.viacard('__rpf_l2__', '{"status":"active"}');
  IF pg_temp.due('__rpf_l2__') IS DISTINCT FROM pg_temp.soll(1, 7) THEN RAISE EXCEPTION 'FAIL resume from [L3 sofort]: % | %', r, pg_temp.due('__rpf_l2__'); END IF;
  r := pg_temp.viacard('__rpf_l2__', jsonb_build_object('new_amount', '180', 'valid_from', pg_temp.m(1)));
  IF pg_temp.due('__rpf_l2__') IS DISTINCT FROM replace(pg_temp.soll(1, 7), '=150', '=180') THEN RAISE EXCEPTION 'FAIL resume from [L3 danach Betrag]: % | %', r, pg_temp.due('__rpf_l2__'); END IF;
  -- L4 ohne Luecke weiter = ein Glied, ein Betrag ohne Datum gilt sofort; danach "ab Monat 5" nennt den Weg ueber das Ende, und der geht
  r := pg_temp.viacard('__rpf_l1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5)));
  IF r->>'code' IS DISTINCT FROM 'already_active' OR r->>'reason' ILIKE '%pause%' OR (SELECT count(*) FROM finance.fn_recurring_lineage(pg_temp.rp('__rpf_l1__'))) <> 1 THEN RAISE EXCEPTION 'FAIL resume from [L4 Rat]: %', r; END IF;
  r := pg_temp.viacard('__rpf_l1__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  r := pg_temp.viacard('__rpf_l1__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5)));
  IF pg_temp.due('__rpf_l1__') IS DISTINCT FROM pg_temp.soll(1, 2) || ' ' || pg_temp.soll(5, 7) OR (r->>'last_execution')::date IS DISTINCT FROM pg_temp.m(2) OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) THEN
    RAISE EXCEPTION 'FAIL resume from [L4 Weg]: % | %', r, pg_temp.due('__rpf_l1__'); END IF;
  -- L5 pausieren laesst das Ende stehen; "doch sofort" nennt die letzte Ausfuehrung
  r := pg_temp.viacard('__rpf_l1__', '{"status":"paused"}');
  r := pg_temp.viacard('__rpf_l1__', '{"status":"active"}');
  IF pg_temp.due('__rpf_l1__') IS DISTINCT FROM pg_temp.soll(1, 2) OR (r->>'last_execution')::date IS DISTINCT FROM pg_temp.m(2) THEN RAISE EXCEPTION 'FAIL resume from [L5 Ende genannt]: %', r; END IF;
  -- L6 "ab Monat 3 wieder, aber mit 200": der Rat (erst der Betrag, dann der Neustart) fuehrt dahin
  PERFORM pg_temp.running('__rpf_l6__');
  r := pg_temp.viacard('__rpf_l6__', '{"status":"paused"}');
  r := pg_temp.viacard('__rpf_l6__', jsonb_build_object('status', 'active', 'new_amount', '200', 'valid_from', pg_temp.m(3)));
  IF r->>'code' IS DISTINCT FROM 'status_separately' THEN RAISE EXCEPTION 'FAIL resume from [L6 getrennt]: %', r; END IF;
  r := pg_temp.viacard('__rpf_l6__', jsonb_build_object('new_amount', '200', 'valid_from', pg_temp.m(1)));
  r := pg_temp.viacard('__rpf_l6__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(3)));
  IF pg_temp.due('__rpf_l6__') IS DISTINCT FROM replace(pg_temp.soll(3, 7), '=150', '=200') THEN RAISE EXCEPTION 'FAIL resume from [L6 mit 200]: % | %', r, pg_temp.due('__rpf_l6__'); END IF;
  -- L7 eine geplante Aenderung am selben Tag wie der Neustart faellt nie mit ihm weg
  PERFORM pg_temp.running('__rpf_l7__');
  r := pg_temp.viacard('__rpf_l7__', jsonb_build_object('new_amount', '200', 'valid_from', pg_temp.m(3)));
  r := pg_temp.viacard('__rpf_l7__', '{"status":"paused"}');
  r := pg_temp.viacard('__rpf_l7__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(3)));
  r := pg_temp.viacard('__rpf_l7__', '{"status":"paused"}');
  r := pg_temp.viacard('__rpf_l7__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  IF pg_temp.due('__rpf_l7__') IS DISTINCT FROM replace(pg_temp.soll(4, 7), '=150', '=200') THEN RAISE EXCEPTION 'FAIL resume from [L7 geplante bleibt]: % | %', r, pg_temp.due('__rpf_l7__'); END IF;
  RAISE NOTICE 'PASS resume from [Neustart eingetragen: Sperre, neuer Starttag, Pause, nichts bleibt zurueck]';
END $$;

ROLLBACK;
