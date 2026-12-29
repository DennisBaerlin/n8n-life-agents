#Requires -Version 7.6
# Selbsttest von run_free_gates.ps1: ein -Suites-Filter faehrt nur die genannten Suiten, die CI-Matrix (-ListJobs) traegt jede Suite genau einmal, die Teile einer Suite (Shard k/n) sind vollstaendig und einheitlich (jeder Fall genau einmal, auch in der echten real_ingress-Fall-Datei), und der Grund einer abgebrochenen Suite steht lesbar im Log.
# Kein Substrat, keine Kosten: -ListPlan gibt den Plan aus, ohne etwas zu starten.
# Usage:  .\scripts\dev\run_free_gates_filter_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$gates = Join-Path $repo 'scripts\dev\run_free_gates.ps1'
$env:N8NTEST_CONTAINER = 'rfg-filter-test'; $env:N8NTEST_PORT = '1'; $env:N8NTEST_STACK_PORTS = '57510-57519'
$env:DBTEST_CONTAINER = 'rfg-filter-test-db'; $env:DBTEST_PG_PORT = '1'
$failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')   # Assert-That
# ConvertFrom-Json zaehlt ein Array auf; ein Einzelelement kaeme als Skalar, darum @().
function ConvertFrom-JsonList([string]$t) { $o = $t.Trim() | ConvertFrom-Json; @($o) }
function Get-Plan([hashtable]$Splat) { ConvertFrom-JsonList (& $gates -ListPlan @Splat | Out-String) }

$all = ConvertFrom-JsonList (& $gates -ListSuites | Out-String)
$request = @([regex]::Matches([System.IO.File]::ReadAllText($gates), '(?m)^\s*(\w+)\s*= @\{[^}\r\n]*OnRequest = \$true') | ForEach-Object { $_.Groups[1].Value })
$always = @($all | Where-Object { $_ -notin $request })
$plan = @(Get-Plan @{})
Assert-That ($request.Count -and -not @($request | Where-Object { $_ -notin $all }).Count -and ($plan -join ',') -eq ($always -join ',')) "ohne Filter: alle Suiten ausser den $($request.Count) auf Zuruf"
$plan = @(Get-Plan @{ Suites = 'twin_finance' })
Assert-That (($plan -join ',') -eq (@($always | Where-Object { $_ -like 'twin_finance_*' }) -join ',')) "-Suites twin_finance: ohne die Teile auf Zuruf ($($plan -join ','))"
$sel = @(ConvertFrom-JsonList (& $gates -ListJobs -Suites $request[-1] | Out-String))
Assert-That (($sel -join ',') -eq $request[-1]) "-ListJobs -Suites $($request[-1]): eine Suite auf Zuruf laeuft, wenn sie genannt ist"
$plan = @(Get-Plan @{ Suites = 'mr_guide,hitl_gate' })
Assert-That ($plan.Count -eq 2 -and $plan[0] -eq 'mr_guide' -and $plan[1] -eq 'hitl_gate') '-Suites mr_guide,hitl_gate: genau diese zwei'
$plan = @(Get-Plan @{ Suites = 'infra' })
Assert-That ($plan.Count -eq 1 -and $plan[0] -eq 'infra') '-Suites infra: nur infra'
$plan = @(Get-Plan @{ Suites = 'backup' })
$parts = @($all | Where-Object { $_ -match '^backup_[0-9]+$' })
Assert-That ($parts.Count -ge 2 -and ($plan -join ',') -eq ($parts -join ',')) "-Suites backup: alle Teile ($($plan -join ','))"
# CI-Matrix: jede Suite genau einmal in genau einem Job, kein leerer Job (sonst fehlte eine Suite still in der CI).
$jobs = @(ConvertFrom-JsonList (& $gates -ListJobs | Out-String))
$inJobs = @($jobs | ForEach-Object { $_ -split ',' })
Assert-That ($jobs.Count -gt 1 -and -not @($jobs | Where-Object { -not $_ }).Count) "-ListJobs: $($jobs.Count) Jobs, keiner leer"
Assert-That ((@($inJobs | Sort-Object) -join ',') -eq (@($always | Sort-Object) -join ',')) '-ListJobs: jede Suite genau einmal, keine auf Zuruf'
# Handstart mit Auswahl (free-gates.yml, Eingabe suites): nur Jobs mit gewaehlten Suiten, gekuerzt; Teil-Name waehlt alle Teile.
$sel = @(ConvertFrom-JsonList (& $gates -ListJobs -Suites 'mr_guide,backup' | Out-String))
$selSuites = @($sel | ForEach-Object { $_ -split ',' })
Assert-That ((@($selSuites | Sort-Object) -join ',') -eq (@(@('mr_guide') + $parts | Sort-Object) -join ',')) "-ListJobs -Suites mr_guide,backup: $($sel -join ' | ')"
$threw = $false; try { [void](& $gates -ListJobs -ChunkBudgetMin 0.1) } catch { $threw = "$_" -match 'Stueck' }
Assert-That $threw '-ListJobs: ein Stueck ueber der Grenze (Summe Min) wirft'
$threw = $false; try { [void](& $gates -ListJobs -ChunkBudgetMin 5.5) } catch { $threw = $true }
Assert-That (-not $threw) '-ListJobs: jedes Stueck unter 5,5 Min Richtwert'
$threw = $false; try { [void](& $gates -ListJobs -Suites nope) } catch { $threw = $true }
Assert-That $threw '-ListJobs mit unbekannter Suite wirft'
$threw = $false; try { [void](& $gates -ListPlan -Suites nope) } catch { $threw = $true }
Assert-That $threw 'unbekannte Suite wirft'
$threw = $false; try { [void](& $gates -ListPlan -Suites infra -Parallel) } catch { $threw = $true }
Assert-That $threw '-Suites mit -Parallel wirft'

