-- ============================================================
-- core.chat_lists — host-geseedete Registry der Listen im Chat (docs/package-contract.md §3.13)
--   Ein Paket meldet im Manifest-Block chat_lists je Liste die Lese-fn (handler_fn); seed_data.sh _seed_chat_lists
--   ersetzt die Zeilen des Pakets (DELETE + INSERT, Muster core.app_screens). core.fn_list_card ruft handler_fn(jsonb)
--   dynamisch auf (to_regprocedure-Guard + core.fn_package_active); agent.tool_show_list sendet das Ergebnis.
--   picture = Schluessel einer Bild-Vorlage (provides.pictures des Pakets oder von core) oder leer (Text-Liste).
--   chat_lists_button_fits: der Knopf „Als Text zeigen“ traegt list:<package>:<list_key> als callback_data, Telegram
--   erlaubt hoechstens 64 Bytes (beide Teile sind per CHECK ASCII, Zeichen = Bytes).
--   package = Purge-Schluessel (fn_pkg_purge_data) und Bindungs-Pruefung: ein Agent ruft nur Listen seines Pakets.
-- Usage:   db_apply.ps1 -File packages\core\db\core.chat_lists_init.sql
-- Tests:   tests/db/core/test_fn_list_card.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS core;

CREATE TABLE IF NOT EXISTS core.chat_lists (
    list_key   text PRIMARY KEY CHECK (list_key ~ '^[a-z][a-z0-9_]*$'),
    package    text NOT NULL CHECK (package ~ '^[a-z][a-z0-9_]*$'),
    handler_fn text NOT NULL CHECK (handler_fn ~ '^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$'),
    ord        int  NOT NULL DEFAULT 100,
    picture    text NOT NULL DEFAULT '' CHECK (picture ~ '^([a-z][a-z0-9_]*)?$'),
    updated_at timestamptz NOT NULL DEFAULT now()
);
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chat_lists_button_fits' AND conrelid = 'core.chat_lists'::regclass) THEN
        ALTER TABLE core.chat_lists ADD CONSTRAINT chat_lists_button_fits
            CHECK (octet_length('list:' || package || ':' || list_key) <= 64);
    END IF;
END $$;

-- Werkszustand (docs/package-contract.md §6)
COMMENT ON TABLE core.chat_lists IS 'lifecycle:reference - Register aus den Manifesten';
