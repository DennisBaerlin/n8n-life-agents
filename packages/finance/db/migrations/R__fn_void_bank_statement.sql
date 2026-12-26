-- ============================================================
-- fn_void_bank_statement (ATOMIC WRITE) -- den letzten Kontoabgleich eines Kontos zuruecknehmen (Auszug oder Chat)
--   Nur der juengste Abgleich (LIFO, juengste Zeile in finance.reconciliations): jeder spaetere Abgleich baut auf ihm auf.
--   Gehoert die Zeile zu einem Kontoauszug (kind statement), nimmt es in einer Transaktion zurueck: die Abgleich-Zeilen
--   des Auszugs, alle Buchungen mit seiner Herkunft (bank_statement_id, je Gruppe ueber fn_void_transaction — Kredit-/
--   Sparplan-/Reserve-Folgen inklusive), die beim Abgleich gesetzten Skips (bank_statements.skipped), die gelernten
--   Schluessel (learned_key_ids), den Abgleichsstand davor (bank_statements.prev_last_reconciled_*) und das Aggregat
--   selbst (gibt den Zeitraum fuer ein erneutes Einspielen frei). Ein Handeintrag, den der Auszug als Sparplan-Ausfuehrung
--   verknuepft hat (linked_tx_ids), bleibt und verliert nur Termin und Reserve; ersetzte Stueckzahlen (replaced_shares) gehen auf den
--   alten Wert zurueck, und wurde seither so viel verkauft, dass der Bestand nicht reicht, lehnt es ab. Bewusst nicht: eine gelernte Kontonummer und
--   Plan-Anpassungen (eigene Stammdaten-Aenderungen; Korrektur ueber set_account / set_recurring_payment).
--   Chat-Abgleich (kind chat, auch Sammel-Abgleich): Stand davor exakt aus der Zeile (auch NULL), genau ihre Skips weg,
--   Zeile weg, dann die Korrekturbuchung ueber fn_void_transaction (Reihenfolge wegen FK RESTRICT).
--   Rueckfall ohne Zeilen (Sicherung von vor der Abgleich-Liste): der juengste Auszug wie oben.
--   Kaeufe/Verkaeufe, die nur wegen dieses Standes gegengebucht waren, zaehlen danach wieder (fn_release_trade_offsets).
--   Skips beider Arten gibt fn_reconciliation_release_skips frei (Dauerauftrag zwischen zwei Konten: Uebergabe an
--   den Abgleich des anderen Kontos, Grenze Karenz dort); beim Auszug auch die an seine Zeilen uebergebenen.
--   Ruecknahmen laufen nacheinander (Transaktions-Sperre auf festem Schluessel, vor der Konto-Sperre): unter den Wegen
--   des Nutzers loeschen nur sie Abgleich-Zeilen (sonst nur fn_clear_e2e_data und das Loeschen eines Kontos), und ein an
--   ein anderes Konto uebergebener Skip ginge zwischen zwei gleichzeitigen Ruecknahmen verknuepfter Konten verloren.
--   Partner-Konten sperrt sie bewusst nicht: die Sperr-Reihenfolge gegenueber anderen Schreibern (Transfer-Buchung,
--   Sammel-Abgleich) bleibt so ohne neue Verklemmung. Grenze: Laeuft im selben Augenblick ein Abgleich des Partnerkontos,
--   kann die Freigabe dessen neuen Stand noch nicht sehen und einen Skip in dessen bestaetigtem Zeitraum freigeben.
--   Kredit: Ein freigegebener Raten-Termin ist wieder offen, sein Zins gehoert wieder einer Zahlung. Darum teilt die Ruecknahme die Zahlungen aller Kredite,
--   die ueber das Konto laufen, neu auf (fn_loan_recompute), erst nach den Skips; truege ein umgeschuldeter Kredit dadurch wieder Schuld, lehnt sie ab.
--   Void-Schutz: liegt ein Transfer-Bein dieses Auszugs auf einem anderen Konto, das an dessen Datum schon abgeglichen
--   ist (dessen Auszug kam danach), -> {ok:false, code:'partner_reconciled', account, account_label} ohne Write (erst dort
--   zuruecknehmen).
--   Vom Auszug verschobene Buchungen (redated) bekommen ihr altes Datum zurueck; laege eine damit auf einem anderen Konto diesseits statt
--   jenseits eines seither bestaetigten Standes, lehnt es ab (fn_statement_redate_undo).
--   Eine Verrechnung mit dem Rest eines Gegenkontos (apply, partner_lump): das Gegenbein liegt in dessen bestaetigtem Zeitraum,
--   der Schutz greift also, bis dessen Auszug zurueck ist; dabei faellt der geminderte Rest weg, nichts ist wiederherzustellen.
--   Eingabe jsonb: account_id; reconciliation_id bzw. im Rueckfall bank_statement_id (opt, aus effective des Probelaufs:
--   die Karte zeigte genau diese Zeile bzw. diesen Auszug).
--   RUECKGABE: {ok:true, kind statement|chat, voided_tx_count, confirmed_at (zurueckgenommener Stichtag),
--   restored_last_reconciled_at, confirmed_until_after (fn_account_confirmed_until danach; Datum der Karte),
--   period_start/period_end (nur statement), card_lines (Wirkung der ganzen Ruecknahme je Konto, wieder zaehlende Kaeufe/
--   Verkaeufe, neu aufgeteilte Kredit-Zahlungen (fn_loan_resplit); beim Chat dazu Saldo am Stichtag und Hinweise),
--   reverted_loans [{loan_id, status}] (wieder laufende Kredite), effective {reconciliation_id | bank_statement_id}}
--   | {ok:false, code?, account?, account_label?, reason}: nichts zurueckzunehmen; Saldo danach erneut bestaetigt
--   (last_reconciled_at <> Stichtag); code partner_reconciled; code loan_replaced (der Auszug buchte an einem umgeschuldeten Kredit); code stale_card (reconciliation_id nicht mehr die
--   juengste, bzw. der Auszug des Rueckfalls nicht mehr der juengste oder inzwischen eine Zeile da); code not_undoable (nachgetragene Zeile ohne gemerkten Stand davor); Ablehnung von fn_void_transaction.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_void_bank_statement(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_acct  INT := (p->>'account_id')::int;
    v_want  INT := NULLIF(p->>'reconciliation_id', '')::int;
    v_want_stmt INT := NULLIF(p->>'bank_statement_id', '')::int;
    v_stale JSONB := jsonb_build_object('ok', false, 'code', 'stale_card',
        'reason', 'The balance of this account was confirmed again after the confirmation card was shown; nothing was '
               || 'taken back. Ask the user whether to take back the newest reconciliation instead.');
    v_rec   finance.reconciliations%ROWTYPE;
    v_s     finance.bank_statements%ROWTYPE;
    v_last  DATE;
    v_tx    INT;
    v_r     JSONB;
    v_n     INT := 0;
    v_partner TEXT;
    v_partner_label TEXT;
    v_cur   TEXT;
    v_until DATE;
    v_card  JSONB := '[]'::jsonb;
    v_open  INT;
    v_rows_skipped JSONB;
    v_before JSONB;             -- Salden der betroffenen Konten vor dem ersten Loeschen
    v_trades JSONB;
    v_text  TEXT;
    v_loans INT[];              -- Kredite, die ueber dieses Konto laufen: ein wieder offener Termin aendert die Aufteilung ihrer Zahlungen
    v_split JSONB;
    v_again JSONB := '[]'::jsonb;
BEGIN
    -- Ruecknahmen nacheinander, Grund im Kopf
    PERFORM pg_advisory_xact_lock(hashtext('finance.reconciliation_takeback'));
    v_loans := finance.fn_loan_lock_account(v_acct);
    PERFORM 1 FROM finance.account_balances WHERE account_id = v_acct FOR UPDATE;
    SELECT * INTO v_rec FROM finance.reconciliations WHERE account_id = v_acct ORDER BY id DESC LIMIT 1;
    IF (v_want IS NOT NULL AND v_rec.id IS DISTINCT FROM v_want) OR (v_want_stmt IS NOT NULL AND v_rec.id IS NOT NULL) THEN
        RETURN v_stale;
    END IF;
    SELECT last_reconciled_at, currency INTO v_last, v_cur FROM finance.accounts WHERE id = v_acct;
    v_split := finance.fn_loan_split_state(v_loans);

    IF v_rec.id IS NOT NULL AND v_rec.bank_statement_id IS NULL THEN
        -- Chat-Abgleich
        IF NOT v_rec.prev_known THEN
            RETURN jsonb_build_object('ok', false, 'code', 'not_undoable',
                'reason', 'The latest reconciliation of this account (confirmed on ' || v_rec.reconciled_at || ') was made '
                       || 'before undo was possible, so it cannot be taken back. If the balance is wrong, reconcile the '
                       || 'account again with the real current balance.');
        END IF;
        IF v_last IS DISTINCT FROM v_rec.reconciled_at THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The confirmed balance of this account no longer matches its latest reconciliation (on '
                       || v_rec.reconciled_at || '); it cannot be taken back on its own.');
        END IF;
        SELECT jsonb_object_agg(x.id, COALESCE(finance.fn_get_balance(x.id), 0)) INTO v_before
        FROM (SELECT v_acct AS id UNION SELECT loan_account_id FROM finance.loans WHERE id = ANY (v_loans)) x;
        BEGIN
            PERFORM finance.fn_loan_reallocate(l, true) FROM unnest(v_loans) l;
            v_open := finance.fn_reconciliation_release_skips(v_acct, v_rec.skipped);
            UPDATE finance.accounts
            SET last_reconciled_balance = v_rec.prev_last_reconciled_balance,
                last_reconciled_at      = v_rec.prev_last_reconciled_at
            WHERE id = v_acct;
            DELETE FROM finance.reconciliations WHERE id = v_rec.id;
            IF v_rec.reconciliation_tx_id IS NOT NULL THEN
                v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_rec.reconciliation_tx_id));
                IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                    RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = COALESCE(v_r->>'reason', 'the correction booking could not be taken back');
                END IF;
                v_n := COALESCE((v_r->>'deleted_count')::int, 1);
            END IF;
            v_again := finance.fn_loan_recompute(v_loans, v_acct);
            v_trades := finance.fn_release_trade_offsets(v_acct);
        EXCEPTION WHEN SQLSTATE 'FN001' THEN
            RETURN jsonb_build_object('ok', false, 'reason', SQLERRM);
        END;
        v_until := finance.fn_account_confirmed_until(v_acct);
        v_card := jsonb_build_array(jsonb_build_object('label', 'finance.label.confirmed_balance', 'kind', 'tpl',
                      'value', 'finance.tpl.balance_on_date',
                      'params', jsonb_build_object('balance', core.fn_ui_money(v_rec.confirmed_balance, v_cur),
                                                   'date', core.fn_ui_date(v_rec.reconciled_at))))
               || finance.fn_takeback_effect_lines(v_before, v_acct) || v_trades || (finance.fn_loan_resplit(v_split, v_loans)->'card_lines')
               || CASE WHEN v_until IS NULL
                       THEN jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.reconciliation_void_none'))
                       ELSE jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.reconciliation_void',
                                'params', jsonb_build_object('date', core.fn_ui_date(v_until), 'from', core.fn_ui_date(v_until + 1))))
                  END
               || CASE WHEN v_open = 0 THEN '[]'::jsonb
                       ELSE jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.reconciliation_reopened'
                                || CASE WHEN v_open = 1 THEN '_one' ELSE '' END,
                                'params', jsonb_build_object('n', v_open)))
                  END;
        RETURN jsonb_build_object('ok', true, 'kind', 'chat', 'voided_tx_count', v_n,
            'confirmed_at', v_rec.reconciled_at, 'restored_last_reconciled_at', v_rec.prev_last_reconciled_at,
            'confirmed_until_after', v_until, 'card_lines', v_card, 'reverted_loans', v_again,
            'effective', jsonb_build_object('reconciliation_id', v_rec.id));
    END IF;

    -- Kontoauszug: der Auszug der juengsten Zeile, ohne Zeilen (Rueckfall) der juengste Auszug
    IF v_rec.id IS NOT NULL THEN
        SELECT * INTO v_s FROM finance.bank_statements WHERE id = v_rec.bank_statement_id;
    ELSE
        SELECT * INTO v_s FROM finance.bank_statements WHERE account_id = v_acct ORDER BY period_end DESC LIMIT 1;
        IF v_want_stmt IS NOT NULL AND v_s.id IS DISTINCT FROM v_want_stmt THEN
            RETURN v_stale;
        END IF;
    END IF;
    IF v_s.id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'Nothing to take back: this account has no reconciliation and no imported statement.');
    END IF;
    IF v_last IS DISTINCT FROM v_s.period_end THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The balance was confirmed again after this statement (on ' || v_last
                   || '); the statement can no longer be taken back on its own.');
    END IF;
    -- Void-Schutz (Bank-Import-Modul): ein Transfer-Bein dieses Auszugs auf einem anderen Konto, das an dessen Datum
    -- schon abgeglichen ist, steckt in dessen bestaetigtem Stand -> Loeschen wuerde ihn still falsch machen.
    SELECT a.name, finance.fn_account_label(a.emoji, a.account_type, a.name) INTO v_partner, v_partner_label
    FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id
    WHERE t.account_id <> v_acct
      AND t.bank_statement_id = v_s.id   -- apply stempelt jedes Bein seiner Gruppen
      AND finance.fn_reconciled_reason(t.account_id, t.transaction_date) IS NOT NULL
    ORDER BY a.name LIMIT 1;
    IF v_partner IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'partner_reconciled', 'account', v_partner, 'account_label', v_partner_label,
            'reason', 'This statement booked a transfer with "' || v_partner_label || '", whose balance was confirmed afterwards - '
                   || 'take back the latest statement of "' || v_partner_label || '" first.');
    END IF;

    -- vor dem Loeschen: Der Storno einer einzelnen Buchung nennte sonst den Weg fuer sie allein
    v_r := finance.fn_loan_replaced_refusal(ARRAY(SELECT loan_id FROM finance.transactions WHERE bank_statement_id = v_s.id AND loan_id IS NOT NULL), '{}', 'take this reconciliation back', v_acct);
    IF v_r IS NOT NULL THEN
        RETURN v_r;
    END IF;

    -- eigenes Konto, die Kreditkonten und jedes, auf dem eine Gruppe des Auszugs ein Bein hat (Umbuchung, Kreditrate)
    SELECT jsonb_object_agg(x.id, COALESCE(finance.fn_get_balance(x.id), 0)) INTO v_before
    FROM (SELECT v_acct AS id UNION SELECT loan_account_id FROM finance.loans WHERE id = ANY (v_loans)
          UNION SELECT t.account_id FROM finance.transactions t
          WHERE t.bank_statement_id = v_s.id
             OR t.group_id IN (SELECT g.group_id FROM finance.transactions g WHERE g.bank_statement_id = v_s.id)) x;
    BEGIN
        PERFORM finance.fn_loan_reallocate(l, true) FROM unnest(v_loans) l;
        -- erst die Zeilen (sie schuetzen die Korrekturbuchungen per FK RESTRICT), dann die Buchungen; ihre Skips enthalten
        -- auch die vom anderen Konto uebergebenen
        WITH d AS (DELETE FROM finance.reconciliations WHERE bank_statement_id = v_s.id RETURNING skipped)
        SELECT COALESCE(jsonb_agg(e), '[]'::jsonb) INTO v_rows_skipped FROM d, jsonb_array_elements(d.skipped) e;
        -- Verknuepfungen vor den Buchungen: ein verknuepfter Kauf haelt Geld des Sparziels, das eine Einzahlung dieses Auszugs brachte
        v_r := finance.fn_release_savings_links(v_s.linked_tx_ids);
        IF v_r IS NOT NULL THEN
            RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = v_r->>'reason';
        END IF;
        LOOP
            SELECT id INTO v_tx FROM finance.transactions WHERE bank_statement_id = v_s.id ORDER BY id DESC LIMIT 1;
            EXIT WHEN v_tx IS NULL;
            v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = COALESCE(v_r->>'reason', 'a booking could not be taken back');
            END IF;
            v_n := v_n + COALESCE((v_r->>'deleted_count')::int, 1);
            v_again := v_again || (v_r->'reverted_loans');
            v_tx := NULL;
        END LOOP;

        -- nach dem Storno: erst dann zaehlen die Verkaeufe dieses Auszugs nicht mehr. Erst das Datum, dann die Stueck: am
        -- verschobenen Tag kann der Kauf vor einem Split liegen, dort gilt seine alte Stueckzahl nicht
        v_text := finance.fn_statement_redate_undo(v_acct, v_s.redated, v_s.created_at);
        IF v_text IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = v_text; END IF;
        v_text := finance.fn_statement_write_shares(v_s.replaced_shares, true);
        IF v_text IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = v_text; END IF;
        PERFORM finance.fn_reconciliation_release_skips(v_acct, v_s.skipped || v_rows_skipped);
        v_again := v_again || finance.fn_loan_recompute(v_loans, v_acct);
        DELETE FROM finance.recurring_payment_keys WHERE id = ANY(v_s.learned_key_ids);

        UPDATE finance.accounts
        SET last_reconciled_balance = v_s.prev_last_reconciled_balance,
            last_reconciled_at      = v_s.prev_last_reconciled_at
        WHERE id = v_acct;
        DELETE FROM finance.bank_statements WHERE id = v_s.id;
        v_trades := finance.fn_release_trade_offsets(v_acct);
    EXCEPTION WHEN SQLSTATE 'FN001' THEN
        RETURN jsonb_build_object('ok', false, 'reason', SQLERRM);
    END;

    RETURN jsonb_build_object('ok', true, 'kind', 'statement', 'voided_tx_count', v_n,
        'period_start', v_s.period_start, 'period_end', v_s.period_end, 'confirmed_at', v_s.period_end,
        'restored_last_reconciled_at', v_s.prev_last_reconciled_at,
        'confirmed_until_after', finance.fn_account_confirmed_until(v_acct),
        'card_lines', finance.fn_takeback_effect_lines(v_before, v_acct) || v_trades || (finance.fn_loan_resplit(v_split, v_loans)->'card_lines'), 'reverted_loans', v_again,
        'effective', CASE WHEN v_rec.id IS NOT NULL THEN jsonb_build_object('reconciliation_id', v_rec.id)
                          ELSE jsonb_build_object('bank_statement_id', v_s.id) END);
