#Requires -Version 7.6
# main_push_guard_test.ps1 -- Regressionstest der main-Push-Sperre: Urteil (scripts/lib/main_push.ps1) an erfundenen
# Workflow-Texten und Lauf-Listen, scripts/main_push_guard.ps1 und sein Einsatz in .claude/hooks/dev_cycle_guard.ps1 als
# Kopie in einem Wegwerf-Repo. Das Remote traegt eine GitHub-Adresse, die git per insteadOf auf ein Wegwerf-Remote umlenkt;
# die Lauf-Liste kommt aus einer Datei. Kein Netz, kein Token, kein Substrat; alle Werte erfunden.
# Der Hook laeuft wie in settings.json ueber .claude/hooks/guard_gate.sh und lib/guard_dispatch.ps1 (Pflicht-Nachweis:
# kein Sperr-Fall faellt am Tor durch; scripts/lib/hook_runner.ps1, braucht Git-Bash). HOOK_VIA_GATE=0: direkt.
# Usage:  .\scripts\dev\main_push_guard_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$u8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\ci_wait.ps1')
. (Join-Path $PSScriptRoot '..\lib\main_push.ps1')
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
Clear-GitEnvironment
Set-HookTestContainerEnv
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$failed = 0
function Assert-True([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Got" -ForegroundColor Red; $script:failed++ }
}

$ciYaml = "name: ci`non:`n  push:`n    branches: [main]`n  pull_request:`n  workflow_dispatch:`njobs: {}`n"
$pathsYaml = "name: genericity`non:`n  workflow_dispatch:   # Handstart`n  push:`n    branches: [main]`n    paths:`n      - 'provisioning/**'`n      - 'packages/**'`n  pull_request:`n    paths:`n      - 'andere/**'`njobs: {}`n"
$ignoreYaml = "name: free-gates`non:`n  workflow_dispatch:`n  push:`n    branches: [main]`n    paths-ignore:`n      - '*.md'`n      - '**/CLAUDE.md'`n      - 'docs/**'`n      - '.claude/**'`njobs: {}`n"

Write-Host 'Pfad-Filter lesen:'
$fCi = Get-WorkflowPushFilter $ciYaml
$fPaths = Get-WorkflowPushFilter $pathsYaml
$fIgnore = Get-WorkflowPushFilter $ignoreYaml
Assert-True 'ohne Filter: beide Listen leer' ($fCi.Paths.Count -eq 0 -and $fCi.Ignore.Count -eq 0)
Assert-True 'paths: nur der push-Block zaehlt' ($fPaths.Paths.Count -eq 2 -and $fPaths.Paths -notcontains 'andere/**') "$($fPaths.Paths -join ',')"
Assert-True 'paths-ignore: vier Muster' ($fIgnore.Ignore.Count -eq 4 -and $fIgnore.Paths.Count -eq 0) "$($fIgnore.Ignore -join ',')"
$threw = $false
try { $null = Get-WorkflowPushFilter "on:`n  push:`n    paths: ['a/**']`n" } catch { $threw = $true }
Assert-True 'Inline-Liste wirft (nicht still zu wenig verlangen)' $threw

Write-Host 'Wuerde der Push den Workflow starten:'
Assert-True 'ohne Filter immer' (Test-WorkflowTriggered $fCi @('docs/package-contract.md'))
Assert-True 'paths: Datei im Ordner startet' (Test-WorkflowTriggered $fPaths @('docs/package-contract.md', 'provisioning/lib/update_runner.sh'))
Assert-True 'paths: nur fremde Dateien starten nicht' (-not (Test-WorkflowTriggered $fPaths @('docs/package-contract.md', 'scripts/check_ci_status.ps1')))
Assert-True 'paths-ignore: nur Ausnahmen starten nicht' (-not (Test-WorkflowTriggered $fIgnore @('README.md', 'scripts/CLAUDE.md', 'docs/reference/sessions.md', '.claude/skills/x/SKILL.md')))
Assert-True 'paths-ignore: eine andere Datei startet' (Test-WorkflowTriggered $fIgnore @('README.md', 'scripts/check_ci_status.ps1'))
Assert-True 'paths-ignore: *.md gilt nur im Wurzelordner' (Test-WorkflowTriggered $fIgnore @('tests/fixtures/README.md'))
$fNeg = Get-WorkflowPushFilter "on:`n  push:`n    paths:`n      - 'packages/**'`n      - '!**/CLAUDE.md'`njobs: {}`n"
Assert-True 'paths mit !: ausgenommene Datei startet nicht' (-not (Test-WorkflowTriggered $fNeg @('packages/core/CLAUDE.md', 'docs/x.md')))  # lint-ignore: erfundene Pfade
Assert-True 'paths mit !: andere Datei im Ordner startet' (Test-WorkflowTriggered $fNeg @('packages/core/CLAUDE.md', 'packages/core/contexts/x.md'))  # lint-ignore: erfundene Pfade
$fNegI = Get-WorkflowPushFilter "on:`n  push:`n    paths-ignore:`n      - 'docs/**'`n      - '!docs/site/**'`njobs: {}`n"
Assert-True 'paths-ignore mit !: wieder aufgenommene Datei startet' (Test-WorkflowTriggered $fNegI @('docs/site/x.md'))  # lint-ignore: erfundene Pfade
Assert-True 'paths-ignore mit !: sonst ausgenommen' (-not (Test-WorkflowTriggered $fNegI @('docs/reference/x.md')))  # lint-ignore: erfundene Pfade
$genText = [System.IO.File]::ReadAllText((Join-Path $repo '.github/workflows/genericity.yml'))
Assert-True 'genericity (echte Datei): CLAUDE.md eines Pakets startet nicht' (-not (Test-WorkflowTriggered (Get-WorkflowPushFilter $genText) @('packages/core/CLAUDE.md')))
# Anfragen starten immer (Pflicht-Check genericity-result darf nie haengen); den Filter wendet seen/gate an (ci_required_run_test).
$genPr = Get-WorkflowPushFilter $genText 'pull_request'
Assert-True 'genericity (echte Datei): kein Pfad-Filter an pull_request' ($genPr.Paths.Count -eq 0 -and $genPr.Ignore.Count -eq 0)
# Namen kommen woertlich (git_names.ps1); ein Zeilenumbruch darin darf weder ** abbrechen noch als Ende des Namens gelten.
Assert-True 'paths: ** trifft auch einen Namen mit Zeilenumbruch' (Test-WorkflowTriggered $fPaths @("provisioning/x`ny.sh"))  # lint-ignore: erfundene Pfade
Assert-True 'paths-ignore: Zeilenumbruch am Ende ist keine Ausnahme' (Test-WorkflowTriggered $fIgnore @("README.md`n"))
Assert-True 'Gegenfall: paths-ignore ohne Zeilenumbruch bleibt Ausnahme' (-not (Test-WorkflowTriggered $fIgnore @('README.md')))
Assert-True 'Gegenfall: paths trifft fremden Namen mit Zeilenumbruch nicht' (-not (Test-WorkflowTriggered $fPaths @("scripts/x`ny.ps1")))  # lint-ignore: erfundene Pfade

function New-Run([string]$Name, [string]$Sha, [string]$Status = 'completed', [string]$Conclusion = 'success', [string]$At = '2026-01-01T10:00:00Z') {
    return [pscustomobject]@{ name = $Name; path = ".github/workflows/$Name.yml"; head_sha = $Sha; status = $Status
        conclusion = $Conclusion; created_at = $At; id = 1; html_url = 'https://example.invalid/runs/1'; head_branch = 'integ/s1' }
}
$later = '2026-01-01T11:00:00Z'
function New-Runs([string]$Sha, [string[]]$Names) { return @($Names | ForEach-Object { New-Run $_ $Sha }) }
$all = @('ci', 'free-gates', 'genericity')
$shaA = 'a' * 40

Write-Host 'Urteil je Workflow:'
Assert-True 'alle gruen: frei' (@(Get-MainPushProblems $all (New-Runs $shaA $all) $shaA).Count -eq 0)
$p = @(Get-MainPushProblems $all @((New-Run 'ci' $shaA), (New-Run 'free-gates' $shaA 'completed' 'failure'), (New-Run 'genericity' $shaA 'in_progress' '')) $shaA)
Assert-True 'rot und laufend werden genannt' ($p.Count -eq 2 -and ($p -join ';') -eq 'free-gates: rot;genericity: laeuft noch') ($p -join ';')
$p = @(Get-MainPushProblems $all (New-Runs ('b' * 40) $all) $shaA)
Assert-True 'Laeufe auf anderem Stand zaehlen nicht' ($p.Count -eq 3 -and $p[0] -eq 'ci: kein Lauf') ($p -join ';')

foreach ($end in 'cancelled', 'skipped', 'timed_out') {
    $p = @(Get-MainPushProblems $all @((New-Run 'ci' $shaA 'completed' $end), (New-Run 'free-gates' $shaA), (New-Run 'genericity' $shaA)) $shaA)
    Assert-True "abgeschlossen $end ist kein Gruen" ($p.Count -eq 1 -and $p[0] -eq 'ci: rot') ($p -join ';')
}

Write-Host 'Nur ein voller Lauf zaehlt (mit Jobs: Marken-Job des Pruef-Teils, Select-CiFullRun):'
$fullJobs = { param($id) @([pscustomobject]@{ name = 'stack-seed'; conclusion = 'success' }, [pscustomobject]@{ name = 'linux-setup'; conclusion = 'success' }) }
$skipJobs = { param($id) @([pscustomobject]@{ name = 'stack-seed'; conclusion = 'skipped' }, [pscustomobject]@{ name = 'linux-setup'; conclusion = 'skipped' }) }
$mainRuns = @($all | ForEach-Object { $r = New-Run $_ $shaA; $r.head_branch = 'main'; $r })
Assert-True 'volle Laeufe: frei' (@(Get-MainPushProblems $all $mainRuns $shaA $fullJobs).Count -eq 0)
$p = @(Get-MainPushProblems $all $mainRuns $shaA $skipJobs)
Assert-True 'Pruef-Teil uebersprungen: free-gates und genericity gesperrt, ci nicht' ($p.Count -eq 2 -and ($p -join ';') -eq 'free-gates: Pruef-Teil uebersprungen;genericity: Pruef-Teil uebersprungen') ($p -join ';')
$p = @(Get-MainPushProblems $all $mainRuns $shaA { param($id) throw 'API weg' })
Assert-True 'Jobs nicht lesbar: nicht voll' ($p.Count -eq 2) ($p -join ';')
Assert-True 'ohne Jobs zaehlt der gruene Lauf (Test-Datei)' (@(Get-MainPushProblems $all $mainRuns $shaA).Count -eq 0)

Write-Host 'Handstart mit Suiten-Auswahl (free-gates.yml, Merker im run-name) zaehlt nie:'
$part = New-Run 'free-gates' $shaA 'completed' 'success' $later
$part | Add-Member display_title 'free-gates [Auswahl] backup'; $part | Add-Member event 'workflow_dispatch'
$p = @(Get-MainPushProblems $all @((New-Run 'ci' $shaA), $part, (New-Run 'genericity' $shaA)) $shaA)
Assert-True 'nur Auswahl-Lauf gruen: gesperrt' ($p.Count -eq 1 -and $p[0] -eq 'free-gates: kein Lauf') ($p -join ';')
$p = @(Get-MainPushProblems $all @((New-Run 'ci' $shaA), (New-Run 'free-gates' $shaA 'completed' 'failure'), $part, (New-Run 'genericity' $shaA)) $shaA)
Assert-True 'juengerer Auswahl-Lauf ueberdeckt Rot nicht' ($p.Count -eq 1 -and $p[0] -eq 'free-gates: rot') ($p -join ';')

$id = [guid]::NewGuid().ToString('N').Substring(0, 12)
$sandbox = Join-Path $env:TEMP "main_push_guard_$id"
$bare = Join-Path $env:TEMP "main_push_remote_$id"
$runsFile = Join-Path $env:TEMP "main_push_runs_$id.json"
$wtDir = Join-Path $env:TEMP "main_push_wt_$id"
New-Item -ItemType Directory -Force $sandbox, $bare | Out-Null
$fakeUrl = 'https://github.com/beispiel/repo.git'
$guard = Join-Path $sandbox 'scripts\main_push_guard.ps1'
$hook = Join-Path $sandbox '.claude\hooks\dev_cycle_guard.ps1'

function Set-Runs([object[]]$Runs) {
    $json = if ($Runs.Count -eq 0) { '[]' } else { ConvertTo-Json -InputObject @($Runs) -Depth 4 }
    [System.IO.File]::WriteAllText($runsFile, $json, $u8)
}
function Get-Sha([string]$Rev) { return [string](& git -C $sandbox rev-parse $Rev) }
# Neuer Zweig vom veroeffentlichten Stand mit einem Commit je Datei; liefert den Hash.
function New-Scenario([string]$Branch, [string[]]$Files, [string]$From = 'origin/main') {
    Invoke-SandboxGit @('checkout', '-q', '-B', $Branch, $From)
    foreach ($f in $Files) { Add-Content -LiteralPath (Join-Path $sandbox $f) -Value "zeile $Branch" -Encoding UTF8 }
    Invoke-SandboxGit @('add', '-A')
    Invoke-SandboxGit @('commit', '-q', '-m', "aendert $($Files -join ' ')")
    return Get-Sha 'HEAD'
}
function Invoke-Guard([string[]]$ScriptArgs) {
    $null = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $guard @ScriptArgs -RunsFile $runsFile); return $LASTEXITCODE
}
function Assert-Exit([string]$Name, [int]$Expect, [int]$Got) { Assert-True $Name ($Got -eq $Expect) "(erwartet Exit $Expect, got $Got)" }
# Rohe Ausgabe des Hooks (Entscheidung als JSON, leer = keine).
function Get-HookOutput([string]$Command) {
    $payload = @{ tool_name = 'Bash'; tool_input = @{ command = $Command }; cwd = $sandbox } | ConvertTo-Json -Compress -Depth 5
    return Invoke-HookProcess -Hook $hook -Payload $payload -Tool 'Bash' -WorkingDirectory $sandbox
}
# Hook-Entscheidung: 'main' (main-Push-Sperre), 'deny' (andere Sperre, z. B. Pruefstempel), 'free'.
function Get-HookVerdict([string]$Command) {
    $out = Get-HookOutput $Command
    if ($out -match '"permissionDecision":"deny"' -and $out -match 'MAIN-PUSH GESPERRT') { return 'main' }
    if ($out -match '"permissionDecision":"deny"') { return 'deny' }
    return 'free'
}
function Assert-Hook([string]$Name, [bool]$ExpectMain, [string]$Command) {
    $v = Get-HookVerdict $Command
    Assert-True $Name (($v -eq 'main') -eq $ExpectMain) "(erwartet main-Sperre=$ExpectMain, got $v)"
}
$publish = 'git ' + 'push origin'