# Der Verbund verlangt die Spanne des Kerns (sonst liefe der Bootstrap erst nach den Mocks rot); eine zu kurze Spanne wirft.
$prevSp = $env:N8NTEST_STACK_PORTS
try {
    $env:N8NTEST_STACK_PORTS = $null
    $threw = $false; try { [void](& $gates -ListPlan) } catch { $threw = "$_" -match 'N8NTEST_STACK_PORTS' }
    Assert-That $threw 'ohne N8NTEST_STACK_PORTS wirft mit Namen'
    $env:N8NTEST_STACK_PORTS = '5860-5862'
    $prevLockDir = $env:TEST_CONTAINER_LOCK_DIR
    $env:TEST_CONTAINER_LOCK_DIR = Join-Path ([System.IO.Path]::GetTempPath()) ('rfg_lock_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $threw = $false; try { [void](& $gates -Parallel) } catch { $threw = "$_" -match 'vier Ports' }
    $noLock = -not (Test-Path $env:TEST_CONTAINER_LOCK_DIR) -or @(Get-ChildItem $env:TEST_CONTAINER_LOCK_DIR -Filter '*.lock').Count -eq 0
    Remove-Item $env:TEST_CONTAINER_LOCK_DIR -Recurse -Force -ErrorAction SilentlyContinue
    $env:TEST_CONTAINER_LOCK_DIR = $prevLockDir
    Assert-That ($threw -and $noLock) '-Parallel mit zu kurzer Spanne wirft vor der Sperre (keine Sperrdatei)'
} finally { $env:N8NTEST_STACK_PORTS = $prevSp }

# Bricht eine Suite mit throw ab, muss der Grund lesbar im Suite-Log stehen (`*>` und der Anhang muessen dieselbe Kodierung
# tragen, sonst ist der Grund Zeichensalat). Invoke-Gate kommt aus dem Skript selbst (AST), ohne dass es laeuft.
$u8 = New-Object System.Text.UTF8Encoding($true)
$ast = [System.Management.Automation.Language.Parser]::ParseFile($gates, [ref]$null, [ref]$null)
$fn = $ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Invoke-Gate' }, $true)

# -Parallel im Verbund: zwei Spannen ohne Ueberlappung, je mindestens zwei Ports; zu kurz wirft (Funktion aus dem Skript, per AST).
$sp = $ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Split-StackPortRange' }, $true)
. ([scriptblock]::Create($sp.Extent.Text))
Assert-That ((Split-StackPortRange '57510-57519') -join ' ' -eq '57510-57514 57515-57519') 'Spanne 10 Ports: 5 + 5'
Assert-That ((Split-StackPortRange '5860-5864') -join ' ' -eq '5860-5861 5862-5864') 'Spanne 5 Ports: 2 + 3'
$threw = $false; try { [void](Split-StackPortRange '5860-5862') } catch { $threw = $true }
Assert-That $threw 'Spanne mit 3 Ports wirft'
$threw = $false; try { [void](Split-StackPortRange '57501-57510' 57500) } catch { $threw = $true }
Assert-That $threw 'Bruecke des -b-Verbunds (Port+1) in der Spanne wirft'
Assert-That ((Split-StackPortRange '5860-5869' 5850) -join ' ' -eq '5860-5864 5865-5869') 'Bruecken ausserhalb der Spanne: gilt'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('rfg_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    [System.IO.File]::WriteAllText((Join-Path $tmp 'boom.ps1'), "Write-Host 'Zeile davor'`nthrow 'Substrat nicht erreichbar'`n", $u8)
    $child = "`$ErrorActionPreference = 'Stop'`n`$RepoRoot = '$tmp'`n`$env:TEMP = '$tmp'`n`$results = New-Object System.Collections.Generic.List[object]`n" +
        $fn.Extent.Text + "`nInvoke-Gate 'boom' 'boom.ps1'`nexit `$results[-1].Exit`n"
    [System.IO.File]::WriteAllText((Join-Path $tmp 'child.ps1'), $child, $u8)
    $null = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tmp 'child.ps1')
    Assert-That ($LASTEXITCODE -eq 99) 'Suite mit throw: Exit 99'
    $log = Join-Path $tmp 'free_gate_rfg-filter-test_boom.log'
    Assert-That ([bool](Select-String -Path $log -Pattern 'Substrat nicht erreichbar' -ErrorAction SilentlyContinue)) 'Suite mit throw: Grund steht lesbar im Log'
} finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }

