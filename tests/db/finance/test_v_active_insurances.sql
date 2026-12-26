-- tests/db/finance/test_v_active_insurances.sql
-- finance.active_insurances: eine laufende Police gehoert in die View, auch wenn ihr gespeicherter
-- Beginn in der Zukunft liegt. Ohne genannten Vertragsbeginn faellt valid_from auf die erste Abbuchung zurueck, und das ist
-- beim Erfassen meist die naechste Abbuchung; die Police fehlte dann in allen Lesern (Onboarding: "fehlen noch"). Werte erfunden.
--   (1) erste Abbuchung in der Zukunft -> sichtbar, Beitrag + Konto gefuellt (Kopf der Kette, noch kein gueltiges Glied)
--   (2) Dubletten-Hinweis beim Anlegen sieht diese Police (gleiche Gesellschaft, gleicher Jahresbeitrag)
--   (3) Beginn in der Vergangenheit -> sichtbar
--   (4) Status nicht aktiv -> nicht sichtbar
--   (5) Vertrag beendet (Kopf valid_to erreicht) -> nicht sichtbar; Ende in der Zukunft -> sichtbar
BEGIN;
DO $$
DECLARE
  v_acct INT; v_res JSONB; v_id INT; v_past INT; v_off INT; v_ended INT; v_rp INT; r RECORD;
  v_next DATE := current_date + 40;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__vai_acct__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;

  -- (1)
  v_res := finance.fn_create_insurance(jsonb_build_object('name', '__vai kommend__', 'insurance_company', '__vai AG__',
             'premium_amount', '120', 'schedule_unit', 'year', 'debit_account_id', v_acct, 'first_payment_date', v_next::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [1 anlegen]: %', v_res; END IF;
  v_id := (v_res->>'insurance_id')::int;
  SELECT * INTO r FROM finance.active_insurances WHERE id = v_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'FAIL [1 kommende Police fehlt in der View]'; END IF;
  IF r.annual_premium IS DISTINCT FROM 120.00 OR r.premium_amount IS DISTINCT FROM 120.00
     OR r.account_name IS DISTINCT FROM '__vai_acct__' OR r.valid_from IS DISTINCT FROM v_next THEN
    RAISE EXCEPTION 'FAIL [1 Werte]: %', row_to_json(r); END IF;
  RAISE NOTICE 'PASS [1 erste Abbuchung in der Zukunft -> sichtbar, Beitrag und Konto gefuellt]';

  -- (2)
  v_res := finance.fn_create_insurance(jsonb_build_object('name', '__vai aehnlich__', 'insurance_company', '__vai AG__',
             'premium_amount', '120', 'schedule_unit', 'year', 'debit_account_id', v_acct, 'first_payment_date', v_next::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(COALESCE(v_res->'card_lines', '[]'::jsonb)) = 0 THEN
    RAISE EXCEPTION 'FAIL [2 Dubletten-Hinweis]: %', v_res; END IF;
  RAISE NOTICE 'PASS [2 Dubletten-Hinweis sieht die kommende Police]';

  -- (3)
  v_res := finance.fn_create_insurance(jsonb_build_object('name', '__vai laeuft__', 'insurance_company', '__vai2 AG__',
             'premium_amount', '60', 'schedule_unit', 'year', 'debit_account_id', v_acct,
             'first_payment_date', v_next::text, 'valid_from', (current_date - 400)::text));
  v_past := (v_res->>'insurance_id')::int;
  IF NOT EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = v_past) THEN RAISE EXCEPTION 'FAIL [3 laufende Police]: %', v_res; END IF;
  RAISE NOTICE 'PASS [3 Beginn in der Vergangenheit -> sichtbar]';

  -- (4)
  v_res := finance.fn_create_insurance(jsonb_build_object('name', '__vai gekuendigt__', 'insurance_company', '__vai3 AG__',
             'premium_amount', '70', 'schedule_unit', 'year', 'debit_account_id', v_acct, 'first_payment_date', v_next::text));
  v_off := (v_res->>'insurance_id')::int;
  UPDATE finance.insurances SET status = 'cancelled' WHERE id = v_off;
  IF EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = v_off) THEN RAISE EXCEPTION 'FAIL [4 gekuendigt sichtbar]'; END IF;
  RAISE NOTICE 'PASS [4 Status nicht aktiv -> nicht sichtbar]';

  -- (5)
  v_res := finance.fn_create_insurance(jsonb_build_object('name', '__vai beendet__', 'insurance_company', '__vai4 AG__',
             'premium_amount', '80', 'schedule_unit', 'year', 'debit_account_id', v_acct,
             'first_payment_date', (current_date - 100)::text, 'valid_from', (current_date - 400)::text));
  v_ended := (v_res->>'insurance_id')::int;
  SELECT recurring_payment_id INTO v_rp FROM finance.insurances WHERE id = v_ended;
  UPDATE finance.recurring_payments SET valid_to = current_date + 30 WHERE id = v_rp;
  IF NOT EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = v_ended) THEN RAISE EXCEPTION 'FAIL [5 Ende in der Zukunft]'; END IF;
  UPDATE finance.recurring_payments SET valid_to = current_date WHERE id = v_rp;
  IF EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = v_ended) THEN RAISE EXCEPTION 'FAIL [5 beendet sichtbar]'; END IF;
  RAISE NOTICE 'PASS [5 Vertragsende erreicht -> nicht sichtbar, Ende in der Zukunft -> sichtbar]';
