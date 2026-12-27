-- ============================================================
-- agent.runs, agent.run_steps — Läufe des Dienstes provisioning/kern (Agenten und Zeitpläne ohne n8n)
--   Anwenden via: db_apply.ps1 -File packages\core\db\agent.runs_init.sql
--
-- agent.runs: je Lauf eine Zeile. Ein Verteiler ist die Wurzel (depth 0), sein Fach-Agent das Kind (depth 1). Wartet eine Karte,
--   steht die ganze Kette auf waiting und trägt alles, was das Weitermachen braucht (snapshot, history, notes, pending): Kein
--   Zustand liegt nur im Speicher des Dienstes, ein Neustart verliert nichts.
-- agent.run_steps: Protokoll je Lauf. Ein Schreibvorgang hat zwei Schritte: write_started in eigener Transaktion davor,
--   write_finished in derselben Transaktion wie die Änderung (core.fn_run_write_finished). Damit weiß die Datenbank immer, ob
--   gespeichert wurde. run_steps_one_write ist das Gesetz „ein Ja, ein Schreibvorgang“.
-- Lebenslauf: running -> waiting (agent.fn_run_park) -> running (agent.fn_run_claim_resume) -> done | failed | expired (agent.fn_run_finish).
-- Abholen (deliver poll): Genau einer spricht. agent.fn_run_collect vermerkt caller, agent.fn_run_take_uncollected kern.
-- turn: was die Antwort auf eine Nachricht aus dem Eingang braucht (agent.tg_updates). Es überlebt Karte und Ende des Laufs; ein beendeter
--   Lauf mit turn heißt „Antwort nicht nachgewiesen“ (agent.fn_finish_turn leert es, agent.fn_recover_updates meldet den Rest).
-- Inhalte (task, output, notes, turn, run_steps.content) leert agent.fn_run_prune nach runtime.run_content_days; Kennungen, Zahlen und
--   Zeitpunkte bleiben dauerhaft. Nur fertige Zeitplan-Läufe löscht sie dann ganz.
-- card_token ohne CHECK „wartender Schreib-Lauf hat eine Karte“: agent.fn_open_hitl_card löscht alte Karten; ein solcher CHECK hielte
--   nach langem Stillstand jede neue Karte im Haushalt auf. Ein wartender Lauf ohne Karte gilt als abgelaufen (agent.fn_run_list_due).
-- Rechte: nur die Haupt-Rolle. Die Tabellen enthalten Gespräche, deshalb kein Grant an core_ro, context_ro oder Paket-Rollen.
-- Betriebs-Zustand, nicht in der Sicherung.
-- Tests: tests/db/core/test_fn_run_*.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS agent;

