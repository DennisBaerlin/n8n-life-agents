#Requires -Version 7.6
# ci_wait.ps1 -- Urteile ueber GitHub-Laeufe, getrennt vom Netz-Abruf, damit scripts/dev/ci_wait_test.ps1 sie an erfundenen
# Lauf-Listen pruefen kann: Warte-Modus (-Wait) und Ampel (Get-CiLatestMainRuns) von scripts/check_ci_status.ps1, dazu
# Get-CiWaitVerdict und Test-CiPartialRun fuer die main-Push-Sperre (scripts/lib/main_push.ps1), Select-CiFullRun (uebersprungener
# Pruef-Teil) fuer den Job seen, Get-ReleaseVerdicts fuer scripts/lib/release_ready.ps1 und scripts/lib/release_overview.ps1. Dot-sourcen.

# Teil-Lauf: ein Handstart mit Suiten-Auswahl (free-gates.yml setzt den run-name "free-gates [Auswahl] ...") prueft nicht den
# ganzen Stand und zaehlt darum nie als Lauf des Workflows, weder gruen noch rot. Nur workflow_dispatch und Titel-Anfang: ein
# PR-Titel oder eine Commit-Message mit demselben Wort bleibt ein voller Lauf.
# Ebenso jeder free-gates-Lauf ausserhalb der Release-Zweige: auf feat-Branches faehrt er nur die betroffenen Suiten auf einem
# fortgeschriebenen Seed (free-gates.yml plan/stack-seed), welche das waren, steht nicht am Lauf. Release = Zweig main oder
# ein Tag v*, oder ein PR nach main (Regel wie Test-TestStackReleaseRef, hier aus den Feldern des API-Laufs). Nur eine Naeherung fuer
# Aufrufer ohne Abruf der Jobs; mit Abruf entscheidet Select-CiFullRun.
function Test-CiReleaseRun($Run) {
    $hb = "$($Run.head_branch)"
    return ($hb -eq 'main' -or $hb -match '^v[0-9][\w.+-]*$' -or
        @($Run.pull_requests | Where-Object { $_ -and "$($_.base.ref)" -eq 'main' }).Count -gt 0)
}
function Test-CiSelectionRun($Run) {
    return ("$($Run.event)" -eq 'workflow_dispatch' -and "$($Run.display_title)".StartsWith('free-gates [Auswahl]', [StringComparison]::Ordinal))
}
function Test-CiFreeGatesRun($Run) { return ("$($Run.path)" -like '*/free-gates.yml' -or "$($Run.name)" -eq 'free-gates') }
function Test-CiPartialRun($Run) {
    if (Test-CiSelectionRun $Run) { return $true }
    return ((Test-CiFreeGatesRun $Run) -and -not (Test-CiReleaseRun $Run))
}
# Teil-Lauf, den schon die Felder des Laufs beweisen, vor dem Abruf der Jobs: Ein Handstart auf einem Arbeits-Zweig hat in der
# Warteschlange noch keinen Job plan und hielte sonst als wartend oder abgebrochen einen gruenen Stand auf.
function Test-CiHandPartialRun($Run) {
    if (Test-CiSelectionRun $Run) { return $true }
    return ("$($Run.event)" -eq 'workflow_dispatch' -and (Test-CiFreeGatesRun $Run) -and
        "$($Run.head_branch)" -ne 'main' -and "$($Run.head_branch)" -notmatch '^v[0-9][\w.+-]*$')
}

# Je Workflow, dessen Pruef-Teil ausfallen kann (Schritt gate einer Anfrage, Urteil seen auf main), ein Job, der nur dann mit success endet,
# wenn der Lauf den ganzen Stand pruefte. free-gates: plan heisst plan-all, wenn er alle Suiten faehrt, sonst wie $CiPartialPlanJob. Aus den
# Feldern des Laufs geht das nicht hervor: GitHub leert pull_requests, sobald die Anfrage zu ist. Verdrahtung: ci_required_run_test.
$script:CiGateMarkerJob = @{ 'free-gates' = 'plan-all'; 'genericity' = 'job-budget' }
$script:CiPartialPlanJob = 'plan'

