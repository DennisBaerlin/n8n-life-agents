-- tests/db/finance/test_prop_booking_reanchor_vs_fresh.sql
-- Eigenschafts-Test: ein spaet angelegtes Konto, das fn_setup_reanchor auf den Dateianfang umstellt, liest sich wie
-- ein Konto, das gleich vom Dateianfang angelegt wurde (Saldo, Stichtag, Buchungen, Vorschau der Datei).
--   R1 Saldo, opening_balance_date und Buchungsliste sind gleich; Rueckgabe balance = gelesener Saldo
--   R2 fn_statement_prepare liest die Datei danach fuer beide gleich (Betraege)
--   Mehrere Anfangsstaende, auch 0 (ohne Eroeffnungsbuchung). Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.row(p_d date, p_typ text, p_in text, p_out text, p_bal text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $f$
    SELECT jsonb_build_array(to_char(p_d, 'FMMM/FMDD/YYYY'), p_typ, p_in, p_out, p_bal);
$f$;
CREATE FUNCTION pg_temp.sig(p_acct int) RETURNS text LANGUAGE sql AS $f$
  SELECT concat_ws('|', finance.fn_get_balance(p_acct)::numeric(12,2),
    (SELECT opening_balance_date FROM finance.accounts WHERE id = p_acct),
    (SELECT coalesce(string_agg(category::text || ':' || amount || '@' || transaction_date, ',' ORDER BY transaction_date, amount), '-')
       FROM finance.transactions WHERE account_id = p_acct));
$f$;

DO $$
DECLARE
    ps DATE := date_trunc('month', current_date - 45)::date;
    pe DATE := (date_trunc('month', current_date - 45) + interval '1 month - 1 day')::date;
    v_open NUMERIC; v_late NUMERIC; v_tbl JSONB; v_r JSONB; v_fresh INT; v_acct INT; v_sig TEXT; v_prev JSONB; v_n INT := 0;
BEGIN
  FOR v_open, v_late IN SELECT * FROM (VALUES (260.00, 291.40), (0.00, 44.00), (1875.35, 1.00)) t(a, b) LOOP
    v_n := v_n + 1;
    v_tbl := jsonb_build_object('rows', jsonb_build_array(
        jsonb_build_array('Test Person', '', '', 'Summary', ''),
        jsonb_build_array(to_char(ps, 'FMMM/FMDD/YYYY') || '-' || to_char(pe, 'FMMM/FMDD/YYYY'), '', '', 'Opening', v_open::text),
        jsonb_build_array('', '', '', 'Payments in', '9'),
        jsonb_build_array('', '', '', 'Payments out', '0'),
        jsonb_build_array('', '', '', 'Closing', (v_open + 9)::text),
        jsonb_build_array(), jsonb_build_array('All Goals'),
        jsonb_build_array('Date', 'Payment type', 'In', 'Out', 'Balance'),
        pg_temp.row(ps, 'Go & Grow returns', '4', '', (v_open + 4)::text),
        pg_temp.row(ps + 6, 'Go & Grow returns', '5', '', (v_open + 9)::text)));

    -- Soll: frisch mit der Karte aus der Datei
    BEGIN
      v_r := finance.fn_setup_begin(jsonb_build_object('chat_id', 'prf' || v_n, 'file_id', 'f', 'table', v_tbl));
      IF v_r->>'phase' IS DISTINCT FROM 'cash_account' THEN RAISE EXCEPTION 'FAIL R setup frisch: %', v_r; END IF;
      v_fresh := (finance.fn_create_account(v_r->'card'->'params')->>'account_id')::int;
      v_sig := pg_temp.sig(v_fresh);
      v_prev := finance.fn_statement_prepare(jsonb_build_object('source', 'file', 'table', v_tbl));
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
    -- Ist: Konto mit spaeterem Stand, dann umstellen
    BEGIN
      v_acct := (finance.fn_create_account(jsonb_build_object('name','__prop_ra_'||v_n||'__','account_type','p2p','bank','Bondora',
        'currency','EUR','opening_balance', v_late))->>'account_id')::int;
      v_r := finance.fn_setup_begin(jsonb_build_object('chat_id', 'prl' || v_n, 'file_id', 'f', 'table', v_tbl));
      IF v_r->>'phase' IS DISTINCT FROM 'reanchor' THEN RAISE EXCEPTION 'FAIL R setup umstellen: %', v_r; END IF;
      v_r := finance.fn_setup_reanchor(jsonb_build_object('chat_id', 'prl' || v_n, 'table', v_tbl));
      IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'account_id')::int <> v_acct THEN RAISE EXCEPTION 'FAIL R reanchor: %', v_r; END IF;
      IF coalesce((v_r->>'balance')::numeric, 0) <> coalesce(finance.fn_get_balance(v_acct), 0) THEN
        RAISE EXCEPTION 'FAIL R1 Rueckgabe-Saldo: % / %', v_r->>'balance', finance.fn_get_balance(v_acct); END IF;
      IF pg_temp.sig(v_acct) IS DISTINCT FROM v_sig THEN
        RAISE EXCEPTION 'FAIL R1 [Start % spaet %]: umgestellt % frisch %', v_open, v_late, pg_temp.sig(v_acct), v_sig; END IF;
      v_r := finance.fn_statement_prepare(jsonb_build_object('source', 'file', 'table', v_tbl));
      IF (v_r->>'ok') IS DISTINCT FROM (v_prev->>'ok') OR (v_r->>'lump') IS DISTINCT FROM (v_prev->>'lump')
         OR (v_r->>'interest_correction') IS DISTINCT FROM (v_prev->>'interest_correction') OR (v_r->>'code') IS DISTINCT FROM (v_prev->>'code') THEN
        RAISE EXCEPTION 'FAIL R2 [Start %]: % frisch %', v_open, v_r, v_prev; END IF;
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;

  RAISE NOTICE 'PASS prop booking reanchor vs fresh [% Dateien]', v_n;
END $$;

ROLLBACK;
