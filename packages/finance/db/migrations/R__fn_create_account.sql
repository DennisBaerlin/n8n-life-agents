-- ============================================================
-- fn_create_account (ATOMIC WRITE)
--   Legt ein Konto an, optional eine Zinszeile und optional die Eroeffnungsbuchung, alles in einer
--   Transaktion. Der eine Anlage-Pfad fuer Einzel-Tool (tool_create_account) und Bulk-Import
--   (fn_import_bundle delegiert hierher). Eingabe als jsonb:
--     name, account_type (Pflicht), bank, account_number, settlement_id, owner_person_id (Slug, NULL=Haushalt), currency,
--     fixed_deposit_maturity_date + fixed_deposit_auto_renew (Festgeld: Faelligkeit und Zins sind Pflicht),
--     opening_balance (optional; aktueller Saldo in Kontowaehrung, auch negativ = ueberzogen),
--     interest_rate (% p.a., optional), interest_credit_unit (day/week/month/year, Pflicht mit Satz -- nie angenommen),
--     interest_credit_interval (optional -> 1), interest_credit_day_of_month (month: Pflicht, -1 = Ende des Monats/
--     Quartals/Halbjahres oder 1-28; year: leer = Jahrestag / -1 = 31.12.; day/week: leer),
--     (interest_credit_unit/_interval/_day_of_month = account_interest_rates.schedule_unit/_interval/_day_of_month),
--     interest_day_count_convention (optional Override; sonst Vorschlag aus fn_account_interest_defaults),
--     interest_posting_day_of_month (optional; gesetzt = Arrears-Gutschrift im Folgemonat),
--     interest_auto_post (optional Override; sonst Vorschlag aus fn_account_interest_defaults = Karten-Wert),
--     interest_valid_from (optional -> core.fn_today()),
--     Datumsfelder ISO oder relativ ("yesterday", "-3 days"; core.fn_resolve_input_dates, effective = aufgeloest; mit Angebot dazu dessen Stichtag, Karte = Write).
--     opening_balance_date (optional, nicht in der Zukunft, nur mit opening_balance, nie auf Depots:
--     Stichtag des Saldos, z. B. das Ende des Kontoauszugs, aus dem ein neues Konto angelegt wird; leer = heute)
--     fee_amount (optional, positiver Betrag je Abbuchung, Text wie genannt oder Zahl), fee_unit (Pflicht mit Betrag,
--     day/week/month/year, nie angenommen), fee_interval (optional -> 1), fee_day_of_month (Pflicht bei month/year),
--     fee_first_date (optional, erster Abbuchungstag; leer = naechster passender Tag ab heute)
--     chat_id + user_message (opt.): Startstand (nicht 0) aus der Nachricht oder dem Angebot an Kontonummer/Sitzung (Tag aus dem
--     Angebot, vor dem ersten Write eingeloest), sonst {ok:false, code:'balance_not_stated'|'date_not_stated'} (fn_stated_or_offered).
--   Gebuehr (Pruefung fn_account_fee_fields): eigene Ausgabe-Zeile (Name aus finance.recurring_name.account_fee bzw. .depot_fee in Owner-Sprache, core.fn_owner_ui_text) vom Konto, beim Depot vom
--   Verrechnungskonto (Depots buchen nie); Anker fn_schedule_first_occurrence, valid_from fn_recurring_valid_from; das Konto
--   verweist per fee_recurring_payment_id darauf.
--   Eroeffnungssaldo: eigene Buchung category='other' zum Stichtag (kein 'reconciliation', kein
--   last_reconciled_* -> der erste echte Abgleich-Reminder bleibt unverfaelscht). 0/leer -> keine Buchung.
--   Ein genannter Saldo (auch 0) setzt opening_balance_date = Stichtag: wiederkehrende Zahlungen, die danach
--   angelegt werden, zaehlen erst ab diesem Stichtag, bei vergangenem Stichtag (Auszugsende) ab dem Folgetag
--   (fn_recurring_valid_from) — fruehere Vorkommen stecken im Saldo;
--   der Monats-Check schneidet dort ab (derselbe Auszug -> already_covered, der naechste schliesst ohne Abweichung an).
--   settlement_id (= Spalte settlement_account_id) ist bereits im n8n-Workflow aufgeloest (Ambiguitaet/Depot-Pflicht dort).
--   Pruefung des Verrechnungskontos: finance.fn_settlement_account_reason (Depot, P2P, Boersen-Geldkonto; P2P/Geldkonto -> Girokonto).
--   Die DB-CHECKs finance_accounts_depot_needs_settlement + _settlement_kind bleiben harter Backstop.
--   emoji (optional, Listen-Zeichen, VS16 wird bereinigt; leer = Zeichen der Kontoart): sonst {ok:false, code:'invalid_emoji'};
--   name mit fuehrendem Listen-Zeichen -> {ok:false, code:'emoji_in_name'}, vor der Namens-Dublette.
--   Fremdwaehrung: fn_ensure_currency traegt einen fehlenden gueltigen Code in finance.currencies ein.
--   Rueckgabe: Erfolg -> {ok:true, account_id, interest_added, balance, opening_balance_date, currency, emoji (wirksam), label,
--   effective, card_lines, value_origin (message|statement|file|NULL), opening_balance_value (Kartenwert, fn_ui_value_origin)} (currency = abgeleitete Kontowaehrung: genannt, sonst die des Verrechnungskontos, sonst EUR - die
--   Karte liest sie von hier; balance = Post-State nach dem Saldo-Trigger, in derselben Transaktion gelesen;
--   opening_balance_date = geschriebener Stichtag oder NULL ohne Saldo — die Karte liest ihn aus dem Probelauf;
--   card_lines = weicher Hinweis "aehnliches Konto vorhanden", kein Block, mit Gebuehr die Zeile finance.hitl.line.account_fee
--   {amount, rhythm (finance.fn_rhythm_tpl), date, account}; mit Gebuehr zusaetzlich fee_recurring_payment_id,
--   fee_account_id, fee_amount, fee_first_date fuer die Karte). Korrigierbar -> {ok:false, reason} ohne Write:
--   Stichtag kein YYYY-MM-DD / in der Zukunft / ohne Saldo / auf einem Depot (code invalid_date bei unaufloesbarem Datum);
--   ungueltige Waehrung; account_type 'loan' (Kredite nur ueber fn_create_loan, das sein Konto selbst
--   anlegt); opening_balance auf einem Depot (Depot-Saldo bleibt 0, Geld liegt auf dem Verrechnungskonto);
--   Depot-Waehrung <> Waehrung des Verrechnungskontos; Kontonummer/IBAN schon bei einem aktiven Konto vergeben
--   (gespeichert in der Normalform fn_normalize_account_number; UNIQUE-Index = Backstop; code invalid_iban bei falscher
--   Pruefziffer); Namens-Dublette unter aktiven Konten in Normalform core.fn_name_key (code duplicate_name, candidates, existing_names,
--   suggested_name); ok:true traegt existing_names, similar_names;
--   account_type fehlt/unbekannt; Verrechnungskonto nicht buchbar (Depot/Kredit);
--   Bargeld-Konto (wallet) mit Kontonummer, Verrechnungskonto oder Festgeld-Feldern; zweites aktives Bargeld-Konto
--   desselben Inhabers (NULL = gemeinsam; code wallet_exists);
--   Zinssatz mit mehr als 4 Nachkommastellen (fn_rate_precision_reason) oder auf nicht verzinsbarem Kontotyp;
--   Kadenzfeld (interval/day_of_month/posting_day_of_month) keine ganze Zahl; Zins-Konditionen ungueltig
--   (fn_interest_terms_reason: Rhythmus, Buchungstag, Gutschrift-Tag, Konvention); Zins ohne
--   Rhythmus bzw. Tag unpassend zum Rhythmus (fn_interest_schedule_reason, code missing_required; sonst stuende still
--   'year'); Festgeld ohne Zins/Faelligkeit (fn_fixed_deposit_reason, code missing_required).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_create_account(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account_id INT;
    v_rate       NUMERIC := finance.fn_parse_numeric_or_null(p, 'interest_rate', false);
    v_dup_cand   JSONB;
    v_similar    JSONB;
    v_names      JSONB;   -- fn_entity_name_report
    v_opening    NUMERIC;
    v_open_date  DATE;
    v_open_raw   TEXT;
    -- Roh-Input normalisieren ('usd' -> 'USD'); NULL -> 'EUR' (STRICT-Helper gibt NULL bei NULL zurueck).
    v_currency   TEXT    := COALESCE(finance.fn_normalize_currency(NULLIF(p->>'currency', '')), 'EUR');
    v_acct_type  finance.account_type;   -- Cast erst nach dem Enum-Guard
    v_reason     TEXT;
    v_unit       finance.schedule_unit;
    v_conv       TEXT;
    v_auto       BOOLEAN;
    v_defaults   JSONB;
    v_ccy_result JSONB;
    v_balance    NUMERIC;
    v_number     TEXT    := finance.fn_normalize_account_number(p->>'account_number');
    v_taken      TEXT;
    v_dates      JSONB;
    v_emoji      TEXT    := finance.fn_account_emoji_clean(p->>'emoji');
    v_fee_f      JSONB;   -- fn_account_fee_fields
    v_fee_first  DATE;
    v_fee_acct   INT;
    v_fee_rp     INT;
    v_origin     JSONB;   -- fn_stated_or_offered
BEGIN
    -- relative Datumsangaben ("yesterday", "-3 days") -> ISO; nicht aufloesbar (auch "01.10.2026": ein
    -- DateStyle-abhaengiger Cast machte das still zum 10. Januar) -> {ok:false, code:'invalid_date'}.
    -- interest_valid_from liest fn_account_interest_defaults(p) aus demselben aufgeloesten p.
    v_dates := core.fn_resolve_input_dates(p,
                   ARRAY['opening_balance_date', 'fixed_deposit_maturity_date', 'interest_valid_from', 'fee_first_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_open_raw := NULLIF(btrim(p->>'opening_balance_date'), '');
    IF NULLIF(p->>'account_type', '') IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'The account type (account_type) is required.');
    END IF;
    v_reason := finance.fn_enum_reason('finance.account_type'::regtype, p->>'account_type', 'account_type');
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    v_acct_type := (p->>'account_type')::finance.account_type;
    -- Saldo: JSON-Zahl (Import, schon kanonisch) direkt; Text (Einzel-Tool, wie vom Nutzer genannt, z. B. "1.234,56")
    -- ueber fn_parse_de_numeric (Geld -> Tausenderpunkt). Unlesbar -> korrigierbares {ok:false}, nie "nicht genannt".
    v_opening := finance.fn_parse_numeric_or_null(p, 'opening_balance', true);
    IF finance.fn_numeric_unreadable(p, 'opening_balance', true) OR finance.fn_numeric_unreadable(p, 'interest_rate', false) THEN
        RETURN jsonb_build_object('ok', false, 'reason', CASE WHEN finance.fn_numeric_unreadable(p, 'opening_balance', true)
            THEN 'The balance "' || (p->>'opening_balance') || '" is not a number - give it as e.g. 1234.56 (negative if overdrawn).'
            ELSE 'The interest rate "' || (p->>'interest_rate') || '" is not a number - give it in percent, e.g. 2.5.' END);
    END IF;
    -- Stichtag: oben schon auf ISO aufgeloest (core.fn_resolve_input_dates)
    IF v_open_raw IS NOT NULL THEN
        v_open_date := v_open_raw::date;
        IF v_open_date > core.fn_today() THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The balance date ' || v_open_date || ' is in the future - a balance can only be stated for today or an earlier day.');
        END IF;
        IF v_acct_type IN ('stocks_depot', 'crypto_depot') THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'A depot has no cash balance of its own - leave the balance and its date empty, put the cash balance on its settlement account and record the positions as holdings.');
        END IF;
        IF v_opening IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'A balance date (opening_balance_date) needs the balance itself (opening_balance).');
        END IF;
    END IF;
    -- Effektiver Stichtag: genannter Saldo (auch 0) ohne Datum = Stand heute; ohne Saldo kein Stichtag.
    v_open_date := CASE WHEN v_opening IS NOT NULL THEN COALESCE(v_open_date, core.fn_today()) END;
    IF v_acct_type = 'loan' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Loans are not created as plain accounts - use the loan tool (create_loan), which creates the loan account together with the remaining debt and the monthly rate.');
    END IF;
    -- Bargeld-Konto: Spiegel von CHECK finance_accounts_wallet_shape und Index finance_accounts_wallet_person_uq.
    IF v_acct_type = 'wallet' THEN
        IF v_number IS NOT NULL OR NULLIF(p->>'settlement_id', '') IS NOT NULL
           OR NULLIF(p->>'fixed_deposit_maturity_date', '') IS NOT NULL OR NULLIF(p->>'fixed_deposit_auto_renew', '') IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'A cash wallet has no account number, no settlement account and no fixed-deposit terms - leave them empty.');
        END IF;
        SELECT finance.fn_account_label(emoji, account_type, name) INTO v_taken FROM finance.accounts
         WHERE account_type = 'wallet' AND status = 'active'
           AND owner_person_id IS NOT DISTINCT FROM NULLIF(p->>'owner_person_id', '');
        IF v_taken IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'wallet_exists',
                'reason', 'There already is a cash wallet "' || v_taken || '" for this owner - book on it instead of creating a second one.');
        END IF;
    END IF;
    -- Festgeld ohne Zins/Faelligkeit rechnet nichts (Spiegel-CHECK finance_accounts_fixed_deposit_maturity_chk fuer
    -- die Faelligkeit, der Zins liegt in account_interest_rates).
    IF v_acct_type = 'fixed_deposit' THEN
        v_reason := finance.fn_fixed_deposit_reason(v_rate, NULLIF(p->>'fixed_deposit_maturity_date', '')::date);
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'missing_required', 'reason', v_reason);
        END IF;
    END IF;
    IF v_emoji IS NOT NULL AND NOT v_emoji = ANY(finance.fn_account_emoji_choices()) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_emoji',
            'reason', 'This sign is not available. Allowed signs: ' || array_to_string(finance.fn_account_emoji_choices(), ' ')
                   || '. Create the account without a sign, it can be changed later.');
    END IF;
    IF finance.fn_account_name_without_emoji(p->>'name') IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'emoji_in_name',
            'reason', 'An account name must not start with a sign - pass the name without it and the sign in the field emoji.');
    END IF;
    -- Kontoname unter aktiven Konten eindeutig, ohne Gross-/Kleinschreibung und typuebergreifend (wie
    -- fn_import_validate_row): Referenzen (Verrechnungs-/Abbuchungskonto, Depot) loesen nur ueber den Namen auf.
    -- Kein UNIQUE-Index (sql.md: Bestandspaare sind legitim); dieser Backstop sitzt in der create-fn.
    SELECT jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'label', finance.fn_account_label(a.emoji, a.account_type, a.name),
                                        'account_type', a.account_type, 'bank', a.bank,
                                        'owner_person_id', a.owner_person_id) ORDER BY a.id)
    INTO v_dup_cand
    FROM finance.accounts a
    WHERE a.status = 'active' AND core.fn_name_key(a.name) = core.fn_name_key(p->>'name');
    v_names := finance.fn_entity_name_report('account', p->>'name', p->>'owner_person_id');
    IF v_dup_cand IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'duplicate_name',
            'reason', 'An active account "' || (v_dup_cand->0->>'label') || '" already exists. Use that account, or '
                   || 'choose a distinct name - for a household member''s own account add their first name'
                   || CASE WHEN v_names->>'suggested_name' IS NOT NULL THEN ' (proposal in suggested_name)' ELSE '' END
                   || '. Accounts already there: '
                   || (SELECT string_agg('"' || n || '"', ', ') FROM jsonb_array_elements_text(v_names->'existing_names') n) || '.',
            'candidates', v_dup_cand,
            'existing_names', v_names->'existing_names', 'suggested_name', v_names->'suggested_name');
    END IF;
    -- Weicher Hinweis (Karte, kein Block, hohe Schwelle): gleicher Typ + gleiche Bank + gleicher Inhaber und
    -- keine zwei verschiedenen bekannten Kontonummern -> "aehnliches Konto vorhanden".
    SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.similar_account',
                                        'params', jsonb_build_object('name', finance.fn_account_label(a.emoji, a.account_type, a.name))) ORDER BY a.id)
    INTO v_similar
    FROM finance.accounts a
    WHERE a.status = 'active'
      AND a.account_type::text = p->>'account_type'
      AND NULLIF(btrim(p->>'bank'), '') IS NOT NULL
      AND lower(btrim(a.bank)) = lower(btrim(p->>'bank'))
      AND a.owner_person_id IS NOT DISTINCT FROM NULLIF(p->>'owner_person_id', '')
      AND NOT (a.account_number IS NOT NULL AND v_number IS NOT NULL AND a.account_number <> v_number);
    IF v_acct_type IN ('stocks_depot', 'crypto_depot') AND COALESCE(v_opening, 0) <> 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A depot has no cash balance of its own - put the cash balance on its settlement account and record the positions as holdings.');
    END IF;
    -- Verrechnungskonto: nur Depot/P2P/Boersen-Geldkonto, muss Geld tragen koennen (Kaeufe buchen dort; Depot/Kredit -> Trigger-RAISE beim
    -- ersten Kauf), bei P2P ein Girokonto; die Waehrung prueft der Block weiter unten (ein Depot erbt sie).
    v_reason := finance.fn_settlement_account_reason(v_acct_type::text, NULL, NULLIF(p->>'settlement_id', '')::int, NULL,
                                                    COALESCE(NULLIF(btrim(p->>'bank'), ''), p->>'name'));
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    -- Zinszeile: Kontotyp + Konditionen vor dem ersten Write (Spiegel von Trigger + CHECKs auf account_interest_rates).
    IF v_rate IS NOT NULL AND v_rate <> 0 THEN
        v_reason := finance.fn_rate_precision_reason(v_rate, 'Interest rate');   -- numeric(6,4) kuerzte still
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_reason);
        END IF;
        IF NOT finance.fn_interest_eligible_account_type(v_acct_type) THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Interest applies only to cash, fixed-deposit and P2P accounts (account type ' || v_acct_type || ' is not eligible).');
        END IF;
        -- Kadenzfelder ueber dieselbe Einlese-Stelle wie der Vorschlag (fn_parse_small_int): geprueft wird, was
        -- geschrieben wird; ein genannter, aber unlesbarer Wert ist korrigierbar statt still leer.
        SELECT string_agg(k, ', ') INTO v_reason
          FROM unnest(ARRAY['interest_credit_interval', 'interest_credit_day_of_month', 'interest_posting_day_of_month']) k
         WHERE NULLIF(btrim(p->>k), '') IS NOT NULL AND finance.fn_parse_small_int(p->>k) IS NULL;
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Not a whole number: ' || v_reason || ' - give e.g. 3 (interval), -1 or 1-28 (day).');
        END IF;
        v_reason := finance.fn_interest_terms_reason(p->>'interest_credit_unit',
                        finance.fn_parse_small_int(p->>'interest_credit_day_of_month')::smallint,
                        finance.fn_parse_small_int(p->>'interest_posting_day_of_month')::smallint,
                        p->>'interest_day_count_convention');
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_reason);
        END IF;
        -- Pflicht-Kadenz: kein erfundener Rhythmus, Tag passend zum Rhythmus.
        v_reason := finance.fn_interest_schedule_reason(NULLIF(p->>'interest_credit_unit', '')::finance.schedule_unit,
                        finance.fn_parse_small_int(p->>'interest_credit_interval'),
                        finance.fn_parse_small_int(p->>'interest_credit_day_of_month'), 'account');
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'missing_required', 'reason', v_reason);
        END IF;
    END IF;

    -- Eine IBAN-foermige Nummer muss ihre Pruefziffer bestehen (Spiegel-CHECK finance_accounts_iban_chk)
    IF NOT finance.fn_iban_valid(v_number) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'invalid_iban',
            'reason', 'The IBAN ' || v_number || ' has wrong check digits - a digit is probably mistyped; ask the user to check it.');
    END IF;
    -- Kontonummer/IBAN identifiziert das Konto (Kontoauszug-Zuordnung) -> nie zweimal unter aktiven Konten.
    SELECT finance.fn_account_label(emoji, account_type, name) INTO v_taken FROM finance.accounts WHERE account_number = v_number AND status = 'active';
    IF v_taken IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The account number ' || v_number || ' already belongs to the account "' || v_taken
                   || '". Use that account (e.g. reconcile it or change its details) instead of creating a second one.');
    END IF;

    -- Gebuehr: Rohwerte vor dem ersten Write pruefen (eine Adresse mit der Karte: fn_account_fee_fields).
    v_fee_f := finance.fn_account_fee_fields(p);
    IF NOT (v_fee_f->>'ok')::boolean THEN RETURN v_fee_f; END IF;
    -- Traeger der Gebuehr muss buchbar sein (fn_bookable_account_reason): ein Kreditkonto bewegen nur die Kredit-Tools,
    -- ein Depot bucht ueber sein Verrechnungskonto.
    IF (v_fee_f->>'fee')::boolean AND v_acct_type = 'loan' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A loan account carries no fee of its own (its debt only changes through the loan tools) - record the fee '
                   || 'as a recurring payment on the account it is debited from.');
    END IF;
    IF (v_fee_f->>'fee')::boolean AND v_acct_type IN ('stocks_depot', 'crypto_depot') AND NULLIF(p->>'settlement_id', '') IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'missing_required',
            'reason', 'A depot fee is debited from the settlement account - ask the user which account that is.');
    END IF;

    -- Fremdwaehrung registrieren/validieren; das {ok:false} nicht verwerfen (sonst FK-RAISE + Owner-Alert
    -- bei echt-ungueltigem Code) -> als korrigierbaren Tool-Fehler zurueckgeben, wie fn_book_stock_buy.
    IF v_currency <> 'EUR' THEN
        v_ccy_result := finance.fn_ensure_currency(v_currency);
        IF NOT (v_ccy_result->>'ok')::boolean THEN
            RETURN v_ccy_result;
        END IF;
    END IF;

    -- Depot und Verrechnungskonto muessen dieselbe Waehrung haben: Kaeufe buchen Stueck x Kurs (Depot-
    -- Waehrung) 1:1 auf das Verrechnungskonto -> sonst liefe z. B. ein USD-Betrag still als EUR.
    -- Ohne genannte Waehrung erbt das Depot die Waehrung seines Verrechnungskontos.
    IF NULLIF(p->>'settlement_id', '') IS NOT NULL AND NULLIF(p->>'currency', '') IS NULL THEN
        SELECT currency INTO v_currency FROM finance.accounts WHERE id = (p->>'settlement_id')::int;
        v_currency := COALESCE(v_currency, 'EUR');
    END IF;
    IF NULLIF(p->>'settlement_id', '') IS NOT NULL AND EXISTS (
        SELECT 1 FROM finance.accounts WHERE id = (p->>'settlement_id')::int AND currency <> v_currency) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The account currency (' || v_currency || ') must match the currency of its settlement account ('
                   || (SELECT currency FROM finance.accounts WHERE id = (p->>'settlement_id')::int) || ').');
    END IF;
    v_origin := finance.fn_stated_or_offered(p, NULLIF(v_opening, 0), v_open_raw::date, jsonb_build_object('account_number', v_number, 'setup_session', true, 'currency', v_currency));
    IF NOT (v_origin->>'ok')::boolean THEN RETURN v_origin; END IF;
    v_open_date := COALESCE((v_origin->>'balance_date')::date, v_open_date);
    IF NOT finance.fn_redeem_offer(v_origin) THEN RETURN finance.fn_offer_replaced(NULL); END IF;   -- vor dem ersten Write

    INSERT INTO finance.accounts
        (name, account_type, bank, account_number, settlement_account_id, owner_person_id, currency, status,
         fixed_deposit_maturity_date, fixed_deposit_auto_renew, opening_balance_date, emoji)
    VALUES (
        p->>'name',
        v_acct_type,
        NULLIF(p->>'bank', ''),
        v_number,
        NULLIF(p->>'settlement_id', '')::int,
        NULLIF(p->>'owner_person_id', ''),   -- typisierter Eigentuemer (Slug, im Tool aufgeloest); NULL=Haushalt. FK->agent.persons.
        v_currency,
        'active',
        NULLIF(p->>'fixed_deposit_maturity_date', '')::date,
        NULLIF(p->>'fixed_deposit_auto_renew', '')::boolean,
        v_open_date,  -- genannter Saldo (auch 0) = Stand am Stichtag
        v_emoji
    )
    RETURNING id INTO v_account_id;

    IF v_rate IS NOT NULL AND v_rate <> 0 THEN
        -- Kadenz, Methode + auto_post aus derselben fn wie die HITL-Karte (Karte = Write; Override schlaegt Vorschlag).
        v_defaults := finance.fn_account_interest_defaults(p);
        v_unit := (v_defaults->>'unit')::finance.schedule_unit;
        v_conv := v_defaults->>'conv';
        v_auto := (v_defaults->>'auto_post')::boolean;

        INSERT INTO finance.account_interest_rates
            (account_id, annual_rate, schedule_interval, schedule_unit, schedule_day_of_month,
             day_count_convention, posting_day_of_month, auto_post, valid_from)
        VALUES (
            v_account_id,
            v_rate,
            (v_defaults->>'interval')::smallint,
            v_unit,
            (v_defaults->>'dom')::smallint,
            v_conv,
            (v_defaults->>'pdom')::smallint,
            v_auto,
            (v_defaults->>'valid_from')::date
        );
    END IF;

    -- Eroeffnungssaldo (Saldo via trg_finance_balance_update).
    IF COALESCE(v_opening, 0) <> 0 THEN
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
        VALUES (v_account_id, v_opening, v_open_date, 'other', 'Eröffnungssaldo');
    END IF;
    -- Gebuehr nach dem Konto (der Saldo-Stichtag steht schon in der Zeile -> fn_recurring_valid_from schneidet dort ab).
    IF (v_fee_f->>'fee')::boolean THEN
        v_fee_acct := CASE WHEN v_acct_type IN ('stocks_depot', 'crypto_depot') THEN NULLIF(p->>'settlement_id', '')::int
                           ELSE v_account_id END;
        v_reason := finance.fn_bookable_account_reason(v_fee_acct);
        IF v_reason IS NOT NULL THEN
            RAISE EXCEPTION 'fn_create_account: fee account % not bookable: %', v_fee_acct, v_reason;   -- vorab geprueft (Kredit, Depot ohne Verrechnungskonto)
        END IF;
        v_fee_first := finance.fn_schedule_first_occurrence(COALESCE(NULLIF(p->>'fee_first_date', '')::date, core.fn_today()),
                           (v_fee_f->>'interval')::int, (v_fee_f->>'unit')::finance.schedule_unit, (v_fee_f->>'dom')::smallint, NULL);
        v_fee_rp := finance.fn_add_recurring_payment(
            v_fee_acct, -(v_fee_f->>'amount')::numeric,
            -- gespeicherter Name in Owner-Sprache; DEFINER-Fenster, weil finance_rw Textkatalog und Personen-Sprache nicht liest
            left(core.fn_owner_ui_text(CASE WHEN v_acct_type IN ('stocks_depot', 'crypto_depot') THEN 'finance.recurring_name.depot_fee'
                                            ELSE 'finance.recurring_name.account_fee' END,
                                       jsonb_build_object('name', p->>'name')), 100),
            (v_fee_f->>'interval')::smallint, (v_fee_f->>'unit')::finance.schedule_unit, (v_fee_f->>'dom')::smallint, v_fee_first,
            finance.fn_recurring_valid_from(v_fee_acct, v_fee_first), NULL, NULL, NULL);
        UPDATE finance.accounts SET fee_recurring_payment_id = v_fee_rp WHERE id = v_account_id;
        -- Kartenzeile aus denselben Werten wie der Write
        v_similar := COALESCE(v_similar, '[]'::jsonb) || jsonb_build_array(jsonb_build_object('kind', 'note',
            'value', 'finance.hitl.line.account_fee', 'params', jsonb_build_object(
                'amount', core.fn_ui_money((v_fee_f->>'amount')::numeric, (SELECT a.currency FROM finance.accounts a WHERE a.id = v_fee_acct)),
                'rhythm', finance.fn_rhythm_tpl((v_fee_f->>'interval')::int, v_fee_f->>'unit'),
                'date', core.fn_ui_date(v_fee_first),
                'account', finance.fn_account_label_of(v_fee_acct, NULL))));
    END IF;

    SELECT balance INTO v_balance FROM finance.account_balances WHERE account_id = v_account_id;

    RETURN jsonb_build_object(
        'ok', true,
        'account_id', v_account_id,
        'interest_added', (v_rate IS NOT NULL AND v_rate <> 0),
        'balance', v_balance,
        'opening_balance_date', v_open_date,
        'currency', v_currency,
        'emoji', finance.fn_account_emoji(v_emoji, v_acct_type),
        'label', finance.fn_account_label(v_emoji, v_acct_type, p->>'name'),
        'effective', (v_dates->'resolved') || jsonb_strip_nulls(jsonb_build_object('opening_balance', v_opening, 'interest_rate', v_rate)) || CASE WHEN v_origin ? 'offer_id' THEN jsonb_build_object('opening_balance_date', v_open_date) ELSE '{}'::jsonb END,
        'card_lines', COALESCE(v_similar, '[]'::jsonb),
        'value_origin', v_origin->>'value_origin',
        'opening_balance_value', finance.fn_ui_value_origin(core.fn_ui_money(COALESCE(v_opening, 0), v_currency), v_origin->>'value_origin', v_open_date),
        'existing_names', v_names->'existing_names', 'similar_names', v_names->'similar'
    ) || CASE WHEN v_fee_rp IS NULL THEN '{}'::jsonb ELSE jsonb_build_object(
        'fee_recurring_payment_id', v_fee_rp, 'fee_account_id', v_fee_acct, 'fee_amount', (v_fee_f->>'amount')::numeric, 'fee_first_date', v_fee_first) END;
END;
$$;