# Der juengste Lauf, der den Stand beurteilt. Gruen zaehlt nur mit erfolgreichem Marken-Job (Jobs nicht lesbar oder kein Abruf = nicht
# voll). Rot und laufend faellt nur weg, wenn ein gelaufener Job plan den Teil-Lauf belegt; Unbekanntes bleibt, damit kein Rot verdeckt wird.
# $Runs: juengste zuerst; $FetchJobs: { param($runId) Jobs des Laufs }. Rueckgabe: Run (voll, sonst $null), Skipped (juengster weggefallener).
function Select-CiFullRun([object[]]$Runs, [string]$Workflow, [scriptblock]$FetchJobs) {
    $marker = $script:CiGateMarkerJob[$Workflow]
    $skipped = $null
    foreach ($r in $Runs) {
        if ($marker) {
            $jobs = try { @(& $FetchJobs ([long]$r.id)) } catch { @() }
            $green = "$($r.status)" -eq 'completed' -and "$($r.conclusion)" -eq 'success'
            $drop = if ($green) { @($jobs | Where-Object { "$($_.name)" -eq $marker -and "$($_.conclusion)" -eq 'success' }).Count -eq 0 }
            else { $Workflow -eq 'free-gates' -and @($jobs | Where-Object { "$($_.name)" -eq $script:CiPartialPlanJob -and "$($_.conclusion)" -ne 'skipped' }).Count -gt 0 }
            if ($drop) { if (-not $skipped) { $skipped = $r }; continue }
        }
        return [pscustomobject]@{ Run = $r; Skipped = $skipped }
    }
    return [pscustomobject]@{ Run = $null; Skipped = $skipped }
}

# Juengster Lauf des Workflows auf dem Stand entscheidet: ein neuer Anlauf nach Rot gilt, der alte rote Lauf nicht.
# verdict: green | red | pending | none (kein Lauf dieses Workflows auf diesem Stand) | skipped (nur mit -FetchJobs: nur Laeufe,
# die nicht den ganzen Stand prueften). Ohne -FetchJobs zaehlt ein solcher Lauf gruen, wie bei GitHub als Pflicht-Check.
# -Tree: auch Laeufe eines Commits mit demselben Git-Baum.
# -IncludeBranchRuns: auch der free-gates-Lauf eines Arbeits-Branch (nur die betroffenen Suiten) zaehlt, nur der Handstart mit
# Auswahl nicht; fuer die Frage "ist dieser Branch-Stand gruen" (Sperre R13 in rule_guards.ps1, check_ci_status.ps1 -Wait).
function Get-CiWaitVerdict {
    param([object[]]$Runs, [Parameter(Mandatory)][string]$Workflow, [Parameter(Mandatory)][string]$Sha, [switch]$IncludeBranchRuns, [string]$Branch,
        [string]$Tree, [scriptblock]$FetchJobs)
    $mine = @($Runs | Where-Object {
            $_ -and ("$($_.name)" -eq $Workflow -or "$($_.path)" -like "*/$Workflow.yml") -and
            ("$($_.head_sha)".StartsWith($Sha, [StringComparison]::OrdinalIgnoreCase) -or ($Tree -and "$($_.head_commit.tree_id)" -eq $Tree)) -and
            (-not $Branch -or "$($_.head_branch)" -eq $Branch) -and
            -not $(if ($IncludeBranchRuns) { Test-CiSelectionRun $_ } elseif ($FetchJobs) { Test-CiHandPartialRun $_ } else { Test-CiPartialRun $_ })
        } | Sort-Object { [datetime]$_.created_at } -Descending)
    if ($mine.Count -eq 0) { return [pscustomobject]@{ verdict = 'none'; run = $null; branches = @() } }
    # Derselbe Stand auf zwei Branches (z. B. Arbeits-Branch und main nach dem Merge): ohne -Branch zaehlt der juengste Lauf, die Namen stehen im Urteil.
    $branches = @($mine | ForEach-Object { "$($_.head_branch)" } | Sort-Object -Unique)
    $run = $mine[0]
    if ($FetchJobs) {
        $pick = Select-CiFullRun $mine $Workflow $FetchJobs
        if (-not $pick.Run) { return [pscustomobject]@{ verdict = 'skipped'; run = $pick.Skipped; branches = $branches } }
        $run = $pick.Run
    }
    if ("$($run.status)" -ne 'completed') { return [pscustomobject]@{ verdict = 'pending'; run = $run; branches = $branches } }
    # Gruen ist nur success: ein uebersprungener oder neutraler Lauf hat den Stand nicht geprueft.
    $ok = "$($run.conclusion)" -eq 'success'
    return [pscustomobject]@{ verdict = $(if ($ok) { 'green' } else { 'red' }); run = $run; branches = $branches }
}

