-- ============================================================
-- fn_apply_bank_statement (ATOMIC WRITE) -- Kontoauszug buchen (Monats-Check)
--   Eingabe: dieselben Rohwerte wie fn_statement_prepare + fingerprint (aus der bestaetigten Vorschau), chat_id? (wer die Antwort liest).
--   Ablauf in einer Transaktion: Salden der beteiligten Konten sperren -> fn_statement_prepare erneut (unter Lock;
--   anderer fingerprint -> {ok:false, code:'stale_preview'} ohne Write: zwischen Karte und Tipp hat sich etwas
--   geaendert) -> gelernte Kontonummer -> Abweichung vor dem Zeitraum als Abgleich am Schnitt-Tag -> je Treffer die Buch-fn
--   seiner Art mit Ist-Betrag und Ist-Datum (Sparplan mit geschaetzten Stueck -> shares_estimated) -> Schluessel lernen ->
--   Plan-Anpassungen (fn_adjust_recurring_amount) -> schon gebuchte Zahlungen mit Buchungsdatum nach period_end aufs
--   Zeilendatum verschieben (redated_count) -> frei eingetragene Sparplan-Kaeufe verknuepfen (fn_apply_savings_links) ->
--   Abgleich auf den Endsaldo am period_end (bucht den Rest als eine Abgleichsbuchung und ueberspringt die fehlenden
--   Vorkommen) -> Aggregat in finance.bank_statements (samt checked_tx_ids, linked_tx_ids; groessere Ausgaben einzeln in
--   statement_expenses), Herkunft bank_statement_id an jeder hier entstandenen Buchung und Abgleich-Zeile.
--   Ein {ok:false} einer inneren Buch-fn wird zu RAISE SQLSTATE 'FN001' -> Rollback des Blocks -> {ok:false, reason} (kein Teilzustand, kein Owner-Alarm).
--   Bank-Export-Datei (source:'file', Broker-CSV): Sparplan-Treffer mit exakter Stueckzahl ohne shares_estimated; prepare.trades
--   ueber fn_book_stock_buy / fn_book_stock_sell (Export-Betrag exakt) / fn_book_dividend, Staking-Ertrag (reward) mit
--   amount 0; seen_refs -> finance.statement_seen_refs (faellt mit dem Auszug per CASCADE weg).
--   Bank-Import-Modul: matched kind transfer -> fn_book_transfer (beide Beine am Zeilendatum); Stufe-0-Treffer einer
--   Transfer-Gruppe (group_id) mit Buchungsdatum nach period_end -> nur die Beine dieses Kontos aufs Zeilendatum;
--   prepare.moved_legs -> period_end+1. Gesperrt werden zusaetzlich alle Gegenkonten aus matched/blocked/already_booked.
--   Auszahlung mit Gebuehr (matched.fee): Transfer = Betrag - Gebuehr, die Gebuehr als Bein (category fee) dieses Kontos
--   in derselben group_id. Pool-Regel (matched.partner_fee): das Gebuehr-Bein liegt beim auszahlenden P2P-Konto (am
--   Zeilendatum bzw. partner_date), ebenfalls in derselben group_id. Eine Gruppe, die das Partnerkonto ohne Gebuehr gebucht hat (already_booked.fee_add), bekommt die
--   Gebuehr als eigene Buchung dieses Auszugs (nie in die fremde Gruppe). Datei mit gedrucktem Endstand: interest_correction (category interest, ohne
--   interest_period_end) und legacy_returns (category other, Profil-Label) je eine Buchung am period_end;
--   interest_skips -> fn_skip_interest_occurrence (in skipped, der Void holt sie zurueck).
--   Rueckgabe-Vertrag: booked_count = neue Buchungs-Vorgaenge dieses Abgleichs, je einer:
--   jeder matched-Treffer (Dauerauftrag, Sparplan, Zins, Transfer inkl. seines Gebuehr-Beins), jede nachgebuchte Gebuehr
--   (fee_add), Zinskorrektur, Altkredit-Rueckfluesse; nicht: Trades (trades_by_kind), Drift, Rest, Trade-Steuern,
--   Umdatierungen. transfers[] = jede neu oder schon gebuchte Transfer-Gruppe dieses Auszugs {account_name (Gegenkonto), account_label,
--   amount (Transfer-Bein dieses Kontos, signiert), fee (Gebuehr-Beine der Gruppe + fee_add, 0 = keine), fee_account
--   (this|partner|null), date (Zeilendatum), already_booked}. rest_outflow/rest_inflow = der Rest (lump) ohne
--   pending_settled nach Richtung, Netto-Differenz (eines ist 0) - ein positiver Rest ist ein ungeklaerter Eingang, nie
--   Ausgaben. pending_settled (aus der Prepare, >= 0) = Teil des Rests, der vorgemerkte Zahlungen des vorigen
--   Export-Abgleichs ausgleicht (weder Eingang noch Ausgabe); lump_amount = die ganze Rest-Buchung.
--   Rest getrennt: unmatched_in/unmatched_out = offene Ein-/Ausgaenge, rest_other = Rest ohne pending_settled - beide,
--   rest_unexplained = der Teil davon, den weder eine Zeile noch die Karte erklaert (beide s. Prepare).
--   difference_candidates = Buchungen mit gleichem Betrag wie eine Abweichung (fn_statement_diff_candidates).
--   Sammelbetrag des Gegenkontos (Prepare, fn_statement_partner_lump): matched.partner_lump -> Transfer ueber book_date, Bein dieses
--   Kontos aufs Zeilendatum, Gegenbein auf offset_date (im bestaetigten Zeitraum), Rest dort um das Bein gemindert (am Ende 0 ->
--   ueber fn_void_transaction weg), bei source open auch die Aggregate + Einzelausgaben dieses Auszugs. lump_offsets[{account_name,
--   account_label, amount, date, rest_after, balance_after}], transfers[].from_lump; transfers_unclear[{account_name, account_label, amount, date}] =
--   blocked.partner_lump_possible (kein Transfer, beide Staende wie auf ihren Auszuegen).
--   Startbetrag des Gegenkontos (Prepare, matched.other_in_opening): fn_book_transfer mit skip_opening_leg bucht nur das Bein dieses
--   Kontos, die Gruppe haengt daran (auch die Gebuehr). export_gap = Luecke App-Stand/Export (nur Datei mit App-Stand, sonst NULL).
--   Rueckgabe: {ok:true, statement_id, has_card_bill (dann ruft das Werkzeug fn_queue_card_bill), booked_count, transfers[], rest_outflow, rest_inflow, unmatched_in, unmatched_out, rest_other, rest_unexplained, rest_kind, export_gap, difference_candidates[], lump_offsets[], transfers_unclear[], pending_settled, trades_blocked[], export_unknown[], booked_tx_ids[], drift_amount, lump_amount, skipped_occurrences, redated_count,
--   learned_keys, learned_accounts[{account_id, account_name, account_label, account_number}] (IBAN-Lernen der Prepare, per fn_set_account
--   gespeichert; gesperrt wie die Transfer-Gegenkonten), plan_adjusted[], loan_payments_resplit[] (fn_loan_resplit), savings_plan_estimated[], unknown_mandates[], balance_after,
--   nur Datei-Import (source file, sonst NULL): balance_at_period_end (Stand am period_end), after_period (Summe der
--   Datei-Zeilen danach, 0 ohne solche; die App-Zahl des Nutzers enthaelt sie schon),
--   outlook (= finance.fn_account_outlook, Deckungs-Vorschau bis zum naechsten Geldeingang), report (fertige Antwort als Text-Schluessel, fn_statement_report),
--   trades_by_kind (gebuchte Trades je Art) {buy|sell|dividend: {count, amount (laut Export inkl. Gebuehr, signiert, ohne
--   einbehaltene Steuer)}, reward: {count, names[] (Muenzen, ohne Geld)}},
--   statements_due [{name, label, covered_until|null}] (= finance.fn_statements_due danach)} | {ok:false, code?, reason}
--   (code stale_preview | booking_failed, sonst ok:false der Prepare unveraendert)
--   Tests: tests/db/finance/test_bank_statement.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_apply_bank_statement(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_shares JSONB;   -- replaced_shares
    v_text   TEXT;
    v_prep     JSONB;
    v_acct     INT;
    v_prev_bal NUMERIC;
    v_prev_at  DATE;
    v_m        JSONB;
    v_r        JSONB;
    v_ids      INT[] := '{}';
    v_drift    NUMERIC;
    v_drift_tx INT;
    v_final    JSONB;
    v_skipped  JSONB := '[]'::jsonb;
    v_keys     INT[] := '{}';   v_linked INT[];   -- als Sparplan-Ausfuehrung verknuepfte Handeintraege
    v_key_id   INT;
    v_k        JSONB;
    v_adjusted JSONB := '[]'::jsonb;  v_resplit JSONB := '[]';
    v_spe      JSONB := '[]'::jsonb;  v_outlook JSONB;
    v_stmt     INT;
    v_redated  JSONB;
    v_hold     INT;
    v_fee      JSONB;
    v_tg       JSONB := '[]'::jsonb;   -- Transfer-Gruppen dieses Auszugs {g, d (Zeilendatum), b (schon gebucht), fa (fee_add)}
    v_transfers JSONB;
    v_lump     NUMERIC;
    v_settled  NUMERIC;   -- Teil des Rests = Ausgleich vorgemerkter Zahlungen (prepare.pending_settled)
    v_leg      NUMERIC;   -- Bein auf dem Gegenkonto einer Verrechnung mit dessen Rest (signiert)
    v_rest_after NUMERIC; -- dessen Rest danach
    v_void     JSONB;   v_rec_ids  INT[] := '{}';   -- Abgleich-Zeilen dieses Auszugs (Abweichung + Schluss)
    v_offsets  JSONB := '[]'::jsonb;   -- Verrechnungen {account_id, lump_tx_id, account_name, account_label, amount, date, rest_after}
BEGIN
    v_prep := finance.fn_statement_prepare(p - 'fingerprint');
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN v_prep;
    END IF;
    v_acct := (v_prep->>'account_id')::int;
    PERFORM finance.fn_loan_lock_account(v_acct);   -- Kreditkonten vor dem Geldkonto, wie jede Kredit-Buchung und die Ruecknahme
    -- Salden aller beteiligten Konten sperren (dieses Konto + Transfer-Gegenkonten aus Dauerauftraegen, Ad-hoc-Transfers
    -- und gebuchten Transfer-Gruppen), dann unter Lock neu rechnen: zwei gleichzeitig bestaetigte Karten zweier Konten
    -- laufen nacheinander, die zweite sieht die erste (stale_preview statt Doppelbuchung).
    PERFORM 1 FROM finance.account_balances b
    WHERE b.account_id = v_acct
       OR b.account_id IN (SELECT CASE WHEN r.account_id = v_acct THEN r.target_account_id ELSE r.account_id END
                           FROM finance.recurring_payments r
                           WHERE r.id IN (SELECT (m->>'recurring_payment_id')::int
                                          FROM jsonb_array_elements(v_prep->'matched') m))
       OR b.account_id IN (SELECT (m->>'other_account_id')::int FROM jsonb_array_elements((v_prep->'matched') || (v_prep->'blocked')) m)
       OR b.account_id IN (SELECT (m->>'account_id')::int FROM jsonb_array_elements(v_prep->'learned_accounts') m)
       OR b.account_id IN (SELECT t.account_id FROM finance.transactions t
                           WHERE t.group_id IN (SELECT (m->>'group_id')::uuid FROM jsonb_array_elements(v_prep->'already_booked') m))
    ORDER BY b.account_id
    FOR UPDATE;
    v_prep := finance.fn_statement_prepare(p - 'fingerprint');
    IF (v_prep->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN v_prep;
    END IF;
    IF v_prep->>'fingerprint' IS DISTINCT FROM p->>'fingerprint' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'stale_preview',
            'reason', 'Something changed since the card was shown - prepare the statement again and show a new card.');
    END IF;

    SELECT last_reconciled_balance, last_reconciled_at INTO v_prev_bal, v_prev_at FROM finance.accounts WHERE id = v_acct;

    BEGIN
        IF v_prep->>'learned_account_number' IS NOT NULL THEN
            v_r := finance.fn_set_account(jsonb_build_object('account_id', v_acct,
                       'account_number', v_prep->>'learned_account_number'));
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = v_r->>'reason';
            END IF;
        END IF;
        -- IBAN-Lernen: die auf der Karte gezeigten IBANs eigener Konten (Prepare 3a2) speichern
        FOR v_m IN SELECT e FROM jsonb_array_elements(v_prep->'learned_accounts') e LOOP
            v_r := finance.fn_set_account(jsonb_build_object('account_id', (v_m->>'account_id')::int,
                       'account_number', v_m->>'account_number'));
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = v_r->>'reason';
            END IF;
        END LOOP;

        v_drift := (v_prep->>'drift')::numeric;
        IF v_drift <> 0 THEN
            v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_acct,
                       'confirmed_balance', (v_prep->>'stmt_at_cut')::numeric,
                       'reconciliation_date', v_prep->>'cut', 'notes', 'Monats-Check: Abweichung vor dem Zeitraum', 'keep_open', v_prep->'keep_open'));
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = v_r->>'reason';
            END IF;
            v_drift_tx := NULLIF(v_r->>'reconciliation_tx_id', '')::int;
            v_ids := v_ids || v_drift_tx; v_rec_ids := v_rec_ids || (v_r->>'reconciliation_id')::int;
            v_skipped := v_skipped || COALESCE(v_r->'skipped', '[]'::jsonb);
        END IF;

        FOR v_m IN SELECT e FROM jsonb_array_elements(v_prep->'matched') e LOOP
            IF v_m->>'kind' = 'interest' THEN
                v_r := finance.fn_book_interest_occurrence(jsonb_build_object('account_id', v_acct,
                           'value_date', v_m->>'line_date', 'period_end', v_m->>'interest_period_end',
                           'amount', (v_m->>'amount')::numeric));
            ELSIF v_m->>'kind' = 'interest_income' THEN
                v_r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct,
                           'amount', (v_m->>'amount')::numeric, 'direction', 'inflow', 'category', 'interest',
                           'transaction_date', v_m->>'line_date', 'description', 'Zinsen laut Auszug'));
                v_r := v_r || jsonb_build_object('transaction_id', v_r->'tx_id');
            ELSIF v_m->>'kind' = 'transfer' OR v_m ? 'partner_date' OR v_m ? 'partner_lump' THEN
                -- Uebertrag, frei oder Dauerauftrag mit schon abgeglichenem Gegenkonto. Unterwegs (partner_date): gebucht am Tag
                -- nach dem Abgleich des Gegenkontos, danach das Bein DIESES Kontos aufs Zeilendatum
                v_r := finance.fn_statement_book_transfer(v_m, v_acct, v_prep->>'account_name');
                IF (v_r->>'ok')::boolean AND (v_m ? 'partner_date' OR v_m ? 'partner_lump') THEN
                    UPDATE finance.transactions SET transaction_date = (v_m->>'line_date')::date
                    WHERE id IN ((v_r->>'debit_tx_id')::int, (v_r->>'credit_tx_id')::int) AND account_id = v_acct;
                END IF;
                -- Steckte schon im Rest des Gegenkontos (fn_statement_partner_lump): Gegenbein in dessen bestaetigten Zeitraum,
                -- Rest um das Bein mindern (0 -> weg, mit Audit), bei offener Summe die Aggregate mit. Die Ruecknahme sperrt
                -- fn_void_bank_statement (Bein im bestaetigten Zeitraum), bis der Auszug des Gegenkontos zurueck ist.
                IF (v_r->>'ok')::boolean AND v_m ? 'partner_lump' THEN
                    v_leg := (v_m->>'leg')::numeric;
                    UPDATE finance.transactions SET transaction_date = (v_m->'partner_lump'->>'offset_date')::date
                    WHERE id IN ((v_r->>'debit_tx_id')::int, (v_r->>'credit_tx_id')::int) AND account_id = (v_m->>'other_account_id')::int;
                    UPDATE finance.transactions SET amount = amount - v_leg WHERE id = (v_m->'partner_lump'->>'lump_tx_id')::int
                    RETURNING amount INTO v_rest_after;
                    IF v_m->'partner_lump'->>'source' = 'open' THEN
                        UPDATE finance.bank_statements
                        SET unmatched_in  = CASE WHEN v_leg > 0 THEN unmatched_in - v_leg ELSE unmatched_in END,
                            unmatched_out = CASE WHEN v_leg < 0 THEN unmatched_out - v_leg ELSE unmatched_out END,
                            oneoff_out    = CASE WHEN v_leg < 0 THEN GREATEST(oneoff_out, unmatched_out - v_leg) ELSE oneoff_out END
                        WHERE id = (v_m->'partner_lump'->>'statement_id')::int;
                        IF v_leg < 0 THEN   -- open = das Bein ist die ganze offene Summe: keine dieser Zeilen war eine Ausgabe
                            DELETE FROM finance.statement_expenses WHERE statement_id = (v_m->'partner_lump'->>'statement_id')::int;
                        END IF;
                    END IF;
                    v_offsets := v_offsets || jsonb_build_object('account_id', (v_m->>'other_account_id')::int,
                                     'lump_tx_id', (v_m->'partner_lump'->>'lump_tx_id')::int,
                                     'account_name', COALESCE(v_m->>'other_account_name', v_m->>'name'),
                                     'account_label', COALESCE(v_m->>'other_account_label', v_m->>'label'), 'amount', abs(v_leg),
                                     'date', v_m->'partner_lump'->>'offset_date', 'rest_after', v_rest_after);
                END IF;
                -- Gebuehr der Auszahlung (Profil) in derselben Gruppe (ein Write = ein Void): fee = Bein auf DIESEM Konto
                -- (Bondora-Datei), partner_fee = Bein beim auszahlenden P2P-Konto (Pool-Regel auf der Bank-Seite)
                IF (v_r->>'ok')::boolean AND COALESCE((v_m->>'fee')::numeric, (v_m->>'partner_fee')::numeric, 0) > 0 THEN
                    v_fee := finance.fn_book_transaction(jsonb_build_object(
                                 'account_id', CASE WHEN v_m ? 'fee' THEN v_acct ELSE (v_m->>'other_account_id')::int END,
                                 'amount', COALESCE((v_m->>'fee')::numeric, (v_m->>'partner_fee')::numeric),
                                 'direction', 'outflow', 'category', 'fee', 'in_transit', 'true',
                                 'transaction_date', CASE WHEN v_m ? 'fee' THEN v_m->>'line_date'
                                                          ELSE COALESCE(v_m->>'partner_date', v_m->>'line_date') END,
                                 'description', 'Gebühr Auszahlung -> '
                                                || CASE WHEN v_m ? 'fee' THEN v_m->>'name' ELSE v_prep->>'account_name' END));
                    IF (v_fee->>'ok')::boolean IS DISTINCT FROM true THEN
                        RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'fee: ' || COALESCE(v_fee->>'reason', 'booking refused');
                    END IF;
                    UPDATE finance.transactions SET group_id = (SELECT group_id FROM finance.transactions
                                                                WHERE id = COALESCE((v_r->>'debit_tx_id')::int, (v_r->>'credit_tx_id')::int))
                    WHERE id = (v_fee->>'tx_id')::int;
                    v_ids := v_ids || (v_fee->>'tx_id')::int;
                END IF;
            ELSIF v_m->>'kind' = 'savings_plan' THEN
                v_r := finance.fn_book_savings_plan_execution(jsonb_build_object(
                           'recurring_payment_id', (v_m->>'recurring_payment_id')::int, 'due_date', v_m->>'due_date',
                           'transaction_date', v_m->>'line_date', 'shares', (v_m->>'shares')::numeric,
                           'price_per_share', (v_m->>'price_per_share')::numeric, 'order_fee', (v_m->>'order_fee')::numeric));
            ELSE
                v_r := finance.fn_book_recurring_occurrence(jsonb_build_object(
                           'recurring_payment_id', (v_m->>'recurring_payment_id')::int, 'due_date', v_m->>'due_date',
                           'amount', abs((v_m->>'amount')::numeric), 'transaction_date', v_m->>'line_date'));
            END IF;
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001',
                    MESSAGE = COALESCE(v_m->>'label', v_m->>'name', 'payment') || ': ' || COALESCE(v_r->>'reason', 'booking refused');
            END IF;
            IF (v_r->'loan_resplit'->>'count')::int > 0 THEN v_resplit := v_resplit || ((v_r->'loan_resplit') || jsonb_build_object('name', v_m->>'name')); END IF;
            v_ids := v_ids || ARRAY_REMOVE(ARRAY[NULLIF(v_r->>'transaction_id', '')::int, NULLIF(v_r->>'debit_tx_id', '')::int,
                                                 NULLIF(v_r->>'credit_tx_id', '')::int, NULLIF(v_r->>'buy_tx_id', '')::int], NULL);
            -- Transfer-Buchung (Ad-hoc fn_book_transfer bzw. Dauerauftrag ueber fn_book_recurring_transfer): Gruppe merken
            IF v_r ? 'debit_tx_id' THEN
                v_tg := v_tg || jsonb_build_object('g', (SELECT group_id FROM finance.transactions
                                                         WHERE id = COALESCE((v_r->>'debit_tx_id')::int, (v_r->>'credit_tx_id')::int)),
                                                   'd', v_m->>'line_date', 'b', false, 'fa', 0, 'l', v_m ? 'partner_lump',
                                                   'n', CASE WHEN v_m ? 'other_in_opening' THEN v_m->>'name' END, 'nl', CASE WHEN v_m ? 'other_in_opening' THEN v_m->>'label' END, 'o', v_m ? 'other_in_opening');
            END IF;
            IF v_m->>'kind' = 'savings_plan' AND COALESCE((v_m->>'shares_estimated')::boolean, true) THEN
                UPDATE finance.transactions SET shares_estimated = true WHERE id = (v_r->>'buy_tx_id')::int;
                v_spe := v_spe || jsonb_build_object('name', v_m->>'name', 'shares', (v_m->>'shares')::numeric,
                                                     'holding_id', (v_r->>'holding_id')::int);
            END IF;
        END LOOP;

        -- Ein auf 0 geminderter Rest verschwindet erst jetzt (mit Audit): im Lauf darf er 0 durchlaufen, eine weitere
        -- Verrechnung desselben Auszugs mindert ihn sonst nicht mehr
        FOR v_k IN SELECT DISTINCT o->'lump_tx_id' AS e FROM jsonb_array_elements(v_offsets) o LOOP
            IF EXISTS (SELECT 1 FROM finance.transactions t WHERE t.id = (v_k #>> '{}')::int AND t.amount = 0) THEN
                UPDATE finance.reconciliations SET reconciliation_tx_id = NULL WHERE reconciliation_tx_id = (v_k #>> '{}')::int;  -- FK RESTRICT; Zeile bleibt
                v_void := finance.fn_void_transaction(jsonb_build_object('transaction_id', (v_k #>> '{}')::int));
                IF (v_void->>'ok')::boolean IS DISTINCT FROM true THEN
                    RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = COALESCE(v_void->>'reason', 'rest could not be offset');
                END IF;
            END IF;
        END LOOP;

        -- Datei mit gedrucktem Endstand: Zinskorrektur + Kleinbetraege je als eine Buchung am period_end, offene
        -- Scheduler-Zins-Vorkommen bis period_end ueberspringen (in skipped -> der Void holt sie zurueck)
        IF COALESCE((v_prep->>'interest_correction')::numeric, 0) <> 0 THEN
            v_r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct,
                       'amount', abs((v_prep->>'interest_correction')::numeric),
                       'direction', CASE WHEN (v_prep->>'interest_correction')::numeric < 0 THEN 'outflow' ELSE 'inflow' END,
                       'category', 'interest', 'interest_correction', true, 'transaction_date', v_prep->>'period_end',
                       'description', 'Zinskorrektur laut Auszug'));
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'interest correction: ' || COALESCE(v_r->>'reason', 'booking refused');
            END IF;
            v_ids := v_ids || (v_r->>'tx_id')::int;
        END IF;
        IF COALESCE((v_prep->>'legacy_returns')::numeric, 0) <> 0 THEN
            v_r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct,
                       'amount', abs((v_prep->>'legacy_returns')::numeric),
                       'direction', CASE WHEN (v_prep->>'legacy_returns')::numeric < 0 THEN 'outflow' ELSE 'inflow' END,
                       'category', 'other', 'transaction_date', v_prep->>'period_end',
                       'description', v_prep->>'legacy_return_label'));
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'legacy returns: ' || COALESCE(v_r->>'reason', 'booking refused');
            END IF;
            v_ids := v_ids || (v_r->>'tx_id')::int;
        END IF;
        -- Gebuehr zu einem schon gebuchten Transfer (fee_add, Partnerkonto zuerst importiert): eigene Buchung ohne die
        -- Gruppe des Partner-Auszugs (sonst stempelte/loeschte dieser Auszug fremde Beine mit)
        FOR v_m IN SELECT e FROM jsonb_array_elements(v_prep->'already_booked') e WHERE e ? 'fee_add' LOOP
            v_r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct,
                       'amount', (v_m->>'fee_add')::numeric, 'direction', 'outflow', 'category', 'fee',
                       'transaction_date', v_m->>'line_date', 'description', 'Gebühr Auszahlung'));
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'fee: ' || COALESCE(v_r->>'reason', 'booking refused');
            END IF;
            v_ids := v_ids || (v_r->>'tx_id')::int;
        END LOOP;
        FOR v_k IN SELECT e FROM jsonb_array_elements(COALESCE(v_prep->'interest_skips', '[]'::jsonb)) e LOOP
            PERFORM finance.fn_skip_interest_occurrence(jsonb_build_object('account_id', v_acct,
                        'period_end', v_k->>'interest_period_end'));
            v_skipped := v_skipped || v_k;
        END LOOP;

        -- Broker-CSV: Wertpapier-Zeilen ohne Treffer aus den Export-Werten buchen (Reihenfolge = Datum, je Tag Kauf vor
        -- Ertrag vor Verkauf). Ertraege laufen in derselben Schleife: fn_void_bank_statement storniert in umgekehrter
        -- id-Folge, ein Verkauf nach Ertraegen faellt so vor ihnen weg (sonst brach der Oversell-Schutz die Ruecknahme ab).
        -- Verkauf/Dividende/Ertrag einer erst in diesem Export gekauften Position: die Holding entsteht beim Kauf davor.
        -- Kauf/Verkauf buchen den Export-Betrag exakt (cost_basis_total bzw. total_credited), der Kurs folgt daraus.
        -- vor den Verkaeufen der Datei: ihr Verkaufs-Check rechnet schon mit den genauen Stueck
        SELECT COALESCE(jsonb_agg(e - 'ok'), '[]'::jsonb) INTO v_shares FROM jsonb_array_elements(v_prep->'share_changes') e WHERE (e->>'ok')::boolean;
        v_text := finance.fn_statement_write_shares(v_shares);
        IF v_text IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = v_text; END IF;
        FOR v_m IN SELECT e FROM jsonb_array_elements(COALESCE(v_prep->'corporate', '[]'::jsonb) || COALESCE(v_prep->'trades', '[]'::jsonb)) WITH ORDINALITY AS x(e, o)
                   ORDER BY (e->>'date')::date, (e->>'kind' = 'corporate_action') DESC, o LOOP   -- eine Massnahme zaehlt vor den Kaeufen ihres Tages
            v_hold := NULLIF(v_m->>'holding_id', '')::int;
            IF v_hold IS NULL AND v_m->>'kind' <> 'buy' THEN
                v_hold := finance.fn_statement_holding(v_acct, v_m->>'isin', v_m->>'symbol');
            END IF;
            IF v_m->>'kind' = 'corporate_action' THEN
                v_r := finance.fn_statement_book_corporate(v_acct, v_m);
            ELSIF v_m->>'kind' = 'buy' THEN
                v_r := finance.fn_book_stock_buy(jsonb_build_object('depot_id', (v_m->>'depot_id')::int,
                           'settlement_id', v_acct, 'isin', v_m->>'isin', 'symbol', v_m->>'symbol', 'name', v_m->>'name',
                           'shares', (v_m->>'shares')::numeric, 'cost_basis_total', -(v_m->>'amount')::numeric,
                           'order_fee', (v_m->>'order_fee')::numeric, 'transaction_date', v_m->>'date',
                           'price_currency_confirmed', true));
            ELSIF v_m->>'kind' = 'sell' THEN
                v_r := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_acct,
                           'holding_id', v_hold, 'symbol', v_m->>'symbol',
                           'shares', (v_m->>'shares')::numeric, 'total_credited', (v_m->>'amount')::numeric,
                           'order_fee', (v_m->>'order_fee')::numeric, 'transaction_date', v_m->>'date',
                           'price_currency_confirmed', true));
            ELSIF v_m->>'kind' = 'reward' THEN
                -- Staking-Ertrag (fn_book_reward): fehlt die Position, entsteht sie im Depot aus der Vorschau
                v_r := finance.fn_book_reward(COALESCE((SELECT h.account_id FROM finance.depot_holdings h WHERE h.id = v_hold),
                                                       (v_m->>'depot_id')::int),
                           v_acct, v_m->>'isin', v_m->>'symbol', v_m->>'name', (v_m->>'shares')::numeric, (v_m->>'date')::date);
            ELSE
                v_r := finance.fn_book_dividend(jsonb_build_object('account_id', v_acct,
                           'holding_id', v_hold, 'amount', (v_m->>'amount')::numeric,
                           'transaction_date', v_m->>'date', 'description', 'Dividende ' || (v_m->>'name')));
            END IF;
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001',
                    MESSAGE = COALESCE(v_m->>'name', 'trade') || ': ' || COALESCE(v_r->>'reason', 'booking refused');
            END IF;
            v_ids := v_ids || ARRAY_REMOVE(ARRAY[NULLIF(v_r->>'buy_tx_id', '')::int, NULLIF(v_r->>'sell_tx_id', '')::int,
                                                 NULLIF(v_r->>'transaction_id', '')::int], NULL);
            -- einbehaltene Steuer auf Kauf/Verkauf: eigene Buchung (die Buch-fns kennen keine Steuer), nie im Rest
            IF COALESCE((v_m->>'tax')::numeric, 0) <> 0 THEN
                v_r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct,
                           'amount', abs((v_m->>'tax')::numeric),
                           'direction', CASE WHEN (v_m->>'tax')::numeric < 0 THEN 'outflow' ELSE 'inflow' END,
                           'category', 'other', 'transaction_date', v_m->>'date',
                           'description', 'Steuer ' || CASE WHEN v_m->>'kind' = 'sell' THEN 'Verkauf ' ELSE 'Kauf ' END || (v_m->>'name')));
                IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                    RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = COALESCE(v_m->>'name', 'trade') || ' tax: ' || COALESCE(v_r->>'reason', 'booking refused');
                END IF;
                v_ids := v_ids || (v_r->>'tx_id')::int;
            END IF;
        END LOOP;

        FOR v_k IN SELECT e FROM jsonb_array_elements(v_prep->'learn') e LOOP
            INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source)
            VALUES ((v_k->>'recurring_payment_id')::int, (v_k->>'key_type')::finance.rp_key_type, v_k->>'key_value', 'statement')
            ON CONFLICT DO NOTHING
            RETURNING id INTO v_key_id;
            IF v_key_id IS NOT NULL THEN v_keys := v_keys || v_key_id; END IF;
            v_key_id := NULL;
        END LOOP;

        FOR v_k IN SELECT e FROM jsonb_array_elements(v_prep->'plan_adjustments') e LOOP
            v_r := finance.fn_adjust_recurring_amount((v_k->>'recurring_payment_id')::int, (v_k->>'eff_from')::date,
                       (v_k->>'amount')::numeric);
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = (v_k->>'name') || ': ' || (v_r->>'reason');
            END IF;
            v_adjusted := v_adjusted || jsonb_build_object('name', v_k->>'name', 'eff_from', v_k->>'eff_from',
                                                           'amount', (v_k->>'amount')::numeric,
                                                           'recurring_payment_id', (v_r->>'recurring_payment_id')::int);
        END LOOP;

        v_redated := finance.fn_statement_redate(v_acct, v_prep);
        v_linked := finance.fn_apply_savings_links(v_prep->'already_booked');   -- vor dem Abgleich: er ueberspringt offene Termine

        v_final := finance.fn_reconcile_account(jsonb_build_object('account_id', v_acct,
                       'confirmed_balance', (v_prep->>'closing_balance')::numeric, 'reconciliation_date', v_prep->>'period_end', 'keep_open', v_prep->'keep_open',
                       'notes', 'Monats-Check ' || (v_prep->>'period_start') || ' bis ' || (v_prep->>'period_end')));
        IF (v_final->>'ok')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = v_final->>'reason';
        END IF;
        v_ids := v_ids || ARRAY_REMOVE(ARRAY[NULLIF(v_final->>'reconciliation_tx_id', '')::int], NULL);
        v_skipped := v_skipped || COALESCE(v_final->'skipped', '[]'::jsonb); v_rec_ids := v_rec_ids || (v_final->>'reconciliation_id')::int;

        INSERT INTO finance.bank_statements
            (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count,
             unmatched_out, unmatched_in, prev_last_reconciled_balance, prev_last_reconciled_at, skipped, learned_key_ids,
             balance_source, export_gap, oneoff_out, oneoff_threshold, expense_threshold, linked_tx_ids, file_from, checked_tx_ids, replaced_shares, returned, redated, kept_open, card_bills)
        VALUES (v_acct, (v_prep->>'period_start')::date, (v_prep->>'period_end')::date,
                (v_prep->>'opening_balance')::numeric, (v_prep->>'closing_balance')::numeric, v_prep->>'currency',
                (v_prep->>'line_count')::int, (v_prep->>'matched_count')::int,
                (v_prep->>'unmatched_out')::numeric, (v_prep->>'unmatched_in')::numeric, v_prev_bal, v_prev_at,
                v_skipped, v_keys, v_prep->>'balance_source', (v_prep->>'export_gap')::numeric,
                (v_prep->>'oneoff_out')::numeric, (v_prep->>'oneoff_threshold')::numeric, (v_prep->>'expense_threshold')::numeric, v_linked, (v_prep->>'file_from')::date,
                ARRAY(SELECT (e->>'transaction_id')::int FROM jsonb_array_elements(v_prep->'already_booked') e WHERE e->>'transaction_id' IS NOT NULL), v_shares,
                (SELECT COALESCE(jsonb_agg(e - 'open'), '[]'::jsonb) FROM jsonb_array_elements(v_prep->'returned') e WHERE (e->>'open')::boolean), v_redated, v_prep->'kept_open', v_prep->'card_bills')
        RETURNING id INTO v_stmt;
        INSERT INTO finance.statement_expenses (statement_id, expense_date, payee, amount, is_oneoff)
        SELECT v_stmt, x.date, x.payee, x.amount, x.oneoff
        FROM jsonb_to_recordset(v_prep->'expenses') AS x(date date, payee text, amount numeric, oneoff boolean);
        UPDATE finance.reconciliations SET bank_statement_id = v_stmt WHERE id = ANY(v_rec_ids);

        -- Broker-CSV: gesehene Bank-Referenzen nur als Hash (spaete Zeilen beim naechsten Export erkennen)
        INSERT INTO finance.statement_seen_refs (account_id, ref_hash, statement_id)
        SELECT v_acct, h, v_stmt FROM jsonb_array_elements_text(COALESCE(v_prep->'seen_refs', '[]'::jsonb)) h
        ON CONFLICT (account_id, ref_hash) DO NOTHING;

        -- Herkunft: jede hier entstandene Buchung inkl. ihrer Gruppen-Beine (Transfer-Ziel, Kredit-Tilgung).
        UPDATE finance.transactions t SET bank_statement_id = v_stmt
        WHERE t.id = ANY(v_ids)
           OR t.group_id IN (SELECT x.group_id FROM finance.transactions x WHERE x.id = ANY(v_ids) AND x.group_id IS NOT NULL);
    EXCEPTION WHEN SQLSTATE 'FN001' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'booking_failed', 'reason', SQLERRM);
    END;

    -- Erkannte Uebertraege (der Agent soll sie kennen): neu gebuchte + schon gebuchte
    -- Transfer-Gruppen; Zahlen aus den gebuchten Beinen (Bein DIESES Kontos signiert, Gebuehr-Beine der Gruppe + fee_add).
    SELECT v_tg || COALESCE(jsonb_agg(jsonb_build_object(
               'g', COALESCE(e->>'group_id', (SELECT x.group_id::text FROM finance.transactions x WHERE x.id = (e->>'transaction_id')::int)),
               'd', e->>'line_date', 'b', true, 'fa', COALESCE((e->>'fee_add')::numeric, 0))), '[]'::jsonb)
    INTO v_tg FROM jsonb_array_elements(v_prep->'already_booked') e;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'account_name', COALESCE(pa.name, g->>'n'), 'account_label', COALESCE(pa.label, g->>'nl'),
               'amount', s.amt,
               'fee', s.fee + (g->>'fa')::numeric,
               'fee_account', CASE WHEN (g->>'fa')::numeric > 0 OR s.fee_here THEN 'this' WHEN s.fee > 0 THEN 'partner' END,
               'date', (g->>'d')::date,
               'from_lump', COALESCE((g->>'l')::boolean, false),
               'other_in_opening', COALESCE((g->>'o')::boolean, false),
               'already_booked', (g->>'b')::boolean) ORDER BY (g->>'d')::date, (g->>'b')::boolean), '[]'::jsonb)
    INTO v_transfers
    -- je Gruppe ein Eintrag (eine Gruppe kann nie zweimal als Uebertrag erscheinen; neu gebucht geht vor)
    FROM (SELECT DISTINCT ON (x->>'g') x AS g FROM jsonb_array_elements(v_tg) x
          WHERE x->>'g' IS NOT NULL ORDER BY x->>'g', (x->>'b')::boolean) d
    CROSS JOIN LATERAL (SELECT sum(t.amount) FILTER (WHERE t.account_id = v_acct AND t.category::text = 'transfer') AS amt,
                               COALESCE(-sum(t.amount) FILTER (WHERE t.category::text = 'fee'), 0) AS fee,
                               COALESCE(bool_or(t.account_id = v_acct AND t.category::text = 'fee'), false) AS fee_here
                        FROM finance.transactions t WHERE t.group_id = (g->>'g')::uuid) s
    LEFT JOIN LATERAL (SELECT a.name, finance.fn_account_label(a.emoji, a.account_type, a.name) AS label FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id
                       WHERE t.group_id = (g->>'g')::uuid AND t.account_id <> v_acct AND t.category::text = 'transfer' ORDER BY t.id LIMIT 1) pa ON true
    WHERE g->>'g' IS NOT NULL AND s.amt IS NOT NULL;
    v_lump := COALESCE((v_final->>'difference')::numeric, 0);
    v_settled := COALESCE((v_prep->>'pending_settled')::numeric, 0);
    v_outlook := finance.fn_account_outlook(v_acct);
    -- die Antwort sagt es gleich (report): dieselbe Lage kommt nicht noch einmal als eigene Meldung (finance.fn_account_short_due).
    -- Nur wenn der Owner sie liest: schickt ein Mitglied den Auszug, bekommt der Owner seine Warnung trotzdem.
    IF (v_outlook->>'shortfall')::numeric > 0 AND p->>'chat_id' = finance.fn_owner_reminder_chat('remind_account_short')::text THEN
        PERFORM finance.fn_account_short_told(v_acct, (v_outlook->>'min_projected')::numeric < 0);
    END IF;

    RETURN jsonb_build_object('ok', true,
        'statement_id', v_stmt,
        'has_card_bill', jsonb_array_length(v_prep->'card_bills') > 0,
        'booked_count', jsonb_array_length(v_prep->'matched')
                        + (SELECT count(*) FROM jsonb_array_elements(v_prep->'already_booked') e WHERE e ? 'fee_add')::int
                        + CASE WHEN COALESCE((v_prep->>'interest_correction')::numeric, 0) <> 0 THEN 1 ELSE 0 END
                        + CASE WHEN COALESCE((v_prep->>'legacy_returns')::numeric, 0) <> 0 THEN 1 ELSE 0 END,
        'transfers', v_transfers,
        'rest_outflow', GREATEST(-(v_lump - v_settled), 0),
        'rest_inflow', GREATEST(v_lump - v_settled, 0),
        'unmatched_in', (v_prep->>'unmatched_in')::numeric,
        'unmatched_out', (v_prep->>'unmatched_out')::numeric,
        'rest_other', v_lump - v_settled - (v_prep->>'unmatched_in')::numeric - (v_prep->>'unmatched_out')::numeric,
        'rest_unexplained', (v_prep->>'rest_unexplained')::numeric,
        'export_gap', (v_prep->>'export_gap')::numeric,
        'rest_kind', v_prep->>'rest_kind',
        'difference_candidates', v_prep->'difference_candidates',
        'lump_offsets', (SELECT COALESCE(jsonb_agg((o - 'account_id' - 'lump_tx_id') || jsonb_build_object('balance_after',
                             (SELECT balance FROM finance.account_balances b WHERE b.account_id = (o->>'account_id')::int))), '[]'::jsonb)
                         FROM jsonb_array_elements(v_offsets) o),
        'transfers_unclear', (SELECT COALESCE(jsonb_agg(jsonb_build_object('account_name', COALESCE(m->>'other_account_name', m->>'name'), 'account_label', COALESCE(m->>'other_account_label', m->>'label'),
                                  'amount', (m->>'amount')::numeric, 'date', (m->>'line_date')::date)
                                  ORDER BY (m->>'line_idx')::int), '[]'::jsonb)
                              FROM jsonb_array_elements(v_prep->'blocked') m WHERE m->>'reason' = 'partner_lump_possible'),
        'pending_settled', v_settled,
        'trades_blocked', COALESCE(v_prep->'trades_blocked', '[]'::jsonb),
        'export_unknown', COALESCE(v_prep->'export_unknown', '[]'::jsonb),
        'booked_tx_ids', to_jsonb(v_ids),
        'drift_amount', v_drift,
        'lump_amount', v_lump,
        'skipped_occurrences', jsonb_array_length(v_skipped),
        'redated_count', jsonb_array_length(v_prep->'moved_legs') + (SELECT count(*) FROM jsonb_array_elements(v_prep->'already_booked') e WHERE (e->>'tx_date')::date > (v_prep->>'period_end')::date),
        'learned_keys', cardinality(v_keys),
        'learned_accounts', COALESCE(v_prep->'learned_accounts', '[]'::jsonb),
        'plan_adjusted', v_adjusted, 'loan_payments_resplit', v_resplit,
        'savings_plan_estimated', v_spe,
        'unknown_mandates', v_prep->'unknown_mandates',
        'balance_after', (SELECT balance FROM finance.account_balances WHERE account_id = v_acct),
        'balance_at_period_end', CASE WHEN p->>'source' = 'file' THEN (v_prep->>'closing_balance')::numeric END,
        'after_period', CASE WHEN p->>'source' = 'file' THEN COALESCE((v_prep->>'after_period')::numeric, 0) END,
        'outlook', v_outlook,
        'report', finance.fn_statement_report(v_prep->>'account_label', v_prep->>'currency', (v_prep->>'period_end')::date,
                                                 (v_prep->>'open_difference')::numeric, v_outlook, core.fn_today(),
                                                 -- nur solange der gebuchte Stand der von gestern ist: sonst steht von heute schon etwas im System
                                                 CASE WHEN (SELECT balance FROM finance.account_balances WHERE account_id = v_acct) = (v_prep->>'closing_balance')::numeric
                                                      THEN (v_prep->>'after_period')::numeric END),
        -- jede Zeile in v_prep->'trades' ist oben gebucht (sonst RAISE)
        'trades_by_kind', (SELECT jsonb_build_object(
                'buy', jsonb_build_object('count', count(*) FILTER (WHERE k = 'buy'),
                                          'amount', COALESCE(sum(amt) FILTER (WHERE k = 'buy'), 0)),
                'sell', jsonb_build_object('count', count(*) FILTER (WHERE k = 'sell'),
                                           'amount', COALESCE(sum(amt) FILTER (WHERE k = 'sell'), 0)),
                -- wie die Buchungs-Schleife: jede andere Art (auch ohne kind) bucht fn_book_dividend
                'dividend', jsonb_build_object('count', count(*) FILTER (WHERE COALESCE(k, '') NOT IN ('buy', 'sell', 'reward')),
                                               'amount', COALESCE(sum(amt) FILTER (WHERE COALESCE(k, '') NOT IN ('buy', 'sell', 'reward')), 0)),
                'reward', jsonb_build_object('count', count(*) FILTER (WHERE k = 'reward'),
                                             'names', COALESCE(jsonb_agg(DISTINCT nm ORDER BY nm) FILTER (WHERE k = 'reward' AND nm IS NOT NULL), '[]'::jsonb)))
            FROM (SELECT x->>'kind' AS k, (x->>'amount')::numeric AS amt, COALESCE(x->>'name', x->>'symbol') AS nm
                  FROM jsonb_array_elements(COALESCE(v_prep->'trades', '[]'::jsonb)) x) t),
        -- nach dem Buchen gelesen: last_reconciled_at dieses Kontos ist schon neu
        'statements_due', (SELECT COALESCE(jsonb_agg(jsonb_build_object('name', e->>'name', 'label', e->>'label', 'covered_until', e->'covered_until')
                                                     ORDER BY o), '[]'::jsonb)
                           FROM jsonb_array_elements(finance.fn_statements_due()->'accounts') WITH ORDINALITY d(e, o)));
END;
$$;
