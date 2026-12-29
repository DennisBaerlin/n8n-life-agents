#Requires -Version 7.6
# Selbsttest von run_free_gates.ps1: ein -Suites-Filter faehrt nur die genannten Suiten, die CI-Matrix (-ListJobs) traegt jede Suite genau einmal, die Teile einer Suite (Shard k/n) sind vollstaendig und einheitlich (jeder Fall genau einmal, auch in den echten Gespraechs-Faellen), der Test-Dienst kern startet und endet in fester Reihenfolge, und der Grund einer abgebrochenen Suite steht lesbar im Log.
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
$plan = @(Get-Plan @{})
Assert-That ($all.Count -gt 20 -and ($plan -join ',') -eq ($all -join ',')) "ohne Filter: alle $($all.Count) Suiten"
$plan = @(Get-Plan @{ Suites = 'bot_menu,app_endpoint' })
Assert-That ($plan.Count -eq 2 -and $plan[0] -eq 'bot_menu' -and $plan[1] -eq 'app_endpoint') '-Suites bot_menu,app_endpoint: genau diese zwei'
$plan = @(Get-Plan @{ Suites = 'llm_gateway' })
Assert-That ($plan.Count -eq 1 -and $plan[0] -eq 'llm_gateway') '-Suites llm_gateway: nur llm_gateway'
$plan = @(Get-Plan @{ Suites = 'backup' })
$parts = @($all | Where-Object { $_ -match '^backup_[0-9]+$' })
Assert-That ($parts.Count -ge 2 -and ($plan -join ',') -eq ($parts -join ',')) "-Suites backup: alle Teile ($($plan -join ','))"
# CI-Matrix: jede Suite genau einmal in genau einem Job, kein leerer Job (sonst fehlte eine Suite still in der CI).
$jobs = @(ConvertFrom-JsonList (& $gates -ListJobs | Out-String))
$inJobs = @($jobs | ForEach-Object { $_ -split ',' })
Assert-That ($jobs.Count -gt 1 -and -not @($jobs | Where-Object { -not $_ }).Count) "-ListJobs: $($jobs.Count) Jobs, keiner leer"
Assert-That ((@($inJobs | Sort-Object) -join ',') -eq (@($all | Sort-Object) -join ',')) '-ListJobs: jede Suite genau einmal'
# Handstart mit Auswahl (free-gates.yml, Eingabe suites): nur Jobs mit gewaehlten Suiten, gekuerzt; Teil-Name waehlt alle Teile.
$sel = @(ConvertFrom-JsonList (& $gates -ListJobs -Suites 'llm_gateway,backup' | Out-String))
$selSuites = @($sel | ForEach-Object { $_ -split ',' })
Assert-That ((@($selSuites | Sort-Object) -join ',') -eq (@(@('llm_gateway') + $parts | Sort-Object) -join ',')) "-ListJobs -Suites llm_gateway,backup: $($sel -join ' | ')"
$threw = $false; try { [void](& $gates -ListJobs -ChunkBudgetMin 0.1) } catch { $threw = "$_" -match 'Stueck' }
Assert-That $threw '-ListJobs: ein Stueck ueber der Grenze (Summe Min) wirft'
$threw = $false; try { [void](& $gates -ListJobs -ChunkBudgetMin 5.5) } catch { $threw = $true }
Assert-That (-not $threw) '-ListJobs: jedes Stueck unter 5,5 Min Richtwert'
$threw = $false; try { [void](& $gates -ListJobs -Suites nope) } catch { $threw = $true }
Assert-That $threw '-ListJobs mit unbekannter Suite wirft'
$threw = $false; try { [void](& $gates -ListPlan -Suites nope) } catch { $threw = $true }
Assert-That $threw 'unbekannte Suite wirft'
$threw = $false; try { [void](& $gates -ListPlan -Suites bot_menu -Parallel) } catch { $threw = $true }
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