END $$;

-- Gekuendigt zu einem kuenftigen Ende: der Schutz gilt noch und der Beitrag laeuft -> in der Liste und im Nachlass-Register
-- bis zum letzten Tag, danach nicht; ohne Ende (sofort gekuendigt) nie
DO $$
DECLARE v_a INT; i INT; k TEXT; T DATE := core.fn_today(); v_want BOOLEAN; r JSONB;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__vaik_acct__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOREACH k IN ARRAY ARRAY['kuenftig', 'heute', 'gestern', 'sofort', 'planung', 'aktiv'] LOOP
    i := (finance.fn_create_insurance(jsonb_build_object('name', '__vaik_' || k, 'premium_amount', '20', 'schedule_unit', 'month', 'valid_from', T - 200, 'first_payment_date', T - 100,
            'debit_account_id', v_a))->>'insurance_id')::int;
    IF k = 'planung' THEN r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'premium_amount', 30, 'effective_from', T + 200)); END IF;
    IF k <> 'aktiv' THEN
      r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'cancelled')
             || CASE k WHEN 'kuenftig' THEN jsonb_build_object('valid_to', T + 40) WHEN 'planung' THEN jsonb_build_object('valid_to', T + 40)
                       WHEN 'heute' THEN jsonb_build_object('valid_to', T) WHEN 'gestern' THEN jsonb_build_object('valid_to', T - 1) ELSE '{}'::jsonb END);
      IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [gekuendigt %]: %', k, r; END IF;
    END IF;
    v_want := k IN ('kuenftig', 'heute', 'planung', 'aktiv');
    IF EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i) IS DISTINCT FROM v_want
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_insurance_register()) e WHERE (e->>'id')::int = i) IS DISTINCT FROM v_want THEN
      RAISE EXCEPTION 'FAIL active_insurances [gekuendigt %]: Liste %, Register %', k, EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i),
        EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_insurance_register()) e WHERE (e->>'id')::int = i); END IF;
    IF k = 'kuenftig' AND NOT EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i AND last_valid_day = T + 40 AND premium_amount = 20) THEN
      RAISE EXCEPTION 'FAIL active_insurances [Ende steht dabei]'; END IF;
  END LOOP;
  RAISE NOTICE 'PASS active_insurances [gekuendigt, Schutz laeuft noch]';

  -- gekuendigt, bevor die erste Abbuchung kam: die Kette ist leer [x,x) mit x in der Zukunft, es gab nie einen Schutz -> nirgends;
  -- auch nicht nach einem zweiten Kuendigen oder mit einer geplanten Aenderung. Ohne Kuendigung bleibt sie sichtbar.
  FOREACH k IN ARRAY ARRAY['sofort', 'zweimal', 'planung', 'aktiv'] LOOP
    i := (finance.fn_create_insurance(jsonb_build_object('name', '__vaiz_' || k, 'premium_amount', '20', 'schedule_unit', 'month', 'first_payment_date', T + 40,
            'debit_account_id', v_a))->>'insurance_id')::int;
    IF k = 'planung' THEN
      r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'premium_amount', 30, 'effective_from', T + 200));
      IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [vor Beginn, Planung]: %', r; END IF;
    END IF;
    FOR n IN 1 .. CASE k WHEN 'aktiv' THEN 0 WHEN 'zweimal' THEN 2 ELSE 1 END LOOP
      r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'cancelled'));
      IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [vor Beginn %]: %', k, r; END IF;
    END LOOP;
    IF EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i) IS DISTINCT FROM (k = 'aktiv')
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_insurance_register()) e WHERE (e->>'id')::int = i) IS DISTINCT FROM (k = 'aktiv') THEN
      RAISE EXCEPTION 'FAIL active_insurances [vor der ersten Abbuchung gekuendigt, %]: Liste %, Register %', k, EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i),
        EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_insurance_register()) e WHERE (e->>'id')::int = i); END IF;
  END LOOP;
  RAISE NOTICE 'PASS active_insurances [vor der ersten Abbuchung gekuendigt]';