# Fall-Teile (Select-TestShard, scripts/lib/test_common.ps1): die Teile <suite>_<k> zusammen = alle Faelle in Reihenfolge, je etwa gleich viele.
. (Join-Path $repo 'scripts\lib\test_common.ps1')
$items = @(1..10 | ForEach-Object { [pscustomobject]@{ id = "c$_"; stick = ($_ -eq 4) } })
$parts = @(1..3 | ForEach-Object { , @(Select-TestShard -Items $items -Shard "$_/3" | ForEach-Object { $_.id }) })
Assert-That ((($parts | ForEach-Object { $_ }) -join ',') -eq (($items | ForEach-Object { $_.id }) -join ',')) "Teile 1..3 zusammen = alle Faelle in Reihenfolge ($(($parts | ForEach-Object { $_ -join ' ' }) -join ' | '))"
Assert-That (-not @($parts | Where-Object { $_.Count -lt 2 -or $_.Count -gt 5 }).Count) 'Teile etwa gleich gross'
$sticky = @(1..3 | ForEach-Object { , @(Select-TestShard -Items $items -Shard "$_/3" -StickToPrevious { param($c) $c.stick } | ForEach-Object { $_.id }) })
Assert-That (@($sticky | Where-Object { ($_ -contains 'c3') -and ($_ -contains 'c4') }).Count -eq 1) "Klebe-Fall c4 bleibt beim Vorgaenger c3 ($(($sticky | ForEach-Object { $_ -join ' ' }) -join ' | '))"
Assert-That ((($sticky | ForEach-Object { $_ }) -join ',') -eq (($items | ForEach-Object { $_.id }) -join ',')) 'mit Klebe-Regel: zusammen alle Faelle'
Assert-That (@(Select-TestShard -Items $items -Shard '').Count -eq 10) 'ohne Shard: alle Faelle'
Assert-That (@(Select-TestShard -Items $items -Shard '2/2').Count -gt 0 -and @(Select-TestShard -Items @($items[0]) -Shard '2/2').Count -eq 0) 'mehr Teile als Faelle: hintere Teile leer'
foreach ($bad in '0/2', '3/2', 'x', '1/0') { $threw = $false; try { [void](Select-TestShard -Items $items -Shard $bad) } catch { $threw = $true }; Assert-That $threw "Shard '$bad' wirft" }

