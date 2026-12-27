-- ============================================================
-- core.fn_hitl_texts (READ, Text-Buendel des HITL-Gates agent.tool_human_approval)
--   Liefert je moeglichem Empfaenger die Sprache, das Intl-Locale und alle Texte, die der Gate-Renderer
--   ('Compose messages', Get-HitlComposeJs) braucht: die Gate-Chrome-Keys (Hinweis, Knoepfe, Mitglied-Texte,
--   "Teil n/N" langer Karten, Format-Woerter) + jeden key-foermigen String des strukturierten Summary (New-HitlSummary: title, labels,
--   note-/key-/tpl-Werte, Parameter) und bei kind=enum den Wert-Key <enum>.<wert> (Wert lower + Nicht-[a-z0-9_]
--   -> '_', dieselbe Regel im Renderer).
--   Ein Lookup-Pfad: beide Buendel kommen aus agent.fn_ui_texts_for (dieselbe Key-Sammlung + Sprach-Kette wie die
--   Cron-/Gate-Texte), ohne den DEFINER-Wrapper -> das Gate braucht unter core_ro keinen weiteren Grant.
--     owner  = Sprache des Owners (agent.fn_person_lang, Kette Person -> Owner -> en)
--     member = nur wenn chat_id numerisch ist und zu einem Nicht-Owner aufloest (agent.fn_resolve_sender —
--              dieselbe Quelle wie der Gate-Zweig 'Is member?'), sonst null; traegt den Namen fuer die
--              Owner-Texte "Mitglied X beantragt" / "X hat bestaetigt".
--   Sicherheit: liefert nie eine chat_id — Texte entscheiden nie ueber Empfaenger/approverIds (die bleiben im
--   Gate an Resolve sender/$OWNER_CHAT_ID gebunden). Wirft nie bei kaputtem/String-Summary (dann nur die
--   Chrome-Keys); ein DB-Fehler stoppt das Gate fail-closed (kein onError am Knoten).
--   languages = Code -> Eigenname (Zeilen kind=language).
--   Eingabe p: {summary, chat_id}
--   Rueckgabe: {owner:{lang, locale, t:{key:text}}, member:{lang, locale, name, t}|null, languages:{code:name}, today (Stand im Bild)}
--   Tests: tests/db/core/test_fn_hitl_texts.sql; core_ro-Perspektive tests/db/cross/test_role_permissions.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_hitl_texts(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_chrome  text[] := ARRAY[
        'core.hitl.btn_create', 'core.hitl.btn_change', 'core.hitl.btn_book', 'core.hitl.btn_delete', 'core.hitl.btn_end',
        'core.hitl.btn_create_done', 'core.hitl.btn_change_done', 'core.hitl.btn_book_done', 'core.hitl.btn_delete_done', 'core.hitl.btn_end_done',
        'core.hitl.btn_adjust', 'core.hitl.btn_keep', 'core.hitl.btn_reject', 'core.hitl.btn_reject_done', 'core.hitl.cancel', 'core.list.show_text', 'core.hitl.show_details',
        'core.hitl.out_adjust_create', 'core.hitl.out_adjust_change', 'core.hitl.out_adjust_book',
        'core.hitl.out_decline_create', 'core.hitl.out_decline_change', 'core.hitl.out_decline_book', 'core.hitl.out_decline_delete', 'core.hitl.out_decline_end',
        'core.hitl.caption_create', 'core.hitl.caption_change', 'core.hitl.caption_book', 'core.hitl.caption_delete', 'core.hitl.caption_end',
        'core.hitl.caption_request', 'core.hitl.caption_info', 'core.hitl.caption_member', 'core.hitl.out_member_sent', 'core.hitl.member_requests', 'core.hitl.member_confirmed', 'core.hitl.part', 'core.hitl.caption_part', 'core.hitl.note_unchanged',
        'core.list.stamp', 'core.list.picture_of',
        'core.fmt.empty', 'core.fmt.default_suffix', 'core.fmt.yes', 'core.fmt.no', 'core.fmt.removed'];
    -- Die Summary-Keys sammelt agent.fn_ui_texts_for aus dem Dokument (robust: jede Form-Abweichung -> nur
    -- Chrome-Keys). Generisch: jeder key-foermige String im Summary (title, labels, note-/key-/tpl-Werte, auch
    -- verschachtelte Parameter) + die Enum-Wert-Keys; Deckel 500. Ein Nutzer-Freitext, der zufaellig key-foermig
    -- ist, kostet nur einen Fallback-Eintrag (der Renderer uebersetzt nur Felder, die er als Key kennt).
    -- Eigene Knopf-Texte (approve_key, keep_key) bringen ihre Vergangenheitsform <key>_done mit, approve_key auch den Satz
    -- unter dem Bild (btn_x -> caption_x; fehlt er im Katalog, liefert fn_ui_texts den Key selbst und das Gate nimmt den Satz der Art).
    v_req     jsonb := jsonb_build_object('doc', p->'summary', 'keys', to_jsonb(v_chrome
                            || CASE WHEN jsonb_typeof(p->'summary') = 'object' AND p->'summary'->>'approve_key' <> ''
                                    THEN ARRAY[(p->'summary'->>'approve_key') || '_done', replace(p->'summary'->>'approve_key', '.btn_', '.caption_')] ELSE '{}' END
                            || CASE WHEN jsonb_typeof(p->'summary') = 'object' AND p->'summary'->>'keep_key' <> ''
                                    THEN ARRAY[(p->'summary'->>'keep_key') || '_done'] ELSE '{}' END));
    v_owner   jsonb;
    v_member  jsonb := NULL;
    v_sender  jsonb;
BEGIN
    v_owner := agent.fn_ui_texts_for(v_req);   -- ohne chat_id = Owner

    IF core.fn_chat_id_numeric(p->>'chat_id') THEN
        v_sender := agent.fn_resolve_sender((p->>'chat_id')::bigint);
        IF COALESCE((v_sender->>'found')::boolean, false) AND v_sender->>'role' IS DISTINCT FROM 'owner' THEN
            -- Keys = die schon gesammelten des Owner-Buendels (fn_ui_texts liefert jeden angefragten Key, notfalls
            -- als Key selbst) -> das Summary wird nur einmal gescannt.
            v_member := agent.fn_ui_texts_for(jsonb_build_object(
                            'chat_id', p->>'chat_id',
                            'keys', COALESCE((SELECT jsonb_agg(k) FROM jsonb_object_keys(v_owner->'t') k), to_jsonb(v_chrome))))
                        || jsonb_build_object('name', v_sender->>'full_name');
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'owner',     v_owner,
        'member',    v_member,
        'today',     core.fn_today(),
        'languages', COALESCE((SELECT jsonb_object_agg(l.code, l.name) FROM core.ui_languages l), '{}'::jsonb));
END;
$$;
