#Requires -Version 7.6
# bootstrap_test_db.ps1 — ephemere, hermetische Test-DB fuer db_test.ps1 (raus aus Prod).
#
# Faehrt ein Wegwerf-Postgres als Docker-Container (s. $Image) und baut darin das Schema
# aus denselben getrackten packages/*/db-Quellen, in der 4-Phasen-Sequenz von provisioning/lib/apply_schema.sh:
#   1-3) db_apply.ps1  (Baseline-Inits -> V__-Migrationen -> R__-Repeatables)
#     4) util-Haertung + Host-Read-Only-Rollen (core_ro/context_ro inkl. core.backup_key-REVOKE;
#        + je Nicht-Core-Paket mit manifest.json <pkg>_rw/<pkg>_ro via fn_provision_package_roles, s. 3b unten)
#   + Config-Store-Seed (ai_models -> config; einzige harte Seed-Abhaengigkeit der db-Tests:
#     test_config_model_selector joint core.config x agent.ai_models). Persona-Fixtures und Instruktions-
#     Contexts braucht die Baseline-DB nicht, die db-Tests seeden selbst (BEGIN..ROLLBACK).
#
# trust-Auth -> kein Passwort, Loopback-Port -> keine .env-DB-Keys. Verbindungswerte sind nicht-geheime
# Wegwerf-Defaults (Overrides $env:DBTEST_PG_{HOST,PORT,USER,DATABASE}), identisch zu db_apply.ps1.
#
# Staleness-Gate: MD5 ueber das Quell-Set (packages/*/db/*.sql + V__/R__ + die 3 util-Dateien + ai_models.json + alle Manifeste + dieses Skript),
# als Kommentar an der Datenbank selbst (COMMENT ON DATABASE). Traegt die DB den Hash dieses Baums -> Reuse (nur Container warm
# halten). Anderer Hash / DB fehlt / -Reset -> Schema neu bauen -> kein falsches Gruen. Der Stand haengt an der DB und nicht an
# einer Datei des Checkouts: mehrere Worktrees koennen denselben Container nutzen, und eine Datei je Worktree hielte eine DB fuer
# aktuell, die inzwischen ein anderer Baum neu gebaut hat. Test: scripts/dev/dbtest_reuse_test.ps1.
#
# Verstellte Uhr (-FakeDate yyyy-MM-dd, kommt von db_test.ps1 -Date): der Container laeuft mit dem libfaketime-Abbild
# (tests/util/faketime.Dockerfile; lokal hier gebaut, auf GitHub aus dem Spiegel gezogen), der Server meldet diesen Tag ab 12:00 UTC
# mit weiterlaufender Uhr, und auch das Schema entsteht unter ihr. Der Versatz haengt am Startzeitpunkt, darum immer ein neuer
# Container; ein Lauf ohne -FakeDate verwirft einen verstellten.
#
# Usage:
#   .\scripts\bootstrap_test_db.ps1            # Container hoch + Schema (hash-gegated; Reuse wenn aktuell)
#   .\scripts\bootstrap_test_db.ps1 -Reset     # Container + DB verwerfen und frisch bauen
#   .\scripts\bootstrap_test_db.ps1 -Down      # Container samt Test-DB entfernen, DB-Port-Reservierung freigeben
#   .\scripts\bootstrap_test_db.ps1 -Down -KeepPortReservation   # dasselbe, der Port bleibt fuer diesen Container reserviert (db_test.ps1 -Date)
#   .\scripts\bootstrap_test_db.ps1 -FakeDate 2027-01-01   # Container mit verstellter Server-Uhr
#
# Vorbedingung: Docker (Desktop) installiert + Daemon laeuft, psql-Client im PATH oder unter C:\Program Files\PostgreSQL\17\bin.
# db_test.ps1 ruft dieses Skript selbst.
# Eigener Container/Port je Worktree: $env:DBTEST_CONTAINER / $env:DBTEST_PG_PORT.
# Exit: 0 = Test-DB bereit (bzw. -Down fertig); ungleich 0 = throw (Docker, Port belegt, psql, Schema, Seed, Test-Abbild, verstellte Uhr).

