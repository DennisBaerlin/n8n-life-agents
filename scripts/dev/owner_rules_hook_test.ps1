#Requires -Version 7.6
# owner_rules_hook_test.ps1 -- Hook .claude/hooks/enforce_owner_rules.ps1 wie in settings.json ueber guard_gate.sh und
# lib/guard_dispatch.ps1 (scripts/lib/hook_runner.ps1; die anderen Waechter sind stumme Attrappen, es entscheidet nur dieser):
# jede Charta-Sperre fuer Shell-Befehle sperrt ihren Fall und laesst die Gegenprobe durch. Die Regeln selbst prueft
# scripts/dev/rule_guards_test.ps1 ausfuehrlich; hier zaehlt der Weg vom Tool-Aufruf bis zum deny. Wegwerf-Repo, kein Netz (die GitHub-Laeufe
# der Sperre R13 liefert eine Attrappe von github_runs.ps1 aus fake_runs.json).
# Usage:  .\scripts\dev\owner_rules_hook_test.ps1    Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\owner_vermerk.ps1')
. (Join-Path $PSScriptRoot '..\lib\merge_record.ps1')
$sandbox = Join-Path $env:TEMP ('owner_rules_hook_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$failed = 0

function Test-Case([string]$Name, [bool]$ExpectDeny, [string]$Command, [string]$Session = 'local_lead', [string]$Cwd = $sandbox, [string]$Contains = '') {
    $payload = @{ tool_name = 'PowerShell'; tool_input = @{ command = $Command }; cwd = $Cwd } | ConvertTo-Json -Compress -Depth 5
    $out = Invoke-HookProcess -Hook $script:hook -Payload $payload -Tool 'PowerShell' -Env @{ CLAUDE_CODE_HOST_SESSION_ID = $Session } -RemoveGitEnv
    $denied = $out -match '"permissionDecision":"deny"'
    $ok = ($denied -eq $ExpectDeny) -and (-not $Contains -or $out.Contains($Contains))
    if ($ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name (deny erwartet=$ExpectDeny, Ausgabe: $out)" -ForegroundColor Red; $script:failed++ }
}

try {
    Clear-GitEnvironment
    New-Item -ItemType Directory -Force $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    $hookDir = Join-Path $sandbox '.claude\hooks'
    Copy-HookSet $hookDir @('.claude\hooks\enforce_owner_rules.ps1')
    $script:hook = Join-Path $hookDir 'enforce_owner_rules.ps1'
    New-Item -ItemType Directory -Force (Join-Path $sandbox 'scripts\lib') | Out-Null
    foreach ($l in 'rule_guards.ps1', 'owner_vermerk.ps1', 'ui_text_review.ps1', 'ci_wait.ps1', 'session_role.ps1', 'merge_record.ps1') { Copy-Item (Join-Path $PSScriptRoot "..\lib\$l") (Join-Path $sandbox 'scripts\lib\') }
    # Attrappe statt github_runs.ps1: liest die Laeufe aus fake_runs.json neben sich; ohne Datei antwortet GitHub "nicht".
    Write-SandboxFile 'scripts\lib\github_runs.ps1' @'
function Get-WorkflowRuns([string]$Query, [string]$Workflow) {
    $f = Join-Path $PSScriptRoot 'fake_runs.json'
    if (-not (Test-Path -LiteralPath $f)) { throw 'offline' }
    return (ConvertFrom-Json ([System.IO.File]::ReadAllText($f))).workflow_runs
}
'@
    $fakeRuns = Join-Path $sandbox 'scripts\lib\fake_runs.json'
    function Set-FakeRuns([string[]]$Workflows, [string]$Sha) {
        $runs = @($Workflows | ForEach-Object {
                @{ name = $_; path = ".github/workflows/$_.yml"; head_sha = $Sha; status = 'completed'; conclusion = 'success'; event = 'pull_request'
                    display_title = 'x'; created_at = '2026-01-01T10:00:00Z'; head_branch = 'feat/ui'; pull_requests = @() } })
        [System.IO.File]::WriteAllText($fakeRuns, (@{ workflow_runs = $runs } | ConvertTo-Json -Depth 6))
    }
    Write-SandboxFile '.gitignore' ".claude/`n.local/`nscripts/`n"
    Write-SandboxFile 'readme.txt' "eins`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    Invoke-SandboxGit @('branch', 'integ/s1')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/ui')
    Write-SandboxFile 'packages/core/locales/de.json' "{`n  `"core.demo.x`": `"Hallo`"`n}`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'text')
    $uiHead = ([string](& git -C $sandbox rev-parse HEAD)).Trim()
    Invoke-SandboxGit @('checkout', '-q', 'integ/s1')
    # Anmeldung der Leitung wie scripts/lib/sprint_start.ps1 (Register-SprintLead) sie schreibt.
    New-Item -ItemType Directory -Force (Join-Path $sandbox '.claude\sprint') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\lead.json'), "{ `"id`": `"local_lead`", `"sprint`": `"s1`", `"since`": `"2026-01-01T00:00:00Z`" }`n")
    $leadPush = Join-Path $sandbox '.claude\worktrees\lead-push'
    New-Item -ItemType Directory -Force $leadPush | Out-Null

    Write-Host '(1) Gates nie umgehen'
    Test-Case 'commit --no-verify gesperrt' $true 'git commit --no-verify -m x' -Contains 'GATE-SPERRE'
    Test-Case 'commit normal frei' $false 'git commit -m x'
    Test-Case 'git status frei' $false 'git status'

    Write-Host '(2) Push'
    Test-Case 'Unter-Session pusht: gesperrt' $true 'git push origin feat/ui' 'local_child'
    Test-Case 'Leitung pusht aus fremdem Ordner: gesperrt' $true 'git push origin feat/ui' -Contains 'lead-push'
    Test-Case 'Leitung pusht aus lead-push: frei' $false 'git push origin feat/ui' -Cwd $leadPush
    Test-Case 'Leitung pusht main ohne Vermerk: gesperrt' $true 'git push origin main' -Cwd $leadPush

    Write-Host '(3) Abnahme vor Merge nach integ'
    Test-Case 'Merge mit Nutzer-Text ohne Abnahme: gesperrt' $true 'git merge feat/ui' -Contains 'ABNAHME-SPERRE'
    $vp = Get-OwnerVermerkPath $sandbox 'abnahme' $uiHead
    New-Item -ItemType Directory -Force (Split-Path $vp) | Out-Null
    [System.IO.File]::WriteAllText($vp, "Art: abnahme`nRef: $uiHead`nWortlaut: ja, passt`n")
    Test-Case 'Merge mit Abnahme, GitHub nicht erreichbar: gesperrt' $true 'git merge feat/ui' -Contains 'nicht abrufbar'
    Set-FakeRuns @('free-gates', 'genericity') $uiHead
    Test-Case 'Merge mit Abnahme, ci fehlt: gesperrt' $true 'git merge feat/ui' -Contains 'ci (kein Lauf)'
    Set-FakeRuns @('ci') $uiHead
    Test-Case 'Merge mit Abnahme und gruenem ci, ohne Beleg der Pruefung: gesperrt' $true 'git merge feat/ui' -Contains 'EINSPIEL-SPERRE'
    $rec = Get-MergeRecordPath $sandbox 's1' 'p1' $uiHead
    New-Item -ItemType Directory -Force (Split-Path $rec) | Out-Null
    [System.IO.File]::WriteAllText($rec, (ConvertTo-MergeRecordText 's1' 'p1' 'feat/ui' $uiHead '2026-01-01T10:00:00Z' 'integ/s1-anders'))
    Test-Case 'Merge mit Beleg fuer einen anderen Sammel-Zweig: gesperrt' $true 'git merge feat/ui' -Contains 'EINSPIEL-SPERRE'
    [System.IO.File]::WriteAllText($rec, (ConvertTo-MergeRecordText 's1' 'p1' 'feat/ui' $uiHead '2026-01-01T10:00:00Z' 'integ/s1'))
    Test-Case 'Merge mit Abnahme, gruenem ci und Beleg: frei (Gegenprobe)' $false 'git merge feat/ui'

    Write-Host '(3b) Gruen vor Merge nach integ'
    Set-FakeRuns @() $uiHead
    Test-Case 'cherry-pick ohne gruene Laeufe: gesperrt' $true 'git cherry-pick feat/ui' -Contains 'GRUEN-SPERRE'
    $vg = Get-OwnerVermerkPath $sandbox 'merge-ungeprueft' $uiHead
    [System.IO.File]::WriteAllText($vg, "Art: merge-ungeprueft`nRef: $uiHead`nWortlaut: ja, ohne Pruefung`n")
    Test-Case 'cherry-pick mit Vermerk merge-ungeprueft und Beleg: frei' $false 'git cherry-pick feat/ui'
    Remove-Item -LiteralPath $rec -Force
    Test-Case 'cherry-pick mit Vermerk merge-ungeprueft, ohne Beleg: gesperrt' $true 'git cherry-pick feat/ui' -Contains 'EINSPIEL-SPERRE'

    Write-Host '(4) Fail-closed'
    Remove-Item (Join-Path $sandbox 'scripts\lib\rule_guards.ps1')
    Test-Case 'Bibliothek fehlt: gesperrt' $true 'git status'
} finally { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }

if ($failed) { Write-Host "owner_rules_hook_test: $failed Fehler" -ForegroundColor Red } else { Write-Host 'owner_rules_hook_test: alle gruen' -ForegroundColor Green }
exit $failed