# Teile-Waechter (Get-ShardPartProblems aus dem Skript, per AST): eine Familie (gleicher Treiber, gleiche uebrigen Params) traegt dasselbe n und
# jedes k von 1 bis n genau einmal. Rot-Faelle: Luecke, Doppelung, verschiedenes n, ungueltiges Shard, ein einzelner Teil.
$gp = $ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Get-ShardPartProblems' }, $true)
Assert-That ($null -ne $gp) 'Get-ShardPartProblems steht im Skript'
if ($gp) {
    . ([scriptblock]::Create($gp.Extent.Text))
    function New-Part([string]$Shard, [string]$Script = 'a.ps1', [hashtable]$More = @{}) { $p = @{ Shard = $Shard } + $More; @{ Script = $Script; Params = $p } }
    Assert-That (@(Get-ShardPartProblems ([ordered]@{ s_1 = (New-Part '1/3'); s_2 = (New-Part '2/3'); s_3 = (New-Part '3/3'); x = @{ Script = 'b.ps1' } })).Count -eq 0) 'Teile 1/3 2/3 3/3: kein Befund'
    $r = @(Get-ShardPartProblems ([ordered]@{ s_1 = (New-Part '1/3'); s_3 = (New-Part '3/3') }))
    Assert-That ($r.Count -eq 1 -and $r[0] -match 'Teil 2/3 fehlt') "Luecke (1/3, 3/3): Teil 2/3 fehlt ($($r -join '; '))"
    $r = @(Get-ShardPartProblems ([ordered]@{ s_1 = (New-Part '1/3'); s_2 = (New-Part '2/3'); s_2b = (New-Part '2/3'); s_3 = (New-Part '3/3') }))
    Assert-That ($r.Count -eq 1 -and $r[0] -match 'Teil 2/3 kommt 2-mal vor') "Doppelung (2/3 zweimal): gemeldet ($($r -join '; '))"
    $r = @(Get-ShardPartProblems ([ordered]@{ s_1 = (New-Part '1/3'); s_2 = (New-Part '2/3'); s_3 = (New-Part '3/4') }))
    Assert-That ($r.Count -eq 1 -and $r[0] -match 'verschiedene Teilzahlen') "verschiedenes n (3 und 4): gemeldet ($($r -join '; '))"
    $r = @(Get-ShardPartProblems ([ordered]@{ s_1 = (New-Part '1/2') }))
    Assert-That ($r.Count -eq 1 -and $r[0] -match 'Teil 2/2 fehlt') "einzelner Teil 1/2: Teil 2/2 fehlt ($($r -join '; '))"
    foreach ($bad in '4/3', '0/2', 'x') { $r = @(Get-ShardPartProblems ([ordered]@{ s_1 = (New-Part $bad) })); Assert-That ($r.Count -ge 1 -and ($r -join ' ') -match 'ungueltig') "Shard '$bad': ungueltig gemeldet" }
    $two = [ordered]@{ a_1 = (New-Part '1/2' 'a.ps1'); a_2 = (New-Part '2/2' 'a.ps1'); b_1 = (New-Part '1/3' 'a.ps1' @{ Target = 'x' }); b_2 = (New-Part '2/3' 'a.ps1' @{ Target = 'x' }); b_3 = (New-Part '3/3' 'a.ps1' @{ Target = 'x' }) }
    Assert-That (@(Get-ShardPartProblems $two).Count -eq 0) 'zwei Familien (andere Params) mit verschiedenem n: kein Befund'
    $two.b_3 = (New-Part '3/3' 'a.ps1' @{ Target = 'y' })
    $r = @(Get-ShardPartProblems $two)
    Assert-That ($r.Count -ge 1) 'Teil mit anderen Params gehoert nicht zur Familie: der Rest ist luecken- und also gemeldet'
}

