-- tests/db/finance/test_reconcile_undo.sql
-- Abgleich zuruecknehmen statt Korrektur loeschen (finance.reconciliations):
--   fn_reconcile_account legt je Abgleich eine Zeile an (Stand davor, Skips, Korrektur); die Korrektur laesst sich weder
--   per fn_void_transaction (code reconciliation_booking) noch per DELETE (FK RESTRICT) entfernen;
--   fn_void_bank_statement nimmt den juengsten Abgleich zurueck (Chat oder Auszug, LIFO), stellt last_reconciled_* und
--   genau dessen Skips her; danach ist ein Auszug bis gestern nicht mehr already_covered.
--   Veraltete Karte (reconciliation_id nicht mehr juengste), Altbestand (prev_known=false), Rueckfall ohne Zeilen,
--   Dauerauftrag zwischen eigenen Konten, Sammel-Abgleich, fn_clear_e2e_data, Rolle finance_rw; Kauf und Verkauf im
--   zurueckgenommenen Stand zaehlen wieder (Abgleich und Auszug), die Karte nennt die ganze Wirkung je Konto.
-- Alle Werte erfunden.
BEGIN;

-- Chat-Abgleich mit Differenz und Skips: Schutz, exakte Ruecknahme, Auszug danach wieder moeglich
DO $$
DECLARE
  d0 DATE := core.fn_today() - 70;
  dr DATE := core.fn_today() - 1;
  v_a INT; v_rp INT; v_res JSONB; v_rec JSONB; v_tx INT; v_rid INT; v_row finance.reconciliations%ROWTYPE;
  v_prev_at DATE; v_prev_bal NUMERIC; v_pre_due DATE; v_n INT; v_stmt JSONB;
