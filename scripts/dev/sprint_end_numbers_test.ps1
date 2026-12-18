#Requires -Version 7.6
# sprint_end_numbers_test.ps1 -- prueft Messreihe und Sprint-Zahlen (scripts/lib/sprint_end_series.ps1, sprint_end_numbers.ps1,
# sprint_end_measure.ps1) an Wegwerf-Repos mit erfundenen Laeufen, Paketen und Tagebuch-Zeilen; GitHub ist eine Attrappe. Ohne
# Netz und Docker.
# Usage: .\scripts\dev\sprint_end_numbers_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
. (Join-Path $PSScriptRoot '..\lib\sprint_end_numbers.ps1')
$script:failed = 0
$u8 = [System.Text.UTF8Encoding]::new($false)
$inv = [cultureinfo]::InvariantCulture
$cli = Join-Path $PSScriptRoot 'sprint_end_numbers.ps1'
$pwsh = (Get-Process -Id $PID).Path
$realDef = Join-Path $PSScriptRoot '..\..\config\process.json'

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}
function Set-BoxFile([string]$Rel, [string]$Text) {
    $path = Join-Path $script:box $Rel
    New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
    [System.IO.File]::WriteAllText($path, $Text, $u8)
}
function Get-Stamp([datetime]$Utc) { return $Utc.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv) }
# Sprint-Start des erfundenen Stands: Ortszeit wie im echten Stand, darum erst hier nach UTC.
$since = ([datetime]::ParseExact('2030-01-10 10:00', 'yyyy-MM-dd HH:mm', $inv)).ToUniversalTime()
$now = $since.AddHours(100)

