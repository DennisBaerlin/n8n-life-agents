#Requires -Version 7.6
# sprint_end_compare.ps1 -- vergleicht die Regeln am Rechner (config/process.json des Haupt-Checkouts) mit GitHub. Nur lesend und
# ohne Anmeldung (github_public.ps1). Dot-sourcen; Einstieg scripts/dev/sprint_end_compare.ps1, Test daneben (_test).
# Halb gelesene Regeln oder Umgebungen bei GitHub ergeben nur "unlesbar", nie Folge-Funde. Was anonym grundsaetzlich nicht lesbar ist, steht in Luecken.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
. (Join-Path $PSScriptRoot 'sprint_end_common.ps1')
. (Join-Path $PSScriptRoot 'github_public.ps1')

# Regel-Teile fuer main und Versions-Tags, die process.json nicht nennt: die Gegenstuecke zu den Sperren am Rechner.
$SprintCloseActionsApp = 15368   # Quelle GitHub Actions: nur sie darf einen Pflicht-Check erfuellen (process.json, _doc zu github_gate)
$SprintCloseMainRules = 'deletion', 'non_fast_forward'
$SprintCloseTagRules = 'update', 'deletion', 'creation'
$SprintClosePullRequest = [ordered]@{
    required_approving_review_count = 'keine Freigabe'
    require_code_owner_review       = 'keine Freigabe durch den Code-Owner'
    require_last_push_approval      = 'keine Freigabe nach dem letzten Push'
    # GitHub-Standard laut Doku, Vorschau; betrifft nur Copilot-Anfragen ohne Person. Soll: wahr.
    require_extra_approval_for_unattributed_changes = 'keine weitere Freigabe für Änderungen ohne Person (Copilot)'
}
$SprintCloseGaps = @(
    'wer die Regeln umgehen darf (Ausnahmen)', 'Zahl der Deploy-Schlüssel', 'Namen der Umgebungs-Schlüssel', 'Rechte der Pakete im Register',
    'Repo-Einstellungen', 'Rechte der App-Kennung', 'klassische Tokens und der gh-Eintrag am Rechner')

# Actions-Policies (process.json github_exceptions.actions_policies) sind ohne Anmeldung nicht lesbar (403 auch fuer die App): je eine Luecke.
function Get-SprintCloseGaps($Def) {
    $policies = @($Def.github_exceptions.actions_policies | Where-Object { $_ } |
            ForEach-Object { "Actions-Policy $($_.name): Ziel $($_.target), Ereignis $($_.event), $($_.check)" })
    return @($SprintCloseGaps) + $policies
}

function Test-SprintCloseRuleRef([object[]]$Refs, [string[]]$Patterns) { return [bool]@($Patterns | Where-Object { $Refs -ccontains $_ }).Count }

function Compare-SprintCloseRulesets($Def, [object[]]$Rulesets, $Findings) {
    $main = @(); $tags = @()
    foreach ($r in $Rulesets) {
        $patterns = if ($r.target -eq 'branch') { '~DEFAULT_BRANCH', 'refs/heads/main', '~ALL' } elseif ($r.target -eq 'tag') { 'refs/tags/v*', '~ALL' } else { continue }
        if (-not (Test-SprintCloseRuleRef @($r.conditions.ref_name.include) $patterns)) { continue }
        $isMain = $r.target -eq 'branch'
        $without = @($r.conditions.ref_name.exclude | Where-Object { $_ })
        if ($without.Count) {
            $Findings.Add("Regel '$($r.name)' nimmt bei GitHub etwas aus: $($without -join ', ').")
            if (Test-SprintCloseRuleRef $without $patterns) { continue }
        }
        if ($r.enforcement -ne 'active') { $Findings.Add("Regel '$($r.name)' ist bei GitHub nicht aktiv (Stand: $($r.enforcement))."); continue }
        if ($isMain) { $main += @($r.rules) } else { $tags += @($r.rules) }
    }
    $expected = @($Def.github_gate)
    $checks = @($main | Where-Object { $_.type -eq 'required_status_checks' } | ForEach-Object { $_.parameters.required_status_checks })
    $actual = @($checks | ForEach-Object { "$($_.context)" })
    foreach ($x in @($checks | Where-Object { $expected -ccontains $_.context -and $_.integration_id -ne $SprintCloseActionsApp })) {
        $Findings.Add("Pflicht-Check '$($x.context)' darf bei GitHub auch eine andere Quelle als GitHub Actions erfüllen.")
    }
    foreach ($c in $expected) { if ($actual -cnotcontains $c) { $Findings.Add("Pflicht-Check '$c' fehlt in der Regel für main.") } }
    foreach ($c in $actual) { if ($expected -cnotcontains $c) { $Findings.Add("Pflicht-Check '$c' verlangt GitHub für main, er steht nicht in github_gate.") } }
    $pr = @($main | Where-Object { $_.type -eq 'pull_request' })
    if (-not $pr.Count) { $Findings.Add('main nimmt Änderungen ohne Anfrage an.') }
    else {
        foreach ($k in $SprintClosePullRequest.Keys) {
            $ok = @($pr | Where-Object { [int]$_.parameters.$k -ge 1 }).Count   # Zahl ab 1 oder wahr
            if (-not $ok) { $Findings.Add("Anfrage auf main: $($SprintClosePullRequest[$k]) verlangt.") }
        }
    }
    foreach ($t in $SprintCloseMainRules) { if (@($main | ForEach-Object { $_.type }) -cnotcontains $t) { $Findings.Add("main ist nicht geschützt: Regel '$t' fehlt.") } }
    foreach ($t in $SprintCloseTagRules) { if (@($tags | ForEach-Object { $_.type }) -cnotcontains $t) { $Findings.Add("Versions-Tags (v*) sind nicht geschützt: Regel '$t' fehlt.") } }
}