BEGIN
  v_res := finance.fn_create_account(jsonb_build_object('name', '__t_ru_giro__', 'account_type', 'cash',
             'account_number', 'DE83000000000000000027', 'opening_balance', '1000', 'opening_balance_date', d0::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP konto: %', v_res; END IF;
  v_a := (v_res->>'account_id')::int;
  v_rp := finance.fn_add_recurring_payment(v_a, -40, 'Abo Test', 1::smallint, 'month'::finance.schedule_unit, 3::smallint,
            d0, d0, NULL, NULL, NULL);
  -- ein schon vorher gesetzter Skip (nicht aus dem Abgleich) bleibt nach der Ruecknahme stehen
  SELECT min(o.due_date) INTO v_pre_due FROM finance.fn_reconcile_open_due(v_a, dr) o WHERE o.recurring_payment_id = v_rp;
  IF v_pre_due IS NULL THEN RAISE EXCEPTION 'SETUP: keine offenen Vorkommen'; END IF;
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp, v_pre_due);
  SELECT last_reconciled_at, last_reconciled_balance INTO v_prev_at, v_prev_bal FROM finance.accounts WHERE id = v_a;

  v_rec := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 900,
             'reconciliation_date', dr::text));
  v_tx := (v_rec->>'reconciliation_tx_id')::int;
  v_rid := (v_rec->>'reconciliation_id')::int;
  IF (v_rec->>'ok')::boolean IS DISTINCT FROM true OR v_tx IS NULL OR v_rid IS NULL
     OR jsonb_array_length(v_rec->'skipped') < 1 THEN
    RAISE EXCEPTION 'FAIL reconcile: %', v_rec; END IF;
  SELECT * INTO v_row FROM finance.reconciliations WHERE id = v_rid;
  IF v_row.account_id IS DISTINCT FROM v_a OR v_row.reconciled_at IS DISTINCT FROM dr
     OR v_row.confirmed_balance IS DISTINCT FROM 900.00 OR v_row.reconciliation_tx_id IS DISTINCT FROM v_tx
     OR v_row.prev_last_reconciled_at IS DISTINCT FROM v_prev_at OR v_row.prev_last_reconciled_balance IS DISTINCT FROM v_prev_bal
     OR v_row.prev_known IS DISTINCT FROM true OR v_row.skipped IS DISTINCT FROM v_rec->'skipped'
     OR v_row.bank_statement_id IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL Abgleich-Zeile: % / %', to_jsonb(v_row), v_rec; END IF;
  IF v_row.skipped @> jsonb_build_array(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', v_pre_due)) THEN
    RAISE EXCEPTION 'FAIL: vorhandener Skip in der Liste des Abgleichs: %', v_row.skipped; END IF;
  RAISE NOTICE 'PASS Chat-Abgleich legt die Zeile an (Stand davor, Skips, Korrektur)';

  -- Auszug bis vorgestern ist jetzt abgedeckt
  v_stmt := jsonb_build_object('account_number', 'DE83000000000000000027', 'currency', 'EUR',
              'period_start', d0 + 1, 'period_end', dr - 1, 'opening_balance', 1000, 'closing_balance', 980,
              'lines', jsonb_build_array(jsonb_build_object('date', d0 + 5, 'amount', -20, 'counterparty', 'Baeckerei Test')));
  v_res := finance.fn_statement_prepare(v_stmt);
  IF v_res->>'code' IS DISTINCT FROM 'already_covered' THEN RAISE EXCEPTION 'FAIL vorher already_covered: %', v_res; END IF;

  -- Korrektur einzeln loeschen: freundlich abgelehnt, nichts geaendert
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciliation_booking'
     OR (v_res->>'latest')::boolean IS DISTINCT FROM true OR (v_res->>'undoable')::boolean IS DISTINCT FROM true
     OR NOT EXISTS (SELECT 1 FROM finance.transactions WHERE id = v_tx) THEN
    RAISE EXCEPTION 'FAIL void_transaction auf Korrektur: %', v_res; END IF;
  -- Gesetz, nicht nur die Funktion: direktes DELETE scheitert am Fremdschluessel
  BEGIN
    DELETE FROM finance.transactions WHERE id = v_tx;
    RAISE EXCEPTION 'FAIL: DELETE der Korrektur ging durch';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
  RAISE NOTICE 'PASS Korrektur geschuetzt (Funktion + Fremdschluessel)';

  -- Zuruecknehmen: exakt der Stand davor, genau die eigenen Skips, Korrektur weg; Ruecknahmen laufen nacheinander
  -- (Transaktions-Sperre auf festem Schluessel, bis zum Ende der Transaktion gehalten)
  IF EXISTS (SELECT 1 FROM pg_locks l WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.objsubid = 1
             AND l.classid::bigint = (hashtext('finance.reconciliation_takeback')::bigint >> 32) & 4294967295
             AND l.objid::bigint = hashtext('finance.reconciliation_takeback')::bigint & 4294967295) THEN
    RAISE EXCEPTION 'SETUP: Sperre schon vor der Ruecknahme gehalten'; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF NOT EXISTS (SELECT 1 FROM pg_locks l WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.objsubid = 1
                 AND l.classid::bigint = (hashtext('finance.reconciliation_takeback')::bigint >> 32) & 4294967295
                 AND l.objid::bigint = hashtext('finance.reconciliation_takeback')::bigint & 4294967295) THEN
    RAISE EXCEPTION 'FAIL: Ruecknahme ohne Transaktions-Sperre (Ruecknahmen nicht nacheinander)'; END IF;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'kind' IS DISTINCT FROM 'chat'
     OR (v_res->>'voided_tx_count')::int IS DISTINCT FROM 1 OR (v_res->>'confirmed_at')::date IS DISTINCT FROM dr
     OR (v_res->>'restored_last_reconciled_at')::date IS DISTINCT FROM v_prev_at
     OR (v_res->>'confirmed_until_after')::date IS DISTINCT FROM d0
     OR jsonb_array_length(COALESCE(v_res->'card_lines', '[]'::jsonb)) < 1 THEN
    RAISE EXCEPTION 'FAIL Ruecknahme: %', v_res; END IF;
  IF (SELECT last_reconciled_at FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM v_prev_at
     OR (SELECT last_reconciled_balance FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM v_prev_bal
     OR EXISTS (SELECT 1 FROM finance.transactions WHERE id = v_tx)
     OR EXISTS (SELECT 1 FROM finance.reconciliations WHERE id = v_rid)
     OR finance.fn_get_balance(v_a) IS DISTINCT FROM 1000.00 THEN
    RAISE EXCEPTION 'FAIL Zustand nach Ruecknahme'; END IF;
  SELECT count(*) INTO v_n FROM finance.recurring_payment_skips s
  JOIN jsonb_array_elements(v_rec->'skipped') x ON (x->>'recurring_payment_id')::int = s.recurring_payment_id
                                               AND (x->>'due_date')::date = s.due_date;
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL: % Skips des Abgleichs stehen noch', v_n; END IF;
  IF NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_rp AND due_date = v_pre_due) THEN
    RAISE EXCEPTION 'FAIL: vorher vorhandener Skip geloescht'; END IF;
  -- Auszug bis vorgestern geht wieder
  v_res := finance.fn_statement_prepare(v_stmt);
  IF v_res->>'code' IS NOT DISTINCT FROM 'already_covered' OR (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL Auszug nach Ruecknahme: %', v_res; END IF;
  RAISE NOTICE 'PASS Ruecknahme stellt Stand und Skips exakt her; Auszug wieder einspielbar';

  -- nichts mehr zurueckzunehmen
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL leer: %', v_res; END IF;
  RAISE NOTICE 'PASS ohne Abgleich keine Ruecknahme';
END $$;

-- Ohne Differenz, nie abgeglichen (Stand davor NULL), zwei Abgleiche am selben Tag, veraltete Karte, aelterer Abgleich
DO $$
DECLARE
  dr DATE := core.fn_today() - 3;
  v_a INT; v_r1 JSONB; v_r2 JSONB; v_r0 JSONB; v_res JSONB;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__t_ru_bar__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 500, dr - 10, 'other');

  -- ohne Differenz: keine Korrektur, trotzdem zuruecknehmbar
  v_r0 := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 500, 'reconciliation_date', (dr - 5)::text));
  IF v_r0->>'reconciliation_tx_id' IS NOT NULL OR v_r0->>'reconciliation_id' IS NULL THEN RAISE EXCEPTION 'FAIL r0: %', v_r0; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'voided_tx_count')::int IS DISTINCT FROM 0
     OR v_res->>'confirmed_until_after' IS NOT NULL
     OR (SELECT last_reconciled_at FROM finance.accounts WHERE id = v_a) IS NOT NULL
     OR (SELECT last_reconciled_balance FROM finance.accounts WHERE id = v_a) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL ohne Differenz / Stand davor NULL: %', v_res; END IF;
  RAISE NOTICE 'PASS Abgleich ohne Differenz zurueck, Stand davor NULL hergestellt';

  v_r1 := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 450, 'reconciliation_date', dr::text));
  v_r2 := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 470, 'reconciliation_date', dr::text));
  IF (v_r2->>'difference')::numeric IS DISTINCT FROM 20 THEN RAISE EXCEPTION 'SETUP r2: %', v_r2; END IF;

  -- aelterer Abgleich: Korrektur von r1 -> abgelehnt, nicht der juengste
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', (v_r1->>'reconciliation_tx_id')::int));
  IF v_res->>'code' IS DISTINCT FROM 'reconciliation_booking' OR (v_res->>'latest')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL aelterer Abgleich: %', v_res; END IF;

  -- veraltete Karte: die Karte zeigte r1, inzwischen ist r2 der juengste -> ohne Schreiben abgelehnt
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a, 'reconciliation_id', (v_r1->>'reconciliation_id')::int));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR (SELECT last_reconciled_balance FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM 470.00 THEN
    RAISE EXCEPTION 'FAIL veraltete Karte: %', v_res; END IF;
  RAISE NOTICE 'PASS veraltete Karte und aelterer Abgleich abgelehnt';

  -- LIFO am selben Tag: erst r2, dann r1, je exakt
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a, 'reconciliation_id', (v_r2->>'reconciliation_id')::int));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT last_reconciled_balance FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM 450.00
     OR (SELECT last_reconciled_at FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM dr
     OR (v_res->>'effective')::jsonb IS NOT NULL AND (v_res->'effective'->>'reconciliation_id')::int IS DISTINCT FROM (v_r2->>'reconciliation_id')::int
     OR finance.fn_get_balance(v_a) IS DISTINCT FROM 450.00 THEN
    RAISE EXCEPTION 'FAIL r2 zurueck: %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT last_reconciled_at FROM finance.accounts WHERE id = v_a) IS NOT NULL
     OR finance.fn_get_balance(v_a) IS DISTINCT FROM 500.00 THEN
    RAISE EXCEPTION 'FAIL r1 zurueck: %', v_res; END IF;
  RAISE NOTICE 'PASS zwei Abgleiche am selben Tag in umgekehrter Reihenfolge zurueck';

  -- Altbestand ohne gemerkten Stand davor: Korrektur geschuetzt, aber nicht zuruecknehmbar
  v_r1 := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 480, 'reconciliation_date', dr::text));
  UPDATE finance.reconciliations SET prev_known = false, prev_last_reconciled_at = NULL, prev_last_reconciled_balance = NULL
  WHERE id = (v_r1->>'reconciliation_id')::int;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', (v_r1->>'reconciliation_tx_id')::int));
  IF v_res->>'code' IS DISTINCT FROM 'reconciliation_booking' OR (v_res->>'undoable')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL Altbestand void_transaction: %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false
     OR (SELECT last_reconciled_balance FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM 480.00 THEN
    RAISE EXCEPTION 'FAIL Altbestand Ruecknahme: %', v_res; END IF;
  RAISE NOTICE 'PASS Altbestand: geschuetzt, nicht zuruecknehmbar';
END $$;

-- Dauerauftrag zwischen zwei eigenen Konten: ist das andere Konto inzwischen abgeglichen, bleibt dessen Skip stehen
-- (dort nicht mehr buchbar) und geht an den Abgleich des anderen Kontos ueber; nur die eigenen Zahlungen gelten wieder
-- als offen, die Karte zaehlt nur sie. Danach das andere Konto zurueck: der Termin ist wieder offen.
DO $$
DECLARE
  d0 DATE := core.fn_today() - 70;
  dr DATE := core.fn_today() - 1;
  v_a INT; v_b INT; v_tr INT; v_own INT; v_res JSONB; v_rec JSONB; v_rb JSONB; v_tr_skips INT; v_own_skips INT;
BEGIN
  v_a := (finance.fn_create_account(jsonb_build_object('name', '__t_ru_ziel__', 'account_type', 'cash',
            'opening_balance', '500', 'opening_balance_date', d0::text))->>'account_id')::int;
  v_b := (finance.fn_create_account(jsonb_build_object('name', '__t_ru_quelle__', 'account_type', 'cash',
            'opening_balance', '800', 'opening_balance_date', d0::text))->>'account_id')::int;
  v_tr := finance.fn_add_recurring_payment(v_b, -25, 'Umbuchung Test', 1::smallint, 'month'::finance.schedule_unit, 3::smallint,
            d0, d0, NULL, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = v_a WHERE id = v_tr;
  v_own := finance.fn_add_recurring_payment(v_a, -10, 'Abo Ziel Test', 1::smallint, 'month'::finance.schedule_unit, 5::smallint,
            d0, d0, NULL, NULL, NULL);
  v_rec := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 470, 'reconciliation_date', dr::text));
  IF (v_rec->>'ok')::boolean IS DISTINCT FROM true
     OR NOT v_rec->'skipped' @> jsonb_build_array(jsonb_build_object('recurring_payment_id', v_tr)) THEN
    RAISE EXCEPTION 'SETUP Abgleich Ziel: %', v_rec; END IF;
  SELECT count(*) INTO v_tr_skips FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_tr;
  SELECT count(*) INTO v_own_skips FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_own;
  IF v_own_skips < 1 THEN RAISE EXCEPTION 'SETUP: keine eigenen Skips'; END IF;
  v_rb := finance.fn_reconcile_account(jsonb_build_object('account_id', v_b, 'confirmed_balance', 760, 'reconciliation_date', dr::text));
  IF (v_rb->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Abgleich Quelle: %', v_rb; END IF;

  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'kind' IS DISTINCT FROM 'chat' THEN
    RAISE EXCEPTION 'FAIL Ruecknahme Ziel: %', v_res; END IF;
  IF (SELECT count(*) FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_tr) IS DISTINCT FROM v_tr_skips::bigint THEN
    RAISE EXCEPTION 'FAIL: Skip des Dauerauftrags vom abgeglichenen Konto geloescht'; END IF;
  IF EXISTS (SELECT 1 FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_own) THEN
    RAISE EXCEPTION 'FAIL: eigene Skips nicht wieder offen'; END IF;
  IF NOT v_res->'card_lines' @> jsonb_build_array(jsonb_build_object('value', 'finance.note.reconciliation_reopened'
            || CASE WHEN v_own_skips = 1 THEN '_one' ELSE '' END,
            'params', jsonb_build_object('n', v_own_skips))) THEN
    RAISE EXCEPTION 'FAIL Karte zaehlt nicht genau die wieder offenen Zahlungen (%): %', v_own_skips, v_res->'card_lines'; END IF;
  IF (SELECT count(*) FROM finance.recurring_payment_skips s, finance.reconciliations r
      WHERE r.id = (v_rb->>'reconciliation_id')::int AND s.recurring_payment_id = v_tr
        AND r.skipped @> jsonb_build_array(jsonb_build_object('recurring_payment_id', v_tr, 'due_date', s.due_date)))
     IS DISTINCT FROM v_tr_skips::bigint THEN
    RAISE EXCEPTION 'FAIL: Skips nicht an den Abgleich des anderen Kontos uebergeben: %',
      (SELECT skipped FROM finance.reconciliations WHERE id = (v_rb->>'reconciliation_id')::int); END IF;
  RAISE NOTICE 'PASS Dauerauftrag vom abgeglichenen Konto bleibt uebersprungen und geht ueber, Karte zaehlt nur wieder offene';

  -- A zurueck, dann B zurueck: der Termin ist wieder offen, B's Karte zaehlt ihn
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_b));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'kind' IS DISTINCT FROM 'chat' THEN
    RAISE EXCEPTION 'FAIL Ruecknahme Quelle: %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_tr) THEN
    RAISE EXCEPTION 'FAIL: Termin nach Ruecknahme beider Abgleiche noch uebersprungen'; END IF;
  IF NOT v_res->'card_lines' @> jsonb_build_array(jsonb_build_object('value', 'finance.note.reconciliation_reopened'
            || CASE WHEN v_tr_skips = 1 THEN '_one' ELSE '' END, 'params', jsonb_build_object('n', v_tr_skips))) THEN
    RAISE EXCEPTION 'FAIL Karte der Quelle (%): %', v_tr_skips, v_res->'card_lines'; END IF;
  RAISE NOTICE 'PASS beide Abgleiche zurueck: Termin wieder offen';
