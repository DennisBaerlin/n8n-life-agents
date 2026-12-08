-- ============================================================
-- fn_handle_cash_cb (CALLBACK HANDLER) -- Registry-Handler des Callback-Prefix 'cash' (member_permeable)
--   Knoepfe unter der Bargeld-Frage (fn_cash_route). Erwachsene (owner/partner) duerfen tippen, auch in der Gruppe
--   (der Tippende ist p.chat_id); Kind oder unbekannter Absender -> not_allowed. Der Tipp ist die Antwort, keine Karte: er aendert kein Geld und ist
--   bei der naechsten Bargeld-Frage umkehrbar (docs/reference/packages.md *Knopf statt Karte*).
--   cash:no  -> fn_set_cash_tracking(declined true); die Erklaerung done_no ist die Zeile unter der Frage (edit.append), keine
--               zweite Nachricht (sie saehe nach dem Knopf-Ausgang dieselbe Tatsache doppelt). Partner -> owner_notice in Owner-Sprache.
--   cash:yes -> Bargeld-Konto fuer den Tippenden schon da: Hinweis mit Namen als Zeile unter der Frage (edit.append). Sonst declined
--               false (das Nein gilt nicht mehr) und eine neue Nachricht (reply) fragt nach dem Bestand nach dem Einkauf (wartet auf
--               die Antwort); angelegt wird erst ueber tool_create_account (Karte). Der Bar-Einkauf selbst wird nicht nachgebucht.
--   Ohne append zeigt die Frage die Vergangenheitsform des Knopfs (Knopf-Ausgang core.sub_mark_tapped). Doppel-Tipp ist harmlos.
--   p: {data, chat_id, chat_type}. Rueckgabe {ok:true, toast?, edit?:{keep_text, append}, reply?:{text}, owner_notice?} |
--   {ok:false, reason (not_allowed|unknown|error), toast}. Nie RAISE (EXCEPTION WHEN OTHERS).
--   Tests: tests/db/finance/test_fn_handle_cash_cb.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_handle_cash_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data  text := COALESCE(p->>'data', '');
    v_chat  text := COALESCE(p->>'chat_id', '');
    v_s     jsonb;
    v_lang  text;
    v_state jsonb;
    v_res   jsonb;
    v_owner text;
BEGIN
    IF core.fn_chat_id_numeric(v_chat) THEN v_s := agent.fn_resolve_sender(v_chat::bigint); END IF;
    v_lang := agent.fn_person_lang(v_s->>'person_id')->>'lang';
    IF v_s->>'person_id' IS NULL OR v_s->>'role' NOT IN ('owner', 'partner') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_allowed', 'toast', core.fn_ui_text('finance.cash.toast_not_allowed', v_lang));
    END IF;
    IF v_data NOT IN ('cash:yes', 'cash:no') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown', 'toast', core.fn_ui_text('finance.cash.toast_expired', v_lang));
    END IF;

    IF v_data = 'cash:no' THEN
        v_res := finance.fn_set_cash_tracking(jsonb_build_object('declined', true));
        IF NOT (v_res->>'ok')::boolean THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'error', 'toast', core.fn_ui_text('finance.cash.toast_expired', v_lang));
        END IF;
        v_res := jsonb_build_object('ok', true,
                                    'edit', jsonb_build_object('keep_text', true, 'append', core.fn_ui_text('finance.cash.done_no', v_lang)));
        IF v_s->>'role' <> 'owner' THEN
            v_owner := agent.fn_person_lang(agent.fn_owner_person_id())->>'lang';
            v_res := v_res || jsonb_build_object('owner_notice',
                core.fn_ui_text('finance.cash.owner_notice', v_owner, jsonb_build_object('person', v_s->>'first_name')));
        END IF;
        RETURN v_res;
    END IF;

    v_state := finance.fn_cash_tracking_state(v_chat);
    IF v_state->>'state' = 'tracked' THEN
        RETURN jsonb_build_object('ok', true,
            'edit', jsonb_build_object('keep_text', true, 'append',
                core.fn_ui_text('finance.cash.exists', v_lang, jsonb_build_object('name', COALESCE(v_state->'wallet_account'->>'label', v_state->'wallet_account'->>'name')))));
    END IF;
    v_res := finance.fn_set_cash_tracking(jsonb_build_object('declined', false));
    IF NOT (v_res->>'ok')::boolean THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'error', 'toast', core.fn_ui_text('finance.cash.toast_expired', v_lang));
    END IF;
    RETURN jsonb_build_object('ok', true,
                              'reply', jsonb_build_object('text', core.fn_ui_text('finance.cash.ask_amount', v_lang)));
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'error', 'toast', core.fn_ui_text('finance.cash.toast_expired', v_lang));
END;
$$;
