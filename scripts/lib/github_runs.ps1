#Requires -Version 7.6
# github_runs.ps1 -- Lauf-Liste der GitHub-Workflows dieses Repos, read-only. Am Rechner Token von Claudes App-Kennung
# (scripts/lib/github_app.ps1), nie der Git-Zugang des Owners; fehlt der App-Schluessel, wirft jeder Abruf mit Nennung der Datei. In
# GitHub Actions GITHUB_TOKEN des Laufs. Dot-sourcen. Nutzer u. a. scripts/check_ci_status.ps1, scripts/main_push_guard.ps1.
. (Join-Path $PSScriptRoot 'github_app.ps1')

function Get-GitHubToken([string]$Slug) { return (Get-GitHubAppToken -Slug $Slug) }

# In GitHub Actions (GITHUB_ACTIONS=true) Repo und Token des Laufs; der Runner hat keinen App-Schluessel.
function Invoke-GitHubRepoApi([string]$PathAndQuery) {
    if ($env:GITHUB_ACTIONS -eq 'true' -and $env:GITHUB_REPOSITORY -and $env:GITHUB_TOKEN) {
        $slug = $env:GITHUB_REPOSITORY; $tok = $env:GITHUB_TOKEN
    } else {
        $remote = (git -C $PSScriptRoot remote get-url origin).Trim()
        if ($remote -notmatch 'github\.com[:/]([^/]+)/([^/.]+)') { throw "kein GitHub-Remote: $remote" }
        $slug = "$($Matches[1])/$($Matches[2])"
        $tok = Get-GitHubToken $slug
    }
    return Invoke-RestMethod -Uri "https://api.github.com/repos/$slug/$PathAndQuery" -TimeoutSec 20 `
        -Headers @{ Authorization = "Bearer $tok"; Accept = 'application/vnd.github+json'; 'User-Agent' = 'lifeagents-ci-check' }
}

# Get-PullRequestInfo <Nummer oder Adresse> -> @{ Base; HeadOid; Files } fuer die Merge-Sperre (scripts/lib/rule_guards.ps1), sonst $null.
# Token der App (Invoke-GitHubRepoApi), nie gh: Die Sperre laeuft im Hook-Prozess ohne Anmeldung des Owners, und 60 anonyme Abrufe je Stunde
# koennten sie lahmlegen. Nur eine Nummer oder die Adresse dieses Repos ergibt eine Abfrage; leere Auswahl und Zweigname loest gh im Ordner
# des Befehls ueber den Upstream auf, den die Sperre nicht kennt (eine andere Anfrage geprueft als zusammengefuehrt). $null bei jedem Fehler,
# jeder Luecke (Pfad-Zahl gegen changed_files, doppelter Pfad, anderer Kopf-Hash nach dem Blaettern) und nach 12 s: unvollstaendig ist nie frei.
# -Api { param($pfad) } und -Slug nur fuer den Test.
function Get-PullRequestInfo([string]$Selector, [scriptblock]$Api, [string]$Slug) {
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        if (-not $Api) { $Api = { param($p) Invoke-GitHubRepoApi $p } }
        if (-not $Slug) { $Slug = Get-GitHubRepoSlug $PSScriptRoot }
        $s = "$Selector".Trim()
        if ($s -match '^\d+$') { $n = $s }
        elseif ($s -match '^https://github\.com/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)/pull/(\d+)/?$' -and "$($Matches[1])/$($Matches[2])" -ieq $Slug) { $n = $Matches[3] }
        else { return $null }
        $pr = & $Api "pulls/$n"
        $head = "$($pr.head.sha)"; $base = "$($pr.base.ref)"; $count = "$($pr.changed_files)"
        if (-not $base -or $head -notmatch '^[0-9a-f]{40}$' -or $count -notmatch '^\d+$') { return $null }
        $paths = [System.Collections.Generic.List[string]]::new()
        for ($page = 1; $page -le 30; $page++) {
            if ($sw.Elapsed.TotalSeconds -gt 12) { return $null }
            # Invoke-RestMethod gibt die JSON-Liste als ein einziges Objekt aus, @() allein zaehlte 1; die Pipe zaehlt auf (rule_guards_test 7c)
            $f = @(& $Api "pulls/$n/files?per_page=100&page=$page" | ForEach-Object { $_ })
            foreach ($x in $f) { $paths.Add("$($x.filename)") }
            if ($f.Count -lt 100) { break }
        }
        if ($paths.Count -ne [int]$count -or @($paths | Where-Object { -not $_ }).Count -or @($paths | Select-Object -Unique).Count -ne $paths.Count) { return $null }
        $again = & $Api "pulls/$n"
        if ("$($again.head.sha)" -ne $head) { return $null }
        return @{ Base = $base; HeadOid = $head; Files = $paths.ToArray() }
    } catch { return $null }
}

# Get-WorkflowRuns <query> [-Workflow <datei.yml>] -> Laeufe aller Workflows bzw. nur die eines Workflows (Dateiname).
function Get-WorkflowRuns([string]$Query, [string]$Workflow) {
    $path = if ($Workflow) { "actions/workflows/$Workflow/runs" } else { 'actions/runs' }
    return (Invoke-GitHubRepoApi "${path}?$Query").workflow_runs
}

# Get-WorkflowRun <run-id> -> genau dieser Lauf (scripts/check_ci_status.ps1 -RunId).
function Get-WorkflowRun([long]$RunId) {
    return (Invoke-GitHubRepoApi "actions/runs/$RunId")
}

# Get-GitHubStatusActions -> Text zum Stand der Komponente "Actions" auf githubstatus.com, z. B. "Actions: major_outage", oder $null
# (nicht abrufbar). Nur ein Hinweis fuer die Meldung: die Statusseite kann nachhinken oder lange auf einer Stoerung stehen bleiben,
# darum entscheidet sie nie ein Urteil. Frist 5 s.
function Get-GitHubStatusActions {
    try {
        $r = Invoke-RestMethod -Uri 'https://www.githubstatus.com/api/v2/components.json' -TimeoutSec 5 -Headers @{ 'User-Agent' = 'lifeagents-ci-check' }
        $c = @($r.components | Where-Object { "$($_.name)" -eq 'Actions' } | Select-Object -First 1)[0]
        if ($c) { return "Actions: $($c.status)" }
        return $null
    } catch { return $null }
}

# Get-WorkflowRunJobs <run-id> -> Jobs eines Laufs (letzter Versuch; eine Seite reicht, die groesste Matrix hat < 100 Jobs).
function Get-WorkflowRunJobs([long]$RunId) {
    return (Invoke-GitHubRepoApi "actions/runs/$RunId/jobs?per_page=100").jobs
}
