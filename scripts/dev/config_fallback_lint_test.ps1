#Requires -Version 7.6
# Test von scripts/config_fallback_lint.ps1: je Fall ein Wegwerf-Baum (Manifest, eine SQL-Datei, ein Workflow, ein Shell-Skript,
# Allowlist). Gruen: jede Einstellung ueber fn_config_require bzw. Ausdruck ohne Rueckfall gelesen, jeder Manifest-Key hat einen Leser.
# Rot: Rueckfall im Code (auch gleich dem Manifest), fn_config_get ohne begruendeten Eintrag, Key ohne Manifest-Zeile, falsches
# Paket, Manifest-Key ohne Leser, unpassender, veralteter oder falsch gezaehlter Allowlist-Eintrag. -Ts = Paket im Dienst kern: eine .ts-Datei
# statt des Workflows.
# Aufruf: .\scripts\dev\config_fallback_lint_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = (Resolve-Path (Join-Path $PSScriptRoot '..\config_fallback_lint.ps1')).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$ps = (Get-Process -Id $PID).Path
$fails = 0

$manifest = @'
{ "name": "finance", "config": {
  "advisor": { "window": { "value": "60" }, "buffer": { "value": "0.10" } },
  "feature": { "gate": { "value": "true" } },
  "cron_enable": { "remind": { "value": "true" } },
  "schedule": { "remind": { "value": "0 6 * * *" } },
  "general": { "tag": { "value": "" }, "voice": { "value": "a" } },
  "finance": { "fee_eur": { "value": "500" } } } }