CREATE TABLE IF NOT EXISTS agent.runs (
    run_id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    kind           text NOT NULL CHECK (kind IN ('agent', 'cron')),
    name           text NOT NULL CHECK (name ~ '^[a-z][a-z0-9_.]{1,79}$'),   -- Agent bzw. <pkg>.<cron>
    parent_run_id  uuid REFERENCES agent.runs (run_id) ON DELETE CASCADE,
    depth          smallint NOT NULL DEFAULT 0 CHECK (depth BETWEEN 0 AND 1),   -- Verteiler 0, Fach-Agent 1
    chat_id        text CHECK (chat_id ~ '^([0-9]{1,18}|test_[A-Za-z0-9_-]{1,60})$'),
    person_id      text,                                                -- Stand beim Start (Nachweis); wer jetzt fragt, löst agent.fn_resolve_sender auf
    deliver        text NOT NULL DEFAULT 'poll' CHECK (deliver IN ('telegram', 'poll')),
    state          text NOT NULL DEFAULT 'running' CHECK (state IN ('running', 'waiting', 'done', 'failed', 'expired')),
    task           text,                                                -- Nachricht des Nutzers, wörtlich
    output         text,
    snapshot       jsonb CHECK (snapshot IS NULL OR jsonb_typeof(snapshot) = 'object'),   -- Gesprächsanfang: die Signatur eines Denkblocks gilt nur für ihn
    history        jsonb CHECK (history IS NULL OR jsonb_typeof(history) = 'array'),
    notes          jsonb CHECK (notes IS NULL OR jsonb_typeof(notes) = 'array'),
    pending        jsonb CHECK (pending IS NULL OR jsonb_typeof(pending) = 'object'),     -- worauf der Lauf wartet: Schreib-Werkzeug oder Unter-Agent
    card_token     text REFERENCES agent.hitl_cards (token) ON DELETE SET NULL,
    error_code     text CHECK (error_code ~ '^[a-z][a-z0-9_]{1,63}$'),
    claim_id       uuid,                                                -- letzte Übernahme (agent.fn_run_claim_resume); agent.fn_run_recover erkennt daran eine verlorene
    last_seq       integer NOT NULL DEFAULT 0 CHECK (last_seq >= 0),    -- letzte vergebene run_steps.seq, unter Zeilensperre
    started_at     timestamptz NOT NULL DEFAULT now(),
    parked_at      timestamptz,
    finished_at    timestamptz,
    content_cleared_at timestamptz,
    CONSTRAINT runs_depth_parent CHECK ((depth = 0) = (parent_run_id IS NULL)),
    CONSTRAINT runs_child_polls CHECK (parent_run_id IS NULL OR deliver = 'poll'),
    CONSTRAINT runs_agent_has_chat CHECK ((kind = 'agent') = (chat_id IS NOT NULL)),
    CONSTRAINT runs_cron_never_waits CHECK (kind = 'agent' OR state <> 'waiting'),
    CONSTRAINT runs_waiting_is_complete CHECK ((state = 'waiting') = (pending IS NOT NULL)),
    CONSTRAINT runs_waiting_has_history CHECK (state <> 'waiting' OR (history IS NOT NULL AND snapshot IS NOT NULL AND parked_at IS NOT NULL)),
    CONSTRAINT runs_pending_kind CHECK (pending IS NULL OR (pending->>'kind' IN ('write', 'agent') AND coalesce(pending->>'tool_use_id', '') <> '')),
    CONSTRAINT runs_finished_state CHECK ((state IN ('done', 'failed', 'expired')) = (finished_at IS NOT NULL)),
    CONSTRAINT runs_error_state CHECK ((state = 'failed') = (error_code IS NOT NULL)),
    CONSTRAINT runs_finished_clean CHECK (finished_at IS NULL OR (snapshot IS NULL AND history IS NULL))
);
ALTER TABLE agent.runs ADD COLUMN IF NOT EXISTS claim_id uuid;
ALTER TABLE agent.runs ADD COLUMN IF NOT EXISTS collected_at timestamptz;   -- Ende ist beim Nutzer oder unterwegs dorthin
ALTER TABLE agent.runs ADD COLUMN IF NOT EXISTS collected_by text;          -- caller (hat abgeholt), kern (hat selbst gesendet), lost (n8n gab auf, der Lauf rechnete noch)
ALTER TABLE agent.runs DROP CONSTRAINT IF EXISTS runs_collected_pair;
ALTER TABLE agent.runs ADD CONSTRAINT runs_collected_pair CHECK ((collected_at IS NULL) = (collected_by IS NULL) AND (collected_by IS NULL OR collected_by IN ('caller', 'kern', 'lost')));
ALTER TABLE agent.runs ADD COLUMN IF NOT EXISTS turn jsonb;
-- Nur solche Läufe meldet agent.fn_run_recover; ein anderer mit turn bliebe nach einem Abbruch stumm.
ALTER TABLE agent.runs DROP CONSTRAINT IF EXISTS runs_turn_root;
ALTER TABLE agent.runs ADD CONSTRAINT runs_turn_root CHECK (turn IS NULL OR (depth = 0 AND deliver = 'telegram' AND jsonb_typeof(turn) = 'object'));
CREATE UNIQUE INDEX IF NOT EXISTS runs_one_run_per_card ON agent.runs (card_token) WHERE card_token IS NOT NULL;
-- Ein offener Unter-Lauf zur Zeit (passt zu disable_parallel_tool_use).
CREATE UNIQUE INDEX IF NOT EXISTS runs_one_open_child ON agent.runs (parent_run_id) WHERE state IN ('running', 'waiting');
CREATE INDEX IF NOT EXISTS runs_open_idx ON agent.runs (state) WHERE state IN ('running', 'waiting');
CREATE INDEX IF NOT EXISTS runs_started_idx ON agent.runs (started_at);
CREATE INDEX IF NOT EXISTS runs_uncollected_idx ON agent.runs (finished_at)
    WHERE deliver = 'poll' AND kind = 'agent' AND parent_run_id IS NULL AND collected_by IS DISTINCT FROM 'caller' AND collected_by IS DISTINCT FROM 'kern';

CREATE TABLE IF NOT EXISTS agent.run_steps (
    run_id        uuid NOT NULL REFERENCES agent.runs (run_id) ON DELETE CASCADE,
    seq           integer NOT NULL CHECK (seq > 0),
    kind          text NOT NULL CHECK (kind IN ('model', 'tool', 'card', 'resume', 'write_started', 'write_finished', 'error')),
    name          text CHECK (name ~ '^[A-Za-z0-9_.:-]{1,120}$'),
    ref           text CHECK (ref ~ '^[A-Za-z0-9_:-]{1,120}$'),   -- tool_use_id
    ok            boolean,
    code          text CHECK (code ~ '^[a-z][a-z0-9_]{1,63}$'),
    ms            integer CHECK (ms >= 0),
    input_tokens  integer CHECK (input_tokens >= 0),
    cache_write_tokens integer CHECK (cache_write_tokens >= 0),
    cache_read_tokens  integer CHECK (cache_read_tokens >= 0),
    output_tokens integer CHECK (output_tokens >= 0),
    content       jsonb,                                          -- Eingabe und Ergebnis; nach runtime.run_content_days geleert
    created_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (run_id, seq),
    CONSTRAINT run_steps_write_has_ref CHECK (kind NOT IN ('card', 'write_started', 'write_finished') OR (ref IS NOT NULL AND name IS NOT NULL)),
    CONSTRAINT run_steps_write_finished_ok CHECK (kind <> 'write_finished' OR ok IS NOT NULL),
    CONSTRAINT run_steps_tokens_only_model CHECK (kind = 'model' OR (input_tokens IS NULL AND cache_write_tokens IS NULL AND cache_read_tokens IS NULL AND output_tokens IS NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS run_steps_one_write ON agent.run_steps (run_id, kind, ref) WHERE kind IN ('card', 'write_started', 'write_finished');