param(
    [switch]$Reset,
    [switch]$Down,
    [switch]$KeepPortReservation,
    [string]$FakeDate = ''
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

# --- Test-DB-Verbindung (Defaults wie db_apply.ps1) ---
# $env:DBTEST_CONTAINER (+ $env:DBTEST_PG_PORT): ein zweiter Git-Worktree faehrt seine eigene Test-DB parallel,
# statt die geteilte bei abweichendem Schema-Hash neu zu bauen (gegenseitiges Zuruecksetzen).
$Container = if ($env:DBTEST_CONTAINER) { $env:DBTEST_CONTAINER } else { 'lifeagents-dbtest' }
# Offizielles postgres:17-Image wie im Verbund (provisioning/compose/compose.yml).
$Image     = 'postgres:17'
$DbHost = if ($env:DBTEST_PG_HOST)     { $env:DBTEST_PG_HOST }     else { '127.0.0.1' }
$DbPort = if ($env:DBTEST_PG_PORT)     { $env:DBTEST_PG_PORT }     else { '55432' }
$DbUser = if ($env:DBTEST_PG_USER)     { $env:DBTEST_PG_USER }     else { 'postgres' }
$DbName = if ($env:DBTEST_PG_DATABASE) { $env:DBTEST_PG_DATABASE } else { 'lifeagents_dbtest' }
$BuildMarker = 'lifeagents-dbtest-build:'   # + Hash des Quell-Sets, als COMMENT ON DATABASE
$FakeLabel = 'io.lifeagents.dbtest.date'    # Docker-Label: dieser Container laeuft mit verstellter Uhr

if (-not (Get-Command psql -ErrorAction SilentlyContinue)) {
    $pgBin = 'C:\Program Files\PostgreSQL\17\bin'
    if (Test-Path "$pgBin\psql.exe") { $env:PATH = "$pgBin;$env:PATH" }
    else { throw "psql.exe nicht gefunden ($pgBin)." }
}

. (Join-Path $PSScriptRoot 'lib\test_common.ps1')   # Invoke-Native
# Ein zweiter Lauf auf derselben Test-DB baute sie unter dem ersten neu: Sperre je Container (Kette von db_test nutzt sie mit).
. (Join-Path $PSScriptRoot 'lib\container_lock.ps1')
Enter-TestContainerLock $Container -Purpose 'bootstrap_test_db.ps1'

function Assert-Docker {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw "Docker nicht im PATH. Vorbedingung: Docker Desktop installieren + starten (die Test-DB laeuft als $Image-Container)."
    }
    $r = Invoke-Native docker @('info','--format','{{.ServerVersion}}')
    if ($r.Code -ne 0) { throw "Docker-Daemon nicht erreichbar — Docker Desktop starten. ($($r.Output -join ' '))" }
}

function Get-ContainerId {
    param([switch]$RunningOnly, [switch]$Faked)
    $a = @('ps'); if (-not $RunningOnly) { $a += '-a' }
    $a += @('--filter', "name=^/$Container$", '--format', '{{.ID}}')
    if ($Faked) { $a += @('--filter', "label=$FakeLabel") }
    $r = Invoke-Native docker $a
    return (($r.Output -join "`n").Trim())
}

