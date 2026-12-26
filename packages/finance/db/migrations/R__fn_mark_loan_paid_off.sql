-- ============================================================
-- fn_mark_loan_paid_off (INTERNAL HELPER — not tool-facing)
--   Der eine Uebergang "Kredit abbezahlt": loans.status='paid_off' (umgeschuldet: 'refinanced' + replaced_by_loan_id) + die ganze Raten-Kette endet (status='paused',
--   valid_to = p_end; ein frueheres vertragliches Ende bleibt; nach einer Ratenaenderung mit kuenftigem Stichtag
--   liefe sonst ein Glied weiter). Der Vorzustand landet in loans.settled_from (status, chain = [{id, status, valid_to}]
--   je Glied, paid_off_on) -> fn_loan_reopen stellt ihn exakt her, sobald wieder Restschuld besteht.
--   Vorzustand 'refinanced' (Schuld stand noch) wird als 'paused' gemerkt: Nach einem Storno zaehlt sie, Raten laufen nicht ungefragt an.
--   Eingabe: p_loan_id, p_end (beide Pflicht), p_replaced_by (neuer Kredit bei einer Umschuldung). Rueckgabe: void; RAISE bei unbekanntem Kredit.
--   Gerufen von fn_settle_loan (p_end = Abloesedatum) und fn_book_loan_payment (p_end = Tag nach der letzten Rate).
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_mark_loan_paid_off(int, date);
CREATE OR REPLACE FUNCTION finance.fn_mark_loan_paid_off(p_loan_id int, p_end date, p_replaced_by int DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_loan finance.loans%ROWTYPE;
BEGIN
    SELECT * INTO v_loan FROM finance.loans WHERE id = p_loan_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Loan % not found.', p_loan_id;
    END IF;

    UPDATE finance.loans
    SET status = CASE WHEN p_replaced_by IS NULL THEN 'paid_off' ELSE 'refinanced' END::finance.loan_status,
        replaced_by_loan_id = p_replaced_by,
        settled_from = jsonb_build_object(
            'status',      CASE WHEN v_loan.status = 'refinanced' THEN 'paused' ELSE v_loan.status::text END,
            'chain',       COALESCE((SELECT jsonb_agg(jsonb_build_object('id', r.id, 'status', r.status, 'valid_to', r.valid_to)
                                                      ORDER BY r.id)
                                     FROM finance.recurring_payments r
                                     WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_loan.recurring_payment_id))),
                                    '[]'::jsonb),
            'paid_off_on', p_end)
    WHERE id = p_loan_id;

    -- Ende exakt p_end (auch vor valid_from eines erst spaeter beginnenden Glieds = leerer Bereich): die Rate gilt bis zum
    -- Abzahlungstag, ein frueheres vertragliches Ende bleibt.
    UPDATE finance.recurring_payments
       SET status = 'paused', valid_to = LEAST(COALESCE(valid_to, p_end), p_end)
     WHERE id IN (SELECT finance.fn_recurring_lineage(v_loan.recurring_payment_id))
       AND (valid_to IS NULL OR valid_to > p_end OR status <> 'paused');
END;
$$;

-- ============================================================
-- fn_loan_reopen (INTERNAL HELPER — not tool-facing) -- die Gegenrichtung: ein erledigter Kredit traegt wieder Restschuld
--   Jeder Kredit aus p_loans, der paid_off oder refinanced ist, einen gespeicherten Vorzustand (settled_from) hat und wieder Restschuld traegt, geht
--   exakt auf diesen Zustand zurueck: Kredit-Status, Raten-Kette mit Status + Ende je Glied (settled_from.chain; Altformat settled_from.rp_id = nur der
--   Kopf bleibt lesbar). Deckt Abloesung, letzte Rate, den Void einer frueheren Rate und die Ruecknahme eines Abgleichs nach der Abzahlung ab.
--   Eingabe: p_loans. Rueckgabe: [{loan_id, status}] der wieder geoeffneten. Gerufen von fn_loan_recompute.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_reopen(p_loans int[])
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_res JSONB;
BEGIN
    WITH pre AS (
        SELECT lo.id, lo.settled_from
        FROM finance.loans lo
        JOIN finance.account_balances b ON b.account_id = lo.loan_account_id
        WHERE lo.id = ANY(p_loans) AND lo.status IN ('paid_off', 'refinanced') AND lo.settled_from IS NOT NULL
          AND b.balance < 0
    ), l AS (
        UPDATE finance.loans lo
        SET status = (pre.settled_from->>'status')::finance.loan_status,
            settled_from = NULL, replaced_by_loan_id = NULL
        FROM pre
        WHERE lo.id = pre.id
        RETURNING lo.id, lo.status
    ), r AS (
        UPDATE finance.recurring_payments rp
        SET status   = (pre.settled_from->>'rp_status')::finance.payment_status,
            valid_to = (pre.settled_from->>'rp_valid_to')::date
        FROM pre
        WHERE rp.id = COALESCE((pre.settled_from->>'rp_id')::int,
                               (SELECT recurring_payment_id FROM finance.loans WHERE id = pre.id))
          AND pre.settled_from->>'rp_status' IS NOT NULL
        RETURNING rp.id
    ), rc AS (
        UPDATE finance.recurring_payments rp
        SET status   = (c->>'status')::finance.payment_status,
            valid_to = (c->>'valid_to')::date
        FROM pre, jsonb_array_elements(COALESCE(pre.settled_from->'chain', '[]'::jsonb)) c
        WHERE rp.id = (c->>'id')::int
        RETURNING rp.id
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object('loan_id', l.id, 'status', l.status) ORDER BY l.id), '[]'::jsonb)
    INTO v_res FROM l;
    RETURN v_res;
