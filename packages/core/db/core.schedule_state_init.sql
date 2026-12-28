-- ============================================================
-- core.schedule_state — letzter beanspruchter Termin je Zeitplan des Dienstes provisioning/kern
--   Anwenden via: db_apply.ps1 -File packages\core\db\core.schedule_state_init.sql
--
-- Je Zeitplan (<pkg>.<cron>) eine Zeile. core.fn_schedule_claim setzt last_due_at auf den fälligen Termin und vergibt ihn damit
--   höchstens einmal, auch bei zwei Diensten oder nach einem Neustart. last_due_at geht nie zurück (Trigger unten), sonst liefe ein
--   schon vergebener Termin noch einmal. Ein neuer Zeitplan beginnt jetzt und holt nichts nach (core.fn_schedule_sync).
-- Betriebs-Zustand ohne Nutzer-Inhalt, nicht in der Sicherung. Rechte: nur die Haupt-Rolle.
-- Trigger-Funktion hier statt als R__: Inits laufen vor den R__-Dateien, auf einer frischen Datenbank gäbe es sie noch nicht.
-- Tests: tests/db/core/test_fn_schedule_state.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS core;

CREATE TABLE IF NOT EXISTS core.schedule_state (
    key          text PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$'),   -- <pkg>.<cron>
    last_due_at  timestamptz NOT NULL,
    claimed_at   timestamptz,
    finished_at  timestamptz,
    ok           boolean,
    error_code   text CHECK (error_code ~ '^[a-z][a-z0-9_]{1,63}$'),
    first_seen_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT schedule_state_finish_after_claim CHECK (finished_at IS NULL OR (claimed_at IS NOT NULL AND finished_at >= claimed_at)),
    CONSTRAINT schedule_state_result CHECK ((finished_at IS NULL) = (ok IS NULL)),
    CONSTRAINT schedule_state_error CHECK (error_code IS NULL OR ok = FALSE)
);

-- INVOKER: liest nur OLD und NEW.
CREATE OR REPLACE FUNCTION core.fn_schedule_state_forward()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.last_due_at < OLD.last_due_at THEN
        RAISE EXCEPTION 'schedule_state: last_due_at of % must not go back', OLD.key
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_schedule_state_forward() FROM public;

DROP TRIGGER IF EXISTS trg_schedule_state_forward ON core.schedule_state;
CREATE TRIGGER trg_schedule_state_forward
    BEFORE UPDATE ON core.schedule_state
    FOR EACH ROW EXECUTE FUNCTION core.fn_schedule_state_forward();

-- Werkszustand (docs/package-contract.md §6)
COMMENT ON TABLE core.schedule_state IS 'lifecycle:own-rule - der Dienst meldet seine Zeitpläne nur beim Start an';
