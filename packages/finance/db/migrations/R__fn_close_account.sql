-- ============================================================
-- fn_close_account (ATOMIC WRITE)
--   Setzt Kontostatus auf 'closed'. Danach blockiert
--   trg_finance_reject_closed_account jeden neuen INSERT auf dieses Konto.
--   Eingabe jsonb: account_id, closure_date (optional, leer = heute, core.fn_today; relative Angaben wie "yesterday"
--   loest core.fn_resolve_input_dates auf), notes (optional).
--   Guard: fn_get_account_close_blockers (eine Adresse, auch die HITL-Vorpruefung des Tools; Blocker-Arten dort).
--   Sonst verschwaende ein Guthaben still aus dem Vermoegen.
--   Eigene Gebuehr (fee_ends aus fn_get_account_close_blockers): ihre Kette endet am Schliess-Tag (fn_end_recurring_chain,
--   halboffen: am Schliess-Tag selbst ist keine Rate mehr faellig).
--   Rueckgabe: Erfolg -> {ok:true, account_id, status, effective:{closure_date}, fee_ended:{recurring_payment_id, name, valid_to}
--   nur mit Gebuehr} (Datum fuer die Karte). Korrigierbar
--   (Blocker vorhanden) -> {ok:false, code:'invalid_date'} bzw. {ok:false, reason, blockers, depot_count} ohne Write
--   (kein RAISE -> kein Owner-Alert). RAISE nur fuer echte Ausnahmen (not-found / already-closed -> vom Tool-Resolve
--   (active_only) schon abgefangen).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_close_account(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account     finance.accounts%ROWTYPE;
    v_blk         JSONB;
    v_date        DATE;
    v_dates       JSONB;
BEGIN
    -- relative Datumsangabe ("yesterday") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p, ARRAY['closure_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_date := COALESCE(NULLIF(p->>'closure_date', '')::date, core.fn_today());
    SELECT * INTO v_account FROM finance.accounts WHERE id = (p->>'account_id')::int;

    IF v_account.id IS NULL THEN
        RAISE EXCEPTION 'Account % not found.', p->>'account_id';
    END IF;
    IF v_account.status = 'closed' THEN
        RAISE EXCEPTION 'Account % is already closed.', v_account.id;
    END IF;

    -- Korrigierbar: irgendein Blocker (Saldo, Depot, Sparplan, Kredit, Dauerauftrag) -> {ok:false} ohne Write.
    v_blk := finance.fn_get_account_close_blockers(v_account.id);
    IF (v_blk->>'blocked')::boolean THEN
        RETURN jsonb_build_object('ok', false,
            'reason',      v_blk->>'reason',
            'blockers',    v_blk->'blockers',
            'depot_count', COALESCE((SELECT (e->>'depot_count')::int FROM jsonb_array_elements(v_blk->'blockers') e
                                     WHERE e->>'kind' = 'settlement_for_depot'), 0));
    END IF;

    IF v_blk ? 'fee_ends' THEN
        PERFORM finance.fn_end_recurring_chain((v_blk->'fee_ends'->>'recurring_payment_id')::int, v_date);
    END IF;

    UPDATE finance.accounts
    SET status = 'closed',
        notes  = CASE
            WHEN NULLIF(p->>'notes', '') IS NOT NULL
            THEN COALESCE(notes || E'\n', '') || '[Geschlossen ' || v_date::text || ': ' || (p->>'notes') || ']'
            ELSE COALESCE(notes || E'\n', '') || '[Geschlossen ' || v_date::text || ']'
        END
    WHERE id = v_account.id;

    RETURN jsonb_build_object('ok', true, 'account_id', v_account.id, 'status', 'closed',
        'effective', (v_dates->'resolved') || jsonb_build_object('closure_date', v_date))
        || CASE WHEN v_blk ? 'fee_ends' THEN jsonb_build_object('fee_ended', (v_blk->'fee_ends') || jsonb_build_object('valid_to', v_date))
                ELSE '{}'::jsonb END;
END;
$$;