# Urteil eines Workflows fuer einen Versions-Stand (scripts/lib/release_ready.ps1, scripts/lib/release_overview.ps1): nur volle Laeufe
# (Select-CiFullRun). Wo ein Pruef-Teil uebersprungen werden kann, zaehlt auch ein Commit mit demselben Baum (der Merge-Commit der Anfrage
# hat eine andere ID als der gepruefte Zweig der Anfrage).
function Get-CiReleaseVerdict([object[]]$Runs, [string]$Workflow, [string]$Sha, [string]$Tree, [scriptblock]$FetchJobs) {
    if (-not $script:CiGateMarkerJob.ContainsKey($Workflow)) { return Get-CiWaitVerdict -Runs $Runs -Workflow $Workflow -Sha $Sha }
    return Get-CiWaitVerdict -Runs $Runs -Workflow $Workflow -Sha $Sha -Tree $Tree -FetchJobs $FetchJobs
}

# Fuer eine Version immer alle drei, auch auf einem reinen Text-Stand: der Verweis-Commit von version.yml laege in keinem Diff seit
# der letzten Marke, ein Pfad-Filter (Get-RequiredWorkflows, nur fuer main_push_guard) koennte ihn also nicht sehen.
$script:CiReleaseWorkflows = @('ci', 'free-gates', 'genericity')

# Get-ReleaseVerdicts -> [ordered]@{ <workflow> = Urteil von Get-CiReleaseVerdict (verdict, run) } je Workflow der festen Liste. Die eine
# Rechnung fuer "darf dieser Stand eine Version werden": release_ready.ps1 und der Job overview in version.yml.
function Get-ReleaseVerdicts([object[]]$Runs, [string]$Tip, [string]$Tree, [scriptblock]$FetchJobs) {
    $verdicts = [ordered]@{}
    foreach ($w in $script:CiReleaseWorkflows) { $verdicts[$w] = Get-CiReleaseVerdict $Runs $w $Tip $Tree $FetchJobs }
    return $verdicts
}