# Echte Fall-Datei: Die Teile real_ingress_<k> zusammen = jede Fall-Id genau einmal (keine feste Zahl: aus der Datei gelesen).
# Gleicher Aufruf wie im Treiber (scripts/dev/real_ingress_test.ps1, Select-TestShard mit der Klebe-Regel shard_with_previous); aendert der
# Treiber ihn, wird der naechste Fall rot.
. (Join-Path $repo 'scripts\build\lib\agent_cases.ps1')
$driverText = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\dev\real_ingress_test.ps1'))
Assert-That ($driverText.Contains('Select-TestShard -Items $cases -Shard $Shard -StickToPrevious { param($c) [bool]$c.shard_with_previous }')) 'real_ingress_test.ps1 teilt mit Select-TestShard und der Klebe-Regel shard_with_previous (Grundlage des Partitions-Tests)'
$riParts = @($all | Where-Object { $_ -match '^real_ingress_[0-9]+$' })
$riCases = @(Get-SuiteCases (Join-Path $repo 'tests\agent\core\real_ingress_cases.json'))
$riIds = @($riCases | ForEach-Object { [string]$_.id })
Assert-That ($riParts.Count -ge 2 -and $riIds.Count -gt 0) "real_ingress: $($riParts.Count) Teile, $($riIds.Count) Faelle aus der Datei"
if ($riParts.Count -ge 2 -and $riIds.Count -gt 0) {
    $n = $riParts.Count
    $byPart = @(1..$n | ForEach-Object { , @(Select-TestShard -Items $riCases -Shard "$_/$n" -StickToPrevious { param($c) [bool]$c.shard_with_previous } | ForEach-Object { [string]$_.id }) })
    $union = @($byPart | ForEach-Object { $_ })
    Assert-That ($union.Count -eq $riIds.Count -and (@($union | Sort-Object -Unique).Count -eq $union.Count) -and (($union -join ',') -eq ($riIds -join ','))) "real_ingress: die $n Teile zusammen = jede der $($riIds.Count) Fall-Ids genau einmal, in Reihenfolge"
    Assert-That (-not @($byPart | Where-Object { $_.Count -eq 0 }).Count) 'real_ingress: kein Teil ist leer (sonst ein Job ohne Fall)'
}

# Dasselbe fuer twin_<Paket>_<k>, mit der Aufteilung des Treibers selbst (Get-TwinPlan): jeder Fall ausser skip genau einmal, kein leerer Teil
# und keiner geschaetzt laenger als sein Min. Kommen Faelle dazu, wird das rot, bevor ein Teil zu lang wird.
. (Join-Path $repo 'scripts\lib\date_placeholder.ps1')
. (Join-Path $repo 'scripts\lib\twin_run.ps1')
$RepoRoot = $repo; $Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$infraText = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\infra_test.ps1'))
Assert-That ($infraText.Contains('$twinPlan = @(Get-TwinPlan $Twin ') -and $infraText.Contains('Invoke-TwinRun $twinPlan')) 'infra_test.ps1 -Twin faehrt den Plan aus Get-TwinPlan (Grundlage der Pruefungen hier)'
$mins = @{}
foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($gates), '(?m)^\s*(twin_[a-z]+_\d+)\s*= @\{ Min = ([\d.]+)')) { $mins[$m.Groups[1].Value] = [double]::Parse($m.Groups[2].Value, [cultureinfo]::InvariantCulture) }
$twins = @($all | Where-Object { $_ -match '^twin_[a-z]+_[0-9]+$' } | Group-Object { $_ -replace '^twin_|_[0-9]+$' })
Assert-That ($twins.Count -ge 1) "Zwillings-Lauf: Suiten fuer $($twins.Name -join ', ')"
foreach ($twin in $twins) {
    $pkg = $twin.Name; $dir = Join-Path $repo 'tests' 'agent' $pkg
    $files = @(@((Get-TwinSettings $pkg).Agents.Keys) + 'twin_cases' | ForEach-Object { Get-SuiteCases (Join-Path $dir "$_.json") })
    $skip = @(([System.IO.File]::ReadAllText((Join-Path $dir 'twin_cases.json')) | ConvertFrom-Json)[0].skip.PSObject.Properties.Name)
    $expected = @($files | Where-Object { -not $_.red -and $_.id -cnotin $skip } | ForEach-Object { [string]$_.id })
    $reds = @($files | Where-Object { $_.red } | ForEach-Object { [string]$_.id })
    $seen = @(); $seenReds = @()
    foreach ($k in 1..$twin.Count) {
        $part = @(try { Get-TwinPlan $pkg @() "$k/$($twin.Count)" } catch { Write-Host "    $($_.Exception.Message)" })
        $seen += @($part.Test.Id); $seenReds += @($part.Reds.Id | Where-Object { $_ }); $sec = ($part | Measure-Object Seconds -Sum).Sum
        Assert-That ($part.Count -and $sec / 60 -le $mins["twin_${pkg}_$k"]) "twin_${pkg}_${k}: $($part.Count) Faelle, geschaetzt $sec s, Min $($mins["twin_${pkg}_$k"])"
    }
    Assert-That ($expected.Count -gt 0 -and $seen.Count -eq $expected.Count -and -not (Compare-Object $seen $expected)) "twin_${pkg}: die $($twin.Count) Teile zusammen = jeder der $($expected.Count) Faelle ausser skip ($($skip -join ', ')) genau einmal"
    Assert-That ($reds.Count -gt 0 -and $seenReds.Count -eq $reds.Count -and -not (Compare-Object $seenReds $reds)) "twin_${pkg}: jeder eingebaute Fehler laeuft genau einmal mit ($($reds -join ', '))"
}

