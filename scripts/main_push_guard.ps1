#Requires -Version 7.6
# main_push_guard.ps1 -- Sperre fuer den Push auf main: Der Stand braucht einen gruenen GitHub-Lauf jedes Workflows
# (ci, free-gates, genericity), den dieser Push auf main ausloesen wuerde (Pfad-Filter aus .github/workflows/<name>.yml).
# Gruen wird ein Stand ueber den Integrations-Branch: die Laeufe seiner Anfrage nach main, oder von Hand
# scripts/dev/workflow_run.ps1 -Workflow <name> -Ref <branch> (ohne Suiten-Auswahl: ein Handstart mit Auswahl zaehlt nie), warten mit
# scripts/check_ci_status.ps1 -Wait. Regel: Skill /sprint-lead Abschnitt 3.
# Nur ein voller Lauf zaehlt (ein Lauf mit uebersprungenem Pruef-Teil nicht, Select-CiFullRun in scripts/lib/ci_wait.ps1).
# Aufrufer: .claude/hooks/dev_cycle_guard.ps1 (git push). Gilt nur auf der Owner-Maschine und nur fuer ein GitHub-Remote;
# ein Push des Owners im Terminal laeuft nicht durch den Hook.
# Voraussetzung: Netz zu api.github.com und ein GitHub-Token im Git-Credential-Store (wie git push); fehlt eins, Exit 2.
# Usage:
#   .\scripts\main_push_guard.ps1 [-Ref <ref>] [-Remote <name>] [-DestRef <zielname>]
#   ... -RunsFile <json>   Lauf-Liste aus einer Datei statt von GitHub (Test; auch ueber MAIN_PUSH_GUARD_RUNS_FILE,
#                          weil der Hook das Skript ohne Parameter startet); ausserhalb des Tests Exit 2
# Ohne Parameter gelten PRE_COMMIT_TO_REF, PRE_COMMIT_REMOTE_NAME, PRE_COMMIT_REMOTE_BRANCH, sonst HEAD und origin.
# Exit 0 = frei oder kein main-Push, 1 = Lauf fehlt oder nicht gruen, 2 = nicht pruefbar.
param(
    [string]$Ref,
    [string]$Remote,
    [string]$DestRef,
    [string]$RunsFile
)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
trap { Write-Host "  [FAIL] GitHub-Laeufe nicht pruefbar: $($_.Exception.Message)" -ForegroundColor Red; exit 2 }
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
. (Join-Path $PSScriptRoot 'lib\owner_machine.ps1')
. (Join-Path $PSScriptRoot 'lib\ci_wait.ps1')
. (Join-Path $PSScriptRoot 'lib\main_push.ps1')
. (Join-Path $PSScriptRoot 'lib\github_runs.ps1')
$u8 = New-Object System.Text.UTF8Encoding($false)
$Workflows = @('ci', 'free-gates', 'genericity')

if (-not $Ref) { $Ref = if ($env:PRE_COMMIT_TO_REF) { $env:PRE_COMMIT_TO_REF } else { 'HEAD' } }
if (-not $Remote) { $Remote = if ($env:PRE_COMMIT_REMOTE_NAME) { $env:PRE_COMMIT_REMOTE_NAME } else { 'origin' } }
if (-not $DestRef) { $DestRef = if ($env:PRE_COMMIT_REMOTE_BRANCH) { $env:PRE_COMMIT_REMOTE_BRANCH } else { 'HEAD' } }
if (-not $RunsFile) { $RunsFile = $env:MAIN_PUSH_GUARD_RUNS_FILE }
# Das Skript liegt im geprueften Repo selbst (der Test kopiert es in ein Wegwerf-Repo): darum ohne -ScriptRoot. Vor jedem
# fruehen Ausstieg, damit eine Lauf-Datei auch auf einem Weg ohne main-Push nie still durchgeht.
. (Join-Path $PSScriptRoot 'lib\session_role.ps1')
$why = if ($RunsFile) { Get-TestOnlySwitchReason -Switch RunsFile -MainRoot (Split-Path $PSScriptRoot -Parent) -OwnRepo -Instead 'Die Laeufe kommen von GitHub (auch MAIN_PUSH_GUARD_RUNS_FILE zaehlt als Lauf-Datei).' }
if ($why) { Write-Host "  [FAIL] $why" -ForegroundColor Red; exit 2 }

$dest = $DestRef -replace '^refs/heads/', ''
if ($dest -eq 'HEAD') { $dest = [string](& git -C $RepoRoot symbolic-ref --short -q HEAD) }
if ($dest -ne 'main') { exit 0 }
if (-not (Test-OwnerMachine (Get-MainCheckoutRoot $RepoRoot))) {
    Write-Host '  [skip] keine Owner-Maschine -> keine Pruefung der GitHub-Laeufe' -ForegroundColor DarkGray
    exit 0
}
# Rohe URL aus der Konfiguration: 'git remote get-url' wendet insteadOf-Umschreibungen an.
$url = [string](& git -C $RepoRoot config --get "remote.$Remote.url")
if ($url -notmatch 'github\.com[:/]') { exit 0 }

$tip = [string](& git -C $RepoRoot rev-parse --verify -q "$Ref^{commit}")
if (-not $tip) { Write-Host "  [FAIL] Stand '$Ref' nicht aufloesbar" -ForegroundColor Red; exit 2 }
$remoteMain = [string](& git -C $RepoRoot rev-parse --verify -q "refs/remotes/$Remote/main^{commit}")
if ($remoteMain) {
    & git -C $RepoRoot merge-base --is-ancestor $tip $remoteMain
    if ($LASTEXITCODE -eq 0) { exit 0 }   # nichts Neues fuer main
}

function Get-Runs([string]$Sha) {
    if ($RunsFile) { return @([System.IO.File]::ReadAllText($RunsFile, $u8) | ConvertFrom-Json) }
    return @(Get-WorkflowRuns "per_page=100&head_sha=$Sha")
}

# Geaenderte Dateien gegen das bekannte Remote-main; ohne diesen Stand gilt jeder Workflow als verlangt.
$required = @(Get-RequiredWorkflows $RepoRoot $remoteMain $tip $Workflows)
if ($required.Count -eq 0) { Write-Host '  [OK] dieser Push loest keinen der Workflows aus' -ForegroundColor Green; exit 0 }
# Aus der Test-Datei kommen keine Jobs: dort zaehlt jeder gruene Lauf.
$fetchJobs = if ($RunsFile) { $null } else { { param($id) Get-WorkflowRunJobs $id } }
$problems = @(Get-MainPushProblems $required (Get-Runs $tip) $tip $fetchJobs)
if ($problems.Count -eq 0) { Write-Host "  [OK] GitHub-Laeufe gruen: $($required -join ', ')" -ForegroundColor Green; exit 0 }

$short = $tip.Substring(0, 8)
Write-Host "  [FAIL] Stand $short ohne gruene GitHub-Laeufe ($($problems -join ', ')). Nach main fuehrt nur eine Anfrage: Integrations-Branch hochladen und die Anfrage oeffnen (docs/reference/sessions.md Release-Ablauf); sie startet die Laeufe." -ForegroundColor Red
exit 1
