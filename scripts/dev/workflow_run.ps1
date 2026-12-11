#Requires -Version 7.6
# workflow_run.ps1 -- startet einen GitHub-Workflow von Hand (workflow_dispatch) oder die gescheiterten Jobs eines Laufs neu, ueber Claudes
# App-Kennung (scripts/lib/github_app_cli.ps1); der Weg fuer jeden Handstart und Neustart aus Hinweisen und Ablaeufen. Fehlt der
# App-Schluessel, verweigert es (Exit 2): kein Rueckfall auf den Owner-Zugang (weder gh noch GH_TOKEN/GITHUB_TOKEN). Das Token steht in
# keiner Ausgabe. Workflow = Dateiname ohne .yml, -Ref = Zweig (Standard main), -Field = Eingaben als name=wert, komma-getrennt
# (PowerShell nimmt einen Parameter nur einmal); ein Wert darf Kommas tragen. -RerunFailed <Lauf-Nummer aus der Adresse .../runs/<id>>
# startet nur die gescheiterten Jobs dieses Laufs neu (z. B. ein Bau-Job, den GitHub nicht vergeben hat). -LogFailed <Lauf-Nummer> liest
# nur: je gescheitertem Job (failure, timed_out) die letzten -Lines Zeilen (Standard 80, 1 bis 500) seines Protokolls; GitHub gibt
# Job-Protokolle nur mit Anmeldung heraus, darum ueber die App statt `gh` (der Owner-Zugang entfaellt). Das Token steht nie in der Ausgabe.
# GitHub nennt beim Start keine Lauf-Nummer: warten mit scripts/check_ci_status.ps1 -Wait <workflow> -Sha <stand>.
# Usage:
#   .\scripts\dev\workflow_run.ps1 -Workflow free-gates -Ref integ/s12
#   .\scripts\dev\workflow_run.ps1 -Workflow version -Field version=v0.58.0,prerelease=false
#   .\scripts\dev\workflow_run.ps1 -RerunFailed 48811937858
#   .\scripts\dev\workflow_run.ps1 -LogFailed 48811937858 [-Lines 200]
#   -Rest { param($Method, $Uri, $Token, $Body) ... }, -AppDir, -TokenScript nur fuer den Test (scripts/dev/workflow_run_test.ps1):
#   -Rest ersetzt nur das Netz; das Token kommt auch dann aus der App (-AppDir) oder als erfundenes aus -TokenScript.
# Exit 0 = gestartet bzw. gelesen, 1 = GitHub lehnt ab (Meldung nennt den HTTP-Status), 2 = Eingabe unbrauchbar oder kein Zugang.
param(
    [string]$Workflow,
    [string]$Ref = 'main',
    [string[]]$Field = @(),
    [string]$RerunFailed,
    [string]$LogFailed,
    [int]$Lines = 80,
    [scriptblock]$Rest,
    [string]$AppDir, [string]$TokenScript
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\github_app_cli.ps1')

function Stop-Input([string]$Why) { Write-Host "  [FAIL] $Why" -ForegroundColor Red; exit 2 }

if (@($Workflow, $RerunFailed, $LogFailed | Where-Object { $_ }).Count -ne 1) { Stop-Input 'Genau eins von -Workflow (Handstart), -RerunFailed (Neustart) und -LogFailed (Protokolle lesen) angeben.' }
if ($RerunFailed -or $LogFailed) {
    $run = "$RerunFailed$LogFailed"
    if ($run -notmatch '^\d+$') { Stop-Input "Lauf '$run': nur die Nummer aus der Adresse .../actions/runs/<nummer>." }
    if ($PSBoundParameters.ContainsKey('Ref') -or $Field.Count) { Stop-Input '-Ref und -Field gehoeren zum Handstart; Neustart und Protokolle nehmen Zweig und Eingaben des Laufs.' }
    if ($Lines -lt 1 -or $Lines -gt 500) { Stop-Input '-Lines nur von 1 bis 500.' }
    if ($RerunFailed -and $PSBoundParameters.ContainsKey('Lines')) { Stop-Input '-Lines gehoert zu -LogFailed.' }
} else {
    $name = $Workflow -replace '\.ya?ml$', ''
    if ($name -notmatch '^[A-Za-z0-9_-]+$') { Stop-Input "Workflow '$Workflow': nur der Dateiname ohne .yml (z. B. free-gates)." }
    # Ein Zweig mit fuehrendem '-' oder Leerzeichen ist kein Zweig, sondern ein verrutschter Parameter.
    if ($Ref -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$') { Stop-Input "Zweig '$Ref' unbrauchbar." }
    $inputs = [ordered]@{}
    # Ungequotet macht PowerShell aus a=1,b=x,y ein Array, gequotet (oder ueber pwsh -File) bleibt es ein Text: beides auf Stuecke
    # legen; ein Stueck ohne name= gehoert mit Komma zum Wert davor (free-gates: suites=a,b).
    $parts = if ($Field.Count) { @(($Field -join ',') -split ',') } else { @() }
    $Field = @()
    foreach ($p in $parts) {
        if ($p -match '^[A-Za-z_][A-Za-z0-9_-]*=' -or -not $Field.Count) { $Field += $p } else { $Field[-1] += ",$p" }
    }
    foreach ($f in $Field) {
        if ($f -notmatch '^([A-Za-z_][A-Za-z0-9_-]*)=(.*)$') { Stop-Input "Eingabe '$f': Form name=wert." }
        if ($inputs.Contains($Matches[1])) { Stop-Input "Eingabe '$($Matches[1])' doppelt." }
        $inputs[$Matches[1]] = $Matches[2]
    }
    # GitHub nimmt jede Eingabe als Text, auch boolean ("true"/"false").
    $body = [ordered]@{ ref = $Ref }
    if ($inputs.Count) { $body.inputs = $inputs }
    $json = $body | ConvertTo-Json -Compress -Depth 4
}

$token = ''
try {
    $slug = Get-GitHubRepoSlug $PSScriptRoot
    $token = Get-CliGitHubAppToken $slug $AppDir $TokenScript
} catch { Stop-Input "kein Zugang: $(Hide-GitHubAppToken $_.Exception.Message $token)" }
if (-not $Rest) { $Rest = $script:GitHubAppCliRest }

if ($LogFailed) {
    # Nur Lesen. Jobliste, dann je gescheitertem Job das Protokoll (GitHub antwortet mit einer Umleitung auf eine einmalige Adresse, der Abruf folgt ihr).
    try {
        $jobs = @((& $Rest 'GET' "https://api.github.com/repos/$slug/actions/runs/$LogFailed/jobs?per_page=100&filter=latest" $token $null).jobs)
        $bad = @($jobs | Where-Object { "$($_.conclusion)" -in 'failure', 'timed_out' })
        if (-not $bad.Count) { Write-Host "  Kein gescheiterter Job in Lauf ${LogFailed}: https://github.com/$slug/actions/runs/$LogFailed"; exit 0 }
        $missing = 0
        foreach ($j in $bad) {
            try { $text = "$(& $Rest 'GET' "https://api.github.com/repos/$slug/actions/jobs/$([long]$j.id)/logs" $token $null)" }
            catch {   # ein nicht lesbares Protokoll verdeckt die der anderen Jobs nicht
                $code = Get-CliHttpStatus $_
                Write-Host "  [FAIL] Protokoll von Job $($j.name) nicht lesbar$(if ($code) { " (HTTP $code)" })." -ForegroundColor Red
                $missing++; continue
            }
            $tail = @(($text -split "`r?`n") | Where-Object { $_ -ne '' } | Select-Object -Last $Lines)
            Write-Host "== Job $($j.name) ($($j.conclusion)), letzte $($tail.Count) Zeilen =="
            foreach ($l in $tail) { Write-Host (Hide-GitHubAppToken $l $token) }
        }
        if ($missing) { exit 1 }
    } catch {
        $code = Get-CliHttpStatus $_
        Write-Host "  [FAIL] GitHub liefert die Protokolle von Lauf $LogFailed nicht$(if ($code) { " (HTTP $code)" })." -ForegroundColor Red
        exit 1
    }
    exit 0
}
if ($RerunFailed) {
    try { $null = & $Rest 'POST' "https://api.github.com/repos/$slug/actions/runs/$RerunFailed/rerun-failed-jobs" $token $null }
    catch {
        $code = Get-CliHttpStatus $_
        Write-Host "  [FAIL] GitHub startet die gescheiterten Jobs von Lauf $RerunFailed nicht neu$(if ($code) { " (HTTP $code)" })." -ForegroundColor Red
        exit 1
    }
    Write-Host "  [OK] Gescheiterte Jobs von Lauf $RerunFailed neu gestartet: https://github.com/$slug/actions/runs/$RerunFailed" -ForegroundColor Green
    exit 0
}

try { $null = & $Rest 'POST' "https://api.github.com/repos/$slug/actions/workflows/$name.yml/dispatches" $token $json }
catch {
    $code = Get-CliHttpStatus $_
    # 422: Eingabe oder Zweig passt nicht zum Workflow; 404: Workflow-Datei fehlt auf dem Zweig oder die App sieht ihn nicht.
    Write-Host "  [FAIL] GitHub startet $name auf $Ref nicht$(if ($code) { " (HTTP $code)" })." -ForegroundColor Red
    exit 1
}
Write-Host "  [OK] $name auf $Ref gestartet. Warten: .\scripts\check_ci_status.ps1 -Wait $name -Branch $Ref" -ForegroundColor Green
exit 0