# Abbild mit libfaketime: auf GitHub aus dem Spiegel (ueber den Umleiter von hub_mirror.sh, der sich bei ghcr anmeldet), nie dort
# gebaut; lokal einmal je Stand gebaut. mirror-images.yml startet mit demselben Push wie die Gates: darum warten.
function Get-FaketimeImageRef {
    . (Join-Path $PSScriptRoot 'lib\ci_images.ps1')
    $fake = Get-DbTestFaketimeImage -RepoRoot $RepoRoot
    if ($env:GITHUB_ACTIONS -eq 'true') {
        $port = if ($env:HUB_MIRROR_PORT) { $env:HUB_MIRROR_PORT } else { '5555' }
        $ref = "127.0.0.1:$port/$($fake.MirrorRepo):$($fake.Tag)"
        # Kuerzer als beim Spiegel-Schritt: Job db hat timeout 20 und job-budget wird ab 10 Min rot; neue Pins wartet der Schritt
        # davor schon ab, hier fehlt nur noch der Bau.
        $deadline = (Get-Date).AddMinutes(6)
        while ($true) {
            # docker-geschuetzt: eigene Warteschleife (6 Min, Pause 30 s), bis das Test-Abbild im Spiegel liegt
            $r = Invoke-Native docker @('pull','-q',$ref)
            if ($r.Code -eq 0) { return $ref }
            if ((Get-Date) -gt $deadline) {
                throw "Test-Abbild fehlt im Spiegel: $($fake.MirrorRepo):$($fake.Tag) (Weg: .\scripts\dev\workflow_run.ps1 -Workflow mirror-images -Ref <branch>). $($r.Output -join ' ')"
            }
            Write-Host "Warte auf das Test-Abbild im Spiegel ($($fake.Tag), mirror-images.yml) ..."
            Start-Sleep -Seconds 30
        }
    }
    if ((Invoke-Native docker @('image','inspect',$fake.LocalRef)).Code -ne 0) {
        Write-Host "Baue $($fake.LocalRef) (postgres + libfaketime) ..."
        # docker-lokal: Bau nur ausserhalb der CI (dort kommt das Abbild fertig aus dem Spiegel, Zweig oben)
        $r = Invoke-Native docker @('build','-q','-f',$fake.Dockerfile,'--build-arg',"BASE=$($fake.Base)",'-t',$fake.LocalRef,
            (Split-Path $fake.Dockerfile))
        if ($r.Code -ne 0) { throw "Bau des Test-Abbilds fehlgeschlagen: $($r.Output -join "`n")" }
    }
    return $fake.LocalRef
}

# --- Teardown ---
if ($Down) {
    Assert-Docker
    if (Get-ContainerId) {
        # -v: das Image deklariert VOLUME, Docker legt dafuer ein namenloses Volume an; `rm -f` liesse es verwaist liegen (Test:
        # scripts/dev/docker_volume_cleanup_test.ps1).
        Invoke-Native docker @('rm','-fv',$Container) | Out-Null
        Write-Host "Container $Container entfernt."
        . (Join-Path $PSScriptRoot 'lib\substrate_reservations.ps1')
        [void](Complete-DbPortDown -Port ([int]$DbPort) -By $Container -Keep:$KeepPortReservation)
    } else {
        Write-Host "Kein Container $Container vorhanden."
    }
    return
}

# --- Container sicherstellen ---
Assert-Docker

$why = if ($Reset) { '-Reset' } elseif ($FakeDate) { "-FakeDate $FakeDate" } elseif (Get-ContainerId -Faked) { 'lief mit verstellter Uhr' } else { '' }
if ($why -and (Get-ContainerId)) {
    Write-Host "Verwerfe Container $Container ($why) ..."
    Invoke-Native docker @('rm','-fv',$Container) | Out-Null
}

if (-not (Get-ContainerId)) {
    $runImage = $Image
    $clock = @()
    if ($FakeDate) {
        $runImage = Get-FaketimeImageRef
        . (Join-Path $PSScriptRoot 'lib\db_test_parallel.ps1')
        $day = [datetime]::ParseExact($FakeDate, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        # Monotone Uhr echt (sonst haengen Waits), libfaketime ohne eigenes Shared Memory (sonst startet der Server mancherorts nicht), echte Datei-Zeiten.
        $clock = @('--label', "$FakeLabel=$FakeDate", '-e', "FAKETIME=$(Get-DbTestFakeOffset -Date $day)",
            '-e', 'FAKETIME_DONT_FAKE_MONOTONIC=1', '-e', 'FAKETIME_DISABLE_SHM=1', '-e', 'NO_FAKE_STAT=1')
    }
    # Port-Reservierung (scripts/lib/substrate_reservations.ps1): ein anderer Halter mit demselben Port scheitert sonst erst im docker run
    . (Join-Path $PSScriptRoot 'lib\substrate_reservations.ps1')
    if (-not (Add-DbPortReservation -By $Container -Port ([int]$DbPort) -InUse @(Get-DockerHostPorts))) {
        throw "DB-Port $DbPort ist belegt oder reserviert -> freien Port holen: .\scripts\reserve_substrate_slot.ps1 -FreeDbPort -By $Container (setzt danach `$env:DBTEST_PG_PORT)."
    }
    Write-Host "Starte $runImage als $Container (127.0.0.1:$DbPort, trust-Auth) ..."
    # docker-lokal: das Abbild wurde eben geladen oder gebaut (Get-FaketimeImageRef), `docker run` holt nichts
    $r = Invoke-Native docker (@('run','-d','--name',$Container,
        '-e','POSTGRES_HOST_AUTH_METHOD=trust') + $clock +
        @('-p',"127.0.0.1:${DbPort}:5432",$runImage))
    # docker-lokal: nur der Meldungstext des Starts oben
    if ($r.Code -ne 0) { throw "docker run fehlgeschlagen: $($r.Output -join "`n")" }
} elseif (-not (Get-ContainerId -RunningOnly)) {
    $r = Invoke-Native docker @('start',$Container)
    if ($r.Code -ne 0) { throw "docker start fehlgeschlagen: $($r.Output -join "`n")" }
}

