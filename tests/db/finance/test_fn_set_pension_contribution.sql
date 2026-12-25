-- tests/db/finance/test_fn_set_pension_contribution.sql
-- fn_set_pension: Beitrag aendern (contribution_amount, effective_from, Rhythmus) und ersten Beitrag nachtragen.
-- Jeder Fall laeuft in einem eigenen Savepoint (RS000) und sieht nur das gemeinsame Konto.
BEGIN;

DO $$
DECLARE
  v_t DATE := current_date;
  v_res JSONB; v_giro INT; v_depot INT; v_pen INT; v_rp INT; v_head INT; v_n INT := 0;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__spc_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_giro;
  SELECT (finance.fn_create_account(jsonb_build_object('name','__spc_depot__','account_type','stocks_depot','currency','EUR',
            'settlement_id',v_giro))->>'account_id')::int INTO v_depot;
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id',v_giro,'amount',9000,'direction','inflow','transaction_date',v_t - 120));

  -- C1 Korrektur direkt nach dem Anlegen: in place, kein neues Glied
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private','contribution_amount',150,
      'debit_account_id',v_giro,'first_payment_date',v_t + 10));
    v_pen := (v_res->>'pension_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',200));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'split')::boolean IS DISTINCT FROM false
       OR (v_res->>'recurring_payment_id')::int IS DISTINCT FROM v_rp
       OR (v_res->>'contribution_amount')::numeric IS DISTINCT FROM 200
       OR (v_res->>'monthly_contribution')::numeric IS DISTINCT FROM 200
       OR (v_res->>'first_due')::date IS DISTINCT FROM v_t + 10
       OR (SELECT amount FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM -200
       OR (SELECT count(*) FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))) <> 1 THEN
      RAISE EXCEPTION 'FAIL C1 Korrektur in place: %', v_res; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- C2 mit Historie: neues Glied ab dem naechsten offenen Termin, alter Beitrag bleibt stehen
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private','contribution_amount',150,
      'debit_account_id',v_giro,'first_payment_date',v_t - 40));
    v_pen := (v_res->>'pension_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_rp,'due_date',v_t - 40));
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) SELECT o.recurring_payment_id, (o.due_date)::date
      FROM finance.fn_recurring_due_open(v_t - 1) o WHERE o.recurring_payment_id = v_rp ON CONFLICT DO NOTHING;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',220));
    v_head := (SELECT recurring_payment_id FROM finance.pension WHERE id = v_pen);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'split')::boolean IS DISTINCT FROM true
       OR (v_res->>'previous_id')::int IS DISTINCT FROM v_rp OR v_head = v_rp
       OR (v_res->>'recurring_payment_id')::int IS DISTINCT FROM v_head
       OR (v_res->>'contribution_amount')::numeric IS DISTINCT FROM 220
       OR (v_res->>'monthly_contribution')::numeric IS DISTINCT FROM 220
       OR (v_res->>'first_due')::date IS DISTINCT FROM (SELECT valid_from FROM finance.recurring_payments WHERE id = v_head)
       OR (v_res->>'first_due')::date < v_t
       OR (SELECT amount FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM -150
       OR (SELECT amount FROM finance.recurring_payments WHERE id = v_head) IS DISTINCT FROM -220
       OR (SELECT name FROM finance.recurring_payments WHERE id = v_head) IS DISTINCT FROM 'AV-Beitrag __spc_pen__' THEN
      RAISE EXCEPTION 'FAIL C2 neues Glied: %', v_res; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- C3 genannter Stichtag (auch relativ): der neue Beitrag gilt erst ab dort
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private','contribution_amount',150,
      'debit_account_id',v_giro,'first_payment_date',v_t - 40));
    v_pen := (v_res->>'pension_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',100,'effective_from','in 3 months'));
    v_head := (SELECT recurring_payment_id FROM finance.pension WHERE id = v_pen);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'first_due')::date < (v_t + interval '3 months')::date
       OR (v_res->>'first_due')::date > (v_t + interval '4 months')::date
       OR (v_res->'effective'->>'effective_from') IS NULL
       OR (SELECT contribution_amount FROM finance.pension_overview WHERE id = v_pen) IS DISTINCT FROM 150
       OR EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t - 60, v_t + 200) u
                   WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head))
                     AND u.amount IS DISTINCT FROM (CASE WHEN u.due_date < (v_res->>'first_due')::date THEN -150 ELSE -100 END)) THEN
      RAISE EXCEPTION 'FAIL C3 Stichtag: %', v_res; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- C4 gleicher Beitrag = keine Aenderung; C5 Beitrag 0/negativ; C6 Rhythmus ohne Betrag; C8 Konto an bestehender Kette
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private','contribution_amount',150,
      'debit_account_id',v_giro,'first_payment_date',v_t - 40));
    v_pen := (v_res->>'pension_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',150));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res ? 'split' OR v_res ? 'contribution_amount'
       OR (SELECT count(*) FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))) <> 1 THEN
      RAISE EXCEPTION 'FAIL C4 gleicher Beitrag: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',0));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%paused%' THEN
      RAISE EXCEPTION 'FAIL C5 Beitrag 0: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',-5));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL C5 Beitrag negativ: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'schedule_unit','year'));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL C6 Rhythmus ohne Betrag: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'schedule_unit','fortnight','contribution_amount',10));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL C6 unbekannter Rhythmus: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',180,'debit_account_id',v_giro));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL C8 Konto an bestehender Kette: %', v_res; END IF;
    IF (SELECT amount FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM -150 THEN
      RAISE EXCEPTION 'FAIL C5-C8: eine Ablehnung hat geschrieben'; END IF;
    -- C11 neuer Rhythmus mit Betrag: Monatswert rechnet die DB
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',1200,'schedule_unit','year'));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'monthly_contribution')::numeric IS DISTINCT FROM 100
       OR (v_res->>'contribution_amount')::numeric IS DISTINCT FROM 1200 THEN
      RAISE EXCEPTION 'FAIL C11 Jahresbeitrag: %', v_res; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- C7 erster Beitrag an einer Vorsorge ohne Beitrag
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private'));
    v_pen := (v_res->>'pension_id')::int;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',90,'debit_account_id',v_giro));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%effective_from%' THEN
      RAISE EXCEPTION 'FAIL C7 ohne Datum: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',90,'effective_from',v_t + 20));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%account%' THEN
      RAISE EXCEPTION 'FAIL C7 ohne Konto: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',90,'effective_from',v_t + 20,'debit_account_id',v_depot));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL C7 Depot als Konto: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'debit_account_id',v_giro));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL C7 Konto ohne Beitrag: %', v_res; END IF;
    IF (SELECT recurring_payment_id FROM finance.pension WHERE id = v_pen) IS NOT NULL THEN
      RAISE EXCEPTION 'FAIL C7: eine Ablehnung hat eine Zahlung angelegt'; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',90,'effective_from',v_t + 20,'debit_account_id',v_giro));
    v_head := (SELECT recurring_payment_id FROM finance.pension WHERE id = v_pen);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_head IS NULL
       OR (v_res->>'recurring_payment_id')::int IS DISTINCT FROM v_head
       OR (v_res->>'first_due')::date IS DISTINCT FROM v_t + 20
       OR (v_res->>'contribution_amount')::numeric IS DISTINCT FROM 90
       OR (v_res->>'monthly_contribution')::numeric IS DISTINCT FROM 90
       OR (SELECT amount FROM finance.recurring_payments WHERE id = v_head) IS DISTINCT FROM -90
       OR (SELECT account_id FROM finance.recurring_payments WHERE id = v_head) IS DISTINCT FROM v_giro
       OR (SELECT name FROM finance.recurring_payments WHERE id = v_head) IS DISTINCT FROM 'AV-Beitrag __spc_pen__'
       OR (SELECT min(u.due_date) FROM finance.fn_upcoming_payments(v_t - 60, v_t + 200) u WHERE u.recurring_payment_id = v_head) IS DISTINCT FROM v_t + 20 THEN
      RAISE EXCEPTION 'FAIL C7 erster Beitrag: %', v_res; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- C9 pausierte Vorsorge: Beitrag abgelehnt; status active + Beitrag im selben Aufruf: erst reaktivieren, dann Beitrag
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private','contribution_amount',150,
      'debit_account_id',v_giro,'first_payment_date',v_t - 40));
    v_pen := (v_res->>'pension_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_rp,'due_date',v_t - 40));
    v_res := finance.fn_close_pension(jsonb_build_object('pension_name','__spc_pen__'));
    IF (v_res->>'action') IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'FAIL C9 setup: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',170));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%active%' THEN
      RAISE EXCEPTION 'FAIL C9 pausiert: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',170,'status','paid_out'));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL C9 Beitrag + paid_out: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',170,'status','active'));
    v_head := (SELECT recurring_payment_id FROM finance.pension WHERE id = v_pen);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'recurring_payment_id')::int IS DISTINCT FROM v_head
       OR (v_res->>'contribution_amount')::numeric IS DISTINCT FROM 170
       OR (SELECT contribution_amount FROM finance.pension_overview WHERE id = v_pen) IS DISTINCT FROM 170
       OR (SELECT status FROM finance.pension WHERE id = v_pen) IS DISTINCT FROM 'active'
       OR EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t - 60, v_t + 200) u
                   WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head)) AND (u.due_date < v_t OR u.amount <> -170))
       OR (SELECT count(*) FROM finance.fn_upcoming_payments(v_t, v_t + 100) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head))) < 2 THEN
      RAISE EXCEPTION 'FAIL C9 reaktivieren + Beitrag: % / Glieder %', v_res,
        (SELECT string_agg(amount || ' ' || status || ' [' || valid_from || '..' || coalesce(valid_to::text, '-') || ')', ' | ' ORDER BY valid_from, id)
           FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_head))); END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- C12 geplante Aenderung, dann pausieren: kein Glied bleibt faellig; C17 Stichtag vor der geplanten Aenderung abgelehnt;
  -- C13 schliessen nach einer Aenderung: Historie am Vorgaenger zaehlt (Soft-Close, nichts geloescht, nichts mehr faellig)
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private','contribution_amount',150,
      'debit_account_id',v_giro,'first_payment_date',v_t - 40));
    v_pen := (v_res->>'pension_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_rp,'due_date',v_t - 40));
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',300,'effective_from',v_t + 100));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL C12 setup: %', v_res; END IF;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',250,'effective_from',v_t + 45));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR (v_res->>'planned_from')::date IS NULL THEN
      RAISE EXCEPTION 'FAIL C17 Stichtag vor geplanter Aenderung: %', v_res; END IF;
    BEGIN
      v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'status','paused'));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true
         OR EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 400) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))) THEN
        RAISE EXCEPTION 'FAIL C12 pausiert mit geplanter Aenderung: noch Termine faellig (%)', v_res; END IF;
      v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'status','active'));
      IF (SELECT count(*) FROM finance.fn_upcoming_payments(v_t, v_t + 60) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp)) AND u.amount = -150) < 1
         OR (SELECT count(*) FROM finance.fn_upcoming_payments(v_t + 100, v_t + 200) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp)) AND u.amount = -300) < 2 THEN
        RAISE EXCEPTION 'FAIL C12 wieder aktiv: Termine fehlen (%)', v_res; END IF;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
    v_res := finance.fn_close_pension(jsonb_build_object('pension_name','__spc_pen__'));
    IF (v_res->>'action') IS DISTINCT FROM 'closed' OR (v_res->>'tx_count')::int IS DISTINCT FROM 1
       OR NOT EXISTS (SELECT 1 FROM finance.pension WHERE id = v_pen)
       OR EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 400) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))) THEN
      RAISE EXCEPTION 'FAIL C13 schliessen nach Aenderung: %', v_res; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- C13b schliessen ohne jede Buchung nach einer geplanten Aenderung: Vorsorge und alle Glieder weg
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private','contribution_amount',150,
      'debit_account_id',v_giro,'first_payment_date',v_t - 40));
    v_pen := (v_res->>'pension_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',300,'effective_from',v_t + 100));
    v_res := finance.fn_close_pension(jsonb_build_object('pension_name','__spc_pen__'));
    IF (v_res->>'action') IS DISTINCT FROM 'deleted' OR EXISTS (SELECT 1 FROM finance.pension WHERE id = v_pen)
       OR EXISTS (SELECT 1 FROM finance.recurring_payments WHERE name = 'AV-Beitrag __spc_pen__') THEN
      RAISE EXCEPTION 'FAIL C13b loeschen mit Kette: %', v_res; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- C14 geschlossen + active + Beitrag am Abbuchungstag (woechentlich, heute faellig): der neue Beitrag gilt ab heute
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private','contribution_amount',40,
      'debit_account_id',v_giro,'first_payment_date',v_t - 28,'schedule_unit','week'));
    v_pen := (v_res->>'pension_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_rp,'due_date',v_t - 28));
    PERFORM finance.fn_close_pension(jsonb_build_object('pension_name','__spc_pen__'));
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',55,'status','active'));
    v_head := (SELECT recurring_payment_id FROM finance.pension WHERE id = v_pen);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'first_due')::date IS DISTINCT FROM v_t
       OR EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t - 60, v_t + 60) u
                   WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head)) AND (u.due_date < v_t OR u.amount <> -55)) THEN
      RAISE EXCEPTION 'FAIL C14 reaktivieren + Beitrag am Abbuchungstag: %', v_res; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- C15 gleicher Betrag, neuer Rhythmus: ist eine Aenderung; C16 erster Beitrag an der gesetzlichen Rente (freiwillig)
  BEGIN
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_pen__','pension_type','private','contribution_amount',150,
      'debit_account_id',v_giro,'first_payment_date',v_t - 40));
    v_pen := (v_res->>'pension_id')::int;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',150,'schedule_unit','year'));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'split')::boolean IS DISTINCT FROM true
       OR (v_res->>'monthly_contribution')::numeric IS DISTINCT FROM 12.5 OR (v_res->>'previous_contribution_amount')::numeric IS DISTINCT FROM 150 THEN
      RAISE EXCEPTION 'FAIL C15 neuer Rhythmus bei gleichem Betrag: %', v_res; END IF;
    v_res := finance.fn_create_pension(jsonb_build_object('name','__spc_stat__','pension_type','statutory'));
    v_pen := (v_res->>'pension_id')::int;
    v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'contribution_amount',95,'effective_from',v_t + 15,'debit_account_id',v_giro));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'first_due')::date IS DISTINCT FROM v_t + 15 THEN
      RAISE EXCEPTION 'FAIL C16 gesetzliche Rente, erster Beitrag: %', v_res; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  IF v_n <> 10 THEN RAISE EXCEPTION 'FAIL set_pension contribution: nur % von 10 Faellen gelaufen', v_n; END IF;
  RAISE NOTICE 'PASS set_pension contribution [% Faelle, C1-C17]', v_n;
