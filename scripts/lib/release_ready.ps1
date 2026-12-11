#Requires -Version 7.6
# release_ready.ps1 -- Urteil "Release bereit": Nutzer-Sichtbares seit dem letzten Tag ist da, samt Gesamtstand abgenommen und gruen.
# Release-Umfang = Nutzer-Sichtbares; Unterbau (keine Datei nach Test-UiSurfacePath) loest das Urteil nie aus und haelt es nie auf.
# Getrennt vom Abruf (git, GitHub), damit scripts/dev/release_ready_test.ps1 es an erfundenen Staenden prueft.
# Aufruf und Einblendung: scripts/dev/release_ready.ps1. Dot-sourcen.

. (Join-Path $PSScriptRoot 'rule_guards.ps1')

# GitHub-Workflows, die fuer den Integrations-Stand gruen sein muessen: alle drei, auch auf einem reinen Text-Stand
# (docs/reference/sessions.md Release-Ablauf).
$script:ReleaseReadyWorkflows = @('ci', 'free-gates', 'genericity')

# Urteil je Workflow fuer den Release-Stand, nur volle Laeufe (Select-CiFullRun, ci_wait.ps1). Wo ein Pruef-Teil uebersprungen werden
# kann, zaehlt auch ein Commit mit demselben Baum: Der Handstart auf main nach dem Merge hat eine andere Commit-ID. Ein gruener
# Push-Lauf auf main zaehlt dort nicht, er ueberspringt Pruef-Teile schon gesehener Staende bei gruenem Marken-Job.
function Get-ReleaseVerdicts([object[]]$Runs, [string]$Tip, [string]$Tree, [scriptblock]$FetchJobs) {
    $gatedRuns = @($Runs | Where-Object { -not ("$($_.event)" -eq 'push' -and "$($_.head_branch)" -eq 'main' -and "$($_.conclusion)" -eq 'success') })
    $verdicts = @{}
    foreach ($w in $script:ReleaseReadyWorkflows) {
        $verdict = if ($script:CiGateMarkerJob.ContainsKey($w)) { Get-CiWaitVerdict -Runs $gatedRuns -Workflow $w -Sha $Tip -Tree $Tree -FetchJobs $FetchJobs }
            else { Get-CiWaitVerdict -Runs $Runs -Workflow $w -Sha $Tip }
        $verdicts[$w] = $verdict.verdict
    }
    return $verdicts
}

# Ein Eintrag je Commit der ersten Eltern-Linie seit dem Tag: ein Merge bringt den Stand seines zweiten Elters (die Abnahme gilt
# dessen Commit, wie bei Test-MergeAbnahmeRule), ein direkter Commit sich selbst.
# $Lines: Ausgabe von git rev-list --first-parent --parents <tag>..<integ> ("<commit> <eltern...>").
# $Subject: { param($rev) Betreffzeile }; $ChangedFiles: { param($base, $rev) Dateien von base...rev };
# $CommitFiles: { param($rev) Dateien des Commits }.
function Get-ReleaseItems([string[]]$Lines, [scriptblock]$Subject, [scriptblock]$ChangedFiles, [scriptblock]$CommitFiles) {
    $items = @()
    foreach ($line in $Lines) {
        $p = @(([string]$line).Trim() -split '\s+' | Where-Object { $_ })
        if ($p.Count -lt 2) { continue }
        $subj = [string](& $Subject $p[0])
        if ($p.Count -ge 3) {
            $label = $subj
            if ($subj -match "^Merge (?:branch |remote-tracking branch )?'?([^'\s]+)'?") { $label = $Matches[1] }
            $items += [pscustomobject]@{ Rev = $p[2]; Label = $label; Files = @(& $ChangedFiles $p[1] $p[2]) }
        } else {
            $items += [pscustomobject]@{ Rev = $p[0]; Label = $subj; Files = @(& $CommitFiles $p[0]) }
        }
    }
    return , $items
}

