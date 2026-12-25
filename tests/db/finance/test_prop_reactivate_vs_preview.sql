-- tests/db/finance/test_prop_reactivate_vs_preview.sql
-- Eigenschafts-Test: einen Vertrag beenden oder pausieren und wieder aktivieren, gegen die Vorschau.
--   A1 nach dem Beenden/Pausieren zeigt die Vorschau keinen Termin und die Monatsrechnung keine Zeile mehr
--   A2 nach dem Reaktivieren zeigt die Vorschau wieder Termine, die Monatsrechnung den Beitrag, und die Vertrags-Sicht
--      nennt denselben Betrag; ein schon gebuchter Termin wird nicht erneut faellig
--   A4 freistehende Zahlung mit geplanter Aenderung, pausiert oder beendet, laeuft ab einem Tag wieder: ab dort zeigt die Vorschau
--      genau das Raster mit dem je Termin geltenden Betrag, vor dem Start ist nichts nachzufordern
--   A5 dasselbe mit neuem Tag: Vorschau = Faelligkeit = Karte, je Monat hoechstens eine Rate, aus der Pause nichts offen; die Karte
--      nennt die uebersprungenen Termine, auch ohne gespeicherten Pausenbeginn (dann zaehlt alles nach dem letzten erledigten Termin)
--   A6 Vorsorge und Versicherung mit geplanter Aenderung (fn_resume_owned_chain): nach dem Pausieren zeigt die Vorschau dieselben
--      Termine und Betraege wie davor, nach dem Beenden dieselben Termine zum Betrag, der beim Beenden galt; first_due = erster
--      Termin der Vorschau; ein zweiter Aufruf aendert nichts
-- Vertragsarten: Vorsorge (schliessen mit Historie -> aktiv; pausieren -> aktiv), Sparplan (schliessen mit Historie -> aktiv).
BEGIN;

