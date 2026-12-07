-- ============================================================
-- fn_cash_route (READ, STABLE) -- Bar-Einkauf in tool_book_transaction: auf welches Konto, oder erst fragen?
--   Die DB entscheidet, nie das Modell. Eingabe p: chat_id (Absender), paid_in_cash ('true' = bar bezahlt), account_name
--   (vom Modell, nur ohne paid_in_cash massgeblich), direction (inflow = Bar-Einnahme, eigener Fragetext), amount (Zahl oder Text wie genannt, nur fuer den Fragetext),
--   description (roh, nur fuer den Fragetext).
--   Rueckgabe:
--     {ok:true, mode:'book', account_name}: ohne paid_in_cash der genannte Name; bar und Bargeld-Konto vorhanden
--       (fn_cash_tracking_state: eigenes vor gemeinsamem) dessen Name.
--     {ok:true, mode:'ask', text, buttons:[{text, data}, {text, data}]}: bar ohne Bargeld-Konto, Absender erwachsen:
--       unasked -> ask_first (Einnahme: ask_first_in) mit Betrag (core.fn_fmt_money, EUR) und Zweck, declined -> kurzer ask_again, Sprache des
--       Absenders; Knoepfe cash:yes / cash:no (finance.fn_handle_cash_cb).
--     {ok:false, reason}: bar ohne Bargeld-Konto und Absender unbekannt oder Kind (das entscheidet ein Erwachsener),
--       Betrag unlesbar.
--   Tests: tests/db/finance/test_fn_cash_route.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_cash_route(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_chat   text := COALESCE(p->>'chat_id', '');
    v_s      jsonb;
    v_lang   text;
    v_state  jsonb;
    v_amount numeric;
    v_again  boolean;
BEGIN
    IF lower(COALESCE(p->>'paid_in_cash', '')) <> 'true' THEN
        RETURN jsonb_build_object('ok', true, 'mode', 'book', 'account_name', p->>'account_name');
    END IF;
    v_state := finance.fn_cash_tracking_state(v_chat);
    IF v_state->>'state' = 'tracked' THEN
        RETURN jsonb_build_object('ok', true, 'mode', 'book', 'account_name', v_state->'wallet_account'->>'name');
    END IF;
    IF core.fn_chat_id_numeric(v_chat) THEN v_s := agent.fn_resolve_sender(v_chat::bigint); END IF;
    IF v_s->>'person_id' IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'The sender is not a known household member and there is no cash wallet - book nothing.');
    END IF;
    IF v_s->>'role' NOT IN ('owner', 'partner') THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'Whether cash is tracked is decided by an adult of the household. Book nothing and tell the user in one short sentence that cash spending already counts when the money is withdrawn from the bank.');
    END IF;
    BEGIN
        v_amount := abs(CASE WHEN jsonb_typeof(p->'amount') = 'number' THEN (p->>'amount')::numeric
                             ELSE NULLIF(finance.fn_parse_de_numeric(p->>'amount', true), '')::numeric END);
    EXCEPTION WHEN OTHERS THEN
        v_amount := NULL;
    END;
    IF v_amount IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'The amount "' || COALESCE(p->>'amount', '') || '" is not a number - pass it as the user said it, e.g. 5 or 4.50.');
    END IF;
    v_lang := agent.fn_person_lang(v_s->>'person_id')->>'lang';
    v_again := v_state->>'state' = 'declined';
    RETURN jsonb_build_object('ok', true, 'mode', 'ask',
        'text', CASE WHEN v_again THEN core.fn_ui_text('finance.cash.ask_again', v_lang)
                     ELSE core.fn_ui_text(CASE WHEN p->>'direction' = 'inflow' THEN 'finance.cash.ask_first_in' ELSE 'finance.cash.ask_first' END, v_lang, jsonb_build_object(
                              'amount', core.fn_fmt_money(v_amount, 'EUR', v_lang),
                              'description', COALESCE(NULLIF(btrim(p->>'description'), ''), '-'))) END,
        'buttons', jsonb_build_array(
            jsonb_build_object('text', core.fn_ui_text('finance.cash.btn_yes', v_lang), 'data', 'cash:yes'),
            jsonb_build_object('text', core.fn_ui_text(CASE WHEN v_again THEN 'finance.cash.btn_no_again' ELSE 'finance.cash.btn_no' END, v_lang),
                               'data', 'cash:no')));