END $$;

-- Laufende Police, deren naechste Abbuchung erst im neuen Monat kommt (dieser Monat ist bezahlt, gekuendigt und mit neuem Tag wieder aktiv):
-- ein Ende davor laesst den Schutz bis dahin stehen, ohne dass noch etwas faellig wird. Der Monats-Cashflow zaehlt sie wie jede andere
-- zu einem kuenftigen Ende gekuendigte Police, sofort gekuendigt nicht. Wieder aktiv: die naechste Abbuchung kommt wie vorher, nicht frueher.
DO $$
DECLARE v_a INT; i INT; v_rp INT; k TEXT; T DATE := core.fn_today(); r JSONB; v_next DATE; v_last DATE := (date_trunc('month', T) + interval '1 month')::date - 1; v_dom INT := CASE WHEN extract(day FROM T) = 28 THEN 27 ELSE 28 END;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__vain_acct__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOREACH k IN ARRAY ARRAY['gekuendigt', 'nur Ende', 'zweimal verkuerzt', 'sofort'] LOOP
    i := (finance.fn_create_insurance(jsonb_build_object('name', '__vain_' || k, 'premium_amount', '20', 'schedule_unit', 'month', 'valid_from', T - 200, 'first_payment_date', T,
            'debit_account_id', v_a))->>'insurance_id')::int;
    SELECT recurring_payment_id INTO v_rp FROM finance.insurances WHERE id = i;
    r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', T, 'transaction_date', T));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [Abbuchung gebucht]: %', r; END IF;
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'cancelled'));
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'active', 'schedule_day_of_month', v_dom));
    v_next := (r->>'first_due')::date;
    IF v_next IS NULL OR v_next <= v_last OR (SELECT valid_from FROM finance.recurring_payments WHERE id = (r->>'recurring_payment_id')::int) <= T THEN RAISE EXCEPTION 'SETUP FAIL [naechste Abbuchung im neuen Monat]: %', r; END IF;
    IF k = 'zweimal verkuerzt' THEN   -- das erste Ende liegt nach dem Neustart, aber vor seinem ersten Termin
      r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'cancelled', 'valid_to', v_last + 3));
      IF NOT EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i AND last_valid_day = v_last + 3) THEN RAISE EXCEPTION 'SETUP FAIL [erstes Ende]: %', r; END IF;
    END IF;
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i) || CASE k WHEN 'nur Ende' THEN '{}'::jsonb ELSE '{"status":"cancelled"}'::jsonb END
           || CASE k WHEN 'sofort' THEN jsonb_build_object('valid_to', T - 1) ELSE jsonb_build_object('valid_to', v_last) END);
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [%]: %', k, r; END IF;
    v_rp := (r->>'recurring_payment_id')::int;
    IF EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i AND last_valid_day = v_last AND premium_amount = 20) IS DISTINCT FROM (k <> 'sofort')
       OR EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i) IS DISTINCT FROM (k <> 'sofort')
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_insurance_register()) e WHERE (e->>'id')::int = i) IS DISTINCT FROM (k <> 'sofort') THEN
      RAISE EXCEPTION 'FAIL active_insurances [Ende vor der naechsten Abbuchung, %]: %', k, (SELECT row_to_json(v) FROM finance.active_insurances v WHERE v.id = i); END IF;
    IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(T - 40, T + 90) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))) THEN
      RAISE EXCEPTION 'FAIL active_insurances [%: nach dem Ende noch faellig]', k; END IF;
    IF (SELECT count(*) FROM finance.recurring_cashflow_classified c WHERE c.name = 'Versicherung __vain_' || k) <> (CASE k WHEN 'sofort' THEN 0 ELSE 1 END) THEN
      RAISE EXCEPTION 'FAIL active_insurances [%: Monats-Cashflow]', k; END IF;
    CONTINUE WHEN k NOT IN ('gekuendigt', 'zweimal verkuerzt');
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'cancelled'));   -- nochmal, ohne Datum: das genannte Ende bleibt
    IF NOT EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i AND last_valid_day = v_last) THEN RAISE EXCEPTION 'FAIL active_insurances [nochmal gekuendigt]: %', r; END IF;
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'active'));
    IF (r->>'first_due')::date IS DISTINCT FROM v_next
       OR (SELECT min(o.due_date) FROM finance.fn_recurring_due_open(T - 40, T + 90) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage((r->>'recurring_payment_id')::int))) IS DISTINCT FROM v_next THEN
      RAISE EXCEPTION 'FAIL active_insurances [wieder aktiv, erwartet %]: %', v_next, r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS active_insurances [Ende vor der naechsten Abbuchung]';
