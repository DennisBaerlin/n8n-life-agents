#Requires -Version 7.6
# exec_shape_test.ps1 -- Selbsttest fuer scripts/dev/exec_shape.ps1 (Form eines n8n-Laufs ohne Inhalt).
# gate: manual (e2 braucht eine Orchestrator-Execution im eigenen Verbund; laeuft lokal im Owner-Fenster, Aufnahme in die freien Gates steht als Fund im Backlog)
# Faelle:
#   (e1) erfundene flatted-Probe mit Verweisen, Zyklus, ungueltigem Feldnamen, JSON-null und Kanarien-Text -> erwartete Ausgabe Zeile fuer Zeile,
#        der Kanarien-Text erscheint nirgends; mit -Usage die main_route-Zeilen im Zeitfenster des Laufs und die Klasse.
#   (e2) dieselbe Ausgabe auf beiden Wegen: die juengste erfolgreiche Execution von agent.orchestrator.main_route im eigenen Verbund
#        per -ExecutionId und per live_read.ps1 -Local -SqlFile (Umleitung in eine Datei) -> -ExecutionDataFile.
#   (e3) kaputtes JSON -> nur error=parse_error (kein Stueck der Eingabe), unbekannte Id -> not_found, ohne runData -> no_rundata,
#        alte usage-Zeile ohne die neuen Felder -> "missing" und Klasse open.
# Voraussetzung fuer e2: Verbund (bootstrap_test_stack.ps1) mit mindestens einem Orchestrator-Lauf (z. B. conversation_test.ps1 -Id ct01).
# Aufruf: .\scripts\dev\exec_shape_test.ps1     Exit-Code = Anzahl FAIL.

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$Tool = Join-Path $PSScriptRoot 'exec_shape.ps1'
$Canary = 'CANARY_exec_shape_9d41'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) "exec_shape_test_$PID"
[void][System.IO.Directory]::CreateDirectory($tmp)

$failed = 0
function Pass([string]$m) { Write-Host "    [PASS] $m" -ForegroundColor Green }
function Fail([string]$m) { $script:failed++; Write-Host "    [FAIL] $m" -ForegroundColor Red }
function Write-TmpFile([string]$Name, [string]$Text) { $p = Join-Path $tmp $Name; [System.IO.File]::WriteAllText($p, $Text, $Utf8NoBom); return $p }
# Lauf in eigenem Prozess: Exit-Code und Ausgabe wie beim Aufruf durch die Leitung.
function Invoke-Tool([string[]]$ToolArgs) {
    $out = @(& pwsh -NoProfile -File $Tool @ToolArgs)
    return [pscustomobject]@{ Lines = @($out | ForEach-Object { "$_" }); Code = $LASTEXITCODE }
}
function Compare-Lines([string]$Label, [string[]]$Got, [string[]]$Want) {
    if (($Got -join "`n") -ceq ($Want -join "`n")) { Pass $Label; return }
    Fail "$Label`n      erwartet:`n        $($Want -join "`n        ")`n      bekommen:`n        $($Got -join "`n        ")"
}

