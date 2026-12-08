-- tests/db/finance/test_prop_chain_close_vs_preview.sql
-- Eigenschafts-Test: Schliessen einer Raten-Kette (fn_close_insurance, fn_close_savings_goal, fn_end_recurring_chain)
-- gegen Vorschau, Monatsrechnung, offene Termine und Reserve-Sicht.
--   C1-C4 Versicherung mit geplanter Beitragsaenderung (zwei Glieder) schliessen: kein Termin ab heute in der Vorschau,
--         keine Zeile in der Monatsrechnung, kein offener Termin mehr (auch nicht der vor heute), Buchung bleibt; fremde Dauerauftraege und eine fremde Versicherung bleiben in Vorschau, offenen Terminen und Monatsrechnung gleich
--   S1-S4 Sparziel, das einen Dauerauftrag in den Topf fortfuehrt (Zubringer), als erfuellt schliessen, einmal mit
--         Reserve 0 und einmal mit force: keine Ziel-Rate und kein Zubringer-Termin mehr; der freie Saldo und das
--         Ziel-Geld (fn_account_funding.reserved) des Topfs aendern sich genau um den Anteil des Ziels, der Monatsfluss um
--         die Rate; das fremde Ziel auf demselben Topf behaelt Anteil und Reserve-Konten
--   E1-E3 fn_end_recurring_chain direkt (Stichtag heute wie bei allen Aufrufern): gebuchte Termine bleiben genau, ab dem
--         Ende ist kein Termin faellig und keiner in der Vorschau, jedes Glied endet bei GREATEST(Start, Ende), ein
--         spaeteres Ende verlaengert die beendete Kette nicht. Offene Termine VOR dem Ende verschwinden ebenfalls
--         (status paused blendet die ganze Zeile aus fn_recurring_due_open aus); das prueft C3, hier nicht.
BEGIN;

