-- ============================================================
-- fn_statement_redate (ATOMIC WRITE, Schritt von fn_apply_bank_statement) -- Buchungen aufs Datum legen, das zum Auszug passt
--   Schon gebuchte Zahlung mit Datum nach dem Auszugsende (already_booked) -> Ist-Datum laut Auszug, alle Beine der Gruppe; beim
--   Ad-hoc-Uebertrag (group_id im Treffer) nur die Beine DIESES Kontos, das Partnerbein steht im Partner-Auszug. Die
--   Verschiebbarkeit prueft fn_statement_match, prepare zaehlt sie schon zum Stand am period_end.
--   Beine, die unterwegs sind (moved_legs) -> period_end + 1.
--   Eingabe: p_account, p_prep (Rueckgabe von fn_statement_prepare).
--   Rueckgabe: [{transaction_id, old, new}] -> bank_statements.redated.
--   Tests: tests/db/finance/test_prop_statement_redate_roundtrip.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_redate(p_account int, p_prep jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_end DATE := (p_prep->>'period_end')::date;
    v_new JSONB;
BEGIN
    WITH ziel AS (
        SELECT t.id, t.transaction_date AS old, (e->>'line_date')::date AS new
        FROM jsonb_array_elements(p_prep->'already_booked') e
        JOIN finance.transactions x ON x.id = (e->>'transaction_id')::int OR (x.group_id = (e->>'group_id')::uuid AND x.account_id = p_account)
        JOIN finance.transactions t ON t.id = x.id OR (e->>'group_id' IS NULL AND t.group_id = x.group_id)
        WHERE (e->>'tx_date')::date > v_end
        UNION
        SELECT t.id, t.transaction_date, v_end + 1
        FROM jsonb_array_elements(p_prep->'moved_legs') e JOIN finance.transactions t ON t.id = (e->>'transaction_id')::int
    ), neu AS (
        UPDATE finance.transactions t SET transaction_date = z.new FROM ziel z WHERE t.id = z.id AND z.old <> z.new
        RETURNING t.id, z.old, z.new
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object('transaction_id', id, 'old', old, 'new', new) ORDER BY id), '[]'::jsonb) INTO v_new FROM neu;
    RETURN v_new;
END;
$$;

-- fn_statement_redate_undo (ATOMIC WRITE, Schritt von fn_void_bank_statement): die alten Datumswerte zurueck, sonst zaehlte ein Abgleich
--   danach das Geld an einem Tag mit, an dem es noch unterwegs war. Traegt die Buchung inzwischen ein anderes Datum, bleibt es.
--   Eingabe: p_account, p_changes (bank_statements.redated), p_at (wann der Auszug gebucht wurde). Rueckgabe: NULL = zurueckgestellt,
--   sonst der Grund: das Datum wanderte ueber die Grenze eines Standes, der seither auf einem anderen Konto bestaetigt wurde, oder
--   ueber einen Split, der seither eingetragen wurde und die Buchung schon umgerechnet hat.
CREATE OR REPLACE FUNCTION finance.fn_statement_redate_undo(p_account int, p_changes jsonb, p_at timestamptz)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    v_label TEXT;
BEGIN
    SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) INTO v_label
    FROM jsonb_to_recordset(p_changes) AS c(transaction_id int, old date, new date)
    JOIN finance.transactions t ON t.id = c.transaction_id AND t.transaction_date = c.new AND t.account_id <> p_account
    JOIN finance.accounts a ON a.id = t.account_id
    WHERE (finance.fn_reconciled_reason(a.id, c.old) IS NULL) <> (finance.fn_reconciled_reason(a.id, c.new) IS NULL)
    ORDER BY a.name LIMIT 1;
    IF v_label IS NOT NULL THEN
        RETURN 'This statement moved the date of a booking shared with "' || v_label || '", whose balance was confirmed afterwards - '
               || 'take back the latest reconciliation of "' || v_label || '" first.';
    END IF;
    SELECT finance.fn_corporate_action_guard(t.holding_id, c.new)->>'reason' INTO v_label
    FROM jsonb_to_recordset(p_changes) AS c(transaction_id int, old date, new date)
    JOIN finance.transactions t ON t.id = c.transaction_id AND t.transaction_date = c.new AND t.shares IS NOT NULL
    -- stand der Split schon vor dem Auszug da, hat er die Buchung nie mitgerechnet
    JOIN finance.corporate_actions a ON a.holding_id = t.holding_id AND a.action_date = finance.fn_split_between(t.holding_id, c.new, c.old) AND a.created_at > p_at
    ORDER BY t.id LIMIT 1;
    IF v_label IS NOT NULL THEN RETURN v_label; END IF;
    UPDATE finance.transactions t SET transaction_date = c.old
    FROM jsonb_to_recordset(p_changes) AS c(transaction_id int, old date, new date)
    WHERE t.id = c.transaction_id AND t.transaction_date = c.new;
    RETURN NULL;
END;
$$;
