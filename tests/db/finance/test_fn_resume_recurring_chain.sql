-- tests/db/finance/test_fn_resume_recurring_chain.sql
-- Fortsetzen und Wiederaufnehmen ueber fn_set_recurring_payment und fn_set_savings_plan (fn_resume_recurring_chain,
-- fn_resume_recurring_from, fn_restart_recurring_chain, fn_resume_recurring_terms, fn_recurring_next_open, fn_recurring_resume_note).
-- Alle Daten relativ zu heute: m(k) = Monatserster in k Monaten, Termine am 5.
BEGIN;

CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
CREATE FUNCTION pg_temp.ids(p_name text) RETURNS SETOF int LANGUAGE sql AS $$
    SELECT id FROM finance.recurring_payments WHERE name = p_name $$;
-- offene Termine der Monate p_a bis p_b als „<Monat>/<Tag>=<Betrag>“; der laufende Monat haengt vom heutigen Tag ab und fehlt
CREATE FUNCTION pg_temp.occ(p_name text, p_a int, p_b int) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(k || '/' || extract(day FROM o.due_date)::int || '=' || abs(r.amount)::int, ' ' ORDER BY o.due_date), '')
      FROM generate_series(p_a, p_b) k
      CROSS JOIN LATERAL finance.fn_recurring_due_open(pg_temp.m(k), pg_temp.m(k + 1) - 1) o
      JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id WHERE r.name = p_name AND k <> 0 $$;
CREATE FUNCTION pg_temp.head(p_name text) RETURNS int LANGUAGE sql AS $$
    SELECT id FROM finance.recurring_payments r WHERE name = p_name
       AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments s WHERE s.predecessor_id = r.id) $$;
CREATE FUNCTION pg_temp.setrp(p_name text, p_args jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', pg_temp.head(p_name)) || p_args) $$;
-- Zeilen und Auslassungen ohne Zeitstempel: „abgelehnt heisst unveraendert“
CREATE FUNCTION pg_temp.snap(p_name text) RETURNS text LANGUAGE sql AS $$
    SELECT (SELECT string_agg((to_jsonb(r) - 'updated_at')::text, ' ' ORDER BY r.id) FROM finance.recurring_payments r WHERE r.name = p_name)
        || COALESCE((SELECT string_agg(s.recurring_payment_id || ':' || s.due_date, ' ' ORDER BY s.due_date)
                       FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id IN (SELECT pg_temp.ids(p_name))), '') $$;
CREATE FUNCTION pg_temp.notes(p_r jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(replace(c->>'value', 'finance.note.', ''), ',' ORDER BY i), '') FROM jsonb_array_elements(p_r->'card_lines') WITH ORDINALITY x(c, i) $$;
-- naechster 5. ab heute
CREATE FUNCTION pg_temp.next5() RETURNS date LANGUAGE sql AS $$
    SELECT CASE WHEN extract(day FROM core.fn_today()) <= 5 THEN pg_temp.m(0) + 4 ELSE pg_temp.m(1) + 4 END $$;
-- Uebertrag (traegt einen Bank-Hinweis) seit m(p_since), 50 am 5.
CREATE FUNCTION pg_temp.mk(p_name text, p_since int, p_to date DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE a int; b int; v int;
BEGIN
    a := (finance.fn_create_account(jsonb_build_object('name', p_name || 'von', 'account_type', 'cash'))->>'account_id')::int;
    b := (finance.fn_create_account(jsonb_build_object('name', p_name || 'nach', 'account_type', 'cash'))->>'account_id')::int;
    INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, valid_to)
      VALUES (p_name, a, b, -50, 'month', 5, pg_temp.m(p_since) + 4, pg_temp.m(p_since) + 4, p_to) RETURNING id INTO v;
    RETURN v;
END $$;
-- Folge-Glied ab p_from mit p_amount; das Glied davor endet dort (p_empty: beide enden bei p_to, das neue ist leer)
CREATE FUNCTION pg_temp.link(p_name text, p_from date, p_amount int) RETURNS int LANGUAGE plpgsql AS $$
DECLARE h int := pg_temp.head(p_name); v int;
BEGIN
    INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, valid_to, predecessor_id)
      SELECT name, account_id, target_account_id, -p_amount, schedule_unit, schedule_day_of_month, first_payment_date, p_from,
             CASE WHEN valid_to <= p_from THEN p_from END, id FROM finance.recurring_payments WHERE id = h RETURNING id INTO v;
    UPDATE finance.recurring_payments SET valid_to = LEAST(valid_to, p_from) WHERE id = h;
    RETURN v;
END $$;
-- Pause ueber alle nicht beendeten Glieder, begonnen in p_since
CREATE FUNCTION pg_temp.pause(p_name text, p_since date) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_temp.setrp(p_name, '{"status":"paused"}');
    UPDATE finance.recurring_payments SET paused_since = p_since WHERE id IN (SELECT pg_temp.ids(p_name)) AND status = 'paused';
END $$;

-- [T] Pausenbeginn: der Trigger setzt ihn beim Pausieren, haelt ihn bei erneutem Pausieren und leert ihn beim Fortsetzen
DO $$
DECLARE v int; d date;
BEGIN
  v := pg_temp.mk('__rc_t__', -2);
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v RETURNING paused_since INTO d;
  IF d IS DISTINCT FROM core.fn_today() THEN RAISE EXCEPTION 'FAIL [T Beginn]: %', d; END IF;
  UPDATE finance.recurring_payments SET paused_since = d - 9 WHERE id = v;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v RETURNING paused_since INTO d;
  IF d IS DISTINCT FROM core.fn_today() - 9 THEN RAISE EXCEPTION 'FAIL [T erneut pausiert]: %', d; END IF;
  UPDATE finance.recurring_payments SET status = 'active' WHERE id = v RETURNING paused_since INTO d;
  IF d IS NOT NULL THEN RAISE EXCEPTION 'FAIL [T geleert]: %', d; END IF;
  RAISE NOTICE 'PASS [T: Pausenbeginn]';
END $$;

