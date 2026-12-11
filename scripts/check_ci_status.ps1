#Requires -Version 7.6
# check_ci_status.ps1 — CI-Ampel: ist der letzte Lauf jedes GitHub-Workflows auf main (Release: der letzte Tag-Lauf)
# gruen? Ein Handstart mit Suiten-Auswahl zaehlt nicht (Test-CiPartialRun, scripts/lib/ci_wait.ps1). Genutzt vom
# SessionStart-Hook .claude/hooks/check_ci_status.ps1 (-Hook: knapper Kontext-Text, still bei gruen/Fehler) und manuell. Read-only gegen die GitHub-API
# mit dem Token von Claudes App-Kennung (scripts/lib/github_app.ps1), nie interaktiv, nie ueber den Owner-Zugang; fehlt der App-Schluessel,
# nennt die Meldung die Datei. Exit-Code ohne -Wait = Anzahl roter Workflows (Fehler beim Abfragen -> 0 + Hinweis).
#
# -Wait <workflow>[,<workflow>...] wartet auf die Laeufe dieser Workflows auf einem Stand (-Sha, sonst HEAD; der free-gates-Lauf eines
# Arbeits-Branch zaehlt hier mit, nur der Handstart mit Auswahl nicht), alle in einem Zyklus. Als Hintergrund-Befehl gedacht: das Ende
# weckt die wartende Session. Endet immer, spaetestens nach -MaxMinutes (Alias -TimeoutMin, 0,01 bis 15, Standard 12; ein groesserer Wert
# scheitert laut, laengeres Warten heisst mehrere Aufrufe). Die Frist haelt eine eigene Uhr: -Wait laeuft als beaufsichtigtes Kind
# (scripts/lib/bounded_process.ps1), ein haengender Aufruf darin verlaengert sie nie (harte Frist = -MaxMinutes + 25 s).
# Exit: 0 alle gruen; 1 rot (sofort beim ersten roten Workflow); 2 nicht entschieden (-Sha im Checkout unbekannt, GitHub fuenfmal nicht
# abrufbar, nach 10 Minuten kein Lauf); 3 noch offen (Frist erreicht, mit Zwischenstand je Workflow).
# Liefert die gefilterte Abfrage (head_sha, -Branch) nach 2 Minuten keinen Lauf (GitHub gestoert), nimmt das Skript die ungefilterte Liste,
# filtert selbst nach Hash und meldet den Stand von githubstatus.com. -Branch: nur Laeufe dieses Branch (derselbe Stand kann auf zwei
# Branches laufen; ohne -Branch zaehlt der juengste und eine Warnung nennt beide). -RunId: genau dieser Lauf (nur mit einem Workflow).
#
# Usage:  .\scripts\check_ci_status.ps1 [-Hook]
#         .\scripts\check_ci_status.ps1 -Wait ci,genericity,free-gates [-Sha <hash>] [-Branch <name>] [-MaxMinutes 12] [-PollSeconds 30]
#         .\scripts\check_ci_status.ps1 -Wait free-gates -RunId 123456789
# Test: scripts/dev/ci_wait_test.ps1 (Warte-Kern Invoke-CiWait in scripts/lib/ci_wait.ps1), scripts/dev/watch_bounded_test.ps1 (Frist).
param(
    [switch]$Hook, [string[]]$Wait, [string]$Sha, [string]$Branch, [long]$RunId,
    [Alias('TimeoutMin')]
    [ValidateScript({ if ($_ -ge 0.01 -and $_ -le 15) { $true } else { throw '-MaxMinutes (Alias -TimeoutMin) nur von 0,01 bis 15: die Wache muss enden und die Leitung wecken; laengeres Warten heisst mehrere Aufrufe.' } })]
    [double]$MaxMinutes = 12,
    [int]$PollSeconds = 30, [switch]$Inner
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'lib\ci_wait.ps1')
. (Join-Path $PSScriptRoot 'lib\github_runs.ps1')