# --- Umgezogene Pakete (Manifest "runtime": "kern") -----------------------------------------------------------------------
# Fuer sie gibt es keinen n8n-Ablauf mehr: Keine Suite nennt ihn als Ziel, kein Fall schickt einen Auftrag an seine alte Kennung.
. (Join-Path $repo 'scripts\build\lib\agent_routing.ps1')
. (Join-Path $repo 'scripts\lib\mock_scenarios.ps1')
$routes = (Get-AgentRouting (Get-PackageManifest $repo)).List
$moved = @($routes | Where-Object { $_.Runtime -eq 'kern' })
$stale = @([regex]::Matches([System.IO.File]::ReadAllText($gates), "(?m)^\s*(\w+)\s*= @\{[^\r\n]*(?:Twin = '(\w+)'|TargetWorkflow = 'agent\.(\w+)')") |
    Where-Object { $_.Groups[2].Value -in $moved.Package -or $_.Groups[3].Value -in $moved.Name } | ForEach-Object { $_.Groups[1].Value })
Assert-That ($moved.Count -and -not $stale.Count) "keine Suite faehrt ein umgezogenes Paket ueber n8n ($($moved.Package -join ', '); gefunden: $($stale -join ', '))"
foreach ($pkg in @($moved.Package | Sort-Object -Unique)) {
    $said = ''; try { [void](Get-TwinSettings $pkg) } catch { $said = "$_" }
    Assert-That ($said -match "'$pkg' laeuft nur noch im Dienst kern") "-Twin ${pkg}: lehnt ab, bevor er Fall-Dateien liest ($said)"
}
$wfNames = @{}; foreach ($f in Get-ChildItem (Join-Path $repo 'packages/*/workflows/*.json')) { $id, $name = $f.BaseName -split '-(?=[a-z]+\.)', 2; $wfNames[$name] = $id }
$infraCases = @(Get-SuiteCases (Join-Path $repo 'tests/agent/core/infra_cases.json'))
$gone = @(@($infraCases | ForEach-Object { [pscustomobject]@{ Id = $_.id; Wf = $_.target_name } }) + @($riCases | ForEach-Object { [pscustomobject]@{ Id = $_.id; Wf = $_.expected_sub } }) |
    Where-Object { $_.Wf -and -not $wfNames.ContainsKey([string]$_.Wf) } | ForEach-Object { "$($_.Id) -> $($_.Wf)" })
