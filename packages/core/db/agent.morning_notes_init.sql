-- ============================================================
-- agent.morning_notes — Ereignisse, die bis zur naechsten Morgen-Nachricht warten
-- Zweck:   Was nicht eilt und sonst nur im Lauf existiert (Stoerung im Hintergrund, Aenderung durch ein Mitglied, geteilter Plan), bleibt
--          hier, bis core.fn_morning_claim es einsammelt. Eine Lage, die sich jederzeit neu ablesen laesst (Zinsen, Kurse, Auszuege),
--          gehoert nicht hierher, sonst bliebe Erledigtes stehen.
-- DB-Gesetze:
--   - FK person_id -> agent.persons ON DELETE CASCADE: eine entfernte Person nimmt ihre Notizen mit
--     (gesetzt in agent.persons_init.sql, das nach diesem Init laeuft).
--   - Ob eine Zeile gesendet ist, steht nur im Merker core.notification_state ('morning_note', id).
-- Fluechtig: nicht im Backup; geleert von core.fn_reset_user_data, Gesendetes nach 30 Tagen von core.fn_morning_notes_due.
-- Kein Grant an core_ro (kann Persoenliches einer anderen Person enthalten).
-- Tests:   tests/db/core/test_fn_morning_note.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS agent;

CREATE TABLE IF NOT EXISTS agent.morning_notes (
    id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    person_id  text NOT NULL,
    grp        text NOT NULL CHECK (grp ~ '^[a-z][a-z0-9_]{0,30}$'),   -- eine Zeile der Morgen-Nachricht je Gruppe
    key        text NOT NULL CHECK (key <> ''),                       -- dasselbe Ereignis zaehlt hoch
    quiet      boolean NOT NULL DEFAULT FALSE,                        -- nach dem Senden Ruhe (general.morning_note_quiet_days)
    cnt        int NOT NULL DEFAULT 1 CHECK (cnt >= 1),
    emoji      text NOT NULL,
    name       jsonb NOT NULL,
    text       jsonb NOT NULL,
    button     jsonb NOT NULL,
    head       jsonb,
    details    jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(details) = 'array'),
    foot       jsonb,
    buttons    jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(buttons) = 'array'),
    plan_id    bigint,                                                -- nur solange diese Plan-Version gilt
    reminder   text,                                                  -- Schalter, der sie abstellt (core.fn_reminder_allowed)
    created_at timestamptz NOT NULL DEFAULT now(),
    last_at    timestamptz NOT NULL DEFAULT now(),
    batch_day  date                                                   -- Tag der Morgen-Nachricht, in der sie steht
);
CREATE INDEX IF NOT EXISTS morning_notes_person_idx ON agent.morning_notes (person_id, grp, batch_day);