END;
$$;

-- ============================================================
-- fn_cash_tracking_state (READ, STABLE) -- fuehrt dieser Absender Bargeld? Die eine Stelle der Regel
--   Zwei Fakten, je eine Adresse: "ja" = aktives Konto der Kontoart wallet (eigenes vor gemeinsamem, owner_person_id NULL);
--   "nein" = core.config finance.cash_tracking_declined (Haushalt, Knopf cash:no). Ein Bargeld-Konto einer anderen Person
--   zaehlt nicht. Eingabe: p_chat_id (Telegram-Chat des Absenders; unbekannt = nur das gemeinsame Konto zaehlt).
--   Rueckgabe {state: unasked|declined|tracked, wallet_account?: {id, name, label}} (wallet_account nur bei tracked).
--   Leser: fn_cash_route, fn_handle_cash_cb. Tests: tests/db/finance/test_fn_cash_route.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_cash_tracking_state(p_chat_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_s jsonb;
    v_w record;
BEGIN
    IF core.fn_chat_id_numeric(p_chat_id) THEN v_s := agent.fn_resolve_sender(p_chat_id::bigint); END IF;
    SELECT a.id, a.name, finance.fn_account_label(a.emoji, a.account_type, a.name) AS label INTO v_w
      FROM finance.accounts a
     WHERE a.account_type = 'wallet' AND a.status = 'active'
       AND (a.owner_person_id IS NULL OR a.owner_person_id = v_s->>'person_id')
     ORDER BY a.owner_person_id IS NULL, a.id
     LIMIT 1;
    IF v_w.id IS NOT NULL THEN
        RETURN jsonb_build_object('state', 'tracked', 'wallet_account', jsonb_build_object('id', v_w.id, 'name', v_w.name, 'label', v_w.label));
    END IF;
    RETURN jsonb_build_object('state',
        CASE WHEN core.fn_config_require('finance', 'finance', 'cash_tracking_declined') = 'true' THEN 'declined' ELSE 'unasked' END);
END;
$$;

-- ============================================================
-- fn_set_cash_tracking (ATOMIC WRITE) -- Antwort auf die Bargeld-Frage fuer den Haushalt merken
--   UPDATE-only auf core.config finance.cash_tracking_declined (Zeile vom Manifest-Seed; Muster core.fn_set_cron_enable).
--   Aufrufer nur der Knopf-Handler fn_handle_cash_cb (Haupt-Credential), nie das Modell. Eingabe p: {declined: bool}.
--   Rueckgabe {ok:true, declined} | {ok:false, reason} (kein bool, Zeile fehlt). Kein RAISE.
--   Tests: tests/db/finance/test_fn_cash_route.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_cash_tracking(p jsonb)
RETURNS jsonb LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_declined boolean;
BEGIN
    BEGIN
        v_declined := (p->>'declined')::boolean;
    EXCEPTION WHEN OTHERS THEN
        v_declined := NULL;
    END;
    IF v_declined IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'declined must be a boolean (true|false)');
    END IF;
    UPDATE core.config SET value = CASE WHEN v_declined THEN 'true' ELSE 'false' END
     WHERE package = 'finance' AND category = 'finance' AND key = 'cash_tracking_declined';
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'config row finance.cash_tracking_declined is missing (package seed)');
    END IF;
    RETURN jsonb_build_object('ok', true, 'declined', v_declined);
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_set_cash_tracking(jsonb) FROM public;
