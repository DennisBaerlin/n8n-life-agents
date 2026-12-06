-- ============================================================
-- fn_ui_texts (READ-ONLY) — Text-Buendel fuer Workflows
--   Eingabe: p_lang text, p_keys text[].
--   Key -> Text fuer eine Liste von Keys in einer Sprache, Fallback-Kette wie core.fn_ui_text (lang -> 'en' -> Key
--   selbst), ohne Platzhalter-Ersetzung (die macht der Workflow-Renderer mit den Laufzeitwerten) — mit einer
--   Ausnahme: {owner} loest diese fn selbst auf (der einzige Ort, ueber den alle Leser laufen). Steht der Vorname des
--   Owners fest (core.fn_owner_first_name), wird er eingesetzt; sonst nimmt der Key seinen Schwester-Text
--   '<key>.fallback' (gleiche Sprach-Kette, ohne {owner}; locale_lint erzwingt ihn je {owner}-Key). Zweite Ausnahme:
--   {docs_url} = die Basis-Adresse der Doku-Seiten aus core.config general.docs_base_url (eine Adresse; fehlt die Zeile,
--   meldet fn_config_require laut, der Seeder legt sie immer an). Ein Aufruf je
--   Empfaenger statt eines DB-Knotens je Text. Laeuft unter core_ro (HITL-Gate) -> Perspektiv-Test in
--   tests/db/cross/test_role_permissions.sql.
--   Rueckgabe: jsonb-Objekt {key: text} (leere Liste -> {})
--   Tests: tests/db/core/test_ui_texts.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_ui_texts(p_lang text, p_keys text[])
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH cfg AS (SELECT core.fn_config_require('core', 'general', 'docs_base_url') AS docs_url)
    SELECT COALESCE(jsonb_object_agg(r.key,
               CASE WHEN strpos(r.text, '{docs_url}') > 0
                    THEN replace(r.text, '{docs_url}', cfg.docs_url)
               WHEN strpos(r.text, '{owner}') = 0 THEN r.text
                    WHEN (SELECT core.fn_owner_first_name()) IS NOT NULL
                        THEN replace(r.text, '{owner}', (SELECT core.fn_owner_first_name()))
                    ELSE COALESCE(
                        (SELECT f.text FROM core.ui_texts f
                          WHERE f.key = r.key || '.fallback' AND f.lang IN (p_lang, 'en')
                          ORDER BY (f.lang = p_lang) DESC LIMIT 1),
                        r.text) END), '{}'::jsonb)
      FROM (SELECT k.key,
                   COALESCE((SELECT t.text FROM core.ui_texts t
                              WHERE t.key = k.key AND t.lang IN (p_lang, 'en')
                              ORDER BY (t.lang = p_lang) DESC LIMIT 1),
                            k.key) AS text
              FROM (SELECT DISTINCT unnest(p_keys) AS key) k
             WHERE k.key IS NOT NULL) r, cfg;
$$;