$ready = $false
for ($i = 0; $i -lt 60; $i++) {
    # -h: der Zwischen-Server von initdb hoert nur am Socket (und liefe bei -FakeDate noch auf echter Uhr).
    $r = Invoke-Native docker @('exec',$Container,'pg_isready','-h','127.0.0.1','-U',$DbUser,'-d','postgres','-q')
    if ($r.Code -eq 0) { $ready = $true; break }
    Start-Sleep -Milliseconds 500
}
if (-not $ready) { throw "Postgres im Container $Container wurde nicht bereit (Timeout)." }

# Ein bestehender Container behaelt den Port seines ersten Starts; passt DBTEST_PG_PORT nicht dazu, scheitert psql
# sonst erst spaeter mit "Connection refused".
$mapped = ((Invoke-Native docker @('port', $Container, '5432/tcp')).Output -join "`n").Trim()
if ($mapped -match ':(\d+)\s*$' -and $Matches[1] -ne [string]$DbPort) {
    throw "Container $Container lauscht auf Port $($Matches[1]), nicht auf $DbPort -> `$env:DBTEST_PG_PORT='$($Matches[1])' setzen (oder -Reset fuer einen neuen Container mit Port $DbPort)."
}

function Get-BuildHash {
    $files = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    # Alle packages/*/db in den Hash -> ein neues Paket bustet den Cache.
    foreach ($pkgDir in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory)) {
        $d = Join-Path $pkgDir.FullName 'db'
        if (-not (Test-Path $d)) { continue }
        Get-ChildItem $d -Filter '*.sql' -File -ErrorAction SilentlyContinue | ForEach-Object { $files.Add($_) }
        Get-ChildItem (Join-Path $d 'migrations') -Filter 'V*.sql' -File -ErrorAction SilentlyContinue | ForEach-Object { $files.Add($_) }
        Get-ChildItem (Join-Path $d 'migrations') -Filter 'R__*.sql' -File -ErrorAction SilentlyContinue | ForEach-Object { $files.Add($_) }
    }
    # Das Skript selbst gehoert in den Hash: CREATE DATABASE (Kodierung/Locale = Prod-Paritaet, install_pg.sh) aendert die Test-DB mit.
    foreach ($rel in 'scripts\bootstrap_test_db.ps1','packages\core\db\util\util_harden_db_security.sql','packages\core\db\util\util_create_core_ro.sql','packages\core\db\util\util_create_context_ro.sql','packages\core\seed\ai_models.json') {
        $p = Join-Path $RepoRoot $rel
        if (Test-Path $p) { $files.Add((Get-Item $p)) }
    }
    # Config lebt in den manifest.json (.config) -> alle Manifeste in den Hash (spiegelt seed_data.sh _seed_package_config).
    Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | ForEach-Object {
        $mf = Join-Path $_.FullName 'manifest.json'
        if (Test-Path $mf) { $files.Add((Get-Item $mf)) }
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($f in ($files | Sort-Object FullName)) {
        $r = $f.FullName.Replace('\','/').Replace("$RepoRoot/", '')
        $h = (Get-FileHash -Algorithm MD5 -LiteralPath $f.FullName).Hash.ToLower()
        [void]$sb.AppendLine("${r}:${h}")
    }
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $bytes = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sb.ToString()))
    return ([System.BitConverter]::ToString($bytes) -replace '-','').ToLower()
}

