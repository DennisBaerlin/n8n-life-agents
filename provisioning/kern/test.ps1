#Requires -Version 7.6
# provisioning/kern/test.ps1: Tests des Dienstes provisioning/kern (Laufzeit ohne n8n) in einem Wegwerf-Container (node:24-alpine).
# Der Container teilt das Netz der Test-Datenbank ($env:DBTEST_CONTAINER, aufgebaut von scripts/bootstrap_test_db.ps1):
# PostgreSQL liegt darin auf 127.0.0.1:5432, die Attrappen für Claude und Telegram startet der Test selbst.
# Das Repo ist nur lesbar eingehängt; provisioning/kern wird in den Container kopiert, dort holt npm den PostgreSQL-Treiber.
# Usage:
#   $env:DBTEST_CONTAINER='<name>'; $env:DBTEST_PG_PORT='<port>'; .\scripts\bootstrap_test_db.ps1; .\provisioning\kern\test.ps1
# Exit: 0 = alle Tests grün; sonst der Exit-Code von node --test bzw. throw (Container der Test-Datenbank läuft nicht).

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$Container = if ($env:DBTEST_CONTAINER) { $env:DBTEST_CONTAINER } else { 'lifeagents-dbtest' }
if (-not (docker ps --filter "name=^$Container$" --format '{{.Names}}')) {
    throw "Test-Datenbank '$Container' läuft nicht. Zuerst: .\scripts\bootstrap_test_db.ps1"
}

$inner = 'cp -r /repo/provisioning/kern /tmp/kern && cd /tmp/kern && npm ci --no-audit --no-fund --silent && node --test --test-concurrency=1'
docker run --rm --network "container:$Container" -v "${RepoRoot}:/repo:ro" node:24-alpine sh -c $inner
exit $LASTEXITCODE
