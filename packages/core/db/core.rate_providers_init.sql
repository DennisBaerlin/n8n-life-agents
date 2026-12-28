-- ============================================================
-- core.rate_providers — host-geseedete Registry der Wechselkurs-Anbieter (docs/package-contract.md §3.14)
--   Ein Paket mit Kursen meldet im Manifest-Block rate_providers seine Lese-fn (rate_fn, Signatur
--   (text, text, date) -> TABLE(rate numeric, as_of date), Einheiten quote je 1 base; Vorbild finance.fn_fx_rate);
--   seed_chat_registries.sh _seed_rate_providers ersetzt die Zeile des Pakets (DELETE + INSERT, Muster core.chat_lists).
--   core.fn_currency_rate ruft rate_fn dynamisch auf (to_regprocedure-Guard + core.fn_package_active), damit Core
--   kein Paket beim Namen kennt; ohne Anbieter oder ohne Kurs liefert es NULL und der Aufrufer bleibt bei seiner Waehrung.
--   package = Purge-Schluessel (fn_pkg_purge_data); rate_fn liegt im Schema des eigenen Pakets (CHECK + Seeder).
-- Usage:   db_apply.ps1 -File packages\core\db\core.rate_providers_init.sql
-- Tests:   tests/db/core/test_fn_currency_rate.sql
-- ============================================================

CREATE SCHEMA IF NOT EXISTS core;

CREATE TABLE IF NOT EXISTS core.rate_providers (
    package    text PRIMARY KEY CHECK (package ~ '^[a-z][a-z0-9_]*$'),
    rate_fn    text NOT NULL CHECK (rate_fn ~ '^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$'
                                    AND split_part(rate_fn, '.', 1) = package),
    updated_at timestamptz NOT NULL DEFAULT now()
);

-- Werkszustand (docs/package-contract.md §6)
COMMENT ON TABLE core.rate_providers IS 'lifecycle:reference - Register aus den Manifesten';
