-- ============================================================
-- estate.fn_handle_case_task_callback (CALLBACK HANDLER)
--   Callback-Handler hinter der Registry core.callback_handlers (prefix 'est' -> diese fn). Der Owner tippt an
--   der Erinnerungs-Karte (Zeitplan estate.remind_case_tasks) einen Button 'est:done:<task_id>' / 'est:skip:<task_id>'
--   -> der Orchestrator dispatcht ueber core.fn_dispatch_callback hierher (Eingabe p->>'data', p->>'chat_id').
--   Muster career.fn_handle_job_feedback.
--   Rollenmodell: SECURITY INVOKER + SET search_path=pg_catalog (CVE-2018-1058). Der Dispatcher laeuft
--   unter dem Host-RW-Credential (N8N_DB_USER) -> agent.fn_resolve_sender + estate.fn_set_case_task sind
--   erreichbar (anders als in den estate_rw-Write-fns).
--   Member-permeabel (core.callback_handlers.member_permeable=true; der Dispatcher core.fn_dispatch_callback
--   enforced es fail-closed + routet ein aufgeloestes Nicht-Owner-Mitglied hierher): der Sender muss ein
--   aufgeloestes Haushaltsmitglied sein (sonst {ok:false, toast}). Die eigentliche adults_only-Pruefung + der
--   "Fall offen?"-Guard + der Auto-Complete liegen in estate.fn_set_case_task (eine Write-fn, kein
--   Duplikat). Raised nie (der Dispatcher faengt sonst keinen Owner-Alert ab): jeder Fehler -> {ok:false,
--   reason, toast}.
--   Rueckgabe: {ok:true, edit, case_completed} | {ok:false, reason, toast, edit?}; reasons: 'unknown est action "<a>"',
--   'invalid task id "<x>"', 'unresolved sender', 'already set', 'set failed', sonst der reason aus fn_set_case_task.
--   edit (Registry-Feld, docs/package-contract.md §2): Text der Erinnerung bleibt, die Knoepfe verschwinden; nach Erfolg
--   append = Ausgangs-Zeile estate.dialog.line_done | line_not_applicable mit dem Aufgaben-Namen (estate.fn_case_task_title; ein Erfolgs-Toast
--   wiederholte nur die Zeile -> keiner); vom Nutzer schon abgehakt (already set, kein Write) -> Zeile zum
--   gespeicherten Status; Aufgabe weg oder Fall zu -> nur Knoepfe weg (wirken nie
--   mehr). Kein edit bei Rechte-/Eingabefehlern (Nachricht bleibt).
--   Toasts aus dem Textkatalog (estate.toast.*, core.toast.*) in der Sprache des Tippenden (agent.fn_person_lang:
--   Person -> Owner -> en; der Sender wird dafuer vor jeder Pruefung aufgeloest).
--   Tests: tests/db/estate/test_fn_handle_case_task_callback.sql
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_handle_case_task_callback(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog
AS $$
DECLARE
    v_data   TEXT := COALESCE(p->>'data', '');
    v_action TEXT := split_part(v_data, ':', 2);   -- 'est':<action>:<id>
    v_id_txt TEXT := split_part(v_data, ':', 3);
    v_id     BIGINT;
    v_chat   BIGINT;
    v_sender TEXT;
    v_status TEXT;
    v_cur    TEXT;
    v_res    JSONB;
    v_lang   TEXT;
BEGIN
    -- Sender zuerst aufloesen: jeder Toast kommt in der Sprache des Tippenden (Textkatalog §3.11; unaufgeloest ->
    -- Owner-Sprache, agent.fn_person_lang). chat_id RAISE-frei casten.
    BEGIN
        v_chat := NULLIF(p->>'chat_id', '')::bigint;
    EXCEPTION WHEN OTHERS THEN
        v_chat := NULL;
    END;
    v_sender := NULLIF(agent.fn_resolve_sender(v_chat)->>'person_id', '');
    v_lang := agent.fn_person_lang(v_sender)->>'lang';

    IF v_action NOT IN ('done', 'skip') THEN
        RETURN jsonb_build_object('ok', false, 'reason', format('unknown est action "%s"', v_action),
            'toast', core.fn_ui_text('core.toast.unknown_action', v_lang));
    END IF;
    BEGIN
        v_id := v_id_txt::bigint;
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('ok', false, 'reason', format('invalid task id "%s"', v_id_txt),
            'toast', core.fn_ui_text('estate.toast.invalid_task', v_lang));
    END;

    -- Member-permeabel: der Sender muss ein aufgeloestes Haushaltsmitglied sein (Owner ODER Partner/Kind);
    -- der Dispatcher hat member_permeable schon geprueft.
    IF v_sender IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unresolved sender',
            'toast', core.fn_ui_text('core.toast.unresolved_sender', v_lang));
    END IF;

    v_status := CASE v_action WHEN 'done' THEN 'done' ELSE 'not_applicable' END;

    -- Vom Nutzer schon abgehakt (Doppeltipp, alte Erinnerung): fn_set_case_task wuerde done_at neu stempeln oder done still
    -- auf not_applicable drehen. Ein vom System gesetzter Status (Abgleich) bleibt per Knopf aenderbar; Kinder laufen weiter
    -- in den adults_only-Backstop der Delegation.
    SELECT ct.status INTO v_cur FROM estate.case_tasks ct WHERE ct.id = v_id AND ct.status_source = 'user' AND ct.status <> 'open';
    IF v_cur IS NOT NULL AND core.fn_check_write_permission('adults_only', p->>'chat_id', NULL) IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'already set',
            'toast', core.fn_ui_text('estate.toast.task_already_set', v_lang),
            'edit', jsonb_build_object('keep_text', true, 'append', core.fn_ui_text(CASE v_cur WHEN 'done' THEN 'estate.dialog.line_done'
                                                                                          ELSE 'estate.dialog.line_not_applicable' END, v_lang,
                                                                       jsonb_build_object('task', estate.fn_case_task_title(v_id, v_lang)))));
    END IF;

    -- Delegiert an die eine Write-fn (adults_only-Backstop + "Fall offen?" + Auto-Complete). Wrap: ein
    -- unerwarteter Fehler darf keinen Owner-Alert ausloesen (der Dispatcher faengt nichts ab).
    BEGIN
        v_res := estate.fn_set_case_task(jsonb_build_object(
            'chat_id', p->>'chat_id', 'case_task_id', v_id, 'status', v_status));
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'set failed',
            'toast', core.fn_ui_text('core.toast.save_failed', v_lang));
    END;

    IF COALESCE((v_res->>'ok')::boolean, false) THEN
        RETURN jsonb_build_object('ok', true,
            'edit', jsonb_build_object('keep_text', true, 'append', core.fn_ui_text(CASE v_action WHEN 'done' THEN 'estate.dialog.line_done'
                                                                                          ELSE 'estate.dialog.line_not_applicable' END, v_lang,
                                                                       jsonb_build_object('task', estate.fn_case_task_title(v_id, v_lang)))),
            'case_completed', COALESCE((v_res->>'case_completed')::boolean, false));
    ELSIF v_res->>'reason' LIKE 'Write rejected%' THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_res->>'reason',
            'toast', core.fn_ui_text('estate.toast.adults_only', v_lang));
    ELSE
        RETURN jsonb_build_object('ok', false, 'reason', v_res->>'reason',
            'toast', core.fn_ui_text(CASE WHEN v_res->>'reason' LIKE 'the case%' THEN 'estate.toast.case_closed'
                                          ELSE 'estate.toast.task_not_found' END, v_lang),
            'edit', jsonb_build_object('keep_text', true));
    END IF;
END;
$$;