# $Fetch: { param($Path) Antwort von Invoke-GitHubPublic }.
function Compare-SprintCloseEnvironments($Def, [object[]]$Actual, [scriptblock]$Fetch, $Findings, $Unreadable, $Notes) {
    foreach ($expected in @($Def.github_environments)) {
        $name = "$($expected.name)"
        $env = @($Actual | Where-Object { $_.name -ceq $name })[0]
        if (-not $env) { $Findings.Add("Umgebung '$name' fehlt bei GitHub."); continue }
        $hasReviewer = @($env.protection_rules | Where-Object { $_.type -eq 'required_reviewers' }).Count -gt 0
        $wantReviewer = @($expected.reviewer | Where-Object { $_ }).Count -gt 0
        if ($wantReviewer -and -not $hasReviewer) { $Findings.Add("Umgebung '$name' verlangt keine Freigabe, soll eine verlangen.") }
        if ($hasReviewer -and -not $wantReviewer) { $Findings.Add("Umgebung '$name' verlangt eine Freigabe, soll keine verlangen.") }
        if (-not $env.deployment_branch_policy.custom_branch_policies) { $Findings.Add("Umgebung '$name' hat keine eigene Zweig-Regel: jeder Zweig darf sie nutzen."); continue }
        $r = & $Fetch "environments/$name/deployment-branch-policies"
        if (-not $r.Ok) { $Unreadable.Add("Zweig-Regeln der Umgebung '$name' ($($r.Reason))"); continue }
        $have = @($r.Data.branch_policies | ForEach-Object { "$($_.type) $($_.name)" } | Sort-Object)
        $want = @($expected.refs | ForEach-Object { "$(if ($_ -match '^v[0-9*]') { 'tag' } else { 'branch' }) $_" } | Sort-Object)
        if (($have -join ', ') -cne ($want -join ', ')) { $Findings.Add("Umgebung '$name' lässt bei GitHub [$($have -join ', ')] zu, soll [$($want -join ', ')].") }
    }
    $known = @($Def.github_environments | ForEach-Object { "$($_.name)" })
    $extra = @($Actual | Where-Object { $known -cnotcontains $_.name } | ForEach-Object { $_.name })
    if ($extra.Count) { $Notes.Add("weitere Umgebungen bei GitHub, nicht in process.json: $($extra -join ', ')") }
}

# Was nur ueber git geht: geschuetzte Zone und CODEOWNERS, wie sie bei GitHub auf main liegen.
function Compare-SprintCloseFiles([string]$Main, $Def, [bool]$Fetch, $Findings, $Unreadable) {
    if ($Fetch -and (Invoke-SprintCloseGit $Main @('fetch', '--quiet', 'origin', 'main')).Code -ne 0) { $Unreadable.Add('origin/main (Abruf gescheitert)'); return }
    $remote = Invoke-SprintCloseGit $Main @('show', 'origin/main:config/process.json')
    if ($remote.Code -ne 0) { $Unreadable.Add('config/process.json auf origin/main'); return }
    $there = ($remote.Out -join "`n") | ConvertFrom-Json -DateKind String
    if ((ConvertTo-Json $there.protected_zone -Depth 10 -Compress) -cne (ConvertTo-Json $Def.protected_zone -Depth 10 -Compress)) {
        $Findings.Add('Die geschützte Zone am Rechner weicht von der auf origin/main ab (sie speist den Check rule-changes).')
    }
    $owners = Invoke-SprintCloseGit $Main @('show', 'origin/main:.github/CODEOWNERS')
    if ($owners.Code -ne 0 -or -not @($owners.Out | Where-Object { $_ -match '^\*\s+\S*@\S+' }).Count) { $Findings.Add('CODEOWNERS auf origin/main hat keine Zeile für alle Dateien.') }
}

