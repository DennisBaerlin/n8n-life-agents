#Requires -Version 7.6
# Selbsttest der Datums-Platzhalter {{date:<offset>[@<tag>]}} (Grammatik: scripts/lib/date_placeholder.ps1). Kein Substrat, keine Kosten.
# Dieselben Pruefwerte (tests/util/date_placeholder_vectors.json, u. a. Monats- und Jahreswechsel) laufen gegen die PowerShell-Seite
# und gegen den JS-Zwilling in tests/mock_llm/server.js (node lokal, sonst Docker-Image des workflow_lint).
# Prueft ausserdem die Erkennung fester Daten in Fall-Dateien (Get-FixedDateFinding), den Bezugstag aus dem Substrat-State und dass
# tests/mock_*/server.js keine Nachbardatei laedt.
# Usage:  .\scripts\dev\date_placeholder_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
. (Join-Path $PSScriptRoot '..\lib\date_placeholder.ps1')
. (Join-Path $PSScriptRoot '..\lib\version_pins.ps1')
$nodeImage = "node:$((Get-RuntimePins $repo).Node)-alpine"
$vec = [System.IO.File]::ReadAllText((Join-Path $repo 'tests\util\date_placeholder_vectors.json'), $Utf8NoBom) | ConvertFrom-Json
$failed = 0
function Assert-That([bool]$Cond, [string]$Name) {
    if ($Cond) { Write-Host "  [PASS] $Name" -ForegroundColor Green } else { Write-Host "  [FAIL] $Name" -ForegroundColor Red; $script:failed++ }
}
function ConvertTo-Day([string]$s) { [datetime]::ParseExact($s, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }

Write-Host "PowerShell"
foreach ($x in @($vec.vectors)) {
    $got = Resolve-DatePlaceholder -Text "{{date:$($x.expr)}}" -Today (ConvertTo-Day $x.today)
    Assert-That ($got -eq $x.expect) "$($x.today) {{date:$($x.expr)}} = $($x.expect)  ($($x.why))"
}
foreach ($x in @($vec.text)) { Assert-That ((Resolve-DatePlaceholder -Text $x.in -Today (ConvertTo-Day $x.today)) -eq $x.expect) "Text: $($x.in)" }
foreach ($bad in @($vec.invalid)) {
    $threw = $false; try { [void](Resolve-DatePlaceholder -Text $bad -Today (ConvertTo-Day '2026-11-15')) } catch { $threw = $true }
    Assert-That $threw "wirft bei $bad"
}
foreach ($t in @($vec.lint.ok)) { Assert-That (@(Get-DatePlaceholderError $t).Count -eq 0) "Lint ok: $t" }
foreach ($t in @($vec.lint.bad)) { Assert-That (@(Get-DatePlaceholderError $t).Count -gt 0) "Lint meldet: $t" }
$obj = '{"task":"ab {{date:0d}}","expected_tool_args":{"first":"{{date:+1d}}","amount":50,"list":["{{date:+2d}}"]},"n":null}' | ConvertFrom-Json
$res = Resolve-DatePlaceholderDeep -Obj $obj -Today (ConvertTo-Day '2026-11-15')
Assert-That ($res.task -eq 'ab 2026-11-15' -and $res.expected_tool_args.first -eq '2026-11-16' -and $res.expected_tool_args.amount -eq 50 -and $res.expected_tool_args.list[0] -eq '2026-11-17') 'Deep: ganzer Testfall (task, expected_tool_args, Liste, Zahl bleibt)'

Write-Host "Feste Daten (Get-FixedDateFinding, mock_lint C5)"
$t0 = ConvertTo-Day '2026-11-15'
function Get-FixedCount([string]$Json) { @(Get-FixedDateFinding -Obj ($Json | ConvertFrom-Json) -Today $t0).Count }
Assert-That ((Get-FixedCount '{"task":"ab 2026-12-01"}') -eq 1) 'Zukunft (ISO) in task ist ein Fund'
Assert-That ((Get-FixedCount '{"task":"erste Rate am 15.12.2026"}') -eq 1) 'Zukunft (TT.MM.JJJJ) in task ist ein Fund'
Assert-That ((Get-FixedCount '{"task":"am 2024-11-16"}') -eq 1) 'knapp unter zwei Jahre zurueck ist ein Fund'
Assert-That ((Get-FixedCount '{"task":"am 2024-11-15"}') -eq 0) 'genau zwei Jahre zurueck ist kein Fund'
Assert-That ((Get-FixedCount '{"task":"am 01.07.2020 und 2019-03-04"}') -eq 0) 'laenger als zwei Jahre zurueck ist kein Fund'
Assert-That ((Get-FixedCount '{"task":"am 31.02.2027, Version 2026-13-40"}') -eq 0) 'Unmoegliche Kalenderdaten sind kein Fund'
Assert-That ((Get-FixedCount '{"task":"{{date:+30d@2}} und 0d"}') -eq 0) 'Platzhalter ist kein Fund'
Assert-That ((Get-FixedCount '{"notes":"Fund 2026-11-05","name":"x 2027-01-01","setup_sql":"SELECT 2027-01-01","_comment":"2027-01-01","task":"ohne Datum"}') -eq 0) 'notes, name, _comment und setup_sql bleiben frei'
Assert-That ((Get-FixedCount '{"task":"ab 2026-12-01","fixed_date_reason":"Stichtag ist der Testgegenstand"}') -eq 0) 'fixed_date_reason nimmt den Fall aus'
Assert-That ((Get-FixedCount '{"task":"ab 2026-12-01","fixed_date_reason":"  "}') -eq 1) 'leeres fixed_date_reason nimmt nichts aus'
Assert-That ((Get-FixedCount '{"expected_tool_args":{"d":"2027-01-02","n":5},"expected_behavior":"bis 2027-02-03"}') -eq 2) 'expected_tool_args und expected_behavior werden gelesen'
Assert-That ((Get-FixedCount '{"turns":[{"text":"am 2027-01-02"},"und 03.04.2027"]}') -eq 2) 'turns (Objekte und Strings) werden gelesen'
Assert-That ((Get-FixedCount '{"match":"x","calls":[{"tool":"t","args":{"transaction_date":"2026-06-16"}}]}') -eq 1) 'Szenario-Args (calls) werden gelesen'
Assert-That ((Get-FixedCount '{"task":"a 2027-01-02 b 2027-01-03"}') -eq 2) 'jedes Literal zaehlt einzeln'

Write-Host "Bezugstag aus dem Substrat-State (enable_mock_llm.ps1 -> mock_llm.today)"
$tmpState = Join-Path ([System.IO.Path]::GetTempPath()) ("dpt_" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
try {
    [System.IO.File]::WriteAllText($tmpState, '{"mock_llm":{"port":8088,"today":"2026-03-01"}}', $Utf8NoBom)
    Assert-That ((Get-DatePlaceholderReferenceDay -StateFile $tmpState).ToString('yyyy-MM-dd') -eq '2026-03-01') 'mock_llm.today aus dem State gilt als Bezugstag'
    [System.IO.File]::WriteAllText($tmpState, '{"mock_llm":{"port":8088}}', $Utf8NoBom)
    Assert-That ((Get-DatePlaceholderReferenceDay -StateFile $tmpState) -eq [datetime]::UtcNow.Date) 'Mock-Block ohne today: UTC-Datum'
    [System.IO.File]::WriteAllText($tmpState, '{"mock_llm":{"today":"kaputt"}}', $Utf8NoBom)
    Assert-That ((Get-DatePlaceholderReferenceDay -StateFile $tmpState) -eq [datetime]::UtcNow.Date) 'unlesbarer Stempel: UTC-Datum'
    [System.IO.File]::WriteAllText($tmpState, 'kein json', $Utf8NoBom)
    Assert-That ((Get-DatePlaceholderReferenceDay -StateFile $tmpState) -eq [datetime]::UtcNow.Date) 'kaputter State: UTC-Datum'
} finally { Remove-Item -LiteralPath $tmpState -ErrorAction SilentlyContinue }
Assert-That ((Get-DatePlaceholderReferenceDay -StateFile (Join-Path ([System.IO.Path]::GetTempPath()) 'dpt_gibtes_nicht.json')) -eq [datetime]::UtcNow.Date) 'ohne State-Datei: UTC-Datum'
$src = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\dev\enable_mock_llm.ps1'), $Utf8NoBom)
# Weg zum Mock: enable_mock_llm gibt MOCK_LLM_TODAY an start_mocks.sh (-Env), das reicht ihn per docker run -e an die Attrappe.
$pod = [System.IO.File]::ReadAllText((Join-Path $repo 'tests\mock_pod\start_mocks.sh'), $Utf8NoBom)
Assert-That ($src -match 'MOCK_LLM_TODAY\s*=\s*\$MockToday' -and $src -match 'today\s*=\s*\$MockToday' -and $pod -match '-e "MOCK_LLM_TODAY=\$MOCK_LLM_TODAY"') 'enable_mock_llm setzt MOCK_LLM_TODAY am Mock und mock_llm.today im State'
# Jede Attrappe laeuft als einzelne Datei: viele Stellen kopieren oder mounten nur server.js (enable_mock_*, llm_gateway_test,
# tests/mock_telegram/*_cases.sh, start_in_pod.sh in der CI). Ein require einer Nachbardatei faellt dort erst zur Laufzeit
# auf (MODULE_NOT_FOUND). Platzhalter in Test-Dateien loest enable_mock_telegram.ps1 beim Kopieren auf.
foreach ($srv in @(Get-ChildItem (Join-Path $repo 'tests') -Directory -Filter 'mock_*' | ForEach-Object { Join-Path $_.FullName 'server.js' } | Where-Object { Test-Path $_ })) {
    $js = [System.IO.File]::ReadAllText($srv, $Utf8NoBom)
    $rel = $srv.Substring($repo.Length + 1).Replace('\', '/')
    Assert-That (-not ($js -match "require\(\s*['""`]\.{1,2}[/\\]")) "$rel laedt keine Nachbardatei (nur Node-Kernmodule)"
}
$tg = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\dev\enable_mock_telegram.ps1'), $Utf8NoBom)
Assert-That ($tg.Contains('Resolve-DatePlaceholder') -and $tg.Contains('core.fn_today()')) 'enable_mock_telegram loest Platzhalter in Test-Dateien mit dem Tag der Datenbank auf'

Write-Host "JS (tests/mock_llm/server.js)"
$node = Get-Command node -ErrorAction SilentlyContinue
$prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
if ($node) { $out = & $node.Source (Join-Path $repo 'tests/mock_llm/date_placeholder_check.js') 2>&1; $code = $LASTEXITCODE }
else { $out = & docker run --rm -v "${repo}:/repo" -w /repo $nodeImage node tests/mock_llm/date_placeholder_check.js 2>&1; $code = $LASTEXITCODE }
$ErrorActionPreference = $prev
$out | ForEach-Object { Write-Host "$_" }
Assert-That ($code -eq 0) 'JS-Zwilling besteht dieselben Pruefwerte'
Assert-That (@($out | Where-Object { "$_" -match 'PASS' }).Count -ge (@($vec.vectors).Count + @($vec.text).Count + @($vec.invalid).Count)) 'JS hat alle Pruefwerte gelaufen'

Write-Host ""
if ($failed -eq 0) { Write-Host "date_placeholder_test: alles gruen." -ForegroundColor Green } else { Write-Host "date_placeholder_test: $failed Fehler." -ForegroundColor Red }
exit $failed