DO $$
DECLARE
  v_t DATE := current_date;
  v_res JSONB; v_giro INT; v_depot INT; v_pen INT; v_rp INT; v_head INT; v_how TEXT; v_n INT := 0; v_cnt INT; v_booked DATE;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__prop_rvp_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_giro;
  SELECT (finance.fn_create_account(jsonb_build_object('name','__prop_rvp_depot__','account_type','stocks_depot','currency','EUR',
            'settlement_id',v_giro))->>'account_id')::int INTO v_depot;
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id',v_giro,'amount',9000,'direction','inflow','transaction_date',v_t - 90));

  -- Vorsorge
  FOREACH v_how IN ARRAY ARRAY['close', 'pause'] LOOP
    BEGIN
      v_res := finance.fn_create_pension(jsonb_build_object('name','__prop_rvp_pen__','pension_type','private','contribution_amount',80,
        'debit_account_id',v_giro,'first_payment_date',v_t - 40));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A setup pension: %', v_res; END IF;
      v_pen := (v_res->>'pension_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
      v_booked := v_t - 40;
      v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_rp,'due_date',v_booked));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A setup book: %', v_res; END IF;
      INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) SELECT o.recurring_payment_id, (o.due_date)::date
        FROM finance.fn_recurring_due_open(v_t - 1) o WHERE o.recurring_payment_id = v_rp ON CONFLICT DO NOTHING;
      IF v_how = 'close' THEN
        v_res := finance.fn_close_pension(jsonb_build_object('pension_name','__prop_rvp_pen__'));
      ELSE
        v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'status','paused'));
      END IF;
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A [%]: %', v_how, v_res; END IF;
      -- A1
      IF EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 400) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp)))
         OR EXISTS (SELECT 1 FROM finance.monthly_cashflow_overview m WHERE m.id IN (SELECT finance.fn_recurring_lineage(v_rp))) THEN
        RAISE EXCEPTION 'FAIL A1 Vorsorge [%]: nach dem Beenden noch Termine oder eine Zeile in der Monatsrechnung', v_how; END IF;
      v_res := finance.fn_set_pension(jsonb_build_object('pension_id',v_pen,'status','active'));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A2 Vorsorge [%]: Reaktivieren abgelehnt %', v_how, v_res; END IF;
      -- A2
      v_head := (SELECT recurring_payment_id FROM finance.pension WHERE id = v_pen);
      SELECT count(*) INTO v_cnt FROM finance.fn_upcoming_payments(v_t, v_t + 100) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head));
      IF v_cnt < 2 THEN
        RAISE EXCEPTION 'FAIL A2 Vorsorge [%]: reaktiviert (ok), aber nur % Termine in den naechsten 100 Tagen', v_how, v_cnt; END IF;
      IF (SELECT -sum(m.monthly_equivalent) FROM finance.monthly_cashflow_overview m WHERE m.id IN (SELECT finance.fn_recurring_lineage(v_head))) IS DISTINCT FROM 80
         OR (SELECT contribution_amount FROM finance.pension_overview WHERE id = v_pen) IS DISTINCT FROM 80
         OR (v_res->>'recurring_payment_id')::int IS DISTINCT FROM v_head THEN
        RAISE EXCEPTION 'FAIL A2 Vorsorge [%]: Monatsrechnung %, Sicht %, Rueckgabe rp % (Kopf %)', v_how,
          (SELECT -sum(m.monthly_equivalent) FROM finance.monthly_cashflow_overview m WHERE m.id IN (SELECT finance.fn_recurring_lineage(v_head))),
          (SELECT contribution_amount FROM finance.pension_overview WHERE id = v_pen), v_res->>'recurring_payment_id', v_head; END IF;
      IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(v_t - 400, v_t + 400) o
                  WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head)) AND o.due_date <= v_booked) THEN
        RAISE EXCEPTION 'FAIL A2 Vorsorge [%]: gebuchter Termin wieder offen', v_how; END IF;
      v_n := v_n + 1;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;

  -- Sparplan: schliessen (mit einer uebersprungenen Ausfuehrung als Historie bleibt nur Soft-Close bei Buchung; hier Skip + Pause/Aktiv)
  BEGIN
    v_res := finance.fn_create_savings_plan(jsonb_build_object('name','__prop_rvp_plan__','depot_name','__prop_rvp_depot__',
      'isin','IE00B3RBWM25','symbol','VWCE','security_name','Testfonds Welt','amount',150,'schedule_interval',1,'schedule_unit','month','first_payment_date',v_t - 40));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A setup plan: %', v_res; END IF;
    v_rp := (v_res->>'recurring_payment_id')::int;
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) SELECT o.recurring_payment_id, (o.due_date)::date
      FROM finance.fn_recurring_due_open(v_t - 1) o WHERE o.recurring_payment_id = v_rp ON CONFLICT DO NOTHING;
    v_res := finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__prop_rvp_plan__','status','paused'));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A plan pause: %', v_res; END IF;
    IF EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 400) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp)))
       OR EXISTS (SELECT 1 FROM finance.monthly_cashflow_overview m WHERE m.id IN (SELECT finance.fn_recurring_lineage(v_rp))) THEN
      RAISE EXCEPTION 'FAIL A1 Sparplan: pausiert, aber noch Termine oder eine Zeile in der Monatsrechnung'; END IF;
    v_res := finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__prop_rvp_plan__','status','active'));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A2 Sparplan: %', v_res; END IF;
    v_head := (SELECT recurring_payment_id FROM finance.savings_plans WHERE name = '__prop_rvp_plan__');
    IF (SELECT count(*) FROM finance.fn_upcoming_payments(v_t, v_t + 100) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head))) < 2
       OR (SELECT -sum(m.monthly_equivalent) FROM finance.monthly_cashflow_overview m WHERE m.id IN (SELECT finance.fn_recurring_lineage(v_head))) IS DISTINCT FROM 150
       OR (SELECT monthly_amount FROM finance.savings_plan_overview WHERE name = '__prop_rvp_plan__') IS DISTINCT FROM 150 THEN
      RAISE EXCEPTION 'FAIL A2 Sparplan: nach dem Fortsetzen stimmen Vorschau, Monatsrechnung oder Uebersicht nicht'; END IF;
    v_n := v_n + 1;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;

  -- A3: Sparplan mit Buchungs-Historie schliessen und wieder aktivieren, ohne und mit geplanter Betrags-Aenderung.
  --     Mit geplanter Aenderung ist der Kopf der Kette ein leeres Glied in der Zukunft; "beendet" gilt fuer die ganze Kette.
  DECLARE v_planned BOOLEAN;
  BEGIN
    FOREACH v_planned IN ARRAY ARRAY[false, true] LOOP
      BEGIN
        v_res := finance.fn_create_savings_plan(jsonb_build_object('name','__prop_rvp_plan3__','depot_name','__prop_rvp_depot__',
          'isin','IE00B4L5Y983','symbol','IUSQ','security_name','Testfonds Zwei','amount',150,'schedule_interval',1,'schedule_unit','month','first_payment_date',v_t - 40));
        v_rp := (v_res->>'recurring_payment_id')::int;
        v_res := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name','__prop_rvp_plan3__','shares',1.5,'price_per_share',100));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A3 setup book: %', v_res; END IF;
        INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) SELECT o.recurring_payment_id, (o.due_date)::date
          FROM finance.fn_recurring_due_open(v_t - 1) o WHERE o.recurring_payment_id = v_rp ON CONFLICT DO NOTHING;
        IF v_planned THEN
          v_res := finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__prop_rvp_plan3__','new_amount',200,'valid_from',v_t + 100));
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A3 setup planned change: %', v_res; END IF;
        END IF;
        v_res := finance.fn_close_savings_plan(jsonb_build_object('savings_plan_name','__prop_rvp_plan3__'));
        IF (v_res->>'action') IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'FAIL A3 setup close: %', v_res; END IF;
        IF EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 400) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))) THEN
          RAISE EXCEPTION 'FAIL A1 Sparplan geschlossen [geplante Aenderung=%]: noch Termine in der Vorschau', v_planned; END IF;
        v_res := finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__prop_rvp_plan3__','status','active'));
        v_head := (SELECT recurring_payment_id FROM finance.savings_plans WHERE name = '__prop_rvp_plan3__');
        SELECT count(*) INTO v_cnt FROM finance.fn_upcoming_payments(v_t, v_t + 100) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_cnt < 2
           -- auch nach dem Stichtag der gekuendigten Aenderung der Betrag, der beim Schliessen galt
           OR EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 200) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head)) AND u.amount <> -150)
           OR (SELECT monthly_amount FROM finance.savings_plan_overview WHERE name = '__prop_rvp_plan3__') IS DISTINCT FROM 150
           OR NOT EXISTS (SELECT 1 FROM finance.monthly_cashflow_overview m WHERE m.id IN (SELECT finance.fn_recurring_lineage(v_head)))
           OR (SELECT next_execution FROM finance.savings_plan_overview WHERE name = '__prop_rvp_plan3__') IS DISTINCT FROM
              (SELECT min(u.due_date) FROM finance.fn_upcoming_payments(v_t, v_t + 100) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head))) THEN
          RAISE EXCEPTION 'FAIL A2 Sparplan [geplante Aenderung=%]: reaktiviert ok=%, % Termine in 100 Tagen, Uebersicht naechste %, Glieder %', v_planned, v_res->>'ok', v_cnt,
            (SELECT next_execution FROM finance.savings_plan_overview WHERE name = '__prop_rvp_plan3__'),
            (SELECT string_agg(amount || ' ' || status || ' [' || valid_from || '..' || coalesce(valid_to::text, '-') || ')', ' | ' ORDER BY valid_from, id)
               FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))); END IF;
        IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(v_t - 400, v_t + 400) o
                    WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_head)) AND o.due_date < v_t) THEN
          RAISE EXCEPTION 'FAIL A2 Sparplan [geplante Aenderung=%]: erledigter Termin wieder offen', v_planned; END IF;
        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END;

  RAISE NOTICE 'PASS prop reactivate vs preview [% Faelle, A1-A3]', v_n;
