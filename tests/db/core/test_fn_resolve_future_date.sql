-- tests/db/core/test_fn_resolve_future_date.sql
-- core.fn_resolve_future_date(text, today): die vorausschauenden Formen "end of the month", "start|end of next <month>" zusaetzlich zu
--   core.fn_resolve_date. Nur vorausschauende Felder loesen sie auf (core.fn_resolve_input_dates); in einem Buchungs- oder Ereignisfeld
--   ergaeben sie ein falsches Jahr ("Ende Februar gekauft", gesagt im Dezember).
BEGIN;

DO $$
DECLARE
  t date := '2026-12-25';
  r jsonb;
  k text;
  v text;
BEGIN
  IF core.fn_resolve_future_date('end of the month', t) IS DISTINCT FROM '2026-12-31'::date THEN RAISE EXCEPTION 'FAIL [Monatsende]'; END IF;
  IF core.fn_resolve_future_date(' End of this Month ', '2028-02-29') IS DISTINCT FROM '2028-02-29'::date THEN RAISE EXCEPTION 'FAIL [Monatsende heute, Schaltjahr]'; END IF;
  IF core.fn_resolve_future_date('start of next february', t) IS DISTINCT FROM '2027-02-01'::date THEN RAISE EXCEPTION 'FAIL [Anfang Februar]'; END IF;
  IF core.fn_resolve_future_date('end of next february', t) IS DISTINCT FROM '2027-02-28'::date THEN RAISE EXCEPTION 'FAIL [Ende Februar]'; END IF;
  IF core.fn_resolve_future_date('end of next february', '2027-12-25') IS DISTINCT FROM '2028-02-29'::date THEN RAISE EXCEPTION 'FAIL [Ende Februar Schaltjahr]'; END IF;
  -- laufender Monat: das Ende liegt noch vor uns; der Anfang nur am 1. selbst, danach nie still ein Jahr weiter
  IF core.fn_resolve_future_date('end of next december', t) IS DISTINCT FROM '2026-12-31'::date THEN RAISE EXCEPTION 'FAIL [Ende des laufenden Monats]'; END IF;
  IF core.fn_resolve_future_date('start of next december', '2026-12-01') IS DISTINCT FROM '2026-12-01'::date THEN RAISE EXCEPTION 'FAIL [Anfang heute]'; END IF;
  IF core.fn_resolve_future_date('start of next december', t) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [Anfang des laufenden Monats vorbei -> Rueckfrage]'; END IF;
  -- alles andere wie core.fn_resolve_date; ohne "next" oder als Freitext NULL
  IF core.fn_resolve_future_date('in 2 weeks', t) IS DISTINCT FROM '2027-01-08'::date OR core.fn_resolve_future_date('2027-03-04', t) IS DISTINCT FROM '2027-03-04'::date THEN
    RAISE EXCEPTION 'FAIL [uebrige Formen]'; END IF;
  FOREACH v IN ARRAY ARRAY['start of february', 'end of last february', 'mid-may', 'end of next foo', 'next february', ''] LOOP
    IF core.fn_resolve_future_date(v, t) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [% -> NULL]', v; END IF;
  END LOOP;
  IF core.fn_resolve_future_date('end of the month') IS DISTINCT FROM (date_trunc('month', core.fn_today()) + interval '1 month - 1 day')::date THEN
    RAISE EXCEPTION 'FAIL [Default heute]'; END IF;

  -- vorausschauende Felder loesen auf, rueckblickende fragen zurueck
  FOREACH k IN ARRAY ARRAY['first_payment_date', 'valid_from', 'valid_to', 'effective_from'] LOOP
    r := core.fn_resolve_input_dates(jsonb_build_object(k, 'end of next february'), ARRAY[k], t);
    IF r->'p'->>k IS DISTINCT FROM '2027-02-28' THEN RAISE EXCEPTION 'FAIL [% loest auf: %]', k, r; END IF;
  END LOOP;
  FOREACH k IN ARRAY ARRAY['transaction_date', 'event_date', 'payment_date', 'reconciliation_date', 'sale_date', 'price_date'] LOOP
    FOREACH v IN ARRAY ARRAY['end of next february', 'start of next february', 'end of the month'] LOOP
      r := core.fn_resolve_input_dates(jsonb_build_object(k, v), ARRAY[k], t);
      IF r->>'code' IS DISTINCT FROM 'invalid_date' THEN RAISE EXCEPTION 'FAIL [% darf % nicht raten: %]', k, v, r; END IF;
    END LOOP;
  END LOOP;
  -- Fakten ("seit Anfang Februar"): unveraendert roh, der Validator fragt nach; kein Monat, kein Jahr geraten
  IF core.fn_resolve_fact_dates('{"since":"start of next february","event_date":"end of the month"}'::jsonb, t)
     IS DISTINCT FROM '{"since":"start of next february","event_date":"end of the month"}'::jsonb THEN RAISE EXCEPTION 'FAIL [Fakten bleiben roh]'; END IF;

  -- Erinnerung
  r := agent.fn_resolve_monitor_due('end of the month');
  IF (r->>'due_date')::date IS DISTINCT FROM core.fn_resolve_future_date('end of the month') THEN RAISE EXCEPTION 'FAIL [Erinnerung: %]', r; END IF;
  r := agent.fn_resolve_monitor_due('start of february');
  IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [Erinnerung ohne next]'; END IF;
  RAISE NOTICE 'PASS fn_resolve_future_date';
END $$;

ROLLBACK;

-- Unter den Paket-Rollen: der Payload-Einstieg ruft die fn als INVOKER
BEGIN;
DO $$
DECLARE v_role text; r jsonb;
BEGIN
  FOREACH v_role IN ARRAY ARRAY['finance_rw', 'finance_ro', 'estate_rw'] LOOP
    EXECUTE format('SET LOCAL ROLE %I', v_role);
    r := core.fn_resolve_input_dates('{"valid_to":"end of next june"}'::jsonb, ARRAY['valid_to'], DATE '2026-12-25');
    RESET ROLE;
    IF r->'p'->>'valid_to' IS DISTINCT FROM '2027-06-30' THEN RAISE EXCEPTION 'FAIL [%: %]', v_role, r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS fn_resolve_future_date [Paket-Rollen]';
END $$;
ROLLBACK;
