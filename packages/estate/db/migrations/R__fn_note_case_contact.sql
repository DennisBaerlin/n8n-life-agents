-- ============================================================
-- estate.fn_note_case_contact (WRITE, ohne Karte) -- wer nach einem offenen Fall fragt, wird sein Ansprechpartner
--   Feste Schreibstelle am Eingang des Nachlass-Beraters (promptTail in packages/estate/kern/agents/estate_advisor.ts). Setzt nur cases.contact_person_id, also
--   wer die Fristen bekommt, wenn der Inhaber ausfaellt (estate.fn_case_recipient); der zuletzt Fragende gilt.
--   Nur ein Erwachsener (owner|partner) mit dieser chat_id, nur offene Faelle anderer Personen, und nur, wenn er nicht selbst
--   betroffen ist (eigener Todesfall open|completed oder offener Vorsorgefall). Sonst kein Write.
--   Eingabe jsonb: chat_id (des laufenden Gespraechs, nie vom Modell).
--   Rueckgabe: {ok:true, changed: Zahl der geaenderten Faelle, notice: englischer Hinweis an den Berater, nur wenn die
--   Erinnerungen eines Falls dadurch neu an den Fragenden gehen, sonst ''}. Nie ein RAISE bei unbekannter oder leerer chat_id.
--   Tests: tests/db/estate/test_fn_note_case_contact.sql
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_note_case_contact(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_person TEXT;
    v_case   RECORD;
    v_before TEXT;
    v_n      INT := 0;
    v_names  TEXT[] := '{}';
BEGIN
    SELECT hp.person_id INTO v_person FROM core.fn_household_persons() hp
     WHERE hp.role IN ('owner', 'partner') AND core.fn_person_chat_id(hp.person_id)::text = p->>'chat_id'
       AND NOT EXISTS (SELECT 1 FROM estate.cases a
                        WHERE a.subject_person_id = hp.person_id
                          AND (a.status = 'open' OR (a.case_type = 'death' AND a.status = 'completed')));
    IF v_person IS NOT NULL THEN
        FOR v_case IN SELECT c.id, hp.full_name FROM estate.cases c
                        LEFT JOIN core.fn_household_persons() hp ON hp.person_id = c.subject_person_id
                       WHERE c.status = 'open' AND c.contact_person_id IS DISTINCT FROM v_person
                       ORDER BY c.id
        LOOP
            v_before := estate.fn_case_recipient(v_case.id);
            UPDATE estate.cases SET contact_person_id = v_person WHERE id = v_case.id;
            v_n := v_n + 1;
            IF v_before IS DISTINCT FROM v_person AND estate.fn_case_recipient(v_case.id) = v_person THEN
                v_names := v_names || COALESCE(v_case.full_name, 'the affected person');
            END IF;
        END LOOP;
    END IF;
    RETURN jsonb_build_object('ok', true, 'changed', v_n, 'notice', CASE WHEN cardinality(v_names) > 0 THEN
        'From now on the deadline reminders of the open event case (' || array_to_string(v_names, ', ')
        || ') are sent to the user you are talking to. Say this in one short sentence in your answer.' ELSE '' END);
END;
$$;
