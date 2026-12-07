-- tests/db/core/test_core_backup_key_acl.sql
-- core.backup_key haelt nur den nie rotierten Backup-Schluessel (die Rollen-Passwoerter liegen in
-- /etc/lifeagents/<pkg>.env). Backup laeuft via pg_dump/gpg in der CLI; die gpg-Passphrase liest der
-- CLI-Superuser aus core.backup_key.
-- Invariante: die Agent-Leserollen duerfen den Schluessel nie lesen, ein prompt-injizierter Agent kann
-- core.backup_key strukturell nicht erreichen. Faengt insb. die Drift-Klasse "ein Rollen-Re-Apply
-- re-grantet core.backup_key".
BEGIN;

DO $$
DECLARE v_role TEXT;
BEGIN
  FOREACH v_role IN ARRAY ARRAY['finance_ro', 'context_ro', 'core_ro', 'career_ro', 'estate_ro', 'paperless_ro'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_role) THEN
      RAISE EXCEPTION 'FAIL acl [Rolle % fehlt in der Test-DB: die Pruefung liefe leer]', v_role;
    END IF;
    IF has_table_privilege(v_role, 'core.backup_key', 'SELECT') THEN
      RAISE EXCEPTION 'FAIL acl [% kann core.backup_key lesen — Backup-Key-Leak-Pfad! util_create_core_ro/REVOKE pruefen]', v_role;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS core_backup_key_acl [Leserollen ohne core.backup_key-Zugriff]';
END $$;

ROLLBACK;
