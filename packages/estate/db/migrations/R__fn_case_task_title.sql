-- ============================================================
-- estate.fn_case_task_title_parts(p_task_id) — Titel-Bausteine einer Fall-Aufgabe (READ-ONLY)
--   Die eine Adresse dafuer, wie eine Aufgabe heisst: Vorlagen-Aufgabe -> Katalog-Key estate.task.<template_key>.title
--   (+ Beschreibung der Sonderfall-Zeile als Zusatz); ohne Sonderfall-Zeile mehr bleibt der gespeicherte Schnappschuss.
--   Leser: der Zeitplan estate.remind_case_tasks (Dienst kern, loest den Key im Textkatalog auf) und
--   estate.fn_case_task_title (Ausgangs-Zeile des est:-Knopfs, estate.fn_open_items).
--   Rueckgabe: {title, title_key, title_suffix} | NULL (Aufgabe unbekannt).
-- estate.fn_case_task_title(p_task_id, p_lang) — derselbe Titel als Text in p_lang (Key aufgeloest, sonst Schnappschuss;
--   Zusatz mit ' — ' angehaengt). Rueckgabe: text | NULL (Aufgabe unbekannt).
--   Tests: tests/db/estate/test_fn_case_task_title.sql
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_case_task_title_parts(p_task_id bigint)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = pg_catalog
AS $$
    SELECT jsonb_build_object(
               'title', ct.title,
               'title_key', CASE WHEN ct.template_key IS NOT NULL AND (ct.subject_ref = '' OR sa.id IS NOT NULL)
                                 THEN 'estate.task.' || ct.template_key || '.title' END,
               'title_suffix', sa.description)
      FROM estate.case_tasks ct
      LEFT JOIN estate.special_assets sa ON ct.subject_ref = 'asset:' || sa.id
     WHERE ct.id = p_task_id;
$$;

CREATE OR REPLACE FUNCTION estate.fn_case_task_title(p_task_id bigint, p_lang text)
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog
AS $$
DECLARE
    v_p   jsonb := estate.fn_case_task_title_parts(p_task_id);
    v_key text  := v_p->>'title_key';
    v_txt text;
BEGIN
    IF v_p IS NULL THEN
        RETURN NULL;
    END IF;
    IF v_key IS NOT NULL THEN
        v_txt := core.fn_ui_text(v_key, p_lang);
        IF v_txt IS NOT NULL AND v_txt <> v_key THEN   -- fn_ui_text liefert den Key selbst, wenn der Katalog ihn nicht kennt
            RETURN v_txt || COALESCE(' — ' || NULLIF(v_p->>'title_suffix', ''), '');
        END IF;
    END IF;
    RETURN v_p->>'title';
END;
$$;
