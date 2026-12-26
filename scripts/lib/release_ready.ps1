#Requires -Version 7.6
# release_ready.ps1 -- Urteil "Release bereit": Nutzer-Sichtbares seit dem letzten Tag ist da, jedes Stueck mit dem Ja des Owners am
# Kopf seiner Anfrage nach main (abgenommen bei GitHub), und der Stand ist gruen.
# Release-Umfang = Nutzer-Sichtbares; Unterbau (keine Datei nach Test-UiSurfacePath) loest das Urteil nie aus und haelt es nie auf.
# Getrennt vom Abruf (git, GitHub), damit scripts/dev/release_ready_test.ps1 es an erfundenen Staenden prueft.
# Aufruf und Einblendung: scripts/dev/release_ready.ps1. Dot-sourcen.

. (Join-Path $PSScriptRoot 'rule_guards.ps1')
. (Join-Path $PSScriptRoot 'ci_wait.ps1')

# Workflows und Urteil je Workflow: $CiReleaseWorkflows und Get-ReleaseVerdicts in ci_wait.ps1 (hier selbst geladen),
# dieselbe Rechnung wie der Job overview in version.yml.

# Ein Eintrag je Commit der ersten Eltern-Linie seit dem Tag: ein Merge bringt den Stand seines zweiten Elters (Kopf der Anfrage), ein
# direkter Commit sich selbst. Commit = der Commit auf main (merge_commit_sha der Anfrage), SecondParent = zweiter Elter oder ''.
# $Lines: Ausgabe von git rev-list --first-parent --parents <tag>..<main> ("<commit> <eltern...>").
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
            if ($subj -match "^Merge (?:pull request #\d+ from |branch |remote-tracking branch )?'?([^'\s]+)'?") { $label = $Matches[1] }
            $items += [pscustomobject]@{ Rev = $p[2]; Label = $label; Files = @(& $ChangedFiles $p[1] $p[2]); Commit = $p[0]; SecondParent = $p[2] }
        } else {
            $items += [pscustomobject]@{ Rev = $p[0]; Label = $subj; Files = @(& $CommitFiles $p[0]); Commit = $p[0]; SecondParent = '' }
        }
    }
    return , $items
}

# Alle Eintraege von $Path ueber alle Seiten; $Get: { param($path) eine Seite }.
function Get-ReleasePages([string]$Path, [scriptblock]$Get) {
    $all = [System.Collections.Generic.List[object]]::new()
    for ($page = 1; $page -le 10; $page++) {
        $items = @((& $Get "${Path}?per_page=100&page=$page") | ForEach-Object { $_ })
        foreach ($i in $items) { $all.Add($i) }
        if ($items.Count -lt 100) { break }
    }
    return $all.ToArray()   # ohne Komma: Die Aufrufer sammeln mit @(), ein Komma machte daraus einen einzigen Eintrag
}

# Die Anfrage, die $Commit nach main brachte: gemergt, Ziel main, merge_commit_sha = $Commit; bei einem Merge-Commit zusaetzlich
# head.sha = $SecondParent (Squash und Direkt-Commit haben keinen). $Pulls: Antwort von commits/<commit>/pulls. Kein oder mehr als ein
# Treffer -> $null: Dann ist unklar, wessen Ja zaehlt.
function Select-ReleasePull([object[]]$Pulls, [string]$Commit, [string]$SecondParent) {
    $hit = @($Pulls | Where-Object { $_ -and $_.merged_at -and "$($_.base.ref)" -ceq 'main' -and "$($_.merge_commit_sha)" -ceq $Commit -and
            (-not $SecondParent -or "$($_.head.sha)" -ceq $SecondParent) })
    if ($hit.Count -ne 1) { return $null }
    return $hit[0]
}

# Ja des Owners an genau $Head: Der letzte Eintrag von $Owner mit APPROVED, CHANGES_REQUESTED oder DISMISSED entscheidet (Regel wie
# scripts/dev/approval_request.ps1 und pr_merge.ps1); ein verworfenes APPROVED steht als DISMISSED da. $Reviews chronologisch.
function Test-OwnerApprovedHead([object[]]$Reviews, [string]$Owner, [string]$Head) {
    $decisive = @($Reviews | Where-Object { $_ -and "$($_.user.login)" -ieq $Owner -and "$($_.state)" -cin @('APPROVED', 'CHANGES_REQUESTED', 'DISMISSED') })
    if (-not $decisive.Count) { return $false }
    $last = $decisive[-1]
    return ("$($last.state)" -ceq 'APPROVED' -and "$($last.commit_id)" -ceq $Head)
}