END;
$$;

-- ============================================================
-- fn_loan_replaced_refusal (READ HELPER, STABLE) -- an einem umgeschuldeten Kredit laesst sich nur die Umschuldung selbst zuruecknehmen
--   Der neue Kredit hat die Schuld uebernommen, jede andere Aenderung liesse einen Teil doppelt aufleben.
--   Eingabe: p_loans, p_ids (Buchungen, die gerade geloescht werden; ist die Umschuldung dabei, ist es erlaubt), p_then (was danach geht, fuer den Text),
--   p_account (Konto, dessen Abgleich gerade zurueckgenommen wird, sonst NULL).
--   Rueckgabe: NULL oder {ok:false, code:'loan_replaced', reason mit dem ganzen Weg: jede Buchung, die davor zurueckzunehmen ist (auch die der Kredite danach),
--   und was danach wieder einzutragen ist, sonst staende die Schuld am Ende doppelt}. Steckt die letzte Zahlung in einem bestaetigten Kontostand, muss dieser
--   Abgleich zuerst weg: Geloescht waere sie dort sonst nicht wieder zu buchen.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_replaced_refusal(p_loans int[], p_ids int[], p_then text, p_account int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_bad  RECORD;
    v_next RECORD;
BEGIN
    SELECT l.name AS old_name, n.id AS new_id, n.name AS new_name, s.id AS refi_id, s.transaction_date AS refi_day INTO v_bad
      FROM finance.loans l
      JOIN finance.loans n ON n.id = l.replaced_by_loan_id
      LEFT JOIN LATERAL (SELECT t.id, t.transaction_date FROM finance.transactions t WHERE t.loan_id = l.id AND t.account_id = l.loan_account_id AND t.category = 'settlement'
                            AND NOT EXISTS (SELECT 1 FROM finance.transactions x WHERE x.group_id = t.group_id AND x.id <> t.id)
                          ORDER BY t.id DESC LIMIT 1) s ON true
     WHERE l.id = ANY (p_loans) AND s.id IS NOT NULL AND s.id <> ALL (p_ids)   -- NULL <> ALL (leer) waere wahr
     LIMIT 1;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    -- die Kredite danach, soweit auch sie zu Ende sind
    WITH RECURSIVE k AS (
        SELECT n.id, n.name, n.loan_account_id, n.replaced_by_loan_id, 1 AS d FROM finance.loans n WHERE n.id = v_bad.new_id
        UNION ALL
        SELECT n.id, n.name, n.loan_account_id, n.replaced_by_loan_id, k.d + 1 FROM k JOIN finance.loans n ON n.id = k.replaced_by_loan_id
    ), c AS (
        SELECT k.*, finance.fn_loan_closed_by(k.id) AS closed_by FROM k
    )
    SELECT string_agg('"' || c.name || '" was itself ' || c.closed_by, ', ' ORDER BY c.d) AS steps, max(m.label) AS confirmed INTO v_next
      FROM c
      LEFT JOIN LATERAL (
          SELECT finance.fn_account_label_of(m.account_id) AS label
            FROM (SELECT x.group_id FROM finance.transactions x WHERE x.account_id = c.loan_account_id AND x.amount > 0 AND x.category IN ('principal', 'settlement')
                   ORDER BY x.id DESC LIMIT 1) t
            JOIN finance.transactions m ON m.group_id = t.group_id AND m.account_id <> c.loan_account_id
           WHERE m.account_id IS DISTINCT FROM p_account AND finance.fn_reconciled_reason(m.account_id, m.transaction_date) IS NOT NULL
             AND NOT EXISTS (SELECT 1 FROM finance.transactions o WHERE o.group_id = t.group_id AND o.category = 'balance_offset')
           LIMIT 1) m ON true
     WHERE c.closed_by IS NOT NULL;
    RETURN jsonb_build_object('ok', false, 'code', 'loan_replaced',
        'reason', 'The loan "' || v_bad.old_name || '" was refinanced, "' || v_bad.new_name || '" '
               || COALESCE('took over its debt. ' || v_next.steps || '. Void these bookings one by one, from last to first, then the refinancing of "' || v_bad.old_name || '" ',
                           'carries its debt now. Void the refinancing first ')
               || '(transaction id ' || v_bad.refi_id || '), then ' || p_then || ', correct the old loan if needed, then record '
               || CASE WHEN v_next.steps IS NULL THEN 'the refinancing again' ELSE 'the voided bookings again, first the refinancing of "' || v_bad.old_name || '"' END
               || ' (tool_settle_loan with new_loan_name "' || v_bad.new_name || '", settlement_date ' || v_bad.refi_day || ').'
               || COALESCE(' The last payment is part of the confirmed balance of "' || v_next.confirmed || '": before you void it, take back that account''s reconciliations '
                           || 'from its day on, newest first (tool_void_bank_statement), and confirm the balance again at the end.', '')
               || ' Tell the user all steps before you start.');
END;
$$;