# Echte Fall-Dateien: Die Teile conversation_<k> zusammen = jede Fall-Id genau einmal. Gleicher Aufruf wie im Treiber; aendert der Treiber ihn, wird
# der naechste Fall rot.
. (Join-Path $repo 'scripts\build\lib\agent_cases.ps1')
$driver = Join-Path $repo 'scripts\conversation_test.ps1'
Assert-That ([System.IO.File]::ReadAllText($driver).Contains('Select-TestShard -Items $cases -Shard $Shard)')) 'conversation_test.ps1 teilt mit Select-TestShard (Grundlage des Partitions-Tests)'
$n = @($all | Where-Object { $_ -match '^conversation_[0-9]+$' }).Count
$talks = @(Get-SuiteCases (Join-Path $repo 'tests\agent\cross\conversation_cases.json'))
$ids = @($talks | ForEach-Object { [string]$_.id })
$byPart = @(if ($n) { 1..$n | ForEach-Object { , @(Select-TestShard -Items $talks -Shard "$_/$n" | ForEach-Object { [string]$_.id }) } })
$union = @($byPart | ForEach-Object { $_ })
Assert-That ($n -ge 2 -and $ids.Count -gt 0 -and @($union | Sort-Object -Unique).Count -eq $union.Count -and ($union -join ',') -eq ($ids -join ',')) "conversation: die $n Teile zusammen = jede der $($ids.Count) Fall-Ids genau einmal, in Reihenfolge"
Assert-That (-not @($byPart | Where-Object { $_.Count -eq 0 }).Count) 'conversation: kein Teil ist leer (sonst ein Job ohne Fall)'

# Ein geloeschter Treiber liesse seine Suite erst auf GitHub scheitern; der Verteiler und die Agenten haben in n8n keinen Eingang mehr.
$drivers = @(ConvertFrom-JsonList (& $gates -ListScripts | Out-String))
$lost = @($drivers | Where-Object { -not (Test-Path (Join-Path $repo ($_.Script -replace '\\', '/'))) } | ForEach-Object { "$($_.Suite) -> $($_.Script)" })
Assert-That (-not $lost.Count) "jede Suite hat ihren Treiber (fehlt: $($lost -join ', '))"
$old = @($drivers | Where-Object { [System.IO.File]::ReadAllText((Join-Path $repo ($_.Script -replace '\\', '/'))) -match 'Resolve-OrchestratorIngress|Invoke-HitlResume|Start-TestCron' } | ForEach-Object { $_.Suite })
Assert-That (-not $old.Count) "keine Suite schickt etwas an den Verteiler, eine Karte oder einen Zeitgeber in n8n ($($old -join ', '))"

# Der Dienst belegt den Port, den llm_gateway_test und bot_menu_test selbst brauchen: Wer ihn startet, haelt ihn im finally an.
function Get-CallCount($Ast, [string]$Name) { @($Ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -eq $Name }, $true)).Count }
$da = [System.Management.Automation.Language.Parser]::ParseFile($driver, [ref]$null, [ref]$null)
$tries = @($da.FindAll({ param($x) $x -is [System.Management.Automation.Language.TryStatementAst] -and $x.Finally }, $true) |
    Where-Object { (Get-CallCount $_.Finally 'Stop-TestKern') -and (Get-CallCount $_.Body 'Start-TestKern') })