END $$;

DO $$
DECLARE
  v_m DATE := date_trunc('month', core.fn_today())::date; v_chg DATE; v_first DATE; v_start DATE; v_until DATE; v_end DATE := core.fn_today() - 1;
  v_acc INT; v_a INT; v_b INT; v_dom SMALLINT; v_how TEXT; v_r JSONB; v_is TEXT; v_soll TEXT; v_n INT := 0;
BEGIN
  v_chg := (v_m + interval '3 months')::date; v_until := (v_m + interval '7 months')::date;
  v_acc := (finance.fn_create_account('{"name":"__prop_rvp_frei__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOREACH v_dom IN ARRAY ARRAY[1, 5, 28, -1]::smallint[] LOOP
    FOREACH v_how IN ARRAY ARRAY['paused', 'ended'] LOOP
      FOREACH v_start IN ARRAY ARRAY[core.fn_today(), v_m + 40, v_chg - 1, v_chg, v_chg + 10] LOOP
        BEGIN
          v_first := finance.fn_schedule_first_from((v_m - interval '4 months')::date, 1, 'month', v_dom, NULL, (v_m - interval '3 months')::date);
          v_a := finance.fn_add_recurring_payment(v_acc, -50, '__prop_rvp_frei__', 1::smallint, 'month', v_dom, v_first, v_first, NULL, NULL, NULL);
          v_b := (finance.fn_split_recurring_payment(v_a, v_chg, -55, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;
          IF v_how = 'paused' THEN
            UPDATE finance.recurring_payments SET status = 'paused' WHERE id IN (v_a, v_b);
            UPDATE finance.recurring_payments SET paused_since = v_first WHERE id IN (v_a, v_b);
            v_r := CASE WHEN v_start = core.fn_today() THEN finance.fn_resume_recurring_chain(v_b, v_start) || '{"ok":true}'
                        ELSE finance.fn_resume_recurring_from(v_b, v_start) END;
          ELSE
            PERFORM finance.fn_set_recurring_chain_end(v_b, v_end);
            v_r := finance.fn_restart_recurring_chain(v_b, v_start);
          END IF;
          IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A4 [% Tag % ab %]: %', v_how, v_dom, v_start, v_r; END IF;
          SELECT string_agg(u.due_date || '=' || abs(u.amount)::int, ' ' ORDER BY u.due_date) INTO v_is FROM finance.fn_upcoming_payments(core.fn_today(), v_until) u
           WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_a));
          -- beendet vor der Aenderung: liegt ihr Stichtag nach dem Start, entfaellt sie; sonst gilt ihr Betrag
          SELECT string_agg(d || '=' || CASE WHEN v_how = 'paused' THEN CASE WHEN d < v_chg THEN 50 ELSE 55 END
                                             WHEN v_chg > v_start THEN 50 ELSE 55 END, ' ' ORDER BY d) INTO v_soll
            FROM finance.fn_schedule_occurrences(v_first, 1, 'month', v_dom, NULL, v_start, v_until) d;
          IF v_is IS DISTINCT FROM v_soll THEN RAISE EXCEPTION 'FAIL A4 [% Tag % ab %]: Vorschau % statt %', v_how, v_dom, v_start, v_is, v_soll; END IF;
          IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(CASE v_how WHEN 'paused' THEN v_first ELSE v_end END, v_start - 1) o
                      WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_a))) THEN
            RAISE EXCEPTION 'FAIL A4 [% Tag % ab %]: Termin vor dem Start offen', v_how, v_dom, v_start; END IF;
          v_n := v_n + 1;
          RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
        EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
        END;
      END LOOP;
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PASS prop reactivate vs preview [A4: % Faelle]', v_n;
END $$;

