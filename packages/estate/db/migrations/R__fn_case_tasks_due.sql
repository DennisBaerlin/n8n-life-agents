-- ============================================================
-- estate.fn_case_tasks_due(p_date) — welche Fall-Aufgaben der Fristen-Reminder nennt (READ-ONLY)
--   Die eine Adresse der Auswahl "faellig": offene Aufgabe eines offenen Falls mit Frist bis p_date + 3 Tage
--   (ueberfaellige eingeschlossen). Aufgaben ohne Frist, erledigte / nicht zutreffende und die eines abgesagten,
--   abgeschlossenen oder abgeloesten Falls fehlen.
--   Leser: estate.fn_case_tasks_claim (Zeitplan estate.remind_case_tasks), estate.fn_open_items und die Tests, die pruefen,
--   was nach einem Schreibvorgang noch erinnert wird.
--   Eingabe: p_date (Standard heute). Rueckgabe je Aufgabe: id, case_id, subject_person_id, template_key, title,
--   due_date, hardness.
--   Tests: tests/db/estate/test_fn_case_tasks_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_case_tasks_due(p_date date DEFAULT current_date)
RETURNS TABLE (id bigint, case_id bigint, subject_person_id text, template_key text, title text, due_date date, hardness text)
LANGUAGE sql
STABLE
SET search_path = pg_catalog
AS $$
    SELECT ct.id, ct.case_id, c.subject_person_id, ct.template_key, ct.title, ct.due_date, ct.hardness
      FROM estate.case_tasks ct
      JOIN estate.cases c ON c.id = ct.case_id AND c.status = 'open'
     WHERE ct.status = 'open' AND ct.due_date IS NOT NULL AND ct.due_date <= p_date + 3;
$$;