END $$;

-- Mehrere Abgleiche des anderen Kontos decken die Faelligkeit: der Skip geht an den fruehesten davon (sonst gaebe
-- die Ruecknahme des juengeren ihn frei, obwohl der aeltere die Faelligkeit weiter bestaetigt)
DO $$
DECLARE
  d0 DATE := core.fn_today() - 70;
  dr DATE := core.fn_today() - 1;
  v_a INT; v_b INT; v_tr INT; v_res JSONB; v_b1 JSONB; v_b2 JSONB; v_tr_skips INT;
BEGIN
  v_a := (finance.fn_create_account(jsonb_build_object('name', '__t_ru_ziel2__', 'account_type', 'cash',
            'opening_balance', '500', 'opening_balance_date', d0::text))->>'account_id')::int;
  v_b := (finance.fn_create_account(jsonb_build_object('name', '__t_ru_quelle2__', 'account_type', 'cash',
            'opening_balance', '800', 'opening_balance_date', d0::text))->>'account_id')::int;
  v_tr := finance.fn_add_recurring_payment(v_b, -25, 'Umbuchung Test', 1::smallint, 'month'::finance.schedule_unit, 3::smallint,
            d0, d0, NULL, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = v_a WHERE id = v_tr;
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 500, 'reconciliation_date', dr::text));
  SELECT count(*) INTO v_tr_skips FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_tr;
  IF v_tr_skips < 1 THEN RAISE EXCEPTION 'SETUP: keine Skips des Dauerauftrags: %', v_res; END IF;
  v_b1 := finance.fn_reconcile_account(jsonb_build_object('account_id', v_b, 'confirmed_balance', 790, 'reconciliation_date', dr::text));
  v_b2 := finance.fn_reconcile_account(jsonb_build_object('account_id', v_b, 'confirmed_balance', 780, 'reconciliation_date', dr::text));
  IF (v_b2->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP b2: %', v_b2; END IF;

  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Ruecknahme Ziel: %', v_res; END IF;
  IF NOT (SELECT skipped FROM finance.reconciliations WHERE id = (v_b1->>'reconciliation_id')::int)
         @> jsonb_build_array(jsonb_build_object('recurring_payment_id', v_tr)) THEN
    RAISE EXCEPTION 'FAIL: Skip nicht am fruehesten deckenden Abgleich'; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_b));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT count(*) FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_tr) IS DISTINCT FROM v_tr_skips::bigint THEN
    RAISE EXCEPTION 'FAIL: juengerer Abgleich gab den Skip frei, der aeltere deckt ihn noch: %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_b));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR EXISTS (SELECT 1 FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_tr) THEN
    RAISE EXCEPTION 'FAIL: aelterer Abgleich gab den Skip nicht frei: %', v_res; END IF;
  RAISE NOTICE 'PASS Skip am fruehesten deckenden Abgleich des anderen Kontos';