# 'approved' | 'missing' | 'no-pull' fuer einen Eintrag. $Reviews: { param($number) Reviews der Anfrage }; wirft, wenn GitHub nicht antwortet.
function Get-ReleaseApprovalState($Item, [object[]]$Pulls, [scriptblock]$Reviews, [string]$Owner) {
    $pull = Select-ReleasePull $Pulls $Item.Commit $Item.SecondParent
    if (-not $pull) { return 'no-pull' }
    if (Test-OwnerApprovedHead @(& $Reviews $pull.number) $Owner "$($pull.head.sha)") { return 'approved' }
    return 'missing'
}

# Push-bereit: lokaler Branch, dessen Kopf origin noch nicht kennt und dessen Datenschutz-Stempel fuer sein eigenes Ziel gilt.
# Claude haelt nichts zurueck: von ci, free-gates und genericity belegt ein Zweig vor seiner Anfrage hoechstens ci (keine Schlange). main/master und Tags nie (Owner-Wort).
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

# $Verdicts: @{ <workflow> ='green'|'red'|'pending'|'none'|'skipped' }; $HasApproval: { param($item) } -> Get-ReleaseApprovalState
# (nur fuer Nutzer-Sichtbares gefragt); wirft er, ist nichts entschieden und nie bereit.
# Rueckgabe: Ready, Line (Einblendung nur wenn bereit, sonst leer), Reasons (warum nicht).
function Get-ReleaseReadiness([object[]]$Items, [hashtable]$Verdicts, [scriptblock]$HasApproval, [string]$Tag) {
    $reasons = @()
    $short = { param($r) ([string]$r).Substring(0, [Math]::Min(8, ([string]$r).Length)) }
    $ui = @($Items | Where-Object { $_ -and @($_.Files | Where-Object { $_ -and (Test-UiSurfacePath $_) }).Count -gt 0 })
    if ($ui.Count -eq 0) { $reasons += "keine nutzer-sichtbare Aenderung seit $Tag" }
    $missing = @(); $noPull = @()
    try {
        foreach ($it in $ui) {
            $state = & $HasApproval $it
            if ($state -ceq 'no-pull') { $noPull += $it } elseif ($state -cne 'approved') { $missing += $it }
        }
    } catch { $reasons += "GitHub nicht abrufbar: $($_.Exception.Message)" }
    $name = { param($list) ($list | ForEach-Object { "$($_.Label) ($(& $short $_.Rev))" }) -join ', ' }
    if ($missing.Count) { $reasons += 'Ja bei GitHub fehlt: ' + (& $name $missing) }
    if ($noPull.Count) { $reasons += 'keine eindeutige Anfrage nach main: ' + (& $name $noPull) }
    $noRun = $false; $skipped = @()
    foreach ($w in $script:CiReleaseWorkflows) {
        $v = if ($Verdicts -and $Verdicts.ContainsKey($w)) { [string]$Verdicts[$w] } else { 'none' }
        if ($v -ne 'green') { $reasons += "GitHub-Lauf $w`: $v" }
        if ($v -eq 'none') { $noRun = $true }
        if ($v -eq 'skipped') { $skipped += $w }
    }
    $start = { param($wfs, $ref) ($wfs | ForEach-Object { ".\scripts\dev\workflow_run.ps1 -Workflow $_ -Ref $ref" }) -join '; ' }
    if ($noRun) {
        $none = @($script:CiReleaseWorkflows | Where-Object { -not ($Verdicts -and $Verdicts.ContainsKey($_)) -or [string]$Verdicts[$_] -eq 'none' })
        $reasons += 'fehlende Laeufe auf main, ohne Auswahl starten: ' + (& $start $none 'main')
    }
    if ($skipped.Count) {
        $reasons += 'kein voller Lauf (Pruef-Teil uebersprungen oder Jobs nicht lesbar); nach dem Merge ohne Auswahl auf main starten: ' +
            (& $start $skipped 'main')
    }
    $line = $null
    $labels = @($ui | ForEach-Object { $_.Label } | Select-Object -Unique)
    $scope = "$($labels.Count) nutzer-sichtbare Aenderung(en) seit $Tag ($($labels -join ', '))"
    if ($reasons.Count -eq 0) {
        $line = "Release bereit: $scope - dem Owner das Release vorschlagen, mit Vorher/Nachher des Gesamtstands auf derselben Karte (Skill /release; ein rc nur bei bekanntem Live-Risiko, mit Begruendung)."
    }
    return [pscustomobject]@{ Ready = ($reasons.Count -eq 0); Line = $line; Reasons = $reasons }
}
