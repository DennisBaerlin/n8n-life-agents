-- ============================================================
-- core.fn_handle_list_cb(p) — Registry-Handler des Callback-Prefix 'list' (member_permeable)
--   Knoepfe „Als Text zeigen“ unter einem Listen-Bild und „Alles als Text-Liste“ an der Ankuendigung einer langen Liste
--   (list:<package>:<list>, gesetzt von agent.tool_show_list). Bei Erfolg {ok:true, route:'list', list, package} -> der
--   Orchestrator ('List route?') ruft agent.tool_show_list mit mode='text' fuer den Tippenden, ohne Modell-Lauf.
--   p: { data:'list:<package>:<list>' (Pflicht), chat_id (from.id, fuer die Sprache des Toasts), chat_type (Pflicht) }.
--   Regeln: nur Privatchat; <package>:<list> muss eine Zeile in core.chat_lists sein (nie Caller-Text als Identifier), ein
--   weiteres ':'-Segment zaehlt als unbekannt.
--   Rolle, Paket aktiv und Sichtbarkeit prueft erst core.fn_list_card (eine Adresse); was dort scheitert, meldet der
--   Orchestrator als Nachricht, nicht als Toast. Kein Write, Doppel-Tipp liefert die Liste zweimal (bewusst).
--   RUECKGABE: {ok:true, route:'list', list, package} | {ok:false, reason: not_private_chat|unknown_list, toast}
--   Nie RAISE (Dispatcher-Vertrag). Toast in der Sprache des Tippenden (agent.fn_person_lang): core.list.unavailable (kein
--   Privatchat), core.list.gone (alter Knopf einer Liste, die es nicht mehr gibt).
--   SECURITY INVOKER (laeuft unter der Host-Cred des Dispatchers), search_path gepinnt.
--   Tests: tests/db/core/test_fn_handle_list_cb.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_handle_list_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data text := COALESCE(p->>'data', '');
    v_pkg  text := split_part(v_data, ':', 2);
    v_list text := split_part(v_data, ':', 3);
    v_chat text := COALESCE(p->>'chat_id', '');
    v_lang text;
BEGIN
    IF core.fn_chat_id_numeric(v_chat) THEN
        v_lang := agent.fn_person_lang(agent.fn_resolve_sender(v_chat::bigint)->>'person_id')->>'lang';
    ELSE
        v_lang := agent.fn_person_lang(NULL)->>'lang';
    END IF;

    IF COALESCE(p->>'chat_type', '') <> 'private' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_private_chat',
            'toast', core.fn_ui_text('core.list.unavailable', v_lang));
    END IF;
    IF split_part(v_data, ':', 4) <> ''
       OR NOT EXISTS (SELECT 1 FROM core.chat_lists l WHERE l.package = v_pkg AND l.list_key = v_list) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_list',
            'toast', core.fn_ui_text('core.list.gone', v_lang));
    END IF;
    RETURN jsonb_build_object('ok', true, 'route', 'list', 'list', v_list, 'package', v_pkg);
END;
$$;