END $$;

-- Das andere Konto ist per Kontoauszug abgeglichen: der Skip geht an dessen Abgleich-Zeile, die Ruecknahme des
-- Auszugs gibt ihn frei
DO $$
DECLARE
  ps DATE := date_trunc('month', core.fn_today() - 60)::date;
  pe DATE := (date_trunc('month', core.fn_today() - 60) + interval '1 month - 1 day')::date;
  v_iban TEXT := 'DE29000000000000000029';
  v_a INT; v_b INT; v_tr INT; v_res JSONB; v_stmt JSONB; v_stmt_id INT;
BEGIN
  v_a := (finance.fn_create_account(jsonb_build_object('name', '__t_ru_ziel3__', 'account_type', 'cash',
            'opening_balance', '500', 'opening_balance_date', (ps - 1)::text))->>'account_id')::int;
  v_b := (finance.fn_create_account(jsonb_build_object('name', '__t_ru_quelle3__', 'account_type', 'cash',
            'account_number', v_iban, 'opening_balance', '200', 'opening_balance_date', (ps - 1)::text))->>'account_id')::int;
  v_tr := finance.fn_add_recurring_payment(v_b, -25, 'Umbuchung Test', 1::smallint, 'month'::finance.schedule_unit, 3::smallint,
            ps, ps, NULL, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = v_a WHERE id = v_tr;
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 500,
             'reconciliation_date', (core.fn_today() - 1)::text));
  IF NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_tr AND due_date = ps + 2) THEN
    RAISE EXCEPTION 'SETUP: Termin im Auszugs-Monat nicht uebersprungen: %', v_res; END IF;
  v_stmt := jsonb_build_object('account_number', v_iban, 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
              'opening_balance', 200, 'closing_balance', 170,
              'lines', jsonb_build_array(jsonb_build_object('date', ps + 5, 'amount', -30, 'counterparty', 'Kiosk Test')));
  v_res := finance.fn_statement_prepare(v_stmt);
  v_res := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_res->>'fingerprint'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP apply: %', v_res; END IF;
  v_stmt_id := (v_res->>'statement_id')::int;

  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_tr AND due_date = ps + 2)
     OR NOT EXISTS (SELECT 1 FROM finance.reconciliations WHERE bank_statement_id = v_stmt_id
                    AND skipped @> jsonb_build_array(jsonb_build_object('recurring_payment_id', v_tr, 'due_date', ps + 2))) THEN
    RAISE EXCEPTION 'FAIL: Skip nicht an die Zeile des Auszugs uebergeben: %',
      (SELECT jsonb_agg(r) FROM finance.reconciliations r WHERE account_id = v_b); END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_b));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'kind' IS DISTINCT FROM 'statement'
     OR EXISTS (SELECT 1 FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_tr AND due_date = ps + 2) THEN
    RAISE EXCEPTION 'FAIL: Ruecknahme des Auszugs gab den uebergebenen Skip nicht frei: %', v_res; END IF;
  RAISE NOTICE 'PASS Skip an den Auszug des anderen Kontos uebergeben und mit ihm freigegeben';
