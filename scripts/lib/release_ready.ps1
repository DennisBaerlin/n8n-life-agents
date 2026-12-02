#Requires -Version 7.6
# release_ready.ps1 -- Urteil "Release bereit": Nutzer-Sichtbares seit dem letzten Tag ist da, abgenommen und auf GitHub gruen.
# Release-Umfang = Nutzer-Sichtbares; Unterbau (keine Datei nach Test-UiSurfacePath) loest das Urteil nie aus und haelt es nie auf.
# Getrennt vom Abruf (git, GitHub), damit scripts/dev/release_ready_test.ps1 es an erfundenen Staenden prueft.
# Aufruf und Einblendung: scripts/dev/release_ready.ps1. Dot-sourcen.

. (Join-Path $PSScriptRoot 'rule_guards.ps1')

# GitHub-Workflows, die auf dem Integrations-Stand gruen sein muessen (Liste und Namen wie in Sperre R13, rule_guards.ps1).
$script:ReleaseReadyWorkflows = $script:GreenWorkflows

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
# Die Leitung haelt nichts zurueck; Vorrang und Plaetze regelt die GitHub-Warteschlange. main/master und Tags nie (Owner-Wort).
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

# $Verdicts: @{ <workflow> ='green'|'red'|'pending'|'none' }; $HasVermerk: { param($art, $ref) bool }.
# Rueckgabe: Ready, Line (Einblendung, nur wenn bereit), Reasons (warum nicht).
function Get-ReleaseReadiness([object[]]$Items, [hashtable]$Verdicts, [scriptblock]$HasVermerk, [string]$Tag) {
    $reasons = @()
    $ui = @($Items | Where-Object { $_ -and @($_.Files | Where-Object { $_ -and (Test-UiSurfacePath $_) }).Count -gt 0 })
    if ($ui.Count -eq 0) { $reasons += "keine nutzer-sichtbare Aenderung seit $Tag" }
    $missing = @($ui | Where-Object { -not (& $HasVermerk 'abnahme' $_.Rev) })
    if ($missing.Count) { $reasons += 'Abnahme fehlt: ' + (($missing | ForEach-Object { "$($_.Label) ($(([string]$_.Rev).Substring(0, [Math]::Min(8, ([string]$_.Rev).Length))))" }) -join ', ') }
    foreach ($w in $script:ReleaseReadyWorkflows) {
        $v = if ($Verdicts -and $Verdicts.ContainsKey($w)) { [string]$Verdicts[$w] } else { 'none' }
        if ($v -ne 'green') { $reasons += "GitHub-Lauf $w`: $v" }
    }
    $line = $null
    if ($reasons.Count -eq 0) {
        $labels = @($ui | ForEach-Object { $_.Label } | Select-Object -Unique)
        $line = "Release bereit: $($labels.Count) nutzer-sichtbare Aenderung(en) seit $Tag ($($labels -join ', ')) - dem Owner das Release vorschlagen (ein rc nur bei bekanntem Live-Risiko, mit Begruendung)."
    }
    return [pscustomobject]@{ Ready = ($reasons.Count -eq 0); Line = $line; Reasons = $reasons }
}
