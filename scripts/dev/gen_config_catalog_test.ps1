#Requires -Version 7.6
# Test von scripts/gen_config_catalog.ps1: Wegwerf-Baum mit einem Manifest (drei Keys) und einer Lese-Stelle je Key.
# Gruen: die erzeugte Uebersicht enthaelt je Key Standard, Typ samt Grenzen, Kurztext und Leser; -Verify auf dem frischen Stand
# ist 0, nach einer Manifest-Aenderung ohne Neuerzeugen 1; zweimal erzeugt ist byte-gleich. Ein Paket im Dienst kern nennt auch fuer
# Zeitplan und Modell seine .ts-Datei.
# Aufruf: .\scripts\dev\gen_config_catalog_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$gen = (Resolve-Path (Join-Path $PSScriptRoot '..\gen_config_catalog.ps1')).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$ps = (Get-Process -Id $PID).Path
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:fails++ }
}

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('gcc_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    foreach ($d in @('packages\finance\db\migrations', 'packages\finance\workflows', 'docs')) { New-Item -ItemType Directory -Force (Join-Path $dir $d) | Out-Null }
    $mf = '{ "name": "finance", "config": { "advisor": { "window": { "value": "60", "type": "integer", "minimum": 1, "maximum": 120, "summary": "Fenster in Monaten." }, ' +
          '"mode": { "value": "a|b", "summary": "Art." } }, "schedule": { "x": { "value": "0 6 * * *", "summary": "Plan." } } } }'
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\manifest.json'), $mf, $u8)
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\db\migrations\R__fn_x.sql'),
        "v := core.fn_config_require('finance','advisor','window')::int;`nw := core.fn_config_require('finance','advisor','mode');", $u8)
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\workflows\a-agent.finance.x.json'), '{ "name": "agent.finance.x", "nodes": [] }', $u8)
    $out = Join-Path $dir 'docs\config_catalog.md'

    & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir | Out-Null
    Check 'erzeugt ohne Fehler' ($LASTEXITCODE -eq 0) "Exit $LASTEXITCODE"
    $text = if (Test-Path $out) { [System.IO.File]::ReadAllText($out, $u8) } else { '' }
    Check 'Zeile mit Standard, Grenzen, Kurztext, Leser' ($text.Contains('| `window` | `60` | integer 1..120 | Fenster in Monaten. | packages/finance/db/migrations/R__fn_x.sql |')) $text
    Check 'senkrechter Strich im Wert maskiert' ($text.Contains('| `mode` | `a\|b` | text | Art. |')) $text
    Check 'Zeitplan als Bau-Platzhalter' ($text.Contains('| `x` | `0 6 * * *` | text | Plan. | Bau-Platzhalter im Cron-Workflow |')) $text
    Check 'Kopf: generiert, nie hand-editieren' ($text.Contains('GENERIERT') -and $text.Contains('nie hand-editieren')) ''

    & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir -Verify | Out-Null
    Check '-Verify auf frischem Stand = 0' ($LASTEXITCODE -eq 0) "Exit $LASTEXITCODE"
    $first = [System.IO.File]::ReadAllBytes($out)
    & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir | Out-Null
    Check 'deterministisch (byte-gleich)' ([Convert]::ToBase64String($first) -eq [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($out))) ''

    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\manifest.json'), $mf.Replace('"60"', '"61"'), $u8)
    & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir -Verify | Out-Null
    Check '-Verify nach Manifest-Aenderung = 1' ($LASTEXITCODE -eq 1) "Exit $LASTEXITCODE"

    New-Item -ItemType Directory -Force (Join-Path $dir 'packages\finance\kern\crons') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\kern\crons\x.ts'),
        "export default defineCron({ scheduleKey: 'x', run: (ctx) => modelId(ctx.db.as('host'), 'finance', 'small') });", $u8)
    $model = '"model": { "small": { "value": "m", "summary": "Klein." }, "big": { "value": "m", "summary": "Gross." } }, "schedule"'
    foreach ($c in @(@{ rt = 'kern'; plan = 'packages/finance/kern/crons/x.ts'; small = 'packages/finance/kern/crons/x.ts'; big = '-' }   # lint-ignore: erfundener Pfad
                     @{ rt = 'n8n'; plan = 'Bau-Platzhalter im Cron-Workflow'; small = 'Modell-Knoten (config_test 4b)'; big = 'Modell-Knoten (config_test 4b)' })) {
        [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\manifest.json'), $mf.Replace('"config"', "`"runtime`": `"$($c.rt)`", `"config`"").Replace('"schedule"', $model), $u8)
        & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir | Out-Null
        $text = [System.IO.File]::ReadAllText($out, $u8)
        Check "runtime $($c.rt): Leser von Zeitplan und Modell" ($text.Contains("| Plan. | $($c.plan) |") -and $text.Contains("| Klein. | $($c.small) |") -and $text.Contains("| Gross. | $($c.big) |")) $text
    }
} finally { Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue }

if ($fails -eq 0) { Write-Host 'PASS gen_config_catalog_test' -ForegroundColor Green } else { Write-Host "gen_config_catalog_test: $fails rot" -ForegroundColor Red }
exit $fails