END $$;

-- Zins-Termine zaehlen auf der Karte mit (fuer Laien auch Zahlungen)
DO $$
DECLARE
  d0 DATE := core.fn_today() - 100;
  dr DATE := core.fn_today() - 1;
  v_a INT; v_rp INT; v_res JSONB; v_rec JSONB; v_n_rp INT; v_n_int INT;
BEGIN
  v_res := finance.fn_create_account(jsonb_build_object('name', '__t_ru_zins__', 'account_type', 'cash',
             'opening_balance', '1000', 'opening_balance_date', d0::text, 'interest_rate', 2, 'interest_credit_unit', 'month',
             'interest_credit_day_of_month', -1, 'interest_valid_from', d0::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Zinskonto: %', v_res; END IF;
  v_a := (v_res->>'account_id')::int;
  v_rp := finance.fn_add_recurring_payment(v_a, -15, 'Abo Zins Test', 1::smallint, 'month'::finance.schedule_unit, 4::smallint,
            d0, d0, NULL, NULL, NULL);
  v_rec := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 950, 'reconciliation_date', dr::text));
  SELECT count(*) INTO v_n_rp FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_rp;
  SELECT count(*) INTO v_n_int FROM finance.interest_skips WHERE account_id = v_a;
  IF v_n_rp < 1 OR v_n_int < 1 THEN RAISE EXCEPTION 'SETUP: Skips Zahlung % / Zins %: %', v_n_rp, v_n_int, v_rec; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR EXISTS (SELECT 1 FROM finance.interest_skips WHERE account_id = v_a)
     OR NOT v_res->'card_lines' @> jsonb_build_array(jsonb_build_object('value', 'finance.note.reconciliation_reopened',
            'params', jsonb_build_object('n', v_n_rp + v_n_int))) THEN
    RAISE EXCEPTION 'FAIL Karte zaehlt Zins-Termine nicht mit (% + %): %', v_n_rp, v_n_int, v_res->'card_lines'; END IF;
  RAISE NOTICE 'PASS Zins-Termine zaehlen auf der Karte mit';
END $$;

-- Auszug, danach Chat-Abgleich am selben Tag: erst der Chat-Abgleich, dann der Auszug; Auszugs-Korrektur geschuetzt;
-- Rueckfall ohne Zeilen
DO $$
DECLARE
  ps DATE := date_trunc('month', core.fn_today() - 60)::date;
  pe DATE := (date_trunc('month', core.fn_today() - 60) + interval '1 month - 1 day')::date;
  v_iban TEXT := 'DE56000000000000000028';
  v_a INT; v_res JSONB; v_stmt JSONB; v_rec_tx INT; v_chat JSONB; v_stmt_id INT;
