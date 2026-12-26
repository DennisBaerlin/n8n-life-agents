-- ============================================================
-- estate.fn_case_recipient (READ) -- wer die Fristen-Erinnerungen eines Falls bekommt
--   Genau ein Erwachsener, nie ein Kind, nie mehrere zugleich:
--     1. der Inhaber  2. der Ansprechpartner des Falls (cases.contact_person_id)  3. der naechste Erwachsene (Partner).
--   Auf jeder Stufe faellt weg, wer selbst betroffen ist: eigener Todesfall (open|completed) oder offener Vorsorgefall. Ein
--   zweiter Fall geht deshalb nie an das Handy eines Verstorbenen. Stufe 2 und 3 nur mit Telegram-Kopplung.
--   Eingabe: p_case_id. Rueckgabe: person_id oder NULL (niemand uebrig -> der Aufrufer nimmt den Chat des Inhabers).
--   Laeuft unter estate_rw (core.fn_household_persons, core.fn_person_chat_id = DEFINER-Fenster).
--   Tests: tests/db/estate/test_fn_case_tasks_claim.sql
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_case_recipient(p_case_id bigint)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT hp.person_id
      FROM estate.cases c
     CROSS JOIN core.fn_household_persons() hp
     WHERE c.id = p_case_id
       AND hp.role IN ('owner', 'partner')
       AND (hp.role = 'owner' OR core.fn_person_chat_id(hp.person_id) IS NOT NULL)
       AND NOT EXISTS (SELECT 1 FROM estate.cases a
                        WHERE a.subject_person_id = hp.person_id
                          AND (a.status = 'open' OR (a.case_type = 'death' AND a.status = 'completed')))
     ORDER BY (hp.role = 'owner') DESC, (hp.person_id IS NOT DISTINCT FROM c.contact_person_id) DESC, hp.person_id
     LIMIT 1;
$$;
