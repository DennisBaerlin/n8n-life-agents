-- tests/db/finance/test_prop_card_bill_vs_void.sql
-- Eigenschafts-Test: einen Kontoauszug mit Kreditkartenabrechnungen zuruecknehmen und neu einlesen.
--   D1 zuruecknehmen(einlesen(x)) = x: Buchungen, fehlende Termine, offene Zahlungen ueber die Karte, Kontostand und Vorschau; die Marken bleiben
--   D2 erneut einlesen = beim ersten Mal (Buchungen, Rest, Einmaliges, Merker)
--   D3 die Buchungen eines Auszugs ergeben zusammen immer seine Zeilen, und kein Termin ist doppelt erledigt
--   D4 nachtraeglich in die Abrechnung gelegte Zahlungen aendern weder Kontostand noch Summe, und D1 gilt auch danach
--   D5 Absender erst nach dem Einlesen bestaetigt (fn_card_bill_confirm) = vorher schon bekannt. Ausgenommen Auszuege, die selbst einen markierten
--      Termin ueberspringen (Frist am Auszugsende abgelaufen, am Tag der Abrechnung noch nicht): sein Geld bleibt dann im Rest
--   Dazu der Fall von Hand: 1.000,00, Abrechnung 398,20 mit 14,99 + 10,99. Alle Werte erfunden.
BEGIN;
CREATE FUNCTION pg_temp.acct() RETURNS int LANGUAGE sql AS $$
  SELECT (finance.fn_create_account(jsonb_build_object('name', '__cbv_' || gen_random_uuid() || '__', 'account_type', 'cash', 'currency', 'EUR',
           'opening_balance', 1000, 'opening_balance_date', '2025-12-31'))->>'account_id')::int $$;
CREATE FUNCTION pg_temp.rp(p_acct int, p_name text, p_amt numeric, p_first date, p_mark boolean) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v int := finance.fn_add_recurring_payment(p_acct, p_amt, p_name, 1::smallint, 'month', extract(day FROM p_first)::smallint, p_first, p_first, NULL, NULL, NULL);
BEGIN
  IF p_mark THEN INSERT INTO finance.card_payments (root_id, account_id, status, answered_at) VALUES (v, p_acct, 'yes', now()); END IF;
  RETURN v;
END $$;
CREATE FUNCTION pg_temp.run(p_acct int, p_from date, p_end date, p_lines jsonb DEFAULT '[]') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_open numeric := finance.fn_get_balance(p_acct); v_stmt jsonb; r jsonb;
BEGIN
  v_stmt := jsonb_build_object('account_name', (SELECT name FROM finance.accounts WHERE id = p_acct), 'currency', 'EUR', 'period_start', p_from, 'period_end', p_end, 'opening_balance', v_open,
    'closing_balance', v_open + COALESCE((SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(p_lines) x), 0), 'lines', p_lines);
  r := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', finance.fn_statement_prepare(v_stmt)->>'fingerprint'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [nicht buchbar]: % / %', r, v_stmt; END IF;
