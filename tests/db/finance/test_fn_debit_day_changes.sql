-- tests/db/finance/test_fn_debit_day_changes.sql
-- finance.fn_debit_day_changes / fn_debit_day_evidence / fn_debit_day_open: zwei Abbuchungen am selben anderen Tag. Werte erfunden, Sollwerte von Hand.
--   Feste Tage liegen im Vorjahr, also immer in der Vergangenheit; die Altersgrenze (spending_price_max_age_days) prueft [0], danach steht sie auf 800 Tagen; der Weg ueber den Auszug im juengsten Jahr, dessen Mai vorbei ist.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'dd', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__ddc_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7611,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__ddc_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7612,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__ddc_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2012-01-01','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;

CREATE FUNCTION pg_temp.d(p_m int, p_d int) RETURNS date LANGUAGE sql AS $$ SELECT make_date(extract(year FROM CURRENT_DATE)::int - 1, p_m, p_d) $$;
CREATE FUNCTION pg_temp.acct(p_owner text DEFAULT NULL, p_bank text DEFAULT NULL) RETURNS int LANGUAGE sql AS $$
  SELECT (finance.fn_create_account(jsonb_strip_nulls(jsonb_build_object('name', '__ddc_' || gen_random_uuid() || '__', 'account_type', 'cash', 'currency', 'EUR',
           'owner_person_id', p_owner, 'bank', p_bank)))->>'account_id')::int $$;
CREATE FUNCTION pg_temp.rp(p_acct int, p_name text, p_first date, p_amt numeric DEFAULT -39.90, p_every int DEFAULT 1, p_unit text DEFAULT 'month') RETURNS int LANGUAGE sql AS $$
  SELECT finance.fn_add_recurring_payment(p_acct, p_amt, p_name, p_every::smallint, p_unit::finance.schedule_unit,
           CASE WHEN p_unit <> 'week' THEN extract(day FROM p_first)::smallint END, p_first, p_first, NULL, NULL, NULL) $$;
-- Termin p_due, laut Auszug abgebucht am p_on; p_chat = ohne Auszug gebucht
CREATE FUNCTION pg_temp.book(p_rp int, p_due date, p_on date, p_chat boolean DEFAULT FALSE) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_a int := (SELECT account_id FROM finance.recurring_payments WHERE id = p_rp); v_s int;
BEGIN
  IF NOT p_chat THEN
    INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (v_a, p_on, p_on, 0, 0, 'EUR', 1, 1, 0, 0)
    ON CONFLICT (account_id, period_end) DO UPDATE SET line_count = 1 RETURNING id INTO v_s;
  END IF;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, bank_statement_id)
  SELECT account_id, amount, p_on, 'other', id, p_due, v_s FROM finance.recurring_payments WHERE id = finance.fn_recurring_current(p_rp, p_due);
END $$;
-- Frage zu dieser Zahlung als "alt>neu erste letzte", NULL = keine
CREATE FUNCTION pg_temp.q(p_rp int) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(' ', (e->>'old_day') || '>' || (e->>'new_day'), to_char((e->>'first_on')::date, 'DD.MM.'), to_char((e->>'last_on')::date, 'DD.MM.')), ' | ')
    FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e WHERE (e->>'root_id')::int = p_rp $$;
