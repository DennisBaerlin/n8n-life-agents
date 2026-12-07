-- tests/db/finance/test_prop_goal_end_transfer_vs_schedule.sql
-- Eigenschafts-Test: Eine Ziel-Rate fuehrt einen bestehenden Dauerauftrag in den Topf fort (replace_transfer=true ueber
-- fn_create_savings_goal bzw. fn_set_savings_goal -> fn_goal_end_transfer). Ueber alle Termine von vier Monaten vor
-- heute bis heute + 24 Monate gilt:
--   G0 jeder Fall nimmt den erwarteten Zweig (nie gueltig ohne Buchung -> geloescht, sonst endet der Kopf am Stichtag)
--   G1 kein Termin doppelt: Dauerauftrags-Kette und Ziel-Rate haben je Tag zusammen hoechstens ein offenes Vorkommen
--   G2 keiner verloren: die Vorschau (fn_upcoming_payments: Tag, Konto, Ziel-Konto, Betrag) ist vorher und nachher gleich,
--      auch die ueberfaelligen, noch nicht gebuchten Termine des Dauerauftrags
--   G3 Grenze: offene Termine der alten Kette liegen vor dem ersten Ziel-Termin, die der Ziel-Rate ab ihm
--   G4 ein zweiter Aufruf von fn_goal_end_transfer mit demselben Stichtag aendert nichts (Idempotenz)
-- Faelle: Dauerauftrag laeuft schon (Buchungen) / startet erst kuenftig; Kette mit einem Glied / mit Vorgaenger
-- (Split vergangen bzw. kuenftig); "Buchung in der Kette, erster Ziel-Termin = Start des Kopfs" (p_first <= valid_from).
-- Jeder Fall laeuft ueber beide Nutzerwege (anlegen, nachtraeglich Rate starten).
BEGIN;

DO $$
DECLARE
  v_t      DATE := current_date;
  v_m0     DATE := date_trunc('month', current_date)::date;
  v_from   DATE := (date_trunc('month', current_date) - interval '4 months')::date;
  v_until  DATE := (current_date + interval '24 months')::date;
  v_start  DATE := (date_trunc('month', current_date) - interval '3 months')::date + 14;   -- laufend: der 15. vor drei Monaten
  v_fut    DATE := (date_trunc('month', current_date) + interval '1 month')::date + 14;   -- kuenftig: der 15. naechsten Monat
  v_case   TEXT; v_path TEXT;
  v_src INT; v_pot INT; v_rp INT; v_head INT; v_goal INT; v_goal_rp INT;
  v_lin    INT[]; v_glin INT[];
  v_first  DATE;
  v_res    JSONB;
  v_before TEXT; v_after TEXT; v_txt TEXT;
  v_n INT := 0;