DO $$
DECLARE
  v_t DATE := current_date;
  v_res JSONB; v_giro INT; v_ins INT; v_rp INT;
  v_fremd_up TEXT; v_fremd_open TEXT; v_fremd_cf TEXT; v_past_open TEXT; v_txt TEXT;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__prop_pcc_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_giro;
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id',v_giro,'amount',5000,'direction','inflow','transaction_date',v_t - 90));

  -- fremde Vertraege: ein Dauerauftrag und eine zweite Versicherung
  v_res := finance.fn_create_recurring_payment(jsonb_build_object('name','__prop_pcc_fremd__','account_id',v_giro,
    'direction','expense','amount',30,'schedule_unit','month','first_payment_date',(v_t + 5)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL C setup fremd: %', v_res; END IF;
  v_res := finance.fn_create_insurance(jsonb_build_object('name','__prop_pcc_ins_fremd__','premium_amount',15,
    'schedule_unit','month','first_payment_date',(v_t - 40)::text,'debit_account_id',v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL C setup ins fremd: %', v_res; END IF;

  -- Versicherung: ein gebuchter Beitrag (Soft-Close), ein offener vor heute, Beitragsaenderung in 30 Tagen -> zwei Glieder
  v_res := finance.fn_create_insurance(jsonb_build_object('name','__prop_pcc_ins__','premium_amount',20,
    'schedule_unit','month','first_payment_date',(v_t - 40)::text,'debit_account_id',v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL C setup ins: %', v_res; END IF;
  v_ins := (v_res->>'insurance_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
  v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_rp,'due_date',v_t - 40));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL C setup book: %', v_res; END IF;
  v_res := finance.fn_set_insurance(jsonb_build_object('insurance_id',v_ins,'premium_amount',25,'effective_from',(v_t + 30)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (SELECT count(*) FROM finance.fn_recurring_lineage(v_rp)) <> 2 THEN
    RAISE EXCEPTION 'FAIL C setup Aenderung: % (Glieder %)', v_res, (SELECT count(*) FROM finance.fn_recurring_lineage(v_rp)); END IF;
  IF NOT EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 400) u
                  WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp)) AND u.amount = -25) THEN
    RAISE EXCEPTION 'FAIL C setup: geplanter Beitrag 25 nicht in der Vorschau'; END IF;

  SELECT string_agg(u.recurring_payment_id || '@' || u.due_date || '=' || u.amount, ',' ORDER BY u.recurring_payment_id, u.due_date) INTO v_fremd_up
    FROM finance.fn_upcoming_payments(v_t, v_t + 400) u WHERE u.recurring_payment_id NOT IN (SELECT finance.fn_recurring_lineage(v_rp));
  SELECT string_agg(o.recurring_payment_id || '@' || o.due_date, ',' ORDER BY o.recurring_payment_id, o.due_date) INTO v_fremd_open
    FROM finance.fn_recurring_due_open(v_t - 400, v_t + 400) o WHERE o.recurring_payment_id NOT IN (SELECT finance.fn_recurring_lineage(v_rp));
  SELECT string_agg(m.id || '=' || m.monthly_equivalent || '/' || m.cashflow_class, ',' ORDER BY m.id) INTO v_fremd_cf
    FROM finance.monthly_cashflow_overview m WHERE m.id NOT IN (SELECT finance.fn_recurring_lineage(v_rp));
  SELECT string_agg(o.recurring_payment_id || '@' || o.due_date, ',' ORDER BY o.due_date) INTO v_past_open
    FROM finance.fn_recurring_due_open(v_t - 400, v_t + 400) o
   WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp)) AND o.due_date < v_t;
  IF v_past_open IS NULL OR v_fremd_up IS NULL OR v_fremd_cf IS NULL THEN
    RAISE EXCEPTION 'FAIL C setup: Vorher-Stand unvollstaendig (offen vor heute %, fremd %, Monatsrechnung %)', v_past_open, v_fremd_up, v_fremd_cf; END IF;

  v_res := finance.fn_close_insurance(jsonb_build_object('insurance_name','__prop_pcc_ins__'));
  IF v_res->>'action' IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'FAIL C close: %', v_res; END IF;

  -- C1 Vorschau
  SELECT string_agg(u.due_date || '=' || u.amount, ',' ORDER BY u.due_date) INTO v_txt FROM finance.fn_upcoming_payments(v_t, v_t + 400) u
   WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
  IF v_txt IS NOT NULL THEN RAISE EXCEPTION 'FAIL [C1] gekuendigte Versicherung noch in der Vorschau: %', v_txt; END IF;
  -- C2 Monatsrechnung
  IF EXISTS (SELECT 1 FROM finance.monthly_cashflow_overview m WHERE m.id IN (SELECT finance.fn_recurring_lineage(v_rp))) THEN
    RAISE EXCEPTION 'FAIL [C2] gekuendigte Versicherung noch in der Monatsrechnung'; END IF;
  -- C3 offene Termine: keiner mehr, auch nicht der offene vor heute (Vertrag im Kopf von fn_close_insurance: die
  --    pausierte Kette taucht nicht mehr in due_open auf); der gebuchte Beitrag bleibt Historie
  SELECT string_agg(o.due_date::text, ',' ORDER BY o.due_date) INTO v_txt FROM finance.fn_recurring_due_open(v_t - 400, v_t + 400) o
   WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
  IF v_txt IS NOT NULL THEN RAISE EXCEPTION 'FAIL [C3] nach der Kuendigung noch faellig: % (vorher offen vor heute: %)', v_txt, v_past_open; END IF;
  IF (SELECT count(*) FROM finance.transactions t WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))) <> 1 THEN
    RAISE EXCEPTION 'FAIL [C3] gebuchter Beitrag nicht mehr als Historie da'; END IF;
  -- C4 fremde Vertraege unveraendert
  SELECT string_agg(u.recurring_payment_id || '@' || u.due_date || '=' || u.amount, ',' ORDER BY u.recurring_payment_id, u.due_date) INTO v_txt
    FROM finance.fn_upcoming_payments(v_t, v_t + 400) u WHERE u.recurring_payment_id NOT IN (SELECT finance.fn_recurring_lineage(v_rp));
  IF v_txt IS DISTINCT FROM v_fremd_up THEN RAISE EXCEPTION 'FAIL [C4] fremde Vorschau veraendert: vorher %, nachher %', v_fremd_up, v_txt; END IF;
  SELECT string_agg(o.recurring_payment_id || '@' || o.due_date, ',' ORDER BY o.recurring_payment_id, o.due_date) INTO v_txt
    FROM finance.fn_recurring_due_open(v_t - 400, v_t + 400) o WHERE o.recurring_payment_id NOT IN (SELECT finance.fn_recurring_lineage(v_rp));
  IF v_txt IS DISTINCT FROM v_fremd_open THEN RAISE EXCEPTION 'FAIL [C4] fremde offene Termine veraendert: vorher %, nachher %', v_fremd_open, v_txt; END IF;
  SELECT string_agg(m.id || '=' || m.monthly_equivalent || '/' || m.cashflow_class, ',' ORDER BY m.id) INTO v_txt
    FROM finance.monthly_cashflow_overview m WHERE m.id NOT IN (SELECT finance.fn_recurring_lineage(v_rp));
  IF v_txt IS DISTINCT FROM v_fremd_cf THEN RAISE EXCEPTION 'FAIL [C4] fremde Monatsrechnung veraendert: vorher %, nachher %', v_fremd_cf, v_txt; END IF;

  RAISE NOTICE 'PASS [C1-C4] Versicherung mit Beitrags-Kette geschlossen: Vorschau, offene Termine und Monatsrechnung leer, Fremdes unveraendert';