DO $$
DECLARE
  v_m DATE := date_trunc('month', core.fn_today())::date; v_until DATE; v_since DATE; v_start DATE; v_pause DATE; v_ab DATE; v_counted DATE;
  v_acc INT; v_rp INT; v_alt SMALLINT; v_neu SMALLINT; v_b INT; v_r JSONB; v_skip JSONB; v_note JSONB; v_is TEXT; v_soll TEXT; v_n INT := 0; v_what TEXT;
BEGIN
  v_until := (v_m + interval '6 months')::date - 1; v_since := (v_m - interval '4 months')::date;
  v_acc := (finance.fn_create_account('{"name":"__prop_rvp_tag__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOR v_alt, v_neu, v_start, v_pause, v_b IN
      SELECT a, n, s, p, b FROM unnest(ARRAY[1, 5, 12, 20, 28, -1]::smallint[]) a, unnest(ARRAY[1, 5, 12, 20, 28, -1]::smallint[]) n,
             unnest(ARRAY[core.fn_today(), v_m + 40, v_m + 75]) s, unnest(ARRAY[(v_m - interval '2 months')::date, core.fn_today(), NULL]) p, unnest(ARRAY[NULL, 60, 70]) b
       WHERE a <> n LOOP
    BEGIN
      v_what := format('Tag %s -> %s ab %s, pausiert seit %s, Betrag %s', v_alt, v_neu, v_start, v_pause, v_b);
      v_ab := COALESCE(v_pause, (v_m - interval '2 months')::date);
      v_rp := finance.fn_add_recurring_payment(v_acc, -50, '__prop_rvp_tag__', 1::smallint, 'month', v_alt, v_since, v_since, NULL, NULL, NULL);
      UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_rp;
      UPDATE finance.recurring_payments SET paused_since = v_pause WHERE id = v_rp;
      IF v_pause IS NULL THEN
        INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
          SELECT v_rp, d FROM finance.fn_schedule_occurrences(v_since, 1, 'month', v_alt, NULL, v_since, v_ab - 1) d;
      END IF;
      IF v_b = 70 THEN   -- der Helfer allein
        v_r := finance.fn_resume_recurring_terms(v_rp, v_start, -v_b, v_neu, NULL);
        v_r := v_r || jsonb_build_object('first_due', finance.fn_recurring_next_open((v_r->>'recurring_payment_id')::int, v_start));
      ELSE
        v_r := finance.fn_set_recurring_payment(jsonb_strip_nulls(jsonb_build_object('recurring_payment_id', v_rp, 'status', 'active', 'valid_from', v_start,
                 'schedule_day_of_month', v_neu, 'amount', v_b)));
      END IF;
      IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL A5 [%]: %', v_what, v_r; END IF;
      -- Soll: alle neuen Tage ab dem Start, ausser im Monat eines alten Termins, der schon vor der Pause faellig war
      SELECT max(d) INTO v_counted FROM finance.fn_schedule_occurrences(v_since, 1, 'month', v_alt, NULL, v_since, v_ab - 1) d;
      SELECT string_agg(d || '=' || COALESCE(v_b, 50), ' ' ORDER BY d) INTO v_soll FROM finance.fn_schedule_occurrences(v_since, 1, 'month', v_neu, NULL, v_start, v_until) d
       WHERE date_trunc('month', d) > date_trunc('month', v_counted);
      SELECT string_agg(u.due_date || '=' || abs(u.amount)::int, ' ' ORDER BY u.due_date) INTO v_is FROM finance.fn_upcoming_payments(core.fn_today(), v_until) u
       WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
      IF v_is IS DISTINCT FROM v_soll THEN RAISE EXCEPTION 'FAIL A5 [%]: Vorschau % statt %', v_what, v_is, v_soll; END IF;
      IF (v_r->>'first_due')::date IS DISTINCT FROM split_part(v_soll, '=', 1)::date THEN RAISE EXCEPTION 'FAIL A5 [%]: Karte % statt %', v_what, v_r->>'first_due', v_soll; END IF;
      -- offen vor dem Start: hoechstens, was schon vor der Pause offen war
      IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(v_ab, v_start - 1) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))) THEN
        RAISE EXCEPTION 'FAIL A5 [%]: Termin aus der Pause offen', v_what; END IF;
      -- Karte: beim Fortsetzen ab heute genau die alten Termine der Pause
      SELECT COALESCE(jsonb_agg(d ORDER BY d), '[]') INTO v_skip FROM finance.fn_schedule_occurrences(v_since, 1, 'month', v_alt, NULL, v_ab, core.fn_today() - 1) d
       WHERE v_start = core.fn_today();
      IF v_b = 70 THEN v_note := COALESCE(v_r->'skipped', '[]');
      ELSE SELECT COALESCE(jsonb_agg(x->'value' ORDER BY i), '[]') INTO v_note FROM jsonb_array_elements(v_r->'card_lines') c,
                  jsonb_array_elements(c->'params'->'dates'->'value') WITH ORDINALITY y(x, i) WHERE c->>'value' = 'finance.note.recurring_skipped';
      END IF;
      IF v_note <> v_skip THEN RAISE EXCEPTION 'FAIL A5 [%]: uebersprungen % statt %', v_what, v_note, v_skip; END IF;
      IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(v_since, v_until) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))
                  GROUP BY date_trunc('month', o.due_date) HAVING count(*) > 1) THEN RAISE EXCEPTION 'FAIL A5 [%]: zwei Raten in einem Monat', v_what; END IF;
      v_n := v_n + 1;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;
  RAISE NOTICE 'PASS prop reactivate vs preview [A5: % Faelle]', v_n;
