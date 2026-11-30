#Requires -Version 5.1
# Selbsttest von run_free_gates.ps1: ein -Suites-Filter faehrt nur die genannten Suiten, die CI-Matrix (-ListJobs) traegt jede Suite genau einmal, und der Grund einer abgebrochenen Suite steht lesbar im Log.
# Kein Substrat, keine Kosten: -ListPlan gibt den Plan aus, ohne etwas zu starten.
# Usage:  .\scripts\dev\run_free_gates_filter_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$gates = Join-Path $repo 'scripts\dev\run_free_gates.ps1'
$env:N8NTEST_CONTAINER = 'rfg-filter-test'; $env:N8NTEST_PORT = '1'; $env:DBTEST_CONTAINER = 'rfg-filter-test-db'; $env:DBTEST_PG_PORT = '1'
$failed = 0
function Assert-That([bool]$Cond, [string]$Name) {
    if ($Cond) { Write-Host "  [PASS] $Name" -ForegroundColor Green } else { Write-Host "  [FAIL] $Name" -ForegroundColor Red; $script:failed++ }
}
# PS 5.1: ConvertFrom-Json gibt ein JSON-Array als ein Objekt in die Pipeline -> erst zuweisen.
function ConvertFrom-JsonList([string]$t) { $o = $t.Trim() | ConvertFrom-Json; @($o) }
function Get-Plan([hashtable]$Splat) { ConvertFrom-JsonList (& $gates -ListPlan @Splat | Out-String) }

$all = ConvertFrom-JsonList (& $gates -ListSuites | Out-String)
$plan = @(Get-Plan @{})
Assert-That ($plan.Count -eq $all.Count) 'ohne Filter: alle Suiten'
$plan = @(Get-Plan @{ Suites = 'mr_estate,hitl_gate' })
Assert-That ($plan.Count -eq 2 -and $plan[0] -eq 'mr_estate' -and $plan[1] -eq 'hitl_gate') '-Suites mr_estate,hitl_gate: genau diese zwei'
$plan = @(Get-Plan @{ Suites = 'infra' })
Assert-That ($plan.Count -eq 1 -and $plan[0] -eq 'infra') '-Suites infra: nur infra'
$plan = @(Get-Plan @{ Suites = 'backup' })
$parts = @($all | Where-Object { $_ -match '^backup_[0-9]+$' })
Assert-That ($parts.Count -ge 2 -and ($plan -join ',') -eq ($parts -join ',')) "-Suites backup: alle Teile ($($plan -join ','))"
# CI-Matrix: jede Suite genau einmal in genau einem Job, kein leerer Job (sonst fehlte eine Suite still in der CI).
$jobs = @(ConvertFrom-JsonList (& $gates -ListJobs | Out-String))
$inJobs = @($jobs | ForEach-Object { $_ -split ',' })
Assert-That ($jobs.Count -gt 1 -and -not @($jobs | Where-Object { -not $_ }).Count) "-ListJobs: $($jobs.Count) Jobs, keiner leer"
Assert-That ((@($inJobs | Sort-Object) -join ',') -eq (@($all | Sort-Object) -join ',')) '-ListJobs: jede Suite genau einmal'
# Handstart mit Auswahl (free-gates.yml, Eingabe suites): nur Jobs mit gewaehlten Suiten, gekuerzt; Teil-Name waehlt alle Teile.
$sel = @(ConvertFrom-JsonList (& $gates -ListJobs -Suites 'mr_estate,backup' | Out-String))
$selSuites = @($sel | ForEach-Object { $_ -split ',' })
Assert-That ((@($selSuites | Sort-Object) -join ',') -eq (@(@('mr_estate') + $parts | Sort-Object) -join ',')) "-ListJobs -Suites mr_estate,backup: $($sel -join ' | ')"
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

# Unterbau: compose verlangt die Spanne des Kerns (sonst liefe der Verbund-Bootstrap erst nach den Mocks rot); ein falscher Wert wirft.
$prevRt = $env:N8NTEST_RUNTIME; $prevSp = $env:N8NTEST_STACK_PORTS
try {
    $env:N8NTEST_STACK_PORTS = $null
    $threw = $false; try { [void](& $gates -ListPlan -Runtime compose) } catch { $threw = "$_" -match 'N8NTEST_STACK_PORTS' }
    Assert-That $threw '-Runtime compose ohne N8NTEST_STACK_PORTS wirft mit Namen'
    $env:N8NTEST_RUNTIME = 'compose'
    $threw = $false; try { [void](& $gates -ListPlan) } catch { $threw = "$_" -match 'N8NTEST_STACK_PORTS' }
    Assert-That $threw 'N8NTEST_RUNTIME=compose ohne -Runtime gilt ebenso'
    $env:N8NTEST_RUNTIME = 'systemd'
    $threw = $false; try { [void](& $gates -ListPlan) } catch { $threw = $true }
    Assert-That $threw 'unbekannter N8NTEST_RUNTIME wirft'
    $env:N8NTEST_RUNTIME = $null; $env:N8NTEST_STACK_PORTS = '57510-57519'
    Assert-That (@(Get-Plan @{ Runtime = 'compose' }).Count -eq $all.Count) '-Runtime compose mit Spanne: Plan wie klassisch'
    # Das Skript laeuft im Prozess des Aufrufers: -Runtime darf dort nichts zuruecklassen (sonst baute der naechste Lauf ohne
    # -Runtime still den Verbund).
    Assert-That ($null -eq $env:N8NTEST_RUNTIME) '-Runtime laesst N8NTEST_RUNTIME in der Shell unveraendert'
    $env:N8NTEST_STACK_PORTS = $null
    $threw = $false; try { [void](& $gates -ListPlan -Runtime Compose) } catch { $threw = "$_" -match 'N8NTEST_STACK_PORTS' }
    Assert-That $threw '-Runtime Compose (gross) gilt als compose'
    $env:N8NTEST_STACK_PORTS = '5860-5862'
    $prevLockDir = $env:TEST_CONTAINER_LOCK_DIR
    $env:TEST_CONTAINER_LOCK_DIR = Join-Path ([System.IO.Path]::GetTempPath()) ('rfg_lock_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $threw = $false; try { [void](& $gates -Runtime compose -Parallel) } catch { $threw = "$_" -match 'vier Ports' }
    $noLock = -not (Test-Path $env:TEST_CONTAINER_LOCK_DIR) -or @(Get-ChildItem $env:TEST_CONTAINER_LOCK_DIR -Filter '*.lock').Count -eq 0
    Remove-Item $env:TEST_CONTAINER_LOCK_DIR -Recurse -Force -ErrorAction SilentlyContinue
    $env:TEST_CONTAINER_LOCK_DIR = $prevLockDir
    Assert-That ($threw -and $noLock) '-Parallel mit zu kurzer Spanne wirft vor der Sperre (keine Sperrdatei)'
} finally { $env:N8NTEST_RUNTIME = $prevRt; $env:N8NTEST_STACK_PORTS = $prevSp }

# Bricht eine Suite mit throw ab, muss der Grund lesbar im Suite-Log stehen (Windows PowerShell 5.1 ohne Profil schreibt `*>` als
# UTF-16; ein Anhang in anderer Kodierung waere Zeichensalat). Invoke-Gate kommt aus dem Skript selbst (AST), ohne dass es laeuft.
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
exit $failed