-- ============================================================
-- fn_set_account (ATOMIC WRITE)
--   Aendert Konto-Stammdaten (partielles Update: nur uebergebene, nicht-leere Felder;
--   "nicht gesendet = unveraendert" via COALESCE(NULLIF(...), spalte)).
--   Bewusst nicht aenderbar: account_type (haengt an depot-needs-settlement-CHECK,
--   loan=negativ, depot=keine Tx), currency (Betraege sind nativ gespeichert -> retroaktiv
--   Korruption), status (-> fn_close_account), last_reconciled_* (-> fn_reconcile_account).
--   Eingabe jsonb: account_id (im n8n via fn_resolve_account aufgeloest), name, bank,
--   account_number, owner_person_id (Slug, im Tool aufgeloest; leer=unveraendert), notes,
--   fixed_deposit_maturity_date (auch relativ, nicht aufloesbar -> code:'invalid_date'), fixed_deposit_auto_renew,
--   ownership/has_transmortal_poa (Nachlass-Attribute, geschlossene ownership-Liste per CHECK; leer=unveraendert).
--   Kontonummer in der Normalform fn_normalize_account_number; eine IBAN-foermige Nummer mit falscher Pruefziffer ->
--   {ok:false, code:'invalid_iban'}; schon bei einem anderen aktiven
--   Konto vergeben -> {ok:false, reason} ohne Write (UNIQUE-Index = Backstop). remove_account_number = true entfernt die
--   Nummer (Korrekturweg fuer eine falsch zugeordnete bzw. gelernte IBAN, die sonst beim richtigen Konto
--   als Dublette abgelehnt wuerde); zusammen mit account_number -> {ok:false, code:'conflicting_input'}.
--   settlement_id (= Spalte settlement_account_id; im Tool aufgeloest; leer=unveraendert): Verrechnungskonto, Pruefung
--   fn_settlement_account_reason (nur Depot/P2P; P2P = das Girokonto, auf das der Anbieter auszahlt, Bank-Import-Modul)
--   -> sonst {ok:false, reason}.
--   Bankwechsel setzt den Depot-Kalender accounts.plan_execution_days zurueck (NULL = unbekannt): er beschreibt die
--   Ausfuehrungstage der alten Bank (fn_resolve_plan_schedule belegt neu vor bzw. fragt einmal nach).
--   min_balance: Puffer je Konto in Kontowaehrung fuer die Kontovorschau (fn_account_outlook);
--   nur Geld-Konten, >= 0 (sonst {ok:false}; CHECK finance_accounts_min_balance_chk = Backstop). min_balance_default =
--   true setzt zurueck auf den Standard (NULL = core.config coverage_buffer_eur); zusammen mit min_balance ->
--   {ok:false, code:'conflicting_input'}. min_balance und everyday_amount als Text in deutscher oder einfacher Schreibweise
--   ("1.200" = 1200); unlesbar oder mehrdeutig -> {ok:false, reason}.
--   everyday_amount: Alltagsausgaben des Kontos in Kontowaehrung, je everyday_unit (day|week|month, Default month; die fn
--   rechnet auf den Monat um, fn_monthly_equivalent); hat Vorrang vor der Schaetzung (fn_account_everyday_per_day). Nur
--   Geld-Konten, >= 0 (sonst {ok:false}; CHECK finance_accounts_everyday_monthly_chk = Backstop), unbekannte Einheit ->
--   {ok:false, code:'invalid_unit'}. everyday_default = true setzt zurueck auf die Schaetzung aus den Kontoauszuegen (NULL);
--   zusammen mit everyday_amount -> {ok:false, code:'conflicting_input'}.
--   emoji (Listen-Zeichen, VS16 wird bereinigt; sonst {ok:false, code:'invalid_emoji'} mit der Liste, CHECK = Backstop);
--   emoji_default = true setzt zurueck auf das Zeichen der Kontoart (NULL); beides zugleich -> conflicting_input.
--   Ein neuer name mit fuehrendem Listen-Zeichen -> {ok:false, code:'emoji_in_name'}.
--   Bargeld-Konto (wallet): Kontonummer oder Festgeld-Feld -> {ok:false}; als Verrechnungskonto lehnt es fn_settlement_account_reason ab; neuer Inhaber hat schon ein aktives Bargeld-Konto
--   -> {ok:false, code:'wallet_exists'} (Spiegel von CHECK finance_accounts_wallet_shape / Index finance_accounts_wallet_person_uq).
--   fx_rate + fx_rate_unit (+ fx_rate_date): Wechselkurs der Kontowaehrung von Hand ueber fn_set_manual_fx_rate (dessen
--   {ok:false} kommt unveraendert zurueck, ohne Write); gilt fuer die Waehrung, nicht nur fuer dieses Konto.
--   expense_id + expense_kind: eine Einzelausgabe aus einem Kontoauszug umsortieren (fn_set_statement_expense, dessen Rueckgabe
--   kommt unveraendert zurueck); mit jedem anderen gesetzten Feld -> {ok:false, code:'conflicting_input'}.
--   RUECKGABE: {ok:true, account_id, emoji (wirksam), label, min_balance (wirksam, NULL = Standard), everyday_monthly (wirksam, NULL = Schaetzung), effective, card_lines, everyday_source +
--   everyday_per_month (nur wenn sich der Alltag aendert: was jetzt gilt; Betrag nur bei source account/estimate), fx_manual? (Rueckgabe von
--   fn_set_manual_fx_rate ohne ok/card_lines)}. RAISE nur bei not-found (Resolve haette greifen muessen).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_account(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id     INT  := (p->>'account_id')::int;
    v_number TEXT := finance.fn_normalize_account_number(p->>'account_number');
    v_taken  TEXT;
    v_dates  JSONB;
    v_settle INT;
    -- dieselbe Ja-Liste wie die Karte (tool_set_account): alles andere = nicht entfernen, nie ein Cast-Fehler
    v_remove BOOLEAN := lower(btrim(COALESCE(p->>'remove_account_number', ''))) IN ('true', 't', 'yes', 'y', 'on', '1');
    v_mb_def BOOLEAN := lower(btrim(COALESCE(p->>'min_balance_default', ''))) IN ('true', 't', 'yes', 'y', 'on', '1');
    v_mb     NUMERIC;
    v_ev_def BOOLEAN := lower(btrim(COALESCE(p->>'everyday_default', ''))) IN ('true', 't', 'yes', 'y', 'on', '1');
    v_ev     NUMERIC;
    v_ev_un  TEXT    := COALESCE(NULLIF(lower(btrim(p->>'everyday_unit')), ''), 'month');
    v_em_def BOOLEAN := lower(btrim(COALESCE(p->>'emoji_default', ''))) IN ('true', 't', 'yes', 'y', 'on', '1');
    v_emoji  TEXT    := finance.fn_account_emoji_clean(p->>'emoji');
    v_res    JSONB;
    v_fx     JSONB;
BEGIN
    -- relative Datumsangabe ("in 2 years") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p, ARRAY['fixed_deposit_maturity_date', 'fx_rate_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    IF NOT EXISTS (SELECT 1 FROM finance.accounts WHERE id = v_id) THEN
        RAISE EXCEPTION 'Account % not found.', v_id;
    END IF;

    IF NULLIF(btrim(COALESCE(p->>'expense_id', '')), '') IS NOT NULL OR NULLIF(btrim(COALESCE(p->>'expense_kind', '')), '') IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM jsonb_each_text(p - 'account_id' - 'expense_id' - 'expense_kind') x
                   WHERE lower(btrim(COALESCE(x.value, ''))) NOT IN ('', 'false')) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'conflicting_input',
                'reason', 'Re-sorting an expense is a call of its own - change other account fields in a second call.');
        END IF;
        RETURN finance.fn_set_statement_expense(p);
    END IF;

    IF v_remove AND v_number IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'conflicting_input',
            'reason', 'Either set a new account number or remove it - not both in one call.');
    END IF;

    -- Puffer je Konto: Wert-Guard wie der CHECK (nur Geld-Konto, >= 0), vor dem Write
    -- Betraege in deutscher Schreibweise ("1.200" = 1200, "12,50"); eine JSON-Zahl bleibt, wie sie ist
    v_mb := CASE WHEN jsonb_typeof(p->'min_balance') = 'number' THEN (p->>'min_balance')::numeric ELSE finance.fn_parse_numeric_or_null(p->>'min_balance', true) END;
    v_ev := CASE WHEN jsonb_typeof(p->'everyday_amount') = 'number' THEN (p->>'everyday_amount')::numeric ELSE finance.fn_parse_numeric_or_null(p->>'everyday_amount', true) END;
    v_taken := CASE WHEN v_mb IS NULL AND NULLIF(btrim(p->>'min_balance'), '') IS NOT NULL THEN 'min_balance'
                    WHEN v_ev IS NULL AND NULLIF(btrim(p->>'everyday_amount'), '') IS NOT NULL THEN 'everyday_amount' END;
    IF v_taken IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_taken || ' must be a plain amount, got ' || (p->>v_taken) || '. Ask the user for the amount.');
    END IF;
    IF v_mb_def AND v_mb IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'conflicting_input',
            'reason', 'Either set a minimum balance or reset it to the default - not both in one call.');
    END IF;
    IF v_mb IS NOT NULL AND (v_mb < 0 OR (SELECT account_type FROM finance.accounts WHERE id = v_id) <> 'cash') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A minimum balance must be 0 or more and only applies to a cash account (checking / savings).');
    END IF;

    -- Alltagsausgaben je Konto: Wert-Guard wie der CHECK (nur Geld-Konto, >= 0), vor dem Write
    IF v_ev_def AND v_ev IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'conflicting_input',
            'reason', 'Either set an amount for everyday spending or go back to the estimate - not both in one call.');
    END IF;
    IF v_ev IS NOT NULL AND v_ev_un NOT IN ('day', 'week', 'month') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_unit',
            'reason', 'Everyday spending is given per day, week or month.');
    END IF;
    IF v_ev IS NOT NULL AND (v_ev < 0 OR (SELECT account_type FROM finance.accounts WHERE id = v_id) <> 'cash') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Everyday spending must be 0 or more and only applies to a cash account (checking / savings).');
    END IF;
    IF v_ev IS NOT NULL AND v_ev_un <> 'month' THEN
        v_ev := finance.fn_monthly_equivalent(v_ev, 1, v_ev_un::finance.schedule_unit);
    END IF;

    IF v_em_def AND v_emoji IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'conflicting_input',
            'reason', 'Either set a sign or reset it to the default - not both in one call.');
    END IF;
    IF v_emoji IS NOT NULL AND NOT v_emoji = ANY(finance.fn_account_emoji_choices()) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_emoji',
            'reason', 'This sign is not available. Allowed signs: ' || array_to_string(finance.fn_account_emoji_choices(), ' ')
                   || '. Call tool_send_account_emoji_picker so the user can pick one.');
    END IF;
    IF finance.fn_account_name_without_emoji(NULLIF(p->>'name', '')) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'emoji_in_name',
            'reason', 'An account name must not start with a sign - pass the name without it and the sign in the field emoji.');
    END IF;

    -- eine IBAN-foermige Nummer muss ihre Pruefziffer bestehen (Spiegel-CHECK finance_accounts_iban_chk)
    IF NOT finance.fn_iban_valid(v_number) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_iban',
            'reason', 'The IBAN ' || v_number || ' has wrong check digits - a digit is probably mistyped; ask the user to check it.');
    END IF;

    SELECT finance.fn_account_label(emoji, account_type, name) INTO v_taken FROM finance.accounts
    WHERE account_number = v_number AND status = 'active' AND id <> v_id;
    IF v_taken IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The account number ' || v_number || ' already belongs to the account "' || v_taken || '".');
    END IF;

    -- Verrechnungskonto (Bank-Import-Modul): dieselbe Pruefung wie fn_create_account, Profil nach der neuen Bank. Ein
    -- Bankwechsel prueft auch ein schon gesetztes Verrechnungskonto (ein Geld-Konto darf es nur mit passendem Profil haben).
    v_settle := NULLIF(p->>'settlement_id', '')::int;
    SELECT finance.fn_settlement_account_reason(a.account_type::text, a.currency,
               COALESCE(v_settle, CASE WHEN NULLIF(btrim(p->>'bank'), '') IS NOT NULL THEN a.settlement_account_id END), a.id,
               COALESCE(NULLIF(btrim(p->>'bank'), ''), NULLIF(btrim(a.bank), ''), a.name)) INTO v_taken
    FROM finance.accounts a WHERE a.id = v_id;
    IF v_taken IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_taken);
    END IF;

    -- Bargeld-Konto: Spiegel von CHECK finance_accounts_wallet_shape und Index finance_accounts_wallet_person_uq
    IF EXISTS (SELECT 1 FROM finance.accounts WHERE id = v_id AND account_type = 'wallet') THEN
        IF v_number IS NOT NULL OR NULLIF(p->>'fixed_deposit_maturity_date', '') IS NOT NULL OR NULLIF(p->>'fixed_deposit_auto_renew', '') IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'A cash wallet has no account number and no fixed-deposit terms - leave them empty.');
        END IF;
        SELECT finance.fn_account_label(o.emoji, o.account_type, o.name) INTO v_taken FROM finance.accounts o, finance.accounts a
         WHERE a.id = v_id AND o.id <> v_id AND o.account_type = 'wallet' AND o.status = 'active' AND a.status = 'active'
           AND o.owner_person_id IS NOT DISTINCT FROM COALESCE(NULLIF(p->>'owner_person_id', ''), a.owner_person_id);
        IF v_taken IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'wallet_exists',
                'reason', 'This owner already has the cash wallet "' || v_taken || '" - a person keeps at most one.');
        END IF;
    END IF;

    -- Letzter Schritt vor dem UPDATE: danach gibt es nur noch RAISE, ein {ok:false} hier laesst nichts halb geschrieben.
    IF COALESCE(NULLIF(btrim(p->>'fx_rate'), ''), NULLIF(btrim(p->>'fx_rate_unit'), '')) IS NOT NULL THEN
        v_fx := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', (SELECT currency FROM finance.accounts WHERE id = v_id),
                    'fx_rate', p->'fx_rate', 'fx_rate_unit', p->>'fx_rate_unit', 'fx_rate_date', p->>'fx_rate_date'));
        IF (v_fx->>'ok')::boolean IS DISTINCT FROM true THEN RETURN v_fx; END IF;
    END IF;

    UPDATE finance.accounts SET
        name                        = COALESCE(NULLIF(p->>'name', ''), name),
        bank                        = COALESCE(NULLIF(p->>'bank', ''), bank),
        -- Depot-Kalender gehoert zur Bank: neue Bank -> vergessen (neu vorbelegt bzw. beim naechsten Sparplan erfragt)
        plan_execution_days         = CASE WHEN NULLIF(p->>'bank', '') IS NOT NULL
                                                AND p->>'bank' IS DISTINCT FROM bank
                                           THEN NULL ELSE plan_execution_days END,
        account_number              = CASE WHEN v_remove THEN NULL ELSE COALESCE(v_number, account_number) END,
        settlement_account_id       = COALESCE(v_settle, settlement_account_id),
        owner_person_id             = COALESCE(NULLIF(p->>'owner_person_id', ''), owner_person_id),  -- Slug; leer=unveraendert, Entfernen ueber dieses Feld gibt es nicht
        notes                       = COALESCE(NULLIF(p->>'notes', ''), notes),
        fixed_deposit_maturity_date = COALESCE(NULLIF(p->>'fixed_deposit_maturity_date', '')::date, fixed_deposit_maturity_date),
        fixed_deposit_auto_renew    = COALESCE(NULLIF(p->>'fixed_deposit_auto_renew', '')::boolean, fixed_deposit_auto_renew),
        -- Nachlass-Attribute (leer=unveraendert; ownership-CHECK = geschlossene-Liste-Backstop)
        ownership                   = COALESCE(NULLIF(p->>'ownership', ''), ownership),
        has_transmortal_poa         = COALESCE(NULLIF(p->>'has_transmortal_poa', '')::boolean, has_transmortal_poa),
        min_balance                 = CASE WHEN v_mb_def THEN NULL ELSE COALESCE(v_mb, min_balance) END,
        everyday_monthly            = CASE WHEN v_ev_def THEN NULL ELSE COALESCE(v_ev, everyday_monthly) END,
        emoji                       = CASE WHEN v_em_def THEN NULL ELSE COALESCE(v_emoji, emoji) END
    WHERE id = v_id
    RETURNING jsonb_build_object('emoji', finance.fn_account_emoji(emoji, account_type),
                                 'label', finance.fn_account_label(emoji, account_type, name), 'min_balance', min_balance,
                                 'everyday_monthly', everyday_monthly) INTO v_res;

    RETURN jsonb_build_object('ok', true, 'account_id', v_id, 'effective', v_dates->'resolved',
               'card_lines', COALESCE(v_fx->'card_lines', '[]'::jsonb)) || v_res
        || CASE WHEN v_ev_def OR v_ev IS NOT NULL THEN (SELECT jsonb_build_object('everyday_source', e.source,
                                           'everyday_per_month', CASE WHEN e.source IN ('account', 'estimate') THEN -e.per_month END)
                                    FROM finance.fn_account_everyday_per_day(v_id) e) ELSE '{}'::jsonb END
        || CASE WHEN v_fx IS NOT NULL THEN jsonb_build_object('fx_manual', v_fx - 'ok' - 'card_lines') ELSE '{}'::jsonb END;
END;
$$;