END $$;

DO $$
DECLARE
  v_m DATE := date_trunc('month', core.fn_today())::date; v_until DATE; v_acc INT; v_id INT; v_rp INT; v_art TEXT; v_how TEXT; v_chg DATE;
  v_vor TEXT; v_soll TEXT; v_is TEXT; v_r JSONB; v_n INT := 0;
BEGIN
  v_until := (v_m + interval '9 months')::date;
  v_acc := (finance.fn_create_account('{"name":"__prop_rvp_a6__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  FOREACH v_art IN ARRAY ARRAY['pension', 'insurance'] LOOP
    FOREACH v_how IN ARRAY ARRAY['paused', 'ended'] LOOP
      FOREACH v_chg IN ARRAY ARRAY[(v_m + interval '2 months')::date, (v_m + interval '5 months')::date] LOOP
        BEGIN
          v_rp := finance.fn_add_recurring_payment(v_acc, -50, '__prop_rvp_a6__', 1::smallint, 'month', NULL, (v_m - interval '1 month')::date,
                    (v_m - interval '1 month')::date, NULL, NULL, NULL);
          INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
            SELECT o.recurring_payment_id, o.due_date FROM finance.fn_recurring_due_open(v_m - 40, core.fn_today()) o WHERE o.recurring_payment_id = v_rp;
          IF v_art = 'pension' THEN
            INSERT INTO finance.pension (name, pension_type, recurring_payment_id) VALUES ('__prop_rvp_a6__', 'private', v_rp) RETURNING id INTO v_id;
          ELSE
            INSERT INTO finance.insurances (name, insurance_type, valid_from, recurring_payment_id) VALUES ('__prop_rvp_a6__', 'other', v_m, v_rp) RETURNING id INTO v_id;
          END IF;
          PERFORM finance.fn_split_recurring_payment(v_rp, v_chg, -55, NULL, NULL, NULL, NULL, NULL, NULL);
          SELECT string_agg(u.due_date || '=' || abs(u.amount)::int, ' ' ORDER BY u.due_date), string_agg(u.due_date || '=50', ' ' ORDER BY u.due_date)
            INTO v_vor, v_soll FROM finance.fn_upcoming_payments(core.fn_today(), v_until) u
           WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
          IF v_vor NOT LIKE '%=50%=55%' THEN RAISE EXCEPTION 'FAIL A6 Setup [% % %]: %', v_art, v_how, v_chg, v_vor; END IF;
          IF v_how = 'paused' THEN
            UPDATE finance.recurring_payments SET status = 'paused' WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp));
            v_soll := v_vor;
          ELSE
            PERFORM finance.fn_end_recurring_chain(finance.fn_recurring_lineage_head(v_rp), core.fn_today());
          END IF;
          IF v_art = 'pension' THEN
            UPDATE finance.pension SET status = 'paused' WHERE id = v_id;
            v_r := finance.fn_set_pension(jsonb_build_object('pension_id', v_id, 'status', 'active'));
          ELSE
            UPDATE finance.insurances SET status = 'cancelled' WHERE id = v_id;
            v_r := finance.fn_set_insurance(jsonb_build_object('insurance_id', v_id, 'status', 'active'));
          END IF;
          SELECT string_agg(u.due_date || '=' || abs(u.amount)::int, ' ' ORDER BY u.due_date) INTO v_is FROM finance.fn_upcoming_payments(core.fn_today(), v_until) u
           WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
          IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_is IS DISTINCT FROM v_soll OR v_is NOT LIKE (v_r->>'first_due') || '=%' THEN
            RAISE EXCEPTION 'FAIL A6 [% % %]: Vorschau % statt % (%)', v_art, v_how, v_chg, v_is, v_soll, v_r; END IF;
          -- laeuft der Vertrag schon, aendert ein weiterer Aufruf nichts
          v_r := finance.fn_resume_owned_chain(v_rp, true);
          SELECT string_agg(u.due_date || '=' || abs(u.amount)::int, ' ' ORDER BY u.due_date) INTO v_is FROM finance.fn_upcoming_payments(core.fn_today(), v_until) u
           WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
          IF (v_r->>'resumed')::boolean IS DISTINCT FROM false OR v_is IS DISTINCT FROM v_soll THEN
            RAISE EXCEPTION 'FAIL A6 zweiter Aufruf [% % %]: Vorschau % statt % (%)', v_art, v_how, v_chg, v_is, v_soll, v_r; END IF;
          v_n := v_n + 1;
          RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
        EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
        END;
      END LOOP;
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PASS prop reactivate vs preview [A6: % Faelle]', v_n;
END $$;

ROLLBACK;
