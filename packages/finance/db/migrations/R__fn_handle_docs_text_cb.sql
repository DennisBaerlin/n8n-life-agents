-- ============================================================
-- finance.fn_handle_docs_text_cb(p) (CALLBACK HANDLER) — Registry-Handler des Callback-Prefix 'docs' (owner-only)
--   Knopf „Als Text zeigen“ bzw. „Alles als Text-Liste“ unter den Bildern Monats-Check (docs:text:statements) und
--   Renten-Check (docs:text:pensions), gesetzt von finance.fn_docs_due_picture. Holt den Wortlaut frisch aus
--   finance.fn_docs_due_message (eine Adresse fuer Morgen-Nachricht und Knopf; Stand zum Zeitpunkt des Tipps) in der Sprache des
--   Tippenden und gibt ihn als result.reply {text, buttons} -> der Orchestrator sendet ihn als neue Nachricht, ohne Modell.
--   Die Text-Fassung traegt den Abschalt-Knopf der Erinnerung (cron_off:<key>).
--   p: { data:'docs:text:statements|pensions' (Pflicht), chat_id (from.id, Sprache), chat_type (Pflicht) }.
--   Rueckgabe: {ok:true, toast, reply:{text, buttons}}
--   | {ok:false, reason: not_private_chat|inactive|bad_data, toast} (Knoepfe bleiben)
--   | {ok:false, reason: nothing_due, toast, edit:{append:''}} (nichts fehlt mehr: Einblendung, die Knoepfe verschwinden).
--   Paket aus: die Registry prueft das nicht, deshalb hier (core.fn_package_active). Owner-only ueber die Registry (kein
--   member_permeable; die Erinnerung geht nur an den Owner). Kein Write; ein Doppel-Tipp schickt den Text zweimal (bewusst,
--   wie die Listen). Nie RAISE (Dispatcher-Vertrag). SECURITY INVOKER (Host-Rolle des Dispatchers), search_path gepinnt.
--   Tests: tests/db/finance/test_fn_handle_docs_text_cb.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_handle_docs_text_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data text := COALESCE(p->>'data', '');
    v_kind text := split_part(v_data, ':', 3);
    v_chat text := COALESCE(p->>'chat_id', '');
    v_lang text;
    v_m    jsonb;
    v_text text;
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
    IF NOT core.fn_package_active('finance') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'inactive',
            'toast', core.fn_ui_text('finance.dialog.docs_text_inactive', v_lang));
    END IF;
    IF split_part(v_data, ':', 2) <> 'text' OR split_part(v_data, ':', 4) <> '' OR v_kind NOT IN ('statements', 'pensions') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'bad_data',
            'toast', core.fn_ui_text('core.orch.toast_action_unavailable', v_lang));
    END IF;

    v_m := finance.fn_docs_due_message(jsonb_build_object('kind', v_kind));
    IF NOT COALESCE((v_m->>'count')::int > 0, false) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'nothing_due', 'edit', jsonb_build_object('append', ''),
            'toast', core.fn_ui_text(CASE v_kind WHEN 'statements' THEN 'finance.dialog.monthly_check_text_gone'
                                                 ELSE 'finance.dialog.pension_statement_text_gone' END, v_lang));
    END IF;
    -- Bloecke mit Leerzeile, Zeilen eines Blocks mit Zeilenumbruch
    SELECT string_agg(blk, E'\n\n' ORDER BY bo) INTO v_text
      FROM (SELECT b.o AS bo, (SELECT string_agg(core.fn_ui_render_values(l.v, v_lang) #>> '{}', E'\n' ORDER BY l.o)
                                 FROM jsonb_array_elements(b.v) WITH ORDINALITY l(v, o)) AS blk
              FROM jsonb_array_elements(v_m->'text') WITH ORDINALITY b(v, o)) x;
    RETURN jsonb_build_object('ok', true, 'toast', core.fn_ui_text('finance.dialog.docs_text_toast', v_lang),
        'reply', jsonb_build_object('text', v_text, 'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object(
            'text', core.fn_ui_text('core.reminders.btn_off', v_lang), 'data', CASE v_kind WHEN 'statements' THEN 'cron_off:reconcile_accounts' ELSE 'cron_off:remind_pension_statement' END)))));
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'bad_data',
        'toast', core.fn_ui_text('core.orch.toast_action_unavailable', v_lang));
END;
$$;
