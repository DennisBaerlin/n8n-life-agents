#Requires -Version 7.6
# github_public.ps1 -- Lesen der oeffentlichen REST-Schnittstelle dieses Repos ohne jede Anmeldung: der eine Baustein fuer alles, was ohne
# Owner-Zugang und ohne App-Token reicht (Release-Stand, Anfragen, Issues, Kommentare, Pruefungen, Laeufe, Regeln, Umgebungen). Dot-sourcen; laedt
# scripts/lib/github_app.ps1 nur fuer Get-GitHubRepoSlug. Einstieg fuer Skills: scripts/dev/github_public.ps1. Test: scripts/dev/github_public_test.ps1.
# Grenze ohne Anmeldung: 60 Abrufe je Stunde (X-RateLimit-Remaining kommt in jeder Antwort). Wo das eine Sperre lahmlegen koennte oder die
# Antwort Anmeldung verlangt (Job-Protokolle), geht der Abruf ueber die App (scripts/lib/github_runs.ps1, scripts/dev/workflow_run.ps1).
. (Join-Path $PSScriptRoot 'github_app.ps1')

# Nur Veroeffentlichtes und nur lesen. Pfad unter repos/<slug>/, ohne Anfang-Schraegstrich; die Abfrage (nach ?) nur aus harmlosen Zeichen.
# Nicht dabei: Protokolle (actions/.../logs), Inhalte (contents), Geheimnisse, alles ausserhalb dieses Repos.
$script:GitHubPublicPath = '^(releases(/tags/[A-Za-z0-9._-]+|/latest|/\d+)?|issues(/\d+(/comments)?|/comments)?|pulls(/\d+(/files|/reviews|/comments|/commits)?|/comments)?|' +
    'commits/[0-9a-fA-F]{4,40}(/check-runs|/status)?|actions/runs(/\d+(/jobs|/attempts/\d+(/jobs)?)?)?|git/refs?(/[A-Za-z0-9._-]+)*|rulesets(/\d+)?|environments(/[A-Za-z0-9._-]+(/deployment-branch-policies)?)?)\z'
$script:GitHubPublicQuery = '^[A-Za-z0-9_=&.:%,+-]*\z'

function Test-GitHubPublicPath([string]$Path) {
    if (-not $Path) { return $false }
    $q = $Path.IndexOf('?')
    $p = if ($q -ge 0) { $Path.Substring(0, $q) } else { $Path }
    $query = if ($q -ge 0) { $Path.Substring($q + 1) } else { '' }
    if ($p -match '\.\.' -or $p -match '//') { return $false }
    return ($p -match $script:GitHubPublicPath -and $query -match $script:GitHubPublicQuery)
}