END;
$$;

-- ============================================================
-- fn_takeback_effect_lines (READ, Hilfs-fn von fn_void_bank_statement) -- Karten-Zeilen: Wirkung einer Ruecknahme je Konto
--   Eingabe: p_before {account_id: Saldo vorher}, p_own (eigenes Konto).
--   Rueckgabe: je Konto eine Zeile (Aenderung = Saldo jetzt - vorher, neuer Saldo), das eigene zuerst; andere nur, wenn sie
--   sich geaendert haben.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_takeback_effect_lines(p_before jsonb, p_own int)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object('label', 'finance.label.void_balance_effect', 'kind', 'tpl',
               'value', 'finance.tpl.void_balance_effect',
               'params', jsonb_build_object('account', finance.fn_account_label(a.emoji, a.account_type, a.name),
                   'change', core.fn_ui_money(x.now - x.old, a.currency, true),
                   'balance', core.fn_ui_money(x.now, a.currency)))
               ORDER BY a.id = p_own DESC, a.id), '[]'::jsonb)
    FROM (SELECT b.key::int AS id, b.value::numeric AS old, COALESCE(finance.fn_get_balance(b.key::int), 0) AS now
          FROM jsonb_each_text(p_before) b) x
    JOIN finance.accounts a ON a.id = x.id
    WHERE a.id = p_own OR x.now <> x.old;
