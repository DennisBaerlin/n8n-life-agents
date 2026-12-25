-- ============================================================
-- finance.fn_loan_end_claim (WRITE, Latch) -- die heutigen Kredit-Ende-Nachrichten, jede genau einmal je Kredit
--   Nur an den Owner (der Knopf fuehrt zum Haushalts-Berater, den nur er fuehrt). Reihenfolge wie fn_bank_end_claim:
--   abgeschaltet (core.fn_reminder_allowed('remind_loan_end')) oder Owner ohne Telegram-Kopplung -> [] ohne Budget und
--   Merker (Einschalten oder Koppeln holt die Nachricht nach, solange die letzte Rate aussteht); je faelligem Kredit
--   (fn_loan_end_due) "schon gemeldet?" -> Budget Slot 'loan_end' normal einmal je Lauf -> Merker. Ohne Platz kein Merker.
--   Merker core.notification_state Quelle 'finance:loan_end', Key = loan_id, ohne TTL: ein spaeter verschobenes Ende
--   meldet derselbe Kredit nicht noch einmal. Merker aelter als 400 Tage werden geloescht.
--   Owner-Suche ueber core.fn_household_persons() (agent.fn_owner_person_id waere unter finance_rw nicht lesbar).
--   plpgsql: fn_loan_end_due sortiert als R__ alphabetisch spaeter.
--   Eingabe: p_on (Stichtag, default heute).
--   Rueckgabe: jsonb-Array nach letzter Rate, loan_id: [{loan_id, chat_id (Owner), runoff: fn_loan_runoff-Buendel}].
--   Tests: tests/db/finance/test_fn_loan_end_claim.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_end_claim(p_on date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    c_src  CONSTANT text := 'finance:loan_end';
    v_chat bigint;
    v_room boolean;
    v_out  jsonb := '[]'::jsonb;
    v_item record;
BEGIN
    PERFORM core.fn_notify_forget_before(c_src, (p_on - 400)::timestamptz);
    v_chat := finance.fn_owner_reminder_chat('remind_loan_end');
    IF v_chat IS NULL THEN RETURN v_out; END IF;
    FOR v_item IN
        SELECT d.id, d.r FROM (SELECT l.id, finance.fn_loan_end_due(l.id, p_on) AS r
                                 FROM finance.loans l WHERE l.status = 'active') d
         WHERE d.r IS NOT NULL
         ORDER BY (d.r->>'last_due')::date, d.id
    LOOP
        CONTINUE WHEN core.fn_notify_told(c_src, v_item.id::text);
        IF v_room IS NULL THEN
            v_room := core.fn_proactive_claim(NULL, 'loan_end', 'normal');
        END IF;
        EXIT WHEN NOT v_room;
        IF core.fn_should_notify(c_src, v_item.id::text, NULL) THEN
            v_out := v_out || jsonb_build_object('loan_id', v_item.id, 'chat_id', v_chat, 'runoff', v_item.r);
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