BEGIN
  v_res := finance.fn_create_account(jsonb_build_object('name', '__t_ru_stmt__', 'account_type', 'cash',
             'account_number', v_iban, 'opening_balance', '200', 'opening_balance_date', (ps - 1)::text));
  v_a := (v_res->>'account_id')::int;
  v_stmt := jsonb_build_object('account_number', v_iban, 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
              'opening_balance', 200, 'closing_balance', 170,
              'lines', jsonb_build_array(jsonb_build_object('date', ps + 3, 'amount', -30, 'counterparty', 'Kiosk Test')));
  v_res := finance.fn_statement_prepare(v_stmt);
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP prepare: %', v_res; END IF;
  v_res := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_res->>'fingerprint'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP apply: %', v_res; END IF;
  v_stmt_id := (v_res->>'statement_id')::int;
  IF NOT EXISTS (SELECT 1 FROM finance.reconciliations WHERE bank_statement_id = v_stmt_id AND reconciled_at = pe) THEN
    RAISE EXCEPTION 'FAIL: Abgleich-Zeile nicht dem Auszug zugeordnet: %', (SELECT jsonb_agg(r) FROM finance.reconciliations r WHERE account_id = v_a); END IF;
  SELECT id INTO v_rec_tx FROM finance.transactions WHERE bank_statement_id = v_stmt_id AND category = 'reconciliation';
  IF v_rec_tx IS NULL THEN RAISE EXCEPTION 'SETUP: Auszug ohne Rest-Korrektur'; END IF;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_rec_tx));
  IF v_res->>'code' IS DISTINCT FROM 'reconciliation_booking' THEN RAISE EXCEPTION 'FAIL Auszugs-Korrektur geloescht: %', v_res; END IF;
  RAISE NOTICE 'PASS Auszug: Zeile zugeordnet, Korrektur geschuetzt';

  v_chat := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 165, 'reconciliation_date', pe::text));
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'kind' IS DISTINCT FROM 'chat'
     OR NOT EXISTS (SELECT 1 FROM finance.bank_statements WHERE id = v_stmt_id)
     OR (SELECT last_reconciled_balance FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM 170.00 THEN
    RAISE EXCEPTION 'FAIL Chat nach Auszug zuerst: %', v_res; END IF;
  IF (v_res->>'confirmed_until_after')::date IS DISTINCT FROM pe THEN
    RAISE EXCEPTION 'FAIL Karte: bestaetigt bis nicht period_end des Auszugs: %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'kind' IS DISTINCT FROM 'statement'
     OR EXISTS (SELECT 1 FROM finance.bank_statements WHERE id = v_stmt_id)
     OR EXISTS (SELECT 1 FROM finance.reconciliations WHERE account_id = v_a)
     OR finance.fn_get_balance(v_a) IS DISTINCT FROM 200.00 THEN
    RAISE EXCEPTION 'FAIL Auszug danach: %', v_res; END IF;
  RAISE NOTICE 'PASS Chat-Abgleich vor dem Auszug zurueck, dann der Auszug';

  -- Rueckfall: Auszug ohne Abgleich-Zeilen (wie nach einer alten Sicherung) laesst sich wie heute zuruecknehmen
  v_res := finance.fn_statement_prepare(v_stmt);
  v_res := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_res->>'fingerprint'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP apply 2: %', v_res; END IF;
  DELETE FROM finance.reconciliations WHERE account_id = v_a;
  v_stmt_id := (v_res->>'statement_id')::int;
  -- Karte zeigte den Auszug (Rueckfall), vor dem Tipp kam ein Chat-Abgleich dazu: veraltete Karte, nichts geaendert
  v_chat := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 165));
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a, 'bank_statement_id', v_stmt_id));
  IF v_res->>'code' IS DISTINCT FROM 'stale_card'
     OR NOT EXISTS (SELECT 1 FROM finance.reconciliations WHERE account_id = v_a) THEN
    RAISE EXCEPTION 'FAIL Rueckfall veraltete Karte: %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF v_res->>'kind' IS DISTINCT FROM 'chat' THEN RAISE EXCEPTION 'SETUP Chat zurueck: %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a, 'bank_statement_id', v_stmt_id));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'kind' IS DISTINCT FROM 'statement'
     OR (v_res->'effective'->>'bank_statement_id')::int IS DISTINCT FROM v_stmt_id
     OR EXISTS (SELECT 1 FROM finance.bank_statements WHERE account_id = v_a) THEN
    RAISE EXCEPTION 'FAIL Rueckfall ohne Zeilen: %', v_res; END IF;
  RAISE NOTICE 'PASS Rueckfall ohne Abgleich-Zeilen';
END $$;

-- Sammel-Abgleich legt je Konto eine Zeile an; fn_clear_e2e_data raeumt Test-Konten mit Abgleich vollstaendig
DO $$
DECLARE
  v_a INT; v_b INT; v_res JSONB;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__E2E__ ru eins","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__E2E__ ru zwei","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 100, core.fn_today() - 5, 'other');
  v_res := finance.fn_reconcile_accounts(jsonb_build_object('accounts', jsonb_build_array(
             jsonb_build_object('account_name', '__E2E__ ru eins', 'confirmed_balance', 90),
             jsonb_build_object('account_name', '__E2E__ ru zwei', 'confirmed_balance', 15))));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT count(*) FROM finance.reconciliations WHERE account_id IN (v_a, v_b) AND reconciliation_tx_id IS NOT NULL) <> 2 THEN
    RAISE EXCEPTION 'FAIL Sammel-Abgleich: %', v_res; END IF;
  RAISE NOTICE 'PASS Sammel-Abgleich: je Konto eine Zeile';
  v_res := finance.fn_clear_e2e_data(NULL);
  IF EXISTS (SELECT 1 FROM finance.accounts WHERE id IN (v_a, v_b))
     OR EXISTS (SELECT 1 FROM finance.reconciliations WHERE account_id IN (v_a, v_b)) THEN
    RAISE EXCEPTION 'FAIL clear_e2e: %', v_res; END IF;
  RAISE NOTICE 'PASS fn_clear_e2e_data raeumt Konten mit Abgleich';
END $$;

-- Kauf im bestaetigten Stand, dann Ruecknahme: 3.500, Abgleich 3.000, Kauf 362,50 -> 3.137,50
DO $$
DECLARE
  T DATE := core.fn_today();
  v_k INT; v_d INT; v_o INT; v_res JSONB; v_h INT; v_buy INT; v_old INT; v_n INT; v_l JSONB; v_st JSONB; v_mode TEXT;