Assert-That ($wfNames.Count -gt 50 -and -not $gone.Count) "jeder Ziel-Ablauf der Fall-Dateien liegt in packages/*/workflows (fehlt: $($gone -join ', '))"
$odd = @(foreach ($c in $infraCases | Where-Object { $_.harness_path -eq 'dispatch-test' -and $_.body.agent }) {
    $r = $routes | Where-Object { $_.Name -ceq $c.body.agent }
    $ok = if ($r.Runtime -eq 'kern') { $c.body.workflow_id -ceq '' -and $c.body.runtime -ceq 'kern' } else { -not $c.body.runtime -and $c.body.workflow_id -ceq $wfNames["agent.$($c.body.agent)"] }
    if (-not $ok) { "$($c.id) ($($c.body.agent))" }
})
Assert-That (-not $odd.Count) "Auftraege an den Vermittler tragen Kennung und runtime wie vom Orchestrator ($($odd -join ', '))"

# Welche Faelle den Dienst brauchen, entscheiden Manifest, Fall und Szenario (Get-KernCaseAgent).
function Get-KernIds([object[]]$Cases, [object[]]$Route) { @($Cases | Where-Object { @(Get-KernCaseAgent -RepoRoot $repo -Case $_ -Route $Route).Count } | ForEach-Object { [string]$_.id }) }
function Get-RoutesMoved([string]$Pkg) { $routes | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Package = $_.Package; Runtime = $(if ($_.Package -eq $Pkg) { 'kern' } else { 'n8n' }) } } }
$riKern = @(Get-KernIds $riCases @(Get-RoutesMoved 'career'))
$miss = @('ri13b', 'ri13g', 'ri16', 'ri16b', 'ri23', 'ri140', 'ri148', 'ri151', 'ri152', 'ri153', 'ri154', 'ri156', 'ri159', 'ri170' | Where-Object { $_ -notin $riKern })
$extra = @('ri01', 'ri02', 'ri23b', 'ri23c', 'ri23e', 'ri109', 'ri122', 'ri155' | Where-Object { $_ -in $riKern })
Assert-That (-not $miss.Count -and -not $extra.Count) "real_ingress: $($riKern.Count) Faelle brauchen den Dienst (fehlt: $($miss -join ', '); zu viel: $($extra -join ', '))"
Assert-That ((@(Get-KernIds $riCases @(Get-RoutesMoved 'estate')) -contains 'ri17')) 'real_ingress: der Befehl /notfall (ri17) braucht den Dienst'
$orchCases = @(Get-SuiteCases (Join-Path $repo 'tests/agent/core/orch_cases.json'))
$orchKern = @(Get-KernIds $orchCases $routes)
$miss = @($orchCases | Where-Object { $_.expected_route -in $moved.Name } | ForEach-Object { $_.id } | Where-Object { $_ -notin $orchKern })
Assert-That (-not $miss.Count -and 'oc01' -notin $orchKern) "orch_cases: $($orchKern.Count) Faelle brauchen den Dienst (fehlt: $($miss -join ', '))"
# Zieht statt der Jobsuche ein anderes Paket um, brauchen dessen Faelle den Dienst und ri16b nicht mehr.
$swap = @(Get-KernIds $riCases @(Get-RoutesMoved 'finance'))
Assert-That ('ri01' -in $swap -and 'ri155' -in $swap -and 'ri16b' -notin $swap) 'mit einem anderen umgezogenen Paket wechseln die Faelle'
Assert-That (-not (Get-KernIds $riCases @($routes | Where-Object { $_.Runtime -ne 'kern' })).Count) 'ohne umgezogenes Paket braucht kein Fall den Dienst'
# Der Dienst belegt den Port, den llm_gateway_test und bot_menu_test selbst brauchen: Wer ihn startet, haelt ihn im finally an.
function Get-CallCount($Ast, [string]$Name) { @($Ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -eq $Name }, $true)).Count }
foreach ($d in 'dev/real_ingress_test.ps1', 'dev/mock_route_test.ps1', 'orch_test.ps1', 'conversation_test.ps1') {
    $da = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'scripts' $d), [ref]$null, [ref]$null)
    $tries = @($da.FindAll({ param($x) $x -is [System.Management.Automation.Language.TryStatementAst] -and $x.Finally }, $true) |
        Where-Object { (Get-CallCount $_.Finally 'Stop-KernCases') -and (Get-CallCount $_.Body 'Start-TestKernForCases') })
    Assert-That ((Get-CallCount $da 'Start-TestKernForCases') -eq 1 -and $tries.Count -eq 1) "${d}: startet den Test-Dienst einmal je Lauf und haelt ihn im finally an"
}
# Der Ablauf selbst, mit einer Attrappe statt docker: Reihenfolge der Schritte und was nach dem Lauf uebrig bleibt.
& {
    . (Join-Path $repo 'scripts\lib\test_stack.ps1')
    $log = [System.Collections.Generic.List[string]]::new(); $bad = @{ Start = $false }; $asked = @{ Count = 0 }
    function Get-TestN8nTarget { @{ Project = 'zz' } }
    function Get-TestN8nConnection { @{ Url = 'http://zz'; ApiKey = 'x' } }
    function Resolve-OrchestratorIngress { @{ Url = 'http://zz/webhook/x/webhook' } }
    function Get-TelegramRouteStatus([string]$Url) { $asked.Count++; $st = $asked.Count -eq 1 ? 404 : 403; $log.Add("route=$st"); $st }
    function Invoke-SqlViaTempFile([string]$Container, [string]$Sql) { $v = [regex]::Match($Sql, "value = '([^']*)'").Groups[1].Value; $log.Add("schalter=$v"); $v }
    function Invoke-Native([string]$FilePath, [string[]]$ArgumentList) {
        $a = $ArgumentList -join ' '; $out = @(); $code = 0
        if ($a -match '^exec \S+ grep \^(\w+)=') { $out = @("$($Matches[1])=$($script:TestStackMockSwitches[$(if ($Matches[1] -eq 'KERN_MODEL_URL') { 'LIFEAGENTS_LLM_UPSTREAM' } else { 'LIFEAGENTS_TELEGRAM_API' })])") }
        elseif ($a -match '^inspect zz-kern') { $out = @('{"Config":{"User":"1000","Image":"bild","Entrypoint":["sh","-c","exec node main.ts"]},"Mounts":[{"Destination":"/kern","Name":"zz_kern"}]}') }
        elseif ($a -match '^ps ') { $out = @('abc') }
        elseif ($a -match '^run -d ') { $log.Add("start$(if ($a -match 'KERN_AGENTS=(\S+)') { "=$($Matches[1])" })"); if ($bad.Start) { $code = 1 } }
        elseif ($a -match '^stop .* (\S+)$') { $log.Add("stop=$($Matches[1])") }
        elseif ($a -match 'package activate (\S+)') { $log.Add("activate=$($Matches[1])") }
        elseif ($a -match 'rm -f /kern/kern\.env') { $log.Add('kern.env weg') }
        @{ Code = $code; Output = $out }
    }
    $one = @(Get-RoutesMoved 'career'); $hit = @($riCases | Where-Object { $_.id -eq 'ri16' }); $none = @($riCases | Where-Object { $_.id -eq 'ri01' })
    Start-TestKernForCases 'zz-master' $repo $none $one; Stop-KernCases
    Assert-That (-not $log.Count) "kein Fall mit umgezogenem Agenten: docker und Schalter bleiben unberuehrt ($($log -join ', '))"
    Start-TestKernForCases 'zz-master' $repo ($hit + $hit) $one; Set-KernService 'on'; Stop-KernCases; $n = $log.Count; Stop-KernCases
    $unit = Get-TestStackUnitName -Project 'zz' -Unit 'n8ntest-gwt-kern'
    $want = "stop=$unit, activate=career, route=404, route=403, stop=zz-kern, start=career_advisor, stop=$unit, stop=zz-kern, kern.env weg, schalter=none"
    Assert-That (($log -join ', ') -ceq $want -and $log.Count -eq $n) "ein Start je Lauf, danach alles aus ($($log -join ', '))"
    $log.Clear(); $bad.Start = $true; $said = ''
    try { Start-TestKernForCases 'zz-master' $repo $hit $one } catch { $said = "$_" } finally { Stop-KernCases }
    Assert-That ($said -match 'Start des Test-Dienstes kern fehlgeschlagen' -and $log[-1] -ceq 'schalter=none' -and $log.Contains('kern.env weg')) "gescheiterter Start: laute Meldung, trotzdem alles aus ($said)"
}
exit $failed