END $$;

-- Wieder aktiv nach fn_close_pension (Vorsorge hat kein Vertragsende, deshalb gibt es nur "heute beendet"): der Beitrag laeuft mit
-- dem Betrag weiter, der beim Schliessen galt. Tage relativ zu heute, m(k) = Monatserster in k Monaten; geplant ist je 20 -> 25 ab m(5).
CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
CREATE FUNCTION pg_temp.rp(p_id int) RETURNS int LANGUAGE sql AS $$ SELECT recurring_payment_id FROM finance.pension WHERE id = p_id $$;
CREATE FUNCTION pg_temp.due(p_id int) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(COALESCE((SELECT string_agg(abs(r.amount)::int::text, '+') FROM finance.fn_recurring_due_open(pg_temp.m(k), pg_temp.m(k + 1) - 1) o
                                 JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
                                WHERE r.id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(p_id)))), '-'), ' ' ORDER BY k) FROM generate_series(1, 7) k $$;
CREATE FUNCTION pg_temp.notes(p_r jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(replace(l->>'value', 'finance.note.', '') || '@' || (l->'params'->'date'->>'value')
                               || COALESCE('=' || (l->'params'->'amount'->>'value')::numeric::int, ''), ' '), '')
      FROM jsonb_array_elements(COALESCE(p_r->'card_lines', '[]')) l $$;
