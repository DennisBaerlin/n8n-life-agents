-- ============================================================
-- fn_import_value_origin (Baustein) -- stammen die Nutzer-Werte einer Import-Zeile aus der aktuellen Nachricht?
--   Sammel-Import aus dem Chat (fn_import_stage mit source chat) und jede Korrektur (fn_import_update_row) pruefen je
--   entity_type eine feste Feldliste gegen den Nutzertext (finance.fn_stated_amount, finance.fn_stated_date). Nicht in der
--   Liste stehen Werte, die das Modell aus Worten in einen Code uebersetzt (Rhythmus, erster Zahltag, Gueltig-ab, Laufzeit-
--   und Fristtage), Codes und Schalter.
--   fn_import_value_fields(typ) -> text[]: die geprueften Felder (Teilmenge von fn_import_allowed_keys).
--   fn_import_row_origin(p, typ, werte, stapel, name) -> jsonb: {ok:true, offers:[...]} oder die Ablehnung.
--   fn_import_redeem_offers(angebote) -> jsonb|NULL: die gelesenen Stapel-Angebote einloesen, NULL = alle eingeloest.
--   Tests: tests/db/finance/test_fn_import_stage.sql
-- ============================================================

-- ============================================================
-- fn_import_value_fields (rein, IMMUTABLE) -- Felder einer Import-Zeile, deren Wert in der Nachricht stehen muss
--   Betraege, Staende, Stueckzahl, Kurs und die Stichtage eines Werts (transaction_date, value_updated_at, statement_date).
--   Eingabe: p_type (entity_type). Rueckgabe: text[] (leer bei unbekanntem Typ).
--   Tests: tests/db/finance/test_fn_import_stage.sql (F0: Liste und Teilmenge der erlaubten Felder)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_import_value_fields(p_type text)
RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_type
        WHEN 'account' THEN ARRAY['opening_balance']
        WHEN 'stock_buy' THEN ARRAY['shares','price_per_share','order_fee','transaction_date']
        WHEN 'reward' THEN ARRAY['shares','transaction_date']
        WHEN 'insurance' THEN ARRAY['premium_amount','annual_premium','coverage_amount']
        WHEN 'pension' THEN ARRAY['current_value','guaranteed_monthly_pension','contribution_amount','value_updated_at']
        WHEN 'pension_statement' THEN ARRAY['reached_claim','projection','scenario_1pct','scenario_2pct','em_monthly','earning_points','statement_date']
        WHEN 'recurring_payment' THEN ARRAY['amount']
        WHEN 'real_estate' THEN ARRAY['current_value','value_updated_at']
        WHEN 'savings_goal' THEN ARRAY['target_amount','monthly_savings_rate','already_saved']
        WHEN 'loan' THEN ARRAY['original_amount','current_balance','monthly_annuity']
        ELSE ARRAY[]::text[]
    END;
$$;

-- ============================================================
-- fn_import_row_origin (STABLE) -- prueft die Werte einer Import-Zeile gegen die aktuelle Nachricht
--   Eingabe: p jsonb (user_message, chat_id), p_type text, p_values jsonb (normalisierte Werte, fn_import_normalize_payload;
--   bei einer Korrektur nur die geaenderten Felder), p_batch uuid (Stapel der Zeile, NULL = neuer Stapel), p_name text.
--   Regeln: 0 und leere Werte gelten ohne Nennung; ein Tag (*_date, *_at) muss genannt sein (fn_stated_date); ein Betrag als
--   Ziffern (fn_stated_amount). opening_balance einer Konto-Zeile gilt auch als Angebot an genau diesen Stapel und Chat
--   (fn_stated_or_offered, Bindung batch_id; der gedruckte Cash-Stand eines neuen Depots, fn_offer_balance_targets).
--   Rueckgabe: {ok:true, offers:[Rueckgaben von fn_stated_or_offered mit offer_id]} oder
--   {ok:false, code:'value_not_stated'|'date_not_stated'|'balance_not_stated', field, name, reason}. Liest nur.
--   Tests: tests/db/finance/test_fn_import_stage.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_import_row_origin(p jsonb, p_type text, p_values jsonb, p_batch uuid, p_name text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_field  TEXT;
    v_raw    TEXT;
    v_origin JSONB;
    v_offers JSONB := '[]'::jsonb;
BEGIN
    FOREACH v_field IN ARRAY finance.fn_import_value_fields(p_type) LOOP
        v_raw := NULLIF(trim(COALESCE(p_values->>v_field, '')), '');
        CONTINUE WHEN v_raw IS NULL;
        IF v_field ~ '_(date|at)$' THEN
            -- ungueltige Form meldet fn_import_validate_row als Zeilenfehler
            CONTINUE WHEN NOT pg_input_is_valid(v_raw, 'date');
            IF NOT finance.fn_stated_date(v_raw::date, p->>'user_message') THEN
                RETURN jsonb_build_object('ok', false, 'code', 'date_not_stated', 'field', v_field, 'name', p_name,
                    'reason', format('The day in %s for "%s" is not in the current message - nothing was staged or changed. '
                        || 'Ask the user for that day (e.g. 14.01.2000), then call again.', v_field, p_name));
            END IF;
            CONTINUE;
        END IF;
        CONTINUE WHEN NOT pg_input_is_valid(v_raw, 'numeric') OR v_raw::numeric = 0;
        CONTINUE WHEN finance.fn_stated_amount(v_raw::numeric, p->>'user_message');
        IF p_type = 'account' AND v_field = 'opening_balance' THEN
            v_origin := finance.fn_stated_or_offered(p, v_raw::numeric, NULL,
                jsonb_build_object('batch_id', p_batch::text, 'currency', p_values->>'currency'), p_name);
            IF (v_origin->>'ok')::boolean AND v_origin ? 'offer_id' THEN
                v_offers := v_offers || jsonb_build_array(v_origin || jsonb_build_object('name', p_name));
                CONTINUE;
            END IF;
            RETURN v_origin || jsonb_build_object('field', v_field, 'name', p_name);
        END IF;
        RETURN jsonb_build_object('ok', false, 'code', 'value_not_stated', 'field', v_field, 'name', p_name,
            'reason', format('The value of %s for "%s" is not in the current message (one from an earlier message or written in '
                || 'words does not count) - nothing was staged or changed. Ask the user to send these values again in digits, '
                || 'in one message, then call again.', v_field, p_name));
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'offers', v_offers);
END;
$$;

-- ============================================================
-- fn_import_redeem_offers (WRITE) -- loest die von fn_import_row_origin gelesenen Stapel-Angebote ein
--   Der Aufrufer ruft die fn nach allen Pruefungen und vor seinem ersten Write (fn_redeem_offer: ein inzwischen ersetztes
--   Angebot gilt nicht).
--   Eingabe: p_offers jsonb (Array). Rueckgabe: NULL = alle eingeloest; sonst die Ablehnung fn_offer_replaced(name).
--   Tests: tests/db/finance/test_fn_import_stage.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_import_redeem_offers(p_offers jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_o JSONB;
BEGIN
    FOR v_o IN SELECT * FROM jsonb_array_elements(COALESCE(p_offers, '[]'::jsonb)) LOOP
        IF NOT finance.fn_redeem_offer(v_o) THEN RETURN finance.fn_offer_replaced(v_o->>'name'); END IF;
    END LOOP;
    RETURN NULL;
END;
$$;