$currentHash = Get-BuildHash

$env:PGHOST = $DbHost; $env:PGPORT = $DbPort; $env:PGUSER = $DbUser
$env:PGPASSWORD = ''; $env:PGDATABASE = 'postgres'; $env:PGCLIENTENCODING = 'UTF8'
# Selbstpruefung: laedt libfaketime nicht, laeuft der Server auf echter Uhr weiter und der ganze Lauf waere gruen am falschen Tag.
if ($FakeDate) {
    $r = Invoke-Native psql @('--no-psqlrc','-tAc','SELECT current_date')
    $seen = ($r.Output -join '').Trim()
    if ($r.Code -ne 0 -or $seen -ne $FakeDate) { throw "Test-DB meldet '$seen' statt $FakeDate - die verstellte Uhr greift nicht." }
    Write-Host "Server-Uhr verstellt: die Test-DB meldet $seen."
}
$r = Invoke-Native psql @('--no-psqlrc','-tAc',"SELECT 1 FROM pg_database WHERE datname='$DbName'")
$dbExists = ($r.Code -eq 0 -and (($r.Output -join '').Trim() -eq '1'))

$needRebuild = $true
if (-not $Reset -and $dbExists) {
    $r = Invoke-Native psql @('--no-psqlrc','-tAc',"SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname='$DbName'")
    if ($r.Code -eq 0 -and [string]::Equals(($r.Output -join '').Trim(), "$BuildMarker$currentHash", [System.StringComparison]::Ordinal)) { $needRebuild = $false }
}

if (-not $needRebuild) {
    $env:PGDATABASE = $DbName   # Aufrufer erben die Test-DB, nicht 'postgres'
    Write-Host "Test-DB $DbName aktuell (Hash unveraendert) — Reuse."
    Write-Host "Bereit: $Container @ 127.0.0.1:$DbPort, DB $DbName."
    return
}

# --- Rebuild: DROP/CREATE -> Schema (1-3) -> util (4) -> Seed ---
Write-Host "Baue Test-DB $DbName neu (Schema + Config-Seed) ..."