END $$;

DO $$
DECLARE
  v_t DATE := current_date;
  v_res JSONB; v_giro INT; v_pot INT; v_other INT; v_feed INT; v_goal INT; v_goal_rp INT; v_rate NUMERIC; v_case TEXT; v_n INT := 0;
  v_share NUMERIC; v_free_pot NUMERIC; v_free_giro NUMERIC; v_fund_pot JSONB; v_fund_giro JSONB; v_f JSONB;
  v_other_share TEXT; v_other_acc TEXT; v_txt TEXT; o RECORD; v_due NUMERIC;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__prop_pcc_sgiro__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_giro;
  SELECT (finance.fn_create_account('{"name":"__prop_pcc_topf__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_pot;
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id',v_giro,'amount',5000,'direction','inflow','transaction_date',v_t - 90));
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id',v_pot,'amount',1000,'direction','inflow','transaction_date',v_t - 90));
  -- fremdes Ziel auf demselben Topf (nur Startbestand, ohne Rate)
  v_res := finance.fn_create_savings_goal(jsonb_build_object('name','__prop_pcc_ziel_fremd__','target_amount',200,
    'target_date',(v_t + 365)::text,'already_saved',200,'reserve_account_id',v_pot));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL S setup fremdes Ziel: %', v_res; END IF;
  v_other := (v_res->>'goal_id')::int;

  FOREACH v_case IN ARRAY ARRAY['reserve0', 'force'] LOOP
    BEGIN
      -- Zubringer: Dauerauftrag Giro -> Topf, laeuft seit zwei Monaten, vergangene Termine gebucht
      v_res := finance.fn_create_recurring_transfer(jsonb_build_object('name','__prop_pcc_zubringer__','from_account_id',v_giro,
        'to_account_id',v_pot,'amount',80,'schedule_unit','month','schedule_day_of_month',1,
        'first_payment_date',(date_trunc('month', v_t) - interval '2 months')::date));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL S setup Zubringer [%]: %', v_case, v_res; END IF;
      v_feed := (v_res->>'recurring_payment_id')::int;
      FOR o IN SELECT d.recurring_payment_id, d.due_date FROM finance.fn_recurring_due_open(v_t - 100, v_t - 1) d WHERE d.recurring_payment_id = v_feed LOOP
        v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',o.recurring_payment_id,'due_date',o.due_date));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL S setup Zubringer buchen [%]: %', v_case, v_res; END IF;
      END LOOP;
      -- Ziel fuehrt den Zubringer fort (er endet an seinem naechsten Termin, die Ziel-Rate beginnt dort)
      v_res := finance.fn_create_savings_goal(jsonb_build_object('name','__prop_pcc_ziel__','target_amount',2400,
        'reserve_account_id',v_pot,'replace_transfer','true'));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'replaced_transfer_id' IS NULL THEN
        RAISE EXCEPTION 'FAIL S setup Ziel [%]: %', v_case, v_res; END IF;
      v_goal := (v_res->>'goal_id')::int; v_goal_rp := (v_res->>'recurring_payment_id')::int;
      v_rate := -(SELECT amount FROM finance.recurring_payments WHERE id = v_goal_rp);
      IF v_case = 'reserve0' THEN
        v_res := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id',v_goal,'direction','deposit','amount',100,
          'from_account_id',v_giro,'to_account_id',v_pot));
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL S setup Einzahlung [%]: %', v_case, v_res; END IF;
        v_res := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id',v_goal,'direction','withdrawal','amount',100,
          'from_account_id',v_pot,'to_account_id',v_giro));
      ELSE
        v_res := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id',v_goal,'direction','deposit','amount',300,
          'from_account_id',v_giro,'to_account_id',v_pot));
      END IF;
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL S setup Reserve [%]: %', v_case, v_res; END IF;
      IF NOT EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 400) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_goal_rp))) THEN
        RAISE EXCEPTION 'FAIL S setup [%]: Ziel-Rate ohne Termine', v_case; END IF;

      -- Vorher-Stand
      SELECT COALESCE(sum(GREATEST(s.share_native, 0)), 0) INTO v_share FROM finance.savings_goal_account_share s
       WHERE s.goal_id = v_goal AND s.account_id = v_pot AND s.goal_status = 'active';
      IF v_share IS DISTINCT FROM (CASE v_case WHEN 'force' THEN 300 ELSE 0 END) THEN
        RAISE EXCEPTION 'FAIL S setup [%]: Anteil des Ziels am Topf %', v_case, v_share; END IF;
      v_free_pot := finance.fn_account_free_balance(v_pot); v_free_giro := finance.fn_account_free_balance(v_giro);
      v_fund_pot := finance.fn_account_funding(v_pot); v_fund_giro := finance.fn_account_funding(v_giro);
      -- balance der Deckung = Stand am Ende von heute (Tagesreihe): ein heute faelliger offener Termin der Kette zaehlt
      -- vorher mit und faellt mit dem Schliessen weg (an einem 1. die erste Ziel-Rate)
      SELECT COALESCE(sum(-u.amount), 0) INTO v_due FROM finance.fn_upcoming_payments(v_t, v_t) u
       WHERE u.target_account_id = v_pot AND (u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_goal_rp))
                                              OR u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_feed)));
      SELECT string_agg(s.account_id || '=' || s.share_native || '/' || s.goal_status, ',' ORDER BY s.account_id) INTO v_other_share
        FROM finance.savings_goal_account_share s WHERE s.goal_id = v_other;
      SELECT string_agg(r.account_id || '=' || r.share || '/' || r.is_pot, ',' ORDER BY r.account_id) INTO v_other_acc
        FROM finance.fn_goal_reserve_accounts(v_other) r;

      v_res := finance.fn_close_savings_goal(jsonb_build_object('savings_goal_name','__prop_pcc_ziel__','outcome','completed',
        'force', v_case = 'force'));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'action' IS DISTINCT FROM 'closed' THEN
        RAISE EXCEPTION 'FAIL S close [%]: %', v_case, v_res; END IF;

      -- S1 keine Ziel-Rate und kein Zubringer mehr ab heute
      SELECT string_agg(u.recurring_payment_id || '@' || u.due_date, ',' ORDER BY u.due_date) INTO v_txt
        FROM finance.fn_upcoming_payments(v_t, v_t + 400) u
       WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_goal_rp))
          OR u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_feed));
      IF v_txt IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S1 %] Ziel-Rate oder Zubringer noch in der Vorschau: %', v_case, v_txt; END IF;
      IF EXISTS (SELECT 1 FROM finance.monthly_cashflow_overview m
                  WHERE m.id IN (SELECT finance.fn_recurring_lineage(v_goal_rp)) OR m.id IN (SELECT finance.fn_recurring_lineage(v_feed))) THEN
        RAISE EXCEPTION 'FAIL [S1 %] Ziel-Rate oder Zubringer noch in der Monatsrechnung', v_case; END IF;
      -- S2 fremdes Ziel unveraendert, geschlossenes Ziel ohne aktiven Anteil
      SELECT string_agg(s.account_id || '=' || s.share_native || '/' || s.goal_status, ',' ORDER BY s.account_id) INTO v_txt
        FROM finance.savings_goal_account_share s WHERE s.goal_id = v_other;
      IF v_txt IS DISTINCT FROM v_other_share THEN
        RAISE EXCEPTION 'FAIL [S2 %] Anteil des fremden Ziels veraendert: vorher %, nachher %', v_case, v_other_share, v_txt; END IF;
      SELECT string_agg(r.account_id || '=' || r.share || '/' || r.is_pot, ',' ORDER BY r.account_id) INTO v_txt
        FROM finance.fn_goal_reserve_accounts(v_other) r;
      IF v_txt IS DISTINCT FROM v_other_acc THEN
        RAISE EXCEPTION 'FAIL [S2 %] Reserve-Konten des fremden Ziels veraendert: vorher %, nachher %', v_case, v_other_acc, v_txt; END IF;
      IF EXISTS (SELECT 1 FROM finance.savings_goal_account_share s WHERE s.goal_id = v_goal AND s.goal_status = 'active') THEN
        RAISE EXCEPTION 'FAIL [S2 %] geschlossenes Ziel hat noch einen aktiven Anteil', v_case; END IF;
      -- S3 freier Saldo: Topf genau um den Anteil, Giro gar nicht
      IF finance.fn_account_free_balance(v_pot) - v_free_pot IS DISTINCT FROM v_share
         OR finance.fn_account_free_balance(v_giro) IS DISTINCT FROM v_free_giro THEN
        RAISE EXCEPTION 'FAIL [S3 %] freier Saldo Topf % -> % (Anteil %), Giro % -> %', v_case, v_free_pot, finance.fn_account_free_balance(v_pot),
          v_share, v_free_giro, finance.fn_account_free_balance(v_giro); END IF;
      -- S4 Spar-Deckung: Ziel-Geld des Topfs sinkt genau um den Anteil, Monatsfluss genau um die Rate, Salden genau um v_due
      v_f := finance.fn_account_funding(v_pot);
      IF (v_fund_pot->>'reserved')::numeric - (v_f->>'reserved')::numeric IS DISTINCT FROM v_share
         OR (v_fund_pot->>'monthly_in')::numeric - (v_f->>'monthly_in')::numeric IS DISTINCT FROM v_rate
         OR (v_f->>'monthly_out')::numeric IS DISTINCT FROM (v_fund_pot->>'monthly_out')::numeric
         OR (v_fund_pot->>'balance')::numeric - (v_f->>'balance')::numeric IS DISTINCT FROM v_due THEN
        RAISE EXCEPTION 'FAIL [S4 %] Topf-Deckung vorher % nachher % (Anteil %, Rate %, heute faellig %)', v_case,
          v_fund_pot - 'drawdown', v_f - 'drawdown', v_share, v_rate, v_due; END IF;
      v_f := finance.fn_account_funding(v_giro);
      IF (v_f->>'reserved')::numeric IS DISTINCT FROM (v_fund_giro->>'reserved')::numeric
         OR (v_f->>'monthly_out')::numeric - (v_fund_giro->>'monthly_out')::numeric IS DISTINCT FROM v_rate
         OR (v_f->>'monthly_in')::numeric IS DISTINCT FROM (v_fund_giro->>'monthly_in')::numeric
         OR (v_f->>'balance')::numeric - (v_fund_giro->>'balance')::numeric IS DISTINCT FROM v_due THEN
        RAISE EXCEPTION 'FAIL [S4 %] Giro-Deckung vorher % nachher % (Rate %, heute faellig %)', v_case, v_fund_giro - 'drawdown', v_f - 'drawdown', v_rate, v_due; END IF;

      v_n := v_n + 1;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;
  RAISE NOTICE 'PASS [S1-S4] Sparziel mit Zubringer geschlossen [% Faelle]: Vorschau leer, Reserve und Deckung genau um den Anteil', v_n;
