-- ============================================================
-- fn_setup_answer (WRITE, kein HITL) -- eine Antwort des Nutzers in der Ersteinrichtung speichern
--   Eingabe: chat_id, question_key, answer, amount, item (der offene Punkt laut fn_setup_next, bei current_balance leer),
--   account_id (bei confirm_account no: das abgelehnte Konto, aus fn_setup_next).
--   question_key: current_balance (answer = Stand) | confirm_account (yes|no) | Schluessel eines offenen Punkts:
--   answer skip, accept (uebernimmt item.suggested_amount), total|per_share (nach Rueckfrage) oder amount, die Lesart klaert
--   fn_resolve_cost_basis (item.ref_price). Einstand 0 gibt es nicht.
--   Punkt mit row_date (Stueckzahl von vor einem Split): nur answer total mit dem Gesamtbetrag.
--   Nicht aus der Datei ableitbare Punkte (mixed_currency, position_incomplete, merger_unclear, shares_unclear) kennen nur skip.
--   user_message (opt; Auftrag des Werkzeugs): Stand und Einstand gelten nur, wenn sie in der aktuellen Nachricht stehen
--   (finance.fn_unstated_value -> {ok:false, code:'balance_not_stated'}; Stand eines anderen Tags -> code date_not_stated,
--   ask balance_today; beim Einstand zaehlt nur der Betrag); accept braucht keine Zahl (Wert aus der DB). Ein
--   genannter Stand wird ein Sitzungs-Angebot fuer die Konto-Anlage (fn_offer_user_value, Herkunft message). Vor der
--   Rueckfrage pro Stueck/gesamt merkt sich die Sitzung den geprueften Betrag (decisions.cost_pending); die Antwort
--   per_share|total nimmt ihn von dort, ein Betrag des Modells zaehlt dann nicht. Ohne user_message wie bisher.
--   RUECKGABE: {ok:true, saved:true} | {ok:true, saved:false, ask:{key, as_per_share, as_total}, say} (genau eine Rueckfrage)
--   | {ok:false, reason}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_setup_answer(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_key    TEXT := p->>'question_key';
    v_answer TEXT := lower(btrim(COALESCE(p->>'answer', '')));
    v_item   JSONB := p->'item';
    v_amount NUMERIC;
    v_basis  JSONB;
    v_val    JSONB;
    v_s      finance.setup_session%ROWTYPE;
    v_unstated JSONB;
BEGIN
    SELECT * INTO v_s FROM finance.setup_session
    WHERE chat_id = p->>'chat_id' AND created_at > finance.fn_setup_session_cutoff() ORDER BY updated_at DESC LIMIT 1;
    IF v_s.id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'There is no open first-time setup.');
    END IF;

    IF v_key = 'current_balance' THEN
        v_amount := round(finance.fn_parse_numeric_or_null(p->>'answer', true), 2);
        IF v_amount IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'The balance "' || COALESCE(p->>'answer', '') || '" is not a number - ask again.');
        END IF;
        IF p ? 'user_message' THEN
            v_unstated := finance.fn_unstated_value(v_amount, NULL, p->>'user_message', NULL);
            -- Stand eines anderen Tags: die Einrichtung bucht heute und hat keine Tag-Eingabe -> nach dem heutigen fragen
            IF v_unstated->>'code' = 'date_not_stated' THEN
                RETURN v_unstated || jsonb_build_object('ask', 'balance_today', 'reason', 'The setup needs the balance as of today, '
                    || 'the message names another day - ask the user for today''s balance exactly as the bank app shows it, in digits.');
            END IF;
            IF v_unstated IS NOT NULL THEN RETURN v_unstated; END IF;
            -- genannter Stand traegt die Konto-Anlage danach (tool_create_account liest ihn aus dem Angebot, nicht vom Modell)
            PERFORM finance.fn_offer_user_value(jsonb_build_object('chat_id', p->>'chat_id', 'amount', v_amount,
                'balance_date', core.fn_today()::text, 'origin', 'message', 'setup_session_id', v_s.id::text));
        END IF;
        v_val := to_jsonb(v_amount);
    ELSIF v_key = 'confirm_account' THEN
        IF v_answer NOT IN ('yes', 'no') THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'Answer yes or no.');
        END IF;
        IF v_answer = 'yes' THEN
            UPDATE finance.setup_session SET decisions = decisions || '{"account_confirmed":true}'::jsonb, updated_at = now() WHERE id = v_s.id;
        ELSE
            UPDATE finance.setup_session
            SET decisions = decisions || jsonb_build_object('rejected_account', (p->>'account_id')), cash_account_id = NULL, updated_at = now()
            WHERE id = v_s.id;
        END IF;
        RETURN jsonb_build_object('ok', true, 'saved', true);
    ELSE
        IF v_item IS NULL OR v_item->>'key' IS DISTINCT FROM v_key THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'This is not the open question. Call tool_import_setup without an answer to see it.');
        END IF;
        IF v_answer = 'skip' THEN
            v_val := '{"skip":true}'::jsonb;
        ELSIF v_item->>'type' = 'shares_unclear' THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'The file gives no reliable number of units, and neither a cost nor a number named now can settle that here. '
                || 'Say so in plain words, say that this position is left out for now and can be added right after the setup, and call again with answer skip once the user agrees to go on.');
        ELSIF v_item->>'type' IN ('mixed_currency', 'position_incomplete', 'merger_unclear') THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'This position can only be left out (answer skip) and entered by hand later.');
        ELSIF v_answer = 'accept' AND (v_item->>'suggested_amount')::numeric > 0 THEN
            v_val := jsonb_build_object('amount', (v_item->>'suggested_amount')::numeric);
        ELSE
            v_amount := finance.fn_parse_numeric_or_null(p->>'amount', true);
            -- Antwort auf die Rueckfrage pro Stueck/gesamt: der Betrag ist der schon gepruefte aus der Sitzung, ein anderer
            -- des Modells zaehlt nicht ("insgesamt" traegt keine Zahl)
            IF p ? 'user_message' AND v_answer IN ('per_share', 'total') AND v_s.decisions->'cost_pending'->>'key' = v_key THEN
                v_amount := (v_s.decisions->'cost_pending'->>'amount')::numeric;
            ELSIF p ? 'user_message' AND v_amount IS NOT NULL AND NOT finance.fn_stated_amount(v_amount, p->>'user_message') THEN
                -- Einstand traegt keinen Stichtag: ein Kaufdatum in der Nachricht zaehlt nicht als anderer Tag
                RETURN finance.fn_unstated_value(v_amount, NULL, p->>'user_message', NULL);
            END IF;
            IF v_amount IS NULL OR v_amount <= 0 THEN
                RETURN jsonb_build_object('ok', false, 'reason', 'A cost above 0 is needed, or leave the position out (answer skip).');
            END IF;
            -- ein Preis je Stueck von heute gehoert zur Stueckzahl nach dem Split
            IF v_item ? 'row_date' AND v_answer <> 'total' THEN
                RETURN jsonb_build_object('ok', false, 'reason', 'The number of units is counted before a later stock split, so only the total cost of all these units '
                    || 'on that day is accepted, never a price per unit. If the user named such a total, call again with answer total; otherwise ask for the total or leave it out (answer skip).');
            END IF;
            IF v_answer = 'per_share' THEN
                v_val := jsonb_build_object('amount', round(v_amount * (v_item->>'shares')::numeric, 2));
            ELSIF v_answer = 'total' THEN
                v_val := jsonb_build_object('amount', round(v_amount, 2));
            ELSE
                v_basis := finance.fn_resolve_cost_basis(v_amount, (v_item->>'shares')::numeric, (v_item->>'ref_price')::numeric);
                IF v_basis->>'kind' = 'ask' THEN
                    UPDATE finance.setup_session SET decisions = decisions || jsonb_build_object('cost_pending',
                        jsonb_build_object('key', v_key, 'amount', v_amount)), updated_at = now() WHERE id = v_s.id;
                    RETURN jsonb_build_object('ok', true, 'saved', false, 'ask', jsonb_build_object('key', v_key,
                        'as_per_share', v_basis->'as_per_share', 'as_total', v_basis->'as_total'),
                        'say', 'Ask once whether the amount is per unit or in total, then call tool_import_setup with the same amount and answer per_share or total.');
                END IF;
                v_val := jsonb_build_object('amount', (v_basis->>'cost_total')::numeric);
            END IF;
        END IF;
    END IF;

    UPDATE finance.setup_session SET decisions = (decisions - 'cost_pending') || jsonb_build_object(v_key, v_val), updated_at = now()
    WHERE id = v_s.id;
    RETURN jsonb_build_object('ok', true, 'saved', true);
END;
$$;
