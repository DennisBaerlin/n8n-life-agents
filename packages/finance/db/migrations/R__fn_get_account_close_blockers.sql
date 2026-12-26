-- ============================================================
-- fn_get_account_close_blockers (READ) -- was das Schliessen eines Kontos verhindert
--   Die eine Adresse fuer die HITL-Vorpruefung in tool_close_account (read-only, Tool-Cred finance_rw; auch unter
--   finance_ro lesbar; vor der Bestaetigungskarte) und den Guard in fn_close_account. Ein Konto mit Guthaben
--   schliessen liesse das Geld aus dem Vermoegen verschwinden (Views zaehlen nur aktive Konten), und laufende
--   Dauerauftraege feuerten danach taeglich den Closed-Konto-Trigger (Owner-Alarm).
--   Eingabe: p_account_id.
--   Blocker-Arten (kind): balance (Saldo <> 0) · settlement_for_depot (Verrechnungskonto aktiver Depots bzw. P2P-Konten) ·
--   depot_holdings (Depot mit Bestand; ein Depot-Saldo ist immer 0) · savings_plans (aktive/pausierte Sparplaene
--   auf dem Depot) · savings_goals (Geld aktiver Ziele, das hier vorgemerkt ist, savings_goal_account_share > 0, auch ohne
--   Saldo: am geschlossenen Konto zaehlte es sonst weiter als gespart) · loans (aktiver/pausierter Kredit mit diesem Konto als Kredit- oder Belastungskonto) ·
--   recurring_payments (Dauerauftraege mit diesem Konto als Quelle/Ziel, die noch laufen koennen -- status
--   active/paused und valid_to offen oder in der Zukunft, auch kuenftige und pausierte -- oder schon beendet
--   sind, aber noch eine offene Rate im Erinnerungsfenster haben; sonst greift spaeter der Closed-Konto-Trigger).
--   Ausnahme: die eigene Gebuehr des Kontos (Kette von accounts.fee_recurring_payment_id) sperrt nicht, solange keine Rate
--   offen ist -- fn_close_account beendet sie mit; sie steht als fee_ends {recurring_payment_id (Kopf), name} in der
--   Rueckgabe (Zeile der Schliess-Karte). Eine offene Rate der Gebuehr sperrt wie bei jeder Zahlung.
--   Rueckgabe: {blocked, blockers:[{kind, ...details}], reason (EN, fuer den Nutzer erklaerbar; NULL ohne Blocker),
--   fee_ends (nur mit laufender eigener Gebuehr)}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_get_account_close_blockers(p_account_id int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_bal      NUMERIC;
    v_ccy      TEXT;
    v_blockers JSONB := '[]'::jsonb;
    v_cnt      INT;
    v_names    JSONB;
    v_fee      INT;
    v_fee_run  BOOLEAN;
    v_fee_open BOOLEAN;
BEGIN
    SELECT a.fee_recurring_payment_id INTO v_fee FROM finance.accounts a WHERE a.id = p_account_id;
    SELECT bool_or(r.status IN ('active', 'paused') AND (r.valid_to IS NULL OR r.valid_to > GREATEST(CURRENT_DATE, r.valid_from))),
           bool_or(EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(CURRENT_DATE) o WHERE o.recurring_payment_id = r.id))
      INTO v_fee_run, v_fee_open
      FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_fee));

    SELECT COALESCE(b.balance, 0), a.currency INTO v_bal, v_ccy
    FROM finance.accounts a
    LEFT JOIN finance.account_balances b ON b.account_id = a.id
    WHERE a.id = p_account_id;

    IF v_bal <> 0 THEN
        v_blockers := v_blockers || jsonb_build_object('kind', 'balance', 'balance', v_bal, 'currency', v_ccy);
    END IF;

    SELECT count(*) INTO v_cnt FROM finance.accounts
    WHERE settlement_account_id = p_account_id AND status = 'active';
    IF v_cnt > 0 THEN
        v_blockers := v_blockers || jsonb_build_object('kind', 'settlement_for_depot', 'depot_count', v_cnt);
    END IF;

    SELECT count(*) INTO v_cnt FROM finance.depot_holdings WHERE account_id = p_account_id AND shares > 0;
    IF v_cnt > 0 THEN
        v_blockers := v_blockers || jsonb_build_object('kind', 'depot_holdings', 'holding_count', v_cnt);
    END IF;

    SELECT jsonb_agg(name ORDER BY name) INTO v_names FROM finance.savings_plans
    WHERE depot_id = p_account_id AND status IN ('active', 'paused');   -- pausiert kann wieder anlaufen
    IF v_names IS NOT NULL THEN
        v_blockers := v_blockers || jsonb_build_object('kind', 'savings_plans', 'names', v_names);
    END IF;

    SELECT jsonb_agg(g.name ORDER BY g.name) INTO v_names
    FROM finance.savings_goal_account_share s JOIN finance.savings_goals g ON g.id = s.goal_id
    WHERE s.account_id = p_account_id AND s.goal_status = 'active' AND round(COALESCE(s.share_native, s.share_eur), 2) > 0;
    IF v_names IS NOT NULL THEN
        v_blockers := v_blockers || jsonb_build_object('kind', 'savings_goals', 'names', v_names);
    END IF;

    SELECT jsonb_agg(name ORDER BY name) INTO v_names FROM finance.loans
    WHERE (loan_account_id = p_account_id OR debit_account_id = p_account_id)
      AND status IN ('active', 'paused');
    IF v_names IS NOT NULL THEN
        v_blockers := v_blockers || jsonb_build_object('kind', 'loans', 'names', v_names);
    END IF;

    SELECT jsonb_agg(name ORDER BY name) INTO v_names FROM finance.recurring_payments r
    WHERE (r.account_id = p_account_id OR r.target_account_id = p_account_id
           OR (r.id IN (SELECT finance.fn_recurring_lineage(v_fee)) AND v_fee_open))
      AND (v_fee IS NULL OR v_fee_open OR r.id NOT IN (SELECT finance.fn_recurring_lineage(v_fee)))
      AND (   (r.status IN ('active', 'paused') AND (r.valid_to IS NULL OR r.valid_to > GREATEST(CURRENT_DATE, r.valid_from)))   -- leeres Glied laeuft nie
           OR EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(CURRENT_DATE) o   -- beendet, Rate aber noch offen
                      WHERE o.recurring_payment_id = r.id));
    IF v_names IS NOT NULL THEN
        v_blockers := v_blockers || jsonb_build_object('kind', 'recurring_payments', 'names', v_names);
    END IF;

    RETURN jsonb_build_object(
        'blocked',  jsonb_array_length(v_blockers) > 0,
        'blockers', v_blockers,
        'reason',   CASE WHEN jsonb_array_length(v_blockers) = 0 THEN NULL ELSE
            'This account cannot be closed yet: '
            || (SELECT string_agg(CASE e->>'kind'
                    WHEN 'balance'              THEN 'it still holds a balance of ' || (e->>'balance') || ' ' || (e->>'currency')
                                                     || ' (transfer it out first)'
                    WHEN 'settlement_for_depot' THEN 'it is the settlement account for ' || (e->>'depot_count')
                                                     || ' active depot(s) or P2P account(s) (close or re-link them first)'
                    WHEN 'depot_holdings'       THEN 'the depot still holds ' || (e->>'holding_count') || ' position(s) (sell or move them first)'
                    WHEN 'savings_plans'        THEN 'savings plan(s) still run on it (active or paused; close them first): ' || (SELECT string_agg(x, ', ') FROM jsonb_array_elements_text(e->'names') x)
                    WHEN 'savings_goals'        THEN 'money on it is earmarked for savings goal(s): ' || (SELECT string_agg(x, ', ') FROM jsonb_array_elements_text(e->'names') x)
                                                     || ' (move it to another savings account first - direction relocate together with the money, reassign for the earmark alone - or end the goal)'
                    WHEN 'loans'                THEN 'it is used by loan(s): ' || (SELECT string_agg(x, ', ') FROM jsonb_array_elements_text(e->'names') x)
                    WHEN 'recurring_payments'   THEN 'recurring payment(s) still use it: ' || (SELECT string_agg(x, ', ') FROM jsonb_array_elements_text(e->'names') x)
                                                     || ' (end or move them first)'
                END, '; ')
                FROM jsonb_array_elements(v_blockers) e)
            || '.' END)
        || CASE WHEN v_fee_run AND NOT COALESCE(v_fee_open, false) THEN jsonb_build_object('fee_ends', jsonb_build_object(
               'recurring_payment_id', v_fee, 'name', (SELECT name FROM finance.recurring_payments WHERE id = v_fee)))
                ELSE '{}'::jsonb END;
END;
$$;