END $$;

DO $$
DECLARE
  v_t DATE := current_date;
  v_res JSONB; v_giro INT; v_rp INT; v_head INT; v_end DATE; v_split DATE; v_before TEXT; v_txt TEXT; v_cnt INT;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__prop_pcc_egiro__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_giro;
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id',v_giro,'amount',5000,'direction','inflow','transaction_date',v_t - 200));
  v_res := finance.fn_create_recurring_payment(jsonb_build_object('name','__prop_pcc_kette__','account_id',v_giro,
    'direction','expense','amount',40,'schedule_unit','month','schedule_day_of_month',1,
    'first_payment_date',(date_trunc('month', v_t) - interval '3 months')::date::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL E setup: %', v_res; END IF;
  v_rp := (v_res->>'recurring_payment_id')::int;
  -- aeltester Termin gebucht, die anderen vergangenen bleiben offen
  v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id',v_rp,'due_date',
    (SELECT min(o.due_date) FROM finance.fn_recurring_due_open(v_t - 200, v_t) o WHERE o.recurring_payment_id = v_rp)));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL E setup book: %', v_res; END IF;
  v_end   := v_t;
  v_split := (date_trunc('month', v_t) + interval '3 months')::date;
  v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id',v_rp,'amount',50,'valid_from',v_split));
  v_head := finance.fn_recurring_lineage_head(v_rp);
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_head = v_rp
     OR (SELECT amount FROM finance.recurring_payments WHERE id = v_head) IS DISTINCT FROM -50.00 THEN
    RAISE EXCEPTION 'FAIL E setup Aenderung: %', v_res; END IF;

  SELECT string_agg(t.recurring_payment_id || '@' || t.recurring_due_date || '=' || t.amount, ',' ORDER BY t.recurring_due_date) INTO v_before
    FROM finance.transactions t WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
  IF v_before IS NULL OR NOT EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_t, v_t + 400) u
                  WHERE u.recurring_payment_id = v_head AND u.due_date >= v_split) THEN
    RAISE EXCEPTION 'FAIL E setup: Kette ohne Buchung oder ohne Termine nach der Aenderung (%)', v_before; END IF;

  -- ueber den Kopf aufgerufen: beendet beide Glieder (das kuenftige bekommt einen leeren Bereich)
  v_cnt := finance.fn_end_recurring_chain(v_head, v_end);
  SELECT string_agg(r.id || ':' || r.status || ':' || r.valid_to, ',' ORDER BY r.id) INTO v_txt
    FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_rp));
  IF v_cnt IS DISTINCT FROM 2 OR v_txt IS DISTINCT FROM (v_rp || ':paused:' || v_end || ',' || v_head || ':paused:' || v_split) THEN
    RAISE EXCEPTION 'FAIL [E1] % Glieder beendet, Glieder % (erwartet %:paused:%, %:paused:%)', v_cnt, v_txt, v_rp, v_end, v_head, v_split; END IF;
  -- E1 gebuchte Termine genau wie vorher
  IF (SELECT string_agg(t.recurring_payment_id || '@' || t.recurring_due_date || '=' || t.amount, ',' ORDER BY t.recurring_due_date)
        FROM finance.transactions t WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))) IS DISTINCT FROM v_before THEN
    RAISE EXCEPTION 'FAIL [E1] gebuchte Termine veraendert (vorher %)', v_before; END IF;
  -- E2 ab dem Ende nichts faellig und nichts in der Vorschau
  SELECT string_agg(o.recurring_payment_id || '@' || o.due_date, ',' ORDER BY o.due_date) INTO v_txt
    FROM finance.fn_recurring_due_open(v_end, v_t + 400) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
  IF v_txt IS NOT NULL
     OR EXISTS (SELECT 1 FROM finance.fn_upcoming_payments(v_end, v_t + 400) u WHERE u.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp))) THEN
    RAISE EXCEPTION 'FAIL [E2] ab dem Ende noch faellig: %', v_txt; END IF;
  -- E3 ein spaeteres Ende (ueber das alte Glied aufgerufen) verlaengert die beendete Kette nicht
  v_cnt := finance.fn_end_recurring_chain(v_rp, v_end + 200);
  SELECT string_agg(r.id || ':' || r.status || ':' || r.valid_to, ',' ORDER BY r.id) INTO v_txt
    FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_rp));
  IF v_cnt IS DISTINCT FROM 0 OR v_txt IS DISTINCT FROM (v_rp || ':paused:' || v_end || ',' || v_head || ':paused:' || v_split) THEN
    RAISE EXCEPTION 'FAIL [E3] spaeteres Ende: % Glieder geaendert, Glieder %', v_cnt, v_txt; END IF;

  RAISE NOTICE 'PASS [E1-E3] fn_end_recurring_chain: Buchungen unveraendert, ab dem Ende nichts faellig, kein Verlaengern';
END $$;

ROLLBACK;