# Standard-Abruf (Uri) -> Antwort mit StatusCode, Content, Headers; Tests ersetzen ihn. Absichtlich ohne Authorization: Ein Token in diesem
# Baustein hiesse, dass jemand den Abruf auf die App umbiegt (dafuer gibt es github_runs.ps1).
$script:GitHubPublicRest = {
    param($Uri)
    Invoke-WebRequest -Uri $Uri -SkipHttpErrorCheck -TimeoutSec 15 `
        -Headers @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28'; 'User-Agent' = 'lifeagents-public-read' }
}

# -> [pscustomobject]@{ Ok; Status; Data; Remaining; Reason }. Status 0 = Netz weg oder Antwort unlesbar. 404 ist ein Ergebnis, kein Wurf:
# Aufrufer trennen "gibt es nicht" von "nicht lesbar". Wirft nur bei einem Pfad ausserhalb der Liste oder einem Slug mit fremden Zeichen.
function Invoke-GitHubPublic([Parameter(Mandatory)][string]$Path, [string]$Slug, [scriptblock]$Rest) {
    if (-not (Test-GitHubPublicPath $Path)) { throw "Pfad '$Path' ist nicht in der Liste der anonym lesbaren Adressen (scripts/lib/github_public.ps1)." }
    if (-not $Slug) { $Slug = Get-GitHubRepoSlug $PSScriptRoot }
    if ($Slug -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$') { throw "Repo '$Slug' unbrauchbar." }
    if (-not $Rest) { $Rest = $script:GitHubPublicRest }
    $res = [pscustomobject]@{ Ok = $false; Status = 0; Data = $null; Remaining = -1; Reason = '' }
    try { $resp = & $Rest "https://api.github.com/repos/$Slug/$Path" }
    catch { $res.Reason = 'Netz nicht erreichbar'; return $res }
    $res.Status = [int]$resp.StatusCode
    try { $rem = @($resp.Headers['X-RateLimit-Remaining'])[0] } catch { $rem = $null }   # Proxy-Antworten tragen die Kopfzeile nicht
    if ("$rem" -match '^\d+$') { $res.Remaining = [int]$rem }
    if ($res.Status -lt 200 -or $res.Status -gt 299) { $res.Reason = "HTTP $($res.Status)"; return $res }
    try { $res.Data = ("$($resp.Content)" | ConvertFrom-Json -NoEnumerate -DateKind String) }   # sonst werden ISO-Zeiten zu DateTime (pwsh_traps_test)
    catch { $res.Status = 0; $res.Reason = 'Antwort kein JSON'; return $res }
    $res.Ok = $true
    return $res
}

# Eintraege einer Seite: eine Liste ist die Liste, eine Antwort mit workflow_runs/jobs/check_runs trägt sie dort.
function Get-GitHubPublicItems($Data) {
    if ($Data -is [System.Array]) { return , @($Data) }
    foreach ($k in 'workflow_runs', 'jobs', 'check_runs') {
        if ($Data -and $Data.PSObject.Properties[$k]) { return , @($Data.$k) }
    }
    return $null
}

# Alle Seiten einer Liste (per_page=100&page=n haengt der Baustein selbst an, der Pfad darf kein per_page tragen). Ok nur, wenn jede Seite
# kam und die letzte nicht voll war: eine halbe oder an der Seitengrenze gekappte Liste gilt nie als vollstaendig.
function Invoke-GitHubPublicAll([Parameter(Mandatory)][string]$Path, [string]$Slug, [scriptblock]$Rest, [int]$MaxPages = 10) {
    if ($Path -match '(^|[?&])(per_page|page)=') { throw "Pfad '$Path': per_page und page haengt der Baustein selbst an." }
    $sep = if ($Path.Contains('?')) { '&' } else { '?' }
    $all = [System.Collections.Generic.List[object]]::new()
    $last = $null
    for ($page = 1; $page -le $MaxPages; $page++) {
        $r = Invoke-GitHubPublic "${Path}${sep}per_page=100&page=$page" -Slug $Slug -Rest $Rest
        $last = $r
        if (-not $r.Ok) { return [pscustomobject]@{ Ok = $false; Status = $r.Status; Data = $null; Remaining = $r.Remaining; Reason = "Seite $page nicht lesbar ($($r.Reason))" } }
        $items = Get-GitHubPublicItems $r.Data
        if ($null -eq $items) {   # ein Einzelobjekt: nichts zu blaettern
            return [pscustomobject]@{ Ok = $true; Status = $r.Status; Data = $r.Data; Remaining = $r.Remaining; Reason = '' }
        }
        foreach ($i in $items) { $all.Add($i) }
        if ($items.Count -lt 100) { return [pscustomobject]@{ Ok = $true; Status = $r.Status; Data = $all.ToArray(); Remaining = $r.Remaining; Reason = '' } }
    }
    return [pscustomobject]@{ Ok = $false; Status = $last.Status; Data = $null; Remaining = $last.Remaining
        Reason = "nach $MaxPages Seiten noch nicht am Ende: Liste unvollstaendig, Zeitraum enger fassen (since=...)" }
}
