#Requires -Version 7.6
# sprint_abschluss_abgleich.ps1 -- vergleicht die Regeln am Rechner (config/process.json des Haupt-Checkouts) mit GitHub. Nur lesend und
# ohne Anmeldung (github_public.ps1). Dot-sourcen; Einstieg scripts/dev/sprint_abschluss_abgleich.ps1, Test daneben (_test).
# Halb gelesene Regeln oder Umgebungen bei GitHub ergeben nur "unlesbar", nie Folge-Funde. Was anonym grundsaetzlich nicht lesbar ist, steht in Luecken.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
. (Join-Path $PSScriptRoot 'sprint_abschluss.ps1')
. (Join-Path $PSScriptRoot 'github_public.ps1')

# Regel-Teile fuer main und Versions-Tags, die process.json nicht nennt: die Gegenstuecke zu den Sperren am Rechner.
$AbschlussActionsApp = 15368   # Quelle GitHub Actions: nur sie darf einen Pflicht-Check erfuellen (process.json, _doc zu github_gate)
$AbschlussMainRegeln = 'deletion', 'non_fast_forward'
$AbschlussTagRegeln = 'update', 'deletion', 'creation'
$AbschlussAnfrage = [ordered]@{
    required_approving_review_count = 'keine Freigabe'
    require_code_owner_review       = 'keine Freigabe durch den Code-Owner'
    require_last_push_approval      = 'keine Freigabe nach dem letzten Push'
}
$AbschlussLuecken = @(
    'wer die Regeln umgehen darf (Ausnahmen)', 'Zahl der Deploy-Schlüssel', 'Namen der Umgebungs-Schlüssel', 'Rechte der Pakete im Register',
    'Repo-Einstellungen', 'Rechte der App-Kennung', 'klassische Tokens und der gh-Eintrag am Rechner')

function Test-AbschlussRegelTrifft([object[]]$Refs, [string[]]$Muster) { return [bool]@($Muster | Where-Object { $Refs -ccontains $_ }).Count }

function Compare-AbschlussRulesets($Def, [object[]]$Rulesets, $Funde) {
    $main = @(); $tags = @()
    foreach ($r in $Rulesets) {
        $patterns = if ($r.target -eq 'branch') { '~DEFAULT_BRANCH', 'refs/heads/main', '~ALL' } elseif ($r.target -eq 'tag') { 'refs/tags/v*', '~ALL' } else { continue }
        if (-not (Test-AbschlussRegelTrifft @($r.conditions.ref_name.include) $patterns)) { continue }
        $isMain = $r.target -eq 'branch'
        $without = @($r.conditions.ref_name.exclude | Where-Object { $_ })
        if ($without.Count) {
            $Funde.Add("Regel '$($r.name)' nimmt bei GitHub etwas aus: $($without -join ', ').")
            if (Test-AbschlussRegelTrifft $without $patterns) { continue }
        }
        if ($r.enforcement -ne 'active') { $Funde.Add("Regel '$($r.name)' ist bei GitHub nicht aktiv (Stand: $($r.enforcement))."); continue }
        if ($isMain) { $main += @($r.rules) } else { $tags += @($r.rules) }
    }
    $soll = @($Def.github_gate)
    $checks = @($main | Where-Object { $_.type -eq 'required_status_checks' } | ForEach-Object { $_.parameters.required_status_checks })
    $ist = @($checks | ForEach-Object { "$($_.context)" })
    foreach ($x in @($checks | Where-Object { $soll -ccontains $_.context -and $_.integration_id -ne $AbschlussActionsApp })) {
        $Funde.Add("Pflicht-Check '$($x.context)' darf bei GitHub auch eine andere Quelle als GitHub Actions erfüllen.")
    }
    foreach ($c in $soll) { if ($ist -cnotcontains $c) { $Funde.Add("Pflicht-Check '$c' fehlt in der Regel für main.") } }
    foreach ($c in $ist) { if ($soll -cnotcontains $c) { $Funde.Add("Pflicht-Check '$c' verlangt GitHub für main, er steht nicht in github_gate.") } }
    $pr = @($main | Where-Object { $_.type -eq 'pull_request' })
    if (-not $pr.Count) { $Funde.Add('main nimmt Änderungen ohne Anfrage an.') }
    else {
        foreach ($k in $AbschlussAnfrage.Keys) {
            $ok = @($pr | Where-Object { [int]$_.parameters.$k -ge 1 }).Count   # Zahl ab 1 oder wahr
            if (-not $ok) { $Funde.Add("Anfrage auf main: $($AbschlussAnfrage[$k]) verlangt.") }
        }
    }
    foreach ($t in $AbschlussMainRegeln) { if (@($main | ForEach-Object { $_.type }) -cnotcontains $t) { $Funde.Add("main ist nicht geschützt: Regel '$t' fehlt.") } }
    foreach ($t in $AbschlussTagRegeln) { if (@($tags | ForEach-Object { $_.type }) -cnotcontains $t) { $Funde.Add("Versions-Tags (v*) sind nicht geschützt: Regel '$t' fehlt.") } }
}

