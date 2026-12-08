-- tests/db/finance/test_fn_cash_route.sql
-- Bargeld optional: Kontoart wallet (Form, je Person hoechstens eins, Monats-Check/IBAN-Lernen/Notreserve schliessen sie
-- aus, Vermoegen und freies Geld zaehlen sie), Zustand unasked/declined/tracked (fn_cash_tracking_state), Schalter
-- (fn_set_cash_tracking) und Weg eines Bar-Einkaufs (fn_cash_route): Buchung aufs Bargeld-Konto oder Frage je Zustand und Sprache. Haushalt erfunden.
BEGIN;
INSERT INTO agent.persons (person_id, full_name, role) VALUES
    ('__ct_o__', 'Olli Muster', 'owner'), ('__ct_p__', 'Petra Muster', 'partner'),
    ('__ct_k__', 'Kira Muster', 'partner'), ('__ct_c__', 'Lea Muster', 'child')
ON CONFLICT (person_id) DO UPDATE SET full_name = excluded.full_name, role = excluded.role;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'ct', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__ct_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7801,'language','de','as_of','2026-11-28'),
    jsonb_build_object('person_id','__ct_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7802,'language','en','as_of','2026-11-28'),
    jsonb_build_object('person_id','__ct_k__','first_name','Kira','last_name','Muster','role','partner','birth_date','1984-01-01','telegram_user_id',7803,'language','ko','as_of','2026-11-28'),
    jsonb_build_object('person_id','__ct_c__','first_name','Lea','last_name','Muster','role','child','birth_date','2015-01-01','telegram_user_id',7804,'language','de','as_of','2026-11-28')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
-- Texte (die Test-DB seedet den Katalog nicht): Marker je Sprache, nur die Platzhalter, deren Werte der Test prueft
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT 'finance.cash.' || v.k, x.l, x.l || ':' || v.t, 'finance' FROM (VALUES
    ('ask_first', 'first {amount} {description}'), ('ask_first_in', 'firstin {amount} {description}'), ('ask_again', 'again'), ('btn_yes', 'yes'), ('btn_no', 'no'),
    ('btn_no_again', 'noagain'), ('done_no', 'done'), ('ask_amount', 'amount'), ('exists', 'exists {name}'),
    ('owner_notice', 'notice {person}'), ('toast_saved', 'saved'), ('toast_not_allowed', 'adult'), ('toast_expired', 'expired')) v(k, t)
CROSS JOIN (VALUES ('de'), ('en'), ('ko')) x(l)
ON CONFLICT DO NOTHING;
CREATE FUNCTION pg_temp.route(chat text, amt jsonb, descr text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT finance.fn_cash_route(jsonb_build_object('chat_id', chat, 'paid_in_cash', 'true', 'account_name', 'Lindenbank Giro', 'amount', amt, 'description', descr));
$$;
UPDATE core.config SET value = 'false' WHERE package = 'finance' AND category = 'finance' AND key = 'cash_tracking_declined';

DO $$
DECLARE
    r jsonb; v_w int; v_wp int; v_g int; v_liq_before numeric; v_liq_after numeric; v_fail boolean;
BEGIN
    -- Schalter existiert (Manifest-Seed), Default false
    IF NOT EXISTS (SELECT 1 FROM core.config WHERE package = 'finance' AND category = 'finance' AND key = 'cash_tracking_declined') THEN
        RAISE EXCEPTION 'FAIL [config]: finance.cash_tracking_declined fehlt';
    END IF;

    -- ===== Zustand + Frage ohne Bargeld-Konto =====
    r := finance.fn_cash_tracking_state('7801');
    IF r->>'state' IS DISTINCT FROM 'unasked' OR r ? 'wallet_account' THEN RAISE EXCEPTION 'FAIL [state unasked]: %', r; END IF;
    r := pg_temp.route('7801', to_jsonb('5'::text), 'Brot');
    IF NOT (r->>'ok')::boolean OR r->>'mode' <> 'ask' OR position('de:first' IN r->>'text') = 0 OR position('Brot' IN r->>'text') = 0
       OR position('5,00' IN r->>'text') = 0 THEN
        RAISE EXCEPTION 'FAIL [Frage de unasked]: %', r; END IF;
    IF jsonb_array_length(r->'buttons') <> 2 OR r->'buttons'->0->>'data' <> 'cash:yes' OR r->'buttons'->1->>'data' <> 'cash:no'
       OR r->'buttons'->0->>'text' <> 'de:yes' OR r->'buttons'->1->>'text' <> 'de:no' THEN
        RAISE EXCEPTION 'FAIL [Knoepfe]: %', r; END IF;
    r := pg_temp.route('7802', to_jsonb('5'::text), 'bread');
    IF NOT (r->>'ok')::boolean OR position('en:first' IN r->>'text') = 0 OR position('bread' IN r->>'text') = 0 THEN
        RAISE EXCEPTION 'FAIL [Frage en]: %', r; END IF;
    r := pg_temp.route('7803', to_jsonb('5'::text), '빵');
    IF NOT (r->>'ok')::boolean OR position('ko:first' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [Frage ko]: %', r; END IF;
    -- Kind und Unbekannte: keine Knoepfe, Grund an das Modell
    r := pg_temp.route('7804', to_jsonb('5'::text), 'Eis');
    IF (r->>'ok')::boolean OR r ? 'buttons' OR NULLIF(r->>'reason', '') IS NULL THEN RAISE EXCEPTION 'FAIL [Frage Kind]: %', r; END IF;
    r := pg_temp.route('1', to_jsonb('5'::text), 'Eis');
    IF (r->>'ok')::boolean OR r ? 'buttons' THEN RAISE EXCEPTION 'FAIL [Frage unbekannt]: %', r; END IF;
    r := finance.fn_cash_route(jsonb_build_object('chat_id', '7801', 'paid_in_cash', 'true', 'amount', 4.5, 'description', 'Brot'));
    IF r->>'mode' <> 'ask' OR position('4,50' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [Betrag als Zahl]: %', r; END IF;
    r := finance.fn_cash_route(jsonb_build_object('chat_id', '7801', 'paid_in_cash', 'true', 'direction', 'inflow', 'amount', 20, 'description', 'Stuhl'));
    IF r->>'mode' <> 'ask' OR position('de:firstin' IN r->>'text') = 0 OR position('Stuhl' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [Bar-Einnahme Text]: %', r; END IF;
    -- unlesbarer Betrag: korrigierbar, kein RAISE
    r := pg_temp.route('7801', to_jsonb('fuenf'::text), 'Brot');
    IF (r->>'ok')::boolean OR NULLIF(r->>'reason', '') IS NULL THEN RAISE EXCEPTION 'FAIL [Betrag unlesbar]: %', r; END IF;

    -- ===== Abgelehnt: kurzer Wiederholungs-Text, Knoepfe bleiben =====
    r := finance.fn_set_cash_tracking(jsonb_build_object('declined', true));
    IF NOT (r->>'ok')::boolean OR (r->>'declined')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [set declined]: %', r; END IF;
    IF (SELECT value FROM core.config WHERE package = 'finance' AND key = 'cash_tracking_declined') <> 'true' THEN
        RAISE EXCEPTION 'FAIL [set declined geschrieben]'; END IF;
    r := finance.fn_cash_tracking_state('7801');
    IF r->>'state' IS DISTINCT FROM 'declined' THEN RAISE EXCEPTION 'FAIL [state declined]: %', r; END IF;
    r := pg_temp.route('7801', to_jsonb('5'::text), 'Brot');
    IF NOT (r->>'ok')::boolean OR r->>'text' <> 'de:again'
       OR r->'buttons'->1->>'data' <> 'cash:no' OR r->'buttons'->1->>'text' <> 'de:noagain' THEN
        RAISE EXCEPTION 'FAIL [Frage de declined]: %', r; END IF;
    r := finance.fn_set_cash_tracking(jsonb_build_object('declined', 'vielleicht'));
    IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [set kein bool]: %', r; END IF;

    -- ===== Kontoart wallet: Form und Anlage =====
    v_liq_before := (finance.fn_liquidity_snapshot()->>'cash_eur')::numeric;
    r := finance.fn_create_account(jsonb_build_object('name', '__ct Bargeld Olli', 'account_type', 'wallet',
                                                      'owner_person_id', '__ct_o__', 'opening_balance', '60'));
    IF NOT (r->>'ok')::boolean OR (r->>'balance')::numeric <> 60 THEN RAISE EXCEPTION 'FAIL [wallet anlegen]: %', r; END IF;
    v_w := (r->>'account_id')::int;
    IF (r->>'emoji') <> '👛' THEN RAISE EXCEPTION 'FAIL [wallet Zeichen]: %', r; END IF;
    -- zweites aktives Bargeld-Konto derselben Person: fn lehnt korrigierbar ab, der Index ist der Backstop
    r := finance.fn_create_account(jsonb_build_object('name', '__ct Geldbeutel Olli', 'account_type', 'wallet', 'owner_person_id', '__ct_o__'));
    IF (r->>'ok')::boolean OR r->>'code' IS DISTINCT FROM 'wallet_exists' THEN RAISE EXCEPTION 'FAIL [zweites wallet fn]: %', r; END IF;
    v_fail := false;
    BEGIN
        INSERT INTO finance.accounts (name, account_type, owner_person_id) VALUES ('__ct dup', 'wallet', '__ct_o__');
    EXCEPTION WHEN unique_violation THEN v_fail := true; END;
    IF NOT v_fail THEN RAISE EXCEPTION 'FAIL [zweites wallet Index]'; END IF;
    -- andere Person darf
    r := finance.fn_create_account(jsonb_build_object('name', '__ct Bargeld Kira', 'account_type', 'wallet', 'owner_person_id', '__ct_k__'));
    IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [wallet andere Person]: %', r; END IF;
    -- IBAN, Verrechnungskonto, Zins: fn lehnt ab, CHECK ist der Backstop
    r := finance.fn_create_account(jsonb_build_object('name', '__ct Bar IBAN', 'account_type', 'wallet', 'account_number', 'DE89370400440532013000'));
    IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [wallet mit IBAN fn]: %', r; END IF;
    r := finance.fn_create_account(jsonb_build_object('name', '__ct Bar Zins', 'account_type', 'wallet', 'interest_rate', '1', 'interest_credit_unit', 'year'));
    IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [wallet mit Zins fn]: %', r; END IF;
    INSERT INTO finance.accounts (name, account_type) VALUES ('__ct Giro', 'cash') RETURNING id INTO v_g;
    r := finance.fn_create_account(jsonb_build_object('name', '__ct Bar Settle', 'account_type', 'wallet', 'settlement_id', v_g));
    IF (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [wallet mit Verrechnungskonto fn]: %', r; END IF;
    v_fail := false;
    BEGIN
        INSERT INTO finance.accounts (name, account_type, account_number) VALUES ('__ct Bar IBAN2', 'wallet', 'DE89370400440532013000');
    EXCEPTION WHEN check_violation THEN v_fail := true; END;
    IF NOT v_fail THEN RAISE EXCEPTION 'FAIL [wallet IBAN CHECK]'; END IF;
    v_fail := false;
    BEGIN
        INSERT INTO finance.accounts (name, account_type, settlement_account_id) VALUES ('__ct Bar Set2', 'wallet', v_g);
    EXCEPTION WHEN check_violation THEN v_fail := true; END;
    IF NOT v_fail THEN RAISE EXCEPTION 'FAIL [wallet Verrechnungskonto CHECK]'; END IF;
    v_fail := false;
    BEGIN
        UPDATE finance.accounts SET min_balance = 10 WHERE id = v_w;
    EXCEPTION WHEN check_violation THEN v_fail := true; END;
    IF NOT v_fail THEN RAISE EXCEPTION 'FAIL [wallet Puffer CHECK]'; END IF;

    -- Aendern: keine Kontonummer, kein zweites Bargeld-Konto fuer einen Inhaber, der schon eins hat (korrigierbar statt RAISE)
    r := finance.fn_set_account(jsonb_build_object('account_id', v_w, 'account_number', 'DE89370400440532013000'));
    IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [wallet IBAN per set]: %', r; END IF;
    r := finance.fn_set_account(jsonb_build_object('account_id', v_w, 'owner_person_id', '__ct_k__'));
    IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'wallet_exists' THEN RAISE EXCEPTION 'FAIL [wallet Inhaber per set]: %', r; END IF;
    r := finance.fn_set_account(jsonb_build_object('account_id', v_w, 'name', '__ct Geldboerse Olli'));
    IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [wallet umbenennen]: %', r; END IF;
    UPDATE finance.accounts SET name = '__ct Bargeld Olli' WHERE id = v_w;
    -- Bargeld ist nie Verrechnungskonto eines Depots
    r := finance.fn_create_account(jsonb_build_object('name', '__ct Depot', 'account_type', 'stocks_depot', 'settlement_id', v_w));
    IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [Depot mit Bargeld als Verrechnungskonto]: %', r; END IF;
    -- Sammel-Import legt kein Bargeld-Konto an (nur ueber die Bargeld-Frage und tool_create_account)
    IF finance.fn_import_validate_row(gen_random_uuid(), 1, 'account', '{"name":"__ct Import Bar","account_type":"wallet"}'::jsonb) IS NULL THEN
        RAISE EXCEPTION 'FAIL [Import wallet]'; END IF;

    -- ===== Ausschluss: IBAN-Lernen, Notreserve =====
    IF EXISTS (SELECT 1 FROM finance.fn_resolve_account_by_number('DE09000000000000000001') x,
                    jsonb_array_elements(x.candidates) c WHERE (c->>'id')::int = v_w) THEN
        RAISE EXCEPTION 'FAIL [IBAN-Lernen bietet wallet an]'; END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_emergency_reserve_candidates()) c WHERE c->>'name' = '__ct Bargeld Olli') THEN
        RAISE EXCEPTION 'FAIL [Notreserve bietet wallet an]'; END IF;
    IF v_w IN (SELECT finance.fn_coverage_accounts()) THEN RAISE EXCEPTION 'FAIL [Puffer-Vorschau mit wallet]'; END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_statements_due()->'accounts') c WHERE (c->>'account_id')::int = v_w) THEN
        RAISE EXCEPTION 'FAIL [Monats-Check fragt wallet]'; END IF;

    -- ===== Einschluss: Vermoegen und freies Geld =====
    IF NOT EXISTS (SELECT 1 FROM finance.networth_items WHERE item_kind = 'account' AND item_id = v_w AND bucket = 'cash' AND value_eur = 60) THEN
        RAISE EXCEPTION 'FAIL [Vermoegen ohne wallet]'; END IF;
    v_liq_after := (finance.fn_liquidity_snapshot()->>'cash_eur')::numeric;
    IF v_liq_after - v_liq_before <> 60 THEN RAISE EXCEPTION 'FAIL [freies Geld ohne wallet]: % -> %', v_liq_before, v_liq_after; END IF;

    -- ===== tracked: eigenes oder gemeinsames Bargeld-Konto =====
    r := finance.fn_cash_tracking_state('7801');
    IF r->>'state' IS DISTINCT FROM 'tracked' OR (r->'wallet_account'->>'id')::int IS DISTINCT FROM v_w
       OR r->'wallet_account'->>'name' <> '__ct Bargeld Olli' THEN
        RAISE EXCEPTION 'FAIL [state tracked]: %', r; END IF;
    r := pg_temp.route('7801', to_jsonb('5'::text), 'Brot');
    IF NOT (r->>'ok')::boolean OR r->>'mode' <> 'book' OR r->>'account_name' <> '__ct Bargeld Olli' THEN
        RAISE EXCEPTION 'FAIL [bar mit Bargeld-Konto]: %', r; END IF;
    -- ohne paid_in_cash: genannter Name unveraendert
    r := finance.fn_cash_route(jsonb_build_object('chat_id', '7801', 'account_name', 'Lindenbank Giro', 'amount', 5));
    IF r->>'mode' <> 'book' OR r->>'account_name' <> 'Lindenbank Giro' THEN RAISE EXCEPTION 'FAIL [nicht bar]: %', r; END IF;
    -- nur eine andere Person hat eins -> fuer Petra weiter declined
    r := finance.fn_cash_tracking_state('7802');
    IF r->>'state' IS DISTINCT FROM 'declined' THEN RAISE EXCEPTION 'FAIL [state andere Person]: %', r; END IF;
    -- gemeinsames Bargeld-Konto gilt fuer alle ohne eigenes
    r := finance.fn_create_account(jsonb_build_object('name', '__ct Haushaltskasse', 'account_type', 'wallet'));
    IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [wallet gemeinsam]: %', r; END IF;
    v_wp := (r->>'account_id')::int;
    r := finance.fn_cash_tracking_state('7802');
    IF r->>'state' IS DISTINCT FROM 'tracked' OR (r->'wallet_account'->>'id')::int IS DISTINCT FROM v_wp THEN
        RAISE EXCEPTION 'FAIL [state gemeinsam]: %', r; END IF;
    r := pg_temp.route('1', to_jsonb('5'::text), 'Eis');
    IF r->>'mode' <> 'book' OR r->>'account_name' <> '__ct Haushaltskasse' THEN RAISE EXCEPTION 'FAIL [unbekannt mit gemeinsamem Konto]: %', r; END IF;
    -- eigenes geht vor gemeinsam
    r := finance.fn_cash_tracking_state('7801');
    IF (r->'wallet_account'->>'id')::int IS DISTINCT FROM v_w THEN RAISE EXCEPTION 'FAIL [eigenes vor gemeinsam]: %', r; END IF;
    r := finance.fn_create_account(jsonb_build_object('name', '__ct Kasse 2', 'account_type', 'wallet'));
    IF (r->>'ok')::boolean OR r->>'code' IS DISTINCT FROM 'wallet_exists' THEN RAISE EXCEPTION 'FAIL [zweites gemeinsames]: %', r; END IF;
    -- geschlossenes Bargeld-Konto zaehlt nicht
    UPDATE finance.accounts SET status = 'closed' WHERE id IN (v_w, v_wp);
    r := finance.fn_cash_tracking_state('7801');
    IF r->>'state' IS DISTINCT FROM 'declined' THEN RAISE EXCEPTION 'FAIL [geschlossen]: %', r; END IF;
END $$;
ROLLBACK;