$$;

-- ============================================================
-- fn_reconciliation_release_skips (ATOMIC WRITE, Hilfs-fn von fn_void_bank_statement) -- Skips eines zurueckgenommenen Abgleichs freigeben
--   Loescht die Skips der Liste p_skipped (Handles wie fn_reconcile_account.skipped) des Kontos p_account_id.
--   Ein Skip eines Dauerauftrags zwischen zwei Konten bleibt, wenn das andere Konto an der Faelligkeit abgeglichen ist
--   (dort steckt das Vorkommen im bestaetigten Stand und ist nicht mehr buchbar). Er geht an den fruehesten Abgleich des
--   anderen Kontos ueber, der die Faelligkeit abdeckt (reconciliations.skipped): dessen Ruecknahme gibt ihn frei, ein
--   juengerer dort nicht, solange der fruehere die Faelligkeit weiter bestaetigt. Hat das andere Konto keine solche
--   Zeile (Sicherung von vor der Abgleich-Liste, Altbestand), bleibt der Skip stehen.
--   Bewusste Grenze: geprueft wird die Faelligkeit gegen den Stichtag des anderen Kontos, ohne die Karenz, um die der
--   Abgleich vor dem Stichtag aufhoert zu ueberspringen (fn_reconcile_open_due). Ein Termin, der in dieser Karenz faellig
--   ist und erst nach dem Stichtag abgebucht wird (etwa am Monatsrand), bleibt uebersprungen, obwohl er dort noch
--   buchbar waere.
--   Aufrufer laesst Ruecknahmen nacheinander laufen (fn_void_bank_statement).
--   Eingabe: p_account_id, p_skipped (jsonb-Array).
--   RUECKGABE: int, Anzahl wieder offener Termine (Zahlungen und Zinsen).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_reconciliation_release_skips(p_account_id int, p_skipped jsonb)
RETURNS int LANGUAGE plpgsql AS $$
DECLARE
    k   RECORD;
    v_n INT := 0;
    v_i INT;
