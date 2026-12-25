-- ============================================================
-- estate.fn_sync_open_cases (internal, WRITE) -- Checkliste offener Faelle nach einem Register-Eintrag nachziehen
--   Die Merkmale eines Falls kommen live aus dem Register (fn_case_register_flags) und aus den Sonderfaellen (fan_out). Ein
--   Eintrag nach dem Anlegen des Falls (Waffe, Vermieter, Testament, Arbeitgeber) braucht deshalb denselben Abgleich wie
--   fn_set_case, sonst fehlen Aufgabe und Frist.
--   Eingabe: p_person = Besitzer des Eintrags. NULL/'' = Haushalts-Eintrag: er zaehlt fuer jedes Mitglied -> alle offenen Faelle.
--   Rueckgabe: void. Kein offener Fall -> no-op. Regeln des Abgleichs (Nutzer-Status bleibt): estate.fn_instantiate_case_tasks.
--   Aufrufer: fn_create/delete_special_asset, fn_create/set/delete_contact, fn_record_directive, fn_set_person_record.
--   Tests: tests/db/estate/test_fn_sync_open_cases.sql
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_sync_open_cases(p_person text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_case BIGINT;
BEGIN
    FOR v_case IN SELECT c.id FROM estate.cases c
                   WHERE c.status = 'open' AND (NULLIF(trim(p_person), '') IS NULL OR c.subject_person_id = trim(p_person))
                   ORDER BY c.id
    LOOP
        PERFORM estate.fn_instantiate_case_tasks(v_case);
    END LOOP;
END;
$$;
