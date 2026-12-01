#Requires -Version 7.6
# github_runs.ps1 -- Lauf-Liste der GitHub-Workflows dieses Repos, read-only. Token aus dem Git-Credential-Store (GCM,
# derselbe Weg wie git push), nie interaktiv. Dot-sourcen. Nutzer: scripts/check_ci_status.ps1, scripts/main_push_guard.ps1,
# scripts/dev/gate_timing_report.ps1.

function Get-GitHubToken {
    $env:GCM_INTERACTIVE = 'never'; $env:GIT_TERMINAL_PROMPT = '0'
    # Eingabe ueber eine Datei-Umleitung: das PS-5.1-Pipe an ein natives Programm verfaelscht die erste Zeile
    # (git: "missing protocol field").
    $f = Join-Path $env:TEMP ('gcf_' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        [System.IO.File]::WriteAllText($f, "protocol=https`nhost=github.com`n`n", (New-Object System.Text.UTF8Encoding($false)))
        $cred = cmd /c "git credential fill < `"$f`" 2>nul"
    } finally { Remove-Item $f -ErrorAction SilentlyContinue }
    $line = @($cred) | Where-Object { $_ -like 'password=*' } | Select-Object -First 1
    if ($line) { return $line.Substring(9) }
    return $null
}

# In GitHub Actions (GITHUB_ACTIONS=true) Repo und Token des Laufs; der Runner hat keinen Credential-Store.
function Invoke-GitHubRepoApi([string]$PathAndQuery) {
    if ($env:GITHUB_ACTIONS -eq 'true' -and $env:GITHUB_REPOSITORY -and $env:GITHUB_TOKEN) {
        $slug = $env:GITHUB_REPOSITORY; $tok = $env:GITHUB_TOKEN
    } else {
        $remote = (git -C $PSScriptRoot remote get-url origin).Trim()
        if ($remote -notmatch 'github\.com[:/]([^/]+)/([^/.]+)') { throw "kein GitHub-Remote: $remote" }
        $slug = "$($Matches[1])/$($Matches[2])"
        $tok = Get-GitHubToken
    }
    if (-not $tok) { throw 'kein GitHub-Token im Git-Credential-Store' }
    return Invoke-RestMethod -Uri "https://api.github.com/repos/$slug/$PathAndQuery" -TimeoutSec 8 `
        -Headers @{ Authorization = "Bearer $tok"; Accept = 'application/vnd.github+json'; 'User-Agent' = 'lifeagents-ci-check' }
}

# Get-WorkflowRuns <query> [-Workflow <datei.yml>] -> Laeufe aller Workflows bzw. nur die eines Workflows (Dateiname).
function Get-WorkflowRuns([string]$Query, [string]$Workflow) {
    $path = if ($Workflow) { "actions/workflows/$Workflow/runs" } else { 'actions/runs' }
    return (Invoke-GitHubRepoApi "${path}?$Query").workflow_runs
}

# Get-WorkflowRunJobs <run-id> -> Jobs eines Laufs (letzter Versuch; eine Seite reicht, die groesste Matrix hat < 100 Jobs).
function Get-WorkflowRunJobs([long]$RunId) {
    return (Invoke-GitHubRepoApi "actions/runs/$RunId/jobs?per_page=100").jobs
}
