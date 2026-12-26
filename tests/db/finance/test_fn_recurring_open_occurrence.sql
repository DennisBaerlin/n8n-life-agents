-- tests/db/finance/test_fn_recurring_open_occurrence.sql
-- Nach einem Betragswechsel bleibt der offene Termin des alten Glieds auffindbar und zum alten Betrag buchbar. Sind mehrere offen, waehlt nur
-- ein genannter Tag; sonst kommen die Termine mit Betrag zur Auswahl.
BEGIN;

DO $$
DECLARE
  v_acct INT; v_old INT; v_head INT; v_res JSONB; v_due DATE; v_rp INT; v_n INT; v_cand JSONB; v_d TEXT;
  v_day DATE := CURRENT_DATE - 5;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__openocc__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_old := finance.fn_add_recurring_payment(v_acct, -50, '__openocc_gym__', 1::smallint, 'month'::finance.schedule_unit,
                                          LEAST(extract(day FROM v_day)::int, 28)::smallint, v_day, v_day, NULL, NULL, NULL);
  IF NOT EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(CURRENT_DATE) o WHERE o.recurring_payment_id = v_old) THEN
    -- Tag 29 bis 31: Der Monats-Rhythmus kennt nur 1 bis 28, also woechentlich mit demselben Starttag
    UPDATE finance.recurring_payments SET schedule_day_of_month = NULL, schedule_unit = 'week', schedule_interval = 4 WHERE id = v_old;
  END IF;
  SELECT o.due_date INTO v_due FROM finance.fn_recurring_due_open(CURRENT_DATE) o WHERE o.recurring_payment_id = v_old;
  IF v_due IS NULL THEN RAISE EXCEPTION 'FAIL [Fixture]: kein offener Termin vor dem Wechsel'; END IF;

  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_old, 'amount', 60));
  IF (v_res->>'split')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Wechsel]: %', v_res; END IF;
  SELECT r.id INTO v_head FROM finance.fn_resolve_recurring_payment('__openocc_gym__') r;
  IF v_head IS NOT DISTINCT FROM v_old THEN RAISE EXCEPTION 'FAIL [Fixture]: Name muss auf das neue Glied aufloesen'; END IF;

  SELECT o.recurring_payment_id, o.due_date INTO v_rp, v_due FROM finance.fn_recurring_open_occurrence(v_head, CURRENT_DATE) o;
  IF v_rp IS DISTINCT FROM v_old OR v_due > CURRENT_DATE - 1 THEN
    RAISE EXCEPTION 'FAIL [offener Termin]: erwartet Glied % vor heute, got % am %', v_old, v_rp, v_due; END IF;

  v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', v_due, 'amount', 50));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR abs((v_res->>'plan_amount')::numeric) <> 50 THEN
    RAISE EXCEPTION 'FAIL [buchen]: %', v_res; END IF;
  SELECT count(*) INTO v_n FROM finance.fn_recurring_open_occurrence(v_head, CURRENT_DATE) o WHERE o.due_date = v_due;
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL [danach]: der gebuchte Termin ist noch offen'; END IF;

  SELECT count(*) INTO v_n FROM finance.fn_recurring_open_occurrence(-1, CURRENT_DATE);
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL [unbekannt]: % Zeilen', v_n; END IF;
  -- mehrere offene Termine, davon einer vor dem Betragswechsel: ohne Tag nur die Auswahl, mit Tag genau dieser
  v_old := finance.fn_add_recurring_payment(v_acct, -50, '__openocc_two__', 2::smallint, 'week'::finance.schedule_unit, NULL, CURRENT_DATE - 20, CURRENT_DATE - 20, NULL, NULL, NULL);
  v_head := (finance.fn_split_recurring_payment(v_old, CURRENT_DATE - 10, -60, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;
  FOREACH v_d IN ARRAY ARRAY[NULL, '', (CURRENT_DATE - 7)::text, 'gestern oder so'] LOOP
    SELECT o.recurring_payment_id, o.due_date, o.candidates INTO v_rp, v_due, v_cand FROM finance.fn_recurring_open_occurrence(v_head, CURRENT_DATE, v_d) o;
    IF v_rp IS NOT NULL OR v_due IS NOT NULL OR v_cand IS DISTINCT FROM jsonb_build_array(
         jsonb_build_object('due_date', CURRENT_DATE - 20, 'amount', 50.00), jsonb_build_object('due_date', CURRENT_DATE - 6, 'amount', 60.00)) THEN
      RAISE EXCEPTION 'FAIL [mehrere, Tag %]: Glied %, Termin %, Auswahl %', v_d, v_rp, v_due, v_cand; END IF;
  END LOOP;
  SELECT o.recurring_payment_id, o.due_date INTO v_rp, v_due FROM finance.fn_recurring_open_occurrence(v_head, CURRENT_DATE, (CURRENT_DATE - 6)::text) o;
  IF v_rp IS DISTINCT FROM v_head OR v_due IS DISTINCT FROM CURRENT_DATE - 6 THEN RAISE EXCEPTION 'FAIL [genannter Tag]: % am %', v_rp, v_due; END IF;
  SELECT o.recurring_payment_id INTO v_rp FROM finance.fn_recurring_open_occurrence(v_head, CURRENT_DATE, '-20 days') o;
  IF v_rp IS DISTINCT FROM v_old THEN RAISE EXCEPTION 'FAIL [Tag vor dem Wechsel]: %', v_rp; END IF;
  -- der genannte ist schon gebucht: nie still auf den anderen
  v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_head, 'due_date', CURRENT_DATE - 6, 'amount', 62));
  SELECT o.due_date INTO v_due FROM finance.fn_recurring_open_occurrence(v_head, CURRENT_DATE, (CURRENT_DATE - 6)::text) o;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_due IS NOT NULL THEN RAISE EXCEPTION 'FAIL [genannter Tag gebucht]: % | %', v_res, v_due; END IF;
  SELECT o.due_date INTO v_due FROM finance.fn_recurring_open_occurrence(v_head, CURRENT_DATE) o;
  IF v_due IS DISTINCT FROM CURRENT_DATE - 20 THEN RAISE EXCEPTION 'FAIL [nur noch einer]: %', v_due; END IF;
  RAISE NOTICE 'PASS fn_recurring_open_occurrence: Termin des alten Glieds gefunden, gebucht, danach weg';
END $$;

ROLLBACK;
