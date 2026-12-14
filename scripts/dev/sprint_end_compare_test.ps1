#Requires -Version 7.6
# sprint_end_compare_test.ps1 -- prueft den Vergleich der Regeln am Rechner mit GitHub (scripts/lib/sprint_end_compare.ps1)
# mit erfundenen Antworten: passender Aufbau ohne Fund, je Abweichung ein Fund, nicht Lesbares nie gruen. Ohne Netz, Wegwerf-Ordner.
# Usage: .\scripts\dev\sprint_end_compare_test.ps1   Exit-Code = Anzahl roter Faelle.
# gate: manual (Verdrahtung mit G1; dann entfaellt diese Zeile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
. (Join-Path $PSScriptRoot '..\lib\sprint_end_compare.ps1')
$script:failed = 0
$u8 = [System.Text.UTF8Encoding]::new($false)

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}

$box = Join-Path ([IO.Path]::GetTempPath()) ('sprint_end_compare_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $box 'main'
$zone = @{ include = @(@{ path = '.claude/**' }); exclude = @() }
$def = [ordered]@{
    github_gate         = @('lint', 'gate-result', 'regeln')
    github_environments = @(@{ name = 'release'; refs = @('main'); reviewer = @('owner') }, @{ name = 'sign'; refs = @('v*'); reviewer = @() })
    protected_zone      = $zone
    github_exceptions   = @{ actions_policies = @(@{ name = 'allow-pull-request-target-rules'; target = '.github/workflows/rules.yml'; event = 'pull_request_target'; check = 'von Hand zu prüfen (Settings, Actions, Policies)' }) }
}

# Antworten, die zum Aufbau passen; ein Fall aendert eine Kopie davon.
function New-Answers {
    $pr = @{ type = 'pull_request'; parameters = @{ required_approving_review_count = 1; require_code_owner_review = $true; require_last_push_approval = $true; require_extra_approval_for_unattributed_changes = $true } }
    $checks = @{ type = 'required_status_checks'; parameters = @{ required_status_checks = @(@{ context = 'lint'; integration_id = 15368 }, @{ context = 'gate-result'; integration_id = 15368 }, @{ context = 'regeln'; integration_id = 15368 }) } }
    $include = @{ ref_name = @{ include = @('~DEFAULT_BRANCH'); exclude = @() } }
    $tags = @{ ref_name = @{ include = @('refs/tags/v*'); exclude = @() } }
    return @{
        'rulesets'   = @(@{ id = 1; name = 'main: Tor' }, @{ id = 2; name = 'main: Schutz' }, @{ id = 3; name = 'tags: fest' }, @{ id = 4; name = 'tags: anlegen' })
        'rulesets/1' = @{ name = 'main: Tor'; target = 'branch'; enforcement = 'active'; conditions = $include; rules = @($pr, $checks) }
        'rulesets/2' = @{ name = 'main: Schutz'; target = 'branch'; enforcement = 'active'; conditions = $include; rules = @(@{ type = 'deletion' }, @{ type = 'non_fast_forward' }) }
        'rulesets/3' = @{ name = 'tags: fest'; target = 'tag'; enforcement = 'active'; conditions = $tags; rules = @(@{ type = 'update' }, @{ type = 'deletion' }) }
        'rulesets/4' = @{ name = 'tags: anlegen'; target = 'tag'; enforcement = 'active'; conditions = $tags; rules = @(@{ type = 'creation' }) }
        'environments' = @{ total_count = 3; environments = @(
                @{ name = 'release'; protection_rules = @(@{ type = 'required_reviewers' }, @{ type = 'branch_policy' }); deployment_branch_policy = @{ custom_branch_policies = $true } }
                @{ name = 'sign'; protection_rules = @(@{ type = 'branch_policy' }); deployment_branch_policy = @{ custom_branch_policies = $true } }
                @{ name = 'pages'; protection_rules = @(); deployment_branch_policy = $null }) }
        'environments/release/deployment-branch-policies' = @{ total_count = 1; branch_policies = @(@{ name = 'main'; type = 'branch' }) }
        'environments/sign/deployment-branch-policies'    = @{ total_count = 1; branch_policies = @(@{ name = 'v*'; type = 'tag' }) }
    }
}

# Attrappe des Abrufs: Uri -> Antwort aus der Tabelle; fehlt der Pfad, 404.
function New-Rest($Table) {
    return {
        param($Uri)
        $path = ([string]$Uri -replace '^https://api\.github\.com/repos/[^/]+/[^/]+/', '') -replace '\?.*$', ''
        if (-not $Table.ContainsKey($path)) { return [pscustomobject]@{ StatusCode = 404; Content = '{}'; Headers = @{} } }
        $json = ConvertTo-Json -InputObject $Table[$path] -Depth 10 -Compress
        [pscustomobject]@{ StatusCode = 200; Content = $json; Headers = @{ 'X-RateLimit-Remaining' = @('50') } }
    }.GetNewClosure()
}

function Run($Table) { return (Invoke-SprintCloseCompare -MainRoot $sandbox -Slug 'o/r' -Rest (New-Rest $Table) -NoFetch) }

# Genau ein Fund, der die Stelle nennt.
function Assert-Finding([string]$Name, [scriptblock]$Change, [string]$Like) {
    $t = New-Answers
    & $Change $t
    $r = Run $t
    Check $Name ($r.Findings.Count -eq 1 -and $r.Findings[0] -like $Like -and (Get-SprintCloseExitCode $r.Findings.Count $r.Unreadable.Count) -eq 1) "(Funde: $($r.Findings -join ' | '); unlesbar: $($r.Unreadable -join ' | '))"
}

try {
    New-Item -ItemType Directory -Force $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Write-SandboxFile 'config/process.json' (($def | ConvertTo-Json -Depth 10) + "`n")
    Write-SandboxFile '.github/CODEOWNERS' "# erfunden`n*   @jemand`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'basis')
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', 'HEAD')

    Write-Host 'Passender Aufbau:'
    $r = Run (New-Answers)
    Check 'kein Fund, nichts unlesbar, Exit 0' ($r.Findings.Count -eq 0 -and $r.Unreadable.Count -eq 0 -and (Get-SprintCloseExitCode 0 0) -eq 0) "(Funde: $($r.Findings -join ' | '); unlesbar: $($r.Unreadable -join ' | '))"
    Check 'die nicht lesbaren Regeln stehen als Luecken da' (@($r.Gaps | Where-Object { $_ -like '*umgehen*' }).Count -eq 1 -and $r.Gaps.Count -ge 6)
    # Die Actions-Policy fuer rules.yml ist ohne Anmeldung nicht lesbar (403 auch fuer die App), steht darum als Luecke da.
    Check 'actions_policy_for_rules_is_gap' (@($r.Gaps | Where-Object { $_ -clike '*allow-pull-request-target-rules*.github/workflows/rules.yml*pull_request_target*von Hand zu prüfen*' }).Count -eq 1)

    Write-Host 'Je Abweichung ein Fund:'
    Assert-Finding 'Pflicht-Check fehlt' { param($t) $t['rulesets/1'].rules[1].parameters.required_status_checks = @($t['rulesets/1'].rules[1].parameters.required_status_checks | Select-Object -First 2) } "*Pflicht-Check 'regeln' fehlt*"
    Assert-Finding 'Pflicht-Check zu viel' { param($t) $t['rulesets/1'].rules[1].parameters.required_status_checks += @{ context = 'fremd' } } "*'fremd'*"
    Assert-Finding 'Pflicht-Check aus jeder Quelle' { param($t) $t['rulesets/1'].rules[1].parameters.required_status_checks[2].Remove('integration_id') } "*'regeln'*andere Quelle*"
    Assert-Finding 'Ausnahme in der Tag-Regel' { param($t) $t['rulesets/3'].conditions = @{ ref_name = @{ include = @('refs/tags/v*'); exclude = @('refs/tags/v1*') } } } "*'tags: fest' nimmt*v1*"
    Assert-Finding 'Anfrage ohne Code-Owner' { param($t) $t['rulesets/1'].rules[0].parameters.require_code_owner_review = $false } '*Code-Owner*'
    Assert-Finding 'Copilot-Aenderung ohne weitere Freigabe' { param($t) $t['rulesets/1'].rules[0].parameters.require_extra_approval_for_unattributed_changes = $false } '*ohne Person (Copilot)*'
    Assert-Finding 'Loeschschutz fehlt' { param($t) $t['rulesets/2'].rules = @(@{ type = 'non_fast_forward' }) } '*deletion*'
    Assert-Finding 'Versions-Tags verschiebbar' { param($t) $t['rulesets/3'].rules = @(@{ type = 'deletion' }) } '*update*'
    Assert-Finding 'Reviewer fehlt' { param($t) $t['environments'].environments[0].protection_rules = @(@{ type = 'branch_policy' }) } "*'release'*Freigabe*"
    Assert-Finding 'Reviewer, wo keiner stehen soll' { param($t) $t['environments'].environments[1].protection_rules += @{ type = 'required_reviewers' } } "*'sign'*Freigabe*"
    Assert-Finding 'zugelassener Zweig anders' { param($t) $t['environments/release/deployment-branch-policies'].branch_policies += @{ name = 'feat/*'; type = 'branch' } } "*'release'*feat/*"
    Assert-Finding 'Tag-Regel als Zweig-Regel' { param($t) $t['environments/sign/deployment-branch-policies'].branch_policies[0].type = 'branch' } "*'sign'*"
    Assert-Finding 'Umgebung fehlt' { param($t) $t['environments'].environments = @($t['environments'].environments | Where-Object { $_.name -ne 'sign' }) } "*'sign' fehlt*"

    $t = New-Answers; $t['rulesets/2'].enforcement = 'disabled'
    $r = Run $t
    Check 'abgeschaltete Regel zaehlt nicht' (@($r.Findings | Where-Object { $_ -like '*deletion*' }).Count -eq 1 -and @($r.Findings | Where-Object { $_ -like '*abgeschaltet*' -or $_ -like "*'main: Schutz'*nicht aktiv*" }).Count -eq 1) "(Funde: $($r.Findings -join ' | '))"

    Write-Host 'Nicht lesbar ist nie gruen:'
    $t = New-Answers; $t.Remove('rulesets/1')
    $r = Run $t
    Check 'Regel-Detail fehlt: unlesbar, Exit 2' ($r.Unreadable.Count -ge 1 -and (Get-SprintCloseExitCode $r.Findings.Count $r.Unreadable.Count) -eq 2) "(unlesbar: $($r.Unreadable -join ' | '))"
    Check 'und keine Folge-Funde aus der halben Liste' ($r.Findings.Count -eq 0) "(Funde: $($r.Findings -join ' | '))"
    $t = New-Answers; $t.Remove('environments/release/deployment-branch-policies')
    $r = Run $t
    Check 'Zweig-Regeln fehlen: unlesbar, kein Fund' ($r.Unreadable.Count -eq 1 -and $r.Findings.Count -eq 0) "(Funde: $($r.Findings -join ' | '))"

    Write-Host 'Geschuetzte Zone und CODEOWNERS gegen origin/main:'
    $other = [ordered]@{ github_gate = $def.github_gate; github_environments = $def.github_environments; protected_zone = @{ include = @(@{ path = '.claude/**' }, @{ path = 'neu.ps1' }); exclude = @() } }
    Write-SandboxFile 'config/process.json' (($other | ConvertTo-Json -Depth 10) + "`n")
    $r = Run (New-Answers)
    Check 'Zone am Rechner anders als bei GitHub: ein Fund' ($r.Findings.Count -eq 1 -and $r.Findings[0] -like '*Zone*') "(Funde: $($r.Findings -join ' | '))"
    Write-SandboxFile 'config/process.json' (($def | ConvertTo-Json -Depth 10) + "`n")
    Write-SandboxFile '.github/CODEOWNERS' "/docs/ @jemand`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'owners'); Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', 'HEAD')
    $r = Run (New-Answers)
    Check 'CODEOWNERS ohne Zeile fuer alles: ein Fund' ($r.Findings.Count -eq 1 -and $r.Findings[0] -like '*CODEOWNERS*') "(Funde: $($r.Findings -join ' | '))"

    Write-Host 'Funde ins Backlog nur auf Verlangen:'
    $backlog = Join-Path $box 'BACKLOG.md'
    [System.IO.File]::WriteAllText($backlog, "# erfunden`n", $u8)
    $null = Add-SprintCloseFindings @('Regel-Abgleich: erfundener Fund') $sandbox $backlog
    $null = Add-SprintCloseFindings @('Regel-Abgleich: erfundener Fund') $sandbox $backlog
    $lines = @(Read-BacklogEntries $backlog)
    Check 'eine Zeile, Quelle ohne Sprint, kein Doppel' ($lines.Count -eq 1 -and $lines[0].Source -eq 'sprint-end')

    Write-Host 'Ausgabe liegt als compare.txt im Sprint-Archiv:'
    $first = @(Format-SprintCloseCompare (Run (New-Answers)))
    $file = Save-SprintCloseArchiveText $sandbox 's99' 'compare.txt' $first
    $expected = Join-Path $sandbox '.local\sprint-archive\s99\compare.txt'
    Check 'erste Ausgabe: compare.txt mit genau diesen Zeilen' ($file -eq $expected -and [System.IO.File]::ReadAllText($expected) -ceq (($first -join "`n") + "`n") -and $first[0] -like 'Regel-Abgleich: *') "($file)"
    $t = New-Answers; $t['rulesets/2'].enforcement = 'disabled'
    $file = Save-SprintCloseArchiveText $sandbox 's99' 'compare.txt' @(Format-SprintCloseCompare (Run $t))
    Check 'andere Ausgabe: compare~2.txt, die erste bleibt' ($file -like '*compare~2.txt' -and [System.IO.File]::ReadAllText($expected) -ceq (($first -join "`n") + "`n")) "($file)"
    $file = Save-SprintCloseArchiveText $sandbox 's99' 'compare.txt' @(Format-SprintCloseCompare (Run $t))
    Check 'gleiche Ausgabe noch einmal: keine dritte Datei' ($file -like '*compare~2.txt' -and -not (Test-Path (Join-Path $sandbox '.local\sprint-archive\s99\compare~3.txt'))) "($file)"
    [System.IO.File]::SetLastWriteTime($file, [datetime]'2000-01-01')
    $null = Save-SprintCloseArchiveText $sandbox 's99' 'compare.txt' @(Format-SprintCloseCompare (Run $t))
    Check 'gleiche Ausgabe: die Datei traegt die Zeit dieses Laufs' ([Math]::Abs(([datetime]::Now - [System.IO.File]::GetLastWriteTime($file)).TotalMinutes) -lt 5)
    [System.IO.File]::SetLastWriteTime($file, [datetime]'2000-01-01')
    $lock = [System.IO.File]::Open($file, 'Open', 'Read', 'Read')
    try { $again = Save-SprintCloseArchiveText $sandbox 's99' 'compare.txt' @(Format-SprintCloseCompare (Run $t)) } finally { $lock.Dispose() }
    Check 'gleiche Ausgabe, Datei von anderem Programm offen: Zeit gesetzt, keine neue Datei' ($again -eq $file -and [Math]::Abs(([datetime]::Now - [System.IO.File]::GetLastWriteTime($file)).TotalMinutes) -lt 5) "($again)"

    Write-Host 'Abschluss: Funde vor der Ablage, beides fuer sich:'
    $fake = [pscustomobject]@{ Findings = @('erfundene Abweichung'); Unreadable = @(); Notes = @(); Gaps = @('erfunden') }
    [System.IO.File]::WriteAllText($backlog, "# erfunden`n", $u8)
    $c = Complete-SprintCloseCompare $fake $sandbox '' $true $backlog
    Check 'ohne Stand: Fund im Backlog, NICHT ABGELEGT, Exit 2' ($c.Code -eq 2 -and ($c.Lines -join "`n") -like '*NICHT ABGELEGT*' -and
        @(Read-BacklogEntries $backlog | Where-Object { $_.Line -like '*erfundene Abweichung*' }).Count -eq 1) "($($c.Lines -join ' | '))"
    $c = Complete-SprintCloseCompare $fake $sandbox 's98' $true $box
    Check 'Backlog nicht schreibbar: compare.txt liegt trotzdem, Exit 2' ($c.Code -eq 2 -and ($c.Lines -join "`n") -like '*NICHT INS BACKLOG*' -and
        (Test-Path (Join-Path $sandbox '.local\sprint-archive\s98\compare.txt'))) "($($c.Lines -join ' | '))"
    $c = Complete-SprintCloseCompare $fake $sandbox 's97' $false ''
    Check 'ohne -Record: kein Backlog, nichts abgelegt (Probe), Exit 1 fuer den Fund' ($c.Code -eq 1 -and ($c.Lines -join "`n") -like '*Probe: nicht abgelegt*' -and
        -not (Test-Path (Join-Path $sandbox '.local\sprint-archive\s97\compare.txt'))) "($($c.Lines -join ' | '))"
} finally {
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_end_compare_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_end_compare_test: gruen' -ForegroundColor Green }
exit ([Math]::Min($script:failed, 255))