END $$;
CREATE FUNCTION pg_temp.undo(p_acct int) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb := finance.fn_void_bank_statement(jsonb_build_object('account_id', p_acct));
BEGIN IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Ruecknahme]: %', r; END IF; END $$;
CREATE FUNCTION pg_temp.bild(p_acct int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('stand', finance.fn_get_balance(p_acct), 'bis', (SELECT last_reconciled_at FROM finance.accounts WHERE id = p_acct),
    'tx', (SELECT jsonb_agg(jsonb_build_array(t.recurring_payment_id, t.recurring_due_date, t.transaction_date, t.amount) ORDER BY t.recurring_payment_id, t.recurring_due_date, t.amount)
           FROM finance.transactions t WHERE t.account_id = p_acct),
    'fehlt', (SELECT jsonb_agg(jsonb_build_array(k.recurring_payment_id, k.due_date) ORDER BY k.recurring_payment_id, k.due_date) FROM finance.recurring_payment_skips k JOIN finance.recurring_payments r ON r.id = k.recurring_payment_id WHERE r.account_id = p_acct),
    'offen', (SELECT jsonb_agg(jsonb_build_array(o.name, o.due_date, o.amount) ORDER BY o.due_date, o.name) FROM finance.fn_card_payment_open(p_acct, '2026-01-01', '2026-05-31') o),
    'vorschau', (SELECT jsonb_agg(jsonb_build_array(f.due_date, f.recurring_payment_id, f.amount) ORDER BY f.due_date, f.recurring_payment_id, f.amount)
                 FROM finance.fn_account_planned_flows(p_acct, core.fn_today(), core.fn_today() + 40) f),
    'marken', (SELECT jsonb_agg(c.root_id ORDER BY c.root_id) FROM finance.card_payments c WHERE c.account_id = p_acct AND c.status = 'yes'),
    'auszug', (SELECT jsonb_agg(jsonb_build_array(s.period_end, s.unmatched_out, s.oneoff_out, s.card_bills) ORDER BY s.period_end) FROM finance.bank_statements s WHERE s.account_id = p_acct)) $$;

-- von Hand gerechnet
DO $$
DECLARE a int; s int; m int; v jsonb; c_bill jsonb := '[{"date":"2026-02-05","amount":-398.20,"counterparty":"Musterbank","purpose":"Kreditkartenabrechnung"}]';
BEGIN
  a := pg_temp.acct(); s := pg_temp.rp(a, 'Beispiel-Streaming', -14.99, '2026-01-20', true); m := pg_temp.rp(a, 'Musik-Abo', -10.99, '2026-01-20', true);
  INSERT INTO finance.card_bill_senders (account_id, keys, status, answered_at) VALUES (a, '{name:musterbank}', 'yes', now());
  PERFORM pg_temp.run(a, '2026-01-01', '2026-01-31');
  FOR i IN 1..2 LOOP
    PERFORM pg_temp.run(a, '2026-02-01', '2026-02-28', c_bill);
    v := pg_temp.bild(a);
    IF (v->>'stand')::numeric <> 601.80 OR v->'auszug'->1->>1 <> '-372.22' OR (SELECT sum(amount) FROM finance.transactions WHERE recurring_payment_id IN (s, m)) <> -25.98 THEN
      RAISE EXCEPTION 'FAIL [eingelesen %]: %', i, v; END IF;
    PERFORM pg_temp.undo(a);
    v := pg_temp.bild(a);
    IF (v->>'stand')::numeric <> 1000 OR NOT v->'offen' @> '[["Beispiel-Streaming","2026-01-20",14.99],["Musik-Abo","2026-01-20",10.99]]' OR jsonb_array_length(v->'marken') <> 2 THEN
      RAISE EXCEPTION 'FAIL [zurueckgenommen %]: %', i, v; END IF;
  END LOOP;
  -- danach steht Streaming einzeln im Auszug: nach dessen Ruecknahme ist alles wieder offen
  PERFORM pg_temp.run(a, '2026-02-01', '2026-02-28', c_bill || '[{"date":"2026-02-20","amount":-14.99,"counterparty":"Beispiel Streaming"}]');
  PERFORM pg_temp.undo(a);
  IF pg_temp.bild(a) IS DISTINCT FROM v THEN RAISE EXCEPTION 'FAIL [nach der Einzelzeile]: % / %', pg_temp.bild(a), v; END IF;
  RAISE NOTICE 'PASS [von Hand: 601,80 und zurueck]';
END $$;

DO $$
DECLARE
  a int; l jsonb; v0 jsonb; v1 jsonb; v_rp int; v_amt numeric; v_ps date; v_pe date; v_stand numeric; v_voll int := 0; v_niedrig int := 0; v_spaet int := 0; v_neu int := 0; v_neue int[]; v_rand boolean; v_st int; v_bills jsonb; v_namen text[] := ARRAY['Streaming', 'Musik', 'Zeitung', 'Cloud'];
BEGIN
  PERFORM setseed(0.4);
  FOR i IN 1..15 LOOP BEGIN   -- je Runde zurueckgerollt, sonst waechst der Bestand mit
    a := pg_temp.acct();
    INSERT INTO finance.card_bill_senders (account_id, keys, status, answered_at) VALUES (a, '{name:musterbank}', CASE WHEN random() < 0.85 THEN 'yes' ELSE 'no' END, now());
    FOR n IN 1..1 + floor(random() * 4)::int LOOP
      v_rp := pg_temp.rp(a, v_namen[n], -(5 * n + floor(random() * 300) / 100)::numeric(10,2), DATE '2026-01-01' + floor(random() * 28)::int, random() < 0.75);
    END LOOP;
    FOR mon IN 1..4 LOOP
      v_ps := make_date(2026, mon, 1); v_pe := (v_ps + interval '1 month')::date - 1;
      l := '[]';
      FOR n IN 1..floor(random() * 3)::int LOOP
        l := l || jsonb_build_object('date', v_ps + floor(random() * 27)::int, 'amount', -(2 + floor(random() * CASE WHEN random() < 0.4 THEN 1500 ELSE 30000 END) / 100)::numeric(10,2), 'counterparty', 'Musterbank', 'purpose', 'Kreditkartenabrechnung');
      END LOOP;
      IF random() < 0.3 THEN
        SELECT r.amount INTO v_amt FROM finance.recurring_payments r WHERE r.account_id = a AND r.name = 'Streaming';
        l := l || jsonb_build_object('date', v_ps + floor(random() * 27)::int, 'amount', v_amt, 'counterparty', 'Streaming');
      END IF;
      v0 := pg_temp.bild(a); v_stand := finance.fn_get_balance(a);
      PERFORM pg_temp.run(a, v_ps, v_pe, l);
      v1 := pg_temp.bild(a);
      IF (SELECT COALESCE(sum(t.amount), 0) FROM finance.transactions t JOIN finance.bank_statements s ON s.id = t.bank_statement_id WHERE s.account_id = a AND s.period_end = v_pe)
         IS DISTINCT FROM COALESCE((SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(l) x), 0) THEN RAISE EXCEPTION 'FAIL [D3 Summe % %]: % / %', i, mon, l, v1; END IF;
      IF EXISTS (SELECT 1 FROM finance.transactions t WHERE t.account_id = a AND t.recurring_payment_id IS NOT NULL GROUP BY t.recurring_payment_id, t.recurring_due_date HAVING count(*) > 1) THEN
        RAISE EXCEPTION 'FAIL [D3 doppelt % %]: %', i, mon, v1; END IF;
      v_voll := v_voll + jsonb_array_length(jsonb_path_query_array(v1->'auszug', '$[last][3][*].payments[*]'));
      v_niedrig := v_niedrig + jsonb_array_length(jsonb_path_query_array(v1->'auszug', '$[last][3][*].low[*]'));
      -- „laeuft ueber die Karte“ verschiebt nur, was auf die naechste Abrechnung wartet, „ist enthalten“ bucht den ersten zu niedrigen: Kontostand und Summe bleiben, der Storno nimmt beides mit
      SELECT s.id, s.card_bills INTO v_st, v_bills FROM finance.bank_statements s WHERE s.account_id = a AND s.period_end = v_pe;
      v_stand := finance.fn_get_balance(a);
      v_neue := ARRAY(SELECT r.id FROM finance.recurring_payments r WHERE r.account_id = a AND NOT finance.fn_card_payment_marked(r.id));
      v_spaet := v_spaet + (SELECT count(*) FROM finance.recurring_payment_skips k WHERE k.recurring_payment_id = ANY (v_neue));
      INSERT INTO finance.card_payments (root_id, account_id, status, answered_at) SELECT x, a, 'yes', now() FROM unnest(v_neue) x;
      PERFORM finance.fn_card_payment_begin(a, v_neue);
      v_spaet := v_spaet - (SELECT count(*) FROM finance.recurring_payment_skips k WHERE k.recurring_payment_id = ANY (v_neue));
      PERFORM finance.fn_card_bill_book(v_st, n::int - 1, jsonb_build_array(e->'low'->0)) FROM jsonb_array_elements(v_bills) WITH ORDINALITY x(e, n) WHERE jsonb_array_length(e->'low') > 0;
      v_spaet := v_spaet + (SELECT COALESCE(sum(jsonb_array_length(e->'payments')), 0) FROM finance.bank_statements s, jsonb_array_elements(s.card_bills) e WHERE s.id = v_st)
                         - (SELECT COALESCE(sum(jsonb_array_length(e->'payments')), 0) FROM jsonb_array_elements(v_bills) e);
      IF finance.fn_get_balance(a) <> v_stand OR EXISTS (SELECT 1 FROM finance.bank_statements s, jsonb_array_elements(s.card_bills) e WHERE s.id = v_st AND e->>'status' = 'yes'
             AND (e->>'rest')::numeric <> (e->>'amount')::numeric - (SELECT COALESCE(sum((q->>'amount')::numeric), 0) FROM jsonb_array_elements(e->'payments') q))
         OR (SELECT COALESCE(sum(t.amount), 0) FROM finance.transactions t WHERE t.bank_statement_id = v_st) IS DISTINCT FROM COALESCE((SELECT sum((x->>'amount')::numeric) FROM jsonb_array_elements(l) x), 0) THEN
        RAISE EXCEPTION 'FAIL [D4 % %]: % / %', i, mon, l, pg_temp.bild(a); END IF;
      PERFORM pg_temp.undo(a);
      DELETE FROM finance.card_payments c WHERE c.root_id = ANY (v_neue);
      IF pg_temp.bild(a) IS DISTINCT FROM v0 THEN RAISE EXCEPTION 'FAIL [D1 % %]: % / % / %', i, mon, l, v0, pg_temp.bild(a); END IF;
      UPDATE finance.card_bill_senders SET status = 'asked', answered_at = NULL WHERE account_id = a AND status = 'yes';
      IF FOUND THEN
        PERFORM pg_temp.run(a, v_ps, v_pe, l);
        v_rand := EXISTS (SELECT 1 FROM finance.bank_statements s, jsonb_array_elements(s.skipped) x WHERE s.account_id = a AND s.period_end = v_pe AND finance.fn_card_payment_marked((x->>'recurring_payment_id')::int));
        UPDATE finance.card_bill_senders SET status = 'yes', answered_at = now() WHERE account_id = a;
        v_neu := v_neu + jsonb_array_length(finance.fn_card_bill_confirm(a));
        IF NOT v_rand AND pg_temp.bild(a) IS DISTINCT FROM v1 THEN RAISE EXCEPTION 'FAIL [D5 % %]: % / % / %', i, mon, l, v1, pg_temp.bild(a); END IF;
        PERFORM pg_temp.undo(a);
      END IF;
      PERFORM pg_temp.run(a, v_ps, v_pe, l);
      IF pg_temp.bild(a) IS DISTINCT FROM v1 THEN RAISE EXCEPTION 'FAIL [D2 % %]: % / % / %', i, mon, l, v1, pg_temp.bild(a); END IF;
    END LOOP;
    RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END; END LOOP;
  IF v_voll < 30 OR v_niedrig < 3 OR v_spaet < 5 OR v_neu < 30 THEN RAISE EXCEPTION 'FAIL [zu wenig Faelle]: abgehakt %, zu niedrig %, spaeter %, neuer Absender %', v_voll, v_niedrig, v_spaet, v_neu; END IF;
  RAISE NOTICE 'PASS [D1-D5, abgehakt %, zu niedrig %, spaeter %, neuer Absender %]', v_voll, v_niedrig, v_spaet, v_neu;
END $$;
ROLLBACK;
