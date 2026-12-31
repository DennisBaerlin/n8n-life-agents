-- ============================================================
-- agent.hitl_cards — die Bestaetigungskarten des Dienstes kern (provisioning/kern/src/park.ts)
--   Anwenden via: db_apply.ps1 -File packages\core\db\agent.hitl_cards_init.sql
--
-- Je Karte eine Zeile: wer tippen darf, welche Knoepfe es gibt, was getippt wurde. Der Dienst schreibt nur mit einer hier
--   vermerkten Wahl; das Wecken nach dem Tipp traegt keine Entscheidung und gibt allein nichts frei.
-- Lebenslauf: open (gesendet) -> decided (Tipp vermerkt) -> closed (Wahl gelesen, agent.fn_run_claim_resume) | expired (ohne Wahl geschlossen).
-- Bei uns anders als agent.hitl_pending: jene ist eine fail-open-Sperre je Chat mit Upsert auf (chat_id, execution_id) und
--   faellt nach der Antwort weg; Stufe 2 der Vier-Augen-Pruefung wuerde dort Stufe 1 ersetzen. Beide laufen nebeneinander.
-- Der Inhalt (Bild, Zeile, Texte, Knoepfe, Nachrichten) faellt beim Schliessen weg; es bleiben Empfaenger, Stufe, Wahl, Schluessel, Gegenstand, resume_url und Zeitpunkte.
-- Fluechtig, nicht in der Sicherung: alte Zeilen raeumt agent.fn_open_hitl_card (Frist cards.confirm_keep_days).
--   core_ro sieht die Tabelle nicht (util_create_core_ro.sql).
-- Tests: tests/db/core/test_fn_hitl_card.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS agent;

CREATE TABLE IF NOT EXISTS agent.hitl_cards (
    token          text PRIMARY KEY CHECK (token ~ '^[0-9a-f]{32}$'),   -- 128 Bit Zufall, steht in callback_data
    execution_id   text NOT NULL CHECK (execution_id <> ''),
    stage          text NOT NULL CHECK (stage IN ('owner', 'member', 'member_info', 'co', 'info', 'self')),
    approver_uid   bigint NOT NULL,                                     -- nur diese Person entscheidet
    origin_chat_id text NOT NULL CHECK (origin_chat_id ~ '^([0-9]{1,18}|test_[A-Za-z0-9_-]{1,60})$'),   -- Chat der Anfrage, nur Zuordnung
    card_chat_id   bigint NOT NULL,                                     -- Chat, in dem die Karte liegt
    choices        text[] NOT NULL,                                     -- a bestaetigen, e anpassen, d ablehnen/behalten, t als Text zeigen
    choice         text,
    status         text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'decided', 'closed', 'expired')),
    picture        jsonb CHECK (picture IS NULL OR jsonb_typeof(picture) = 'array'),   -- Bild-Kandidaten (object_picture.js); NULL = nur Text-Fassung
    caption        text,                                                -- die eine Zeile unter dem Bild
    lang           text,                                                -- Sprache des Empfaengers (Schrift und Trennung im Bild)
    card_parts     text[] NOT NULL DEFAULT '{}',                        -- Text-Fassung, alle Teile in Reihenfolge
    buttons        jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(buttons) = 'array'),   -- Knoepfe der Text-Fassung
    messages       jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(messages) = 'array'),   -- gesendete Nachrichten mit Knoepfen: {id, kind photo|text, text}
    resume_url     text,                                                -- ohne Wirkung; der Dienst traegt 'kern' ein, weil hitl_cards_resume_url einen Wert verlangt
    created_at     timestamptz NOT NULL DEFAULT now(),
    decided_at     timestamptz,
    closed_at      timestamptz,
    expires_at     timestamptz NOT NULL,
    CONSTRAINT hitl_cards_expiry_after_create CHECK (expires_at > created_at),
    CONSTRAINT hitl_cards_choices_known CHECK (cardinality(choices) > 0 AND choices <@ ARRAY['a', 'e', 'd', 't']),
    CONSTRAINT hitl_cards_choice_offered CHECK (choice IS NULL OR (choice <> 't' AND choices @> ARRAY[choice])),
    CONSTRAINT hitl_cards_choice_status CHECK ((status IN ('decided', 'closed')) = (choice IS NOT NULL)),
    -- Info-Karte entscheidet nichts; auf der Owner-Stufe eines Antrags gibt es kein Anpassen.
    CONSTRAINT hitl_cards_stage_choices CHECK (CASE stage WHEN 'info' THEN choices = ARRAY['t']
        WHEN 'co' THEN choices @> ARRAY['a', 'd'] AND NOT choices @> ARRAY['e'] ELSE choices @> ARRAY['a', 'd'] END),
    CONSTRAINT hitl_cards_resume_url CHECK ((stage = 'info') = (resume_url IS NULL))
);
-- Gleiche Karte nach Anpassen (agent.fn_claim_hitl_unchanged): Schluessel des Summary (agent.fn_hitl_adjust_keys; Karten von vor dieser Spalte
-- haben keine und treffen nie), Gegenstand (Hash) und wann das Modell statt der gleichen Karte einen zweiten Versuch bekam.
ALTER TABLE agent.hitl_cards ADD COLUMN IF NOT EXISTS summary_keys text[];
ALTER TABLE agent.hitl_cards ADD COLUMN IF NOT EXISTS summary_subject text;
ALTER TABLE agent.hitl_cards ADD COLUMN IF NOT EXISTS unchanged_at timestamptz;
CREATE UNIQUE INDEX IF NOT EXISTS hitl_cards_one_per_stage ON agent.hitl_cards (execution_id, stage);
CREATE INDEX IF NOT EXISTS hitl_cards_expires_idx ON agent.hitl_cards (expires_at);
