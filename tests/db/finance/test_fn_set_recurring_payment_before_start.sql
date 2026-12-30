-- tests/db/finance/test_fn_set_recurring_payment_before_start.sql
-- fn_set_recurring_payment: neuer Betrag, bevor die erste Zahlung gebucht ist ("doch 15 statt 13"). Korrektur an Ort und Stelle.
BEGIN;

CREATE FUNCTION pg_temp.viacard(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE d jsonb; r jsonb;
BEGIN
  d := core.fn_dry_run('finance.fn_set_recurring_payment(jsonb)'::regprocedure, p);
  IF (d->>'ok')::boolean IS DISTINCT FROM true THEN RETURN d; END IF;
  r := finance.fn_set_recurring_payment(p || COALESCE(d->'effective', '{}'));
  IF (r - 'recurring_payment_id' - 'previous_id') IS DISTINCT FROM (d - 'recurring_payment_id' - 'previous_id' - 'dry_run') THEN
    RAISE EXCEPTION 'FAIL before start [Karte und Buchung verschieden]: % | %', d, r; END IF;
  RETURN r;
END $$;

DO $$
DECLARE v_acc int; v_rp int; r jsonb; v_first date; v_n int;
BEGIN
  v_acc := (finance.fn_create_account(jsonb_build_object('name', '__rbs_giro__', 'account_type', 'cash', 'opening_balance', 5000, 'opening_balance_date', core.fn_today() - 60))->>'account_id')::int;
  -- erste Abbuchung heute und in 20 Tagen
  FOREACH v_first IN ARRAY ARRAY[core.fn_today(), core.fn_today() + 20] LOOP
    v_rp := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__rbs ' || v_first, 'account_id', v_acc, 'direction', 'expense', 'amount', 13,
              'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', v_first))->>'recurring_payment_id')::int;
    IF v_rp IS NULL THEN RAISE EXCEPTION 'SETUP FAIL [Zahlung]'; END IF;
    SELECT count(*) INTO v_n FROM finance.recurring_payments;
    r := pg_temp.viacard(jsonb_build_object('recurring_payment_id', v_rp, 'amount', '15'));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'split')::boolean IS DISTINCT FROM false OR (r->>'first_due')::date IS DISTINCT FROM v_first
       OR (SELECT amount FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM -15 OR (SELECT count(*) FROM finance.recurring_payments) <> v_n THEN
      RAISE EXCEPTION 'FAIL before start [%]: %', v_first, r; END IF;
  END LOOP;
  -- ein Stichtag nach dem Start bleibt eine geplante Aenderung; danach korrigiert "doch 14" nicht still die spaetere
  r := pg_temp.viacard(jsonb_build_object('recurring_payment_id', v_rp, 'amount', '20', 'valid_from', core.fn_today() + 100));
  IF (r->>'split')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL before start [spaeter]: %', r; END IF;
  r := pg_temp.viacard(jsonb_build_object('recurring_payment_id', v_rp, 'amount', '14'));
  IF (SELECT amount FROM finance.recurring_payments WHERE predecessor_id = v_rp) IS DISTINCT FROM -20 THEN RAISE EXCEPTION 'FAIL before start [geplante bleibt]: %', r; END IF;
  -- erste Zahlung schon gebucht: keine Korrektur in place
  v_rp := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__rbs gebucht', 'account_id', v_acc, 'direction', 'expense', 'amount', 13,
            'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', core.fn_today()))->>'recurring_payment_id')::int;
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp, core.fn_today());
  r := pg_temp.viacard(jsonb_build_object('recurring_payment_id', v_rp, 'amount', '15'));
  IF (SELECT amount FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM -13 THEN RAISE EXCEPTION 'FAIL before start [gebucht]: %', r; END IF;
  -- neuer Tag vor der ersten Zahlung, der in ihrem Monat schon vorbei ist: abgelehnt mit dem naechsten moeglichen Tag, nie rueckwirkend faellig
  IF extract(day FROM core.fn_today()) > 1 THEN
    v_rp := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__rbs Tag', 'account_id', v_acc, 'direction', 'expense', 'amount', 13, 'schedule_interval', 1,
              'schedule_unit', 'month', 'first_payment_date', (date_trunc('month', core.fn_today()) + interval '1 month')::date - 1))->>'recurring_payment_id')::int;
    FOREACH r IN ARRAY ARRAY['{"schedule_day_of_month":"1"}'::jsonb, '{"schedule_day_of_month":"1","amount":"15"}'] LOOP
      r := pg_temp.viacard(r || jsonb_build_object('recurring_payment_id', v_rp));
      IF r->>'code' IS DISTINCT FROM 'day_in_past' OR (r->>'next_possible_date')::date IS DISTINCT FROM (date_trunc('month', core.fn_today()) + interval '1 month')::date
         OR (SELECT amount FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM -13 THEN RAISE EXCEPTION 'FAIL before start [Tag vorbei]: %', r; END IF;
    END LOOP;
  END IF;
  -- laufende Zahlung am Monatsletzten, neuer Tag 1 ist diesen Monat vorbei: der alte Termin bleibt, ab dem naechsten Monat am 1. (mit und ohne Betrag)
  IF extract(day FROM core.fn_today()) BETWEEN 2 AND 27 THEN
    FOREACH r IN ARRAY ARRAY['{"schedule_day_of_month":"1"}'::jsonb, '{"schedule_day_of_month":"1","amount":"15"}'] LOOP
      v_rp := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__rbs laufend ' || r::text, 'account_id', v_acc, 'direction', 'expense', 'amount', 13, 'schedule_interval', 1,
                'schedule_unit', 'month', 'first_payment_date', (date_trunc('month', core.fn_today()) - interval '1 month')::date + 27))->>'recurring_payment_id')::int;
      INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp, (date_trunc('month', core.fn_today()) - interval '1 month')::date + 27);
      r := pg_temp.viacard(r || jsonb_build_object('recurring_payment_id', v_rp));
      IF (r->>'first_due')::date IS DISTINCT FROM (date_trunc('month', core.fn_today()) + interval '1 month')::date OR (SELECT string_agg(o.due_date::text, ' ' ORDER BY o.due_date)
            FROM finance.fn_recurring_due_open(core.fn_today() - 60, (date_trunc('month', core.fn_today()) + interval '2 months')::date) o
           WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage((r->>'recurring_payment_id')::int)))
         IS DISTINCT FROM (date_trunc('month', core.fn_today())::date + 27) || ' ' || (date_trunc('month', core.fn_today()) + interval '1 month')::date || ' ' || (date_trunc('month', core.fn_today()) + interval '2 months')::date THEN
        RAISE EXCEPTION 'FAIL before start [laufend, Tag vorbei]: %', r; END IF;
    END LOOP;
  END IF;
  -- noch nicht begonnen, "ab dem uebernaechsten Monat immer am 5." ohne Betrag: die erste Zahlung bleibt, wo sie ist
  v_first := (date_trunc('month', core.fn_today()) + interval '1 month')::date + 27;
  v_rp := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__rbs spaeter Tag', 'account_id', v_acc, 'direction', 'expense', 'amount', 13, 'schedule_interval', 1,
            'schedule_unit', 'month', 'first_payment_date', v_first))->>'recurring_payment_id')::int;
  r := pg_temp.viacard(jsonb_build_object('recurring_payment_id', v_rp, 'schedule_day_of_month', '5', 'valid_from', (date_trunc('month', core.fn_today()) + interval '2 months')::date));
  IF (SELECT string_agg(o.due_date::text, ' ' ORDER BY o.due_date) FROM finance.fn_recurring_due_open(core.fn_today() - 60, (date_trunc('month', core.fn_today()) + interval '3 months')::date) o
       WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage((r->>'recurring_payment_id')::int))) IS DISTINCT FROM v_first || ' ' || ((date_trunc('month', core.fn_today()) + interval '2 months')::date + 4) THEN
    RAISE EXCEPTION 'FAIL before start [spaeter Tag]: %', r; END IF;
  RAISE NOTICE 'PASS before start [heute, spaeter, geplante bleibt, gebucht]';
END $$;

ROLLBACK;