BEGIN
    FOR k IN
        SELECT DISTINCT s.recurring_payment_id, s.due_date,
               CASE WHEN rp.account_id = p_account_id THEN rp.target_account_id ELSE rp.account_id END AS other_id
        FROM jsonb_array_elements(p_skipped) x
        JOIN finance.recurring_payment_skips s ON s.recurring_payment_id = (x->>'recurring_payment_id')::int
                                              AND s.due_date = (x->>'due_date')::date
        JOIN finance.recurring_payments rp ON rp.id = s.recurring_payment_id
        WHERE x ? 'recurring_payment_id'
    LOOP
        IF k.other_id IS NOT NULL AND finance.fn_reconciled_reason(k.other_id, k.due_date) IS NOT NULL THEN
            UPDATE finance.reconciliations
            SET skipped = skipped || jsonb_build_array(jsonb_build_object('recurring_payment_id', k.recurring_payment_id,
                                                                          'due_date', k.due_date))
            WHERE id = (SELECT r.id FROM finance.reconciliations r
                        WHERE r.account_id = k.other_id AND r.reconciled_at >= k.due_date ORDER BY r.id LIMIT 1);
        ELSE
            DELETE FROM finance.recurring_payment_skips
            WHERE recurring_payment_id = k.recurring_payment_id AND due_date = k.due_date;
            v_n := v_n + 1;
        END IF;
    END LOOP;
    DELETE FROM finance.interest_skips s
    USING (SELECT DISTINCT (x->>'interest_period_end')::date AS pe FROM jsonb_array_elements(p_skipped) x
           WHERE x ? 'interest_period_end') i
    WHERE s.account_id = p_account_id AND s.period_end = i.pe;
    GET DIAGNOSTICS v_i = ROW_COUNT;
    RETURN v_n + v_i;
END;
$$;