END $$;

-- Ende vor der ersten Abbuchung. Beginn nicht genannt (dann steht dort die erste Abbuchung): der Schutz laeuft ab heute bis zum genannten Tag.
-- Ein genannter Beginn bleibt, ein Ende davor ist abgelehnt; so auch auf dem Weg ueber die Karte (Probelauf, dann derselbe Aufruf mit
-- effective). Nichts wird vorher faellig, und wieder aktiv kommt die erste Abbuchung am alten Tag.
DO $$
DECLARE v_a INT; i INT; k TEXT; T DATE := core.fn_today(); r JSONB; p JSONB; v_ok BOOLEAN;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__vaib_acct__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOREACH k IN ARRAY ARRAY['gekuendigt', 'nur Ende', 'ueber die Karte', 'ohne Datum', 'gestern', 'genannt', 'genannt ueber die Karte'] LOOP
    p := jsonb_build_object('name', '__vaib_' || k, 'premium_amount', '20', 'schedule_unit', 'month', 'first_payment_date', T + 40, 'debit_account_id', v_a,
           'valid_from', CASE WHEN k LIKE 'genannt%' THEN (T + 40)::text ELSE '' END);
    IF k LIKE '%Karte' THEN p := p || (core.fn_dry_run('finance.fn_create_insurance(jsonb)'::regprocedure, p)->'effective'); END IF;
    i := (finance.fn_create_insurance(p)->>'insurance_id')::int;
    v_ok := k NOT LIKE 'genannt%' AND k <> 'gestern';
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i) || CASE k WHEN 'nur Ende' THEN '{}'::jsonb ELSE '{"status":"cancelled"}'::jsonb END
           || CASE k WHEN 'ohne Datum' THEN '{}'::jsonb WHEN 'gestern' THEN jsonb_build_object('valid_to', T - 1) ELSE jsonb_build_object('valid_to', T + 20) END);
    IF (r->>'ok')::boolean IS DISTINCT FROM v_ok OR (NOT v_ok AND r->>'reason' NOT LIKE '%must not be before the policy start%') THEN
      RAISE EXCEPTION 'FAIL active_insurances [Ende vor der ersten Abbuchung, %]: %', k, r; END IF;
    IF NOT v_ok THEN
      IF NOT EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i AND valid_from = T + 40 AND valid_to IS NULL) THEN
        RAISE EXCEPTION 'FAIL active_insurances [%: abgelehnt, aber geaendert]', k; END IF;
      CONTINUE;
    END IF;
    IF EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i AND valid_from = T AND last_valid_day = T + 20 AND premium_amount = 20) IS DISTINCT FROM (k <> 'ohne Datum')
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_insurance_register()) e WHERE (e->>'id')::int = i) IS DISTINCT FROM (k <> 'ohne Datum') THEN
      RAISE EXCEPTION 'FAIL active_insurances [% sichtbar bis zum Ende]: %', k, (SELECT row_to_json(v) FROM finance.active_insurances v WHERE v.id = i); END IF;
    IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(T - 40, T + 90) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage((r->>'recurring_payment_id')::int))) THEN
      RAISE EXCEPTION 'FAIL active_insurances [%: gekuendigt, aber noch faellig]', k; END IF;
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'active', 'valid_to', CASE k WHEN 'nur Ende' THEN (T + 90)::text END));
    IF (SELECT min(o.due_date) FROM finance.fn_recurring_due_open(T - 40, T + 90) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage((r->>'recurring_payment_id')::int))) IS DISTINCT FROM T + 40 THEN
      RAISE EXCEPTION 'FAIL active_insurances [%: wieder aktiv]: %', k, r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS active_insurances [Ende vor der ersten Abbuchung]';
END $$;

