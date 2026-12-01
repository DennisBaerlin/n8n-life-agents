#Requires -Version 7.6
# ci_wait.ps1 -- Urteile ueber GitHub-Laeufe, getrennt vom Netz-Abruf, damit scripts/dev/ci_wait_test.ps1 sie an erfundenen
# Lauf-Listen pruefen kann: Warte-Modus (-Wait) und Ampel (Get-CiLatestMainRuns) von scripts/check_ci_status.ps1, dazu
# Get-CiWaitVerdict und Test-CiPartialRun fuer die main-Push-Sperre (scripts/lib/main_push.ps1). Dot-sourcen.

# Teil-Lauf: ein Handstart mit Suiten-Auswahl (free-gates.yml setzt den run-name "free-gates [Auswahl] ...") prueft nicht den
# ganzen Stand und zaehlt darum nie als Lauf des Workflows, weder gruen noch rot. Nur workflow_dispatch und Titel-Anfang: ein
# PR-Titel oder eine Commit-Message mit demselben Wort bleibt ein voller Lauf.
# Ebenso jeder free-gates-Lauf ausserhalb der Release-Zweige: auf feat-Branches faehrt er nur die betroffenen Suiten auf einem
# fortgeschriebenen Seed (free-gates.yml plan/stack-seed), welche das waren, steht nicht am Lauf. Release = Zweig main, integ/* oder
# ein Tag v*, oder ein PR nach main (Regel wie Test-TestStackReleaseRef, hier aus den Feldern des API-Laufs).
function Test-CiReleaseRun($Run) {
    $hb = "$($Run.head_branch)"
    return ($hb -eq 'main' -or $hb.StartsWith('integ/', [StringComparison]::Ordinal) -or $hb -match '^v[0-9]' -or
        @($Run.pull_requests | Where-Object { $_ -and "$($_.base.ref)" -eq 'main' }).Count -gt 0)
}
function Test-CiSelectionRun($Run) {
    return ("$($Run.event)" -eq 'workflow_dispatch' -and "$($Run.display_title)".StartsWith('free-gates [Auswahl]', [StringComparison]::Ordinal))
}
function Test-CiPartialRun($Run) {
    if (Test-CiSelectionRun $Run) { return $true }
    $isFree = "$($Run.path)" -like '*/free-gates.yml' -or "$($Run.name)" -eq 'free-gates'
    return ($isFree -and -not (Test-CiReleaseRun $Run))
}

# Juengster Lauf des Workflows auf dem Stand entscheidet: ein neuer Anlauf nach Rot gilt, der alte rote Lauf nicht.
# verdict: green | red | pending | none (kein Lauf dieses Workflows auf diesem Stand).
# -IncludeBranchRuns: auch der free-gates-Lauf eines Arbeits-Branch (nur die betroffenen Suiten) zaehlt, nur der Handstart mit
# Auswahl nicht; fuer die Frage "ist dieser Branch-Stand gruen" (Sperre R13 in rule_guards.ps1, check_ci_status.ps1 -Wait).
function Get-CiWaitVerdict {
    param([object[]]$Runs, [Parameter(Mandatory)][string]$Workflow, [Parameter(Mandatory)][string]$Sha, [switch]$IncludeBranchRuns)
    $mine = @($Runs | Where-Object {
            $_ -and ("$($_.name)" -eq $Workflow -or "$($_.path)" -like "*/$Workflow.yml") -and "$($_.head_sha)".StartsWith($Sha, [StringComparison]::OrdinalIgnoreCase) -and
            -not $(if ($IncludeBranchRuns) { Test-CiSelectionRun $_ } else { Test-CiPartialRun $_ })
        } | Sort-Object { [datetime]$_.created_at } -Descending)
    if ($mine.Count -eq 0) { return [pscustomobject]@{ verdict = 'none'; run = $null } }
    $run = $mine[0]
    if ("$($run.status)" -ne 'completed') { return [pscustomobject]@{ verdict = 'pending'; run = $run } }
    # Gruen ist nur success, wie in Get-PinParentProblems (main_push.ps1): ein uebersprungener oder neutraler Lauf hat den Stand nicht geprueft.
    $ok = "$($run.conclusion)" -eq 'success'
    return [pscustomobject]@{ verdict = $(if ($ok) { 'green' } else { 'red' }); run = $run }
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