CREATE FUNCTION pg_temp.setpen(p_id int, p_more jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_set_pension(jsonb_build_object('pension_id', p_id) || p_more) $$;
-- Vorsorge 20 im Monat mit einem gebuchten Termin (sonst loescht fn_close_pension sie ganz)
CREATE FUNCTION pg_temp.mkpen(p_name text, p_acc int, p_planned boolean, p_close boolean) RETURNS int LANGUAGE plpgsql AS $$
DECLARE i int; r jsonb;
BEGIN
  i := (finance.fn_create_pension(jsonb_build_object('name', p_name, 'pension_type', 'private', 'contribution_amount', 20, 'schedule_unit', 'month',
         'first_payment_date', pg_temp.m(-1), 'debit_account_id', p_acc))->>'pension_id')::int;
  r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', pg_temp.rp(i), 'due_date', pg_temp.m(-1)));
  IF p_planned THEN r := pg_temp.setpen(i, jsonb_build_object('contribution_amount', 25, 'effective_from', pg_temp.m(5))); END IF;
  IF pg_temp.due(i) <> (CASE WHEN p_planned THEN '20 20 20 20 25 25 25' ELSE '20 20 20 20 20 20 20' END) THEN
    RAISE EXCEPTION 'FAIL pension reactivate [Setup]: % | %', r, pg_temp.due(i); END IF;
  IF p_close THEN
    r := finance.fn_close_pension(jsonb_build_object('pension_name', p_name));
    IF r->>'action' IS DISTINCT FROM 'closed' OR pg_temp.due(i) <> '- - - - - - -' THEN RAISE EXCEPTION 'FAIL pension reactivate [Setup zu]: % | %', r, pg_temp.due(i); END IF;
  END IF;
  RETURN i;
END $$;

DO $$
DECLARE a int; i int; r jsonb; v_n int;
BEGIN
  a := (finance.fn_create_account(jsonb_build_object('name', '__spc_re__', 'account_type', 'cash', 'opening_balance', '5000', 'opening_balance_date', pg_temp.m(-3)))->>'account_id')::int;

  -- R1 geschlossen, wieder aktiv: faellig ab dem naechsten Termin, der steht in der Antwort
  i := pg_temp.mkpen('__spc_r1__', a, false, true);
  r := pg_temp.setpen(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '20 20 20 20 20 20 20' OR (r->>'recurring_payment_id')::int IS DISTINCT FROM pg_temp.rp(i)
     OR pg_temp.notes(r) <> '' OR (r->>'first_due')::date IS DISTINCT FROM finance.fn_recurring_next_open(pg_temp.rp(i), core.fn_today()) OR r->>'first_due' IS NULL THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R1 geschlossen]: % | %', r, pg_temp.due(i); END IF;

  -- R2 mit geplanter Aenderung: 20 laeuft weiter (nicht sofort 25), die Aenderung entfaellt und steht auf der Karte
  i := pg_temp.mkpen('__spc_r2__', a, true, true);
  r := pg_temp.setpen(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '20 20 20 20 20 20 20'
     OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_change_dropped@' || pg_temp.m(5) || '=20' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R2 geplante Aenderung]: % | % | %', r, pg_temp.due(i), pg_temp.notes(r); END IF;

  -- R3 nur pausiert (Beitragsfreistellung): die geplante Aenderung kommt wie geplant und wird genannt
  i := pg_temp.mkpen('__spc_r3__', a, true, false);
  r := pg_temp.setpen(i, '{"status":"paused"}');
  r := pg_temp.setpen(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '20 20 20 20 25 25 25' OR r->>'later_planned' IS DISTINCT FROM '25.00 from ' || pg_temp.m(5)
     OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_planned_next@' || pg_temp.m(5) || '=25' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R3 pausiert]: % | % | %', r, pg_temp.due(i), pg_temp.notes(r); END IF;

  -- R6 mit neuem Beitrag im selben Aufruf: der bisherige ist der laufende, nicht der geplante
  i := pg_temp.mkpen('__spc_r6__', a, true, true);
  r := pg_temp.setpen(i, '{"status":"active","contribution_amount":22}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '22 22 22 22 22 22 22' OR (r->>'previous_contribution_amount')::numeric IS DISTINCT FROM 20
     OR (r->>'contribution_amount')::numeric IS DISTINCT FROM 22 OR (r->>'recurring_payment_id')::int IS DISTINCT FROM pg_temp.rp(i)
     OR pg_temp.notes(r) IS DISTINCT FROM 'recurring_change_dropped@' || pg_temp.m(5) || '=22' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R6 neuer Beitrag]: % | % | %', r, pg_temp.due(i), pg_temp.notes(r); END IF;

  -- R7 der Beitrag wird erst nach dem Wieder-Oeffnen abgelehnt (Stichtag vor dem Neustart): nichts bleibt geschrieben
  i := pg_temp.mkpen('__spc_r7__', a, true, true);
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.setpen(i, jsonb_build_object('status', 'active', 'contribution_amount', 22, 'effective_from', pg_temp.m(-1)));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR (SELECT count(*) FROM finance.recurring_payments) <> v_n OR pg_temp.due(i) <> '- - - - - - -'
     OR (SELECT status::text FROM finance.pension WHERE id = i) <> 'paused' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R7 Rollback]: % | % statt % Zeilen', r, (SELECT count(*) FROM finance.recurring_payments), v_n; END IF;

  -- R8 steht auf aktiv, der Beitrag ist aber beendet (Altbestand): derselbe Aufruf setzt ihn fort
  UPDATE finance.pension SET status = 'active' WHERE id = i;
  r := pg_temp.setpen(i, '{"status":"active"}');
  IF pg_temp.due(i) <> '20 20 20 20 20 20 20' THEN RAISE EXCEPTION 'FAIL pension reactivate [R8 Altbestand]: % | %', r, pg_temp.due(i); END IF;
  -- R9 laeuft schon: nichts aendert sich, keine Hinweise
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.setpen(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT count(*) FROM finance.recurring_payments) <> v_n OR pg_temp.due(i) <> '20 20 20 20 20 20 20'
     OR pg_temp.notes(r) <> '' OR r ? 'first_due' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R9 laeuft schon]: % | %', r, pg_temp.due(i); END IF;

  -- R10 der Stichtag der geplanten Aenderung lag zwischen Ende und Wieder-Aktivieren: ihr Betrag gilt, die Antwort nennt ihn
  i := pg_temp.mkpen('__spc_r10__', a, true, true);
  UPDATE finance.recurring_payments SET valid_to = pg_temp.m(-1) + 4 WHERE id = (SELECT predecessor_id FROM finance.recurring_payments WHERE id = pg_temp.rp(i));
  UPDATE finance.recurring_payments SET valid_from = pg_temp.m(-1) + 9, valid_to = pg_temp.m(-1) + 9 WHERE id = pg_temp.rp(i);
  r := pg_temp.setpen(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '25 25 25 25 25 25 25' OR pg_temp.notes(r) <> ''
     OR (r->>'next_due')::date IS DISTINCT FROM finance.fn_recurring_next_open(pg_temp.rp(i), core.fn_today()) OR (r->>'next_due_amount')::numeric IS DISTINCT FROM 25 THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R10 Stichtag verstrichen]: % | %', r, pg_temp.due(i); END IF;

  -- R11 heute gebucht, heute geschlossen, wieder aktiv mit 30 ab heute: ablehnen und nichts schreiben (sonst liefe still der alte
  -- Beitrag weiter); ohne Datum gelten 30 ab der naechsten Abbuchung
  i := (finance.fn_create_pension(jsonb_build_object('name', '__spc_r11__', 'pension_type', 'private', 'contribution_amount', 20, 'schedule_unit', 'month',
         'first_payment_date', core.fn_today(), 'debit_account_id', a))->>'pension_id')::int;
  r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', pg_temp.rp(i), 'due_date', core.fn_today()));
  r := finance.fn_close_pension('{"pension_name":"__spc_r11__"}');
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.setpen(i, jsonb_build_object('status', 'active', 'contribution_amount', 30, 'effective_from', core.fn_today()));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'already_booked' OR r->>'reason' LIKE '%lready planned%'
     OR (SELECT count(*) FROM finance.recurring_payments) <> v_n OR pg_temp.due(i) <> '- - - - - - -' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R11 ab heute]: % | %', r, pg_temp.due(i); END IF;
  r := pg_temp.setpen(i, '{"status":"active","contribution_amount":30}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '30 30 30 30 30 30 30' OR r ? 'previous_planned' OR r ? 'later_planned'
     OR (r->>'previous_contribution_amount')::numeric IS DISTINCT FROM 20 OR r ? 'next_due' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R11 ohne Datum]: % | %', r, pg_temp.due(i); END IF;

  -- R12 zwei Monate pausiert: die Termine der Pause werden nicht nachgefordert und stehen auf der Karte, was davor offen war, bleibt offen
  i := (finance.fn_create_pension(jsonb_build_object('name', '__spc_r12__', 'pension_type', 'private', 'contribution_amount', 20, 'schedule_unit', 'month',
         'first_payment_date', pg_temp.m(-3) + 9, 'debit_account_id', a))->>'pension_id')::int;
  r := pg_temp.setpen(i, '{"status":"paused"}');
  UPDATE finance.recurring_payments SET paused_since = pg_temp.m(-2) + 1 WHERE id = pg_temp.rp(i);
  r := pg_temp.setpen(i, '{"status":"active"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '20 20 20 20 20 20 20'
     OR (SELECT string_agg(o.due_date::text, ' ') FROM finance.fn_recurring_due_open(pg_temp.m(-4), core.fn_today() - 1) o WHERE o.recurring_payment_id = pg_temp.rp(i))
        IS DISTINCT FROM (pg_temp.m(-3) + 9)::text
     OR NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id = pg_temp.rp(i) AND s.due_date = pg_temp.m(-1) + 9 AND s.paused)
     OR r->'card_lines'->0->>'value' IS DISTINCT FROM 'finance.note.recurring_skipped' OR (r->>'next_due')::date < core.fn_today() THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R12 Pause ueber Monate]: % | %', r,
      (SELECT string_agg(o.due_date::text, ' ') FROM finance.fn_recurring_due_open(pg_temp.m(-4), core.fn_today() - 1) o WHERE o.recurring_payment_id = pg_temp.rp(i)); END IF;

  -- R12b neuer Beitrag ab einem Tag in der Pause: eigener Grund mit dem fruehesten Tag, nichts geschrieben; ab diesem Tag geht es
  r := pg_temp.setpen(i, '{"status":"paused"}');
  UPDATE finance.recurring_payments SET paused_since = core.fn_today() - 40 WHERE id = pg_temp.rp(i);
  SELECT count(*) INTO v_n FROM finance.recurring_payment_skips;
  r := pg_temp.setpen(i, jsonb_build_object('status', 'active', 'contribution_amount', 30, 'effective_from', core.fn_today() - 35));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'code' IS DISTINCT FROM 'during_pause' OR (r->>'earliest_from')::date IS DISTINCT FROM core.fn_today()
     OR r->>'reason' NOT LIKE '%' || core.fn_today() || '%' OR r->>'reason' LIKE '%already booked%' OR (SELECT count(*) FROM finance.recurring_payment_skips) <> v_n
     OR (SELECT status::text FROM finance.pension WHERE id = i) <> 'paused' OR pg_temp.due(i) <> '- - - - - - -' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R12b Stichtag in der Pause]: % | %', r, pg_temp.due(i); END IF;
  r := pg_temp.setpen(i, jsonb_build_object('status', 'active', 'contribution_amount', 30, 'effective_from', r->>'earliest_from'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '30 30 30 30 30 30 30' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R12b ab dem genannten Tag]: % | %', r, pg_temp.due(i); END IF;

  -- R12c kurze Pause ohne Termin darin: ein Tag vor der Pause (der offene Termin bekommt den neuen Beitrag) und ein Tag in der Pause gehen
  FOREACH v_n IN ARRAY ARRAY[25, 10] LOOP
    i := (finance.fn_create_pension(jsonb_build_object('name', '__spc_r12c_' || v_n || '__', 'pension_type', 'private', 'contribution_amount', 20,
           'schedule_unit', 'month', 'first_payment_date', core.fn_today() - 25, 'debit_account_id', a))->>'pension_id')::int;
    r := pg_temp.setpen(i, '{"status":"paused"}');
    UPDATE finance.recurring_payments SET paused_since = core.fn_today() - 15, valid_from = core.fn_today() - 60 WHERE id = pg_temp.rp(i);
    r := pg_temp.setpen(i, jsonb_build_object('status', 'active', 'contribution_amount', 30, 'effective_from', core.fn_today() - v_n));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '30 30 30 30 30 30 30'
       OR (SELECT string_agg(o.due_date || '=' || abs(x.amount)::int, ' ') FROM finance.fn_recurring_due_open(core.fn_today() - 40, core.fn_today() - 1) o
             JOIN finance.recurring_payments x ON x.id = o.recurring_payment_id WHERE x.id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(i))))
          IS DISTINCT FROM (core.fn_today() - 25) || '=' || (CASE v_n WHEN 25 THEN 30 ELSE 20 END) THEN
      RAISE EXCEPTION 'FAIL pension reactivate [R12c vor % Tagen]: % | %', v_n, r, pg_temp.due(i); END IF;
  END LOOP;
  -- R12d beendet: jeder Tag vor heute wird mit dem fruehesten Tag abgelehnt
  i := pg_temp.mkpen('__spc_r12d__', a, false, true);
  r := pg_temp.setpen(i, jsonb_build_object('status', 'active', 'contribution_amount', 30, 'effective_from', core.fn_today() - 1));
  IF r->>'code' IS DISTINCT FROM 'during_pause' OR (r->>'earliest_from')::date IS DISTINCT FROM core.fn_today() THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R12d beendet]: %', r; END IF;
  -- R12e beendet, wieder aktiv mit neuem Rhythmus: ab dem naechsten Termin alle 3 Monate, nicht im Raster der ersten Abbuchung
  r := pg_temp.setpen(i, '{"status":"active","contribution_amount":60,"schedule_interval":3,"schedule_unit":"month"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true
     OR pg_temp.due(i) IS DISTINCT FROM (CASE WHEN core.fn_today() = pg_temp.m(0) THEN '- - 60 - - 60 -' ELSE '60 - - 60 - - 60' END) THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R12e neuer Rhythmus]: % | %', r, pg_temp.due(i); END IF;
  -- R12f nur der Beitrag steht still, die Vorsorge selbst ist aktiv: der Grund nennt den Beitrag, nicht "provision is active"
  i := (finance.fn_create_pension(jsonb_build_object('name', '__spc_r12f__', 'pension_type', 'private', 'contribution_amount', 20,
         'schedule_unit', 'month', 'first_payment_date', core.fn_today() - 60, 'debit_account_id', a))->>'pension_id')::int;
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = pg_temp.rp(i);
  UPDATE finance.recurring_payments SET paused_since = core.fn_today() - 45 WHERE id = pg_temp.rp(i);
  r := pg_temp.setpen(i, jsonb_build_object('status', 'active', 'contribution_amount', 30, 'effective_from', core.fn_today() - 40));
  IF r->>'code' IS DISTINCT FROM 'during_pause' OR r->>'reason' NOT LIKE 'The contribution is paused and nothing is debited%' THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R12f nur der Beitrag pausiert]: %', r; END IF;

  -- R13 wieder aktiv mit neuem Beitrag erst ab einem spaeteren Tag: beide Termine mit Betrag
  i := pg_temp.mkpen('__spc_r13__', a, false, true);
  r := pg_temp.setpen(i, jsonb_build_object('status', 'active', 'contribution_amount', 22, 'effective_from', pg_temp.m(4)));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due(i) <> '20 20 20 22 22 22 22' OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(4)
     OR (r->>'next_due')::date IS DISTINCT FROM finance.fn_recurring_next_open(pg_temp.rp(i), core.fn_today()) OR (r->>'next_due')::date > pg_temp.m(1)
     OR (r->>'next_due_amount')::numeric IS DISTINCT FROM 20 THEN
    RAISE EXCEPTION 'FAIL pension reactivate [R13 spaeterer Beitrag]: % | %', r, pg_temp.due(i); END IF;
  RAISE NOTICE 'PASS set_pension [wieder aktiv: geschlossen, geplante Aenderung, pausiert, neuer Beitrag, Rollback, Altbestand, Stichtag verstrichen, heute gebucht, Pause ueber Monate, spaeterer Beitrag]';
END $$;
ROLLBACK;