BEGIN
  FOREACH v_mode IN ARRAY ARRAY['chat', 'chat_vorher', 'auszug'] LOOP
    v_k := (finance.fn_create_account(jsonb_build_object('name', '__t_ru_k_' || v_mode, 'account_type', 'cash', 'currency', 'EUR',
      'opening_balance', '3500', 'opening_balance_date', (T - 30)::text))->>'account_id')::int;
    v_d := (finance.fn_create_account(jsonb_build_object('name', '__t_ru_d_' || v_mode, 'account_type', 'stocks_depot', 'currency', 'EUR',
      'settlement_id', v_k))->>'account_id')::int;
    v_o := (finance.fn_create_account(jsonb_build_object('name', '__t_ru_o_' || v_mode, 'account_type', 'cash', 'currency', 'EUR',
      'account_number', 'DE61000000000000000035'))->>'account_id')::int;
    -- ein Kauf im Startbetrag bleibt nach der Ruecknahme neutral
    v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_d, 'settlement_id', v_k, 'isin', 'IE00B3RBWM25', 'symbol', 'VWCE',
      'shares', 1, 'price_per_share', 80, 'quote_currency', 'EUR', 'transaction_date', (T - 35)::text));
    v_h := (v_res->>'holding_id')::int; v_old := (v_res->>'buy_tx_id')::int;
    -- aelterer Abgleich deckt T-20 weiter
    IF v_mode = 'chat_vorher' THEN
      PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_k, 'confirmed_balance', 3500, 'reconciliation_date', (T - 15)::text));
    END IF;
    IF v_mode = 'auszug' THEN
      v_st := jsonb_build_object('account_name', '__t_ru_k_auszug', 'currency', 'EUR', 'period_start', T - 14, 'period_end', T - 5,
        'opening_balance', 3500, 'closing_balance', 3000, 'lines', jsonb_build_array(
          jsonb_build_object('date', T - 9, 'amount', -500, 'counterparty', 'Ich', 'counterparty_iban', 'DE61000000000000000035', 'purpose', 'Umbuchung')));
      v_res := finance.fn_statement_prepare(v_st);
      v_res := finance.fn_apply_bank_statement(v_st || jsonb_build_object('fingerprint', v_res->>'fingerprint'));
    ELSE
      v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_k, 'confirmed_balance', 3000, 'reconciliation_date', (T - 5)::text));
    END IF;
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP % bestaetigen: %', v_mode, v_res; END IF;
    v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_d, 'settlement_id', v_k, 'isin', 'IE00B3RBWM25', 'symbol', 'VWCE',
      'shares', 4, 'price_per_share', 90, 'order_fee', '2,50', 'quote_currency', 'EUR', 'transaction_date', (T - 7)::text));
    v_buy := (v_res->>'buy_tx_id')::int;
    IF (v_res->>'settlement_balance')::numeric IS DISTINCT FROM 3000 THEN
      RAISE EXCEPTION 'FAIL [N % Kauf neutral]: %', v_mode, v_res; END IF;
    IF v_mode = 'chat_vorher' THEN
      v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_d, 'settlement_id', v_k, 'isin', 'IE00B3RBWM25', 'symbol', 'VWCE',
        'shares', 1, 'price_per_share', 70, 'quote_currency', 'EUR', 'transaction_date', (T - 20)::text));
      v_old := (v_res->>'buy_tx_id')::int;
    END IF;
    -- ein spaeterer Verkauf haengt am Kauf: die Ruecknahme loescht den Kauf nicht und geht darum durch
    v_res := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_k, 'holding_id', v_h, 'shares', 5, 'price_per_share', 20,
      'quote_currency', 'EUR', 'transaction_date', (T - 1)::text));
    IF (v_res->>'settlement_change')::numeric IS DISTINCT FROM 100 THEN RAISE EXCEPTION 'SETUP % Verkauf: %', v_mode, v_res; END IF;

    SELECT count(*) INTO v_n FROM finance.transaction_audit WHERE payload->>'category' = 'balance_offset';
    v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_k));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_k) IS DISTINCT FROM 3237.50 THEN
      RAISE EXCEPTION 'FAIL [N % Ruecknahme]: erwartet 3137,50 + 100, got % / %', v_mode, finance.fn_get_balance(v_k), v_res; END IF;
    IF (SELECT group_id FROM finance.transactions WHERE id = v_buy) IS NOT NULL
       OR (SELECT count(*) FROM finance.transactions WHERE account_id = v_k AND category::text = 'balance_offset') <> (CASE WHEN v_mode = 'chat_vorher' THEN 2 ELSE 1 END)
       OR NOT EXISTS (SELECT 1 FROM finance.transactions g JOIN finance.transactions o USING (group_id) WHERE g.id = v_old AND o.category::text = 'balance_offset')
       OR (SELECT count(*) FROM finance.transaction_audit WHERE payload->>'category' = 'balance_offset') <> v_n + 1 THEN
      RAISE EXCEPTION 'FAIL [N % Freigabe]: nur die nicht mehr gedeckte Gegenbuchung faellt weg (mit Audit)', v_mode; END IF;

    -- Karte: je Konto genau eine Wirkung, das eigene zuerst; der Kauf ist genannt
    SELECT jsonb_agg(l ORDER BY o) INTO v_l FROM jsonb_array_elements(v_res->'card_lines') WITH ORDINALITY x(l, o)
    WHERE l->>'value' = 'finance.tpl.void_balance_effect';
    IF jsonb_array_length(v_l) IS DISTINCT FROM (CASE WHEN v_mode = 'auszug' THEN 2 ELSE 1 END)
       OR v_l->0->'params'->'change' IS DISTINCT FROM core.fn_ui_money(137.50, 'EUR', true)
       OR v_l->0->'params'->'balance' IS DISTINCT FROM core.fn_ui_money(3237.50, 'EUR')
       OR (v_mode = 'auszug' AND v_l->1->'params'->'change' IS DISTINCT FROM core.fn_ui_money(-500, 'EUR', true)) THEN
      RAISE EXCEPTION 'FAIL [N % Karte Wirkung]: %', v_mode, v_res->'card_lines'; END IF;
    IF (SELECT count(*) FROM jsonb_array_elements(v_res->'card_lines') l WHERE l->>'value' = 'finance.note.trade_counts_again_buy'
          AND l->'params'->>'symbol' = 'VWCE' AND l->'params'->'date' = core.fn_ui_date(T - 7)
          AND l->'params'->'amount' = core.fn_ui_money(-362.50, 'EUR', true)) <> 1
       OR (SELECT count(*) FROM jsonb_array_elements(v_res->'card_lines') l WHERE l->>'value' LIKE 'finance.note.trade_counts_again%') <> 1 THEN
      RAISE EXCEPTION 'FAIL [N % Karte Kauf]: %', v_mode, v_res->'card_lines'; END IF;
  END LOOP;
  RAISE NOTICE 'PASS Kauf im bestaetigten Stand zaehlt nach der Ruecknahme wieder (Abgleich, aelterer Abgleich, Auszug)';
