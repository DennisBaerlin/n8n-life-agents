-- ============================================================
-- agent.tg_updates — Eingang des Dienstes provisioning/kern: jede Telegram-Nachricht und jeder Knopf-Tipp, je Update eine Zeile
--   Anwenden via: db_apply.ps1 -File packages\core\db\agent.tg_updates_init.sql
--
-- Erst wenn die Zeile steht, bestätigt der Dienst das Update bei Telegram: Ein Neustart verliert keine Nachricht.
-- Lebenslauf: new -> working (agent.fn_claim_update) -> done (agent.fn_finish_update); nach einem Absturz ohne Lauf zurück auf new
--   (agent.fn_recover_updates). Nachrichten eines Chats laufen der Reihe nach, Tipps sofort.
-- Bündel: mehrere dicht aufeinander folgende Nachrichten sind eine Anfrage. Die führende Zeile (lead_id = update_id) trägt Lauf, Versuche
--   und Ergebnis. Eine zurückgestellte Zeile behält lead_id: Trägt das Bündel schon ein result, darf es nicht mehr wachsen.
-- Inhalte (payload, result) sind Gespräche und bleiben nur bis zum Abschluss; erledigte Zeilen löscht agent.fn_prune_updates.
-- Rechte: nur die Haupt-Rolle, kein Grant an core_ro, context_ro oder Paket-Rollen. Betriebs-Zustand, nicht in der Sicherung.
-- Tests: tests/db/core/test_fn_tg_updates.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS agent;

CREATE TABLE IF NOT EXISTS agent.tg_updates (
    update_id   bigint PRIMARY KEY,
    kind        text NOT NULL CHECK (kind IN ('message', 'callback')),
    burst       text NOT NULL CHECK (burst IN ('text', 'file', 'solo')),   -- solo wird nie gebündelt
    chat_id     text NOT NULL CHECK (chat_id ~ '^[0-9]{1,18}$'),
    from_id     text NOT NULL CHECK (from_id ~ '^[0-9]{1,18}$'),
    message_id  bigint,
    sent_at     timestamptz,                                               -- message.date, ganze Sekunden; nur zum Bündeln
    state       text NOT NULL DEFAULT 'new' CHECK (state IN ('new', 'working', 'done')),
    lead_id     bigint REFERENCES agent.tg_updates (update_id) ON DELETE CASCADE,
    attempts    smallint NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    run_id      uuid REFERENCES agent.runs (run_id) ON DELETE SET NULL,    -- gesetzt heißt: nie wiederholen
    code        text CHECK (code ~ '^[a-z][a-z0-9_]{1,63}$'),
    payload     jsonb CHECK (payload IS NULL OR jsonb_typeof(payload) = 'object'),
    result      jsonb CHECK (result IS NULL OR jsonb_typeof(result) = 'object'),   -- Ergebnis des einen Schritts, der beim zweiten Mal etwas anderes sagte
    received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    claimed_at  timestamptz,
    finished_at timestamptz,
    CONSTRAINT tg_updates_payload CHECK ((state = 'done') = (payload IS NULL)),
    CONSTRAINT tg_updates_result CHECK (result IS NULL OR state <> 'done'),
    CONSTRAINT tg_updates_finished CHECK ((state = 'done') = (finished_at IS NOT NULL)),
    CONSTRAINT tg_updates_lead CHECK (state = 'new' OR lead_id IS NOT NULL),
    CONSTRAINT tg_updates_callback_solo CHECK (kind = 'message' OR burst = 'solo')
);
-- Der Reihe nach ist Gesetz: je Chat höchstens ein Bündel in Arbeit.
CREATE UNIQUE INDEX IF NOT EXISTS tg_updates_one_per_chat ON agent.tg_updates (chat_id)
    WHERE state = 'working' AND kind = 'message' AND lead_id = update_id;
CREATE UNIQUE INDEX IF NOT EXISTS tg_updates_one_run ON agent.tg_updates (run_id) WHERE run_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS tg_updates_open ON agent.tg_updates (chat_id, update_id) WHERE state <> 'done';
CREATE INDEX IF NOT EXISTS tg_updates_lead_idx ON agent.tg_updates (lead_id);
