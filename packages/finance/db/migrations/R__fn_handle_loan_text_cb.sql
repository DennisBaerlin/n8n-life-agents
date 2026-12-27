-- ============================================================
-- finance.fn_handle_loan_text_cb(p) (CALLBACK HANDLER) — Registry-Handler des Callback-Prefix 'loan' (owner-only)
--   Knopf „Als Text zeigen“ unter dem Bild „Kredit bald abbezahlt“ (loan:text:<loan_id>, gesetzt von
--   finance.fn_loan_runoff_picture). Holt den Wortlaut frisch aus finance.fn_loan_runoff_message (eine Adresse fuer
--   Morgen-Nachricht und Knopf; Zahlen zum Zeitpunkt des Tipps) in der Sprache des Tippenden und gibt ihn als result.reply
--   {text, buttons} -> der Orchestrator sendet ihn als neue Nachricht (core.sub_send_messages), ohne Modell.
--   p: { data:'loan:text:<loan_id>' (Pflicht), chat_id (from.id, Sprache), chat_type (Pflicht) }.
--   Rueckgabe: {ok:true, toast, reply:{text, buttons}} | {ok:false, reason: not_private_chat|gone, toast}.
--   gone = kaputte Daten, unbekannter Kredit oder kein absehbares Ende mehr (fn_loan_runoff_message ok:false).
--   Owner-only ueber die Registry (kein member_permeable; die Erinnerung geht nur an den Owner). Kein Write, Doppel-Tipp
--   schickt den Text zweimal (bewusst, wie die Listen). Nie RAISE (Dispatcher-Vertrag).
--   SECURITY INVOKER (laeuft unter der Host-Cred des Dispatchers), search_path gepinnt.
--   Tests: tests/db/finance/test_fn_handle_loan_text_cb.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_handle_loan_text_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data text := COALESCE(p->>'data', '');
    v_id   text := split_part(v_data, ':', 3);
    v_chat text := COALESCE(p->>'chat_id', '');
    v_lang text;
    v_m    jsonb;
BEGIN
    IF core.fn_chat_id_numeric(v_chat) THEN
        v_lang := agent.fn_person_lang(agent.fn_resolve_sender(v_chat::bigint)->>'person_id')->>'lang';
    ELSE
        v_lang := agent.fn_person_lang(NULL)->>'lang';
    END IF;

    IF COALESCE(p->>'chat_type', '') <> 'private' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_private_chat',
            'toast', core.fn_ui_text('finance.dialog.loan_end_text_private', v_lang));
    END IF;
    IF split_part(v_data, ':', 2) = 'text' AND split_part(v_data, ':', 4) = '' AND v_id ~ '^[0-9]{1,9}$' THEN
        v_m := finance.fn_loan_runoff_message(jsonb_build_object('loan_id', v_id::int, 'lang', v_lang));
    END IF;
    IF v_m IS NULL OR NOT COALESCE((v_m->>'ok')::boolean, false) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'gone',
            'toast', core.fn_ui_text('finance.dialog.loan_end_text_gone', v_lang));
    END IF;
    RETURN jsonb_build_object('ok', true, 'toast', core.fn_ui_text('finance.dialog.loan_end_text_toast', v_lang),
        'reply', jsonb_build_object('text', v_m->>'text', 'buttons', v_m->'buttons'));
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'gone',
        'toast', core.fn_ui_text('finance.dialog.loan_end_text_gone', v_lang));
END;
$$;
