-- ============================================================
-- agent.fn_open_hitl_card(p) — Karte des HITL-Gates anlegen (vor dem Senden)
--   Legt die Zeile in agent.hitl_cards an und vergibt das Token fuer callback_data hitl:<token>:<wahl>. Raeumt vorher Zeilen weg,
--   deren Ablauf laenger als cards.confirm_keep_days her ist. Ohne Zeile sendet das Gate nicht (kein onError am Knoten).
--   Eingabe p: {execution_id, stage (owner|member|member_info|co|info|self), approver_uid, origin_chat_id, card_chat_id, choices (a|e|d|t),
--     ttl_minutes (= Wartegrenze des Wait-Knotens), resume_url (ausser info), card_parts?, buttons?, caption?, lang?, picture? (Kandidaten, ohne = Text-Fassung),
--     summary? (nur fuer Schluessel (agent.fn_hitl_adjust_keys) und Gegenstand; wird nicht gespeichert)}.
--   Rueckgabe {ok:true, token, expires_at}. Fehlende Pflichtfelder = Bau-Fehler des Aufrufers -> RAISE, verbotene Formen
--   weisen die CHECKs der Tabelle ab.
--   Seiteneffekt: INSERT und DELETE agent.hitl_cards. SECURITY DEFINER.
--   Tests: tests/db/core/test_fn_hitl_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_open_hitl_card(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_exec  text := NULLIF(trim(p->>'execution_id'), '');
    v_uid   bigint := NULLIF(p->>'approver_uid', '')::bigint;
    v_card  bigint := NULLIF(p->>'card_chat_id', '')::bigint;
    v_ttl   int := NULLIF(p->>'ttl_minutes', '')::int;
    v_token text;
    v_exp   timestamptz;
    -- Worum es geht, ohne Betraege: Titel samt Konto, erste Zeile (meist der Name), alle Textzeilen. Im Zweifel ungleich: Dann erscheint
    -- in agent.fn_claim_hitl_unchanged ein Hinweis zu viel statt einer stillen Karte.
    v_subj  text := md5(jsonb_build_array(p #> '{summary,title}', p #> '{summary,title_params}', p #> '{summary,lines,0}',
                        jsonb_path_query_array(p->'summary', '$.lines[*] ? (@.kind == "text")'))::text);
BEGIN
    IF v_exec IS NULL OR v_uid IS NULL OR v_card IS NULL OR v_ttl IS NULL OR v_ttl <= 0 THEN
        RAISE EXCEPTION 'fn_open_hitl_card: execution_id, approver_uid, card_chat_id and a positive ttl_minutes are required';
    END IF;
    DELETE FROM agent.hitl_cards
     WHERE expires_at < now() - make_interval(days => core.fn_config_require('core', 'cards', 'confirm_keep_days')::int);

    -- 128 Bit aus zwei Zufalls-UUIDs (je 122 Bit); gen_random_bytes braeuchte die Erweiterung pgcrypto.
    v_token := substr(encode(sha256(convert_to(gen_random_uuid()::text || gen_random_uuid()::text, 'UTF8')), 'hex'), 1, 32);
    INSERT INTO agent.hitl_cards (token, execution_id, stage, approver_uid, origin_chat_id, card_chat_id, choices, card_parts, buttons,
                                  caption, lang, picture, resume_url, summary_keys, summary_subject, expires_at)
    VALUES (v_token, v_exec, p->>'stage', v_uid, p->>'origin_chat_id', v_card,
            ARRAY(SELECT jsonb_array_elements_text(p->'choices')),
            ARRAY(SELECT jsonb_array_elements_text(COALESCE(p->'card_parts', '[]'::jsonb))),
            COALESCE(p->'buttons', '[]'::jsonb), p->>'caption', p->>'lang', NULLIF(p->'picture', 'null'::jsonb), NULLIF(p->>'resume_url', ''),
            agent.fn_hitl_adjust_keys(p->'summary'), v_subj, now() + make_interval(mins => v_ttl))
    RETURNING expires_at INTO v_exp;
    RETURN jsonb_build_object('ok', true, 'token', v_token, 'expires_at', v_exp);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_open_hitl_card(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_open_hitl_card(JSONB) FROM context_ro;
    END IF;
END $$;