CREATE FUNCTION pg_temp.age(p_days int) RETURNS void LANGUAGE sql AS $$ UPDATE core.config SET value = p_days::text WHERE category = 'finance' AND key = 'spending_price_max_age_days' $$;
CREATE FUNCTION pg_temp.is(p_got text, p_want text, p_case text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: % statt %', p_case, p_got, p_want; END IF; END $$;

DO $$
DECLARE a int; b int; g int; h int; n int; it jsonb; r record;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__ddc_o__', 'Olli Muster', 'owner'), ('__ddc_p__', 'Petra Muster', 'partner'), ('__ddc_k__', 'Kim Muster', 'child')
  ON CONFLICT (person_id) DO NOTHING;
  a := pg_temp.acct(p_bank => 'Musterbank');
  -- [0] Alter: der juengste Beleg (Termin 13.3.) liegt genau an der Grenze, einen Tag darueber, bei der Vorgabe von 60 Tagen laengst darueber.
  --     Eine schon gestellte Frage bleibt gueltig, kommt aber nicht noch einmal (wie price_up)
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(2, 13));
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[0 Vorgabe]');
  PERFORM pg_temp.age(CURRENT_DATE - pg_temp.d(3, 13));
  PERFORM pg_temp.is(pg_temp.q(g), '13>1 01.02. 01.03.', '[0 genau an der Grenze]');
  PERFORM pg_temp.age(CURRENT_DATE - pg_temp.d(3, 13) - 1);
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[0 ein Tag zu alt]');
  INSERT INTO finance.debit_day_notices (root_id, old_day, new_day, due_date, person_id, asked_at) VALUES (g, 13, 1, pg_temp.d(3, 13), '__ddc_o__', now() - interval '8 days') RETURNING id INTO n;
  IF NOT finance.fn_debit_day_open(n) THEN RAISE EXCEPTION 'FAIL [0 gestellte Frage verfaellt]'; END IF;
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[0 keine Nachfrage]');
  PERFORM pg_temp.age(800);
  PERFORM pg_temp.is(pg_temp.q(g), '13>1 01.02. 01.03.', '[0 Nachfrage]');
  RAISE NOTICE 'PASS [0] Alter';
  -- [1] Tage: geplant 13.; (Buchung 1, Buchung 2, Soll)
  FOR r IN SELECT * FROM (VALUES
      (pg_temp.d(2, 1),  pg_temp.d(3, 1),  '13>1 01.02. 01.03.',  'zweimal am 1.'),
      (pg_temp.d(2, 15), pg_temp.d(3, 15), NULL,                  '2 Tage daneben'),
      (pg_temp.d(2, 10), pg_temp.d(3, 10), NULL,                  '3 Tage daneben'),
      (pg_temp.d(2, 9),  pg_temp.d(3, 9),  '13>9 09.02. 09.03.',  '4 Tage daneben'),
      (pg_temp.d(2, 1),  pg_temp.d(3, 13), NULL,                  'nur einmal'),
      (pg_temp.d(2, 1),  pg_temp.d(3, 5),  NULL,                  'zwei verschiedene Tage'),
      (pg_temp.d(2, 28), pg_temp.d(3, 28), '13>28 28.02. 28.03.', 'zweimal am 28.'),
      (pg_temp.d(3, 1) - 1, pg_temp.d(3, 31), '13>-1 ' || to_char(pg_temp.d(3, 1) - 1, 'DD.MM.') || ' 31.03.', 'zweimal am Monatsletzten')) v(d1, d2, want, label) LOOP
    g := pg_temp.rp(a, 'Sportverein', pg_temp.d(2, 13));
    PERFORM pg_temp.book(g, pg_temp.d(2, 13), r.d1), pg_temp.book(g, pg_temp.d(3, 13), r.d2);
    PERFORM pg_temp.is(pg_temp.q(g), r.want, '[1 ' || r.label || ']');
  END LOOP;
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(4, 13));
  PERFORM pg_temp.book(g, pg_temp.d(4, 13), pg_temp.d(4, 30)), pg_temp.book(g, pg_temp.d(5, 13), pg_temp.d(5, 31));
  PERFORM pg_temp.is(pg_temp.q(g), '13>-1 30.04. 31.05.', '[1 30.4. und 31.5.]');
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(4, 13));
  PERFORM pg_temp.book(g, pg_temp.d(4, 13), pg_temp.d(4, 29)), pg_temp.book(g, pg_temp.d(5, 13), pg_temp.d(5, 29));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[1 zweimal am 29.]');
  -- nur der erste Termin gebucht
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(2, 13));
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[1 erst ein Termin]');
  -- die letzten zwei zaehlen, nicht irgendwelche zwei; ein im Chat gebuchter Termin sagt nichts ueber den Tag der Bank
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(2, 13));
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1)), pg_temp.book(g, pg_temp.d(4, 13), pg_temp.d(4, 13));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[1 wieder am 13.]');
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(2, 13));
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1), true);
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[1 ohne Auszug gebucht]');
  -- Buchung im Vormonat ihres Termins: 10 Tage vorher, aber ein anderer Monat
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(3, 10));
  PERFORM pg_temp.book(g, pg_temp.d(3, 10), pg_temp.d(3, 1) - 1), pg_temp.book(g, pg_temp.d(4, 10), pg_temp.d(3, 31));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[1 Vormonat]');
  RAISE NOTICE 'PASS [1] Tage';

  -- [2] Rhythmus und Art: Quartal ja; Jahr, Wochen, feste Monatstage, Einnahme, Uebertrag nein
  g := pg_temp.rp(a, 'Zeitung Beispiel', pg_temp.d(4, 13), p_every => 3);
  PERFORM pg_temp.book(g, pg_temp.d(4, 13), pg_temp.d(4, 1)), pg_temp.book(g, pg_temp.d(7, 13), pg_temp.d(7, 1));
  PERFORM pg_temp.is(pg_temp.q(g), '13>1 01.04. 01.07.', '[2 Quartal]');
  g := pg_temp.rp(a, 'Kegelclub', (pg_temp.d(3, 13) - interval '1 year')::date, p_unit => 'year');
  PERFORM pg_temp.book(g, (pg_temp.d(3, 13) - interval '1 year')::date, (pg_temp.d(3, 1) - interval '1 year')::date), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[2 Jahr]');
  g := pg_temp.rp(a, 'Wochenmarkt', pg_temp.d(2, 15), p_every => 4, p_unit => 'week');
  PERFORM pg_temp.book(g, pg_temp.d(2, 15), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(2, 15) + 28, pg_temp.d(3, 1));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[2 vier Wochen]');
  g := pg_temp.rp(a, 'Hausgeld', pg_temp.d(2, 13));
  UPDATE finance.recurring_payments SET schedule_days_of_month = '{13,27}', schedule_day_of_month = NULL WHERE id = g;
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[2 feste Monatstage]');
  g := pg_temp.rp(a, 'Musterwerk', pg_temp.d(2, 25), 2400);
  PERFORM pg_temp.book(g, pg_temp.d(2, 25), pg_temp.d(2, 20)), pg_temp.book(g, pg_temp.d(3, 25), pg_temp.d(3, 20));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[2 Gehalt]');
  b := pg_temp.acct();
  g := pg_temp.rp(a, 'Sparrate', pg_temp.d(2, 13));
  UPDATE finance.recurring_payments SET target_account_id = b WHERE id = g;
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1));
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[2 Uebertrag]');
  RAISE NOTICE 'PASS [2] Rhythmus und Art';

  -- [3] Kette: neuer Betrag dazwischen stoert nicht; der Plan steht schon auf einem anderen Tag -> keine Frage; beendet oder pausiert -> keine
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(2, 13));
  h := (finance.fn_split_recurring_payment(g, pg_temp.d(3, 1), -45, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1));
  PERFORM pg_temp.is(pg_temp.q(g), '13>1 01.02. 01.03.', '[3 neuer Betrag]');
  SELECT e INTO it FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e WHERE (e->>'root_id')::int = g;
  IF (it->>'head_id')::int IS DISTINCT FROM h OR (it->>'amount')::numeric IS DISTINCT FROM 45 OR it->>'currency' IS DISTINCT FROM 'EUR' OR it->>'name' IS DISTINCT FROM 'Sportverein'
     OR (it->>'due_date')::date IS DISTINCT FROM pg_temp.d(3, 13) OR it->'account' IS DISTINCT FROM finance.fn_card_account(a) OR it->'account'->>'detail' IS DISTINCT FROM 'Musterbank'
     OR it->>'account_label' IS DISTINCT FROM finance.fn_account_label_of(a) OR it->>'recipient_person_id' IS DISTINCT FROM '__ddc_o__' THEN RAISE EXCEPTION 'FAIL [3 Felder]: %', it; END IF;
  PERFORM finance.fn_split_recurring_payment(h, pg_temp.d(3, 14), NULL, NULL, NULL, 1::smallint, NULL, NULL, NULL);
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[3 Plan schon geaendert]');
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(2, 13));
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1));
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = g;
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[3 pausiert]');
  UPDATE finance.recurring_payments SET status = 'active', valid_to = CURRENT_DATE WHERE id = g;
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[3 beendet]');
  -- laeuft morgen aus: es kommt kein Termin mehr, ausser er faellt genau auf heute
  UPDATE finance.recurring_payments SET valid_to = CURRENT_DATE + 1 WHERE id = g;
  PERFORM pg_temp.is(pg_temp.q(g), CASE WHEN extract(day FROM CURRENT_DATE) = 13 THEN '13>1 01.02. 01.03.' END, '[3 kein Termin mehr]');
  RAISE NOTICE 'PASS [3] Kette';

  -- [4] Empfaenger: eigenes Konto -> die Person, Kinderkonto -> Owner
  g := pg_temp.rp(pg_temp.acct('__ddc_p__'), 'Hobby', pg_temp.d(2, 13));
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1));
  h := pg_temp.rp(pg_temp.acct('__ddc_k__'), 'Ballett', pg_temp.d(2, 13));
  PERFORM pg_temp.book(h, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(h, pg_temp.d(3, 13), pg_temp.d(3, 1));
  IF (SELECT jsonb_object_agg(e->>'name', e->>'recipient_person_id') FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e
       WHERE (e->>'root_id')::int IN (g, h)) IS DISTINCT FROM '{"Hobby": "__ddc_p__", "Ballett": "__ddc_o__"}'::jsonb THEN RAISE EXCEPTION 'FAIL [4 Empfaenger]'; END IF;
  RAISE NOTICE 'PASS [4] Empfaenger';

  -- [5] Merker: gefragt -> Ruhe, nach der Frist einmal wieder; Nein sperrt nur diesen Tag; Ja sperrt nur bis zu einem neuen Anlass
  g := pg_temp.rp(a, 'Sportverein', pg_temp.d(2, 13));
  PERFORM pg_temp.book(g, pg_temp.d(2, 13), pg_temp.d(2, 1)), pg_temp.book(g, pg_temp.d(3, 13), pg_temp.d(3, 1));
  INSERT INTO finance.debit_day_notices (root_id, old_day, new_day, due_date, person_id) VALUES (g, 13, 1, pg_temp.d(3, 13), '__ddc_o__') RETURNING id INTO n;
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[5 gefragt]');
  IF NOT finance.fn_debit_day_open(n) THEN RAISE EXCEPTION 'FAIL [5 offen]'; END IF;
  UPDATE finance.debit_day_notices SET asked_at = now() - interval '8 days' WHERE id = n;
  PERFORM pg_temp.is(pg_temp.q(g), '13>1 01.02. 01.03.', '[5 Nachfrage]');
  UPDATE finance.debit_day_notices SET ask_count = 2 WHERE id = n;
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[5 zweimal genuegt]');
  UPDATE finance.debit_day_notices SET ask_count = 1, status = 'taken', answered_at = now() WHERE id = n;
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[5 Ja, derselbe Anlass]');
  IF finance.fn_debit_day_open(n) THEN RAISE EXCEPTION 'FAIL [5 beantwortet, aber offen]'; END IF;
  PERFORM pg_temp.book(g, pg_temp.d(4, 13), pg_temp.d(4, 1));
  PERFORM pg_temp.is(pg_temp.q(g), '13>1 01.03. 01.04.', '[5 Ja, neuer Anlass]');
  UPDATE finance.debit_day_notices SET status = 'kept' WHERE id = n;
  PERFORM pg_temp.is(pg_temp.q(g), NULL, '[5 Nein, wieder am 1.]');
  PERFORM pg_temp.book(g, pg_temp.d(5, 13), pg_temp.d(5, 5)), pg_temp.book(g, pg_temp.d(6, 13), pg_temp.d(6, 5));
  PERFORM pg_temp.is(pg_temp.q(g), '13>5 05.05. 05.06.', '[5 Nein, dann am 5.]');
  -- die Belege zeigen auf einen anderen Tag: die alte Frage ist hinfaellig
  UPDATE finance.debit_day_notices SET status = 'asked', answered_at = NULL WHERE id = n;
  IF finance.fn_debit_day_open(n) THEN RAISE EXCEPTION 'FAIL [5 anderer Tag, aber offen]'; END IF;
  RAISE NOTICE 'PASS [5] Merker';
END $$;

-- [6] der Weg ueber Vorschau und Buchung des Auszugs, zwei Auszuege oder einer: genau eine Frage, nichts fehlt, kein Alltag
CREATE FUNCTION pg_temp.day(p_m int, p_d int) RETURNS date LANGUAGE sql AS $$ SELECT make_date(extract(year FROM CURRENT_DATE - 152)::int, p_m, p_d) $$;
CREATE FUNCTION pg_temp.run(p_acct int, p_from date, p_end date, p_open numeric, p_days date[]) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_stmt jsonb; v_prep jsonb; v_app jsonb;
BEGIN
  v_stmt := jsonb_build_object('account_name', (SELECT name FROM finance.accounts WHERE id = p_acct), 'currency', 'EUR', 'period_start', p_from, 'period_end', p_end,
    'opening_balance', p_open, 'closing_balance', p_open - 39.90 * cardinality(p_days),
    'lines', (SELECT jsonb_agg(jsonb_build_object('date', d, 'amount', -39.90, 'counterparty', 'Turnverein')) FROM unnest(p_days) d));
  v_prep := finance.fn_statement_prepare(v_stmt);
  v_app := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
  IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [6 Auszug nicht buchbar]: % / %', v_app, v_prep; END IF;
  RETURN (v_prep->>'unmatched_out')::numeric || ' ' || (v_prep->>'missing');
END $$;
DO $$
DECLARE a int; g int; k int;
BEGIN
  FOR k IN 1..2 LOOP
    a := (finance.fn_create_account(jsonb_build_object('name', '__ddc_' || gen_random_uuid() || '__', 'account_type', 'cash', 'currency', 'EUR',
           'opening_balance', 500, 'opening_balance_date', pg_temp.day(1, 31)::text))->>'account_id')::int;
    g := pg_temp.rp(a, 'Beitrag Turnverein', pg_temp.day(2, 13));
    IF k = 1 THEN
      PERFORM pg_temp.is(pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(3, 31), 500, ARRAY[pg_temp.day(2, 1), pg_temp.day(3, 1)]), '0 []', '[6 ein Auszug]');
    ELSE
      PERFORM pg_temp.is(pg_temp.run(a, pg_temp.day(2, 1), pg_temp.day(3, 1) - 1, 500, ARRAY[pg_temp.day(2, 1)]), '0 []', '[6 Februar]');
      PERFORM pg_temp.is(pg_temp.q(g), NULL, '[6 erst einmal]');
      PERFORM pg_temp.is(pg_temp.run(a, pg_temp.day(3, 1), pg_temp.day(3, 31), 460.10, ARRAY[pg_temp.day(3, 1)]), '0 []', '[6 Maerz]');
    END IF;
    PERFORM pg_temp.is(pg_temp.q(g), '13>1 01.02. 01.03.', '[6 Frage]');
  END LOOP;
  RAISE NOTICE 'PASS [6] ueber den Auszug';
END $$;
ROLLBACK;
