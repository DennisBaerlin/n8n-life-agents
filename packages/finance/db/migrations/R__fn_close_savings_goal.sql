-- ============================================================
-- fn_close_savings_goal (ATOMIC WRITE) -- Smart-Close (analog fn_close_savings_plan)
--   Zwei distinkte Abschluss-Ausgaenge (erreicht != ausgegeben), gesteuert ueber den Input `outcome`
--   ('completed' | 'cancelled', Default 'cancelled'):
--     * erfuellt (outcome='completed'): das Geld wurde ausgegeben -> die Reserve ist real entnommen.
--       Guard: completed nur wenn die Reserve ~0 ist (savings_goal_progress.current_amount, |.| <= 0.01)
--       oder `force`=true ("trotz Restbetrag schliessen"). Completion gibt die Reserve nicht selbst frei
--       (sie ist da schon ausgegeben). Sonst {ok:false} (kein stilles Auto-Freigeben zweckgebundenen Gelds).
--     * abgebrochen (outcome='cancelled'): das Ziel wird verworfen -> die Zuordnungen werden frei, der
--       freigewordene Betrag ist reassignbar. Bestand bleibt immer (RESTRICT, hier nie beruehrt).
--
--   Zaehlt Transaktionen mit recurring_payment_id in der Vorgaenger-Kette der Rate (nach einer
--   Reaktivierung liegt die Historie auf der alten rp) oder savings_goal_id = goal.id
--   (getaggte Einmal-/Entnahme-/Umschicht-Tx ohne Rate-rp zaehlen ebenfalls) oder Journal-Zeilen echter
--   Geldbewegungen (sparplan_buy/derisk/void oder source_tx_id, also auch nach Abbrechen und Wieder-Oeffnen); bei outcome='completed' auch reine Zuordnungen (manual,
--   Erfuellungs-Historie). Ohne jede Tx/Zeile -> Hard-DELETE.
--   v_tx_count = 0 -> Hard-DELETE: Sparziel + ggf. verknuepfte RP. Das Reserve-Journal geht per ON DELETE
--     CASCADE (savings_goal_id) automatisch mit; transactions.savings_goal_id + savings_plans.savings_goal_id
--     per ON DELETE SET NULL (die Buchungen/Sparplaene selbst bleiben, nur die Zuordnung faellt). FK-Reihenfolge:
--     Goal zuerst (FK goal->rp), dann RP.
--   v_tx_count > 0 -> Soft-Close: goal.status=outcome; RP.status='paused' + valid_to=CURRENT_DATE (Sparrate
--     endet im Cashflow, Historie bleibt). Bei outcome='cancelled' zusaetzlich: die getaggten Cash-Buchungen
--     werden freigegeben (transactions.savings_goal_id SET NULL = Historie bleibt, Euros reassignbar) und die
--     verknuepften Sparplaene entkoppelt (savings_plans.savings_goal_id SET NULL). Vorher haelt je geloester Buchung eine
--     Journal-Zeile (kind manual, source_tx_id) ihren Betrag fest: sonst verloere das Ziel beim Wieder-Oeffnen das gebuchte
--     Geld, und ein Storno der Buchung nimmt ihn wieder heraus (fn_void_goal_reserve). Alle Glieder der Raten-Kette werden
--     paused, sonst zaehlte fn_savings_goal_expected ein frueheres nach dem Oeffnen weiter. Bei outcome='completed'
--     bleiben Tags/Sparplaene als Erfuellungs-Historie ("dahin ging das Geld"). Vorhandene Zeilen des append-only
--     Reserve-Journals aendert der Soft-Close nie; der status<>'active'-Filter der Deckungs-Views
--     schliesst die Reserve eines geschlossenen Ziels ohnehin aus.
--     Soft-Close haengt an eine offene Risiko-Entscheidung (letzter Eintrag accept in savings_goal_risk_decisions) einen
--     revoke an; Hard-DELETE nimmt die Eintraege per CASCADE mit.
--   Eingabe jsonb: savings_goal_name, outcome (opt, Default 'cancelled'; anderer Wert -> {ok:false}), force (opt bool, Default false).
--   Rueckgabe: {ok:true, action:'deleted'|'closed', status, tx_count, card_lines (lief die Rate noch: fn_bank_note_recorded
--   'bank_stop', der Dauerauftrag bei der Bank steht weiter; sonst leer)} | {ok:false, reason, current_amount} (Restreserve)
--   | {ok:false, code:'not_found'|'ambiguous', reason, candidates}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_close_savings_goal(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_name      TEXT := p->>'savings_goal_name';
    v_completed BOOLEAN := lower(COALESCE(NULLIF(btrim(p->>'outcome'), ''), 'cancelled')) = 'completed';
    v_force     BOOLEAN := COALESCE(NULLIF(p->>'force', '')::boolean, false);
    v_status    finance.goal_status;
    v_goal      finance.savings_goals%ROWTYPE;
    v_resolve   RECORD;
    v_tx_count  INT;
    v_current   NUMERIC;
    v_chain     INT[];
    v_note      JSONB := '[]'::jsonb;
BEGIN
    -- ein Tippfehler ("complete") galt sonst still als 'cancelled': Zuordnungen frei, Rate beendet
    IF lower(COALESCE(NULLIF(btrim(p->>'outcome'), ''), 'cancelled')) NOT IN ('completed', 'cancelled') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Unknown outcome "' || (p->>'outcome') || '" - use completed (the money was spent on the goal) or cancelled (the goal is dropped).');
    END IF;
    SELECT r.id, r.hit_count, r.candidates INTO v_resolve
    FROM finance.fn_resolve_savings_goal(v_name, NULL) r;   -- das laufende vor einem alten gleichen Namens

    IF v_resolve.hit_count = 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'not_found',
            'reason', 'Savings goal "' || COALESCE(v_name, '') || '" not found - ask the user for the exact name.', 'candidates', '[]'::jsonb);
    END IF;
    IF v_resolve.hit_count > 1 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'ambiguous',
            'reason', 'Multiple savings goals match "' || v_name || '" - ask the user which one (candidates).', 'candidates', v_resolve.candidates);
    END IF;

    SELECT * INTO v_goal FROM finance.savings_goals WHERE id = v_resolve.id;
    v_status := CASE WHEN v_completed THEN 'completed' ELSE 'cancelled' END::finance.goal_status;

    -- Erfuellt-Gate: completed nur wenn die Reserve ~0 ist (real ausgegeben) oder force. Sonst {ok:false}
    -- (kein stilles Auto-Freigeben des reservierten, aber noch nicht verwendeten Betrags).
    IF v_completed AND NOT v_force THEN
        SELECT current_amount INTO v_current FROM finance.savings_goal_progress WHERE id = v_goal.id;
        v_current := COALESCE(v_current, 0);
        IF abs(v_current) > 0.01 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Goal "' || v_goal.name || '" still holds a reserve of '
                       || to_char(v_current, 'FM999999990D00') || ' that has not been spent. Withdraw/spend it '
                       || 'first (then it completes), or confirm closing despite the remaining balance.',
                'current_amount', v_current);
        END IF;
    END IF;

    -- Rate-Tx und getaggte Reserve-Bewegungen zaehlen. Bei recurring_payment_id IS NULL faellt der erste Zweig auf
    -- false -> nur der savings_goal_id-Zweig zaehlt.
    -- COUNT zaehlt Zeilen: die Raten-Haben-Tx traegt beide Felder -> wird einmal gezaehlt (keine Doppelzaehlung).
    -- Zaehlregel im Kopf; Sparplan-Kaeufe tragen kein Ziel-Tag, daher die Journal-Zeilen als zweite Quelle.
    v_chain := ARRAY(SELECT finance.fn_recurring_lineage(v_goal.recurring_payment_id));
    SELECT COUNT(*) INTO v_tx_count
    FROM finance.transactions
    WHERE recurring_payment_id = ANY(v_chain)
       OR savings_goal_id = v_goal.id;
    v_tx_count := v_tx_count + (SELECT COUNT(*) FROM finance.savings_goal_reserve_entries
                                WHERE savings_goal_id = v_goal.id AND (kind <> 'manual' OR source_tx_id IS NOT NULL OR v_completed));

    -- Rate beenden, auch vor dem Hard-DELETE: die Bank-Notiz liest die Kette (wie fn_close_savings_plan)
    IF v_goal.recurring_payment_id IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM finance.recurring_payments r WHERE r.id = ANY(v_chain) AND r.status = 'active'
                      AND (r.valid_to IS NULL OR r.valid_to > GREATEST(CURRENT_DATE, r.valid_from))) THEN
            PERFORM finance.fn_end_recurring_chain(v_goal.recurring_payment_id, CURRENT_DATE);
            v_note := finance.fn_bank_note_recorded(v_goal.recurring_payment_id, 'bank_stop');
        ELSE
            PERFORM finance.fn_end_recurring_chain(v_goal.recurring_payment_id, CURRENT_DATE);
        END IF;
    END IF;

    IF v_tx_count = 0 THEN
        -- Hard-DELETE: erst Goal (Journal CASCADE; tags/plans SET NULL; FK goal->rp), dann alle Ketten-rps
        DELETE FROM finance.savings_goals WHERE id = v_goal.id;
        DELETE FROM finance.recurring_payments WHERE id = ANY(v_chain);

        RETURN jsonb_build_object('ok', true, 'action', 'deleted', 'status', v_status::text, 'tx_count', 0, 'card_lines', v_note);
    ELSE
        -- Soft-Close: Ziel auf completed/cancelled; die Rate ist oben schon beendet
        UPDATE finance.savings_goals
        SET status = v_status
        WHERE id = v_goal.id;

        -- Abgebrochen: Zuordnungen freigeben, ihr Betrag bleibt je Buchung im Journal (Regel im Kopf).
        IF NOT v_completed THEN
            INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, currency, value_date, source_tx_id, kind)
            SELECT v_goal.id, t.account_id, t.amount, a.currency, t.transaction_date, t.id, 'manual'
            FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id
            WHERE t.savings_goal_id = v_goal.id AND t.amount <> 0
            ORDER BY t.id;
            UPDATE finance.recurring_payments SET status = 'paused' WHERE id = ANY(v_chain);
            UPDATE finance.transactions SET savings_goal_id = NULL WHERE savings_goal_id = v_goal.id;
            UPDATE finance.savings_plans SET savings_goal_id = NULL WHERE savings_goal_id = v_goal.id;
        END IF;

        -- Bewusste Risiko-Entscheidung endet mit dem Ziel: ein offener accept bekommt einen revoke, damit ein
        -- wieder geoeffnetes Ziel neu fragt (append-only, nie loeschen).
        IF (SELECT d.event FROM finance.savings_goal_risk_decisions d WHERE d.savings_goal_id = v_goal.id
             ORDER BY d.decided_at DESC, d.id DESC LIMIT 1) = 'accept' THEN
            INSERT INTO finance.savings_goal_risk_decisions (savings_goal_id, event) VALUES (v_goal.id, 'revoke');
        END IF;

        RETURN jsonb_build_object('ok', true, 'action', 'closed', 'status', v_status::text, 'tx_count', v_tx_count, 'card_lines', v_note);
    END IF;
END;
$$;