Assert-That ((Get-CallCount $da 'Start-TestKern') -eq 1 -and $tries.Count -eq 1) 'conversation_test.ps1 startet den Test-Dienst einmal je Lauf und haelt ihn im finally an'
# Ein Fach-Agent aus einem umgezogenen Paket, aus den Manifesten (der Test kennt kein Paket beim Namen).
$spec = & { . (Join-Path $repo 'scripts\dev\test_n8n_state.ps1'); (Get-TestRouteAgent) | Where-Object { $_.Runtime -ceq 'kern' -and $_.Package -cne 'core' } | Sort-Object Package | Select-Object -First 1 }
Assert-That ([bool]$spec.Name) "Fach-Agent aus den Manifesten: $($spec.Name)"
# Der Ablauf selbst, mit einer Attrappe statt docker: Reihenfolge der Schritte und was nach dem Lauf uebrig bleibt.
& {
    . (Join-Path $repo 'scripts\lib\test_stack.ps1')
    $log = [System.Collections.Generic.List[string]]::new(); $bad = @{ Start = $false }; $polls = @{ Count = 0 }
    function Get-TestN8nTarget { @{ Project = 'zz' } }
    function Start-Sleep { }
    function Invoke-NativeStdinBytes([string]$FilePath, [string[]]$ArgumentList, [string]$InputText, [switch]$CaptureOutput) { $log.Add("$($ArgumentList[2]) $($ArgumentList[-1]) $InputText"); @{ Code = 0; Output = @('1') } }
    function Invoke-Native([string]$FilePath, [string[]]$ArgumentList) {
        $a = $ArgumentList -join ' '; $out = @(); $code = 0
        if ($a -match '^exec \S+ grep \^(\w+)=') { $out = @("$($Matches[1])=$(@{ KERN_MODEL_URL = 'http://127.0.0.1:8088'; TELEGRAM_API_URL = 'http://127.0.0.1:8089' }[$Matches[1]])") }
        elseif ($a -match '^inspect zz-kern') { $out = @('{"Config":{"User":"1000","Image":"bild","Entrypoint":["sh","-c","exec node main.ts"]},"Mounts":[{"Destination":"/kern","Name":"zz_kern"}]}') }
        elseif ($a -match '^ps ') { $out = @('abc') }
        elseif ($a -match '^run -d ') { $log.Add('start ' + ((@([regex]::Matches($a, 'KERN_(?:AGENTS|CRONS|INGRESS)=\S*').Value)) -join ' ')); if ($bad.Start) { $code = 1 } }
        elseif ($a -match '^stop .* (\S+)$') { $log.Add("stop=$($Matches[1])") }
        elseif ($a -match 'package activate (\S+)') { $log.Add("activate=$($Matches[1])") }
        elseif ($a -match 'rm -f /kern/kern\.env') { $log.Add('kern.env weg') }
        elseif ($a -match '/health$') {   # erst ohne, dann mit einem Abruf bei Telegram
            $polls.Count++; $at = $polls.Count -lt 3 ? 'null' : '"2026-01-02T03:04:05.678Z"'; $out = @('{"ok":true,"ingress":{"on":true,"last_ok_at":' + $at + ',"failures":0,"blocked":null}}')
        }
        @{ Code = $code; Output = $out }
    }
    Start-TestKern 'zz-master' $repo; Send-TestKernUpdate ([ordered]@{ update_id = 7; message = @{ text = 'ä' } }); Stop-TestKern; $n = $log.Count; Stop-TestKern
    $want = "stop=zz-n8ntest-gwt-kern, activate=$($spec.Package), stop=zz-kern, start KERN_AGENTS=* KERN_CRONS= KERN_INGRESS=on, " +
        'zz-master http://127.0.0.1:8089/__push {"update_id":7,"message":{"text":"ä"}}, stop=zz-n8ntest-gwt-kern, stop=zz-kern, kern.env weg'
    Assert-That (($log -join ', ') -ceq $want -and $log.Count -eq $n) "der Dienst holt selbst ab, kennt alle Agenten und hat keine Zeitplaene, danach ist alles aus ($($log -join ', '))"
    Assert-That ($polls.Count -eq 3) "gewartet wird bis zum ersten Abruf bei Telegram, nicht nur bis der Dienst antwortet ($($polls.Count) Fragen)"
    $log.Clear(); $bad.Start = $true; $said = ''
    try { Start-TestKern 'zz-master' $repo } catch { $said = "$_" } finally { Stop-TestKern }
    Assert-That ($said -match 'Start des Test-Dienstes kern fehlgeschlagen' -and $log[-1] -ceq 'kern.env weg') "gescheiterter Start: laute Meldung, trotzdem alles aus ($said)"
}