try {
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('init', '-q', '--bare', '-b', 'main', $bare)
    New-Item -ItemType Directory -Force (Join-Path $sandbox '.claude\hooks') | Out-Null
    Copy-HookSet (Join-Path $sandbox '.claude\hooks') @('.claude\hooks\dev_cycle_guard.ps1')
    foreach ($name in 'privacy_lint.ps1', 'owner_fact_lint.ps1', 'privacy_outgoing.ps1', 'privacy_review_stamp.ps1', 'release_pin_guard.ps1', 'main_push_guard.ps1',
        'ratchet_guard.ps1', 'lib\ratchet.ps1', 'lib\owner_vermerk.ps1', 'lib\owner_machine.ps1', 'lib\ui_text_review.ps1', 'lib\release_images.ps1', 'lib\ci_wait.ps1', 'lib\main_push.ps1', 'lib\session_role.ps1', 'lib\git_names.ps1', 'lib\github_runs.ps1', 'lib\github_app.ps1', 'lib\lint_allowlist.ps1', 'build\privacy_lint_allowlist.json') {
        $dst = Join-Path $sandbox "scripts\$name"
        New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
        Copy-Item (Join-Path $repo "scripts\$name") $dst
    }
    Write-SandboxFile '.gitignore' ".local/`n.env`n"
    Write-SandboxFile '.env' "OWNER_CHAT_ID=12345678`n"
    Write-SandboxFile '.local\privacy_denylist.txt' "Zauberwort`n"
    Write-SandboxFile '.github\workflows\ci.yml' $ciYaml
    Write-SandboxFile '.github\workflows\genericity.yml' $pathsYaml
    Write-SandboxFile '.github\workflows\free-gates.yml' $ignoreYaml
    Write-SandboxFile 'provisioning\compose\compose.yml' "x-images:`n  master: neutral`n"
    Write-SandboxFile 'provisioning\a.sh' "echo a`n"
    Write-SandboxFile 'docs\d.md' "d`n"
    Invoke-SandboxGit @('add', '-A')
    Invoke-SandboxGit @('commit', '-q', '-m', 'eins')
    Invoke-SandboxGit @('remote', 'add', 'origin', $fakeUrl)
    Invoke-SandboxGit @('config', "url.$($bare -replace '\\', '/').insteadOf", $fakeUrl)
    Invoke-SandboxGit @('push', '-q', 'origin', 'main')
    $toMain = @('-Remote', 'origin', '-DestRef', 'main')

    Write-Host 'Skript, Code-Aenderung:'
    $code = New-Scenario 'code' @('provisioning\a.sh')
    Set-Runs @()
    Assert-Exit 'kein Lauf: Exit 1' 1 (Invoke-Guard (@('-Ref', 'code') + $toMain))
    Set-Runs (New-Runs $code $all)
    Assert-Exit 'alle drei gruen: Exit 0' 0 (Invoke-Guard (@('-Ref', 'code') + $toMain))
    Set-Runs @((New-Run 'ci' $code), (New-Run 'free-gates' $code), (New-Run 'genericity' $code 'in_progress' ''))
    Assert-Exit 'einer laeuft noch: Exit 1' 1 (Invoke-Guard (@('-Ref', 'code') + $toMain))
    Set-Runs @()
    Assert-Exit 'Ziel ist ein anderer Branch: Exit 0' 0 (Invoke-Guard @('-Ref', 'code', '-Remote', 'origin', '-DestRef', 'code'))
    Assert-Exit 'refs/heads/main zaehlt als main: Exit 1' 1 (Invoke-Guard @('-Ref', 'code', '-Remote', 'origin', '-DestRef', 'refs/heads/main'))
    Assert-Exit 'Stand liegt schon auf main: Exit 0' 0 (Invoke-Guard (@('-Ref', 'origin/main') + $toMain))

    Write-Host 'Lauf-Datei nur im Testbetrieb (echtes Skript, Ziel kein main: ohne die Pruefung waere das Exit 0):'
    $realGuard = Join-Path $repo 'scripts\main_push_guard.ps1'
    $o = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $realGuard -Ref HEAD -DestRef code -RunsFile $runsFile) -join "`n"
    Assert-True 'echtes Repo mit -RunsFile: Exit 2' ($LASTEXITCODE -eq 2 -and $o -match '-RunsFile abgelehnt: Die Laeufe kommen von GitHub' -and $o -notmatch 'MainRoot|Temp') $o
    $env:MAIN_PUSH_GUARD_RUNS_FILE = $runsFile
    try { $null = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $realGuard -Ref HEAD -DestRef code); $code2 = $LASTEXITCODE }
    finally { $env:MAIN_PUSH_GUARD_RUNS_FILE = $null }
    Assert-Exit 'echtes Repo mit MAIN_PUSH_GUARD_RUNS_FILE: Exit 2' 2 $code2
    $null = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $realGuard -Ref HEAD -DestRef code)
    Assert-Exit 'Gegenfall: echtes Repo ohne Lauf-Datei, Ziel kein main: Exit 0' 0 $LASTEXITCODE
    # Ein Arbeitsordner unter Temp teilt die Haken seines Repos; die Skript-Kopie darin darf keine Lauf-Datei annehmen.
    # Gegenfall ist 'Ziel ist ein anderer Branch: Exit 0' oben: dieselbe Lauf-Datei im eigenstaendigen Wegwerf-Repo.
    Invoke-SandboxGit @('worktree', 'add', '-q', '--detach', $wtDir, 'code')
    $o = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $wtDir 'scripts\main_push_guard.ps1') -Ref HEAD -DestRef code -RunsFile $runsFile) -join "`n"
    Assert-True 'Arbeitsordner eines Wegwerf-Repos unter Temp mit -RunsFile: Exit 2' ($LASTEXITCODE -eq 2 -and $o -match '-RunsFile abgelehnt') $o

    Write-Host 'Skript, Pfad-Filter:'
    $doc = New-Scenario 'doku' @('docs\d.md')
    Set-Runs @()
    Assert-Exit 'nur Doku, kein Lauf: Exit 1 (ci laeuft immer)' 1 (Invoke-Guard (@('-Ref', 'doku') + $toMain))
    Set-Runs (New-Runs $doc @('ci'))
    Assert-Exit 'nur Doku, ci gruen: Exit 0' 0 (Invoke-Guard (@('-Ref', 'doku') + $toMain))
    $scr = New-Scenario 'skript' @('docs\d.md', '.gitignore')
    Set-Runs (New-Runs $scr @('ci'))
    Assert-Exit 'Datei ausserhalb der Ausnahmen, free-gates fehlt: Exit 1' 1 (Invoke-Guard (@('-Ref', 'skript') + $toMain))
    Set-Runs (New-Runs $scr @('ci', 'free-gates'))
    Assert-Exit 'ci + free-gates gruen, genericity nicht verlangt: Exit 0' 0 (Invoke-Guard (@('-Ref', 'skript') + $toMain))

    Write-Host 'Pfad-Filter, Namen mit " und \r (unter Windows nur ueber den Index anlegbar):'
    foreach ($odd in @('provisioning/x"y.sh', "provisioning/x`ry.sh")) {  # lint-ignore: erfundene Pfade
        Invoke-SandboxGit @('checkout', '-q', '-B', 'odd', 'origin/main')
        $blob = ("zeile`n" | & git -C $sandbox hash-object -w --stdin).Trim()
        Invoke-SandboxGit @('-c', 'core.protectNTFS=false', 'update-index', '--add', '--cacheinfo', "100644,$blob,$odd")
        Invoke-SandboxGit @('commit', '-q', '-m', 'seltsamer Name')
        $need = @(Get-RequiredWorkflows $sandbox 'origin/main' 'odd')
        Assert-True "genericity verlangt fuer $(($odd -replace "`r", '\r'))" ($need -contains 'genericity') ($need -join ',')
    }
    $need = @(Get-RequiredWorkflows $sandbox 'origin/main' 'doku')
    Assert-True 'Gegenfall: nur Doku verlangt nur ci' (($need -join ',') -eq 'ci') ($need -join ',')

    Write-Host 'Skript, Pin-Commit ohne Ausnahme (den schreibt version.yml bei GitHub):'
    $base = New-Scenario 'pin' @('provisioning\a.sh')
    Add-Content -LiteralPath (Join-Path $sandbox 'provisioning\compose\compose.yml') -Value '  pin: neu' -Encoding UTF8
    Invoke-SandboxGit @('commit', '-q', '-am', 'chore(release): pin master image')
    Set-Runs (New-Runs $base $all)
    Assert-Exit 'Laeufe des Elternstands zaehlen nicht: Exit 1' 1 (Invoke-Guard (@('-Ref', 'pin') + $toMain))
    $o = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $guard -Ref pin @toMain -RunsFile $runsFile) -join "`n"
    Assert-True 'Meldung nennt den Stand selbst' ($o -match "Stand $((Get-Sha 'pin').Substring(0, 8)) ohne gruene GitHub-Laeufe") $o
    Set-Runs (New-Runs (Get-Sha 'pin') $all)
    Assert-Exit 'eigene gruene Laeufe: Exit 0' 0 (Invoke-Guard (@('-Ref', 'pin') + $toMain))
    Invoke-SandboxGit @('checkout', '-q', 'code')
    Set-Runs ((New-Runs $code $all) + @($all | ForEach-Object { New-Run $_ $code 'in_progress' '' $later }))
    Assert-Exit 'gruen, juengerer laeuft noch bleibt gesperrt: Exit 1' 1 (Invoke-Guard (@('-Ref', 'code') + $toMain))

    Write-Host 'Hook:'
    Invoke-SandboxGit @('checkout', '-q', 'code')
    Set-Runs @()
    $env:MAIN_PUSH_GUARD_RUNS_FILE = $runsFile
    Assert-Hook 'main-Push ohne Lauf gesperrt'        $true  "$publish code:main"
    Assert-Hook 'Branch-Push: keine main-Sperre'      $false "$publish code"
    Assert-Hook 'zwei Pushes in einem Befehl (;): der zweite nach main wird geprueft'  $true "$publish code; $publish code:main"
    Assert-Hook 'zwei Pushes in einem Befehl (&&): der zweite nach main wird geprueft' $true "$publish code && $publish code:main"
    foreach ($sw in '--all', '--mirror', '--branches', '--al', '--mirr') {   # git nimmt auch den eindeutigen Anfang einer langen Option
        $o = Get-HookOutput "$publish $sw"
        Assert-True "$sw nennt die Ziele nicht: gesperrt mit eigenem Hinweis" ($o -match '"permissionDecision":"deny"' -and $o -match 'Ziele nicht genannt' -and $o -notmatch 'Commit-Message') $o
    }
    Set-Runs (New-Runs $code $all)
    Assert-Hook 'main-Push mit gruenen Laeufen: keine main-Sperre' $false "$publish code:main"

    Write-Host 'Nicht pruefbar und Grenzen:'
    Remove-Item -LiteralPath $runsFile
    Assert-Exit 'Lauf-Liste nicht lesbar: Exit 2' 2 (Invoke-Guard (@('-Ref', 'code') + $toMain))
    Assert-Hook 'Lauf-Liste nicht lesbar: gesperrt'   $true  "$publish code:main"
    Set-Runs @()
    Invoke-SandboxGit @('remote', 'set-url', 'origin', ($bare -replace '\\', '/'))
    Assert-Exit 'kein GitHub-Remote: Exit 0' 0 (Invoke-Guard (@('-Ref', 'code') + $toMain))
    Invoke-SandboxGit @('remote', 'set-url', 'origin', $fakeUrl)
    Remove-Item -LiteralPath (Join-Path $sandbox '.local\privacy_denylist.txt'), (Join-Path $sandbox '.env')
    Assert-Exit 'keine Owner-Maschine: Exit 0' 0 (Invoke-Guard (@('-Ref', 'code') + $toMain))
    Write-SandboxFile '.local\privacy_denylist.txt' "Zauberwort`n"
    Remove-Item -LiteralPath $guard
    Assert-Hook 'Skript fehlt: gesperrt'              $true  "$publish code:main"
} finally {
    $env:MAIN_PUSH_GUARD_RUNS_FILE = $null
    Remove-Item -LiteralPath $sandbox, $bare, $wtDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $runsFile -Force -ErrorAction SilentlyContinue
}
Write-Host "main_push_guard_test: $failed Fehler."
exit $failed
