-- ============================================================
-- core.backup_key — DB-residenter Backup-Verschluesselungs-Schluessel.
--   Zeile 'backup_encryption_key' = der aktive Wert (gpg-Passphrase der CLI, AES256);
--   'backup_encryption_key_prev_<UTC>'-Zeilen = fruehere, die nur noch entschluesseln. Eine prev-Zeile
--   entsteht einzig beim Restore mit einem mitgebrachten Schluessel vom Notfallblatt (backup_cli.sh).
-- Zweck:   Ablage des Backup-Schluessels ohne Repo-Beruehrung (diese Tabelle wird nie geseedet —
--          seed_data.sh fasst nur core.config + agent.ai_models + Contexts an) und ohne
--          Umgebungs-Variable im Dienst. Der Schluessel ist kategorisch anders als die Rollen-Passwoerter (die liegen in
--          /etc/lifeagents/<pkg>.env, frei neu-wuerfelbar): der Installer ueberschreibt ihn nie (sonst
--          waeren bereits erstellte Backups und das Notfallblatt wertlos) -> eigene, schwer-versehentlich-
--          ueberschreibbare DB-Heimat (ON CONFLICT DO NOTHING), getrennt vom Datei-Secret-Lebenszyklus.
-- ACL:     nur der Haupt-Credential-Owner (postgres/Write-Pfad) liest sie. finance_ro/context_ro/
--          core_ro bekommen explizit REVOKE — ein prompt-injizierter Agent erreicht den Schluessel
--          strukturell nicht. Der Schluessel ist strukturell nicht im Backup-Bundle (Schema `core`
--          steht in keinem manifest.json-`backup`-Block; contract_lint erzwingt das).
-- Setzen (einmalig, out-of-band — nie durch den Telegram-Chat): der Installer erzeugt den Schluessel
--   beim Provisioning (provision.sh -> bootstrap_owner.sh _ensure_backup_secret, `openssl rand`,
--   ON CONFLICT DO NOTHING). Die Offline-Kopie ist das Notfallblatt (`lifeagents backup key`) —
--   die DB-Kopie ist nur die operative; ohne Blatt kein Restore nach Totalverlust (DR-Pflicht).
-- Usage:   db_apply.ps1 -File packages\core\db\core.backup_key_init.sql
-- Tests:   tests/db/core/test_core_backup_key_acl.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS core;
-- Explizites Ziel-Schema: der gehaertete Rollen-search_path (pg_catalog, agent, core) liesse
-- CREATE EXTENSION sonst gegen pg_catalog laufen -> Kollision mit core-gen_random_uuid.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;

CREATE TABLE IF NOT EXISTS core.backup_key (
    key        text PRIMARY KEY,
    value      text NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now()
);

-- Hartes ACL: nie an die Agent-Leserollen (Tabellen-ACL ist durchsetzbar — anders als
-- Env-Vars oder GUCs, die jede Rolle via current_setting lesen koennte).
REVOKE ALL ON core.backup_key FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON core.backup_key FROM context_ro;
    END IF;
    -- core_ro: der Backup-Key steht nie auf der Erlaubnisliste (util_create_core_ro REVOKEt ebenfalls; hier Backstop).
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'core_ro') THEN
        REVOKE ALL ON core.backup_key FROM core_ro;
    END IF;
END $$;

-- Werkszustand (docs/package-contract.md §6)
COMMENT ON TABLE core.backup_key IS 'lifecycle:reference - Sicherungs-Schlüssel der Installation';