-- Erst ohne Datum gekuendigt (die Beitraege sind leer, die Police ist weg), dann doch ein Ende vor der ersten Abbuchung genannt: es gilt, die
-- Police steht bis dahin wieder in Liste und Notfall-Register. Mit geplanter Beitragsaenderung ebenso, und mit einem leeren Glied von heute, das
-- schon reicht. Ein genannter Beginn und eine Police von vor dem Merker lehnen ab, statt ok ohne Wirkung zu melden; ein Ende nach dem Beginn gilt.
DO $$
DECLARE v_a INT; i INT; k TEXT; T DATE := core.fn_today(); r JSONB; v_end DATE; v_ok BOOLEAN; v_ids INT[]; v_due DATE;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__vaie_acct__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOREACH k IN ARRAY ARRAY['Ende', 'nur Ende', 'Planung', 'heute bezahlt', 'genannt', 'alt', 'genannt spaeter', 'alt spaeter'] LOOP
    v_due := T + CASE k WHEN 'heute bezahlt' THEN 0 ELSE 40 END; v_end := T + CASE WHEN k LIKE '% spaeter' THEN 60 ELSE 20 END;
    i := (finance.fn_create_insurance(jsonb_build_object('name', '__vaie_' || k, 'premium_amount', '20', 'schedule_unit', 'month', 'schedule_interval', 3, 'first_payment_date', v_due,
            'debit_account_id', v_a, 'valid_from', CASE WHEN k LIKE 'genannt%' THEN v_due::text ELSE '' END))->>'insurance_id')::int;
    IF k LIKE 'alt%' THEN UPDATE finance.insurances SET valid_from_defaulted = false WHERE id = i; END IF;
    IF k = 'Planung' THEN r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'premium_amount', 30, 'effective_from', T + 200));
    ELSIF k = 'heute bezahlt' THEN   -- [heute, heute), danach ein Neustart erst im neuen Monat, wieder gekuendigt: beide leer
      r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', (SELECT recurring_payment_id FROM finance.insurances WHERE id = i), 'due_date', T, 'transaction_date', T));
      r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'cancelled'));
      r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'active', 'schedule_day_of_month', CASE WHEN extract(day FROM T) = 28 THEN 27 ELSE 28 END));
      v_due := (r->>'first_due')::date;
    END IF;
    IF (r->>'ok')::boolean IS DISTINCT FROM true AND k IN ('Planung', 'heute bezahlt') THEN RAISE EXCEPTION 'SETUP FAIL [%]: %', k, r; END IF;
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'cancelled'));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i) THEN RAISE EXCEPTION 'SETUP FAIL [% ohne Datum]: %', k, r; END IF;
    v_ok := k NOT IN ('genannt', 'alt');
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'valid_to', v_end) || CASE k WHEN 'nur Ende' THEN '{}'::jsonb ELSE '{"status":"cancelled"}'::jsonb END);
    IF (r->>'ok')::boolean IS DISTINCT FROM v_ok
       OR EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i AND last_valid_day = v_end AND premium_amount = 20) IS DISTINCT FROM v_ok
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_insurance_register()) e WHERE (e->>'id')::int = i) IS DISTINCT FROM v_ok THEN
      RAISE EXCEPTION 'FAIL active_insurances [erst ohne Datum, dann mit, %]: %, Liste %', k, r, (SELECT row_to_json(v) FROM finance.active_insurances v WHERE v.id = i); END IF;
    v_ids := ARRAY(SELECT finance.fn_recurring_lineage((SELECT recurring_payment_id FROM finance.insurances WHERE id = i)));
    IF EXISTS (SELECT 1 FROM finance.recurring_payments a JOIN finance.recurring_payments b ON a.id < b.id AND daterange(a.valid_from, a.valid_to) && daterange(b.valid_from, b.valid_to)
                WHERE a.id = ANY (v_ids) AND b.id = ANY (v_ids)) THEN RAISE EXCEPTION 'FAIL active_insurances [%: Glieder ueberlappen]', k; END IF;
    CONTINUE WHEN k LIKE '% spaeter';
    IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(T - 40, T + 90) o WHERE o.recurring_payment_id = ANY (v_ids)) THEN RAISE EXCEPTION 'FAIL active_insurances [%: gekuendigt, aber faellig]', k; END IF;
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'active'));
    v_ids := ARRAY(SELECT finance.fn_recurring_lineage((SELECT recurring_payment_id FROM finance.insurances WHERE id = i)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR NOT EXISTS (SELECT 1 FROM finance.active_insurances WHERE id = i AND valid_to IS NULL)
       OR (SELECT min(o.due_date) FROM finance.fn_recurring_due_open(T - 40, T + 400) o WHERE o.recurring_payment_id = ANY (v_ids)) IS DISTINCT FROM v_due THEN
      RAISE EXCEPTION 'FAIL active_insurances [%: wieder aktiv, erwartet %]: %', k, v_due, r; END IF;
    IF k = 'Planung' AND (r->'later_planned' IS NULL OR NOT EXISTS (SELECT 1 FROM finance.recurring_payments q WHERE q.id = ANY (v_ids) AND q.amount = -30 AND q.valid_from >= T + 200 AND q.valid_to IS NULL)) THEN
      RAISE EXCEPTION 'FAIL active_insurances [Planung kommt wie geplant]: %', r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS active_insurances [erst ohne Datum, dann mit]';
END $$;

-- Abbuchung am 29., 30. oder 31. ohne festen Tag (er steckt im Datum der ersten): im Voraus bezahlt, gekuendigt, wieder aktiv, zu einem Tag
-- vor der naechsten gekuendigt und wieder aktiv. Auch wenn die naechste in einen kurzen Monat faellt, kommt danach wieder der alte Tag, und
-- die bezahlte wird nicht noch einmal faellig. Eine Beitragsaenderung ohne Datum gilt ab der naechsten offenen.
DO $$
DECLARE v_a INT; i INT; v_rp INT; x RECORD; T DATE := core.fn_today(); r JSONB; v_paid DATE; v_want DATE[]; v_got DATE[]; n INT;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__vaid_acct__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOR x IN SELECT * FROM (VALUES (1, 'month', '01-31'), (1, 'month', '01-30'), (1, 'month', '01-29'), (1, 'month', '03-31'), (3, 'month', '11-30'), (3, 'month', '11-29'), (3, 'month', '01-31'), (1, 'year', '02-29')) c(every, unit, day), (VALUES (2), (3)) m(rounds) LOOP
    v_paid := (SELECT min(d) FROM (SELECT d::date FROM generate_series(T::timestamp, T + interval '9 years', interval '1 day') d) s(d) WHERE to_char(d, 'MM-DD') = x.day);
    v_want := ARRAY(SELECT (v_paid + g * x.every * ('1 ' || x.unit)::interval)::date FROM generate_series(1, 5) g);
    i := (finance.fn_create_insurance(jsonb_build_object('name', format('__vaid_%s_%s_%s_%s', x.every, x.unit, x.day, x.rounds), 'premium_amount', '20', 'schedule_unit', x.unit, 'schedule_interval', x.every,
            'valid_from', T - 200, 'first_payment_date', v_paid, 'debit_account_id', v_a))->>'insurance_id')::int;
    SELECT recurring_payment_id INTO v_rp FROM finance.insurances WHERE id = i;
    r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', v_paid, 'transaction_date', T));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [im Voraus bezahlt]: %', r; END IF;
    FOR n IN 1 .. x.rounds LOOP
      r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'cancelled') || CASE n WHEN 2 THEN jsonb_build_object('valid_to', v_paid) ELSE '{}'::jsonb END);
      IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [% kuendigen %]: %', x, n, r; END IF;
      r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'status', 'active'));
      v_rp := (r->>'recurring_payment_id')::int;
      v_got := ARRAY(SELECT o.due_date FROM finance.fn_recurring_due_open(T - 40, v_want[5]) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp)) ORDER BY 1);
      IF v_got IS DISTINCT FROM v_want OR (r->>'first_due')::date IS DISTINCT FROM v_want[1] THEN
        RAISE EXCEPTION 'FAIL active_insurances [Abbuchungstag nach % Mal kuendigen, %]: % statt %, %', n, x, v_got, v_want, r; END IF;
    END LOOP;
    r := finance.fn_set_insurance(jsonb_build_object('insurance_id', i, 'premium_amount', 25));
    v_got := ARRAY(SELECT o.due_date FROM finance.fn_recurring_due_open(T - 40, v_want[5]) o JOIN finance.recurring_payments q ON q.id = o.recurring_payment_id AND q.amount = -25
                    WHERE q.id IN (SELECT finance.fn_recurring_lineage((r->>'recurring_payment_id')::int)) ORDER BY 1);
    IF v_got IS DISTINCT FROM v_want THEN RAISE EXCEPTION 'FAIL active_insurances [Beitrag danach, %]: % statt %, %', x, v_got, v_want, r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS active_insurances [Abbuchungstag bleibt]';
END $$;

ROLLBACK;
