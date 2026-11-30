-- schema_baseline_missing.sql -- Abfrage von schema_baseline_missing (lib/apply_schema.sh): installierte Pakete mit einem
-- Ledger-Eintrag UNTER ihrer Baseline, aber ohne den Baseline-Eintrag selbst (Leerzeichen-Liste, leer = alles gut, '?' =
-- Stand nicht bestimmbar). psql-Variable baseline = LA_SCHEMA_BASELINE ('core:V042 finance:V045 ...').
-- Reines SQL ohne Funktion: eine alte DB kennt keine Funktion dieses Stands. Ohne core.schema_version ist die DB frisch
-- (leer); ein Ledger ohne core.package_registry ist kein bekannter Stand ('?', der Aufrufer bricht ab statt durchzuwinken).
-- Nur Pakete aus core.package_registry (Core immer). Unpraefixte Alt-Schluessel ('V042' mit package='core') zaehlen mit.
-- Ergebnis per \gset in bl_missing und als Zeile 'baseline-missing: <liste>' per \echo: der Test liest die Variable
-- (psql merkt sich die letzte Abfrage nur innerhalb der eingebundenen Datei), der Installer die Zeile. Der Aufrufer setzt ON_ERROR_STOP: ein
-- Abfragefehler endet mit Exit != 0, nie mit einem leeren Ergebnis.
-- Test: tests/db/core/test_schema_baseline_missing.sql (bindet diese Datei per \ir ein).
\set bl_missing ''
SELECT to_regclass('core.schema_version') IS NOT NULL AS bl_ledger,
       to_regclass('core.package_registry') IS NOT NULL AS bl_registry
\gset
\if :bl_ledger
\if :bl_registry
SELECT COALESCE(string_agg(b.pkg, ' ' ORDER BY b.pkg), '') AS missing
  FROM (SELECT split_part(e, ':', 1) AS pkg, split_part(e, ':', 2) AS ver
          FROM regexp_split_to_table(:'baseline', '\s+') AS e
         WHERE e <> '') AS b
 WHERE (b.pkg = 'core' OR EXISTS (SELECT 1 FROM core.package_registry AS r WHERE r.package = b.pkg))
   AND EXISTS (SELECT 1 FROM core.schema_version AS s
                WHERE s.kind = 'versioned' AND s.package = b.pkg
                  AND substring(s.version FROM 'V([0-9]+)$')::int < substring(b.ver FROM '[0-9]+')::int)
   AND NOT EXISTS (SELECT 1 FROM core.schema_version AS s
                    WHERE s.kind = 'versioned' AND s.package = b.pkg
                      AND s.version IN (b.pkg || ':' || b.ver, b.ver))
\gset bl_
\else
\set bl_missing '?'
\endif
\endif
\echo 'baseline-missing:' :bl_missing
