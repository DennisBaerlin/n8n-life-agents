#Requires -Version 7.6
# provisioning/kern/test.ps1: Typprüfung und Tests des Kerns (provisioning/kern, packages/*/kern) in einem Wegwerf-Container.
# Der Container teilt das Netz der Test-Datenbank ($env:DBTEST_CONTAINER, aufgebaut von scripts/bootstrap_test_db.ps1): PostgreSQL liegt
# darin auf 127.0.0.1:5432, die Attrappen für Claude und Telegram startet der Test selbst. Das Repo ist nur lesbar eingehängt und wird
# zuerst nach /work kopiert: Aus dem eingehängten Ordner braucht ein Dienst-Start unter Last mehr als die 20 s der Tests. Die Module liegen in
# /node_modules, Node findet sie von /work aus durch die Suche nach oben. Kein Aufruf an ein echtes Modell oder an Telegram.
# Das Abbild ist die Stufe "node" aus master.Dockerfile (mit npm, im Spiegel der CI). Nicht Alpine: typescript bringt je Plattform ein eigenes
# Programm mit, ohne Fassung für musl.
# Usage:
#   $env:DBTEST_CONTAINER='<name>'; $env:DBTEST_PG_PORT='<port>'; .\scripts\bootstrap_test_db.ps1
#   .\provisioning\kern\test.ps1                      # Typprüfung, dann alle Tests; ein Typfehler beendet den Lauf
#   .\provisioning\kern\test.ps1 -Check               # nur die Typprüfung
#   .\provisioning\kern\test.ps1 -Only db,cases       # nur Test-Dateien, deren Name eines der Muster enthält (* erlaubt); Typfehler werden
#                                                     # je Datei gezählt und halten den Lauf nicht auf
#   .\provisioning\kern\test.ps1 -Only cases -Name 'falsches Werkzeug'   # davon nur Tests, deren Titel auf den regulären Ausdruck passt
#   .\provisioning\kern\test.ps1 -Part 1/4            # Typprüfung und ein Teil aller Test-Dateien (GitHub, Job kern in free-gates.yml); ein
#                                                     # Typfehler beendet jeden Teil
# Umgebung: DBTEST_PG_DATABASE (Vorlage für die Klone, Standard lifeagents_dbtest).
# Exit: 0 = alles grün; 2 = kein Test passt auf -Only; 97 = Kopieren oder npm ci (drei Versuche) gescheitert; sonst der Code von tsc bzw. node --test;
#       throw = die Test-Datenbank läuft nicht, das Abbild fehlt, -Part ist kein k/n oder steht neben -Only oder -Check.
param([string[]]$Only, [string]$Name, [switch]$Check, [string]$Part)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# Teil k von n: die größte Datei zuerst in den bisher kleinsten Teil. Jeder Teil rechnet die ganze Aufteilung, darum liegt jede Datei,
# auch eine neue, in genau einem.
function Get-TestPart([System.IO.FileInfo[]]$Files, [string]$Part) {
    $m = [regex]::Match($Part, '^([1-9][0-9]?)/([1-9][0-9]?)$')
    if (-not $m.Success -or [int]$m.Groups[1].Value -gt [int]$m.Groups[2].Value) { throw "-Part erwartet k/n mit k von 1 bis n, nicht '$Part'" }
    $sizes = [long[]]::new([int]$m.Groups[2].Value)
    foreach ($f in ($Files | Sort-Object @{ Expression = 'Length'; Descending = $true }, Name)) {
        $at = [array]::IndexOf($sizes, [long]($sizes | Measure-Object -Minimum).Minimum)
        $sizes[$at] += $f.Length
        if ($at -eq [int]$m.Groups[1].Value - 1) { $f }
    }
}

$parted = $PSBoundParameters.ContainsKey('Part')
if ($parted -and ($Only -or $Check)) { throw '-Part geht nicht zusammen mit -Only oder -Check' }
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$Container = if ($env:DBTEST_CONTAINER) { $env:DBTEST_CONTAINER } else { 'lifeagents-dbtest' }
$Template = if ($env:DBTEST_PG_DATABASE) { $env:DBTEST_PG_DATABASE } else { 'lifeagents_dbtest' }
if (-not $Check -and -not (docker ps --filter "name=^$Container$" --format '{{.Names}}')) {
    throw "Test-Datenbank '$Container' läuft nicht. Zuerst: .\scripts\bootstrap_test_db.ps1"
}