-- [R1] Termine aus der Pause werden nicht nachgefordert, davor offene bleiben; Probelauf schreibt nichts; Karte nennt drei und den Rest (ab fuenf)
DO $$
DECLARE v_r jsonb; v_before text; v_n int; v_due date := pg_temp.next5();
BEGIN
  PERFORM pg_temp.mk('__rc_p__', -7);
  PERFORM pg_temp.pause('__rc_p__', pg_temp.m(-5));
  v_before := pg_temp.snap('__rc_p__');
  v_r := core.fn_dry_run('finance.fn_set_recurring_payment(jsonb)'::regprocedure,
           jsonb_build_object('recurring_payment_id', pg_temp.head('__rc_p__'), 'status', 'active'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.snap('__rc_p__') <> v_before THEN RAISE EXCEPTION 'FAIL [R1 Probelauf]: %', v_r; END IF;
  v_r := pg_temp.setrp('__rc_p__', '{"status":"active"}');
  IF pg_temp.occ('__rc_p__', -7, 2) <> '-7/5=50 -6/5=50 1/5=50 2/5=50' OR (v_r->>'first_due')::date IS DISTINCT FROM v_due
     OR v_r->>'status_before' IS DISTINCT FROM 'paused' OR v_r->>'status_after' IS DISTINCT FROM 'active'
     OR (v_r->>'resumed')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [R1]: % %', v_r, pg_temp.occ('__rc_p__', -7, 2); END IF;
  SELECT count(*) INTO v_n FROM finance.recurring_payment_skips WHERE recurring_payment_id IN (SELECT pg_temp.ids('__rc_p__'));
  IF v_n <> 5 + (v_due > pg_temp.m(1))::int THEN RAISE EXCEPTION 'FAIL [R1 Auslassungen]: %', v_n; END IF;
  IF pg_temp.notes(v_r) NOT LIKE 'recurring_skipped_more,%' OR (v_r->'card_lines'->0->'params'->>'n')::int <> v_n - 3
     OR (SELECT string_agg(d->>'value', ' ' ORDER BY i) FROM jsonb_array_elements(v_r->'card_lines'->0->'params'->'dates'->'value') WITH ORDINALITY x(d, i))
             IS DISTINCT FROM concat_ws(' ', pg_temp.m(-5) + 4, pg_temp.m(-4) + 4, pg_temp.m(-3) + 4) THEN
    RAISE EXCEPTION 'FAIL [R1 Karte]: %', v_r->'card_lines'; END IF;
  RAISE NOTICE 'PASS [R1: Pause, Probelauf, Karte]';
END $$;

-- [R2] „aktiv“ auf eine laufende Zahlung mit offenem Termin aendert nichts; pausieren und gleich fortsetzen ueberspringt nichts;
--      ohne Pausenbeginn (vor dem Feld pausiert) gilt alles nach dem letzten erledigten Termin als Pause
DO $$
DECLARE v_r jsonb; v_before text;
BEGIN
  PERFORM pg_temp.mk('__rc_a__', -3);
  v_before := pg_temp.snap('__rc_a__');
  v_r := pg_temp.setrp('__rc_a__', '{"status":"active"}');
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.snap('__rc_a__') <> v_before OR v_r->'card_lines' <> '[]'::jsonb
     OR v_r->>'status_before' IS DISTINCT FROM 'active' OR v_r->>'status_after' IS DISTINCT FROM 'active' OR v_r ? 'resumed' THEN
    RAISE EXCEPTION 'FAIL [R2 laufend]: %', v_r; END IF;
  PERFORM pg_temp.setrp('__rc_a__', '{"status":"paused"}');
  v_r := pg_temp.setrp('__rc_a__', '{"status":"active"}');
  IF pg_temp.occ('__rc_a__', -3, 1) <> '-3/5=50 -2/5=50 -1/5=50 1/5=50' OR pg_temp.notes(v_r) LIKE '%skipped%' THEN
    RAISE EXCEPTION 'FAIL [R2 sofort fortgesetzt]: % %', v_r, pg_temp.occ('__rc_a__', -3, 1); END IF;
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (pg_temp.head('__rc_a__'), pg_temp.m(-3) + 4);
  PERFORM pg_temp.pause('__rc_a__', NULL);
  v_r := pg_temp.setrp('__rc_a__', '{"status":"active"}');
  IF pg_temp.occ('__rc_a__', -3, 1) <> '1/5=50' OR pg_temp.notes(v_r) NOT LIKE 'recurring_skipped%' THEN
    RAISE EXCEPTION 'FAIL [R2 ohne Pausenbeginn]: % %', v_r, pg_temp.occ('__rc_a__', -3, 1); END IF;
  RAISE NOTICE 'PASS [R2: laufend, sofort fortgesetzt, ohne Pausenbeginn]';
END $$;

-- [R3] Pause ueber eine Aenderung hinweg erfasst beide Glieder; das Glied einer frueheren Pause bleibt pausiert
DO $$
DECLARE v_r jsonb; v_a int;
BEGIN
  PERFORM pg_temp.mk('__rc_o__', -5);
  PERFORM pg_temp.link('__rc_o__', pg_temp.m(-2), 55);
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id IN (SELECT pg_temp.ids('__rc_o__'));
  UPDATE finance.recurring_payments SET paused_since = pg_temp.m(-4) WHERE id IN (SELECT pg_temp.ids('__rc_o__'));
  v_r := pg_temp.setrp('__rc_o__', '{"status":"active"}');
  IF pg_temp.occ('__rc_o__', -5, 1) <> '-5/5=50 1/5=55' THEN RAISE EXCEPTION 'FAIL [R3 ueber die Aenderung]: % %', v_r, pg_temp.occ('__rc_o__', -5, 1); END IF;

  v_a := pg_temp.mk('__rc_two__', -9);
  PERFORM pg_temp.link('__rc_two__', pg_temp.m(-5), 50);
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_a;
  UPDATE finance.recurring_payments SET paused_since = pg_temp.m(-8) WHERE id = v_a;
  PERFORM pg_temp.pause('__rc_two__', pg_temp.m(-1));
  UPDATE finance.recurring_payments SET paused_since = pg_temp.m(-8) WHERE id = v_a;
  v_r := finance.fn_resume_recurring_chain(v_a, core.fn_today());
  IF (v_r->>'resumed')::int <> 1 OR (SELECT status::text FROM finance.recurring_payments WHERE id = v_a) <> 'paused'
     OR pg_temp.occ('__rc_two__', -9, 1) <> '-5/5=50 -4/5=50 -3/5=50 -2/5=50 1/5=50' THEN
    RAISE EXCEPTION 'FAIL [R3 zwei Pausen]: % %', v_r, pg_temp.occ('__rc_two__', -9, 1); END IF;
  RAISE NOTICE 'PASS [R3: Pause ueber eine Aenderung, zwei Pausen]';
END $$;

-- [R4] „laeuft wieder ab …“ ohne Betrag: bis dahin Pause, ueber die geplante Aenderung hinweg; am Stichtag kein neues Glied;
--      laeuft sie dann schon, already_active mit dem Beginn; ein frueherer Start geht
DO $$
DECLARE v_r jsonb; v_before text;
BEGIN
  PERFORM pg_temp.mk('__rc_f__', -2);
  PERFORM pg_temp.link('__rc_f__', pg_temp.m(5), 55);
  PERFORM pg_temp.pause('__rc_f__', pg_temp.m(-1));
  v_r := pg_temp.setrp('__rc_f__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5)));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT count(*) FROM pg_temp.ids('__rc_f__')) <> 2 OR pg_temp.occ('__rc_f__', -2, 6) <> '5/5=55 6/5=55' THEN
    RAISE EXCEPTION 'FAIL [R4 am Stichtag]: % %', v_r, pg_temp.occ('__rc_f__', -2, 6); END IF;
  PERFORM pg_temp.pause('__rc_f__', pg_temp.m(-1));
  v_r := pg_temp.setrp('__rc_f__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(2)));
  IF pg_temp.occ('__rc_f__', -2, 6) <> '2/5=50 3/5=50 4/5=50 5/5=55 6/5=55' OR (v_r->>'first_due')::date IS DISTINCT FROM pg_temp.m(2) + 4
     OR (v_r->>'recurring_payment_id')::int IS DISTINCT FROM pg_temp.head('__rc_f__') OR pg_temp.notes(v_r) NOT LIKE 'bank_change%'
     OR v_r->>'status_before' <> 'paused' OR v_r->>'status_after' <> 'active' OR (v_r->'effective'->>'valid_from')::date <> pg_temp.m(2) THEN
    RAISE EXCEPTION 'FAIL [R4 vor dem Stichtag]: % %', v_r, pg_temp.occ('__rc_f__', -2, 6); END IF;
  v_before := pg_temp.snap('__rc_f__');
  v_r := pg_temp.setrp('__rc_f__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(3)));
  IF v_r->>'code' IS DISTINCT FROM 'already_active' OR (v_r->>'active_from')::date IS DISTINCT FROM pg_temp.m(2) OR pg_temp.snap('__rc_f__') <> v_before THEN
    RAISE EXCEPTION 'FAIL [R4 already_active]: %', v_r; END IF;
  v_r := pg_temp.setrp('__rc_f__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(1)));
  IF pg_temp.occ('__rc_f__', -2, 5) <> '1/5=50 2/5=50 3/5=50 4/5=50 5/5=55' THEN RAISE EXCEPTION 'FAIL [R4 doch frueher]: % %', v_r, pg_temp.occ('__rc_f__', -2, 5); END IF;
  RAISE NOTICE 'PASS [R4: laeuft wieder ab einem spaeteren Tag]';
END $$;

-- [R5] Kopf aktiv, laufendes Glied pausiert: ein mitgeschicktes „aktiv“ weckt nichts; nur „aktiv“ weckt es, und Karte und Bank-Hinweis sagen es
DO $$
DECLARE v_r jsonb; v_a int; v_h int;
BEGIN
  v_a := pg_temp.mk('__rc_w__', -3);
  PERFORM pg_temp.pause('__rc_w__', pg_temp.m(-2));
  PERFORM pg_temp.setrp('__rc_w__', jsonb_build_object('status', 'active', 'amount', 54, 'valid_from', pg_temp.m(4)));
  v_h := pg_temp.head('__rc_w__');
  IF pg_temp.occ('__rc_w__', -3, 4) <> '4/5=54' THEN RAISE EXCEPTION 'FAIL [R5 Aufbau]: %', pg_temp.occ('__rc_w__', -3, 4); END IF;
  v_r := pg_temp.setrp('__rc_w__', '{"status":"active","notes":"Vertrag 1"}');
  IF pg_temp.occ('__rc_w__', -3, 4) <> '4/5=54' OR v_r->>'status_before' <> 'paused' OR v_r->>'status_after' <> 'paused' OR v_r->'card_lines' <> '[]'::jsonb
     OR (SELECT count(*) FROM finance.recurring_payments WHERE name = '__rc_w__' AND notes = 'Vertrag 1') <> 2 THEN
    RAISE EXCEPTION 'FAIL [R5 mitgeschickt]: % %', v_r, pg_temp.occ('__rc_w__', -3, 4); END IF;
  v_r := pg_temp.setrp('__rc_w__', '{"status":"active"}');
  IF pg_temp.occ('__rc_w__', -3, 4) <> '-3/5=50 1/5=50 2/5=50 3/5=50 4/5=54' OR v_r->>'status_before' <> 'paused' OR v_r->>'status_after' <> 'active'
     OR pg_temp.notes(v_r) !~ '^recurring_skipped,bank_change' THEN
    RAISE EXCEPTION 'FAIL [R5 geweckt]: % %', v_r, pg_temp.occ('__rc_w__', -3, 4); END IF;
  -- pausieren haelt auch an, was erst spaeter wieder laufen sollte
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_a;
  v_r := pg_temp.setrp('__rc_w__', '{"status":"paused"}');
  IF v_r->>'status_before' <> 'active' OR v_r->>'status_after' <> 'paused' OR pg_temp.occ('__rc_w__', 1, 4) <> '' OR pg_temp.notes(v_r) = '' THEN
    RAISE EXCEPTION 'FAIL [R5 pausiert]: %', v_r; END IF;
  RAISE NOTICE 'PASS [R5: mitgeschicktes und gemeintes „aktiv“]';
END $$;

-- [R6] beendet, „laeuft wieder“: Luecke nie faellig; mit Datum, Betrag, Tag, Ende; Start fruehestens heute
DO $$
DECLARE v_r jsonb; v_id int;
BEGIN
  v_id := pg_temp.mk('__rc_e__', -5, pg_temp.m(-2));
  v_r := pg_temp.setrp('__rc_e__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(-3) + 14));
  IF pg_temp.occ('__rc_e__', -5, 2) <> '-5/5=50 -4/5=50 -3/5=50 1/5=50 2/5=50' OR (v_r->>'first_due')::date IS DISTINCT FROM pg_temp.next5()
     OR (v_r->>'previous_id')::int IS DISTINCT FROM v_id OR (v_r->'effective'->>'valid_from')::date IS DISTINCT FROM core.fn_today()
     OR v_r->>'status_before' <> 'ended' OR v_r->>'status_after' <> 'active' OR pg_temp.notes(v_r) NOT LIKE 'bank_change%' THEN
    RAISE EXCEPTION 'FAIL [R6 seit einem alten Datum]: % %', v_r, pg_temp.occ('__rc_e__', -5, 2); END IF;

  PERFORM pg_temp.mk('__rc_e2__', -5, pg_temp.m(-2));
  v_r := pg_temp.setrp('__rc_e2__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(2), 'amount', 60, 'schedule_day_of_month', 12, 'valid_to', pg_temp.m(4) - 1));
  IF pg_temp.occ('__rc_e2__', -2, 6) <> '2/12=60 3/12=60' OR (v_r->>'first_due')::date IS DISTINCT FROM pg_temp.m(2) + 11
     OR (SELECT count(*) FROM pg_temp.ids('__rc_e2__')) <> 2 THEN
    RAISE EXCEPTION 'FAIL [R6 Datum, Betrag, Tag, Ende]: % %', v_r, pg_temp.occ('__rc_e2__', -2, 6); END IF;
  RAISE NOTICE 'PASS [R6: beendet, laeuft wieder]';
END $$;

-- [R7] am Start beendet, heute noch laufend, auch zusaetzlich pausiert: die Zeit bis zum Start wird nie faellig
DO $$
DECLARE v_r jsonb;
BEGIN
  PERFORM pg_temp.mk('__rc_l__', -2, pg_temp.m(2));
  v_r := pg_temp.setrp('__rc_l__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  IF pg_temp.occ('__rc_l__', 1, 5) <> '1/5=50 4/5=50 5/5=50' OR (v_r->>'first_due')::date IS DISTINCT FROM pg_temp.m(4) + 4 THEN
    RAISE EXCEPTION 'FAIL [R7 laeuft noch]: % %', v_r, pg_temp.occ('__rc_l__', 1, 5); END IF;
  PERFORM pg_temp.mk('__rc_lp__', -2, pg_temp.m(2));
  PERFORM pg_temp.pause('__rc_lp__', pg_temp.m(-1));
  v_r := pg_temp.setrp('__rc_lp__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  IF pg_temp.occ('__rc_lp__', -2, 5) <> '4/5=50 5/5=50' THEN RAISE EXCEPTION 'FAIL [R7 pausiert]: % %', v_r, pg_temp.occ('__rc_lp__', -2, 5); END IF;
  RAISE NOTICE 'PASS [R7: Ende vor dem Start]';
END $$;

-- [R8] vor einer geplanten Aenderung beendet: Stichtag vorbei -> neuer Preis, Glied bleibt; Stichtag nach dem Start -> entfernt, Karte
--      sagt es, alter Preis; auch mehrere leere Glieder
DO $$
DECLARE v_r jsonb;
BEGIN
  PERFORM pg_temp.mk('__rc_x__', -5, pg_temp.m(-2));
  PERFORM pg_temp.link('__rc_x__', pg_temp.m(-1), 55);
  v_r := pg_temp.setrp('__rc_x__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(-2) + 14));
  IF pg_temp.occ('__rc_x__', -2, 2) <> '1/5=55 2/5=55' OR (SELECT count(*) FROM pg_temp.ids('__rc_x__')) <> 3 THEN
    RAISE EXCEPTION 'FAIL [R8 Stichtag vorbei]: % %', v_r, pg_temp.occ('__rc_x__', -2, 2); END IF;
  PERFORM pg_temp.mk('__rc_y__', -5, pg_temp.m(-2));
  PERFORM pg_temp.link('__rc_y__', pg_temp.m(2), 55);
  PERFORM pg_temp.link('__rc_y__', pg_temp.m(3), 60);
  v_r := pg_temp.setrp('__rc_y__', '{"status":"active"}');
  IF pg_temp.occ('__rc_y__', -2, 4) <> '1/5=50 2/5=50 3/5=50 4/5=50' OR (SELECT count(*) FROM pg_temp.ids('__rc_y__')) <> 2
     OR pg_temp.notes(v_r) NOT LIKE 'recurring_changes_dropped,bank_change%'
     OR (SELECT string_agg(x->>'value', ' ' ORDER BY i) FROM jsonb_array_elements(v_r->'card_lines'->0->'params'->'dates'->'value') WITH ORDINALITY y(x, i))
        IS DISTINCT FROM pg_temp.m(2) || ' ' || pg_temp.m(3)
     OR v_r->'card_lines'->0->'params'->'amount' IS DISTINCT FROM '{"kind":"money","value":50,"currency":"EUR"}'::jsonb THEN
    RAISE EXCEPTION 'FAIL [R8 Stichtag nach dem Start]: % %', v_r, pg_temp.occ('__rc_y__', -2, 4); END IF;
  -- eine entfallene Aenderung, neuer Betrag im selben Satz: die Karte nennt den, der danach gilt
  PERFORM pg_temp.mk('__rc_y1__', -5, pg_temp.m(-2));
  PERFORM pg_temp.link('__rc_y1__', pg_temp.m(2), 55);
  v_r := pg_temp.setrp('__rc_y1__', '{"status":"active","amount":62.5}');
  IF pg_temp.notes(v_r) NOT LIKE 'recurring_change_dropped,bank_change%' OR (v_r->'card_lines'->0->'params'->'date'->>'value')::date IS DISTINCT FROM pg_temp.m(2)
     OR (v_r->'card_lines'->0->'params'->'amount'->>'value')::numeric IS DISTINCT FROM 62.5 THEN
    RAISE EXCEPTION 'FAIL [R8 neuer Betrag im selben Satz]: %', v_r; END IF;
  RAISE NOTICE 'PASS [R8: beendet vor einer geplanten Aenderung]';
END $$;

-- [R9] Neuer Tag beim Wiederaufnehmen: kein Monat bekommt zwei Raten, auch wenn die letzte noch offen ist
DO $$
DECLARE v_r jsonb; v_id int;
BEGIN
  PERFORM pg_temp.mk('__rc_d__', -1, pg_temp.m(1) + 9);
  v_r := pg_temp.setrp('__rc_d__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(1) + 11, 'schedule_day_of_month', 28));
  IF pg_temp.occ('__rc_d__', 1, 3) <> '1/5=50 2/28=50 3/28=50' OR (v_r->>'first_due')::date IS DISTINCT FROM pg_temp.m(2) + 27 THEN
    RAISE EXCEPTION 'FAIL [R9 offen]: % %', v_r, pg_temp.occ('__rc_d__', 1, 3); END IF;
  v_id := pg_temp.mk('__rc_d2__', -1, pg_temp.m(1) + 9);
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_id, pg_temp.m(1) + 4);
  v_r := pg_temp.setrp('__rc_d2__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(1) + 11, 'schedule_day_of_month', 28));
  IF pg_temp.occ('__rc_d2__', 1, 3) <> '2/28=50 3/28=50' THEN RAISE EXCEPTION 'FAIL [R9 erledigt]: % %', v_r, pg_temp.occ('__rc_d2__', 1, 3); END IF;
  RAISE NOTICE 'PASS [R9: neuer Tag beim Wiederaufnehmen]';
END $$;

-- [R10] pausiert, „aktiv mit 60“: ab heute, seit einem alten Datum, ab einem spaeteren Tag; Bank-Hinweis immer, nichts aus der Pause
DO $$
DECLARE v_r jsonb; v_p jsonb; v_n int := 0;
BEGIN
  FOREACH v_p IN ARRAY ARRAY['{}'::jsonb, jsonb_build_object('valid_from', pg_temp.m(-1) + 14), jsonb_build_object('valid_from', pg_temp.m(2))] LOOP
    v_n := v_n + 1;
    PERFORM pg_temp.mk('__rc_m' || v_n || '__', -3);
    PERFORM pg_temp.pause('__rc_m' || v_n || '__', pg_temp.m(-2));
    v_r := pg_temp.setrp('__rc_m' || v_n || '__', v_p || '{"status":"active","amount":60}');
    IF pg_temp.occ('__rc_m' || v_n || '__', -3, 3) <> (CASE WHEN v_n = 3 THEN '2/5=60 3/5=60' ELSE '-3/5=50 1/5=60 2/5=60 3/5=60' END)
       OR (v_r->>'first_due')::date IS DISTINCT FROM (CASE WHEN v_n = 3 THEN pg_temp.m(2) + 4 ELSE pg_temp.next5() END)
       OR v_r->>'status_before' <> 'paused' OR v_r->>'status_after' <> 'active' OR pg_temp.notes(v_r) NOT LIKE '%bank_change%'
       OR (v_n = 2 AND (v_r->'effective'->>'valid_from')::date IS DISTINCT FROM core.fn_today()) THEN
      RAISE EXCEPTION 'FAIL [R10 Fall %]: % %', v_n, v_r, pg_temp.occ('__rc_m' || v_n || '__', -3, 3); END IF;
  END LOOP;
  RAISE NOTICE 'PASS [R10: aktiv mit neuem Betrag]';
END $$;

-- [R11] Abgelehnt heisst unveraendert: kein Termin mehr vor dem Ende (no_payment_left), auch beim Wiederaufnehmen mit zu fruehem Ende;
--       until_free_money unmoeglich nach dem Fortsetzen und nach dem Verlegen des Tags
DO $$
DECLARE v_r jsonb; v_id int; v_before text;
BEGIN
  v_id := pg_temp.mk('__rc_n__', -1);
  UPDATE finance.recurring_payments SET schedule_unit = 'week', schedule_day_of_month = NULL, first_payment_date = core.fn_today() - 10,
         valid_from = core.fn_today() - 10, valid_to = core.fn_today() + 3 WHERE id = v_id;
  PERFORM pg_temp.pause('__rc_n__', core.fn_today() - 4);
  v_before := pg_temp.snap('__rc_n__');
  v_r := pg_temp.setrp('__rc_n__', '{"status":"active"}');
  IF v_r->>'code' IS DISTINCT FROM 'no_payment_left' OR (v_r->>'last_valid_day')::date IS DISTINCT FROM core.fn_today() + 2 OR pg_temp.snap('__rc_n__') <> v_before THEN
    RAISE EXCEPTION 'FAIL [R11 no_payment_left]: %', v_r; END IF;
  PERFORM pg_temp.mk('__rc_n2__', -5, pg_temp.m(-2));
  v_before := pg_temp.snap('__rc_n2__');
  v_r := pg_temp.setrp('__rc_n2__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(2) + 10, 'valid_to', pg_temp.m(2) + 20));
  IF v_r->>'code' IS DISTINCT FROM 'no_payment_left' OR pg_temp.snap('__rc_n2__') <> v_before THEN RAISE EXCEPTION 'FAIL [R11 beendet]: %', v_r; END IF;
  PERFORM pg_temp.mk('__rc_n3__', 1);
  v_before := pg_temp.snap('__rc_n3__');
  v_r := pg_temp.setrp('__rc_n3__', '{"until_free_money":"true","schedule_day_of_month":20}');
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR pg_temp.snap('__rc_n3__') <> v_before THEN RAISE EXCEPTION 'FAIL [R11 Tag + until_free_money]: %', v_r; END IF;
  PERFORM pg_temp.pause('__rc_n3__', core.fn_today());
  v_before := pg_temp.snap('__rc_n3__');
  v_r := pg_temp.setrp('__rc_n3__', '{"until_free_money":"true","status":"active"}');
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR pg_temp.snap('__rc_n3__') <> v_before THEN RAISE EXCEPTION 'FAIL [R11 aktiv + until_free_money]: %', v_r; END IF;
  RAISE NOTICE 'PASS [R11: abgelehnt heisst unveraendert]';
END $$;

-- [R12] Sparplan: Fortsetzen ueberspringt die Termine der Pause und sagt es; „aktiv“ mit Notiz auf einen laufenden Plan aendert nichts;
--       ohne kommende Ausfuehrung abgelehnt und unveraendert
DO $$
DECLARE v_r jsonb; v_rp int; v_c int; v_d int; v_before text;
BEGIN
  v_c := (finance.fn_create_account('{"name":"__rc_sp_konto__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_d := (finance.fn_create_account(jsonb_build_object('name', '__rc_sp_depot__', 'account_type', 'stocks_depot', 'settlement_id', v_c))->>'account_id')::int;
  UPDATE finance.accounts SET plan_execution_days = '{}' WHERE id = v_d;
  v_r := finance.fn_create_savings_plan(jsonb_build_object('name', '__rc_sp__', 'depot_name', '__rc_sp_depot__', 'isin', 'IE00B5BMR087', 'symbol', 'CSPX',
           'security_name', 'Testfonds', 'amount', 50, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', pg_temp.m(1) + 4));
  v_rp := (v_r->>'recurring_payment_id')::int;
  UPDATE finance.recurring_payments SET name = '__rc_sp__', first_payment_date = pg_temp.m(-3) + 4, valid_from = pg_temp.m(-3) + 4 WHERE id = v_rp;
  v_before := pg_temp.snap('__rc_sp__');
  v_r := finance.fn_set_savings_plan('{"savings_plan_name":"__rc_sp__","status":"active","notes":"Depot A"}');
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.snap('__rc_sp__') <> v_before THEN RAISE EXCEPTION 'FAIL [R12 laufend]: %', v_r; END IF;
  PERFORM finance.fn_set_savings_plan('{"savings_plan_name":"__rc_sp__","status":"paused"}');
  UPDATE finance.recurring_payments SET paused_since = pg_temp.m(-2) WHERE id = v_rp;
  v_r := finance.fn_set_savings_plan('{"savings_plan_name":"__rc_sp__","status":"active"}');
  IF pg_temp.occ('__rc_sp__', -3, 1) <> '-3/5=50 1/5=50' OR pg_temp.notes(v_r) !~ 'recurring_skipped.*bank_change' THEN
    RAISE EXCEPTION 'FAIL [R12 Pause]: % %', v_r, pg_temp.occ('__rc_sp__', -3, 1); END IF;
  PERFORM finance.fn_set_savings_plan('{"savings_plan_name":"__rc_sp__","status":"paused"}');
  UPDATE finance.recurring_payments SET schedule_unit = 'week', schedule_day_of_month = NULL, first_payment_date = core.fn_today() - 10,
         valid_from = core.fn_today() - 10, valid_to = core.fn_today() + 3 WHERE id = v_rp;
  v_before := pg_temp.snap('__rc_sp__');
  v_r := finance.fn_set_savings_plan('{"savings_plan_name":"__rc_sp__","status":"active"}');
  IF v_r->>'code' IS DISTINCT FROM 'no_payment_left' OR pg_temp.snap('__rc_sp__') <> v_before
     OR (SELECT status::text FROM finance.savings_plans WHERE name = '__rc_sp__') <> 'paused' THEN RAISE EXCEPTION 'FAIL [R12 nichts mehr offen]: %', v_r; END IF;
  RAISE NOTICE 'PASS [R12: Sparplan]';
END $$;

-- [R13] Lese-Helfer: naechster offener Termin ueber alle aktiven Glieder ohne erledigte; Karten-Notiz leer, bis vier Daten ohne Rest
DO $$
DECLARE v_id int;
BEGIN
  v_id := pg_temp.mk('__rc_h__', 1);
  PERFORM pg_temp.link('__rc_h__', pg_temp.m(3), 55);
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_id, pg_temp.m(1) + 4);
  IF finance.fn_recurring_next_open(v_id, core.fn_today()) IS DISTINCT FROM pg_temp.m(2) + 4
     OR finance.fn_recurring_next_open(v_id, pg_temp.m(2) + 5) IS DISTINCT FROM pg_temp.m(3) + 4 THEN RAISE EXCEPTION 'FAIL [R13 naechster offener]'; END IF;
  -- ein einzelnes Glied: auch ein erledigter Termin, nichts vor seinem Beginn und nichts ab seinem Ende
  IF (SELECT min(d) FROM finance.fn_recurring_link_dates(v_id, pg_temp.m(1)) d) IS DISTINCT FROM pg_temp.m(1) + 4
     OR (SELECT min(d) FROM finance.fn_recurring_link_dates(pg_temp.head('__rc_h__'), pg_temp.m(1)) d) IS DISTINCT FROM pg_temp.m(3) + 4
     OR EXISTS (SELECT 1 FROM finance.fn_recurring_link_dates(v_id, pg_temp.m(2) + 5)) THEN RAISE EXCEPTION 'FAIL [R13 Glied]'; END IF;
  IF finance.fn_recurring_resume_note('[]') <> '[]'::jsonb
     OR finance.fn_recurring_resume_note('["2031-01-05","2031-02-05","2031-03-05","2031-04-05"]')->0->>'value' <> 'finance.note.recurring_skipped' THEN
    RAISE EXCEPTION 'FAIL [R13 Notiz]'; END IF;
  RAISE NOTICE 'PASS [R13: Lese-Helfer]';
END $$;

-- [R14] pausiert, Start in der Zukunft mit neuem Tag: der erste neue Tag ab dem Start, nichts davor; auch mit Betrag
DO $$
DECLARE v_r jsonb; v_k int := 0; v_c record;
BEGIN
  FOR v_c IN SELECT * FROM (VALUES (28, 5, NULL::int, '3/5=50 4/5=50'), (28, 5, 60, '3/5=60 4/5=60'), (5, 20, NULL, '2/20=50 3/20=50 4/20=50'), (5, 20, 60, '2/20=60 3/20=60 4/20=60')) c(alt, neu, betrag, soll) LOOP
    v_k := v_k + 1;
    PERFORM pg_temp.mk('__rc_g' || v_k || '__', -3);
    UPDATE finance.recurring_payments SET schedule_day_of_month = v_c.alt WHERE name = '__rc_g' || v_k || '__';
    PERFORM pg_temp.pause('__rc_g' || v_k || '__', pg_temp.m(-2));
    v_r := pg_temp.setrp('__rc_g' || v_k || '__', jsonb_strip_nulls(jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(2) + 9, 'schedule_day_of_month', v_c.neu, 'amount', v_c.betrag)));
    IF pg_temp.occ('__rc_g' || v_k || '__', -2, 4) <> v_c.soll
       OR (v_r->>'first_due')::date IS DISTINCT FROM (SELECT min(o.due_date) FROM finance.fn_recurring_due_open(pg_temp.m(-2), pg_temp.m(4)) o WHERE o.recurring_payment_id IN (SELECT pg_temp.ids('__rc_g' || v_k || '__'))) THEN
      RAISE EXCEPTION 'FAIL [R14 Fall %]: % %', v_k, v_r, pg_temp.occ('__rc_g' || v_k || '__', -2, 4); END IF;
  END LOOP;
  RAISE NOTICE 'PASS [R14: spaeterer Start mit neuem Tag]';
END $$;

-- [R15] „aktiv“ weckt kein laengst beendetes Glied: Sparplan geschlossen, wieder aufgenommen, dann Notiz mit mitgeschicktem „aktiv“;
--       ebenso eine Zahlung nach „laeuft wieder ab …“
DO $$
DECLARE v_r jsonb; v_a int; v_before text;
BEGIN
  v_a := pg_temp.mk('__rc_old__', -4);
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_a;
  UPDATE finance.recurring_payments SET paused_since = pg_temp.m(-3), valid_to = pg_temp.m(-2) WHERE id = v_a;
  PERFORM pg_temp.setrp('__rc_old__', '{"status":"active"}');
  v_before := pg_temp.snap('__rc_old__');
  v_r := finance.fn_resume_plan_chain(v_a, false);
  IF (v_r->>'resumed')::int <> 0 OR pg_temp.snap('__rc_old__') <> v_before THEN RAISE EXCEPTION 'FAIL [R15 laeuft schon]: %', v_r; END IF;
  v_a := pg_temp.mk('__rc_old2__', -4);
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_a;
  UPDATE finance.recurring_payments SET paused_since = pg_temp.m(-3), valid_to = pg_temp.m(-2) WHERE id = v_a;
  PERFORM pg_temp.setrp('__rc_old2__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(3)));
  v_r := pg_temp.setrp('__rc_old2__', '{"status":"active"}');
  IF (SELECT status::text FROM finance.recurring_payments WHERE id = v_a) <> 'paused' OR pg_temp.occ('__rc_old2__', -4, -1) <> '' THEN
    RAISE EXCEPTION 'FAIL [R15 laeuft bald]: % %', v_r, pg_temp.occ('__rc_old2__', -4, -1); END IF;
  RAISE NOTICE 'PASS [R15: beendetes Glied bleibt]';
END $$;

-- [R16] neuer Tag und geplante Aenderung: has_successor, unveraendert; Start heute und spaeter
DO $$
DECLARE v_r jsonb; v_before text; v_d date;
BEGIN
  PERFORM pg_temp.mk('__rc_s__', -3);
  PERFORM pg_temp.link('__rc_s__', pg_temp.m(5) + 9, 55);
  PERFORM pg_temp.pause('__rc_s__', pg_temp.m(-2));
  v_before := pg_temp.snap('__rc_s__');
  FOREACH v_d IN ARRAY ARRAY[core.fn_today(), pg_temp.m(2) + 9, pg_temp.m(5) + 5] LOOP
    v_r := pg_temp.setrp('__rc_s__', jsonb_build_object('status', 'active', 'valid_from', v_d, 'schedule_day_of_month', 20));
    IF v_r->>'code' IS DISTINCT FROM 'has_successor' OR (v_r->>'successor_valid_from')::date IS DISTINCT FROM pg_temp.m(5) + 9 OR pg_temp.snap('__rc_s__') <> v_before THEN
      RAISE EXCEPTION 'FAIL [R16 ab %]: % %', v_d, v_r, pg_temp.occ('__rc_s__', -2, 6); END IF;
  END LOOP;
  -- genau am Stichtag gehoert der Tag zur Aenderung: nichts vor dem Start, frueherer und spaeterer Tag
  v_r := pg_temp.setrp('__rc_s__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5) + 9, 'schedule_day_of_month', 20));
  IF pg_temp.occ('__rc_s__', -2, 6) <> '5/20=55 6/20=55' THEN RAISE EXCEPTION 'FAIL [R16 am Stichtag, spaeter]: % %', v_r, pg_temp.occ('__rc_s__', -2, 6); END IF;
  PERFORM pg_temp.pause('__rc_s__', pg_temp.m(-2));
  v_r := pg_temp.setrp('__rc_s__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5) + 9, 'schedule_day_of_month', 3, 'amount', 57));
  IF pg_temp.occ('__rc_s__', -2, 7) <> '6/3=57 7/3=57' OR (SELECT count(*) FROM pg_temp.ids('__rc_s__')) <> 2 THEN
    RAISE EXCEPTION 'FAIL [R16 am Stichtag, frueher]: % %', v_r, pg_temp.occ('__rc_s__', -2, 7); END IF;
  RAISE NOTICE 'PASS [R16: neuer Tag und geplante Aenderung]';
END $$;

-- [R17] Neustart vorziehen: auf einen frueheren Tag, auf heute, ueber den Umweg Pausieren; Betrag, Tag und Ende des Neustarts bleiben,
--       neu genannte gelten. Eine noch nicht begonnene Zahlung ist kein Neustart
DO $$
DECLARE v_r jsonb; v_k int := 0; v_p boolean; v_from date; v_n text; v_before text;
BEGIN
  FOREACH v_p IN ARRAY ARRAY[false, true] LOOP
    FOREACH v_from IN ARRAY ARRAY[NULL, pg_temp.m(1)] LOOP
      v_k := v_k + 1; v_n := '__rc_r' || v_k || '__';
      PERFORM pg_temp.mk(v_n, -5, pg_temp.m(-2));
      PERFORM pg_temp.setrp(v_n, jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4), 'amount', 60, 'schedule_day_of_month', 12, 'valid_to', pg_temp.m(6) - 1));
      IF v_p THEN PERFORM pg_temp.setrp(v_n, '{"status":"paused"}'); END IF;
      v_r := pg_temp.setrp(v_n, jsonb_strip_nulls(jsonb_build_object('status', 'active', 'valid_from', v_from)));
      IF pg_temp.occ(v_n, -2, 6) <> '1/12=60 2/12=60 3/12=60 4/12=60 5/12=60' OR (SELECT count(*) FROM pg_temp.ids(v_n)) <> 2
         OR (v_r->>'resumed')::boolean IS DISTINCT FROM true OR pg_temp.notes(v_r) NOT LIKE '%bank_change%'
         OR (v_r->>'first_due')::date IS DISTINCT FROM (SELECT min(o.due_date) FROM finance.fn_recurring_due_open(COALESCE(v_from, core.fn_today()), pg_temp.m(4)) o
                                                         WHERE o.recurring_payment_id IN (SELECT pg_temp.ids(v_n))) THEN
        RAISE EXCEPTION 'FAIL [R17 pausiert=% ab %]: % %', v_p, v_from, v_r, pg_temp.occ(v_n, -2, 6); END IF;
    END LOOP;
  END LOOP;
  PERFORM pg_temp.mk('__rc_rn__', -5, pg_temp.m(-2));
  PERFORM pg_temp.setrp('__rc_rn__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  v_r := pg_temp.setrp('__rc_rn__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(2), 'amount', 70, 'schedule_day_of_month', 8));
  IF pg_temp.occ('__rc_rn__', -2, 4) <> '2/8=70 3/8=70 4/8=70' THEN RAISE EXCEPTION 'FAIL [R17 mit neuem Betrag und Tag]: % %', v_r, pg_temp.occ('__rc_rn__', -2, 4); END IF;
  -- noch nicht begonnen: laeuft schon ab dem ersten Termin; der Rat „pausieren“ zoege ihn nicht vor
  PERFORM pg_temp.mk('__rc_rf__', 4);
  v_before := pg_temp.snap('__rc_rf__');
  v_r := pg_temp.setrp('__rc_rf__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(1)));
  IF v_r->>'code' IS DISTINCT FROM 'already_active' OR v_r->>'reason' LIKE '%pause it first%' OR pg_temp.snap('__rc_rf__') <> v_before THEN
    RAISE EXCEPTION 'FAIL [R17 noch nicht begonnen]: %', v_r; END IF;
  RAISE NOTICE 'PASS [R17: Neustart vorziehen]';
END $$;

-- [R18] „doch ab sofort wieder, bis …“ mit laufendem Kopf und pausiertem Glied: beides gilt; laeuft das Glied schon, bleibt es beim Ende
DO $$
DECLARE v_r jsonb;
BEGIN
  PERFORM pg_temp.mk('__rc_u__', -3);
  PERFORM pg_temp.pause('__rc_u__', pg_temp.m(-2));
  PERFORM pg_temp.setrp('__rc_u__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4)));
  v_r := pg_temp.setrp('__rc_u__', jsonb_build_object('status', 'active', 'valid_to', pg_temp.m(6) - 1));
  IF pg_temp.occ('__rc_u__', -3, 7) <> '-3/5=50 1/5=50 2/5=50 3/5=50 4/5=50 5/5=50' OR v_r->>'status_before' <> 'paused' OR v_r->>'status_after' <> 'active'
     OR (v_r->>'resumed')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [R18]: % %', v_r, pg_temp.occ('__rc_u__', -3, 7); END IF;
  v_r := pg_temp.setrp('__rc_u__', jsonb_build_object('status', 'active', 'valid_to', pg_temp.m(3) - 1));
  IF v_r ? 'resumed' OR pg_temp.occ('__rc_u__', 1, 7) <> '1/5=50 2/5=50' THEN RAISE EXCEPTION 'FAIL [R18 laeuft schon]: %', v_r; END IF;
  RAISE NOTICE 'PASS [R18: ab sofort wieder, mit Ende]';
END $$;

-- [R19] Neustart, Tag allein geaendert (oder gleich mitgenannt), dann vorgezogen: der Anker haelt keinen Termin zurueck; monatlich und
--       vierteljaehrlich, fester Tag und Monatsletzter. Eine nie begonnene Zahlung startet nicht vor ihrem ersten Monat
DO $$
DECLARE v_r jsonb; v_k int := 0; v_n text; v_c record; v_ist text; v_soll text;
BEGIN
  FOR v_c IN SELECT * FROM unnest(ARRAY[1, 3]) iv, unnest(ARRAY[12, 3, -1]) dom, unnest(ARRAY[false, true]) im_satz, unnest(ARRAY[NULL, pg_temp.m(1)]) ab LOOP
    v_k := v_k + 1; v_n := '__rc_v' || v_k || '__';
    PERFORM pg_temp.mk(v_n, -5, pg_temp.m(-2) - 1);
    UPDATE finance.recurring_payments SET schedule_interval = v_c.iv WHERE name = v_n;
    PERFORM pg_temp.setrp(v_n, jsonb_strip_nulls(jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(4), 'schedule_day_of_month', CASE WHEN v_c.im_satz THEN v_c.dom END)));
    IF NOT v_c.im_satz THEN PERFORM pg_temp.setrp(v_n, jsonb_build_object('schedule_day_of_month', v_c.dom)); END IF;
    v_r := pg_temp.setrp(v_n, jsonb_strip_nulls(jsonb_build_object('status', 'active', 'valid_from', v_c.ab)));
    -- Soll: Raster ab dem ersten Monat der Zahlung, neuer Tag, ab dem Start
    SELECT string_agg(d::text, ' ' ORDER BY d) INTO v_soll
      FROM finance.fn_schedule_occurrences(pg_temp.m(-5), v_c.iv, 'month', v_c.dom::smallint, NULL, COALESCE(v_c.ab, core.fn_today()), pg_temp.m(8) - 1) d;
    SELECT string_agg(o.due_date::text, ' ' ORDER BY o.due_date) INTO v_ist FROM finance.fn_recurring_due_open(pg_temp.m(-2), pg_temp.m(8) - 1) o
     WHERE o.recurring_payment_id IN (SELECT pg_temp.ids(v_n));
    IF v_ist IS DISTINCT FROM v_soll OR v_r->>'first_due' IS DISTINCT FROM split_part(v_soll, ' ', 1) THEN
      RAISE EXCEPTION 'FAIL [R19 %]: % ist % soll %', v_c, v_r, v_ist, v_soll; END IF;
  END LOOP;
  -- nie begonnen: erster Termin im Monat m(3), vorher abgesagt, Neustart ab m(5), Tag geaendert, dann vorgezogen
  PERFORM pg_temp.mk('__rc_vn__', 3);
  UPDATE finance.recurring_payments SET valid_to = valid_from WHERE name = '__rc_vn__';
  PERFORM pg_temp.setrp('__rc_vn__', jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(5)));
  PERFORM pg_temp.setrp('__rc_vn__', '{"schedule_day_of_month":12}');
  v_r := pg_temp.setrp('__rc_vn__', '{"status":"active"}');
  IF pg_temp.occ('__rc_vn__', -5, 5) <> '3/12=50 4/12=50 5/12=50' OR (v_r->>'first_due')::date IS DISTINCT FROM pg_temp.m(3) + 11 THEN
    RAISE EXCEPTION 'FAIL [R19 nie begonnen]: % %', v_r, pg_temp.occ('__rc_vn__', -5, 5); END IF;
  RAISE NOTICE 'PASS [R19: Neustart mit anderem Tag vorziehen]';
END $$;

-- [R20] naechster offener Termin liest nur die eigene Kette, auch wenn PostgreSQL die Tabelle fuer leer haelt (geleert, aufgeraeumt, neu
--       gefuellt): sonst kostet jeder Aufruf so viele Zugriffe wie der Haushalt Zahlungen hat. Zugriffe statt Zeit, damit Last nicht stoert
DO $$
DECLARE v_id int; v_before bigint; v_reads bigint; v_d date;
BEGIN
  v_id := pg_temp.mk('__rc_plan__', -5);
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    SELECT '__rc_fill__', r.account_id, -1, 'month', 1, pg_temp.m(-5), pg_temp.m(-5) FROM finance.recurring_payments r, generate_series(1, 60) WHERE r.id = v_id;
  UPDATE pg_class SET reltuples = 0, relpages = 26 WHERE oid = 'finance.recurring_payments'::regclass;
  SELECT seq_scan + idx_scan INTO v_before FROM pg_stat_xact_user_tables WHERE relid = 'finance.recurring_payments'::regclass;
  v_d := finance.fn_recurring_next_open(v_id, pg_temp.m(1));
  SELECT seq_scan + idx_scan - v_before INTO v_reads FROM pg_stat_xact_user_tables WHERE relid = 'finance.recurring_payments'::regclass;
  IF v_d IS DISTINCT FROM pg_temp.m(1) + 4 OR v_reads NOT BETWEEN 1 AND 20 THEN
    RAISE EXCEPTION 'FAIL [R20]: Termin %, % Zugriffe auf recurring_payments', v_d, v_reads; END IF;
  RAISE NOTICE 'PASS [R20: nur die eigene Kette] % Zugriffe', v_reads;
END $$;

ROLLBACK;
