-- ============================================================
-- fn_void_transaction (ATOMIC WRITE) -- Hard-DELETE einer Fehlbuchung
--   Loescht eine Transaktion; die Trigger rechnen Saldo, holding.shares, holding.average_purchase_price
--   und die Kredit-Restschuld (= Saldo des Kreditkontos) danach korrekt aus den verbleibenden Zeilen neu.
--   Schreibt je geloeschter Zeile den Voll-Payload nach finance.transaction_audit (gleiche Transaktion).
--   Identifikation per transaction_id (Agent liest die letzte(n) Buchung(en) via postgres_select).
--
--   Kontext-Schutz (damit kein Entitaets-Status kaputtgeht):
--   1. Multi-Leg-Events (transfer/loan) werden mit ihrer ganzen logischen Gruppe geloescht (atomar, nie nur
--      ein Bein) -- primaer per group_id (von der Write-fn gestempelt), Fallback (loan_id, transaction_date) fuer Altdaten ohne group_id.
--   2. Oversell-Guard: wuerde das Loeschen einen Depot-Bestand negativ machen (ein spaeterer Verkauf
--      haengt am zu loeschenden Kauf), wird abgelehnt -> {ok:false}; erst die spaetere Tx voiden.
--   3. Die Holding-Zeile wird nie geloescht: der shares-Trigger setzt nur shares (ggf. 0); die Zeile
--      (inkl. ISIN) bleibt fuer Historie/spaetere Dividenden bestehen.
--   4. Sparziel-Reserve: haengt an einer geloeschten Kauf-Tx eine Reserve-Journal-Zeile
--      (source_tx_id), wird eine Gegenzeile angehaengt (fn_void_goal_reserve; delta=-original, gleiche currency/
--      value_date) -> current_amount bleibt konserviert, das Journal bleibt append-only. Wuerde die Reserve
--      (Ziel, Depot) dadurch negativ (Reserve schon freigegeben) -> {ok:false}, nichts geloescht.
--   5. Status-Ruecknahme: traegt ein abbezahlter Kredit (paid_off, Vorzustand in
--      loans.settled_from von fn_mark_loan_paid_off) nach dem Loeschen wieder Restschuld, gehen Kredit und Raten-rp
--      exakt auf den Zustand davor zurueck -- egal ob die Abloesung, die letzte Rate oder eine fruehere Rate
--      storniert wurde. Altbestand ohne settled_from (Abloesung): active, ohne Rate paused -- CHECK
--      active_needs_annuity -- und die von der Abloesung beendete Rate wieder aktiv, nur paused + valid_to =
--      Abloesedatum. Ein geloeschter Verkaufserloes
--      (real_estate.sale_tx_id) setzt die Immobilie auf active (current_value bleibt der Verkaufspreis).
--   6. Kredit-Zins: Trug eine Zahlung ohne Termin den Zins einer Rate, die danach ohne ihn gebucht wurde, traegt ihn nach dem Storno die
--      Rate (ihre Tilgung sinkt, der gezahlte Betrag bleibt; card_lines-Hinweis finance.note.loan_interest_moved). So faellt er in jeder
--      Reihenfolge einmal an, ohne die Rate stornieren zu muessen: In einem bestaetigten Zeitraum liesse sie sich nicht neu buchen.
--      Ist die Rate zu klein dafuer (nur die letzte) -> {ok:false, code:'installment_too_small'}: erst die Rate stornieren.
--   7. Kapitalmassnahme: Eine spaetere rechnet mit dem Bestand von davor -> {ok:false, code:'corporate_action_after', transaction_ids} mit dem
--      ganzen Rueckweg (fn_corporate_action_guard). Wird sie selbst storniert, kommen ISIN, Name, Kurs-Symbol und Sparplaene zurueck.
--   Eingabe jsonb: transaction_id.
--   RUECKGABE: {ok:true, deleted_count, transaction_ids, reverted_loans, reverted_real_estate,
--   accounts:[{account_id, name, balance, change}], holdings:[{holding_id, symbol, shares, avg_purchase_price}], card_lines}
--   (Name/Symbol als Handle fuer die Antwort: der Agent nennt nie interne ids).
--   avg_purchase_price = depot_holdings.average_purchase_price.
--   Post-State (ohne Zahl erfaende das Modell nach dem Void einer Bestandsuebernahme eine
--   "Gutschrift"): je beruehrtem Konto der neue Saldo und change = Saldo nachher - vorher (DB-Delta; Kauf + Gegen-
--   buchung einer Uebernahme -> 0), je beruehrter Position Stueck/Einstand nach dem Trigger. card_lines = dieselbe
--   Wirkung je Konto fuer die HITL-Karte (der Probelauf vor der Karte liefert exakt die Zahlen des echten Writes).
--   Je beruehrter Position zusaetzlich {kind:'note', value:'finance.note.void_holding_stays', params:{symbol}}; ohne
--   beruehrte Position entfaellt sie.
--   Korrigierbar (Oversell-nach-Void (holding_id, resulting_shares), Reserve wuerde negativ (savings_goal_id,
--   resulting_reserve), Bein im bestaetigten Stand eines anderen Kontos -> code partner_reconciled + account)
--   -> {ok:false}. Korrekturbuchung eines Kontoabgleichs (finance.reconciliations zeigt darauf, FK RESTRICT) ->
--   {ok:false, code:'reconciliation_booking', reconciled_at, latest, undoable, reason}: nie einzeln geloescht; der Grund
--   nennt den Rueckweg (juengster Abgleich: zuruecknehmen mit tool_void_bank_statement; aelterer: erst die spaeteren;
--   undoable false = Zeile ohne gemerkten Stand davor: ein neuer Abgleich mit dem echten Kontostand korrigiert).
--   Andere Buchung eines umgeschuldeten Kredits (replaced_by_loan_id) -> {ok:false, code:'loan_replaced'}: erst die Umschuldung stornieren;
--   ist der neue Kredit selbst schon zu Ende (fn_loan_closed_by), davor dessen Buchung.
--   Eroeffnung eines Kredits (disbursement) -> {ok:false, code:'loan_opening'}, Weg tool_delete_loan.
--   Der Probelauf reicht nur error/code an den Agenten weiter, darum steht alles im reason.
--   RAISE nur bei not-found (der Agent uebergibt eine gelesene id).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_void_transaction(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id    INT := (p->>'transaction_id')::int;
    v_tx    finance.transactions%ROWTYPE;
    v_ids   INT[];
    v_bad   RECORD;
    v_count INT;
    v_loans JSONB := '[]'::jsonb;
    v_loan_ids INT[];
    v_res   JSONB := '[]'::jsonb;
    v_before JSONB;
    v_accts  JSONB;
    v_holds  JSONB;
    v_card   JSONB;
    v_partner TEXT;
    v_rec   finance.reconciliations%ROWTYPE;
    v_last  finance.reconciliations%ROWTYPE;
    v_latest BOOLEAN;
    v_what  TEXT;
    v_rate  RECORD;  -- die Rate, deren Zins die stornierte Zahlung trug
    v_moved NUMERIC;
    v_pot   TEXT;    -- Topf, auf den die Rate eines umgezogenen Ziels weiter fliesst
BEGIN
    SELECT * INTO v_tx FROM finance.transactions WHERE id = v_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Transaction % not found.', v_id;
    END IF;

    -- 1. Logische Gruppe bestimmen (group_id, Fallback fuer Altbestand: s. Kopf Punkt 1).
    IF v_tx.group_id IS NOT NULL THEN
        SELECT array_agg(id) INTO v_ids
        FROM finance.transactions WHERE group_id = v_tx.group_id;
    ELSIF v_tx.loan_id IS NOT NULL THEN
        SELECT array_agg(id) INTO v_ids
        FROM finance.transactions
        WHERE loan_id = v_tx.loan_id AND transaction_date = v_tx.transaction_date
          AND (category = 'disbursement') = (v_tx.category = 'disbursement');   -- eine Rate am Tag der Eroeffnung bleibt eine eigene Gruppe
    ELSE
        v_ids := ARRAY[v_id];
    END IF;

    -- 1b. Partner-Schutz: ein Bein der Gruppe, das der Auszug eines anderen Kontos gestempelt hat und das auf seinem Konto
    --     schon bestaetigt ist, steckt in dessen bestaetigtem Stand (Muster fn_void_bank_statement).
    SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) INTO v_partner
    FROM finance.transactions t
    JOIN finance.bank_statements s ON s.id = t.bank_statement_id AND s.account_id <> t.account_id
    JOIN finance.accounts a ON a.id = t.account_id
    WHERE t.id = ANY(v_ids) AND finance.fn_reconciled_reason(t.account_id, t.transaction_date) IS NOT NULL
    ORDER BY a.name LIMIT 1;
    IF v_partner IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'partner_reconciled', 'account', v_partner,
            'reason', 'This booking is part of the confirmed balance of "' || v_partner || '" - '
                   || 'take back the latest statement of "' || v_partner || '" first.');
    END IF;

    -- 1c. Korrekturbuchung eines Abgleichs: Rueckweg statt Loeschen (Gesetz: FK RESTRICT, hier nur die freundliche Form).
    --     Juengster Abgleich = juengste Zeile des Kontos oder eine Zeile desselben Auszugs (Abweichung + Schluss).
    SELECT r.* INTO v_rec FROM finance.reconciliations r WHERE r.reconciliation_tx_id = ANY(v_ids) ORDER BY r.id LIMIT 1;
    IF FOUND THEN
        SELECT r.* INTO v_last FROM finance.reconciliations r WHERE r.account_id = v_rec.account_id ORDER BY r.id DESC LIMIT 1;
        v_latest := v_last.id = v_rec.id OR v_last.bank_statement_id IS NOT DISTINCT FROM v_rec.bank_statement_id
                    AND v_rec.bank_statement_id IS NOT NULL;
        SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) INTO v_partner
        FROM finance.accounts a WHERE a.id = v_rec.account_id;
        v_what := CASE WHEN v_rec.bank_statement_id IS NOT NULL THEN 'imported bank statement' ELSE 'balance reconciliation' END;
        RETURN jsonb_build_object('ok', false, 'code', 'reconciliation_booking',
            'reconciled_at', v_rec.reconciled_at, 'latest', v_latest, 'undoable', v_rec.prev_known,
            'reason', 'This is the correction booking of the ' || v_what || ' of "' || v_partner || '" confirmed on '
                   || v_rec.reconciled_at || '. A correction booking is never deleted on its own. '
                   || CASE
                        WHEN NOT v_rec.prev_known THEN
                          'That reconciliation was made before undo was possible, so it can be neither deleted nor taken back. '
                          || 'If the balance is wrong, reconcile the account again with the real current balance; that books a '
                          || 'new correction.'
                        WHEN v_latest THEN
                          'Offer to take back that reconciliation with tool_void_bank_statement: the previously confirmed '
                          || 'balance and the open payments come back, this booking disappears, and a bank statement for '
                          || 'that period can be imported again.'
                        ELSE
                          'A later reconciliation (confirmed on ' || v_last.reconciled_at || ') builds on it: take back the '
                          || 'later reconciliations first, newest first, with tool_void_bank_statement.'
                      END);
    END IF;
    v_partner := NULL;

    -- 1d. Kredit-Eroeffnung: Sie traegt die Restschuld; ohne sie bliebe ein Kredit ohne Schuld bzw. mit Guthaben stehen.
    IF EXISTS (SELECT 1 FROM finance.transactions WHERE id = ANY(v_ids) AND category = 'disbursement') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'loan_opening',
            'reason', 'This booking opened the loan "' || (SELECT name FROM finance.loans WHERE id = v_tx.loan_id) || '" and carries its debt, '
                   || 'so it is never deleted on its own. If the loan was recorded by mistake, '
                   || CASE WHEN EXISTS (SELECT 1 FROM finance.transactions
                                         WHERE loan_id = v_tx.loan_id AND category IN ('loan_payment', 'principal', 'settlement'))
                           THEN 'void its booked payments first, then delete the whole loan with tool_delete_loan.'
                           ELSE 'delete the whole loan with tool_delete_loan.' END);
    END IF;

    -- 1e. Umgeschuldeter Kredit: Seine Schuld traegt der neue. Nur die Umschuldung selbst (einziges Bein, am Kreditkonto) laesst sich
    --     stornieren; jede andere Buchung liesse einen Teil der Schuld doppelt aufleben.
    SELECT l.name AS old_name, n.name AS new_name, s.id AS refi_id, finance.fn_loan_closed_by(n.id) AS closed_by INTO v_bad
      FROM finance.loans l
      JOIN finance.loans n ON n.id = l.replaced_by_loan_id
      LEFT JOIN LATERAL (SELECT t.id FROM finance.transactions t WHERE t.loan_id = l.id AND t.account_id = l.loan_account_id AND t.category = 'settlement'
                            AND NOT EXISTS (SELECT 1 FROM finance.transactions x WHERE x.group_id = t.group_id AND x.id <> t.id)
                          ORDER BY t.id DESC LIMIT 1) s ON true
     WHERE l.id IN (SELECT loan_id FROM finance.transactions WHERE id = ANY(v_ids)) AND s.id <> ALL (v_ids)
     LIMIT 1;
    IF FOUND THEN
        RETURN jsonb_build_object('ok', false, 'code', 'loan_replaced',
            'reason', 'The loan "' || v_bad.old_name || '" was refinanced, "' || v_bad.new_name || '" '
                   || COALESCE('took over its debt and was itself ' || v_bad.closed_by || '. Void that booking first, then the refinancing of "' || v_bad.old_name || '" ',
                               'carries its debt now. Void the refinancing first ')
                   || '(transaction id ' || v_bad.refi_id || '), then this booking. Tell the user all steps before you start.');
    END IF;

    -- 1f. Traegt die Zahlung den Zins einer spaeter gebuchten Rate (Kopf Punkt 6)? Erst sperren (Reihenfolge wie fn_book_loan_payment), dann lesen.
    PERFORM 1 FROM finance.account_balances b JOIN finance.loans l ON l.loan_account_id = b.account_id WHERE l.id = v_tx.loan_id FOR UPDATE OF b;
    SELECT r.id, r.loan_id, r.recurring_due_date AS due, -r.amount AS amount, rl.id AS leg_id, a.currency,
           finance.fn_loan_period_months(r.recurring_payment_id) AS months,
           -r.amount - COALESCE(rl.amount, 0) AS interest, -x.amount - COALESCE(xl.amount, 0) AS paid INTO v_rate
      FROM finance.transactions x
      JOIN finance.loans l ON l.id = x.loan_id
      JOIN finance.accounts a ON a.id = l.loan_account_id
      LEFT JOIN finance.transactions xl ON xl.group_id = x.group_id AND xl.account_id = l.loan_account_id
      JOIN finance.transactions r ON r.loan_id = l.id AND r.category = 'loan_payment' AND r.id > x.id
       AND r.recurring_due_date = finance.fn_loan_interest_due_date(l.id, x.transaction_date, finance.fn_loan_period_months(r.recurring_payment_id))
      LEFT JOIN finance.transactions rl ON rl.group_id = r.group_id AND rl.account_id = l.loan_account_id
     WHERE x.id = ANY(v_ids) AND x.category = 'loan_payment' AND x.recurring_due_date IS NULL AND x.group_id IS NOT NULL
       AND -x.amount > COALESCE(xl.amount, 0)
     LIMIT 1;
    IF v_rate.interest + v_rate.paid >= v_rate.amount THEN
        RETURN jsonb_build_object('ok', false, 'code', 'installment_too_small',
            'reason', 'This payment also paid the interest of the installment due ' || v_rate.due || ', and that installment is too small to carry it. '
                   || 'Void the installment first (transaction id ' || v_rate.id || '), then this booking, then record what was really paid. '
                   || 'Tell the user all steps before you start.');
    END IF;

    -- 1g. Kapitalmassnahmen: nichts aendern, worauf eine spaetere aufbaut; alte Kennung noch frei?
    FOR v_bad IN SELECT t.holding_id, min(t.transaction_date) AS day FROM finance.transactions t
                 WHERE t.id = ANY(v_ids) AND t.holding_id IS NOT NULL AND t.shares IS NOT NULL GROUP BY t.holding_id LOOP
        v_res := finance.fn_corporate_action_guard(v_bad.holding_id, v_bad.day, v_ids);
        IF v_res IS NOT NULL THEN RETURN v_res; END IF;
    END LOOP;
    v_res := finance.fn_undo_corporate_actions(v_ids, true);
    IF v_res IS NOT NULL THEN RETURN v_res; END IF;

    -- 2. Oversell-Guard: kein betroffenes Depot darf nach dem Void negativ werden.
    FOR v_bad IN
        SELECT h.id AS holding_id, h.symbol,
               COALESCE(SUM(t.shares), 0)
                 - COALESCE(SUM(t.shares) FILTER (WHERE t.id = ANY(v_ids)), 0) AS resulting
        FROM finance.transactions t
        JOIN finance.depot_holdings h ON h.id = t.holding_id
        WHERE t.holding_id IN (
            SELECT DISTINCT holding_id FROM finance.transactions
            WHERE id = ANY(v_ids) AND holding_id IS NOT NULL
        )
        GROUP BY h.id, h.symbol
    LOOP
        IF v_bad.resulting < 0 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Voiding this would make holding ' || v_bad.symbol || ' shares negative ('
                       || v_bad.resulting || '); a later sell depends on it. Void the later transaction(s) first.',
                'holding_id', v_bad.holding_id, 'resulting_shares', v_bad.resulting);
        END IF;
    END LOOP;

    -- 2a. Umzug eines Sparziels (beide Beine gehoeren zum Ziel): das Geld geht zurueck, die Rate zeigt weiter auf den neuen Topf.
    --     Nach Abbrechen und Oeffnen kennt nur noch die Journal-Zeile das Ziel; Schritt 2b loest sie von der Buchung.
    WITH leg AS (
        SELECT t.account_id, t.amount, COALESCE(t.savings_goal_id, e.savings_goal_id) AS goal
        FROM finance.transactions t
        LEFT JOIN finance.savings_goal_reserve_entries e ON e.source_tx_id = t.id AND e.kind = 'manual'
        WHERE t.id = ANY(v_ids)
    )
    SELECT finance.fn_account_label_of(c.account_id) INTO v_pot
    FROM leg c
    JOIN leg d ON d.goal = c.goal AND d.amount < 0
    JOIN finance.savings_goals g ON g.id = c.goal
    JOIN finance.recurring_payments r ON r.id = g.recurring_payment_id AND r.target_account_id = c.account_id
         AND r.status = 'active' AND (r.valid_to IS NULL OR r.valid_to > GREATEST(CURRENT_DATE, r.valid_from))
    WHERE c.amount > 0 LIMIT 1;

    -- 2b. Sparziel-Reserve: Gegenzeilen, abgelehnt, wenn ein Anteil dadurch negativ wuerde (danach lehnt nichts mehr ab)
    v_res := finance.fn_void_goal_reserve(v_ids);
    IF v_res IS NOT NULL THEN
        RETURN v_res;
    END IF;

    -- 3. Void-Audit: geloeschtes Payload als JSONB festhalten (gleiche Transaktion -> bei Rollback weg).
    INSERT INTO finance.transaction_audit (transaction_id, payload)
    SELECT t.id, to_jsonb(t.*) || CASE WHEN c.transaction_id IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('corporate_action', to_jsonb(c.*)) END
    FROM finance.transactions t LEFT JOIN finance.corporate_actions c ON c.transaction_id = t.id WHERE t.id = ANY(v_ids);
    PERFORM finance.fn_undo_corporate_actions(v_ids, false);

    -- 3b. Status-Ruecknahme Altbestand (Abloesung ohne loans.settled_from): Kredit active (ohne Rate
    --     paused), die von der Abloesung beendete Rate (paused + valid_to = Abloesedatum) wieder aktiv. Kredite MIT
    --     settled_from stellt Schritt 4b nach dem Loeschen generisch her (Abloesung und letzte Rate).
    v_loan_ids := ARRAY(SELECT DISTINCT loan_id FROM finance.transactions WHERE id = ANY(v_ids) AND loan_id IS NOT NULL);
    WITH s AS (
        SELECT DISTINCT loan_id, transaction_date
        FROM finance.transactions
        WHERE id = ANY(v_ids) AND category = 'settlement' AND loan_id IS NOT NULL
    ), pre AS (
        SELECT lo.id, lo.recurring_payment_id, s.transaction_date
        FROM finance.loans lo JOIN s ON s.loan_id = lo.id
        WHERE lo.status = 'paid_off' AND lo.settled_from IS NULL
    ), l AS (
        -- "hat eine Rate" = hat eine Raten-Kette
        UPDATE finance.loans lo
        SET status = CASE WHEN pre.recurring_payment_id IS NULL THEN 'paused'::finance.loan_status
                          ELSE 'active'::finance.loan_status END
        FROM pre
        WHERE lo.id = pre.id
        RETURNING lo.id, lo.status
    ), r AS (
        UPDATE finance.recurring_payments rp
        SET status = 'active', valid_to = NULL
        FROM pre
        WHERE rp.id IN (SELECT finance.fn_recurring_lineage(pre.recurring_payment_id))
          AND rp.status = 'paused' AND rp.valid_to = pre.transaction_date
        RETURNING rp.id
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object('loan_id', l.id, 'status', l.status) ORDER BY l.id), '[]'::jsonb)
    INTO v_loans FROM l;

    -- 3c. Status-Ruecknahme Immobilienverkauf (sale_tx_id; current_value bleibt der Verkaufspreis = juengste Schaetzung).
    WITH u AS (
        UPDATE finance.real_estate
        SET status = 'active'
        WHERE sale_tx_id = ANY(v_ids) AND status = 'sold'
        RETURNING id
    )
    SELECT COALESCE(jsonb_agg(id ORDER BY id), '[]'::jsonb) INTO v_res FROM u;

    -- Post-State-Basis: Salden der beruehrten Konten VOR dem Loeschen (change = nachher - vorher, Schritt 5).
    SELECT jsonb_object_agg(a.account_id::text, COALESCE(b.balance, 0)) INTO v_before
    FROM (SELECT DISTINCT account_id FROM finance.transactions WHERE id = ANY(v_ids)) a
    LEFT JOIN finance.account_balances b ON b.account_id = a.account_id;
    v_holds := to_jsonb(ARRAY(SELECT DISTINCT holding_id FROM finance.transactions
                              WHERE id = ANY(v_ids) AND holding_id IS NOT NULL ORDER BY 1));

    -- 4. Hard-DELETE der Gruppe; Trigger pflegen balance/shares/avg/Restschuld neu (Holding-Zeile bleibt).
    DELETE FROM finance.transactions WHERE id = ANY(v_ids);
    GET DIAGNOSTICS v_count = ROW_COUNT;

    -- 4a. Zins auf die Rate umlegen: hoechstens das, was die geloeschte Zahlung trug
    v_moved := LEAST(finance.fn_loan_interest_due(v_rate.loan_id, v_rate.due, v_rate.months) - v_rate.interest, v_rate.paid);
    IF v_moved > 0 THEN
        UPDATE finance.transactions SET amount = amount - v_moved WHERE id = v_rate.leg_id;
        UPDATE finance.transactions SET description = 'Kreditrate ' || v_rate.amount || ' EUR (Tilgung ' || (v_rate.amount - v_rate.interest - v_moved)
                                                      || ' + Zins ' || (v_rate.interest + v_moved) || ')'
         WHERE id = v_rate.id AND description LIKE 'Kreditrate %(Tilgung %';
    END IF;

    -- 4b. Status-Ruecknahme "abbezahlt"/"umgeschuldet": jeder betroffene Kredit, der paid_off oder refinanced ist, einen
    --     gespeicherten Vorzustand (settled_from, von fn_mark_loan_paid_off) hat und nach dem Loeschen wieder
    --     Restschuld traegt, geht exakt auf diesen Zustand zurueck: Kredit-Status, Raten-Kette mit Status + Ende je
    --     Glied (settled_from.chain; Altformat settled_from.rp_id = nur der Kopf bleibt lesbar). Deckt
    --     Abloesung, letzte Rate und den Void einer frueheren Rate nach der Abzahlung ab.
    WITH pre AS (
        SELECT lo.id, lo.settled_from
        FROM finance.loans lo
        JOIN finance.account_balances b ON b.account_id = lo.loan_account_id
        WHERE lo.id = ANY(v_loan_ids) AND lo.status IN ('paid_off', 'refinanced') AND lo.settled_from IS NOT NULL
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
    SELECT v_loans || COALESCE(jsonb_agg(jsonb_build_object('loan_id', l.id, 'status', l.status) ORDER BY l.id), '[]'::jsonb)
    INTO v_loans FROM l;

    -- 5. Post-State nach den Triggern (gleiche Transaktion): Saldo + Netto-Aenderung je Konto, Bestand je Position.
    SELECT COALESCE(jsonb_agg(jsonb_build_object('account_id', x.account_id, 'name', x.name, 'label', x.label, 'balance', x.balance, 'change', x.change)
                              ORDER BY x.account_id), '[]'::jsonb),
           COALESCE(jsonb_agg(jsonb_build_object('label', 'finance.label.void_balance_effect', 'kind', 'tpl',
                              'value', 'finance.tpl.void_balance_effect',
                              'params', jsonb_build_object('account', x.label,
                                  'change', core.fn_ui_money(x.change, x.currency, true),
                                  'balance', core.fn_ui_money(x.balance, x.currency)))
                              ORDER BY x.account_id), '[]'::jsonb)
    INTO v_accts, v_card
    FROM (SELECT a.id AS account_id, a.name, finance.fn_account_label(a.emoji, a.account_type, a.name) AS label,
                 a.currency, COALESCE(b.balance, 0) AS balance,
                 COALESCE(b.balance, 0) - (v_before->>a.id::text)::numeric AS change
          FROM finance.accounts a
          LEFT JOIN finance.account_balances b ON b.account_id = a.id
          WHERE v_before ? a.id::text) x;

    SELECT COALESCE(jsonb_agg(jsonb_build_object('holding_id', h.id, 'symbol', h.symbol, 'shares', h.shares,
                              'avg_purchase_price', h.average_purchase_price) ORDER BY h.id), '[]'::jsonb)
    INTO v_holds
    FROM finance.depot_holdings h
    WHERE h.id IN (SELECT (jsonb_array_elements_text(v_holds))::int);
    -- Hinweis nur, wenn die Gruppe wirklich eine Position beruehrt (Holding-Zeile bleibt, nur der Bestand aendert sich)
    SELECT v_card || COALESCE(jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.void_holding_stays',
                                                           'params', jsonb_build_object('symbol', COALESCE(d.symbol, d.name, d.isin)))
                                        ORDER BY d.id), '[]'::jsonb)
    INTO v_card
    FROM finance.depot_holdings d
    WHERE d.id IN (SELECT (h->>'holding_id')::int FROM jsonb_array_elements(v_holds) h);
    IF v_moved > 0 THEN
        v_card := v_card || jsonb_build_object('kind', 'note', 'value', 'finance.note.loan_interest_moved',
                      'params', jsonb_build_object('date', core.fn_ui_date(v_rate.due), 'amount', core.fn_ui_money(v_moved, v_rate.currency)));
    END IF;
    IF v_pot IS NOT NULL THEN
        v_card := v_card || jsonb_build_object('kind', 'note', 'value', 'finance.note.rate_continues', 'params', jsonb_build_object('pot', v_pot));
    END IF;

    RETURN jsonb_build_object('ok', true, 'deleted_count', v_count, 'transaction_ids', to_jsonb(v_ids),
        'reverted_loans', v_loans, 'reverted_real_estate', v_res,
        'accounts', v_accts, 'holdings', v_holds, 'card_lines', v_card);
END;
$$;