Write-Host ''
Write-Host 'exec_shape-Test (gratis)'
Write-Host ('-' * 64)
try {
    # (e1) Index 0 = Wurzel; jeder Text ist ein Verweis auf eine Stelle der Liste. source -> 0 und self -> 16 sind Zyklen.
    $flat = @(
        [ordered]@{ resultData = '1' }
        [ordered]@{ runData = '2'; lastNodeExecuted = '3' }
        [ordered]@{ 'Relay compose' = '4'; 'Handover check' = '10' }
        'Relay compose'
        ,@('5')
        [ordered]@{ startTime = 1767225600000; executionTime = 40; executionStatus = '6'; source = '0'; data = '7' }
        'success'
        [ordered]@{ main = '8' }
        ,@('9')
        ,@('11')
        ,@('12')
        [ordered]@{ json = '13' }
        [ordered]@{ startTime = 1767225600100; executionTime = 900; executionStatus = '6'; data = '14' }
        [ordered]@{ body = '17'; reply_ok = $false; tool_called = $false; net_parts = 0; open = $false; has_text = $true; react_only = $false
            parts = '18'; 'bad key!' = '17'; meta = '16'; score = 1.5 }
        [ordered]@{ main = '15' }
        ,@('19')
        [ordered]@{ a = 1; self = '16' }
        $Canary
        ,@('17', '17')
        ,@('20')
        [ordered]@{ json = '21' }
        [ordered]@{ net = $true; agent = '17'; from_agent = $null }
    )
    $e1File = Write-TmpFile 'e1.dat' (ConvertTo-Json -InputObject $flat -Depth 5 -Compress)
    $row = { param($T, $Wf, $Extra) $o = [ordered]@{ t = $T; ev = 'usage'; id = 'x'; wf = $Wf; model = 'claude-haiku-5-5'; output_tokens = 5 }; foreach ($k in $Extra.Keys) { $o[$k] = $Extra[$k] }; $o }
    $usage = [ordered]@{ rows = @(
            (& $row '2025-12-31T23:59:58.000Z' 'agent.orchestrator.main_route' ([ordered]@{ stop = 'tool_use'; tool_uses = 1; texts = 0 }))
            (& $row '2026-01-01T00:00:00.300Z' 'agent.orchestrator.main_route' ([ordered]@{ stop = 'end_turn'; tool_uses = 0; texts = 0 }))
            (& $row '2026-01-01T00:00:00.500Z' 'agent.sample' ([ordered]@{ stop = 'end_turn'; tool_uses = 0; texts = 1 }))
        ); next_after = 'x'; has_more = $false }
    $e1Usage = Write-TmpFile 'e1_usage.json' ($usage | ConvertTo-Json -Depth 5 -Compress)
    $shapeLines = @(
        'node Handover check | runs=1 | status=success'
        '  net=true'
        '  agent=str:22'
        '  from_agent=null'
        'node Relay compose | runs=1 | status=success'
        '  body=str:22'
        '  reply_ok=false'
        '  tool_called=false'
        '  net_parts=0'
        '  open=false'
        '  has_text=true'
        '  react_only=false'
        '  parts=list:2'
        '  invalid=str:22'
        '  meta=obj:2'
        '  score=1.5'
        'route=none'
        'symptom=net'
    )
    $r = Invoke-Tool @('-ExecutionDataFile', $e1File)
    Compare-Lines '(e1) Form je Knoten, ungueltiger Feldname, Zyklus aufgeloest, Symptom' $r.Lines $shapeLines
    $r2 = Invoke-Tool @('-ExecutionDataFile', $e1File, '-Usage', $e1Usage)
    Compare-Lines '(e1) mit -Usage: nur main_route-Zeilen im Zeitfenster, Klasse' $r2.Lines ($shapeLines + @(
        'main_route stop=end_turn tool_uses=0 texts=0 output_tokens=5 tool_miss=none', 'class=C1'))
    if ($r.Code -eq 0 -and @($r.Lines + $r2.Lines | Where-Object { $_ -match 'CANARY' }).Count -eq 0) { Pass '(e1) Exit 0, der Kanarien-Text erscheint nirgends' }
    else { Fail "(e1) Exit $($r.Code) oder Kanarien-Text in der Ausgabe" }

    # (e3) Fehler nur als feste Codes, alte usage-Zeile.
    $bad = Invoke-Tool @('-ExecutionDataFile', (Write-TmpFile 'bad.dat' "[{`"resultData`":`"1`"}, `"$Canary"))
    Compare-Lines '(e3) kaputtes JSON -> nur parse_error' $bad.Lines @('error=parse_error')
    $noRun = Invoke-Tool @('-ExecutionDataFile', (Write-TmpFile 'norun.dat' '[{"resultData":"1"},{"error":"2"},"x"]'))
    Compare-Lines '(e3) ohne runData -> no_rundata' $noRun.Lines @('error=no_rundata')
    $oldUsage = Write-TmpFile 'old_usage.json' (([ordered]@{ rows = @((& $row '2026-01-01T00:00:00.300Z' 'agent.orchestrator.main_route' ([ordered]@{}))) }) | ConvertTo-Json -Depth 5 -Compress)
    $old = Invoke-Tool @('-ExecutionDataFile', $e1File, '-Usage', $oldUsage)
    Compare-Lines '(e3) alte usage-Zeile -> missing, Klasse open' @($old.Lines | Select-Object -Last 2) @(
        'main_route stop=missing tool_uses=missing texts=missing output_tokens=5 tool_miss=none', 'class=open')
    if ($bad.Code -ne 0 -and $noRun.Code -ne 0 -and @($bad.Lines | Where-Object { $_ -match 'CANARY|resultData' }).Count -eq 0) { Pass '(e3) Fehler-Exit ungleich 0, kein Stueck der Eingabe' }
    else { Fail "(e3) Exit $($bad.Code)/$($noRun.Code) oder Eingabe in der Ausgabe" }

    # (e2) beide Wege an einem echten Lauf des eigenen Verbunds.
    . (Join-Path $PSScriptRoot 'test_n8n_state.ps1')
    $conn = Get-TestN8nConnection
    $project = (Get-TestN8nTarget -Container $conn.Container).Project
    $live = Join-Path $RepoRoot 'scripts\live_read.ps1'
    $idSql = Write-TmpFile 'id.sql' "SELECT e.id FROM execution_entity e JOIN workflow_entity w ON w.id = e.""workflowId"" WHERE w.name = 'agent.orchestrator.main_route' AND e.status = 'success' ORDER BY e.id DESC LIMIT 1;"
    $execId = ((& pwsh -NoProfile -File $live -Local -Project $project -SqlFile $idSql) -join '').Trim()
    if ($execId -notmatch '^\d+$') { Fail "(e2) keine erfolgreiche Orchestrator-Execution im Verbund $project (vorher z. B. .\scripts\conversation_test.ps1 -Id ct01)" }
    else {
        $api = Invoke-Tool @('-ExecutionId', $execId)
        $dataSql = Write-TmpFile 'data.sql' "SELECT data FROM execution_data WHERE ""executionId"" = $execId;"
        $dat = Join-Path $tmp 'e2.dat'
        & pwsh -NoProfile -File $live -Local -Project $project -SqlFile $dataSql > $dat
        $file = Invoke-Tool @('-ExecutionDataFile', $dat)
        $routeLine = @($api.Lines | Where-Object { $_ -like 'route=*' })
        if ($api.Code -eq 0 -and $api.Lines.Count -gt 5 -and $routeLine.Count -eq 1) {
            Compare-Lines "(e2) Execution $execId -> -ExecutionId und live_read-Datei Zeichen fuer Zeichen gleich ($($api.Lines.Count) Zeilen, $($routeLine[0]))" $file.Lines $api.Lines
        } else { Fail "(e2) -ExecutionId $execId : Exit $($api.Code), $($api.Lines.Count) Zeilen: $($api.Lines -join ' | ')" }
    }
    $nf = Invoke-Tool @('-ExecutionId', '999999999')
    Compare-Lines '(e3) unbekannte Execution-Id -> not_found' $nf.Lines @('error=not_found')
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host ('-' * 64)
if ($failed) { Write-Host "$failed FAIL" -ForegroundColor Red } else { Write-Host 'alle gruen' -ForegroundColor Green }
exit $failed