# Push-bereit: lokaler Branch, dessen Kopf origin noch nicht kennt und dessen Datenschutz-Stempel fuer sein eigenes Ziel gilt.
# Die Leitung haelt nichts zurueck: ein Arbeits-Zweig startet nur ci (eigene Gruppe, keine Schlange). main/master und Tags nie (Owner-Wort).
# $Branches: @{ Name; Head }; $UnknownToOrigin: { param($head) bool }; $IsStamped: { param($name) bool } (privacy_outgoing -Check).
function Get-PushReadyLines([object[]]$Branches, [scriptblock]$UnknownToOrigin, [scriptblock]$IsStamped) {
    $lines = @()
    foreach ($b in $Branches) {
        if (-not $b -or $b.Name -match '^(main|master)$') { continue }
        if (-not (& $UnknownToOrigin $b.Head)) { continue }
        if (-not (& $IsStamped $b.Name)) { continue }
        $lines += "Push-bereit, noch nicht auf origin: $($b.Name) @ $(([string]$b.Head).Substring(0, [Math]::Min(12, ([string]$b.Head).Length)))"
    }
    return $lines
}

# $Verdicts: @{ <workflow> ='green'|'red'|'pending'|'none'|'skipped' }; $HasVermerk: { param($art, $ref) bool }; $Tip: Kopf des
# Integrations-Stands. Er braucht die Abnahme selbst: Die Abnahme-Sperre prueft den Commit, der geholt wird, nicht dessen Teile.
# $IntegBranch: Name in der Meldung zu fehlenden Laeufen.
# Rueckgabe: Ready, Line (Einblendung: bereit, oder es fehlt nur die Abnahme des Kopfs; sonst leer), Reasons (warum nicht).
function Get-ReleaseReadiness([object[]]$Items, [hashtable]$Verdicts, [scriptblock]$HasVermerk, [string]$Tag, [string]$Tip, [string]$IntegBranch = '<integ>') {
    $reasons = @()
    $short = { param($r) ([string]$r).Substring(0, [Math]::Min(8, ([string]$r).Length)) }
    $ui = @($Items | Where-Object { $_ -and @($_.Files | Where-Object { $_ -and (Test-UiSurfacePath $_) }).Count -gt 0 })
    if ($ui.Count -eq 0) { $reasons += "keine nutzer-sichtbare Aenderung seit $Tag" }
    $missing = @($ui | Where-Object { -not (& $HasVermerk 'abnahme' $_.Rev) })
    if ($missing.Count) { $reasons += 'Abnahme fehlt: ' + (($missing | ForEach-Object { "$($_.Label) ($(& $short $_.Rev))" }) -join ', ') }
    $noRun = $false; $skipped = @()
    foreach ($w in $script:ReleaseReadyWorkflows) {
        $v = if ($Verdicts -and $Verdicts.ContainsKey($w)) { [string]$Verdicts[$w] } else { 'none' }
        if ($v -ne 'green') { $reasons += "GitHub-Lauf $w`: $v" }
        if ($v -eq 'none') { $noRun = $true }
        if ($v -eq 'skipped') { $skipped += $w }
    }
    if ($noRun) { $reasons += "fehlende Laeufe: sie startet die Anfrage $IntegBranch -> main (docs/reference/sessions.md Release-Ablauf)" }
    if ($skipped.Count) {
        $reasons += 'kein voller Lauf (Pruef-Teil uebersprungen oder Jobs nicht lesbar); nach dem Merge ohne Auswahl auf main starten: ' +
            (($skipped | ForEach-Object { "gh workflow run $_.yml --ref main" }) -join '; ') + " (hat main inzwischen einen anderen Inhalt: --ref $IntegBranch)"
    }
    $onlyTip = $false
    if ($ui.Count -and -not ($Tip -and (& $HasVermerk 'abnahme' $Tip))) {
        $onlyTip = [bool]$Tip -and $reasons.Count -eq 0
        $reasons += "Abnahme des Gesamtstands fehlt ($(& $short $Tip)): erst Vorher/Nachher des Gesamtstands (Skill /ui-task), Abnahme und Release auf eine Karte"
    }
    $line = $null
    $labels = @($ui | ForEach-Object { $_.Label } | Select-Object -Unique)
    $scope = "$($labels.Count) nutzer-sichtbare Aenderung(en) seit $Tag ($($labels -join ', '))"
    if ($reasons.Count -eq 0) {
        $line = "Release bereit: $scope - dem Owner das Release vorschlagen (ein rc nur bei bekanntem Live-Risiko, mit Begruendung)."
    } elseif ($onlyTip) {
        $line = "Release fast bereit: $scope - erst Vorher/Nachher des Gesamtstands $(& $short $Tip) zeigen (Skill /ui-task), dann Abnahme und Release auf eine Karte."
    }
    return [pscustomobject]@{ Ready = ($reasons.Count -eq 0); Line = $line; Reasons = $reasons }
}