# (1) DROP/CREATE gegen die Maintenance-DB 'postgres'
$env:PGDATABASE = 'postgres'
$maintPath = Join-Path $env:TEMP "dbtest_maint_$PID.sql"
try {
    $maint = @"
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='$DbName' AND pid<>pg_backend_pid();
DROP DATABASE IF EXISTS $DbName;
CREATE DATABASE $DbName ENCODING 'UTF8' LOCALE 'C.UTF-8' TEMPLATE template0;
"@
    [System.IO.File]::WriteAllText($maintPath, $maint, $Utf8NoBom)
    $r = Invoke-Native psql @('--no-psqlrc','-v','ON_ERROR_STOP=1','-f',$maintPath)
    if ($r.Code -ne 0) { throw "Neuanlage der Test-DB (DROP/CREATE) fehlgeschlagen:$($r.Output -join "`n")" }
} finally {
    Remove-Item $maintPath -Force -ErrorAction SilentlyContinue
}

# (2) Phasen 1-3 (Baseline-Inits -> V__ -> R__) via db_apply.
#     Core zuerst, dann jedes Nicht-Core-Paket alphabetisch: so existieren alle Core-Tabellen vor den
#     paket-R__-Functions (kein check_function_bodies-Bruch). Ledger-Eigentum leitet db_apply aus dem Pfad ab.
#     Nur Globs aufnehmen, die wirklich Dateien matchen (ein Paket ohne V/R steht nicht in -Migrations/-Repeatable).
$applyFiles = [System.Collections.ArrayList]@('packages\core\db\*.sql')
$applyMigs  = [System.Collections.ArrayList]@('packages\core\db\migrations')
$applyReps  = [System.Collections.ArrayList]@('packages\core\db\migrations\R__*.sql')
foreach ($pkgDir in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | Where-Object { $_.Name -ne 'core' } | Sort-Object Name)) {
    $n   = $pkgDir.Name
    $dbd = Join-Path $pkgDir.FullName 'db'
    if (-not (Test-Path $dbd)) { continue }
    if (Get-ChildItem $dbd -Filter '*.sql' -File -ErrorAction SilentlyContinue) { [void]$applyFiles.Add("packages\$n\db\*.sql") }
    $migd = Join-Path $dbd 'migrations'
    if (Get-ChildItem $migd -Filter 'V*.sql'   -File -ErrorAction SilentlyContinue) { [void]$applyMigs.Add("packages\$n\db\migrations") }
    if (Get-ChildItem $migd -Filter 'R__*.sql' -File -ErrorAction SilentlyContinue) { [void]$applyReps.Add("packages\$n\db\migrations\R__*.sql") }
}
& "$PSScriptRoot\db_apply.ps1" -File $applyFiles.ToArray() -Migrations $applyMigs.ToArray() -Repeatable $applyReps.ToArray()

# (3) Phase 4: util-Haertung + Read-Only-Rollen (nach den R__-Views/Functions)
& "$PSScriptRoot\db_apply.ps1" -File 'packages\core\db\util\util_harden_db_security.sql','packages\core\db\util\util_create_core_ro.sql','packages\core\db\util\util_create_context_ro.sql'

# (3b) Per-Paket-Rollen + Isolation (D10): fuer jedes Nicht-Core-Paket die engen <pkg>_rw/<pkg>_ro
#      (schema-scoped) + das core_ro-Lesefenster auf <pkg> — nach allen Paket-Objekten (P10) und nach
#      util_create_core_ro. Spiegelt apply_schema.sh Phase 4.
$rolesPath = Join-Path $env:TEMP "dbtest_roles_$PID.sql"
try {
    $roleTpl = @'
DO $$ DECLARE r jsonb; BEGIN
  r := core.fn_provision_package_roles(jsonb_build_object('package','__PKG__'));
  IF NOT (r->>'ok')::bool THEN RAISE EXCEPTION 'fn_provision_package_roles(__PKG__) failed: %', r; END IF;
END $$;
'@
    $roleBlocks = New-Object System.Collections.Generic.List[string]
    foreach ($pkgDir in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | Where-Object { $_.Name -ne 'core' } | Sort-Object Name)) {
        if (-not (Test-Path (Join-Path $pkgDir.FullName 'manifest.json'))) { continue }
        $roleBlocks.Add($roleTpl.Replace('__PKG__', $pkgDir.Name))
    }
    $rolesSql = "\set ON_ERROR_STOP on`n" + ($roleBlocks -join "`n")
    [System.IO.File]::WriteAllText($rolesPath, $rolesSql, $Utf8NoBom)
    $env:PGDATABASE = $DbName
    $r = Invoke-Native psql @('--no-psqlrc','-v','ON_ERROR_STOP=1','-f',$rolesPath)
    if ($r.Code -ne 0) { throw "Paket-Rollen-Provisioning fehlgeschlagen: $($r.Output -join "`n")" }
} finally {
    Remove-Item $rolesPath -Force -ErrorAction SilentlyContinue
}