function Invoke-SprintCloseCompare {
    param([string]$MainRoot, [string]$Slug, [scriptblock]$Rest, [switch]$NoFetch)
    $main = Get-SprintMainRoot $MainRoot
    $def = Get-ProcessDef (Join-Path $main 'config\process.json')
    $funde = [System.Collections.Generic.List[string]]::new()
    $unlesbar = [System.Collections.Generic.List[string]]::new()
    $hinweise = [System.Collections.Generic.List[string]]::new()
    $fetch = { param($Path) Invoke-GitHubPublic $Path -Slug $Slug -Rest $Rest }

    $list = Invoke-GitHubPublicAll 'rulesets' -Slug $Slug -Rest $Rest
    if (-not $list.Ok) { $unlesbar.Add("Regeln bei GitHub ($($list.Reason))") }
    else {
        $details = @(); $complete = $true
        foreach ($r in @($list.Data)) {
            $d = & $fetch "rulesets/$($r.id)"
            if (-not $d.Ok) { $unlesbar.Add("Regel '$($r.name)' ($($d.Reason))"); $complete = $false; continue }
            $details += $d.Data
        }
        if ($complete) { Compare-SprintCloseRulesets $def $details $funde }
    }
    $envs = & $fetch 'environments'
    if (-not $envs.Ok) { $unlesbar.Add("Umgebungen ($($envs.Reason))") }
    else { Compare-SprintCloseEnvironments $def @($envs.Data.environments) $fetch $funde $unlesbar $hinweise }
    Compare-SprintCloseFiles $main $def (-not $NoFetch) $funde $unlesbar

    return [pscustomobject]@{ Findings = $funde.ToArray(); Unreadable = $unlesbar.ToArray(); Notes = $hinweise.ToArray(); Gaps = Get-SprintCloseGaps $def }
}

# Zeilen fuer Ausgabe und compare.txt im Archiv; eine Quelle, damit beide gleich sind.
function Format-SprintCloseCompare($Result) {
    "Regel-Abgleich: $($Result.Findings.Count) Fund(e), $($Result.Unreadable.Count) nicht lesbar."
    foreach ($f in $Result.Findings) { "  FUND: $f" }
    foreach ($u in $Result.Unreadable) { "  NICHT LESBAR: $u" }
    foreach ($h in $Result.Notes) { "  Hinweis: $h" }
    "  Nicht vergleichbar (ohne Anmeldung nicht lesbar): $($Result.Gaps -join '; ')."
}

# Nach dem Vergleich, nur mit $Record: Funde ins Backlog, dann die Ausgabe als compare.txt ins Archiv. Beides fuer sich: Ein unbekannter
# Sprint verliert keine Funde, ein gescheitertes Backlog keine Ablage. Ohne $Record ist der Lauf eine Probe und legt keinen Teil der
# Uebergabe ab (scripts/lib/sprint_end_archive.ps1 zaehlte ihn sonst als Vergleich des Sprint-Endes). -> Code (Get-SprintCloseExitCode, 2 bei jedem Fehler) und Lines.
function Complete-SprintCloseCompare($Result, [string]$Main, [string]$Sprint, [bool]$Record, [string]$BacklogFile) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $out = @(Format-SprintCloseCompare $Result)
    foreach ($l in $out) { $lines.Add($l) }
    $code = Get-SprintCloseExitCode $Result.Findings.Count $Result.Unreadable.Count
    if ($Record -and $Result.Findings.Count) {
        try { Add-SprintCloseFindings @($Result.Findings | ForEach-Object { "Regel-Abgleich: $_" }) $Main $BacklogFile | ForEach-Object { $lines.Add("$_") } }
        catch { $lines.Add("NICHT INS BACKLOG: $($_.Exception.Message)"); $code = 2 }
    }
    if (-not $Record) { $lines.Add('Probe: nicht abgelegt; für die Übergabe mit -Record.') }
    else {
        try { $lines.Add("Abgelegt: $(Save-SprintCloseArchiveText $Main $Sprint 'compare.txt' $out)") }
        catch { $lines.Add("NICHT ABGELEGT: $($_.Exception.Message)"); $code = 2 }
    }
    return [pscustomobject]@{ Code = $code; Lines = $lines.ToArray() }
}
