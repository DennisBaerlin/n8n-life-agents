-- test_schema_baseline_missing.sql — Abfrage des Baseline-Schutzes (provisioning/lib/schema_baseline_missing.sql, Aufrufer
--   schema_baseline_guard in lib/apply_schema.sh) gegen das echte Ledger der Test-DB.
--   Vertrag: eine frische Installation dieses Stands (nur Eintraege ueber der Baseline) wird nicht abgewiesen; eine alte
--   Installation mit Eintraegen unter der Baseline ohne den Baseline-Eintrag wird abgewiesen (Paket in der Liste); mit dem
--   Baseline-Eintrag (auch unpraefixt) laeuft sie durch; Pakete ausserhalb von core.package_registry zaehlen nicht.
--   Die Abfrage wird per \ir eingebunden (dieselbe Datei wie im Installer), das Ergebnis aus deren
--   Variable bl_missing gelesen; Uebergabe an den DO-Block per set_config.
-- Self-contained: BEGIN ... ROLLBACK, kein Residual-State.

BEGIN;

-- 1) Das Ledger der Test-DB selbst (aus den Inits gebaut, wie jede frische Installation) mit der echten Baseline-Liste
--    (LA_SCHEMA_BASELINE in lib/apply_schema.sh): nichts fehlt.
\set baseline 'core:V042 finance:V045 career:V008 estate:V004 paperless:V001'
\ir ../../../provisioning/lib/schema_baseline_missing.sql
SELECT set_config('test.bl_missing', :'bl_missing', TRUE);
DO $$ BEGIN
    IF current_setting('test.bl_missing') <> '' THEN
        RAISE EXCEPTION 'FAIL 1: frische Test-DB abgewiesen: [%]', current_setting('test.bl_missing');
    END IF;
END $$;

-- Kuenstliches Ledger fuer die weiteren Faelle (nur versionierte Zeilen); finance registriert (die Test-DB fuehrt kein
-- Paket-Register).
INSERT INTO core.package_registry (package) VALUES ('finance') ON CONFLICT (package) DO NOTHING;
DELETE FROM core.schema_version WHERE kind = 'versioned';
INSERT INTO core.schema_version (version, filename, kind, package)
VALUES ('core:V043', 'V043__x.sql', 'versioned', 'core');
\set baseline 'core:V042 finance:V045'

-- 2) Frische Installation dieses Stands: nur core:V043 (ueber der Baseline) -> nicht abgewiesen.
\ir ../../../provisioning/lib/schema_baseline_missing.sql
SELECT set_config('test.bl_missing', :'bl_missing', TRUE);
DO $$ BEGIN
    IF current_setting('test.bl_missing') <> '' THEN
        RAISE EXCEPTION 'FAIL 2: frisch (nur core:V043) abgewiesen: [%]', current_setting('test.bl_missing');
    END IF;
END $$;

-- 3) Alte Installation unter der Baseline (core:V041, finance:V030 unpraefixt) -> abgewiesen, beide Pakete genannt.
INSERT INTO core.schema_version (version, filename, kind, package)
VALUES ('core:V041', 'V041__x.sql', 'versioned', 'core'), ('V030', 'V030__x.sql', 'versioned', 'finance');
\ir ../../../provisioning/lib/schema_baseline_missing.sql
SELECT set_config('test.bl_missing', :'bl_missing', TRUE);
DO $$ BEGIN
    IF current_setting('test.bl_missing') <> 'core finance' THEN
        RAISE EXCEPTION 'FAIL 3: alt unter Baseline nicht abgewiesen: [%]', current_setting('test.bl_missing');
    END IF;
END $$;

-- 4) Baseline-Eintraege vorhanden (finance unpraefixt) -> laeuft durch.
INSERT INTO core.schema_version (version, filename, kind, package)
VALUES ('core:V042', 'V042__x.sql', 'versioned', 'core'), ('V045', 'V045__x.sql', 'versioned', 'finance');
\ir ../../../provisioning/lib/schema_baseline_missing.sql
SELECT set_config('test.bl_missing', :'bl_missing', TRUE);
DO $$ BEGIN
    IF current_setting('test.bl_missing') <> '' THEN
        RAISE EXCEPTION 'FAIL 4: Baseline erreicht, trotzdem abgewiesen: [%]', current_setting('test.bl_missing');
    END IF;
END $$;

-- 5) Paket nicht in core.package_registry (mit --keep-data abgebaut) -> zaehlt nicht.
\set baseline 'zz_unregistered:V005'
INSERT INTO core.schema_version (version, filename, kind, package)
VALUES ('zz_unregistered:V002', 'V002__x.sql', 'versioned', 'zz_unregistered');
\ir ../../../provisioning/lib/schema_baseline_missing.sql
SELECT set_config('test.bl_missing', :'bl_missing', TRUE);
DO $$ BEGIN
    IF current_setting('test.bl_missing') <> '' THEN
        RAISE EXCEPTION 'FAIL 5: nicht registriertes Paket abgewiesen: [%]', current_setting('test.bl_missing');
    END IF;
END $$;

DO $$ BEGIN RAISE NOTICE 'PASS: Baseline-Schutz (frisch durch, alt abgewiesen, Baseline/unpraefixt/unregistriert)'; END $$;

ROLLBACK;