# Eine Runde im Dienst kern lesen: die reinen Funktionen aus conversation_test.ps1 (per AST, ohne einen Lauf), Sollwerte von Hand.
& {
    . (Join-Path $repo 'scripts\dev\lib\run_outcome_checks.ps1'); . (Join-Path $repo 'scripts\lib\router_history.ps1')
    . (Join-Path $repo 'scripts\dev\test_n8n_state.ps1')
    foreach ($name in 'Test-HasField', 'Get-RouterRun', 'Get-KernCallData', 'Get-RouterSignal', 'Get-MainRouteRows', 'Test-StepLimit', 'Get-KernRoundStatus', 'Get-KernRoundShape', 'Get-KernNodeName', 'Get-OpenCard', 'Wait-KernRound', 'Test-VerbatimRelay', 'Get-RouteCaseFailures', 'ConvertTo-ConversationCase', 'Get-RouteCaseSummary') {
        $def = $da.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $name }, $true)
        if (-not $def) { Assert-That $false "conversation_test.ps1 kennt $name"; return }
        . ([scriptblock]::Create($def.Extent.Text))
    }
    $agents = @([pscustomobject]@{ Name = $spec.Name }, [pscustomobject]@{ Name = 'monitor' })
    # Kurzform eines Datensatzes: Laeufe (id, Eltern, Name, Stand, Ausgabe) und Schritte (Lauf, Art, Name, Verweis, Inhalt).
    function New-Rec([object[]]$Runs, [object[]]$Steps, [object[]]$Codes = @(), [int]$Busy = 0) {
        ConvertTo-Json -Depth 9 -InputObject @{ done = 1; busy = $Busy; codes = $Codes
            runs = @($Runs | ForEach-Object { @{ id = $_[0]; parent = $_[1]; name = $_[2]; state = $_[3]; output = $_[4]; task = "Auftrag $($_[0])" } })
            steps = @($Steps | ForEach-Object { @{ run_id = $_[0]; kind = $_[1]; name = $_[2]; ref = $_[3]; content = $_[4]; output_tokens = 5 } }) } | ConvertFrom-Json
    }
    $model = { param($Stop, $Uses, $Texts) , @('r', 'model', 'm', $null, @{ stop = $Stop; tool_uses = $Uses; texts = $Texts }) }
    $call = { param($Agent, $Ref) , @('r', 'tool', "Call_agent_$Agent", $Ref, @{ input = @{} }) }
    $fin = @((& $model 'tool_use' 1 0), (& $call $spec.Name 'toolu_1'), (& $model 'end_turn' 0 1))
    $recs = [ordered]@{
        weitergeleitet = @((New-Rec @(@('r', $null, 'orchestrator', 'done', 'NOFRAME'), @('c', 'r', $spec.Name, 'done', 'Es sind 12 Euro.')) $fin), 'Es sind 12 Euro.', 'success', "Call 'agent.$($spec.Name)'", 'routed', 'False/False')
        selbst         = @((New-Rec @(, @('r', $null, 'orchestrator', 'done', 'Hallo!')) @(, (& $model 'end_turn' 0 1))), 'Hallo!', 'success', '', 'self_answer', 'False/False')
        leer           = @((New-Rec @(, @('r', $null, 'orchestrator', 'done', '')) @((& $model 'end_turn' 0 0), (& $model 'end_turn' 0 0))), 'Das habe ich nicht verstanden.', 'success', '', 'empty_notice', 'False/False')
        nur_signal     = @((New-Rec @(, @('r', $null, 'orchestrator', 'done', 'NOFRAME')) @(, (& $model 'end_turn' 0 1))), 'Das habe ich nicht verstanden.', 'success', '', 'empty_notice', 'False/False')
        schrittgrenze  = @((New-Rec @(, @('r', $null, 'orchestrator', 'done', '')) @((& $model 'tool_use' 1 0), (& $model 'tool_use' 1 0))), 'Zu viele Schritte.', 'error', '', 'step_limit', 'False/False')
        datei_netz     = @((New-Rec @(@('r', $null, 'orchestrator', 'done', 'NOFRAME'), @('n', 'r', $spec.Name, 'done', 'Datei gelesen.')) @((& $model 'end_turn' 0 1), (& $call $spec.Name 'toolu_handover_9'))), 'Datei gelesen.', 'success', '', 'net', 'True/True')
        abgabe_netz    = @((New-Rec @(@('r', $null, 'orchestrator', 'done', 'NOFRAME'), @('c', 'r', $spec.Name, 'done', "Das gebe ich weiter.`nHANDOVER monitor"), @('n', 'r', 'monitor', 'done', 'Alles laeuft.')) ($fin + @(, (& $call 'monitor' 'toolu_handover_9')))), 'Alles laeuft.', 'success', "Call 'agent.$($spec.Name)'", 'routed', 'True/False')
        spezialist_rot = @((New-Rec @(@('r', $null, 'orchestrator', 'done', 'NOFRAME'), @('c', 'r', $spec.Name, 'failed', $null)) $fin), 'Gerade geht es nicht.', 'error', "Call 'agent.$($spec.Name)'", 'routed', 'False/False')
    }
    foreach ($k in $recs.Keys) {
        $x = $recs[$k]; $s = Get-KernRoundShape $x[0] $x[1] $null
        $hc = "$((Get-ShapeField $s 'Handover check' 'net').value)/$((Get-ShapeField $s 'Handover check' 'file_net').value)"
        $got = @((Get-KernRoundStatus $x[0]), ((Get-ShapeRoute $s) -join ','), (Get-RouterFailSymptom $s), $hc) -join ' | '
        Assert-That ($got -ceq ($x[2..5] -join ' | ')) "Runde ${k}: Status, Route, Symptom, Netz ($got)"
    }
    Assert-That ((Get-RouterFailClass (Get-MainRouteRows $recs.leer[0]) -Symptom 'empty_notice') -ceq 'C3' -and @(Get-MainRouteRows $recs.leer[0]).Count -eq 2) 'zwei leere Modell-Schritte des Verteilers = Klasse C3'
    Assert-That ((Get-KernRoundStatus (New-Rec @() @() @('db_down'))) -ceq 'error') 'ein Code am Update ist ein Fehler, auch ohne Lauf'
    $pins = [pscustomobject]@{ interview_advisor = $null; paused_advisor = 'agent.guide'; open_prompt_agent = $null; followup_agent = "agent.$($spec.Name)" }
    $want = '{"Interview pin":{"interview_advisor":"null","paused_advisor":"str:11","open_prompt_agent":"null"},"Followup pin":{"followup_agent":"str:LEN"}}'.Replace('LEN', "agent.$($spec.Name)".Length) | ConvertFrom-Json
    Assert-That (-not @(Get-ExpectShapeFailures $want (Get-KernRoundShape $recs.selbst[0] 'Hallo!' $pins)).Count) 'expect_shape sieht die vor der Runde gelesenen Hinweise'

    $data = (Get-KernCallData $recs.abgabe_netz[0]).data
    Assert-That (((Get-KernCallData $recs.abgabe_netz[0]).tools -join ',') -ceq "Call 'agent.$($spec.Name)'" -and (Get-RouterToolInput $data {}) -ceq "Call 'agent.$($spec.Name)': {""task"":""Auftrag c""}") 'Aufrufe und Eingabe fuer den Bewerter, ohne das Netz'
    $tap = New-Rec @(, @('g', $null, 'guide', 'done', 'Wer wohnt bei euch?')) @()
    $tapF = New-Rec @(, @('g', $null, $spec.Name, 'done', 'Welche Konten?')) @()
    $offer = @([pscustomobject]@{ method = 'sendMessage'; buttons = @([pscustomobject]@{ target = 'cb:onboarding:core:household' }) })
    Assert-That ((@((Get-KernNodeName $tap @() ''), (Get-KernNodeName $tapF @() ''), (Get-KernNodeName $recs.selbst[0] $offer ''), (Get-KernNodeName $recs.selbst[0] @() '{"event":"ingress_step","update_id":7,"step":"welcome_new"}')) -join ',') -ceq "Run onboarding cb,Run onboarding $($spec.Name),Send with next step,Send welcome new") 'expect_node: Knopf-Arme, Knopf unter der Antwort, Begruessung'

    foreach ($c in @(@('FRAME LOVE', $true, 'FRAME/LOVE'), @('NOFRAME', $true, 'NOFRAME/'), @('**FRAME**', $true, 'FRAME/'), @("REACT FUN`nHaha", $false, '/FUN'), @('REACT FUN', $true, '/'), @('Mit LOVE gekocht', $false, '/'), @('NOFRAME LOVE', $true, 'NOFRAME/'))) {
        $g = Get-RouterSignal $c[0] $c[1]; Assert-That ("$($g.signal)/$($g.mood)" -ceq $c[2]) "Signal des Verteilers: '$($c[0] -replace "`n", ' / ')' -> $($g.signal)/$($g.mood)"
    }

    $tok = 'a' * 32
    $card = { param($Chat, $Id, $Method = 'sendMessage') [pscustomobject]@{ method = $Method; result_message_id = $Id; body = [pscustomobject]@{ chat_id = $Chat; reply_markup = [pscustomobject]@{ inline_keyboard = @(, @([pscustomobject]@{ text = 'Ja'; callback_data = "hitl:${tok}:a" }, [pscustomobject]@{ text = 'Nein'; callback_data = "hitl:${tok}:d" })) } } } }
    $info = [pscustomobject]@{ method = 'sendMessage'; result_message_id = 5; body = [pscustomobject]@{ chat_id = 1; reply_markup = [pscustomobject]@{ inline_keyboard = @(, @([pscustomobject]@{ text = 'Info'; callback_data = "hitl:${tok}:t" })) } } }
    $open = @(Get-OpenCard @((& $card 11 3), (& $card 11 3 'editMessageReplyMarkup'), $info, (& $card 22 4)))
    Assert-That ((@($open | ForEach-Object { "$($_.chat)/$($_.message_id)" }) -join ',') -ceq '11/3,22/4' -and $open[0].token -ceq $tok) 'Karten: je Chat einmal, auch die zweite an den Owner; Bearbeitungen und die Info nicht'

    # Ablauf des Wartens: Karte einmal beantworten, erst nach zwei ruhigen Blicken fertig.
    $seen = @{ Reads = 0; Sent = [System.Collections.Generic.List[string]]::new() }
    function Start-Sleep { }
    function Get-MockTelegramRequests { @(& $card 11 3) }
    function New-TestUpdateId { 8 }
    function Send-TestKernUpdate($Update) { $seen.Sent.Add("$($Update.update_id) $($Update.callback_query.data) $($Update.callback_query.from.id) $($Update.callback_query.message.message_id)") }
    function Get-KernRoundRecord([string]$Since, [long[]]$Sent) { $seen.Reads++; $r = New-Rec @(, @('r', $null, 'orchestrator', 'done', 'Hallo!')) @(); $r.done = $(if ($seen.Reads -eq 3) { $Sent.Count - 1 } else { $Sent.Count }); $r.busy = $(if ($seen.Reads -eq 1) { 1 } else { 0 }); $r }
    $r = Wait-KernRound 'zz-master' '2026-01-02' 7 $false 30
    Assert-That ($r.over -and ($seen.Sent -join ',') -ceq "8 hitl:${tok}:d 11 3" -and $seen.Reads -eq 5) "Runde fertig nach zwei ruhigen Blicken, eine Karte = ein Nein ($($seen.Reads) Blicke, $($seen.Sent -join ', '))"
    function Get-KernRoundRecord { New-Rec @() @() @() 1 }
    Assert-That (-not (Wait-KernRound 'zz-master' '2026-01-02' 7 $true 0).over) 'laeuft nach der Frist noch etwas, ist die Runde nicht fertig'

    $oc = '{"id":"oc1","name":"n","task":"Wie viel Geld?","chat_id":"test_x","expected_route":"SPEC","expected_behavior":"R","timeout_s":240,"persona":"butler","setup_sql":"SELECT 1;","quarantined":true}' | ConvertFrom-Json
    $cc = ConvertTo-ConversationCase $oc
    Assert-That ("$($cc.id)|$($cc.sender)|$($cc.start)|$($cc.persona)|$($cc.setup_sql)|$($cc.quarantined)|$(@($cc.turns).Count)|$($cc.turns[0].text)|$($cc.turns[0].timeout_s)|$($cc.turns[0].expected_behavior)|$($cc.turns[0].lay)" -ceq 'oc1|owner|onboarding_done|butler|SELECT 1;|True|1|Wie viel Geld?|240|R|off') 'Verteiler-Fall wird ein Gespraech mit einer Runde'
    $rf = { param($Json, $Rec, $Body) @(Get-RouteCaseFailures ($Json.Replace('SPEC', $spec.Name) | ConvertFrom-Json) $Rec $Body $agents 6>$null) }
    $w = $recs.weitergeleitet
    foreach ($c in @(
            @('richtige Route', '{"expected_route":"SPEC","expected_signal":"NOFRAME"}', $w[0], $w[1], 0),
            @('falsche Route', '{"expected_route":"monitor"}', $w[0], $w[1], 1),
            @('Route statt eigener Antwort', '{"expected_route":null}', $w[0], $w[1], 1),
            @('eigene Antwort', '{"expected_route":null,"expected_mood":""}', $recs.selbst[0], 'Hallo!', 0),
            @('falsches Signal', '{"expected_route":"SPEC","expected_signal":"FRAME"}', $w[0], $w[1], 1),
            @('nicht woertlich', '{"expected_route":"SPEC","verbatim_relay":true}', $w[0], 'Ungefaehr zwoelf Euro.', 1),
            @('woertlich mit einem Rahmensatz', '{"expected_route":"SPEC","verbatim_relay":true}', $w[0], "Sehr wohl.`n`nEs sind 12 Euro.", 0),
            @('Text statt nur einer Reaktion', '{"expected_route":null,"expect_body_empty":true}', $recs.selbst[0], 'Hallo!', 1))) {
        $f = @(& $rf $c[1] $c[2] $c[3]); Assert-That ($f.Count -eq $c[4]) "Verteiler-Fall, $($c[0]): $($c[4]) Fehler ($($f -join '; '))"
    }
    # Der Verteiler rief erst den Fach-Agenten, der gab ab, dann den Waechter selbst: erlaubt nur mit expected_route_via.
    $via = New-Rec @(@('r', $null, 'orchestrator', 'done', 'NOFRAME'), @('c', 'r', $spec.Name, 'done', "Das gebe ich weiter.`nHANDOVER monitor"), @('d', 'r', 'monitor', 'done', 'Alles laeuft.')) @((& $call $spec.Name 'toolu_1'), (& $call 'monitor' 'toolu_2'))
    Assert-That (@(& $rf '{"expected_route":"monitor","expected_route_via":"SPEC"}' $via 'Alles laeuft.').Count -eq 0 -and @(& $rf '{"expected_route":"monitor"}' $via 'Alles laeuft.').Count -eq 1) 'Umweg ueber einen anderen Spezialisten nur mit expected_route_via'

    # Wiederholungen: mehrere Fehler einer Runde zaehlen einmal, ein Lauf ohne Runde (Vorbereitung gescheitert, Kostengrenze) zaehlt mit.
    $played = @(Expand-RepeatedCase @($cc, [pscustomobject]@{ id = 's1'; turns = @([pscustomobject]@{ text = 'hallo' }) }) 4)
    $res = { param($Id, $Rounds) [pscustomobject]@{ id = $Id; rounds = @($Rounds | ForEach-Object { [pscustomobject]@{ failures = @($_[0]); agents = @($_[1]) } }) } }
    $sum = @(Get-RouteCaseSummary $played @((& $res 'oc1#1' @(, @(@(), 'monitor'))), (& $res 's1#1' @(, @(@(), @()))), (& $res 'oc1#2' @(, @(@('Route', 'Signal'), @()))), (& $res 'oc1#3' @())))
    Assert-That (($sum -join '|') -ceq 'oc1: richtig 1/4 ((Abbruch) 2, (Router direkt) 1, monitor 1)') "Wiederholte Verteiler-Faelle: je Fall richtig x/n mit den gerufenen Zielen ($($sum -join '|'))"
    Assert-That (-not @(Get-RouteCaseSummary @($cc) @()).Count) 'ohne Wiederholung keine Zusammenfassung'
}
exit $failed