# Test-CiSeenGreen: hat dieser Stand schon einen gruenen vollen Lauf dieses Workflows? Fuer den Job seen in free-gates.yml und
# genericity.yml (scripts/ci_seen_green.ps1, nur beim Push auf main). Derselbe Stand ist derselbe Commit oder, mit -Tree, ein Commit mit
# demselben Git-Baum (head_commit.tree_id des Laufs): Der Merge-Commit der Anfrage nach main hat den Inhalt des
# geprueften Zweigs der Anfrage, aber eine neue ID. Zaehlt nur abgeschlossene Laeufe, nie den eigenen ($OwnRunId),
# nie Laeufe auf main, nie Handstarts mit Auswahl, nie Laeufe, die nicht den ganzen Stand prueften (Select-CiFullRun). Der
# juengste der uebrigen entscheidet: ein spaeterer roter schlaegt einen frueheren gruenen.
function Test-CiSeenGreen {
    param([object[]]$Runs, [Parameter(Mandatory)][string]$Workflow, [Parameter(Mandatory)][string]$Sha, [string]$Tree, [long]$OwnRunId, [scriptblock]$FetchJobs)
    $done = @($Runs | Where-Object {
            $_ -and ("$($_.name)" -eq $Workflow -or "$($_.path)" -like "*/$Workflow.yml") -and
            ("$($_.head_sha)".StartsWith($Sha, [StringComparison]::OrdinalIgnoreCase) -or ($Tree -and "$($_.head_commit.tree_id)" -eq $Tree)) -and
            [long]$_.id -ne $OwnRunId -and "$($_.head_branch)" -ne 'main' -and "$($_.status)" -eq 'completed' -and -not (Test-CiHandPartialRun $_)
        } | Sort-Object { [datetime]$_.created_at } -Descending)
    return ("$((Select-CiFullRun $done $Workflow $FetchJobs).Run.conclusion)" -eq 'success')
}

# Get-CiLatestMainRuns <Laeufe> -> je Workflow-Datei @{ Workflow; Run; Ok }: der juengste abgeschlossene Lauf auf main (release: auf
# einem Tag v*), ohne Teil-Laeufe. Gruppiert nach der Datei (path), nicht nach name: mit run-name im Workflow traegt name den Titel
# des Laufs, und der Lauf fiele aus seiner Gruppe. Ok auch bei skipped/neutral: die Ampel meldet Rot, nicht "nicht geprueft".
# PR-Laeufe zaehlen nie: der PR eines Forks aus dessen eigenem main traegt ebenfalls head_branch = main.
function Get-CiLatestMainRuns([object[]]$Runs) {
    foreach ($g in (@($Runs) | Where-Object { $_ -and "$($_.path)" -like '.github/workflows/*' } | Group-Object path)) {
        $wf = [System.IO.Path]::GetFileNameWithoutExtension($g.Name)
        $latest = $g.Group | Where-Object {
                "$($_.status)" -eq 'completed' -and -not (Test-CiPartialRun $_) -and "$($_.event)" -notlike 'pull_request*' -and
                ("$($_.head_branch)" -eq 'main' -or ($wf -eq 'release' -and "$($_.head_branch)" -like 'v*'))
            } | Sort-Object { [datetime]$_.created_at } -Descending | Select-Object -First 1
        if ($latest) { [pscustomobject]@{ Workflow = $wf; Run = $latest; Ok = ("$($latest.conclusion)" -in @('success', 'skipped', 'neutral')) } }
    }
}

# Lauf-Nummer als [long] formatiert: als Gleitkommazahl gelesen stuende sie in Exponenten-Schreibweise im Text.
function Format-CiWaitLine {
    param($Verdict)
    if (-not $Verdict.run) { return "$($Verdict.verdict): kein Lauf gefunden" }
    $r = $Verdict.run
    return ('{0}: {1} Run {2} ({3}{4}) {5}' -f $Verdict.verdict, $r.name, ([long]$r.id).ToString(), $r.status,
        $(if ($r.conclusion) { "/$($r.conclusion)" } else { '' }), $r.html_url)
}

function Get-CiWaitExitCode {
    param([string]$Verdict)
    switch ($Verdict) { 'green' { return 0 } 'red' { return 1 } default { return 2 } }
}

