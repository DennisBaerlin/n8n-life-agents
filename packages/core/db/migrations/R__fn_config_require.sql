-- ============================================================
-- fn_config_require (READ, SECURITY DEFINER — Pflicht-Getter einer Einstellung)
--   Liefert den Wert einer core.config-Zeile (package/category/key). Fehlt die Zeile oder ist value NULL:
--   RAISE 'config_missing: <pkg>/<cat>/<key>' mit SQLSTATE P0002 (no_data_found). '' ist ein Wert und kommt zurueck
--   (z. B. estate.general.bundesland, bewusst leer); ein '' in einer Zahlen-Zeile meldet erst der Cast des Aufrufers, laut.
--   Eingabe: p_package, p_category, p_key. Rueckgabe: text-Wert.
--
--   Der Standard steht genau einmal im Manifest; der Seeder legt jede Zeile vor dem ersten Lauf an. Ein Code-Standard
--   an der Lese-Stelle rechnete still weiter, wenn die Zeile fehlt -> verboten (config_fallback_lint R1).
--   Zwei Namen statt eines missing_ok-Parameters (wie current_setting): fn_config_get traegt die fail-closed-Gates
--   (NULL = aus), ein Default-Parameter machte 3-Argument-Aufrufe mehrdeutig.
--
--   Haertung: DEFINER-Checkliste (.claude/rules/sql.md); EXECUTE nur an die Paket-Rollen via core.fn_provision_package_roles.
--   Tests: tests/db/core/test_fn_config_require.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_config_require(p_package text, p_category text, p_key text)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_value text;
BEGIN
    SELECT c.value INTO v_value
    FROM core.config c
    WHERE c.package = p_package AND c.category = p_category AND c.key = p_key;
    IF v_value IS NULL THEN
        RAISE EXCEPTION 'config_missing: %/%/%', p_package, p_category, p_key
            USING ERRCODE = 'P0002',
                  HINT = 'Einstellung fehlt in core.config: lifeagents update legt alle Manifest-Zeilen an (Seed).';
    END IF;
    RETURN v_value;
END;
$$;

-- Die Paket-Rollen bekommen EXECUTE gezielt von core.fn_provision_package_roles.
REVOKE ALL ON FUNCTION core.fn_config_require(text, text, text) FROM public;
