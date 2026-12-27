-- ============================================================
-- core.fn_person_ui_text (READ-ONLY, publiziertes SECURITY-DEFINER-Fenster) — feste Saetze, fertig in der Sprache des Empfaengers
--   Fuer fertige Antworten, die ein Paket unter seiner engen Rolle sendet (z. B. nach dem Buchen eines Kontoauszugs): die Rolle
--   erreicht weder core.ui_texts noch die Person. Sprache = agent.fn_ui_texts_for (Person hinter chat_id -> Owner -> en), Text =
--   core.fn_ui_text je Eintrag, mit Leerzeichen verbunden. Bruecke, klein gehalten: liefert nur den Text, nie Person oder chat_id.
--   Gehaertet wie core.fn_owner_ui_text; EXECUTE nur an die _rw-Rollen (core.fn_provision_package_roles).
--   Eingabe: p_chat_id text, p_parts jsonb [{key, params}]. Rueckgabe: text (kein Array oder leer -> NULL)
--   Tests: tests/db/core/test_fn_person_ui_text.sql; Paket-Rollen-Perspektive tests/db/cross/test_role_permissions.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_person_ui_text(p_chat_id text, p_parts jsonb)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_lang text;
BEGIN
    IF jsonb_typeof(p_parts) IS DISTINCT FROM 'array' THEN RETURN NULL; END IF;
    v_lang := agent.fn_ui_texts_for(jsonb_build_object('chat_id', p_chat_id))->>'lang';
    RETURN (SELECT string_agg(core.fn_ui_text(e->>'key', v_lang, COALESCE(e->'params', '{}'::jsonb)), ' ' ORDER BY n)
              FROM jsonb_array_elements(p_parts) WITH ORDINALITY x(e, n));
END;
$$;

REVOKE ALL ON FUNCTION core.fn_person_ui_text(text, jsonb) FROM public;
