#Requires -Version 7.6
# schema_upgrade_test.ps1 -- ein hochgezogenes Schema ist dasselbe wie ein frisch angelegtes.
# Ein Init-Block wirkt nur auf frischen DBs (CREATE TABLE IF NOT EXISTS aendert eine Bestands-Tabelle nicht); fehlt die
# passende V__-Migration, hat jede Bestands-Installation nach dem Update ein anderes Schema als eine Neuinstallation, und
# db_test (baut immer frisch) sieht das nie.
#
# Ablauf, alles in einem Wegwerf-Postgres-Container ohne Host-Port (nur docker exec, keine Port-Reservierung noetig):
#   old    = Baum des letzten stabilen Tags (ohne -rc), angewandt mit dessen eigenem provisioning/lib/apply_schema.sh; liegt er
#            unter dem Datenbank-Grundstand, der Baum von LA_SCHEMA_BASELINE_RELEASE (erst ab dort ist das Update offen)
#   below  = nur dann: der stabile Tag selbst; der Baseline-Schutz (schema_baseline_missing.sql) muss ihn abweisen, old nicht
#   up     = Kopie von old (CREATE DATABASE ... TEMPLATE), darauf der heutige Arbeitsbaum = der Update-Weg
#   fresh  = leere DB, heutiger Arbeitsbaum = der Neuinstallations-Weg
#   omit   = wie up, aber ohne die Selbstprobe-Migration: die neueste V__ seit dem Tag, die eine benannte CHECK anlegt
#            (ADD CONSTRAINT <name> CHECK). Der Vergleich muss eine ihrer Constraints melden, sonst beweist er nichts. Gibt es
#            seit dem Tag keine solche Migration, faellt nur die Selbstprobe weg (Warnung), der Vergleich laeuft.
# Je Baum laeuft dieselbe Schema-Folge wie provision.sh / pkg_install_one: apply_schema core, dann je Paket (sortiert nach
# requires) fn_pkg_register -> apply_schema <pkg> -> fn_provision_package_roles. Beide Baeume liegen im Container unter
# demselben relativen Layout, die R__-Schluessel (relativer Pfad) sind also dieselben wie auf einer echten Installation.
# Seeds bleiben weg: sie schreiben nur Zeilen, kein Schema.
#
# Vergleich ueber den Katalog (Zeilen "art|objekt|definition"): Schemas, Relationen samt Rechten und RLS, Spalten (Typ,
# NOT NULL, Default, Identity, Generated, Spalten-Rechte; Reihenfolge egal), Constraints, Indizes, Views, Funktionen
# (Signatur + md5 von pg_get_functiondef + Rechte), Trigger, Regeln, Policies, Enums, Domains, Sequenzen, Default-Rechte,
# Extensions. core.schema_version (Ledger) ist ausgenommen. Grenze: Rollen sind cluster-weit und hier fuer alle DBs gemeinsam,
# ihre Attribute vergleicht der Test nicht (Rechte auf Objekte schon).
# Bekannte, gewollte Abweichungen: scripts/build/schema_upgrade_allowlist.json, {"allow":[{"key":"art|objekt","reason":"..."}]};
# die Datei entsteht erst mit dem ersten Eintrag. Ein Eintrag, der nicht mehr abweicht, ist ein Fehler (die Liste schrumpft nur).
# Gate: GitHub ci.yml Job docker-checks (Haken schema-upgrade-test, Stufe manual); main bekommt nur, was dort gruen ist.
#
# Aufruf: .\scripts\dev\schema_upgrade_test.ps1 [-FromTag v0.50.0] [-Keep]
#   Container-Name: <$env:DBUP_PREFIX oder lifeagents>-dbup-<PID>, am Ende per docker rm -fv weg (-Keep laesst ihn stehen).
# Exit 0 = gleich und Selbstprobe rot wie erwartet (oder mangels Migration uebersprungen); 1 = Abweichung, Selbstprobe blind oder Aufbau gescheitert.
param(
    [string]$FromTag,
    [switch]$Keep
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\lib\local_runs.ps1')
Assert-LocalFullRunAllowed -What 'schema_upgrade_test'   # voller Docker-Lauf: auf GitHub (scripts/lib/local_runs.ps1)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = (git -C $PSScriptRoot rev-parse --show-toplevel)
. (Join-Path $RepoRoot 'scripts\lib\test_common.ps1')   # Invoke-Native
. (Join-Path $RepoRoot 'scripts\lib\ci_retry.ps1')      # Install-DockerImage

$Image = 'pgvector/pgvector:pg17'   # wie bootstrap_test_db.ps1 (paperless:V001 braucht die vector-Extension zum Droppen)
$Prefix = if ($env:DBUP_PREFIX) { $env:DBUP_PREFIX } else { 'lifeagents' }
$Container = "$Prefix-dbup-$PID"
$OwnerRole = 'n8n'   # N8N_DB_USER: Ziel der Laufzeit-Grants aus apply_schema.sh
$sw = [System.Diagnostics.Stopwatch]::StartNew()

function Invoke-Docker([string[]]$a, [string]$what) {
    $r = Invoke-Native docker $a
    if ($r.Code -ne 0) { throw "${what}: $($r.Output -join "`n")" }
    return $r.Output
}

$asText = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\lib\apply_schema.sh'))
$baseRel = if ($asText -match "(?m)^LA_SCHEMA_BASELINE_RELEASE='([^']+)'") { $Matches[1] } else { '' }
$baseList = if ($asText -match "(?m)^LA_SCHEMA_BASELINE='([^']+)'") { $Matches[1] } else { '' }
$BelowTag = ''
if (-not $FromTag) {
    # Invoke-Native statt 2>$null: Exit-Code und Text des Fehlers bleiben sichtbar.
    $r = Invoke-Native git @('-C', $RepoRoot, 'describe', '--tags', '--abbrev=0', '--match', 'v*.*.*', '--exclude', '*-rc*')
    if ($r.Code -ne 0) { Write-Host "schema_upgrade_test: kein stabiler Tag (git describe --exclude '*-rc*'). Im flachen Klon: git fetch --tags." -ForegroundColor Red; exit 1 }
    $FromTag = ($r.Output -join '').Trim()
    # Liegt der letzte stabile Tag unter dem Datenbank-Grundstand (LA_SCHEMA_BASELINE_RELEASE, lib/apply_schema.sh), ist der
    # Update-Weg erst ab dem Grundstand-Release offen: dann zieht der Test von dort hoch, und der stabile Tag dient als
    # Gegenprobe (der Baseline-Schutz muss ihn abweisen).
    if ($baseRel -and $FromTag -ne $baseRel -and
        (Invoke-Native git @('-C', $RepoRoot, 'merge-base', '--is-ancestor', $FromTag, $baseRel)).Code -eq 0) {
        $BelowTag = $FromTag; $FromTag = $baseRel
    }
}
$FromTag = "$FromTag".Trim()
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw 'Docker nicht im PATH: der Test braucht einen Postgres-Container.' }
if ((Invoke-Native docker @('info', '--format', '{{.ServerVersion}}')).Code -ne 0) { throw 'Docker-Daemon nicht erreichbar (Docker Desktop starten).' }

$stage = Join-Path ([System.IO.Path]::GetTempPath()) "schema_upgrade_$PID"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Path $stage | Out-Null

# Pakete eines Baums in Install-Reihenfolge (core zuerst, dann nach requires, sonst alphabetisch wie _pkg_sort_by_requires).
function Get-PackageOrder([string]$root) {
    $mfs = @{}
    foreach ($d in (Get-ChildItem (Join-Path $root 'packages') -Directory | Sort-Object Name)) {
        $p = Join-Path $d.FullName 'manifest.json'
        if ($d.Name -eq 'core' -or -not (Test-Path $p) -or -not (Test-Path (Join-Path $d.FullName 'db'))) { continue }
        $mfs[$d.Name] = [System.IO.File]::ReadAllText($p, $Utf8NoBom) | ConvertFrom-Json
    }
    $done = New-Object System.Collections.Generic.List[string]
    while ($done.Count -lt $mfs.Count) {
        $next = @($mfs.Keys | Sort-Object | Where-Object { $_ -notin $done -and -not @(@($mfs[$_].requires) | Where-Object { $_ -and $_ -ne 'core' -and $_ -notin $done }) })
        if ($next.Count -eq 0) { throw "Zyklische requires in $root" }
        $done.Add($next[0])
    }
    return @($done)
}

# SQL-Dateien je Paket: Registrierung (Payload wie seed_data.sh register_package, ohne manifest_checksum: nur Zeilen-Daten) und Rollen (wie pkg_lifecycle.sh
# _pkg_provision_roles, per_user aus den context_scopes des Manifests).
function Write-PackageSql([string]$root, [string]$pkg) {
    $mfPath = Join-Path $root "packages\$pkg\manifest.json"
    $mf = [System.IO.File]::ReadAllText($mfPath, $Utf8NoBom) | ConvertFrom-Json
    $perUser = $false
    if ($mf.context_scopes) {
        foreach ($p in $mf.context_scopes.PSObject.Properties) { if ($p.Value -is [psobject] -and $p.Value.scope -eq 'per_user') { $perUser = $true } }
    }
    $payload = [ordered]@{ package = $mf.name; version = $mf.version; description = $mf.description; display_name = $mf.name
        core_api = $mf.core_api; requires = @($mf.requires | Where-Object { $_ }) }
    $json = (ConvertTo-Json -InputObject $payload -Depth 5 -Compress)
    $reg = "\set ON_ERROR_STOP on`nSELECT core.fn_pkg_register(`$reg`$$json`$reg`$::jsonb);`n"
    $roles = "\set ON_ERROR_STOP on`nDO `$do`$ DECLARE r jsonb; BEGIN r := core.fn_provision_package_roles(jsonb_build_object('package','$pkg','per_user',$($perUser.ToString().ToLower()))); IF NOT (r->>'ok')::bool THEN RAISE EXCEPTION 'fn_provision_package_roles(%): %', '$pkg', r; END IF; END `$do`$;`n"
    [System.IO.File]::WriteAllText((Join-Path $root "reg_$pkg.sql"), $reg, $Utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $root "roles_$pkg.sql"), $roles, $Utf8NoBom)
}

# Stub-Umgebung fuer apply_schema.sh im Container: dort laeuft psql als Superuser am Socket (trust), runtime.sh/common.sh
# braucht es nicht. Aufruf: run_update.sh <baum> <db> <pkg>...
$runner = @'
#!/bin/bash
set -euo pipefail
die()  { echo "FEHLER: $*" >&2; exit 1; }
log()  { echo "  $*"; }
ok()   { echo "  ok: $*"; }
warn() { echo "  warn: $*" >&2; }
require_su_tools() { :; }
require_cmd() { command -v "$1" >/dev/null || die "fehlt: $1"; }
pg_su_psql() { psql -U postgres "$@"; }
REPO_ROOT="$1"; N8N_DB_NAME="$2"; shift 2
N8N_DB_USER="__OWNER__"
# shellcheck disable=SC1091
. "$REPO_ROOT/provisioning/lib/apply_schema.sh"
apply_schema core >/dev/null
for p in "$@"; do
  psql -U postgres -X -q -v ON_ERROR_STOP=1 -d "$N8N_DB_NAME" -f "$REPO_ROOT/reg_$p.sql" >/dev/null
  apply_schema "$p" >/dev/null
  psql -U postgres -X -q -v ON_ERROR_STOP=1 -d "$N8N_DB_NAME" -f "$REPO_ROOT/roles_$p.sql" >/dev/null
done
'@
[System.IO.File]::WriteAllText((Join-Path $stage 'run_update.sh'), $runner.Replace('__OWNER__', $OwnerRole).Replace("`r`n", "`n"), $Utf8NoBom)

# Katalog als sortierte Zeilen "art|objekt|definition". acl(): Rechte als sortierte Liste, NULL = Standardrechte des Besitzers
# (acldefault), damit "nie angefasst" und "explizit auf Standard gesetzt" gleich aussehen. Der Grantor bleibt weg.
$catalogSql = @'
\set ON_ERROR_STOP on
CREATE OR REPLACE FUNCTION pg_temp.acl_list(a aclitem[]) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(g || ':' || x.privilege_type || CASE WHEN x.is_grantable THEN '*' ELSE '' END, ',' ORDER BY g, x.privilege_type), '-')
    FROM aclexplode(a) x
    CROSS JOIN LATERAL (SELECT CASE WHEN x.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(x.grantee) END AS g) n
$$;
CREATE OR REPLACE FUNCTION pg_temp.acl(a aclitem[], k text, own oid) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.acl_list(coalesce(a, acldefault(k::"char", own)))
$$;
WITH ns AS (
  SELECT oid, nspname FROM pg_namespace
   WHERE nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast') AND nspname !~ '^pg_(temp|toast_temp)_'
), ext AS (SELECT objid FROM pg_depend WHERE deptype = 'e'),
rel AS (
  SELECT c.oid, c.relkind, c.relowner, c.relacl, c.relrowsecurity, c.relforcerowsecurity, n.nspname || '.' || c.relname AS q
    FROM pg_class c JOIN ns n ON n.oid = c.relnamespace
   WHERE c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f', 'c') AND c.oid NOT IN (SELECT objid FROM ext)
     AND (n.nspname, c.relname) <> ('core', 'schema_version')
)
-- Mehrzeilige Ausdruecke (GENERATED, Defaults) auf eine Zeile: der Vergleich arbeitet zeilenweise.
SELECT regexp_replace(line, '\s*\n\s*', ' ', 'g') FROM (
  SELECT 'schema|' || nspname || '|owner=' || pg_get_userbyid(nspowner) || ' acl=' || pg_temp.acl(nspacl, 'n', nspowner)
    FROM pg_namespace WHERE oid IN (SELECT oid FROM ns)
  UNION ALL
  SELECT 'rel|' || q || '|kind=' || relkind::text || ' owner=' || pg_get_userbyid(relowner)
         || ' acl=' || pg_temp.acl(relacl, CASE WHEN relkind = 'S' THEN 's' ELSE 'r' END, relowner)
         || ' rls=' || relrowsecurity || '/' || relforcerowsecurity
    FROM rel
  UNION ALL
  SELECT 'col|' || r.q || '.' || a.attname || '|' || format_type(a.atttypid, a.atttypmod)
         || ' notnull=' || a.attnotnull || ' default=' || coalesce(pg_get_expr(d.adbin, d.adrelid), '-')
         || ' identity=' || a.attidentity::text || ' generated=' || a.attgenerated::text
         || ' collation=' || coalesce((SELECT collname FROM pg_collation WHERE oid = a.attcollation AND a.attcollation <> 0), '-')
         || ' acl=' || pg_temp.acl_list(a.attacl)
    FROM rel r JOIN pg_attribute a ON a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped
    LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
   WHERE r.relkind <> 'S'
  UNION ALL
  SELECT 'con|' || r.q || '.' || co.conname || '|' || co.contype::text || ' ' || pg_get_constraintdef(co.oid)
         || ' deferrable=' || co.condeferrable || '/' || co.condeferred || ' valid=' || co.convalidated
    FROM pg_constraint co JOIN rel r ON r.oid = co.conrelid
  UNION ALL
  SELECT 'idx|' || n.nspname || '.' || c.relname || '|' || pg_get_indexdef(c.oid)
    FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN ns n ON n.oid = c.relnamespace
   WHERE i.indrelid IN (SELECT oid FROM rel)
  UNION ALL
  SELECT 'view|' || q || '|md5=' || md5(pg_get_viewdef(oid))
    FROM rel WHERE relkind IN ('v', 'm')
  UNION ALL
  SELECT 'fn|' || n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')|kind=' || p.prokind::text
         || ' owner=' || pg_get_userbyid(p.proowner) || ' acl=' || pg_temp.acl(p.proacl, 'f', p.proowner)
         || ' md5=' || CASE WHEN p.prokind = 'a' THEN md5(p.prosrc) ELSE md5(pg_get_functiondef(p.oid)) END
    FROM pg_proc p JOIN ns n ON n.oid = p.pronamespace
   WHERE p.oid NOT IN (SELECT objid FROM ext)
  UNION ALL
  SELECT 'trg|' || r.q || '.' || t.tgname || '|' || pg_get_triggerdef(t.oid) || ' enabled=' || t.tgenabled::text
    FROM pg_trigger t JOIN rel r ON r.oid = t.tgrelid WHERE NOT t.tgisinternal
  UNION ALL
  SELECT 'rule|' || r.q || '.' || ru.rulename || '|md5=' || md5(pg_get_ruledef(ru.oid))
    FROM pg_rewrite ru JOIN rel r ON r.oid = ru.ev_class WHERE ru.rulename <> '_RETURN'
  UNION ALL
  SELECT 'pol|' || r.q || '.' || po.polname || '|cmd=' || po.polcmd::text || ' permissive=' || po.polpermissive
         || ' roles=' || (SELECT string_agg(g, ',' ORDER BY g) FROM unnest(po.polroles) x CROSS JOIN LATERAL (SELECT CASE WHEN x = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(x) END AS g) n)
         || ' using=' || coalesce(pg_get_expr(po.polqual, po.polrelid), '-') || ' check=' || coalesce(pg_get_expr(po.polwithcheck, po.polrelid), '-')
    FROM pg_policy po JOIN rel r ON r.oid = po.polrelid
  UNION ALL
  SELECT 'enum|' || n.nspname || '.' || t.typname || '|' || (SELECT string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid = t.oid)
    FROM pg_type t JOIN ns n ON n.oid = t.typnamespace WHERE t.typtype = 'e' AND t.oid NOT IN (SELECT objid FROM ext)
  UNION ALL
  SELECT 'domain|' || n.nspname || '.' || t.typname || '|' || format_type(t.typbasetype, t.typtypmod) || ' notnull=' || t.typnotnull
         || ' default=' || coalesce(t.typdefault, '-')
         || ' checks=' || coalesce((SELECT string_agg(co.conname || ':' || pg_get_constraintdef(co.oid), ';' ORDER BY co.conname) FROM pg_constraint co WHERE co.contypid = t.oid), '-')
    FROM pg_type t JOIN ns n ON n.oid = t.typnamespace WHERE t.typtype = 'd' AND t.oid NOT IN (SELECT objid FROM ext)
  UNION ALL
  SELECT 'seq|' || r.q || '|' || format_type(s.seqtypid, NULL) || ' start=' || s.seqstart || ' inc=' || s.seqincrement
         || ' min=' || s.seqmin || ' max=' || s.seqmax || ' cache=' || s.seqcache || ' cycle=' || s.seqcycle
    FROM pg_sequence s JOIN rel r ON r.oid = s.seqrelid
  UNION ALL
  SELECT 'defacl|' || pg_get_userbyid(da.defaclrole) || '.' || coalesce(n.nspname, '*') || '.' || da.defaclobjtype::text || '|'
         || pg_temp.acl_list(da.defaclacl)
    FROM pg_default_acl da LEFT JOIN pg_namespace n ON n.oid = da.defaclnamespace
  UNION ALL
  SELECT 'ext|' || e.extname || '|version=' || e.extversion || ' schema=' || e.extnamespace::regnamespace
    FROM pg_extension e
) all_lines(line)
ORDER BY line;
'@
[System.IO.File]::WriteAllText((Join-Path $stage 'catalog.sql'), $catalogSql, $Utf8NoBom)

function Invoke-Psql([string]$db, [string[]]$a, [string]$what) {
    return Invoke-Docker (@('exec', $Container, 'psql', '-U', 'postgres', '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-d', $db) + $a) $what
}

function Get-Catalog([string]$db) {
    return @(Invoke-Psql $db @('-tA', '-f', '/work/catalog.sql') "Katalog $db" | Where-Object { $_ -ne '' })
}

# Schluessel = Teil vor dem zweiten |; die Definition dahinter darf selbst | enthalten (SQL-Operator ||).
function Get-CatalogKey([string]$l) { return $l.Substring(0, $l.IndexOf('|', $l.IndexOf('|') + 1)) }

# Unterschiede zweier Kataloge, je Objekt-Schluessel "art|objekt".
function Compare-Catalog([string[]]$a, [string[]]$b) {
    $ka = @{}; foreach ($l in $a) { $ka[(Get-CatalogKey $l)] = $l }
    $kb = @{}; foreach ($l in $b) { $kb[(Get-CatalogKey $l)] = $l }
    $out = [ordered]@{}
    foreach ($k in ($ka.Keys + $kb.Keys | Sort-Object -Unique)) {
        if (-not $kb.ContainsKey($k)) { $out[$k] = "nur im hochgezogenen Schema: $($ka[$k])" }
        elseif (-not $ka.ContainsKey($k)) { $out[$k] = "fehlt im hochgezogenen Schema: $($kb[$k])" }
        elseif ($ka[$k] -cne $kb[$k]) { $out[$k] = "hochgezogen: $($ka[$k])`n      frisch:      $($kb[$k])" }
    }
    return $out
}

$exitCode = 1
try {
    # --- Baeume bereitstellen: old aus dem Tag (git archive = Release-Inhalt), new aus dem Arbeitsbaum (auch Uncommittetes) ---
    $oldDir = Join-Path $stage 'old'; $newDir = Join-Path $stage 'new'; $omitDir = Join-Path $stage 'omit'
    $belowDir = Join-Path $stage 'below'
    # System32-tar (bsdtar): im Pre-Push-Hook aus Git Bash steht GNU tar vorn im PATH und liest C:\... als Remote-Host "C".
    $tarExe = if ($env:SystemRoot -and (Test-Path (Join-Path $env:SystemRoot 'System32\tar.exe'))) { Join-Path $env:SystemRoot 'System32\tar.exe' } else { 'tar' }
    foreach ($src in @(@{ Tag = $FromTag; Dir = $oldDir }) + @(if ($BelowTag) { @{ Tag = $BelowTag; Dir = $belowDir } })) {
        $tar = Join-Path $stage "$(Split-Path $src.Dir -Leaf).tar"
        $r = Invoke-Native git @('-C', $RepoRoot, 'archive', '-o', $tar, $src.Tag, 'packages', 'provisioning/lib/apply_schema.sh')
        if ($r.Code -ne 0) { throw "git archive $($src.Tag) fehlgeschlagen: $($r.Output -join "`n")" }
        New-Item -ItemType Directory -Path $src.Dir | Out-Null
        $r = Invoke-Native $tarExe @('-xf', $tar, '-C', $src.Dir)
        if ($r.Code -ne 0) { throw "tar -xf fehlgeschlagen: $($r.Output -join "`n")" }
    }
    foreach ($d in @($newDir, $omitDir)) {
        foreach ($pkg in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory)) {
            if (-not (Test-Path (Join-Path $pkg.FullName 'db'))) { continue }
            $t = Join-Path $d "packages\$($pkg.Name)"
            New-Item -ItemType Directory -Path $t -Force | Out-Null
            Copy-Item (Join-Path $pkg.FullName 'db') $t -Recurse
            $mf = Join-Path $pkg.FullName 'manifest.json'
            if (Test-Path $mf) { Copy-Item $mf $t }
        }
        New-Item -ItemType Directory -Path (Join-Path $d 'provisioning\lib') -Force | Out-Null
        Copy-Item (Join-Path $RepoRoot 'provisioning\lib\apply_schema.sh') (Join-Path $d 'provisioning\lib')
        Copy-Item (Join-Path $RepoRoot 'provisioning\lib\schema_baseline_missing.sql') (Join-Path $d 'provisioning\lib')
    }
    # Selbstprobe: die hoechste V-Nummer zuletzt, damit keine spaetere Migration desselben Pakets auf ihr aufbaut.
    $probe = Get-ChildItem (Join-Path $newDir 'packages') -Recurse -File -Filter 'V*.sql' | ForEach-Object {
        $rel = $_.FullName.Substring($newDir.Length + 1)
        if (Test-Path (Join-Path $oldDir $rel)) { return }
        $names = @([regex]::Matches([System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom), '(?is)ADD\s+CONSTRAINT\s+(\w+)\s+CHECK') | ForEach-Object { $_.Groups[1].Value })
        if ($names.Count -gt 0 -and $_.Name -match '^V(\d+)__') { [pscustomobject]@{ Rel = $rel; Name = $_.Name; Ver = [int]$Matches[1]; Expect = $names } }
    } | Sort-Object Ver, Rel | Select-Object -Last 1
    if ($probe) { Remove-Item (Join-Path $omitDir $probe.Rel) }

    $order = @{}
    $trees = @(@{ n = 'old'; d = $oldDir }, @{ n = 'new'; d = $newDir })
    if ($probe) { $trees += @{ n = 'omit'; d = $omitDir } }
    if ($BelowTag) { $trees += @{ n = 'below'; d = $belowDir } }
    foreach ($t in $trees) {
        $order[$t.n] = Get-PackageOrder $t.d
        foreach ($pkg in $order[$t.n]) { Write-PackageSql $t.d $pkg }
    }
    # Repo-Dateien sind LF (.gitattributes); ein Arbeitsbaum mit autocrlf haette sonst CRLF im bash-Teil.
    $sh = Join-Path $newDir 'provisioning\lib\apply_schema.sh'
    if ([System.IO.File]::ReadAllText($sh).Contains("`r")) { throw "apply_schema.sh im Arbeitsbaum hat CRLF; git add --renormalize / Checkout mit eol=lf." }

    # --- Container ---
    Write-Host "schema_upgrade_test: $FromTag -> Arbeitsbaum, Container $Container ..."
    Install-DockerImage $Image   # in der CI ueber den Spiegel: Laden mit Wiederholung bei Netzfehlern, dann erst `docker run`
    Invoke-Docker @('run', '-d', '--name', $Container, '-e', 'POSTGRES_HOST_AUTH_METHOD=trust', $Image) 'docker run' | Out-Null
    $ready = $false
    for ($i = 0; $i -lt 60; $i++) {
        # -h 127.0.0.1: der Init-Server des frischen Volumes lauscht nur am Socket und startet danach neu (wie runtime.sh pg_ready).
        if ((Invoke-Native docker @('exec', $Container, 'pg_isready', '-U', 'postgres', '-h', '127.0.0.1', '-q')).Code -eq 0) { $ready = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $ready) { throw "Postgres in $Container wurde nicht bereit." }
    Invoke-Docker @('cp', $stage, "${Container}:/work") 'docker cp' | Out-Null
    Invoke-Psql 'postgres' @('-c', "CREATE ROLE $OwnerRole LOGIN") 'Owner-Rolle' | Out-Null
    foreach ($db in @('old', 'fresh') + @(if ($BelowTag) { 'below' })) {
        Invoke-Psql 'postgres' @('-c', "CREATE DATABASE $db ENCODING 'UTF8' LOCALE 'C.UTF-8' TEMPLATE template0") "CREATE DATABASE $db" | Out-Null
    }

    $t0 = $sw.Elapsed.TotalSeconds
    Invoke-Docker (@('exec', $Container, 'bash', '/work/run_update.sh', '/work/old', 'old') + $order['old']) "Schema $FromTag (old)" | Out-Null
    # Baseline-Schutz am echten Ledger, mit der Abfrage des Arbeitsbaums (schema_baseline_guard): der Grundstand laeuft durch,
    # ein Stand darunter wird abgewiesen. Vor dem Update, denn danach traegt old die Eintraege des Arbeitsbaums.
    $guardFails = @()
    # Nur die Marker-Zeile zaehlt (wie schema_baseline_missing in apply_schema.sh); fehlt sie, gilt der Stand als unbekannt ('?').
    $missing = { param($db)
        $line = @(Invoke-Psql $db @('-tA', '-v', "baseline=$baseList", '-f', '/work/new/provisioning/lib/schema_baseline_missing.sql') "Baseline-Abfrage ($db)") |
            Where-Object { "$_" -like 'baseline-missing:*' } | Select-Object -Last 1
        if ($null -eq $line) { return '?' }
        return "$line".Substring('baseline-missing:'.Length).Trim() }
    if ($baseList) {
        $m = & $missing 'old'
        if ($m) { $guardFails += "Baseline-Schutz weist $FromTag ab: [$m]" } else { Write-Host "  Baseline-Schutz: $FromTag laeuft durch" }
    }
    if ($BelowTag) {
        Invoke-Docker (@('exec', $Container, 'bash', '/work/run_update.sh', '/work/below', 'below') + $order['below']) "Schema $BelowTag (below)" | Out-Null
        $m = & $missing 'below'
        if (-not $m) { $guardFails += "Baseline-Schutz laesst $BelowTag (unter dem Grundstand $FromTag) durch" } else { Write-Host "  Baseline-Schutz: $BelowTag abgewiesen [$m]" }
    }
    foreach ($db in @('up') + @(if ($probe) { 'omit' })) {
        Invoke-Psql 'postgres' @('-c', "CREATE DATABASE $db ENCODING 'UTF8' LOCALE 'C.UTF-8' TEMPLATE old") "CREATE DATABASE $db" | Out-Null
    }
    Invoke-Docker (@('exec', $Container, 'bash', '/work/run_update.sh', '/work/new', 'up') + $order['new']) 'Update old -> Arbeitsbaum (up)' | Out-Null
    if ($probe) { Invoke-Docker (@('exec', $Container, 'bash', '/work/run_update.sh', '/work/omit', 'omit') + $order['omit']) "Update ohne $($probe.Name) (omit)" | Out-Null }
    Invoke-Docker (@('exec', $Container, 'bash', '/work/run_update.sh', '/work/new', 'fresh') + $order['new']) 'Neuinstallation (fresh)' | Out-Null
    Write-Host ("  Schema-Laeufe fertig ({0:N0} s)" -f ($sw.Elapsed.TotalSeconds - $t0))

    $fresh = Get-Catalog 'fresh'
    $diff = Compare-Catalog (Get-Catalog 'up') $fresh


    $allowPath = Join-Path $RepoRoot 'scripts\build\schema_upgrade_allowlist.json'
    $allow = @()
    if (Test-Path $allowPath) { $allow = @(([System.IO.File]::ReadAllText($allowPath, $Utf8NoBom) | ConvertFrom-Json).allow | Where-Object { $_ }) }
    $fails = 0
    foreach ($g in $guardFails) { Write-Host "  [FAIL] $g" -ForegroundColor Red; $fails++ }
    foreach ($a in $allow) {
        if (-not $a.reason) { Write-Host "  [FAIL] Ausnahme ohne Grund: $($a.key)" -ForegroundColor Red; $fails++ }
        if (-not $diff.Contains($a.key)) { Write-Host "  [FAIL] Ausnahme weicht nicht mehr ab, aus scripts/build/schema_upgrade_allowlist.json streichen: $($a.key)" -ForegroundColor Red; $fails++ }
    }
    $allowKeys = @($allow | ForEach-Object { $_.key })
    foreach ($k in $diff.Keys) {
        if ($k -in $allowKeys) { continue }
        Write-Host "  [FAIL] $k`n      $($diff[$k])" -ForegroundColor Red; $fails++
    }
    if (-not $probe) {
        Write-Host "  [WARN] Selbstprobe uebersprungen: seit $FromTag keine V__-Migration mit ADD CONSTRAINT <name> CHECK." -ForegroundColor Yellow
    } else {
        $probeDiff = Compare-Catalog (Get-Catalog 'omit') $fresh
        $probeHit = @($probeDiff.Keys | Where-Object { $k = $_; @($probe.Expect | Where-Object { $k -like "con|*.$_" }).Count -gt 0 })
        if ($probeHit.Count -eq 0) {
            Write-Host "  [FAIL] Selbstprobe blind: ohne $($probe.Name) meldet der Vergleich keine von $($probe.Expect -join ', ')." -ForegroundColor Red; $fails++
        } else {
            Write-Host "  Selbstprobe rot wie erwartet (ohne $($probe.Name)): $($probeHit -join ', ')"
        }
    }

    $n = $fresh.Count
    if ($fails -eq 0) {
        Write-Host ("schema_upgrade_test: OK ({0} Katalog-Zeilen gleich, {1} Ausnahme(n), {2:N0} s)" -f $n, $allow.Count, $sw.Elapsed.TotalSeconds) -ForegroundColor Green
        $exitCode = 0
    } else {
        Write-Host ("schema_upgrade_test: {0} Fehler ({1:N0} s). Fehlende V__-Migration fuer eine Init-Aenderung? Gewollt -> Ausnahme mit Grund." -f $fails, $sw.Elapsed.TotalSeconds) -ForegroundColor Red
    }
} catch {
    Write-Host "schema_upgrade_test: Aufbau gescheitert: $($_.Exception.Message)" -ForegroundColor Red
    $exitCode = 1
} finally {
    if ($Keep) { Write-Host "  -Keep: Container $Container bleibt (docker rm -fv $Container)." }
    else { Invoke-Native docker @('rm', '-fv', $Container) | Out-Null }
    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
}
exit $exitCode