# (4) Config-Store-Seed (ai_models zuerst: der core.config-Modell-Trigger referenziert model_key).
#     Pure-SQL-UPSERT mit derselben Semantik wie seed_data.sh _seed_ai_models/_seed_package_config;
#     core.config ueber dieselbe fn core.fn_config_seed wie der Installer (conffile-Regel an einer Stelle).
$aiJson  = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\seed\ai_models.json'), $Utf8NoBom)
# Flach in {category,key,value,description,summary,package}-Zeilen ueber alle Manifeste (.config-Bloecke).
$cfgRows = New-Object System.Collections.ArrayList
foreach ($pkgDir in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory)) {
    $mfPath = Join-Path $pkgDir.FullName 'manifest.json'
    if (-not (Test-Path $mfPath)) { continue }
    $mf = [System.IO.File]::ReadAllText($mfPath, $Utf8NoBom) | ConvertFrom-Json
    if ($null -eq $mf.config) { continue }
    foreach ($cat in $mf.config.PSObject.Properties) {
        if ($cat.Name -eq '_comment') { continue }
        foreach ($k in $cat.Value.PSObject.Properties) {
            if ($k.Name -eq '_comment') { continue }
            # type/minimum/maximum/managed_by: fehlend -> '' -> fn_config_seed-Default (wie seed_data.sh)
            [void]$cfgRows.Add([ordered]@{ category = $cat.Name; key = $k.Name; value = [string]$k.Value.value; description = [string]$k.Value.description; summary = [string]$k.Value.summary; package = $mf.name
                type = [string]$k.Value.type; minimum = [string]$k.Value.minimum; maximum = [string]$k.Value.maximum; managed_by = [string]$k.Value.managed_by })
        }
    }
}
$cfgJson = ConvertTo-Json -InputObject @($cfgRows) -Depth 6 -Compress
$seedPath = Join-Path $env:TEMP "dbtest_seed_$PID.sql"
try {
    $seedSql = @"
\set ON_ERROR_STOP on
BEGIN;
INSERT INTO agent.ai_models (model_key, provider, n8n_model_id, selector_index, mode, pricing_usd_per_mtok)
SELECT e->>'model_key', e->>'provider', e->>'n8n_model_id', (e->>'selector_index')::int, e->>'mode', NULLIF(e->'pricing_usd_per_mtok', 'null'::jsonb)
FROM jsonb_array_elements(`$__boot_ai__`$$aiJson`$__boot_ai__`$::jsonb) e
ON CONFLICT (model_key) DO UPDATE SET provider=EXCLUDED.provider, n8n_model_id=EXCLUDED.n8n_model_id, selector_index=EXCLUDED.selector_index, mode=EXCLUDED.mode, pricing_usd_per_mtok=EXCLUDED.pricing_usd_per_mtok;
SELECT core.fn_config_seed(e)
FROM jsonb_array_elements(`$__boot_cfg__`$$cfgJson`$__boot_cfg__`$::jsonb) e;
COMMIT;
"@
    [System.IO.File]::WriteAllText($seedPath, $seedSql, $Utf8NoBom)
    $env:PGDATABASE = $DbName
    $r = Invoke-Native psql @('--no-psqlrc','-v','ON_ERROR_STOP=1','-f',$seedPath)
    if ($r.Code -ne 0) { throw "Config-Store-Seed (ai_models/config) fehlgeschlagen: $($r.Output -join "`n")" }
} finally {
    Remove-Item $seedPath -Force -ErrorAction SilentlyContinue
}

# Erst nach dem vollstaendigen Bau: ein abgebrochener Lauf hinterlaesst keinen Vermerk und wird beim naechsten Mal neu gebaut.
$env:PGDATABASE = 'postgres'
$r = Invoke-Native psql @('--no-psqlrc','-v','ON_ERROR_STOP=1','-c',"COMMENT ON DATABASE $DbName IS '$BuildMarker$currentHash'")
if ($r.Code -ne 0) { throw "Bau-Stand liess sich nicht an der Test-DB vermerken: $($r.Output -join "`n")" }
$env:PGDATABASE = $DbName   # Aufrufer erben die Test-DB, nicht 'postgres'

Write-Host "Test-DB $DbName gebaut. Bereit: $Container @ 127.0.0.1:$DbPort."
