-- ============================================================
-- core.fn_owner_ui_text (READ-ONLY, publiziertes SECURITY-DEFINER-Fenster) — ein fester Text, fertig in Owner-Sprache
--   Fuer DB-seitig gespeicherte Namen, die ein Paket unter seiner engen Rolle anlegt (z. B. die Gebuehren-Zeile in
--   finance.fn_create_account): die Rolle erreicht weder core.ui_texts noch agent.fn_person_lang. Duenner Wrapper auf
--   core.fn_ui_text(p_key, Owner-Sprache, p_params) (eine Regel fuer Fallback und Platzhalter, nicht dupliziert).
--   Bruecke, klein gehalten: liefert nur den Text, nie Sprache, Person oder chat_id. Gehaertet wie core.fn_ui_texts_for
--   (search_path gepinnt, pg_temp zuletzt; kein dynamisches SQL), PUBLIC entzogen; EXECUTE an jede Paket-Rolle
--   generisch in core.fn_provision_package_roles.
--   Eingabe: p_key text, p_params jsonb (Default {}). Rueckgabe: text (unbekannter Key -> der Key selbst)
--   Tests: tests/db/core/test_fn_owner_ui_text.sql; Paket-Rollen-Perspektive tests/db/cross/test_role_permissions.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_owner_ui_text(p_key text, p_params jsonb DEFAULT '{}'::jsonb)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN core.fn_ui_text(p_key, agent.fn_person_lang(NULL)->>'lang', p_params);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_owner_ui_text(text, jsonb) FROM public;