# pwsh -File liefert "a,b" als ein Element.
$patterns = @($Only | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$testRoot = Join-Path $PSScriptRoot 'test'
$files = @(Get-ChildItem -LiteralPath $testRoot -Filter '*.test.ts' -File | Where-Object {
        $file = $_.Name
        $patterns.Count -eq 0 -or @($patterns | Where-Object { $file -like "*$_*" }).Count -gt 0
    })
if ($parted) { $files = @(Get-TestPart $files $Part) }
$files = @($files.Name | Sort-Object)
if (-not $Check -and $files.Count -eq 0) {
    Write-Host "Kein Test in provisioning/kern/test passt auf: $($patterns -join ', ')" -ForegroundColor Red
    exit 2
}

$dockerfile = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning/compose/master.Dockerfile'))
$image = [regex]::Match($dockerfile, '(?m)^FROM (node:24-bookworm-slim@sha256:[0-9a-f]{64}) AS node\r?$').Groups[1].Value
if (-not $image) { throw 'Stufe "node" (node:24-bookworm-slim mit Digest) in provisioning/compose/master.Dockerfile nicht gefunden' }
. (Join-Path $RepoRoot 'scripts/lib/ci_retry.ps1')
Install-DockerImage $image

$run = [guid]::NewGuid().ToString('n').Substring(0, 8)
$inner = @'
set -u
mkdir /work && tar -C /repo --exclude=./.git --exclude=./.claude --exclude=./.local -cf /tmp/repo.tar . && tar -C /work -xf /tmp/repo.tar && rm /tmp/repo.tar || exit 97
cp /work/provisioning/kern/package.json /work/provisioning/kern/package-lock.json / && cd / || exit 97
try=1
until npm ci --ignore-scripts --no-audit --no-fund --loglevel=error; do
  [ "$try" -ge 3 ] && exit 97
  try=$((try + 1)); sleep 5
done
cd /work/provisioning/kern
/node_modules/.bin/tsc -p . --noEmit --pretty false > /tmp/tsc.txt 2>&1
rc=$?
if [ "$rc" -ne 0 ] && [ -n "$KERN_ONLY" ]; then
  echo "tsc: Fehler je Datei (halten einen Lauf mit -Only nicht auf)"
  sed -n 's/^\([^( ][^(]*\)([0-9]*,[0-9]*): error .*/\1/p' /tmp/tsc.txt | sort | uniq -c
elif [ "$rc" -ne 0 ]; then
  cat /tmp/tsc.txt; exit "$rc"
else
  echo "tsc: keine Fehler"
fi
[ -n "$KERN_CHECK" ] && exit "$rc"
cd test
exec node --test --test-concurrency=2 --test-timeout=240000 "$@"
'@ -replace "`r", ''

$dockerArgs = @('run', '--rm', '--name', "kern-test-$run", '--memory', '768m',
    '-v', "${RepoRoot}:/repo:ro", '-e', 'KERN_REPO=/work', '-e', 'npm_config_update_notifier=false', '-e', "KERN_TEST_RUN=$run", '-e', "KERN_PG_TEMPLATE=$Template",
    '-e', "KERN_ONLY=$($patterns -join ',')", '-e', "KERN_CHECK=$(if ($Check) { '1' })")
if (-not $Check) { $dockerArgs += @('--network', "container:$Container") }
$nodeArgs = @(if ($Name) { "--test-name-pattern=$Name" }) + $files
try {
    docker @dockerArgs $image sh -c $inner sh @nodeArgs
    $code = $LASTEXITCODE
} finally {
    # Klone eines abgebrochenen Laufs; ein sauberer Lauf hat seine schon gelöscht.
    if (-not $Check) {
        $left = @(docker exec $Container psql -U postgres -d postgres -Atc "SELECT datname FROM pg_database WHERE datname LIKE 'kern\_t\_$run\_%'")
        foreach ($db in $left) { if ($db) { docker exec $Container psql -q -U postgres -d postgres -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" } }
    }
}
exit $code
