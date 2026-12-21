-- ============================================================
-- fn_user_value_origin (Baustein) -- stammt ein Nutzer-Wert aus der aktuellen Nachricht?
--   Ein Kontostand oder Stichtag, den das Modell an ein Werkzeug gibt, gilt nur, wenn er im Nutzertext der aktuellen
--   Nachricht steht (Schluessel user_message = Auftrag des Agenten, fest gebunden) oder einem gebundenen Angebot gleicht.
--   fn_user_text(task) -> text: Nutzertext ohne System-Zutaten. fn_stated_amount(wert, task) -> boolean: Betrag als
--   Ziffern genannt. fn_stated_date(datum, task[, heute]) -> boolean: Stichtag genannt (leer/heute nur ohne anderen genannten Tag).
--   fn_offer_user_value({chat_id, amount, balance_date, origin, account_number | setup_session_id}) ->
--   {ok, offered}: Startstand aus Datei oder Sitzung als Angebot in finance.import_staging (origin value_offer).
--   fn_ui_value_origin(wert, herkunft, tag) -> jsonb: Kartenwert mit Herkunft und Stichtag.
--   fn_unstated_value(betrag, tag, task, konto) -> jsonb|NULL: Ablehnung balance_not_stated / date_not_stated.
--   fn_unstated_values(ablehnungen) -> jsonb: eine Ablehnung fuer alle Konten eines Stapels.
--   fn_opening_balance_origin(p, betrag, tag, kontonummer) -> jsonb: Startstand aus Angebot oder Nachricht, sonst Ablehnung.
--   fn_setup_offer_card(chat, naechster_schritt): gedruckter Stand einer Einrichtungs-Karte -> Sitzungs-Angebot.
--   fn_offer_statement_balance(prepare, chat, herkunft) -> jsonb: gedruckter Endstand eines unbekannten Kontos -> Angebot.
--   Tests: tests/db/finance/test_fn_user_value_origin.sql
-- ============================================================

-- fn_user_text (rein, IMMUTABLE) -- Nutzertext der aktuellen Nachricht aus dem Auftrag eines Agenten
--   Der Auftrag (task) ist die Nachricht woertlich plus System-Zutaten des Verteilers: Anhang-Marker
--   "[attachment file_id=... ]" und ab "[System context, not written by the user" bis zum Ende die vorige
--   Antwort eines anderen Agenten (agent.orchestrator, Get-PrevSpecialistTaskJs).
--   Die fn schneidet diese Zutaten ab; uebrig bleibt, was der Nutzer selbst geschrieben oder gesprochen hat.
--   Eingabe: p_task text. Rueckgabe: text, NULL -> ''.
--   Tests: tests/db/finance/test_fn_user_value_origin.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_user_text(p_task text)
RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v TEXT := COALESCE(p_task, '');
BEGIN
    v := regexp_replace(v, '\[System context, not written by the user.*$', '');
    v := regexp_replace(v, '\[attachment [^\]]*\]', '', 'g');
    RETURN btrim(v, E' \t\r\n');
END;
$$;

-- ============================================================
-- fn_stated_amount (rein, IMMUTABLE) -- steht ein Betrag als Ziffern im Nutzertext der aktuellen Nachricht?
--   Grund: ein Nutzer-Wert (Kontostand, Startstand) gilt nur, wenn er in der aktuellen Nachricht steht; ein Wert aus
--   einer frueheren Nachricht kommt aus dem Gedaechtnis des Modells und kann veraltet sein.
--   Eingabe: p_value numeric, p_task text (Auftrag; geschnitten per fn_user_text). Rueckgabe: boolean (NULL-Wert -> false).
--   Regel: jede Ziffernfolge (Trenner . , ' und Leerzeichen innen) zaehlt in beiden Lesarten (de "1.250" = 1250,
--   en/ko "1,250" = 1250, die jeweils andere = 1,25); dazu jedes durch Leerzeichen getrennte Teilstueck. Steht ein
--   Vorzeichen davor (+, -, U+2212), muss es gleich sein; ohne Vorzeichen zaehlt der Betrag ("im Minus mit 50" = -50).
--   Zahlwoerter zaehlen nicht: der Bot fragt dann nach dem Stand in Ziffern.
--   Tests: tests/db/finance/test_fn_user_value_origin.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_stated_amount(p_value numeric, p_task text)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_txt  TEXT := replace(finance.fn_user_text(p_task), '−', '-');
    m       TEXT[];
    v_parts TEXT[];
    v_part  TEXT;
    v_tok   TEXT;
    v_sign  TEXT;
    v_read  NUMERIC;
