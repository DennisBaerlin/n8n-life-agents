-- ============================================================
-- estate.fn_case_tasks_claim (WRITE, Latch) -- die faelligen Fall-Aufgaben beanspruchen, je Empfaenger eine Nachricht
--   Auswahl "faellig": estate.fn_case_tasks_due. Empfaenger je Fall: estate.fn_case_recipient. Ohne Empfaenger oder ohne
--   Telegram-Kopplung ist chat_id leer: der Cron sendet dann an den Chat des Inhabers, die Frist geht nie still verloren.
--   Merker core.notification_state Quelle 'estate', Key 'case_task:<id>': hier nur fuer p_hold beansprucht. Nach dem Senden
--   schreibt core.fn_notify_commit ihn mit der Ruhezeit fest, nach einem Fehler gibt core.fn_notify_resolve ihn frei; stirbt der
--   Lauf dazwischen, laeuft p_hold aus. So kommt eine nicht verschickte Frist beim naechsten Lauf.
--   Eingabe: p_hold (Dauer der Reservierung), p_date (Stichtag, Standard heute).
--   Rueckgabe: jsonb-Array [{chat_id ('' = Chat des Inhabers), ids[], tasks[{id, title, title_key, title_suffix, subject, due_date,
--   overdue, hardness}]}]; Aufgaben dringendste zuerst (critical, dann Frist). Nichts faellig -> [].
--   plpgsql statt sql: fn_case_tasks_due wird alphabetisch erst nach dieser Datei angelegt.
--   Leser: agent.estate.cron_remind_case_tasks (Knoten "Claim due tasks").
--   Tests: tests/db/estate/test_fn_case_tasks_claim.sql
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_case_tasks_claim(p_hold interval, p_date date DEFAULT current_date)
RETURNS jsonb LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    RETURN (WITH due AS MATERIALIZED (
        SELECT d.*, COALESCE(core.fn_person_chat_id(estate.fn_case_recipient(d.case_id))::text, '') AS chat_id
          FROM estate.fn_case_tasks_due(p_date) d
    ),
    claimed AS MATERIALIZED (
        SELECT d.*, core.fn_should_notify('estate', 'case_task:' || d.id, p_hold) AS notify FROM due d
    ),
    msg AS (
        SELECT l.chat_id,
               jsonb_agg(l.id ORDER BY (l.hardness = 'critical') DESC, l.due_date, l.id) AS ids,
               jsonb_agg(jsonb_build_object(
                   'id', l.id, 'title', l.title, 'title_key', tp->>'title_key', 'title_suffix', tp->>'title_suffix',
                   'subject', hp.full_name, 'due_date', l.due_date, 'overdue', l.due_date < p_date, 'hardness', l.hardness)
                   ORDER BY (l.hardness = 'critical') DESC, l.due_date, l.id) AS tasks
          FROM claimed l
          -- Titel-Bausteine aus der einen Adresse (der est:-Knopf nennt denselben Titel)
          LEFT JOIN LATERAL estate.fn_case_task_title_parts(l.id) tp ON true
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = l.subject_person_id
         WHERE l.notify
         GROUP BY l.chat_id
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object('chat_id', m.chat_id, 'ids', m.ids, 'tasks', m.tasks) ORDER BY m.chat_id), '[]'::jsonb)
      FROM msg m);
END;
$$;
