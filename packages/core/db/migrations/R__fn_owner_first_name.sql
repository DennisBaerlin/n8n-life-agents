-- ============================================================
-- fn_owner_first_name (READ-ONLY) — Vorname des Haushalts-Owners, die eine Quelle
--   Konsumenten: core.fn_ui_texts (Platzhalter {owner}: Nutzer-Texte nennen den Owner beim Vornamen statt als
--   "Owner") und core.fn_render_welcome (Anrede). Quelle: family.metadata.facts.persons[] mit role 'owner'.
--   Rueckgabe: text, NULL wenn kein Vorname hinterlegt ist (dann nehmen die Texte ihren .fallback-Satz).
--   SECURITY INVOKER wie core.fn_ui_texts (PUBLIC-Default, kein eigener Grant): core_ro liest agent.core_contexts
--   ohnehin (util_create_core_ro.sql), die Paket-Rollen erreichen die Texte nur ueber die DEFINER-Fenster.
--   search_path gepinnt.
--   Tests: tests/db/core/test_ui_texts.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_owner_first_name()
RETURNS text
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, agent, core
AS $$
    SELECT NULLIF(btrim(pp->>'first_name'), '')
      FROM agent.core_contexts c
           CROSS JOIN LATERAL jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons', '[]'::jsonb)) pp
     WHERE c.name = 'family' AND pp->>'role' = 'owner'
     LIMIT 1;
$$;
