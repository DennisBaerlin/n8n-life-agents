-- ============================================================
-- finance.fn_loan_end_morning (WRITE, Merker) -- Kredite, die bald auslaufen und heute in die Morgen-Nachricht gehoeren
--   Nur an den Owner (der Knopf fuehrt zum Haushalts-Berater, den nur er fuehrt), Schalter remind_loan_end. Abgeschaltet: kein Merker,
--   Einschalten holt die Nachricht nach, solange die letzte Rate aussteht (fn_loan_end_due).
--   Merker 'finance:loan_end', Key = loan_id, reserviert mit core.fn_morning_reserve: genau einmal je Kredit; ein spaeter verschobenes
--   Ende meldet derselbe Kredit nicht noch einmal. Merker aelter als 400 Tage werden geloescht.
--   plpgsql: fn_loan_end_due sortiert als R__ alphabetisch spaeter.
--   p: {role}; p_on (Stichtag, default heute). Rueckgabe nach letzter Rate, loan_id: [{key 'loan_end:<loan_id>', latches}].
--   Tests: tests/db/finance/test_fn_loan_end_morning.sql, tests/db/finance/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_end_morning(p jsonb, p_on date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    c_src CONSTANT text := 'finance:loan_end';
    v_id  int;
    v_out jsonb := '[]'::jsonb;
BEGIN
    IF p->>'role' IS DISTINCT FROM 'owner' OR NOT core.fn_reminder_allowed('remind_loan_end', NULL) THEN RETURN v_out; END IF;
    PERFORM core.fn_notify_forget_before(c_src, (p_on - 400)::timestamptz);
    FOR v_id IN
        SELECT d.id FROM (SELECT l.id, finance.fn_loan_end_due(l.id, p_on) AS r
                            FROM finance.loans l WHERE l.status = 'active') d
         WHERE d.r IS NOT NULL
         ORDER BY (d.r->>'last_due')::date, d.id
    LOOP
        IF core.fn_morning_reserve(c_src, v_id::text) THEN
            v_out := v_out || jsonb_build_object('key', 'loan_end:' || v_id,
                                                 'latches', jsonb_build_array(jsonb_build_object('source', c_src, 'key', v_id::text)));
        END IF;
    END LOOP;
    RETURN v_out;
END $$;

-- fn_owner_reminder_chat (READ HELPER, STABLE): Chat des Owners fuer eine Haushalts-Erinnerung, NULL ohne Chat oder wenn sie abgeschaltet ist.
--   Eingabe: p_toggle (Schalter in cron_enable, z. B. remind_loan_end). RUECKGABE: bigint.
CREATE OR REPLACE FUNCTION finance.fn_owner_reminder_chat(p_toggle text)
RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN core.fn_reminder_allowed(p_toggle, NULL) THEN core.fn_person_chat_id(
        (SELECT hp.person_id FROM core.fn_household_persons() hp WHERE hp.role = 'owner' ORDER BY hp.person_id LIMIT 1)) END;
$$;