BEGIN
  FOREACH v_case IN ARRAY ARRAY['laeuft_ein_glied','zukunft_ein_glied','laeuft_split_vergangen',
                                'zukunft_split_kuenftig','gebucht_split_kuenftig'] LOOP
    FOREACH v_path IN ARRAY ARRAY['create','set'] LOOP
      BEGIN
        SELECT (finance.fn_create_account('{"name":"__prop_get_quelle__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_src;
        SELECT (finance.fn_create_account('{"name":"__prop_get_topf__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_pot;

        -- Dauerauftrag in den Topf, 100 am 15.
        v_res := finance.fn_create_recurring_transfer(jsonb_build_object('name','__prop_get_dauerauftrag__',
                   'from_account_id',v_src,'to_account_id',v_pot,'amount',100,'schedule_unit','month',
                   'schedule_day_of_month',15,
                   'first_payment_date',CASE WHEN v_case LIKE 'zukunft%' THEN v_fut ELSE v_start END));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [setup %] Dauerauftrag: %', v_case, v_res; END IF;
        v_rp := (v_res->>'recurring_payment_id')::int;

        -- laufend: die ersten zwei Termine gebucht, die spaeteren bleiben offen (ueberfaellig bzw. kommend)
        IF v_case NOT LIKE 'zukunft%' THEN
          FOR i IN 0..1 LOOP
            v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_rp,
                       'due_date',(v_start + make_interval(months => i))::date));
            IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [setup %] Buchung: %', v_case, v_res; END IF;
          END LOOP;
        END IF;

        -- Kette mit Vorgaenger: Betrag 200 ab Stichtag (Split ueber das Nutzer-Werkzeug)
        IF v_case IN ('laeuft_split_vergangen','zukunft_split_kuenftig','gebucht_split_kuenftig') THEN
          v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'amount',200,
                     'valid_from',CASE v_case
                                    WHEN 'laeuft_split_vergangen' THEN (v_m0 - interval '1 month')::date + 1        -- vergangen, nach der letzten Buchung
                                    WHEN 'zukunft_split_kuenftig' THEN (v_m0 + interval '3 months')::date + 14     -- ein Termin-Tag
                                    ELSE (v_m0 + interval '1 month')::date + 14 END));                            -- Termin-Tag = Start des Kopfs
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'split')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'FAIL [setup %] Split: %', v_case, v_res; END IF;
        END IF;
        v_head := finance.fn_recurring_lineage_head(v_rp);
        v_lin  := ARRAY(SELECT finance.fn_recurring_lineage(v_rp));

        -- Vorschau vorher
        SELECT string_agg(u.due_date || '/' || u.account_id || '/' || u.target_account_id || '/' || u.amount, ', ' ORDER BY u.due_date)
          INTO v_before FROM finance.fn_upcoming_payments(v_from, v_until) u WHERE u.recurring_payment_id = ANY (v_lin);
        IF v_before IS NULL THEN RAISE EXCEPTION 'FAIL [setup %] Dauerauftrag ohne offene Termine', v_case; END IF;

        -- echter Nutzerweg
        IF v_path = 'create' THEN
          v_res := finance.fn_create_savings_goal(jsonb_build_object('name','__prop_get_ziel__','target_amount',20000,
                     'reserve_account_id',v_pot,'replace_transfer','true'));
        ELSE
          PERFORM finance.fn_book_transaction(jsonb_build_object('account_id',v_pot,'amount',500,'direction','inflow',
                     'category','other','description','__prop_get_einlage__','transaction_date',v_t::text));
          v_res := finance.fn_create_savings_goal(jsonb_build_object('name','__prop_get_ziel__','target_amount',500,
                     'target_date',(v_t + interval '36 months')::date::text,'reserve_account_id',v_pot,'already_saved',500));
          IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'recurring_payment_id' IS NOT NULL THEN
            RAISE EXCEPTION 'FAIL [setup %/%] gedecktes Ziel: %', v_case, v_path, v_res; END IF;
          v_res := finance.fn_set_savings_goal(jsonb_build_object('goal_id',(v_res->>'goal_id')::int,'target_amount',20000,
                     'account_id',v_src,'replace_transfer','true'));
        END IF;
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'replaced_transfer_id')::int IS DISTINCT FROM v_head THEN
          RAISE EXCEPTION 'FAIL [% / %] Fortfuehren abgelehnt oder falscher Dauerauftrag: %', v_case, v_path, v_res - 'card_lines'; END IF;
        v_goal := (v_res->>'goal_id')::int;
        SELECT recurring_payment_id INTO v_goal_rp FROM finance.savings_goals WHERE id = v_goal;
        SELECT first_payment_date INTO v_first FROM finance.recurring_payments WHERE id = v_goal_rp;
        v_glin := ARRAY(SELECT finance.fn_recurring_lineage(v_goal_rp));

        -- G0 der Fall nimmt den erwarteten Zweig von fn_goal_end_transfer: nie gueltig + keine Buchung -> geloescht,
        --    sonst endet der Kopf am ersten Ziel-Termin (mit Buchung in der Kette auch als leeres Glied [Start, Start))
        IF (CASE WHEN v_case LIKE 'zukunft%' THEN EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id = v_head)
                 ELSE NOT EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id = v_head AND valid_to = v_first
                                     AND status = 'active'
                                     AND (v_case <> 'gebucht_split_kuenftig' OR valid_from = v_first)) END) THEN
          RAISE EXCEPTION 'FAIL [G0 % / %] Kopf % nicht wie erwartet beendet/geloescht: %', v_case, v_path, v_head,
            (SELECT row_to_json(r) FROM finance.recurring_payments r WHERE r.id = v_head); END IF;

        -- G1
        SELECT string_agg(x.due_date || ' x' || x.n, ', ') INTO v_txt FROM (
          SELECT o.due_date, count(*) AS n FROM finance.fn_recurring_due_open(v_from, v_until) o
           WHERE o.recurring_payment_id = ANY (v_lin || v_glin) GROUP BY o.due_date HAVING count(*) > 1) x;
        IF v_txt IS NOT NULL THEN
          RAISE EXCEPTION 'FAIL [G1 % / %] Termine doppelt offen: %', v_case, v_path, v_txt; END IF;

        -- G2
        SELECT string_agg(u.due_date || '/' || u.account_id || '/' || u.target_account_id || '/' || u.amount, ', ' ORDER BY u.due_date)
          INTO v_after FROM finance.fn_upcoming_payments(v_from, v_until) u WHERE u.recurring_payment_id = ANY (v_lin || v_glin);
        IF v_after IS DISTINCT FROM v_before THEN
          RAISE EXCEPTION 'FAIL [G2 % / %] Vorschau veraendert (Termin verloren oder verschoben): vorher % | nachher %',
            v_case, v_path, v_before, v_after; END IF;

        -- G3
        IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(v_from, v_until) o
                    WHERE o.recurring_payment_id = ANY (v_lin) AND o.due_date >= v_first)
           OR EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(v_from, v_until) o
                       WHERE o.recurring_payment_id = ANY (v_glin) AND o.due_date < v_first)
           OR NOT EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(v_from, v_until) o
                           WHERE o.recurring_payment_id = ANY (v_glin) AND o.due_date = v_first) THEN
          RAISE EXCEPTION 'FAIL [G3 % / %] Grenze am ersten Ziel-Termin % verletzt', v_case, v_path, v_first; END IF;

        -- G4
        PERFORM finance.fn_goal_end_transfer(v_head, v_first);
        SELECT string_agg(u.due_date || '/' || u.account_id || '/' || u.target_account_id || '/' || u.amount, ', ' ORDER BY u.due_date)
          INTO v_after FROM finance.fn_upcoming_payments(v_from, v_until) u WHERE u.recurring_payment_id = ANY (v_lin || v_glin);
        IF v_after IS DISTINCT FROM v_before THEN
          RAISE EXCEPTION 'FAIL [G4 % / %] zweiter Aufruf veraendert die Vorschau: %', v_case, v_path, v_after; END IF;

        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;
  IF v_n <> 10 THEN RAISE EXCEPTION 'FAIL [Faelle] nur % von 10 Faellen gelaufen', v_n; END IF;
  RAISE NOTICE 'PASS [G0-G4] prop goal end transfer vs schedule (% Faelle)', v_n;
END $$;

ROLLBACK;