BEGIN
    IF p_value IS NULL THEN RETURN false; END IF;
    FOR m IN SELECT regexp_matches(v_txt, '([+-]?)\s?(\d[\d.,'' ]*\d|\d)', 'g') LOOP
        -- ganzer Treffer ("1 250") und je Teilstueck ("1250 2" = zwei Zahlen); das Vorzeichen gehoert nur zum ersten
        v_parts := regexp_split_to_array(m[2], '\s+');
        FOREACH v_part IN ARRAY (ARRAY[replace(m[2], ' ', ''), v_parts[1]] || v_parts[2:]) LOOP
            v_sign := CASE WHEN v_part = replace(m[2], ' ', '') OR v_part = v_parts[1] THEN m[1] ELSE '' END;
            v_tok := replace(v_part, '''', '');
            FOREACH v_read IN ARRAY ARRAY[
                    CASE WHEN pg_input_is_valid(replace(replace(v_tok, '.', ''), ',', '.'), 'numeric')
                         THEN replace(replace(v_tok, '.', ''), ',', '.')::numeric END,
                    CASE WHEN pg_input_is_valid(replace(v_tok, ',', ''), 'numeric')
                         THEN replace(v_tok, ',', '')::numeric END] LOOP
                CONTINUE WHEN v_read IS NULL;
                IF v_sign = '' AND abs(v_read) = abs(p_value) THEN RETURN true; END IF;
                IF v_sign = '-' AND -v_read = p_value THEN RETURN true; END IF;
                IF v_sign = '+' AND v_read = p_value THEN RETURN true; END IF;
            END LOOP;
        END LOOP;
    END LOOP;
    RETURN false;
END;
$$;

-- ============================================================
-- fn_stated_date (STABLE) -- steht ein Stichtag im Nutzertext der aktuellen Nachricht?
--   Eingabe: p_date date, p_task text (Auftrag; geschnitten per fn_user_text), p_today date (optional, Bezugstag fuer
--   Tests wie core.fn_resolve_date; NULL = core.fn_today()). Rueckgabe: boolean.
--   Genannte Tage: TT.MM.JJJJ, JJJJ-MM-TT, JJJJ.MM.TT, TT.MM. (juengster solcher Tag bis heute), gestern/vorgestern,
--   yesterday, 어제/그제, "letzten <Wochentag>" und "last <weekday>" (1 bis 7 Tage zurueck, gleicher Tag wie
--   core.fn_resolve_date). Andere Formen ("Ende letzter Woche") zaehlen nicht: der Bot fragt nach dem Tag.
--   Leer oder heute -> true, wenn der Text keinen Tag nennt oder heute als Datum (ein vom Modell eingesetztes Heute ist
--   dann dasselbe wie leer); nennt er einen anderen Tag ("gestern waren es ..."), false. Sonst muss p_date ein genannter Tag sein.
--   Tests: tests/db/finance/test_fn_user_value_origin.sql
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_stated_date(date, text);
CREATE OR REPLACE FUNCTION finance.fn_stated_date(p_date date, p_task text, p_today date DEFAULT NULL)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_today DATE := COALESCE(p_today, core.fn_today());
    v_txt   TEXT := lower(finance.fn_user_text(p_task));
    v_days  DATE[] := '{}';
    m       TEXT[];
    v_d     DATE;
BEGIN
    FOR m IN SELECT regexp_matches(v_txt, '(?:^|[^\d.])(\d{1,2})\.(\d{1,2})\.(\d{4})(?!\d)', 'g') LOOP
        IF pg_input_is_valid(m[3] || '-' || m[2] || '-' || m[1], 'date') THEN v_days := v_days || (m[3] || '-' || m[2] || '-' || m[1])::date; END IF;
    END LOOP;
    FOR m IN SELECT regexp_matches(v_txt, '(?:^|\D)(\d{4})[-.](\d{1,2})[-.](\d{1,2})(?!\d)', 'g') LOOP
        IF pg_input_is_valid(m[1] || '-' || m[2] || '-' || m[3], 'date') THEN v_days := v_days || (m[1] || '-' || m[2] || '-' || m[3])::date; END IF;
    END LOOP;
    FOR m IN SELECT regexp_matches(v_txt, '(?:^|[^\d.])(\d{1,2})\.(\d{1,2})\.(?!\d)', 'g') LOOP
        CONTINUE WHEN NOT pg_input_is_valid(extract(year FROM v_today)::int || '-' || m[2] || '-' || m[1], 'date');
        v_d := (extract(year FROM v_today)::int || '-' || m[2] || '-' || m[1])::date;
        IF v_d > v_today THEN v_d := v_d - interval '1 year'; END IF;
        v_days := v_days || v_d;
    END LOOP;
    IF v_txt ~ '\m(gestern|yesterday)\M' OR position('어제' IN v_txt) > 0 THEN v_days := v_days || (v_today - 1); END IF;
    IF v_txt ~ '\mvorgestern\M' OR position('그제' IN v_txt) > 0 THEN v_days := v_days || (v_today - 2); END IF;
    -- "letzten <Wochentag>" / "last <weekday>": dieser Wochentag in der Woche vor heute; englische Namen aus to_char
    -- (ohne TM-Praefix immer englisch)
    FOR v_d IN SELECT generate_series(v_today - 7, v_today - 1, interval '1 day')::date LOOP
        IF v_txt ~ ('\m(?:letzte[nm]?\s+' || (ARRAY['montag','dienstag','mittwoch','donnerstag','freitag','samstag','sonntag'])[extract(isodow FROM v_d)::int]
                    || '|last\s+' || lower(to_char(v_d, 'FMDay')) || ')\M') THEN v_days := v_days || v_d; END IF;
    END LOOP;
    IF p_date IS NULL OR p_date = v_today THEN RETURN cardinality(v_days) = 0 OR v_today = ANY(v_days); END IF;
    RETURN p_date = ANY(v_days);
END;
$$;

-- ============================================================
-- fn_offer_user_value (WRITE) -- legt einen gelesenen Startstand als Angebot fuer ein spaeteres Konto-Anlegen ab
--   Grund: zwischen Datei und Konto-Anlage liegt oft eine Rueckfrage; der Wert steht dann nicht mehr in der aktuellen
--   Nachricht. Das Angebot bindet ihn an die gedruckte Kontonummer bzw. an die offene Einrichtungs-Sitzung.
--   Eingabe: {chat_id*, amount*, balance_date, origin* (statement|file|message), account_number | setup_session_id}.
--   Rueckgabe: {ok:true, offered:true|false}; offered false ohne Kontonummer und ohne Sitzung (keine Bindung an NULL).
--   Seiteneffekt: eine Zeile finance.import_staging (origin value_offer, eigener batch_id, entity_type account) je Chat
--   und Bindung; ein juengeres Angebot ersetzt das aeltere. fn_import_sweep raeumt Angebote nicht.
--   Tests: tests/db/finance/test_fn_user_value_origin.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_offer_user_value(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_no   TEXT := finance.fn_normalize_account_number(p->>'account_number');
    v_sess TEXT := NULLIF(p->>'setup_session_id', '');
BEGIN
    IF v_no IS NULL AND v_sess IS NULL THEN RETURN jsonb_build_object('ok', true, 'offered', false); END IF;
    DELETE FROM finance.import_staging
    WHERE origin = 'value_offer' AND chat_id = p->>'chat_id'
      AND (payload->>'account_number' IS NOT DISTINCT FROM v_no AND payload->>'setup_session_id' IS NOT DISTINCT FROM v_sess);
    INSERT INTO finance.import_staging (batch_id, row_no, entity_type, payload, origin, chat_id)
    VALUES (gen_random_uuid(), 1, 'account',
            jsonb_strip_nulls(jsonb_build_object('account_number', v_no, 'setup_session_id', v_sess,
                'amount', (p->>'amount')::numeric, 'balance_date', NULLIF(p->>'balance_date', ''),
                'value_origin', p->>'origin')),
            'value_offer', p->>'chat_id');
    RETURN jsonb_build_object('ok', true, 'offered', true);
END;
$$;

-- ============================================================
-- fn_ui_value_origin (rein, IMMUTABLE) -- Kartenwert mit Herkunft und Stichtag (finance.tpl.value_origin)
--   Eingabe: p_value jsonb (core.fn_ui_money/-num), p_origin text (message|file|statement; NULL = unbekannt), p_date date
--   (NULL = Karte zeigt den Stichtag selbst).
--   Rueckgabe: core.fn_ui_tpl-Struktur "<Wert> - <Herkunft>, Stand <Tag>" bzw. ohne Tag "<Wert> - <Herkunft>"
--   (finance.tpl.value_origin_plain); ohne Herkunft der Wert unveraendert.
--   Eine Adresse fuer jede Karte, die einen Nutzer-Wert zeigt (Monats-Check, Abgleich, Konto anlegen).
--   Tests: tests/db/finance/test_bank_statement_csv.sql (Kartenzeile App-Stand)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_ui_value_origin(p_value jsonb, p_origin text, p_date date)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    IF p_origin IS NULL THEN RETURN p_value; END IF;
    -- ohne Tag: die Karte zeigt den Stichtag in eigener Zeile (Abgleich), sonst stuende er doppelt
    RETURN core.fn_ui_tpl(CASE WHEN p_date IS NULL THEN 'finance.tpl.value_origin_plain' ELSE 'finance.tpl.value_origin' END,
        jsonb_build_object('value', p_value) || CASE WHEN p_date IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('date', core.fn_ui_date(p_date)) END
        || jsonb_build_object(
        'origin', CASE p_origin WHEN 'message' THEN core.fn_ui_tpl('finance.enum.value_origin.message')
                                WHEN 'file' THEN core.fn_ui_tpl('finance.enum.value_origin.file')
                                WHEN 'statement' THEN core.fn_ui_tpl('finance.enum.value_origin.statement') END));
END;
$$;

-- ============================================================
-- fn_unstated_value (STABLE) -- Ablehnung fuer einen Nutzer-Wert, der nicht in der aktuellen Nachricht steht
--   Eine Adresse fuer jede Werkzeug-fn mit user_message (Abgleich einzeln, Vorschau, Stapel): dieselbe Pruefung vor
--   der Karte und vor dem Write.
--   Eingabe: p_amount numeric, p_date date (NULL = heute), p_task text (Auftrag), p_what text (Kontoname fuer den reason).
--   Rueckgabe: NULL, wenn Betrag (fn_stated_amount) und Tag (fn_stated_date) genannt sind; sonst
--   {ok:false, code:'balance_not_stated', ask:'balance_in_digits', account_name, reason} bzw.
--   {ok:false, code:'date_not_stated', account_name, reason}.
--   Tests: tests/db/finance/test_fn_reconcile_account.sql, test_fn_reconcile_accounts.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_unstated_value(p_amount numeric, p_date date, p_task text, p_what text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF NOT finance.fn_stated_amount(p_amount, p_task) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'balance_not_stated', 'ask', 'balance_in_digits', 'account_name', p_what,
            'reason', 'The balance' || COALESCE(' for "' || p_what || '"', '') || ' is not in the current message (one from an earlier message '
                   || 'or written in words does not count) - ask the user for the balance exactly as the bank shows it, in digits, then call again.');
    END IF;
    IF NOT finance.fn_stated_date(p_date, p_task) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'date_not_stated', 'account_name', p_what,
            'reason', 'The day of the balance' || COALESCE(' for "' || p_what || '"', '') || ' does not match the current message - '
                   || 'ask the user which day the balance applies to, then call again with that day.');
    END IF;
    RETURN NULL;
END;
$$;

-- ============================================================
-- fn_unstated_values (rein, IMMUTABLE) -- eine Ablehnung fuer alle Konten eines Stapels ohne genannten Stand/Tag
--   Vorschau und Stapel (fn_reconcile_accounts_preview, fn_reconcile_accounts) sammeln je Konto das Ergebnis von
--   fn_unstated_value und antworten einmal: der Agent fragt dann in einer Nachricht nach allen Staenden statt je Runde
--   nach einem.
--   Eingabe: p_items jsonb (Array der Ablehnungen aus fn_unstated_value, nicht leer).
--   Rueckgabe: erste Ablehnung (code, ask, account_name) || {account_names:[...], reason (alle Konten)}.
--   Tests: tests/db/finance/test_fn_reconcile_accounts.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_unstated_values(p_items jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT (p_items->0) || jsonb_build_object(
        'account_names', (SELECT jsonb_agg(i->'account_name' ORDER BY n) FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(i, n)),
        'reason', 'Not in the current message (one from an earlier message or written in words does not count): '
               || (SELECT string_agg('"' || (i->>'account_name') || '" '
                          || CASE i->>'code' WHEN 'date_not_stated' THEN 'day of the balance' ELSE 'balance' END, ', ' ORDER BY n)
                   FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(i, n))
               || ' - ask the user for all of them in ONE message (balances in digits, as the bank shows them), then call again.');
$$;

-- ============================================================
-- fn_opening_balance_origin (STABLE) -- Herkunft eines Startstands beim Anlegen eines Kontos (fn_create_account)
--   Der Startstand gilt, wenn er dem gebundenen Angebot gleicht (finance.import_staging origin value_offer desselben Chats:
--   gedruckte Kontonummer = account_number des neuen Kontos, oder die Einrichtungs-Sitzung, solange sie besteht und nicht
--   abgelaufen ist (fn_setup_session_cutoff); ein Angebot ohne offene Sitzung gilt nicht),
--   sonst nur, wenn Betrag und genannter Tag in der aktuellen Nachricht stehen (fn_unstated_value).
--   Eingabe: p jsonb (chat_id, user_message), p_amount numeric (Startstand), p_date date (genannter Stichtag oder NULL),
--   p_number text (Kontonummer in Normalform oder NULL).
--   Rueckgabe: {ok:true, value_origin, balance_date (Tag des Angebots, sonst p_date), offer_id (verbraucht der Aufrufer
--   nach dem Write)} | die Ablehnung aus fn_unstated_value. Ohne user_message oder ohne Betrag (0/NULL): {ok:true}.
--   Tests: tests/db/finance/test_fn_create_account.sql, test_fn_setup_flow.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_opening_balance_origin(p jsonb, p_amount numeric, p_date date, p_number text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_offer finance.import_staging%ROWTYPE;
    v_rej   JSONB;
BEGIN
    IF NOT p ? 'user_message' OR COALESCE(p_amount, 0) = 0 THEN RETURN '{"ok":true}'::jsonb; END IF;
    SELECT s.* INTO v_offer FROM finance.import_staging s
    WHERE s.origin = 'value_offer' AND s.chat_id = p->>'chat_id' AND (s.payload->>'amount')::numeric = p_amount
      AND ((p_number IS NOT NULL AND s.payload->>'account_number' = p_number)
           OR EXISTS (SELECT 1 FROM finance.setup_session ss WHERE ss.id::text = s.payload->>'setup_session_id'
                        AND ss.chat_id = s.chat_id AND ss.created_at > finance.fn_setup_session_cutoff()))
    ORDER BY s.id DESC LIMIT 1;
    IF v_offer.id IS NOT NULL THEN
        RETURN jsonb_build_object('ok', true, 'value_origin', v_offer.payload->>'value_origin', 'offer_id', v_offer.id,
            'balance_date', COALESCE((v_offer.payload->>'balance_date')::date, p_date));
    END IF;
    v_rej := finance.fn_unstated_value(p_amount, p_date, p->>'user_message', NULL);
    IF v_rej IS NOT NULL THEN RETURN v_rej; END IF;
    RETURN jsonb_build_object('ok', true, 'value_origin', 'message', 'balance_date', p_date);
END;
$$;

-- ============================================================
-- fn_setup_offer_card (WRITE) -- legt den gedruckten Stand einer Einrichtungs-Karte als Sitzungs-Angebot ab
--   Eingabe: p_chat text, p_next jsonb (fn_setup_next). Nur bei balance_origin 'file' und einer Karte mit Startstand: Angebot an
--   die Einrichtungs-Sitzung (setup_session_id aus fn_setup_next) (fn_offer_user_value, Herkunft file, Tag aus card.params), sonst nichts.
--   Tests: tests/db/finance/test_fn_setup_printed_balance.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_setup_offer_card(p_chat text, p_next jsonb)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_par JSONB := p_next->'card'->'params';
BEGIN
    IF p_next->>'balance_origin' IS DISTINCT FROM 'file' OR NULLIF(v_par->>'opening_balance', '') IS NULL THEN RETURN; END IF;
    PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', p_chat, 'setup_session_id', p_next->>'setup_session_id',
        'amount', v_par->>'opening_balance', 'balance_date', v_par->>'opening_balance_date', 'origin', 'file'));
END;
$$;

-- ============================================================
-- fn_offer_statement_balance (WRITE) -- gedruckter Endstand eines unbekannten Kontos (fn_statement_prepare) als Angebot
--   Eingabe: p_prep jsonb (Rueckgabe von fn_statement_prepare), p_chat text, p_origin text (statement = Auszug, file = Export).
--   Nur bei code account_unknown mit Saldo-Probe (balance_verified) und gedruckter Kontonummer: Angebot an diese Nummer
--   (fn_offer_user_value); tool_create_account bucht den Stand dann ohne Rueckfrage. Sonst nichts (ohne Nummer fragt der Bot).
--   Aufrufer: statement_chain.ps1 'Offer opening balance'. Tests: tests/db/finance/test_fn_user_value_origin.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_offer_statement_balance(p_prep jsonb, p_chat text, p_origin text)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF p_prep->>'code' IS DISTINCT FROM 'account_unknown' OR (p_prep->>'balance_verified')::boolean IS DISTINCT FROM true
       OR NULLIF(p_prep->>'closing_balance', '') IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'offered', false);
    END IF;
    RETURN finance.fn_offer_user_value(jsonb_build_object('chat_id', p_chat, 'account_number', p_prep->>'account_number',
        'amount', p_prep->>'closing_balance', 'balance_date', p_prep->>'balance_date', 'origin', p_origin));
END;
$$;