if ($Wait) {
    . (Join-Path $PSScriptRoot 'lib\bounded_process.ps1')   # nur hier: die Ampel und der Hook-Sandkasten (session_hook_test) brauchen sie nicht
    $workflows = @($Wait | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (-not $workflows.Count) { Write-Host 'NICHT ENTSCHIEDEN: -Wait ohne Workflow-Namen' -ForegroundColor Yellow; exit 2 }
    if ($RunId -and $workflows.Count -ne 1) { Write-Host 'NICHT ENTSCHIEDEN: -RunId gilt fuer genau einen Workflow in -Wait' -ForegroundColor Yellow; exit 2 }
    if (-not $Sha) { $Sha = 'HEAD' }
    # Voller Hash: der API-Filter head_sha kennt keine Kurzform, und ohne Filter faellt ein aelterer Lauf aus der Liste.
    $full = git -C $PSScriptRoot rev-parse --verify --quiet "$Sha^{commit}"
    if ($LASTEXITCODE -ne 0 -or -not $full) { Write-Host "NICHT ENTSCHIEDEN: Stand '$Sha' ist in diesem Checkout unbekannt (git fetch?)" -ForegroundColor Yellow; exit 2 }
    $Sha = "$full".Trim()
    $short = $Sha.Substring(0, [Math]::Min(7, $Sha.Length))
    if (-not $Inner) {
        # Aufseher: die Frist steht auf der Uhr dieses Prozesses, nicht im Kind. 25 s Nachlauf fuer den letzten Abruf (8 s Zeitgrenze je REST-Aufruf, 15 s fuers Token).
        $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Wait', ($workflows -join ','), '-Sha', $Sha,
            '-MaxMinutes', $MaxMinutes.ToString([cultureinfo]::InvariantCulture), '-PollSeconds', $PollSeconds, '-Inner')
        if ($Branch) { $argv += @('-Branch', $Branch) }
        if ($RunId) { $argv += @('-RunId', $RunId) }
        $r = Invoke-BoundedProcess -FilePath (Get-Process -Id $PID).Path -ArgumentList $argv -MaxSeconds ($MaxMinutes * 60 + 25)
        if ($r.TimedOut) {
            Write-Host ("NOCH OFFEN: harte Frist von {0} min (+25 s) erreicht, der Abruf haengt; beendet. Letzte Zeilen:" -f $MaxMinutes.ToString('0.##', [cultureinfo]::InvariantCulture)) -ForegroundColor Yellow
            foreach ($l in $r.Last) { Write-Host "  | $l" }
            exit 3
        }
        exit ([int]$r.ExitCode)
    }
    Write-Host "Warte auf '$($workflows -join ', ')' fuer $short$(if ($Branch) { " auf $Branch" })$(if ($RunId) { " (Lauf $RunId)" }) (hoechstens $($MaxMinutes.ToString('0.##', [cultureinfo]::InvariantCulture)) min)"
    $res = Invoke-CiWait -Workflows $workflows -Sha $Sha -Branch $Branch -RunId $RunId -MaxMinutes $MaxMinutes -PollSeconds $PollSeconds `
        -FetchFiltered { param($s, $b) Get-WorkflowRuns ("per_page=100&head_sha=$s" + $(if ($b) { "&branch=$([uri]::EscapeDataString($b))" } else { '' })) } `
        -FetchAll { Get-WorkflowRuns 'per_page=100' } `
        -FetchRun { param($id) Get-WorkflowRun $id } `
        -Status { Get-GitHubStatusActions } `
        -Say { param($t) Write-Host $t }
    exit $res.Exit
}
try {
    # Gezielt statt "die juengsten Laeufe aller Branches": in einer gemischten Liste verdraengen Branch- und PR-Laeufe den letzten
    # main-Lauf eines Workflows, und ein roter Stand fiele still aus der Ampel. Release-Laeufe haengen am Tag, darum eigens.
    $runs = @(Get-WorkflowRuns 'per_page=100&branch=main')
} catch {
    if (-not $Hook) { Write-Host "CI-Status nicht abrufbar: $($_.Exception.Message)" -ForegroundColor Yellow }
    exit 0
}
# Eigener Versuch: scheitert nur der Release-Abruf (Zeitgrenze, Datei umbenannt), bleibt das Ergebnis fuer main stehen.
try { $runs += @(Get-WorkflowRuns 'per_page=20' -Workflow 'release.yml') }
catch { if (-not $Hook) { Write-Host "Release-Laeufe nicht abrufbar: $($_.Exception.Message)" -ForegroundColor Yellow } }

# Je Workflow-Datei der juengste abgeschlossene Lauf (Get-CiLatestMainRuns; ohne Dependabot-Hintergrundlaeufe, die keine Datei haben).
$red = @()
foreach ($row in @(Get-CiLatestMainRuns $runs)) {
    $latest = $row.Run
    $title = ("$($latest.display_title)" -split "`r?`n")[0]   # ein Lauf-Titel aus der Commit-Message kann mehrzeilig sein
    if (-not $Hook) {
        $c = if ($row.Ok) { 'Green' } else { 'Red' }
        Write-Host ("{0,-18} {1,-9} {2} {3}  {4}" -f $row.Workflow, $latest.conclusion, $latest.head_sha.Substring(0, 7), ([datetime]$latest.created_at).ToLocalTime().ToString('dd.MM. HH:mm'), $title) -ForegroundColor $c
    }
    if (-not $row.Ok) { $red += [pscustomobject]@{ Workflow = $row.Workflow; Run = $latest; Title = $title } }
}

if ($Hook -and $red.Count) {
    $parts = $red | ForEach-Object { "$($_.Workflow) ($($_.Run.conclusion), $($_.Run.head_sha.Substring(0,7)) '$($_.Title)', Run $(([long]$_.Run.id).ToString()))" }
    $ctx = 'CI ROT auf GitHub: ' + ($parts -join '; ') + '. Zuerst die Ursache klaeren und beheben, bevor neue Arbeit gepusht wird ' +
           '(Logs: gh run view <Run> --log-failed, GH_TOKEN = App-Token aus Get-GitHubAppToken in scripts/lib/github_app.ps1). Dem Owner in einem Satz melden.'
    Write-Output (@{ hookSpecificOutput = @{ hookEventName = 'SessionStart'; additionalContext = $ctx } } | ConvertTo-Json -Compress -Depth 5)
}
exit $red.Count