END $$;

-- Abloesung, Auszahlung und Verkauf im bestaetigten Stand, dann Ruecknahme: Jede Buchung zaehlt wieder und bleibt ein Paar
DO $$
DECLARE
  T DATE := core.fn_today();
  v_k INT; v_res JSONB; v_set INT; v_l INT; v_n INT; v_txt TEXT;
BEGIN
  v_k := (finance.fn_create_account('{"name":"__t_ru_geld__","account_type":"cash","currency":"EUR","opening_balance":"50000"}'::jsonb
           || jsonb_build_object('opening_balance_date', (T - 40)::text))->>'account_id')::int;
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_ru_alt__', 'lender', 'B', 'original_amount', 4000, 'interest_rate', 3,
    'disbursement_date', (T - 30)::text, 'monthly_annuity', 200, 'first_payment_date', (T + 9)::text, 'debit_account_id', v_k));
  v_l := (v_res->>'loan_id')::int;
  INSERT INTO finance.real_estate (name, current_value, status) VALUES ('__t_ru_haus__', 25000, 'active');
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_k, 'confirmed_balance', 50000, 'reconciliation_date', (T - 5)::text));
  v_res := finance.fn_settle_loan(jsonb_build_object('loan_name', '__t_ru_alt__', 'debit_account_id', v_k, 'settlement_date', (T - 7)::text));
  v_set := (v_res->>'settlement_tx_id')::int;
  PERFORM finance.fn_create_loan(jsonb_build_object('name', '__t_ru_neu__', 'lender', 'B', 'original_amount', 8000, 'interest_rate', 3,
    'disbursement_date', (T - 7)::text, 'monthly_annuity', 200, 'first_payment_date', (T + 9)::text, 'debit_account_id', v_k, 'disbursement_account_id', v_k));
  PERFORM finance.fn_sell_real_estate(jsonb_build_object('real_estate_name', '__t_ru_haus__', 'proceeds_account_id', v_k, 'sale_price', 30000, 'sale_date', (T - 7)::text));
  IF finance.fn_get_balance(v_k) IS DISTINCT FROM 50000 THEN RAISE EXCEPTION 'SETUP [G] %', finance.fn_get_balance(v_k); END IF;

  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_k));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_k) IS DISTINCT FROM 84000 THEN
    RAISE EXCEPTION 'FAIL [G Ruecknahme]: erwartet 50000 - 4000 + 8000 + 30000, got % / %', finance.fn_get_balance(v_k), v_res; END IF;
  SELECT string_agg(replace(l->>'value', 'finance.note.', '') || ':' || (l->'params'->>'name'), ' ' ORDER BY l->>'value') INTO v_txt
    FROM jsonb_array_elements(v_res->'card_lines') l WHERE l->>'value' LIKE '%counts_again%';
  IF v_txt IS DISTINCT FROM 'payoff_counts_again:__t_ru_alt__ payout_counts_again:__t_ru_neu__ sale_counts_again:__t_ru_haus__' THEN
    RAISE EXCEPTION 'FAIL [G Karte]: % / %', v_txt, v_res->'card_lines'; END IF;
  SELECT count(*) INTO v_n FROM finance.transactions WHERE group_id = (SELECT group_id FROM finance.transactions WHERE id = v_set);
  IF v_n <> 2 THEN RAISE EXCEPTION 'FAIL [G Paar]: Abloesung hat % Beine', v_n; END IF;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_set));
  IF (v_res->>'deleted_count')::int IS DISTINCT FROM 2 OR finance.fn_get_balance(v_k) IS DISTINCT FROM 88000
     OR (SELECT status::text FROM finance.loans WHERE id = v_l) IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL [G Storno danach]: % / %', finance.fn_get_balance(v_k), v_res; END IF;
  RAISE NOTICE 'PASS Abloesung, Auszahlung und Verkauf zaehlen nach der Ruecknahme wieder, Storno nimmt beide Beine';
END $$;

-- Rolle finance_rw: Abgleich und Ruecknahme laufen unter der Laufzeit-Rolle
DO $$
DECLARE v_a INT;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__t_ru_role__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 60, core.fn_today() - 4, 'other');
  PERFORM set_config('test.ru_role_acct', v_a::text, true);
END $$;
SET LOCAL ROLE finance_rw;
DO $$
DECLARE v_a INT := current_setting('test.ru_role_acct')::int; v_res JSONB;
BEGIN
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 55));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL role reconcile: %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL role undo: %', v_res; END IF;
  RAISE NOTICE 'PASS Rolle finance_rw: Abgleich und Ruecknahme';
END $$;
RESET ROLE;

ROLLBACK;