$script:boxes = [System.Collections.Generic.List[string]]::new()
function New-Box {
    param([hashtable]$Measure = @{})
    $script:box = Join-Path ([IO.Path]::GetTempPath()) ('sprint_end_numbers_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $script:boxes.Add($script:box)
    New-Item -ItemType Directory -Force $script:box | Out-Null
    Initialize-GitSandbox $script:box
    Set-BoxFile '.claude\plans\leitung-stand.md' "# Stand`nSprint: S99`nSprint-Start: 2030-01-10 10:00`n"
    $def = [System.IO.File]::ReadAllText($realDef, $u8) | ConvertFrom-Json
    $def.limits.max_sessions = 2
    foreach ($k in $Measure.Keys) { $def.sprint_end_measure.$k = $Measure[$k] }
    Set-BoxFile 'process.json' ($def | ConvertTo-Json -Depth 30)
    $script:runs = [System.Collections.Generic.List[object]]::new()
    $script:pulls = @()
    $script:pullsBroken = $false
    $script:calls = [System.Collections.Generic.List[string]]::new()
    $script:budget = 1000
}

# --- GitHub-Attrappe -----------------------------------------------------------------------------------------------
$script:nextId = 1000
# Ein Lauf mit einem Schluss-Job und einem langen Job; -Skipped laesst einen Pruef-Job ausfallen.
function Add-Run {
    param([string]$Workflow = 'free-gates', [double]$Hours, [int]$Wall = 480, [string]$Conclusion = 'success', [string]$Branch = 'main',
        [int]$Attempt = 1, [switch]$Skipped, [int]$Queue = 10, [string]$EarlierConclusion = 'failure')
    $id = $script:nextId++
    $start = $since.AddHours($Hours)
    $jobs = @(
        @{ name = 'suite-compose (backup_3)'; status = 'completed'; conclusion = 'success'; created_at = (Get-Stamp $start); started_at = (Get-Stamp $start.AddSeconds($Queue)); completed_at = (Get-Stamp $start.AddSeconds($Wall - 20)); steps = @() }
        @{ name = 'free-gates-result'; status = 'completed'; conclusion = $Conclusion; created_at = (Get-Stamp $start.AddSeconds($Wall - 20)); started_at = (Get-Stamp $start.AddSeconds($Wall - 20)); completed_at = (Get-Stamp $start.AddSeconds($Wall)); steps = @() }
    )
    if ($Skipped) { $jobs += @{ name = 'db'; status = 'completed'; conclusion = 'skipped'; created_at = (Get-Stamp $start); started_at = (Get-Stamp $start); completed_at = (Get-Stamp $start); steps = @() } }
    $script:runs.Add([pscustomobject]@{
            At = $start; Jobs = $jobs; Earlier = $EarlierConclusion
            Run = @{ id = $id; path = ".github/workflows/$Workflow.yml"; head_branch = $Branch; event = 'push'; display_title = 'erfunden'; run_attempt = $Attempt
                status = 'completed'; conclusion = $Conclusion; created_at = (Get-Stamp $start); run_started_at = (Get-Stamp $start); updated_at = (Get-Stamp $start.AddSeconds($Wall)); pull_requests = @() }
        })
    return $id
}
# Sechs Laeufe davor (je 8 min) und -Current Laeufe im Sprint.
function Add-EarlierRuns([int[]]$Current = @(480, 480, 480), [string]$Workflow = 'free-gates') {
    foreach ($i in 1..6) { $null = Add-Run $Workflow -Hours (-$i) }
    $i = 0
    foreach ($w in $Current) { $i++; $null = Add-Run $Workflow -Hours $i -Wall $w }
}
$rest = {
    param($Uri)
    $script:calls.Add("$Uri")
    $script:budget--
    if ($script:budget -lt 0) { return [pscustomobject]@{ StatusCode = 403; Content = '{}'; Headers = @{ 'X-RateLimit-Remaining' = @('0') } } }
    if ($script:pullsBroken -and $Uri -match '/pulls\?') { return [pscustomobject]@{ StatusCode = 500; Content = '{}'; Headers = @{ 'X-RateLimit-Remaining' = @("$($script:budget)") } } }
    $body = if ($Uri -match '/actions/runs/(\d+)/attempts/(\d+)') {
        $n = [int]$Matches[2]
        $hit = @($script:runs | Where-Object { $_.Run.id -eq [long]$Matches[1] })[0]
        if ($Uri -match '/jobs') { @{ total_count = 1; jobs = @($hit.Jobs[0]) } }
        else { $old = $hit.Run.Clone(); $old.run_attempt = $n; $old.conclusion = $hit.Earlier; $old }
    } elseif ($Uri -match '/actions/runs/(\d+)/jobs') {
        $hit = @($script:runs | Where-Object { $_.Run.id -eq [long]$Matches[1] })[0]
        @{ total_count = $hit.Jobs.Count; jobs = @($hit.Jobs) }
    } elseif ($Uri -match '/actions/runs\?') {
        $before = $Uri -match 'created=%3C2'
        $list = @($script:runs | Where-Object { ($_.At -lt $since) -eq $before } | Sort-Object At -Descending | ForEach-Object { $_.Run })
        @{ total_count = $list.Count; workflow_runs = $list }
    } elseif ($Uri -match '/pulls\?') { , @($script:pulls) }
    else { throw "unerwarteter Abruf $Uri" }
    return [pscustomobject]@{ StatusCode = 200; Content = (ConvertTo-Json -InputObject $body -Depth 8); Headers = @{ 'X-RateLimit-Remaining' = @("$($script:budget)") } }
}
function Invoke-Numbers([switch]$NoFetch, [switch]$Archive) {
    return (Invoke-SprintCloseNumbers -MainRoot $script:box -ProcessFile (Join-Path $script:box 'process.json') -Slug 'o/r' -Rest $rest -Now $now -NoFetch:$NoFetch -Archive:$Archive `
            -LogRoot (Join-Path $script:box 'logs') -AppRoot (Join-Path $script:box 'app'))
}
function Get-Series {
    $f = Join-Path $script:box '.local\tempo\series.jsonl'
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    return @([System.IO.File]::ReadAllLines($f) | ForEach-Object { $_ | ConvertFrom-Json -DateKind String })
}
function Get-Line($Result, [string]$Like) { return @($Result.Lines | Where-Object { $_ -like $Like })[0] }
function Get-Text($Result) { return ($Result.Lines -join "`n") }

try {
    Write-Host 'Schwellen:'
    $rule = [pscustomobject]@{ percent = 20; min_seconds = 60; always_seconds = 180 }
    Check 'prozentual knapp unter, genau auf, knapp darueber' ((-not (Test-SprintCloseWorse 400 479 $rule)) -and (-not (Test-SprintCloseWorse 400 480 $rule)) -and (Test-SprintCloseWorse 400 481 $rule))
    Check 'Sockel: viel Prozent, aber hoechstens 60 s zaehlt nicht' ((-not (Test-SprintCloseWorse 100 160 $rule)) -and (Test-SprintCloseWorse 100 161 $rule))
    Check 'ab 180 s immer, auch unter 20 Prozent' ((-not (Test-SprintCloseWorse 3600 3780 $rule)) -and (Test-SprintCloseWorse 3600 3781 $rule))
    $noAlways = [pscustomobject]@{ percent = 20; min_seconds = 1800 }
    Check 'ohne always: nur beides zusammen' ((-not (Test-SprintCloseWorse 36000 37900 $noAlways)) -and (Test-SprintCloseWorse 7200 9100 $noAlways))
    Check 'Zahl als Schwelle: groesser als' ((-not (Test-SprintCloseWorse 1 2 1)) -and (Test-SprintCloseWorse 1 2.5 1))

    Write-Host 'Schluessel der Ablauf-Datei:'
    $good = ([System.IO.File]::ReadAllText($realDef, $u8) | ConvertFrom-Json).sprint_end_measure
    Check 'der echte Schluessel ist ohne Befund' (-not @(Get-SprintCloseMeasureProblems $good).Count) "($(@(Get-SprintCloseMeasureProblems $good) -join '; '))"
    Check 'fehlt er, ist das ein Befund' ([bool]@(Get-SprintCloseMeasureProblems $null).Count)
    foreach ($case in @{ n = 'min_points 1'; b = { param($m) $m.min_points = 1 } },
        @{ n = 'min_points_current 1'; b = { param($m) $m.min_points_current = 1 } },
        @{ n = 'compare_max unter min_points'; b = { param($m) $m.compare_max = 2 } },
        @{ n = 'Owner-Zeit mit Schwelle'; b = { param($m) $m.worse | Add-Member owner_wait 1 } },
        @{ n = 'Reihe ausserhalb .local'; b = { param($m) $m.series_file = 'docs/fn_catalog.md' } },
        @{ n = 'Reihe mit ..'; b = { param($m) $m.series_file = '.local/../docs/fn_catalog.md' } },
        @{ n = 'Schwelle negativ'; b = { param($m) $m.worse.check_rounds = -1 } },
        @{ n = 'Schwelle fehlt'; b = { param($m) $m.worse.run_time.PSObject.Properties.Remove('min_seconds') } },
        @{ n = 'Schwelle null'; b = { param($m) $m.worse.check_rounds = $null } },
        @{ n = 'Unterschwelle null'; b = { param($m) $m.worse.run_time.percent = $null } },
        @{ n = 'Gruppe null'; b = { param($m) $m.worse.run_time = $null } },
        @{ n = 'Sprint 0'; b = { param($m) $m.version_errors_from_sprint = 0 } }) {
        $m = ([System.IO.File]::ReadAllText($realDef, $u8) | ConvertFrom-Json).sprint_end_measure
        & $case.b $m
        Check "rot: $($case.n)" ([bool]@(Get-SprintCloseMeasureProblems $m).Count)
    }

    Write-Host 'Laeufe, ruhiger Sprint:'
    New-Box; Add-EarlierRuns
    $r = Invoke-Numbers
    Check 'Exit 0, kein Fund' ($r.Code -eq 0 -and -not $r.Findings.Count) "(Exit $($r.Code): $(Get-Text $r))"
    Check 'Zeile mit vorher, jetzt, Unterschied und Punktzahl' ((Get-Line $r '*free-gates Laufzeit*') -like '*vorher 8 min 0 s (6 Punkte)*jetzt 8 min 0 s (3 Punkte)*') "($(Get-Line $r '*free-gates Laufzeit*'))"
    Check 'je Lauf ein Punkt mit Kette' (@(Get-Series).Count -eq 9 -and -not @(Get-Series | Where-Object { $_.chain -notmatch '^[0-9a-f]{12}\z' -or -not $_.full }).Count)
    $lines = @(Get-Series).Count; $script:calls.Clear()
    $r = Invoke-Numbers
    Check 'zweiter Aufruf haengt nichts an und holt keine Jobs' (@(Get-Series).Count -eq $lines -and -not @($script:calls | Where-Object { $_ -match '/jobs' }).Count) "($($script:calls -join ' '))"

    Write-Host 'Anfragen auf main:'
    New-Box
    $script:pulls = @(
        @{ number = 7; created_at = (Get-Stamp $since.AddHours(1)); merged_at = (Get-Stamp $since.AddHours(3)) }
        @{ number = 8; created_at = (Get-Stamp $since.AddHours(1)); merged_at = $null }
    )
    $null = Invoke-Numbers
    $r = Invoke-Numbers
    $q = @(Get-Series | Where-Object { $_.kind -eq 'request' })
    Check 'nur die gemergte Anfrage, auch nach zwei Aufrufen genau einmal' ($q.Count -eq 1 -and $q[0].key -ceq 'pr-7' -and $q[0].owner_wait_seconds -eq 7200) "($($q.key -join ', '))"
    Check 'Owner-Zeit der Anfrage als Median' ((Get-Line $r 'Anfrage offen bis Merge*') -like '*einschließlich Prüfläufe*: 2 h 0 min (1)' -and (Get-Line $r 'Owner-Zeit*') -notlike '*Anfrage*') "($(Get-Line $r 'Anfrage*'))"

    Write-Host 'Ein Job weit ueber dem Ueblichen:'
    New-Box; Add-EarlierRuns
    $slow = Add-Run -Hours 4 -Wall 800
    $r = Invoke-Numbers
    Check 'Zeile Ausreisser mit Lauf und laengstem Job' ((Get-Text $r) -like "*Ausreißer*free-gates*$slow*suite-compose (backup_3)*") "($(Get-Text $r))"
    Check 'kein Fund' ($r.Code -eq 0 -and -not $r.Findings.Count) "(Exit $($r.Code): $($r.Findings -join '; '))"

    Write-Host 'Verschobener Median:'
    New-Box; Add-EarlierRuns @(800, 800, 480)
    $r = Invoke-Numbers
    Check 'Fund zur Laufzeit, Exit 1' ($r.Code -eq 1 -and ($r.Findings -join "`n") -like '*free-gates Laufzeit*') "(Exit $($r.Code): $(Get-Text $r))"
    New-Box; Add-EarlierRuns @(800, 800)
    $r = Invoke-Numbers
    Check 'zu wenig Punkte im Sprint: kein Urteil, sagt welche Seite' ($r.Code -eq 0 -and (Get-Line $r '*free-gates Laufzeit*') -like '*zu wenig Vergleich: in diesem Sprint weniger als 3 volle Läufe; das ist kein "alles gut"') "(Exit $($r.Code): $(Get-Text $r))"

    Write-Host 'Nur volle Laeufe zaehlen:'
    New-Box; Add-EarlierRuns
    foreach ($i in 1..5) { $null = Add-Run -Hours (10 + $i) -Wall 30 -Skipped }
    $r = Invoke-Numbers
    Check 'Laeufe mit uebersprungenem Job stehen in der Reihe, full=false' (@(Get-Series | Where-Object { -not $_.full }).Count -eq 5)
    Check 'und zaehlen nicht im Median' ((Get-Line $r '*free-gates Laufzeit*') -like '*jetzt 8 min 0 s (3 Punkte)*') "($(Get-Line $r '*free-gates Laufzeit*'))"
    New-Box; Add-EarlierRuns
    foreach ($i in 1..5) { $null = Add-Run -Hours (10 + $i) -Wall 30 }
    $r = Invoke-Numbers
    Check 'Gegenprobe: ohne skipped zaehlen dieselben Laeufe' ((Get-Line $r '*free-gates Laufzeit*') -like '*jetzt 30 s (8 Punkte)*') "($(Get-Line $r '*free-gates Laufzeit*'))"
    New-Box; Add-EarlierRuns
    $partial = Add-Run -Hours 11 -Wall 30 -Branch 'feat/erfunden'
    $again = Add-Run -Hours 12 -Wall 30 -Attempt 2
    $null = Invoke-Numbers
    $s = @(Get-Series)
    Check 'Teil-Lauf und zweiter Versuch sind nicht voll' (-not @($s | Where-Object { $_.key -eq "$partial.1" })[0].full -and -not @($s | Where-Object { $_.key -eq "$again.2" })[0].full)

    Write-Host 'Rote Laeufe:'
    New-Box; Add-EarlierRuns @(480, 480)
    $null = Add-Run -Hours 20 -Wall 100 -Conclusion 'failure' -Skipped
    $r = Invoke-Numbers
    Check 'roter Lauf mit uebersprungenen Folge-Jobs zaehlt im Anteil roter Laeufe' ($r.Code -eq 1 -and ($r.Findings -join "`n") -like '*free-gates*rot*') "(Exit $($r.Code): $(Get-Text $r))"

    Write-Host 'Neu gestartete Laeufe:'
    New-Box; Add-EarlierRuns @(480, 480)
    $again = Add-Run -Hours 20 -Attempt 2
    $r = Invoke-Numbers
    $first = @(Get-Series | Where-Object { $_.key -eq "$again.1" })[0]
    Check 'der rote erste Versuch bekommt seinen Punkt' ($first -and $first.red -and $first.full) "($(Get-Text $r))"
    Check 'und zaehlt im Anteil roter Laeufe' (($r.Findings -join "`n") -like '*free-gates rote*') "($($r.Findings -join '; '))"
    $script:calls.Clear(); $null = Invoke-Numbers
    Check 'kein zweites Holen' (-not @($script:calls | Where-Object { $_ -match '/attempts/' }).Count)

    Write-Host 'Vergleichslaeufe ohne Teil-Laeufe:'
    New-Box @{ compare_max = 6 }; Add-EarlierRuns
    foreach ($i in 1..6) { $null = Add-Run -Hours (-0.1 * $i) -Wall 30 -Branch 'feat/erfunden' }
    $r = Invoke-Numbers
    Check 'juengere Teil-Laeufe davor verdraengen keine Vergleichslaeufe' ((Get-Line $r '*free-gates Laufzeit*') -like '*vorher 8 min 0 s (6 Punkte)*') "($(Get-Line $r '*free-gates Laufzeit*'))"

    Write-Host 'Ablauf ohne einen einzigen Lauf:'
    New-Box; Add-EarlierRuns
    $r = Invoke-Numbers
    Check 'die Zeile steht trotzdem da und nennt beide Seiten' ((Get-Line $r '*genericity Laufzeit*') -like '*zu wenig Vergleich: vor dem Sprint weniger als 5 und in diesem Sprint weniger als 3 volle Läufe*') "($(Get-Line $r '*genericity Laufzeit*'))"

    Write-Host 'Anfragen nicht lesbar:'
    New-Box; Add-EarlierRuns @(800, 800, 800); $script:pullsBroken = $true
    $r = Invoke-Numbers
    Check 'Exit 2, die Laeufe werden trotzdem beurteilt' ($r.Code -eq 2 -and $r.Findings.Count -and (Get-Text $r) -like '*Anfragen auf main nicht lesbar*') "(Exit $($r.Code): $(Get-Text $r))"

    Write-Host 'Kette:'
    New-Box; Add-EarlierRuns; $null = Invoke-Numbers
    $file = Join-Path $script:box '.local\tempo\series.jsonl'
    $text = [System.IO.File]::ReadAllText($file, $u8)
    $at = $text.IndexOf('"wall_seconds":480')
    [System.IO.File]::WriteAllText($file, $text.Substring(0, $at) + '"wall_seconds":100' + $text.Substring($at + 18), $u8)
    $null = Add-Run -Hours 30
    $before = [System.IO.File]::ReadAllText($file, $u8)
    $r = Invoke-Numbers
    Check 'geaenderte Zeile: Exit 2, kein Urteil, nichts angehaengt' ($r.Code -eq 2 -and (Get-Text $r) -like '*Kette*' -and -not $r.Findings.Count -and [System.IO.File]::ReadAllText($file, $u8) -ceq $before) "(Exit $($r.Code): $(Get-Text $r))"

    Write-Host 'Abruf-Grenze:'
    New-Box; Add-EarlierRuns @(800, 800, 800)
    $script:budget = 15
    $r = Invoke-Numbers
    Check 'Exit 2, sagt wie viele fehlen, 10 Abrufe bleiben frei' ($r.Code -eq 2 -and (Get-Text $r) -like '*Läufe fehlen noch*' -and $script:budget -ge 10) "(Exit $($r.Code), Rest $($script:budget): $(Get-Text $r))"
    Check 'unvollstaendig: kein Fund zu Laeufen' (-not $r.Findings.Count) "($($r.Findings -join '; '))"
    $script:budget = 1000
    $r = Invoke-Numbers
    Check 'der naechste Aufruf holt den Rest und urteilt' ($r.Code -eq 1 -and @(Get-Series).Count -eq 9 -and $r.Findings.Count) "(Exit $($r.Code), $(@(Get-Series).Count) Punkte)"
    New-Box; Add-EarlierRuns @(800, 800, 800)
    $null = Invoke-Numbers
    $null = Add-Run -Hours 30; $null = Add-Run -Hours 31
    $script:budget = 11
    $r = Invoke-Numbers
    Check 'Vergleich waere moeglich, aber Laeufe fehlen: trotzdem kein Fund' ($r.Code -eq 2 -and -not $r.Findings.Count -and (Get-Line $r '*free-gates Laufzeit*') -like '*unvollst*kein Urteil*') "(Exit $($r.Code): $(Get-Text $r))"
    $script:budget = 1000
    New-Box; Add-EarlierRuns; $script:budget = 0
    $r = Invoke-Numbers
    Check 'GitHub nicht lesbar: Exit 2' ($r.Code -eq 2 -and (Get-Text $r) -like '*nicht lesbar*') "(Exit $($r.Code): $(Get-Text $r))"

    Write-Host 'Ohne Register und Tagebuch:'
    New-Box
    $r = Invoke-Numbers
    Check 'Pakete und Leerstand: nicht messbar, nie 0' ((Get-Line $r 'Pakete*') -like '*nicht messbar*' -and (Get-Line $r 'Leerstand*') -like '*nicht messbar*') "($(Get-Text $r))"
    Check 'Fehler nach einer Version ohne Start-Sprint: nicht messbar' ((Get-Line $r 'Fehler nach*') -like '*nicht messbar*')

    Write-Host 'Pakete:'
    New-Box
    Set-BoxFile 'start.txt' 'erfunden'
    function Add-Commit([string]$Rel, [datetime]$At, [string]$Message) {
        Set-BoxFile $Rel "erfunden $Message"
        $env:GIT_COMMITTER_DATE = Get-Stamp $At; $env:GIT_AUTHOR_DATE = $env:GIT_COMMITTER_DATE
        Invoke-SandboxGit @('add', '--', $Rel) $script:box | Out-Null
        Invoke-SandboxGit @('commit', '-q', '-m', $Message) $script:box | Out-Null
        return "$(git -C $script:box rev-parse HEAD)".Trim()
    }
    function Merge-Branch([string]$Name, [datetime]$At) {
        $env:GIT_COMMITTER_DATE = Get-Stamp $At; $env:GIT_AUTHOR_DATE = $env:GIT_COMMITTER_DATE
        Invoke-SandboxGit @('checkout', '-q', 'main') $script:box | Out-Null
        Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', "Merge $Name", $Name) $script:box | Out-Null
    }
    $start = Add-Commit 'start.txt' $since.AddHours(-1) 'start'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/x', 'main') $script:box | Out-Null
    $c1 = Add-Commit 'scripts/build/size_budget.json' $since.AddHours(3) 'eins'
    # Die Session holt nach dem ersten Beleg fremde Arbeit herein: zwei Commits in main, darunter eine riskante Datei.
    Invoke-SandboxGit @('checkout', '-q', 'main') $script:box | Out-Null
    $null = Add-Commit 'packages/finance/db/migrations/V046__drop_dead_finance_fns.sql' $since.AddHours(3.2) 'fremd eins'
    $null = Add-Commit 'fremd.txt' $since.AddHours(3.3) 'fremd zwei'
    Invoke-SandboxGit @('checkout', '-q', 'feat/x') $script:box | Out-Null
    $env:GIT_COMMITTER_DATE = Get-Stamp $since.AddHours(3.5); $env:GIT_AUTHOR_DATE = $env:GIT_COMMITTER_DATE
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'Merge main', 'main') $script:box | Out-Null
    $c2 = Add-Commit 'notes-x.txt' $since.AddHours(4) 'zwei'
    Merge-Branch 'feat/x' $since.AddHours(6)
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/y', 'main') $script:box | Out-Null
    $cy = Add-Commit 'notes-y.txt' $since.AddHours(7) 'y'
    Merge-Branch 'feat/y' $since.AddHours(8)
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/z', 'main') $script:box | Out-Null
    $cz = Add-Commit 'notes-z.txt' $since.AddHours(9) 'z'
    Invoke-SandboxGit @('checkout', '-q', 'main') $script:box | Out-Null
    Remove-Item Env:GIT_COMMITTER_DATE, Env:GIT_AUTHOR_DATE

    function New-Entry([string]$Paket, $Ready, $Booked, $Running, $Done) {
        @{ paket = $Paket; state = $(if ($Done) { 'fertig' } else { 'laeuft' }); role = 'work_design'; model = 'erfunden'; start = @{ commit = $start }
            bereit_at = $Ready; belegt_at = $Booked; laeuft_at = $Running; fertig_at = $Done }
    }
    $register = @{ sprint = 's99'; pakete = @(
            (New-Entry 'x' (Get-Stamp $since) (Get-Stamp $since.AddHours(1)) (Get-Stamp $since.AddHours(2)) (Get-Stamp $since.AddHours(10)))
            (New-Entry 'y' (Get-Stamp $since) (Get-Stamp $since) $null (Get-Stamp $since.AddHours(8)))
            (New-Entry 'z' (Get-Stamp $since) (Get-Stamp $since.AddHours(5)) (Get-Stamp $since.AddHours(5)) $null)
            (New-Entry 'w' (Get-Stamp $since.AddHours(20)) (Get-Stamp $since.AddHours(20)) (Get-Stamp $since.AddHours(20)) $null)
            (New-Entry 'v' (Get-Stamp $since) (Get-Stamp $since) (Get-Stamp $since) (Get-Stamp $since))
        )
    }
    Set-BoxFile '.claude\sprint\s99.json' ($register | ConvertTo-Json -Depth 8)
    foreach ($e in @(@('x', "code-$c1", $c1, 3), @('x', "code-$c2", $c2, 4), @('x', 'plan-aaaaaaaaaaaa-1', '', 2), @('y', "code-$cy", $cy, 7), @('z', "code-$cz", $cz, 9), @('w', "code-$cy", $cy, 7), @('v', "code-$('0' * 40)", ('0' * 40), 1), @('v', "code-$cy", $cy, 7))) {
        Set-BoxFile ".claude\sprint\belege\s99\$($e[0])\$($e[1]).json" (@{ bis = $e[2]; geschrieben = (Get-Stamp $since.AddHours($e[3])) } | ConvertTo-Json)
    }
    Set-BoxFile '.claude\sprint\belege\s99\x\plan-fassung-aaaaaaaaaaaa.md' 'erfundener Plan'
    (Get-Item (Join-Path $script:box '.claude\sprint\belege\s99\x\plan-fassung-aaaaaaaaaaaa.md')).LastWriteTimeUtc = $since.AddHours(1)
    Set-BoxFile '.claude\sprint\belege\s99\x\freigabe-aaaaaaaaaaaa.json' (@{ plan_sha256 = 'aaaaaaaaaaaa'; geschrieben = (Get-Stamp $since.AddHours(90)) } | ConvertTo-Json)

    $arch = Join-Path $script:box '.local\sprint-archive\s99'
    Remove-Item (Join-Path $arch 'numbers.txt') -ErrorAction SilentlyContinue
    $null = Invoke-Numbers
    Check 'Probe legt keine numbers.txt ab' (-not (Test-Path (Join-Path $arch 'numbers.txt')))
    $r = Invoke-Numbers -Archive
    $p = @(Get-Series | Where-Object { $_.kind -eq 'package' })
    Check 'nur das vollstaendige, eingespielte Paket hat einen Punkt' ($p.Count -eq 1 -and $p[0].key -ceq 's99-x') "($($p.key -join ', ') / $(Get-Text $r))"
    Check 'Werte des Punkts' ($p[0].package_seconds -eq 14400 -and $p[0].slot_wait_seconds -eq 3600 -and $p[0].check_rounds -eq 3 -and $p[0].fix_commits -eq 1 -and $p[0].way -ceq 'normal' -and $p[0].merged_at_source -ceq 'commit' -and $p[0].owner_wait_seconds -eq 320400 -and $p[0].role -ceq 'work_design') "($($p[0] | ConvertTo-Json -Compress))"
    Check 'unvollstaendiges Paket wird genannt' ((Get-Text $r) -like '*s99-y*laeuft_at*') "($(Get-Text $r))"
    Check 'nicht eingespieltes Paket wird nicht genannt (ausser in seiner Nachschau-Zeile)' ((@($r.Lines | Where-Object { $_ -notlike 'Nachschau s99-z:*' }) -join "`n") -notlike '*s99-z*')
    Check 'eingespielt, aber nicht fertig: genannt, kein Punkt' ((Get-Text $r) -like '*s99-w*nicht fertig*') "($(Get-Text $r))"
    Check 'verschwundener Stand eines Belegs haelt den Lauf nicht an' ($r.Code -eq 0 -and (Get-Text $r) -like '*s99-v*nicht mehr da*') "(Exit $($r.Code): $(Get-Text $r))"
    Check 'grosse Owner-Zeit ist nie Fund' (-not $r.Findings.Count -and (Get-Text $r) -like '*Owner-Zeit*') "($($r.Findings -join '; '))"
    Check 'Leerstand: 1 h ein freier Platz bei wartendem Paket, 2 Plaetze, 100 h' ((Get-Line $r 'Leerstand*') -like '*0.5 %*') "($(Get-Line $r 'Leerstand*'))"
    $txt = [System.IO.File]::ReadAllText((Join-Path $arch 'numbers.txt'), $u8)
    Check 'numbers.txt ohne einzelne Zeitpunkte, numbers.json daneben' ($txt -like '*Leerstand*' -and $txt -notmatch '\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}' -and (Test-Path (Join-Path $arch 'numbers.json'))) "($txt)"

    Write-Host 'Einspiel-Zeit aus dem Tagebuch:'
    Remove-Item (Join-Path $script:box '.local\tempo\series.jsonl')
    function Add-Diary([string]$When, [string]$Art, [string]$Bezug) {
        $f = Join-Path $script:box '.claude\sprint\tagebuch.md'
        New-Item -ItemType Directory -Force (Split-Path $f) | Out-Null
        $prev = if (Test-Path $f) { @([System.IO.File]::ReadAllLines($f))[-1] } else { '' }
        $body = "- $When | $Art | $Bezug | erfunden"
        [System.IO.File]::AppendAllText($f, "$body | $(Get-JournalChain $prev $body)`n", $u8)
    }
    Add-Diary ($since.AddHours(7).ToString("yyyy-MM-dd HH:mm:ss'+00:00'", $inv)) 'Einspielen' 's99-x abcdefabcdef'
    $null = Invoke-Numbers
    $p = @(Get-Series | Where-Object { $_.key -ceq 's99-x' })[0]
    Check 'Tagebuch geht vor dem Einspiel-Commit' ($p.merged_at_source -ceq 'diary' -and $p.package_seconds -eq 18000) "($($p | ConvertTo-Json -Compress))"

    Write-Host 'Nachschau-Punkt je Paket:'
    New-Box
    $ev = { param($P) Join-Path $script:box ".claude\sprint\belege\s99\$P" }
    function Set-Version([string]$P, [string]$Sha, [double]$Filed, $Yes) {
        $f = Join-Path (& $ev $P) "plan-fassung-$($Sha.Substring(0, 12)).md"
        Set-BoxFile ".claude\sprint\belege\s99\$P\plan-fassung-$($Sha.Substring(0, 12)).md" $script:planText
        (Get-Item $f).LastWriteTimeUtc = $since.AddHours($Filed)
        if ($null -ne $Yes) { Set-BoxFile ".claude\sprint\belege\s99\$P\freigabe-$($Sha.Substring(0, 12)).json" (@{ plan_sha256 = $Sha; geschrieben = (Get-Stamp $since.AddHours($Yes)) } | ConvertTo-Json) }
    }
    $script:planText = "Plan.`nKosten: 3 Euro erfunden`nAbweichung: keine`nVorhandenes: nichts`nFällt zuerst weg: nichts`n"
    Set-Version 'a' ('a' * 64) 1 3
    Set-Version 'e' ('b' * 64) 1 2
    Set-Version 'e' ('c' * 64) 4 6
    Set-BoxFile '.claude\plans\s99\plan-d.md' $script:planText
    $dSha = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($u8.GetBytes($script:planText))).ToLowerInvariant()
    Set-Version 'd' $dSha 5 $null
    function New-Running([string]$P, [double]$Done) { @{ paket = $P; state = 'fertig'; laeuft_at = (Get-Stamp $since); fertig_at = (Get-Stamp $since.AddHours($Done)) } }
    Set-BoxFile '.claude\sprint\s99.json' (@{ sprint = 's99'; pakete = @((New-Running 'a' 9), (New-Running 'b' 10), (New-Running 'c' 17), (New-Running 'd' 8), (New-Running 'e' 10), @{ paket = 'f'; state = 'bereit' }) } | ConvertTo-Json -Depth 8)
    $r = Invoke-Numbers -NoFetch
    Check 'nachschau_9h_2h_warten_7h_nicht_erreicht' ((Get-Line $r 'Nachschau s99-a:*') -like '*7 h 0 min*Nachschau-Punkt bei 8 h*') "($(Get-Line $r 'Nachschau s99-a:*'))"
    Check 'nachschau_10h_erreicht' ((Get-Line $r 'Nachschau s99-b:*') -like '*10 h 0 min*Nachschau-Punkt erreicht*') "($(Get-Line $r 'Nachschau s99-b:*'))"
    Check 'nachschau_17h_doppelter_wert' ((Get-Line $r 'Nachschau s99-c:*') -like '*doppelter Wert erreicht*') "($(Get-Line $r 'Nachschau s99-c:*'))"
    Check 'nachschau_ja_fehlt_3h_nicht_gezaehlt' ((Get-Line $r 'Nachschau s99-d:*') -like '*5 h 0 min*') "($(Get-Line $r 'Nachschau s99-d:*'))"
    Check 'nachschau_zwei_fassungen_beide_abgezogen' ((Get-Line $r 'Nachschau s99-e:*') -like '*7 h 0 min*') "($(Get-Line $r 'Nachschau s99-e:*'))"
    Check 'nachschau_ohne_start_keine_zeile' (-not (Get-Line $r 'Nachschau s99-f*'))
    $rows = @($r.Lines | Where-Object { $_ -like 'Nachschau *' })
    Check 'nachschau_keine_prozent_zahl' ($rows.Count -eq 5 -and -not @($rows | Where-Object { $_ -match '%' -or $_ -notlike '*Kontingent: meldet die Leitung' }).Count) "($($rows -join ' | '))"
    # Ein kaputter Eintrag kostet nur seine eigene Zeile.
    Set-BoxFile '.claude\sprint\belege\s99\b\freigabe-bbbbbbbbbbbb.json' '{ halb'
    $r = Invoke-Numbers -NoFetch
    Check 'nachschau_kaputter_eintrag_nur_seine_zeile' ((Get-Line $r 'Nachschau s99-b:*') -like '*nicht messbar*' -and (Get-Line $r 'Nachschau s99-a:*') -like '*7 h 0 min*') "($(Get-Line $r 'Nachschau s99-b:*'))"
    Remove-Item -LiteralPath (Join-Path (& $ev 'b') 'freigabe-bbbbbbbbbbbb.json')
    Check 'owner_wait_ohne_schalter_nur_letzte_freigabe' ((Get-SprintCloseOwnerWait (& $ev 'e')) -eq 7200 -and (Get-SprintCloseOwnerWait (& $ev 'e') -All) -eq 10800 -and $null -eq (Get-SprintCloseOwnerWait (& $ev 'd')))

    Write-Host 'Sprint-Zahlen gegen den vorigen Sprint:'
    New-Box @{ version_errors_from_sprint = 99 }
    Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'erfunden') $script:box | Out-Null
    $env:GIT_COMMITTER_DATE = Get-Stamp $since.AddHours(5)
    Invoke-SandboxGit @('tag', '-a', 'v1.2.1', '-m', 'erfunden') $script:box | Out-Null
    Invoke-SandboxGit @('tag', '-a', 'v1.3.0', '-m', 'erfunden') $script:box | Out-Null
    Remove-Item Env:GIT_COMMITTER_DATE
    Add-Diary ($since.AddHours(5).ToString("yyyy-MM-dd HH:mm:ss'+00:00'", $inv)) 'Gehakt' 'v1.2.0'
    Add-Diary ($since.AddHours(6).ToString("yyyy-MM-dd HH:mm:ss'+00:00'", $inv)) 'Gehakt' 'v1.2.0 Nachtrag'
    $r = Invoke-Numbers
    Check 'ohne vorigen Sprint: erste Messung, kein Fund' ($r.Code -eq 0 -and (Get-Line $r 'Fehler nach*') -like '*1*erste Messung*' -and (Get-Line $r 'Korrektur-Versionen*') -like '*1*erste Messung*') "(Exit $($r.Code): $(Get-Text $r))"
    Set-BoxFile '.local\sprint-archive\s98\numbers.json' '{ "v": 1, "sprint": "s98", "version_errors": 0, "correction_versions": 0, "idle_share_points": null }'
    $r = Invoke-Numbers
    Check 'mehr als im vorigen Sprint: Fund' ($r.Code -eq 1 -and ($r.Findings -join "`n") -like '*Fehler nach*' -and ($r.Findings -join "`n") -like '*Korrektur-Versionen*') "(Exit $($r.Code): $($r.Findings -join '; '))"

    Write-Host 'Alter Brief ohne Start:'
    Set-BoxFile '.claude\sprint\s98.json' (@{ sprint = 's98'; pakete = @(@{ paket = 'alt'; state = 'bereit'; bereit_at = (Get-Stamp $since.AddDays(-30)) }) } | ConvertTo-Json -Depth 5)
    $r = Invoke-Numbers
    Check 'liegengebliebener Brief eines frueheren Sprints ist kein Leerstand' ((Get-Line $r 'Leerstand*') -like 'Leerstand: 0 %*') "($(Get-Line $r 'Leerstand*'))"

    Write-Host 'Versions-Tags von GitHub:'
    $upstream = "$($script:box)-origin"
    $script:boxes.Add($upstream)
    git clone -q --bare $script:box $upstream
    $env:GIT_COMMITTER_DATE = Get-Stamp $since.AddHours(8)
    Invoke-SandboxGit @('tag', '-a', 'v1.2.2', '-m', 'erfunden') $upstream | Out-Null
    Remove-Item Env:GIT_COMMITTER_DATE
    Invoke-SandboxGit @('remote', 'add', 'origin', $upstream) $script:box | Out-Null
    $r = Invoke-Numbers
    Check 'ein nur bei origin vorhandener Tag zaehlt' ((Get-Line $r 'Korrektur-Versionen*') -like '*jetzt 2*') "($(Get-Line $r 'Korrektur-Versionen*'))"
    Invoke-SandboxGit @('remote', 'set-url', 'origin', "$upstream-fehlt") $script:box | Out-Null
    $r = Invoke-Numbers
    Check 'origin nicht erreichbar: nicht messbar, Exit 2' ($r.Code -eq 2 -and (Get-Line $r 'Korrektur-Versionen*') -like '*nicht messbar*') "(Exit $($r.Code): $(Get-Text $r))"
    Invoke-SandboxGit @('remote', 'remove', 'origin') $script:box | Out-Null

    $callBox = $script:box
    Write-Host 'Menge: Start, je Paket, Notizen:'
    # Feste Beispiel-Dateien aus ASCII, damit Zeichen = Byte. Wurzel-CLAUDE.md mit CRLF: gezaehlt wird als LF (10 Byte).
    function New-AmountBox([switch]$NoMemory, [hashtable]$Previous) {
        New-Box
        Set-BoxFile '.gitignore' ".local/`nlogs/`n"
        Set-BoxFile 'CLAUDE.md' "aaaa`r`nbbbb`r`n"
        foreach ($s in @(@('a-skill', 'aaaaa', ''), @('sprint-package', 'ccc', ''), @('build-feature', 'dddd', ''), @('review-plan', 'ee', ''), @('review-code', 'f', ''), @('b-skill', 'zzzzzzzzzz', "disable-model-invocation: true`n"))) {
            Set-BoxFile ".claude\skills\$($s[0])\SKILL.md" "---`nname: $($s[0])`ndescription: $($s[1])`n$($s[2])---`nbody-$($s[0])`n"
        }
        Set-BoxFile '.claude\agents\x.md' "---`nname: x`ndescription: gggg`n---`n"
        Set-BoxFile '.claude\agents\y.md' "---`nname: y`ndescription: hh`n---`n"
        Set-BoxFile '.claude\rules\always.md' "---`nname: always`n---`nimmer`n"
        Set-BoxFile '.claude\rules\ps.md' "---`npaths:`n  - `"**/*.ps1`"`n---`nregel-a`n"
        Set-BoxFile '.claude\rules\sql.md' "---`npaths:`n  - `"packages/*/db/**/*.sql`"`n---`nsql`n"
        Set-BoxFile '.claude\rules\ui.md' "---`npaths: [`"docs/site/**`", `"x/**`"]`n---`nui`n"
        Set-BoxFile '.claude\hooks\session_coordination.ps1' "`$ctx = 'start-hook-text'`n"
        Set-BoxFile 'scripts\CLAUDE.md' ('s' * 49 + "`n"); Set-BoxFile 'packages\CLAUDE.md' ('p' * 59 + "`n"); Set-BoxFile 'packages\finance\CLAUDE.md' ('f' * 69 + "`n")
        Set-BoxFile 'docs\x.md' "doc`n"
        Set-BoxFile '.claude\plans\s99\brief-a.md' ('a' * 99 + "`n"); Set-BoxFile '.claude\plans\s99\brief-b.md' ('b' * 199 + "`n")
        Set-BoxFile '.local\BACKLOG.md' "x`ny`nz`n"
        Set-BoxFile '.local\sprint-archive\s50\geheim-archiv.txt' "123456`n"
        if (-not $NoMemory) {
            $mem = 'logs\' + ((Get-SprintMainRoot $script:box) -replace '[^A-Za-z0-9-]', '-')
            Set-BoxFile "$mem\memory\MEMORY.md" ('m' * 39 + "`n"); Set-BoxFile "$mem\memory\geheim-notiz.md" ("n" * 9 + "`n")
        }
        if ($Previous) { Set-BoxFile '.local\sprint-archive\s98\numbers.json' ($Previous | ConvertTo-Json -Depth 5) }
        Invoke-SandboxGit @('add', '-A') $script:box | Out-Null
    }
    $always = "---`nname: always`n---`nimmer`n".Length; $psLen = "---`npaths:`n  - `"**/*.ps1`"`n---`nregel-a`n".Length; $sqlLen = "---`npaths:`n  - `"packages/*/db/**/*.sql`"`n---`nsql`n".Length
    $skillsLen = 0; foreach ($s in 'sprint-package:ccc', 'build-feature:dddd', 'review-plan:ee', 'review-code:f') { $n, $d = $s -split ':'; $skillsLen += "---`nname: $n`ndescription: $d`n---`nbody-$n`n".Length }
    $start = 10 + 15 + 6 + 40 + 15 + $always
    New-AmountBox
    $r = Invoke-Numbers -NoFetch
    $l = Get-Line $r 'Start-Menge*'
    Check 'Start-Menge: Summe der Teile (LF, Skills ohne disable-model-invocation, Regel ohne Pfad), erster Wert' ($l -ceq "Start-Menge: $start Byte (Haupt-CLAUDE.md 10, Skill-Beschreibungen 15, Agenten 6, Regeln ohne Pfad $always, Gedächtnis 40, Start-Hook 15), erster Wert") "($l)"
    $processBytes = $start + 150 + $skillsLen + 50 + $psLen; $domainBytes = $start + 150 + $skillsLen + 130 + $psLen + $sqlLen
    $l = Get-Line $r 'Menge je Paket:*'
    Check 'Menge je Paket: Brief im Mittel, Ordner-CLAUDE.md und passende Regeln, Fach ohne Doppelzaehlung' ($l -ceq "Menge je Paket: Prozess $processBytes Byte (erster Wert), Fach $domainBytes Byte (erster Wert)") "($l / erwartet $processBytes, $domainBytes)"
    $l = Get-Line $r 'Annahmen Menge je Paket*'
    Check 'Annahmen in einer Zeile: Skills, Ordner, Zahl der Briefe, Mittel' ($l -like '*2 Briefen*150 Byte*sprint-package, build-feature, review-plan, review-code*scripts/dev/*packages/finance/db*') "($l)"
    $l = Get-Line $r 'Notizen*'
    Check 'Notizen: je Kategorie Zahl, Repo-.md samt Regeltext, Backlog in Zeilen, ohne Namen aus .local und Gedaechtnis' ($l -like '*Repo-.md samt Regeltext 17 Dateien*Pläne 3 Dateien*Archiv 1 Datei, 7 Byte*Backlog 3 Zeilen*Gedächtnis 2 Dateien, 50 Byte*' -and (Get-Text $r) -notlike '*geheim*') "($l)"
    $r2 = Invoke-Numbers -NoFetch -Archive
    Check 'mit -Archive: die Zeilen stehen in numbers.txt, die Werte in numbers.json' ((Get-Content (Join-Path $script:box '.local\sprint-archive\s99\numbers.txt') -Raw) -like "*Start-Menge: $start Byte*Menge je Paket: Prozess $processBytes*Notizen*" -and (Get-Content (Join-Path $script:box '.local\sprint-archive\s99\numbers.json') -Raw | ConvertFrom-Json).start_bytes -eq $start)

    New-AmountBox -Previous @{ v = 1; sprint = 's98'; start_bytes = ($start - 10); start_missing = ''; package_process_bytes = ($processBytes + 5); package_domain_bytes = $domainBytes
        notes = @{ repo_md = @{ files = 17; bytes = 1 }; plans = @{ files = 3; bytes = 1 }; archive = @{ files = 1; bytes = 7 }; backlog = @{ lines = 1 }; memory = @{ files = 2; bytes = 50 } } }
    $r = Invoke-Numbers -NoFetch
    Check 'Vorwert: gewachsen um, gesunken um, unveraendert je Zeile' ((Get-Line $r 'Start-Menge*') -like '*vorher *, gewachsen um 10 Byte*' -and (Get-Line $r 'Menge je Paket*') -like "*Prozess $processBytes Byte (vorher $($processBytes + 5), gesunken um 5 Byte), Fach $domainBytes Byte (vorher $domainBytes, unverändert)*" -and (Get-Line $r 'Notizen*') -like '*Backlog 3 Zeilen (vorher 1, gewachsen um 2)*Gedächtnis 2 Dateien, 50 Byte (vorher 2 Dateien, 50 Byte, unverändert)*') "($(Get-Text $r))"
    Check 'Wachstum gegen den Vorwert ist kein Fund' (-not $r.Findings.Count -and (Get-Text $r) -notlike '*FUND*') "($($r.Findings -join ' // '))"

    New-AmountBox -NoMemory -Previous @{ v = 1; sprint = 's98'; start_bytes = $start; start_missing = ''; notes = @{ memory = @{ files = 2; bytes = 50 } } }
    $r = Invoke-Numbers -NoFetch
    Check 'Vorwert nicht vergleichbar gilt auch fuer die Menge je Paket' ((Get-Line $r 'Menge je Paket*') -like '*Prozess * Byte (Vorwert nicht vergleichbar), Fach * Byte (Vorwert nicht vergleichbar)*') "($(Get-Line $r 'Menge je Paket*'))"
    Remove-Item (Join-Path $script:box '.claude\plans\s99\brief-a.md'), (Join-Path $script:box '.claude\plans\s99\brief-b.md'); Set-BoxFile '.claude\hooks\session_coordination.ps1' "kein ctx`n"
    $r = Invoke-Numbers -NoFetch
    Check 'Gedaechtnis fehlt: nicht vorhanden statt Fehler, Vorwert mit Gedaechtnis nicht vergleichbar' ((Get-Line $r 'Start-Menge*') -like '*Gedächtnis nicht vorhanden*nicht vergleichbar*' -and (Get-Line $r 'Notizen*') -like '*Gedächtnis nicht vorhanden*' -and $r.Lines.Count -gt 5)  "($(Get-Text $r))"
    Check 'Hook-Muster trifft nicht und keine Briefe: nicht messbar, nie 0' ((Get-Line $r 'Start-Menge*') -like '*Start-Hook nicht messbar*' -and (Get-Line $r 'Menge je Paket*') -like '*nicht messbar*kein Brief*') "($(Get-Text $r))"
    Remove-Item (Join-Path $script:box '.claude\skills') -Recurse -Force; Set-BoxFile '.local\BACKLOG.md' ''
    $r = Invoke-Numbers -NoFetch
    Check 'Ordner der Skills fehlt: nicht messbar statt 0; leeres Backlog: 0 Zeilen' ((Get-Line $r 'Start-Menge*') -like '*Skill-Beschreibungen nicht messbar*' -and (Get-Line $r 'Notizen*') -like '*Backlog 0 Zeilen*') "($(Get-Line $r 'Start-Menge*'))"
    New-AmountBox -Previous @{ v = 1; sprint = 's98'; start_bytes = $start; start_missing = ''; package_process_bytes = 1; package_domain_bytes = 1 }
    Remove-Item (Join-Path $script:box '.claude\skills\review-code') -Recurse -Force
    $r = Invoke-Numbers -NoFetch
    Check 'Skill fehlt: Menge je Paket nicht messbar, kein Vergleich mit dem Vorwert' ((Get-Line $r 'Menge je Paket*') -like '*nicht messbar*Skill nicht gefunden: review-code*' -and (Get-Line $r 'Menge je Paket*') -notlike '*vorher*') "($(Get-Line $r 'Menge je Paket*'))"

    Write-Host 'Verbrauch je Paket (erfundene Protokolle):'
    function New-UsageBox([string]$StateOfB = 'laeuft') {
        New-Box
        $script:main = Get-SprintMainRoot $script:box
        $script:logDir = Join-Path $script:box ('logs\' + ($script:main -replace '[^A-Za-z0-9-]', '-'))
        function New-UsageEntry([string]$Paket, [string]$Session, [string]$Branch, $Running, [string]$State = 'laeuft') {
            @{ paket = $Paket; state = $State; role = 'work_mechanic'; model = 'erfunden'; session = $Session; branch = $Branch; bereit_at = (Get-Stamp $since); belegt_at = (Get-Stamp $since); laeuft_at = $Running; fertig_at = $null }
        }
        $register = @{ sprint = 's99'; pakete = @(
                (New-UsageEntry 'a' 'local_pa' 'feat/a' (Get-Stamp $since.AddHours(1)))
                (New-UsageEntry 'b' 'local_pb' 'feat/b' (Get-Stamp $since.AddHours(1)) $StateOfB)
                @{ paket = 'c'; state = 'bereit'; bereit_at = (Get-Stamp $since) }
            )
        }
        Set-BoxFile '.claude\sprint\s99.json' ($register | ConvertTo-Json -Depth 8)
        foreach ($s in @(@('local_pa', 'cli-pa'), @('local_pb', 'cli-pb'))) {
            Set-BoxFile "app\a\b\$($s[0]).json" (@{ sessionId = $s[0]; cliSessionId = $s[1]; cwd = $script:main; originCwd = $script:main; title = 'erfunden' } | ConvertTo-Json)
        }
    }
    # Eine Antwort-Zeile, wie Claude Code sie schreibt (je Inhaltsblock eine Zeile, darum dieselbe Kennung mehrfach).
    function Add-Usage {
        param([string]$Cli, [string]$Id, [string]$Model = 'modell-a', [long[]]$Tokens = @(1, 2, 3, 4), [double]$Hours = 5, [string]$Branch = 'feat/a',
            [switch]$Sub, [string]$Without = '', [string]$Dir = $script:logDir)
        $usage = [ordered]@{ input_tokens = $Tokens[0]; output_tokens = $Tokens[1]; cache_creation_input_tokens = $Tokens[2]; cache_read_input_tokens = $Tokens[3] }
        $msg = [ordered]@{ id = $Id; model = $Model; usage = $usage }
        $line = [ordered]@{ type = 'assistant'; timestamp = $since.AddHours($Hours).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", $inv); version = '9.9.9'; gitBranch = $Branch; message = $msg }
        switch ($Without) {
            'usage' { $msg.Remove('usage') }
            'id' { $msg.Remove('id') }
            'output_tokens' { $usage.Remove('output_tokens') }
            'version' { $line.Remove('version') }
            'timestamp' { $line.Remove('timestamp') }
            'model' { $msg.Remove('model') }
        }
        $file = if ($Sub) { Join-Path $Dir "$Cli\subagents\agent-1.jsonl" } else { Join-Path $Dir "$Cli.jsonl" }
        New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null
        [System.IO.File]::AppendAllText($file, (ConvertTo-Json -InputObject $line -Compress -Depth 5) + "`n", $u8)
        # Der Sprint-Start der Erfindung liegt in der Zukunft: Die Dateizeit muss dahinter liegen, sonst gilt die Datei als zu alt.
        [System.IO.File]::SetLastWriteTimeUtc($file, $since.AddHours(60))
    }
    function Add-UsageFixtures {
        Add-Usage 'cli-pa' 'msg1'
        Add-Usage 'cli-pa' 'msg1'
        Add-Usage 'cli-pa' 'msg1' -Tokens 1, 1, 3, 4
        Add-Usage 'cli-pa' 'msg2' -Model 'modell-b' -Tokens 10, 20, 30, 40
        Add-Usage 'cli-pa' 'msg3' -Hours -2 -Tokens 7000, 7000, 7000, 7000
        Add-Usage 'cli-pa' 'msg1' -Sub
        Add-Usage 'cli-pa' 'msg4' -Sub -Tokens 100, 200, 300, 400
        Add-Usage 'cli-pb' 'msg5' -Branch 'feat/b' -Tokens 5, 6, 7, 8
        Add-Usage 'cli-pb' 'msg2' -Branch 'feat/b' -Model 'modell-b' -Tokens 10, 20, 30, 40
        Add-Usage 'cli-x' 'msg6' -Branch 'feat/x' -Tokens 1000, 2000, 3000, 4000
        Add-Usage 'cli-y' 'msg7' -Branch 'feat/y' -Model 'modell-b' -Tokens 50, 60, 70, 80 -Dir "$($script:logDir)--claude-worktrees-w1"
        Add-Usage 'cli-z' 'msg8' -Branch 'feat/z' -Tokens 9000, 9000, 9000, 9000 -Dir (Join-Path $script:box 'logs\anderes-repo')
        Add-Usage 'cli-old' 'msg9' -Hours -3 -Tokens 8000, 8000, 8000, 8000
    }
    New-UsageBox; Add-UsageFixtures
    $r = Invoke-Numbers -Archive
    $t = Get-Text $r
    $baseCode = $r.Code
    Check 'je Paket und Modell eine Zeile, Arten getrennt, doppelte Kennung (auch im Unteragenten) einmal' ($t -like '*Verbrauch s99-a, modell-a: Eingabe 101, Ausgabe 202, Cache geschrieben 303, Cache gelesen 404 (2 Antworten)*') "($t)"
    Check 'zweites Modell des Pakets getrennt' ($t -like '*Verbrauch s99-a, modell-b: Eingabe 10, Ausgabe 20, Cache geschrieben 30, Cache gelesen 40 (1 Antwort)*') "($t)"
    Check 'Antwort, die auch im Protokoll eines zweiten Pakets steht, zaehlt nur beim ersten' ($t -like '*Verbrauch s99-b, modell-a: Eingabe 5, Ausgabe 6, Cache geschrieben 7, Cache gelesen 8 (1 Antwort)*' -and $t -notlike '*Verbrauch s99-b, modell-b*') "($t)"
    Check 'Sessions ohne Register in eigener Zeile, auch aus einem Arbeitsordner-Protokoll' ($t -like '*Verbrauch nicht einem Paket zugeordnet, modell-a: Eingabe 1000, Ausgabe 2000, Cache geschrieben 3000, Cache gelesen 4000 (1 Antwort)*' -and $t -like '*Verbrauch nicht einem Paket zugeordnet, modell-b: Eingabe 50, Ausgabe 60, Cache geschrieben 70, Cache gelesen 80 (1 Antwort)*') "($t)"
    Check 'vor dem Sprint-Start und fremde Repos zaehlen nicht, keine Summe ueber alles' ($t -notlike '*7000*' -and $t -notlike '*8000*' -and $t -notlike '*9000*' -and $t -notlike '*Verbrauch gesamt*' -and $t -notlike '*Verbrauch Summe*') "($t)"
    Check 'Paket ohne Session (bereit) hat keine Zeile; die Version der Protokolle steht da' ($t -notlike '*s99-c*' -and $t -like '*Claude Code 9.9.9*' -and $t -like '*2 Sessions nicht einem Paket zugeordnet*') "($t)"
    Check 'Zugehoerige Pakete stimmen mit dem Zweig im Protokoll ueberein: keine Gegenprobe-Meldung' ($t -notlike '*Gegenprobe*') "($t)"
    $txt = [System.IO.File]::ReadAllText((Join-Path $script:box '.local\sprint-archive\s99\numbers.txt'), $u8)
    Check 'numbers.txt traegt die Zeilen, ohne Pfad' ($txt -like '*Verbrauch s99-a, modell-a*' -and $txt -notlike "*$($script:box)*" -and $txt -notlike '*logs*') "($txt)"
    Check 'der Lauf ist wegen des Verbrauchs nicht unvollstaendig' ($t -notlike '*unvollst*Verbrauch*') "($t)"

    New-UsageBox
    Add-Usage 'cli-pa' 'msg1' -Branch 'feat/a'
    Add-Usage 'cli-pb' 'msg5' -Branch 'feat/anderer' -Tokens 5, 6, 7, 8
    $t = Get-Text (Invoke-Numbers)
    Check 'Gegenprobe: anderer Zweig im Protokoll als im Register: Hinweis zum Paket, Zahlen unveraendert' ($t -like '*Gegenprobe s99-b*' -and $t -notlike '*Gegenprobe s99-a*' -and $t -like '*Verbrauch s99-b, modell-a: Eingabe 5,*') "($t)"

    foreach ($case in @(@('usage', 'message.usage'), @('output_tokens', 'output_tokens'), @('id', 'message.id'), @('model', 'message.model'), @('version', 'version'), @('timestamp', 'timestamp'))) {
        New-UsageBox; Add-UsageFixtures
        Add-Usage 'cli-pa' 'msg-kaputt' -Without $case[0]
        $err = try { $null = Invoke-Numbers; '' } catch { $_.Exception.Message }
        Check "fehlt $($case[0]): der Lauf scheitert laut, nennt Feld und Session, keinen Pfad" ($err -like "*$($case[1])*" -and $err -like '*cli-pa*' -and $err -notlike "*$($script:box)*" -and $err -notlike '*.jsonl*') "($err)"
    }

    Check 'nach dem Fehler liegt numbers.json trotzdem da (Vergleich des naechsten Sprints)' (Test-Path (Join-Path $script:box '.local\sprint-archive\s99\numbers.json'))

    New-UsageBox; Add-UsageFixtures
    # Leerzeichen im JSON (anderes Schreibformat): die Antwort darf nicht still wegfallen.
    [System.IO.File]::AppendAllText((Join-Path $script:logDir 'cli-pb.jsonl'), '{ "type": "assistant", "timestamp": "2030-01-10T12:00:00.000Z", "version": "9.9.9", "message": { "id": "msg-spaced", "model": "modell-a", "usage": { "input_tokens": 100, "output_tokens": 1, "cache_creation_input_tokens": 1, "cache_read_input_tokens": 1 } } }' + "`n", $u8)
    [System.IO.File]::AppendAllText((Join-Path $script:logDir 'cli-pb.jsonl'), '["assistant"]' + "`n", $u8)
    $t = Get-Text (Invoke-Numbers)
    Check 'JSON mit Leerzeichen: Antwort wird gezaehlt; eine Zeile, die kein Objekt ist, stoert nicht' ($t -like '*Verbrauch s99-b, modell-a: Eingabe 105, Ausgabe 7,*(2 Antworten)*') "($t)"
    [System.IO.File]::AppendAllText((Join-Path $script:logDir 'cli-pa.jsonl'), '{"type":"assistant","timestamp":"2030-01-10T1', $u8)
    $r = Invoke-Numbers
    Check 'halb geschriebene letzte Zeile einer laufenden Session: uebergangen, kein Fehler' ((Get-Text $r) -like '*Verbrauch s99-a, modell-a: Eingabe 101,*' -and $r.Code -eq $baseCode) "(Exit $($r.Code): $(Get-Text $r))"
    [System.IO.File]::AppendAllText((Join-Path $script:logDir 'cli-pa.jsonl'), "`n" + '{"type":"assistant","timestamp":"2030-01-10T1' + "`n", $u8)
    $err = try { $null = Invoke-Numbers; '' } catch { $_.Exception.Message }
    Check 'kaputte Zeile mitten in der Datei: lauter Fehler mit Zeilennummer' ($err -like '*Session cli-pa, Zeile*kein JSON*') "($err)"

    New-UsageBox 'fertig'; Add-UsageFixtures
    Remove-Item (Join-Path $script:box 'app\a\b\local_pb.json')
    $r = Invoke-Numbers
    Check 'fertiges Paket ohne App-Datei: nur Hinweis-Zeile, Exit wie sonst' ($r.Code -eq $baseCode -and (Get-Text $r) -like '*Verbrauch s99-b: Session nicht in den App-Dateien*') "(Exit $($r.Code): $(Get-Text $r))"
    New-UsageBox; Add-UsageFixtures
    Set-BoxFile '.claude\sprint\s98.json' (@{ sprint = 's98'; pakete = @(@{ paket = 'alt'; state = 'fertig'; session = 'local_alt'; laeuft_at = (Get-Stamp $since.AddDays(-30)) }) } | ConvertTo-Json -Depth 5)
    $r = Invoke-Numbers
    Check 'Paket eines frueheren Sprints ohne App-Datei: keine Hinweis-Zeile, Exit wie sonst' ((Get-Text $r) -notlike '*s98-alt*' -and $r.Code -eq $baseCode) "(Exit $($r.Code): $(Get-Text $r))"
    New-UsageBox; Add-UsageFixtures
    Remove-Item (Join-Path $script:box 'app\a\b\local_pb.json')
    $r = Invoke-Numbers
    Check 'laufendes Paket ohne App-Datei: unvollstaendig, Paket genannt, die anderen Zeilen bleiben' ($r.Code -eq 2-and (Get-Text $r) -like '*Verbrauch s99-b*nicht*' -and (Get-Text $r) -like '*Verbrauch s99-a, modell-a*') "(Exit $($r.Code): $(Get-Text $r))"
    New-UsageBox; Add-UsageFixtures
    Remove-Item (Join-Path $script:logDir 'cli-pb.jsonl')
    $r = Invoke-Numbers
    Check 'laufendes Paket ohne Protokoll-Datei: unvollstaendig' ($r.Code -eq 2 -and (Get-Text $r) -like '*Verbrauch s99-b*Protokoll*') "(Exit $($r.Code): $(Get-Text $r))"
    New-UsageBox
    $r = Invoke-Numbers
    Check 'kein Protokoll-Ordner: nicht messbar, nie 0, kein Lauf-Fehler wegen des Ordners' ((Get-Line $r 'Verbrauch*') -like '*nicht messbar*' -and (Get-Text $r) -notlike '*Eingabe 0*') "($(Get-Text $r))"

    $script:box = $callBox
    Write-Host 'Aufruf:'
    $backlog = Join-Path $script:box 'BACKLOG.md'
    $cliLogs = Join-Path $script:box 'logs'; $cliApp = Join-Path $script:box 'app'
    [System.IO.File]::WriteAllText($backlog, "# Backlog`n", $u8)
    # Ohne Abruf; -Now fehlt: Die Laeufe fehlen dem Urteil, die Sprint-Zahlen nicht.
    $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File $cli -NoFetch -MainRoot $script:box -ProcessFile (Join-Path $script:box 'process.json') -LogRoot $cliLogs -AppRoot $cliApp)
    $code = $LASTEXITCODE
    Check 'ohne Abruf nie gruen: Exit 2, sagt es' ($code -eq 2 -and ($out -join "`n") -like '*nicht nachgesehen*') "(Exit $code`: $($out -join ' '))"
    Check 'ohne -Record bleibt das Backlog leer' ([System.IO.File]::ReadAllText($backlog) -ceq "# Backlog`n")
    foreach ($i in 1..2) { $null = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File $cli -NoFetch -Record -MainRoot $script:box -ProcessFile (Join-Path $script:box 'process.json') -BacklogFile $backlog -LogRoot $cliLogs -AppRoot $cliApp) }
    $entries = @([System.IO.File]::ReadAllLines($backlog) | Where-Object { $_ -like '- [[]Fund*' })
    Check '-Record zweimal: je Fund eine Zeile, ohne Werte' ($entries.Count -eq 2 -and -not @($entries | Where-Object { $_ -match '\d+ (statt|min|h) ' }).Count) "($($entries -join ' // '))"
    $broken = Join-Path $script:box 'kaputt.json'
    [System.IO.File]::WriteAllText($broken, '{ "limits": { "max_sessions": 2 } }', $u8)
    $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File $cli -NoFetch -MainRoot $script:box -ProcessFile $broken -LogRoot $cliLogs -AppRoot $cliApp)
    Check 'Schluessel fehlt: Exit 2' ($LASTEXITCODE -eq 2 -and ($out -join "`n") -like '*sprint_end_measure*') "($($out -join ' '))"
} finally {
    foreach ($b in $script:boxes) { Remove-Item -Recurse -Force $b -ErrorAction SilentlyContinue }
}

if ($script:failed) { Write-Host "sprint_end_numbers_test: $($script:failed) rot" -ForegroundColor Red }
else { Write-Host 'sprint_end_numbers_test: gruen' -ForegroundColor Green }
exit $script:failed