# $Fetch: { param($Pfad) Antwort von Invoke-GitHubPublic }.
function Compare-AbschlussUmgebungen($Def, [object[]]$Ist, [scriptblock]$Fetch, $Funde, $Unlesbar, $Hinweise) {
    foreach ($soll in @($Def.github_environments)) {
        $name = "$($soll.name)"
        $env = @($Ist | Where-Object { $_.name -ceq $name })[0]
        if (-not $env) { $Funde.Add("Umgebung '$name' fehlt bei GitHub."); continue }
        $hasReviewer = @($env.protection_rules | Where-Object { $_.type -eq 'required_reviewers' }).Count -gt 0
        $wantReviewer = @($soll.reviewer | Where-Object { $_ }).Count -gt 0
        if ($wantReviewer -and -not $hasReviewer) { $Funde.Add("Umgebung '$name' verlangt keine Freigabe, soll eine verlangen.") }
        if ($hasReviewer -and -not $wantReviewer) { $Funde.Add("Umgebung '$name' verlangt eine Freigabe, soll keine verlangen.") }
        if (-not $env.deployment_branch_policy.custom_branch_policies) { $Funde.Add("Umgebung '$name' hat keine eigene Zweig-Regel: jeder Zweig darf sie nutzen."); continue }
        $r = & $Fetch "environments/$name/deployment-branch-policies"
        if (-not $r.Ok) { $Unlesbar.Add("Zweig-Regeln der Umgebung '$name' ($($r.Reason))"); continue }
        $have = @($r.Data.branch_policies | ForEach-Object { "$($_.type) $($_.name)" } | Sort-Object)
        $want = @($soll.refs | ForEach-Object { "$(if ($_ -match '^v[0-9*]') { 'tag' } else { 'branch' }) $_" } | Sort-Object)
        if (($have -join ', ') -cne ($want -join ', ')) { $Funde.Add("Umgebung '$name' lässt bei GitHub [$($have -join ', ')] zu, soll [$($want -join ', ')].") }
    }
    $known = @($Def.github_environments | ForEach-Object { "$($_.name)" })
    $extra = @($Ist | Where-Object { $known -cnotcontains $_.name } | ForEach-Object { $_.name })
    if ($extra.Count) { $Hinweise.Add("weitere Umgebungen bei GitHub, nicht in process.json: $($extra -join ', ')") }
}

# Was nur ueber git geht: geschuetzte Zone und CODEOWNERS, wie sie bei GitHub auf main liegen.
function Compare-AbschlussDateien([string]$Main, $Def, [bool]$Fetch, $Funde, $Unlesbar) {
    if ($Fetch -and (Invoke-AbschlussGit $Main @('fetch', '--quiet', 'origin', 'main')).Code -ne 0) { $Unlesbar.Add('origin/main (Abruf gescheitert)'); return }
    $remote = Invoke-AbschlussGit $Main @('show', 'origin/main:config/process.json')
    if ($remote.Code -ne 0) { $Unlesbar.Add('config/process.json auf origin/main'); return }
    $there = ($remote.Out -join "`n") | ConvertFrom-Json -DateKind String
    if ((ConvertTo-Json $there.protected_zone -Depth 10 -Compress) -cne (ConvertTo-Json $Def.protected_zone -Depth 10 -Compress)) {
        $Funde.Add('Die geschützte Zone am Rechner weicht von der auf origin/main ab (sie speist den Check regeln).')
    }
    $owners = Invoke-AbschlussGit $Main @('show', 'origin/main:.github/CODEOWNERS')
    if ($owners.Code -ne 0 -or -not @($owners.Out | Where-Object { $_ -match '^\*\s+\S*@\S+' }).Count) { $Funde.Add('CODEOWNERS auf origin/main hat keine Zeile für alle Dateien.') }
}

function Invoke-AbschlussAbgleich {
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
        if ($complete) { Compare-AbschlussRulesets $def $details $funde }
    }
    $envs = & $fetch 'environments'
    if (-not $envs.Ok) { $unlesbar.Add("Umgebungen ($($envs.Reason))") }
    else { Compare-AbschlussUmgebungen $def @($envs.Data.environments) $fetch $funde $unlesbar $hinweise }
    Compare-AbschlussDateien $main $def (-not $NoFetch) $funde $unlesbar

    return [pscustomobject]@{ Funde = $funde.ToArray(); Unlesbar = $unlesbar.ToArray(); Hinweise = $hinweise.ToArray(); Luecken = $AbschlussLuecken }
}