'@
$goodSql = @'
-- COALESCE(core.fn_config_get('finance','advisor','window'), '99') steht hier nur im Kommentar
v := core.fn_config_require('finance', 'advisor', 'window')::int;
w := core.fn_config_require('finance','advisor','buffer')::numeric;
x := finance.fn_config_eur_in_currency('fee_eur', v_cur, v_day);
SELECT COALESCE(core.fn_config_get('finance','cron_enable','remind') = 'true', false);
'@
$goodQuery = "SELECT core.fn_config_require('finance','feature','gate') = 'true' AS gate_on"
$goodExpr = "={{ `$('Load Config').item.json.general.voice }}"
$goodShell = "v=`"`$(psql -tAc `"SELECT core.fn_config_get('finance','general','tag')`")`""

# Run-Case <name> <erwartete Fehler> ... <Teil der Meldung>
function Run-Case([string]$Name, [int]$Want, [string]$Sql = $goodSql, [string]$Query = $goodQuery, [string]$Expr = $goodExpr,
    [string]$Shell = $goodShell, [string]$Allow = '', [string]$Says = '', [string]$Ts = '', [string]$Runtime = 'kern', [switch]$NoWorkflow) {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('cfl_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        foreach ($d in @('packages\finance\db\migrations', 'packages\finance\workflows', 'scripts\build', 'provisioning\lib')) { New-Item -ItemType Directory -Force (Join-Path $dir $d) | Out-Null }
        $mf = if ($Ts) { $manifest.Replace('"name": "finance",', "`"name`": `"finance`", `"runtime`": `"$Runtime`",") } else { $manifest }
        [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\manifest.json'), $mf, $u8)
        [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\db\migrations\R__fn_x.sql'), $Sql, $u8)
        # Eingefrorene Migrationen zaehlen nicht, auch mit Rueckfall.
        [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\db\migrations\V001__old.sql'), "SELECT COALESCE(core.fn_config_get('finance','advisor','window'), '1');", $u8)
        $wf = [ordered]@{ name = 'agent.finance.x'; nodes = @(
                [ordered]@{ name = 'Read'; type = 'n8n-nodes-base.postgres'; parameters = [ordered]@{ query = $Query; options = [ordered]@{ v = $Expr } } }
                [ordered]@{ name = 'Doc'; type = 'n8n-nodes-base.stickyNote'; parameters = [ordered]@{ content = "core.fn_config_get(finance,x,y)" } }) }
        if ($Ts) {
            $wf.nodes = @()
            New-Item -ItemType Directory -Force (Join-Path $dir 'packages\finance\kern\crons') | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\kern\crons\x.ts'), $Ts, $u8)
        }
        if (-not $NoWorkflow) { [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\workflows\a-agent.finance.x.json'), (ConvertTo-Json -InputObject $wf -Depth 10), $u8) }
        [System.IO.File]::WriteAllText((Join-Path $dir 'provisioning\lib\x.sh'), $Shell, $u8)
        [System.IO.File]::WriteAllText((Join-Path $dir 'scripts\build\config_fallback_allowlist.json'), "{ `"allow`": [ $Allow ] }", $u8)
        $out = (& $ps -NoProfile -ExecutionPolicy Bypass -File $lint -Root $dir | Out-String)
        $code = $LASTEXITCODE
        if ($code -eq $Want -and (-not $Says -or $out.Contains($Says))) { Write-Host "  [PASS] $Name" }
        else { Write-Host "  [FAIL] $Name (erwartet $Want Fehler '$Says', war $code): $out" -ForegroundColor Red; $script:fails++ }
    } finally { Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue }
}
function Entry([string]$Where, [string]$Read, [string]$Fallback, [string]$Reason, [int]$Count = 1) {
    return "{ `"where`": `"$Where`", `"read`": `"$Read`", `"fallback`": `"$Fallback`", `"count`": $Count, `"reason`": `"$Reason`" }"
}
$sqlWhere = 'packages/finance/db/migrations/R__fn_x.sql'   # Wegwerf-Baum, lint-ignore
$mfWhere = 'packages/finance/manifest.json'

Run-Case 'alle Leser ohne Rueckfall, jeder Key gelesen' 0
# R1 kein Rueckfall
$sameSql = $goodSql -replace "v := core.fn_config_require\('finance', 'advisor', 'window'\)::int;", "v := COALESCE(NULLIF(core.fn_config_get('finance','advisor','window'), '')::int, 60);"
Run-Case 'Rueckfall gleich dem Manifest ist rot' 1 -Sql $sameSql -Says "advisor.window Rueckfall '60'"
Run-Case 'cron_enable fail-closed bleibt erlaubt' 0 -Sql ($goodSql + "`nSELECT COALESCE(core.fn_config_get('finance','cron_enable','remind'), 'false');")
Run-Case 'Rueckfall ueber Variable ist rot' 1 -Sql ($goodSql + "`nv_w := core.fn_config_require('finance','advisor','window')::int;`nRETURN COALESCE(v_w, 12);") -Says "advisor.window Rueckfall '12'"
Run-Case 'Workflow-SQL mit Rueckfall ist rot' 1 -Query "SELECT COALESCE((SELECT value FROM core.config WHERE category='feature' AND key='gate'),'true') AS gate_on" -Says "agent.finance.x / Read: feature.gate Rueckfall 'true'"
Run-Case 'Ausdrucks-Rueckfall ist rot' 1 -Expr "={{ `$('L').item.json.general.voice || 'a' }}" -Says "general.voice Rueckfall 'a'"
Run-Case 'Rueckfall eines spaeteren Befehls zaehlt nicht' 0 -Sql ($goodSql + "`nIF core.fn_config_require('finance','advisor','window')::int > 5 THEN x := 1; END IF;`nSELECT 1 INTO v_cnt;`nRETURN COALESCE(v_cnt, 60);")
# R2 Pflicht-Getter
$getNoFb = $goodSql + "`nIF core.fn_config_get('finance','feature','gate') IS DISTINCT FROM 'true' THEN"
Run-Case 'fn_config_get ohne Rueckfall braucht Eintrag' 1 -Sql $getNoFb -Says 'fn_config_require'
Run-Case 'begruendete Ausnahme none:' 0 -Sql $getNoFb -Allow (Entry $sqlWhere 'feature.gate' '-' 'none: fail-closed')
Run-Case 'failclosed: mit Rueckfall false' 0 -Sql ($goodSql + "`nSELECT COALESCE(core.fn_config_get('finance','feature','gate'), 'false');") -Allow (Entry $sqlWhere 'feature.gate' 'false' 'failclosed: fehlend = aus')
Run-Case 'failclosed: mit Rueckfall true ist rot' 1 -Sql ($goodSql + "`nSELECT COALESCE(core.fn_config_get('finance','feature','gate'), 'true');") -Allow (Entry $sqlWhere 'feature.gate' 'true' 'failclosed: fehlend = aus') -Says 'braucht reason'
Run-Case 'differs: gibt es nicht mehr' 1 -Sql ($goodSql + "`nSELECT COALESCE(core.fn_config_get('finance','feature','gate'), 'true');") -Allow (Entry $sqlWhere 'feature.gate' 'true' 'differs: alt') -Says 'braucht reason'
Run-Case 'optional: fuer Merkmal eines Pakets' 0 -Sql ($goodSql + "`nSELECT COALESCE(core.fn_config_get(v_pkg,'feature','gate'), 'false') = 'true';") -Allow (Entry $sqlWhere 'feature.gate' 'false' 'optional: nur ein Paket deklariert es')
Run-Case 'debt: haelt einen Bestands-Rueckfall' 0 -Sql $sameSql -Allow (Entry $sqlWhere 'advisor.window' '60' 'debt: Umbau')
Run-Case 'nicht lesbarer Schluessel wird gemeldet' 1 -Sql ($goodSql + "`nSELECT value INTO v FROM core.config WHERE category = v_cat;") -Says 'core.config.*.*'
# R3 Key existiert
Run-Case 'fn_config_require mit unbekanntem Key' 1 -Sql ($goodSql + "`nv := core.fn_config_require('finance','advisor','windwo');") -Says 'steht in keinem Manifest'
Run-Case 'falsches Paket' 1 -Sql ($goodSql + "`nv := core.fn_config_require('core','advisor','window');") -Says "liest Paket 'core'"
# R4 rueckwaerts
Run-Case 'Manifest-Key ohne Leser' 1 -Expr '={{ 1 }}' -Says 'general.voice hat keinen Leser'
Run-Case 'Shell-Leser zaehlt' 1 -Shell 'echo nichts' -Says 'general.tag hat keinen Leser'
Run-Case 'unread: haelt einen Key ohne Leser' 0 -Expr '={{ 1 }}' -Allow (Entry $mfWhere 'general.voice' '-' 'unread: nur fuer die Anzeige')
Run-Case 'unread: an einer Lese-Stelle ist rot' 1 -Sql $getNoFb -Allow (Entry $sqlWhere 'feature.gate' '-' 'unread: falsch') -Says 'braucht reason'
# Paket im Dienst kern
$kernSql = $goodSql -replace "SELECT COALESCE\(core\.fn_config_get\('finance','cron_enable','remind'\).*", ''
$goodTs = @'
// COALESCE(core.fn_config_get('finance','feature','gate'), 'x') steht hier nur im Kommentar
export default defineCron({ scheduleKey: 'remind', enableKey: 'remind', run: (ctx) => ctx.db.as('host').one(
  `SELECT core.fn_config_require('finance', 'feature', 'gate') AS gate, core.fn_config_require('finance', 'general', 'voice') AS voice`) });
'@
Run-Case 'Dienst: SQL-Text und enableKey sind Leser' 0 -Sql $kernSql -Ts $goodTs
Run-Case 'Dienst ohne einen einzigen Ablauf ist gruen' 0 -Sql $kernSql -Ts $goodTs -NoWorkflow
Run-Case 'weder Ablauf noch Dienst-Quelle: Scan tot' 3 -NoWorkflow -Says 'Scan tot'
Run-Case 'Zwilling eines Pakets in n8n ist kein Leser' 3 -Sql $kernSql -Ts $goodTs -Runtime 'n8n' -Says 'cron_enable.remind hat keinen Leser'
Run-Case 'Dienst: Rueckfall im SQL-Text ist rot' 1 -Sql $kernSql -Ts $goodTs.Replace("core.fn_config_require('finance', 'general', 'voice')", "COALESCE(core.fn_config_get('finance', 'general', 'voice'), 'a')") -Says "packages/finance/kern/crons/x.ts: general.voice Rueckfall 'a'"   # lint-ignore: erfundener Pfad
Run-Case 'Dienst: enableKey ohne Manifest-Zeile' 2 -Sql $kernSql -Ts $goodTs.Replace("enableKey: 'remind'", "enableKey: 'remnid'") -Says 'cron_enable.remnid steht in keinem Manifest'
# Allowlist-Pflege
Run-Case 'veralteter Eintrag' 1 -Allow (Entry $sqlWhere 'feature.gate' '-' 'none: fail-closed') -Says 'allowlist-ORPHAN'
Run-Case 'debt: ohne Fund ist verwaist' 1 -Allow (Entry $sqlWhere 'advisor.window' '60' 'debt: Umbau') -Says 'allowlist-ORPHAN'
Run-Case 'zweite Stelle mit gleichem Schluessel' 1 -Sql ($getNoFb + "`nIF core.fn_config_get('finance','feature','gate') IS DISTINCT FROM 'true' THEN") -Allow (Entry $sqlWhere 'feature.gate' '-' 'none: fail-closed') -Says '2x gefunden'

if ($fails -eq 0) { Write-Host 'PASS config_fallback_lint_test' -ForegroundColor Green } else { Write-Host "config_fallback_lint_test: $fails rot" -ForegroundColor Red }
exit $fails
