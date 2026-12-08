#Requires -Version 7.6
# auslastung.ps1 -- Eine Zeile fuer die Leitung: was auf GitHub wartet und laeuft, und wie viele Sessions lokal noch Platz haben.
#   GitHub (nur dieses Repo, lesend): Laeufe queued/pending/requested = warten (pending = in der Workflow-Schlange; waiting =
#     Freigabe einer Umgebung, zaehlt nicht), aeltester davon; in_progress = laeuft; Jobs der laufenden Laeufe: in_progress =
#     belegte Plaetze, queued = Teil-Aufgaben, die auf Platz warten. -Slots gilt fuers Konto (nicht ueber die API abfragbar).
#   Lokal: frei = FreePhysicalMemory; je Session = Schnitt der claude.exe unter einem Pfad mit claude-code (die Desktop-App liegt
#     woanders), sonst -SessionMbFallback; je Verbund = docker stats der Compose-Projekte (Get-AuslastungStackGb), sonst
#     -StackGbFallback. Lesend/bauend = (frei - Reserve) / Bedarf (scripts/lib/auslastung.ps1); unter -ReserveGb die Warnung.
# GitHub laeuft als Kindprozess mit harter Frist (-GitHubSeconds, scripts/lib/bounded_process.ps1); scheitert oder dauert er,
# steht "GitHub: nicht abrufbar (<Grund>)" vor dem lokalen Teil. Eingebunden in scripts/dev/lage.ps1 -Lead (### Auslastung).
#
# Usage:  .\scripts\dev\auslastung.ps1 [-Slots 40] [-ReserveGb 2.5]
#         -GitHubFile, -FreeGb, -SessionMb, -StackGb, -NowUtc nur fuer den Test (scripts/dev/auslastung_test.ps1); -GitHubJson intern.
# Voraussetzung: Netz zu api.github.com und Token im Git-Credential-Store (wie git push); Docker optional.
# Exit immer 0 (Lage-Vertrag, scripts/dev/lage.ps1); nur das interne -GitHubJson endet bei Fehler mit 1.
param(
    [int]$Slots = 40, [double]$ReserveGb = 2.5, [double]$SessionMbFallback = 300, [double]$StackGbFallback = 1.5, [double]$GitHubSeconds = 20,
    [switch]$GitHubJson, [string]$GitHubFile, [double]$FreeGb = -1, [double]$SessionMb = -1, [double]$StackGb = -1, [string]$NowUtc
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\auslastung.ps1')

if ($GitHubJson) {
    try {
        . (Join-Path $PSScriptRoot '..\lib\github_runs.ps1')
        $waiting = 0; $wRuns = @()
        foreach ($st in 'queued', 'pending', 'requested') {
            $r = Invoke-GitHubRepoApi "actions/runs?status=$st&per_page=100"
            $waiting += [int]$r.total_count; $wRuns += @($r.workflow_runs | ForEach-Object { @{ created_at = (ConvertTo-AuslastungUtc $_.created_at).ToString('o') } })
        }
        $run = Invoke-GitHubRepoApi 'actions/runs?status=in_progress&per_page=100'
        $jobs = @()
        foreach ($x in @($run.workflow_runs)) { $jobs += @(Get-WorkflowRunJobs ([long]$x.id) | ForEach-Object { @{ status = "$($_.status)" } }) }
        @{ WaitingCount = $waiting; WaitingRuns = $wRuns; RunningCount = [int]$run.total_count; Jobs = $jobs } | ConvertTo-Json -Depth 4 -Compress
        exit 0
    } catch { Write-Output "FEHLER: $($_.Exception.Message)"; exit 1 }
}

$now = if ($NowUtc) { ConvertTo-AuslastungUtc $NowUtc } else { [datetime]::UtcNow }
$gh = $null
try {
    if ($GitHubFile) {
        if (-not (Test-Path -LiteralPath $GitHubFile)) { throw "Datei $GitHubFile fehlt" }
        $j = [IO.File]::ReadAllText($GitHubFile) | ConvertFrom-Json
    } else {
        . (Join-Path $PSScriptRoot '..\lib\bounded_process.ps1')
        $lines = [System.Collections.Generic.List[string]]::new()
        $res = Invoke-BoundedProcess -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-GitHubJson') `
            -MaxSeconds $GitHubSeconds -OnLine { param($l) $lines.Add($l) }.GetNewClosure()
        if ($res.TimedOut) { throw "keine Antwort in $GitHubSeconds s" }
        $last = @($lines | Where-Object { $_.Trim() })[-1]
        if ($res.ExitCode -ne 0 -or -not $last -or -not $last.StartsWith('{')) { throw $(if ($last) { $last -replace '^FEHLER: ', '' } else { "Exit $($res.ExitCode)" }) }
        $j = $last | ConvertFrom-Json
    }
    $s = Get-AuslastungGitHubSummary -WaitingCount ([int]$j.WaitingCount) -WaitingRuns @($j.WaitingRuns) -RunningCount ([int]$j.RunningCount) -Jobs @($j.Jobs) -NowUtc $now -Slots $Slots
    $gh = Format-AuslastungGitHub $s
} catch { $gh = "GitHub: nicht abrufbar ($($_.Exception.Message))" }

$local = $null
try {
    if ($FreeGb -lt 0) { $FreeGb = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB }
    if ($SessionMb -lt 0) {
        $ws = @(Get-Process -Name claude -ErrorAction SilentlyContinue | Where-Object { "$($_.Path)" -match '[\\/]claude-code[\\/]' } | ForEach-Object { [double]$_.WorkingSet64 })
        $SessionMb = Get-AuslastungSessionMb $ws $SessionMbFallback
    }
    if ($StackGb -lt 0) {
        $StackGb = $StackGbFallback
        if (Get-Command docker -ErrorAction SilentlyContinue) {
            $ps = @(& docker ps --format '{{.Names}}|{{.Labels}}' 2>$null)
            if ($LASTEXITCODE -eq 0 -and $ps.Count) {
                $stats = @(& docker stats --no-stream --format '{{.Name}};{{.MemUsage}}' 2>$null)
                if ($LASTEXITCODE -eq 0) { $StackGb = Get-AuslastungStackGb $stats $ps $StackGbFallback }
            }
            $global:LASTEXITCODE = 0
        }
    }
    $local = Format-AuslastungLocal (Get-AuslastungLocal $FreeGb $SessionMb $StackGb $ReserveGb) $FreeGb $ReserveGb
} catch { $local = "lokal: nicht lesbar ($($_.Exception.Message))" }

Write-Output "$gh · $local"
exit 0