# Warte-Kern von scripts/check_ci_status.ps1 -Wait, ohne Netz und ohne echte Uhr testbar (scripts/dev/ci_wait_test.ps1): alle Workflows in
# einem Zyklus, Abrufe, Uhr und Schlaf kommen als Skriptbloecke herein. Endet immer: Exit 0 alle gruen, 1 rot (sofort beim ersten Rot),
# 2 nicht entschieden (GitHub fuenfmal nicht abrufbar, nach $NoRunAfterMin kein Lauf), 3 noch offen (nach $MaxMinutes, mit Zwischenstand).
# Gefilterte Abfrage leer oder gescheitert: nach $FallbackAfterMin (bei Fehler sofort) kommt die ungefilterte Liste, die hier per Hash (und
# Branch) gefiltert wird, samt Hinweis auf githubstatus.com; ein Workflow wartet nie auf den naechsten.
# $FetchFiltered(sha, branch), $FetchAll(), $FetchRun(id), $Status() -> Text oder $null, $Now() -> datetime, $Sleep(sekunden), $Say(text).
function Invoke-CiWait {
    param(
        [Parameter(Mandatory)][string[]]$Workflows, [Parameter(Mandatory)][string]$Sha, [string]$Branch, [long]$RunId,
        [double]$MaxMinutes = 12, [int]$PollSeconds = 30, [double]$FallbackAfterMin = 2, [double]$NoRunAfterMin = 10,
        [Parameter(Mandatory)][scriptblock]$FetchFiltered, [Parameter(Mandatory)][scriptblock]$FetchAll, [scriptblock]$FetchRun,
        [scriptblock]$Status = { $null }, [scriptblock]$Now = { Get-Date }, [scriptblock]$Sleep = { param($s) Start-Sleep -Seconds $s },
        [scriptblock]$Say = { param($t) Write-Host $t }
    )
    $start = & $Now
    $state = [ordered]@{}; foreach ($w in $Workflows) { $state[$w] = [pscustomobject]@{ Verdict = 'none'; Run = $null; Source = ''; Line = '' } }
    $errors = 0; $statusSaid = $false; $ambSaid = @{}
    $summary = {
        param($minutes)
        $parts = foreach ($w in $state.Keys) {
            $s = $state[$w]
            if ($s.Run) { '{0}: {1} (Run {2}{3})' -f $w, $s.Verdict, ([long]$s.Run.id).ToString(), $(if ($s.Source -eq 'ungefiltert') { ', aus der ungefilterten Liste' } else { '' }) }
            else { '{0}: kein Lauf gefunden' -f $w }
        }
        'Zwischenstand nach {0:N1} min: {1}' -f $minutes, ($parts -join '; ')
    }
    while ($true) {
        $elapsed = ((& $Now) - $start).TotalMinutes
        $anyOk = $false; $filtered = $null; $all = $null; $allTried = $false; $lastErr = ''
        if ($RunId) {
            try { $one = & $FetchRun $RunId; $anyOk = $true } catch { $one = $null; $lastErr = $_.Exception.Message }
            if ($one) {
                $v = if ("$($one.status)" -ne 'completed') { 'pending' } elseif ("$($one.conclusion)" -eq 'success') { 'green' } else { 'red' }
                $s = $state[$Workflows[0]]; $s.Verdict = $v; $s.Run = $one; $s.Source = 'Lauf-Nummer'
            }
        } else {
            try { $filtered = @(& $FetchFiltered $Sha $Branch); $anyOk = $true } catch { $lastErr = $_.Exception.Message }
            foreach ($w in $Workflows) {
                $s = $state[$w]
                if ($s.Verdict -eq 'green') { continue }
                $v = if ($null -ne $filtered) { Get-CiWaitVerdict -Runs $filtered -Workflow $w -Sha $Sha -Branch $Branch -IncludeBranchRuns } else { [pscustomobject]@{ verdict = 'none'; run = $null; branches = @() } }
                $src = 'gefiltert'
                if ($v.verdict -eq 'none' -and ($null -eq $filtered -or $elapsed -ge $FallbackAfterMin)) {
                    if (-not $allTried) {
                        $allTried = $true
                        try { $all = @(& $FetchAll); $anyOk = $true } catch { $all = $null; if (-not $lastErr) { $lastErr = $_.Exception.Message } }
                        if (-not $statusSaid) {
                            $statusSaid = $true
                            $st = try { & $Status } catch { $null }
                            & $Say ('Gefilterte Abfrage ohne Lauf (oder gescheitert); die ungefilterte Liste wird benutzt und selbst nach Hash gefiltert. githubstatus.com: {0}' -f $(if ($st) { $st } else { 'nicht abrufbar' }))
                        }
                    }
                    if ($null -ne $all) {
                        $v2 = Get-CiWaitVerdict -Runs $all -Workflow $w -Sha $Sha -Branch $Branch -IncludeBranchRuns
                        if ($v2.verdict -ne 'none') { $v = $v2; $src = 'ungefiltert' }
                    }
                }
                $s.Verdict = $v.verdict; $s.Run = $v.run; $s.Source = $src
                if ($v.run -and -not $Branch -and @($v.branches).Count -gt 1 -and -not $ambSaid[$w]) {
                    $ambSaid[$w] = $true
                    & $Say ("WARNUNG: derselbe Stand hat Laeufe von '{0}' auf mehreren Branches ({1}); es zaehlt der juengste. Mit -Branch den gemeinten nennen." -f $w, (@($v.branches) -join ', '))
                }
            }
        }
        foreach ($w in $state.Keys) {
            $s = $state[$w]
            $line = if ($s.Run) { (Format-CiWaitLine ([pscustomobject]@{ verdict = $s.Verdict; run = $s.Run })) + $(if ($s.Source -eq 'ungefiltert') { ' [ungefilterte Liste]' } else { '' }) } else { "none: $w kein Lauf gefunden" }
            if ($line -ne $s.Line) { & $Say $line; $s.Line = $line }
        }
        $red = @($state.Keys | Where-Object { $state[$_].Verdict -eq 'red' })
        if ($red.Count) {
            $r = $state[$red[0]].Run
            & $Say ('ROT: {0} (Logs: .\scripts\dev\workflow_run.ps1 -LogFailed {1})' -f ($red -join ', '), ([long]$r.id).ToString())
            return [pscustomobject]@{ Exit = 1; Verdicts = $state }
        }
        if (@($state.Keys | Where-Object { $state[$_].Verdict -ne 'green' }).Count -eq 0) {
            & $Say ('GRUEN: {0}' -f ($Workflows -join ', '))
            return [pscustomobject]@{ Exit = 0; Verdicts = $state }
        }
        if ($anyOk) { $errors = 0 } else {
            $errors++
            if ($errors -ge 5) { & $Say ('NICHT ENTSCHIEDEN: GitHub fuenfmal nicht abrufbar ({0})' -f $lastErr); return [pscustomobject]@{ Exit = 2; Verdicts = $state } }
        }
        $none = @($state.Keys | Where-Object { $state[$_].Verdict -eq 'none' })
        if ($none.Count -and $elapsed -ge $NoRunAfterMin) {
            & $Say ("NICHT ENTSCHIEDEN: nach {0:N0} Minuten kein Lauf von '{1}' auf diesem Stand, auch nicht in der ungefilterten Liste (Name oder Hash falsch, oder der Workflow laeuft hier nicht von selbst; ein Handstart mit Suiten-Auswahl zaehlt nie als Lauf des Stands)" -f $elapsed, ($none -join ', '))
            return [pscustomobject]@{ Exit = 2; Verdicts = $state }
        }
        if ($elapsed -ge $MaxMinutes) {
            & $Say ('NOCH OFFEN: Frist von {0:0.##} min erreicht. {1}' -f $MaxMinutes, (& $summary $elapsed))
            return [pscustomobject]@{ Exit = 3; Verdicts = $state }
        }
        # Nie ueber die Frist hinaus schlafen: der naechste Zyklus beginnt spaetestens bei -MaxMinutes.
        & $Sleep ([int][math]::Max(1, [math]::Min($PollSeconds, [math]::Ceiling(($MaxMinutes - $elapsed) * 60))))
    }
}