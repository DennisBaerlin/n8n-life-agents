#Requires -Version 7.6
# sprint_abschluss_abgleich_test.ps1 -- prueft den Vergleich der Regeln am Rechner mit GitHub (scripts/lib/sprint_abschluss_abgleich.ps1)
# mit erfundenen Antworten: passender Aufbau ohne Fund, je Abweichung ein Fund, nicht Lesbares nie gruen. Ohne Netz, Wegwerf-Ordner.
# Usage: .\scripts\dev\sprint_abschluss_abgleich_test.ps1   Exit-Code = Anzahl roter Faelle.
# gate: manual (Verdrahtung mit G1; dann entfaellt diese Zeile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
. (Join-Path $PSScriptRoot '..\lib\sprint_abschluss_abgleich.ps1')
$script:failed = 0
$u8 = [System.Text.UTF8Encoding]::new($false)

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}

$box = Join-Path ([IO.Path]::GetTempPath()) ('abschluss_abgleich_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $box 'main'
$zone = @{ include = @(@{ path = '.claude/**' }); exclude = @() }
$def = [ordered]@{
    github_gate         = @('lint', 'gate-result', 'regeln')
    github_environments = @(@{ name = 'release'; refs = @('main'); reviewer = @('owner') }, @{ name = 'sign'; refs = @('v*'); reviewer = @() })
    protected_zone      = $zone
}

# Antworten, die zum Aufbau passen; ein Fall aendert eine Kopie davon.
function New-Antworten {
    $pr = @{ type = 'pull_request'; parameters = @{ required_approving_review_count = 1; require_code_owner_review = $true; require_last_push_approval = $true } }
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

function Run($Table) { return (Invoke-AbschlussAbgleich -MainRoot $sandbox -Slug 'o/r' -Rest (New-Rest $Table) -NoFetch) }

# Genau ein Fund, der die Stelle nennt.
function Check-Fund([string]$Name, [scriptblock]$Change, [string]$Like) {
    $t = New-Antworten
    & $Change $t
    $r = Run $t
    Check $Name ($r.Funde.Count -eq 1 -and $r.Funde[0] -like $Like -and (Get-AbschlussExit $r.Funde.Count $r.Unlesbar.Count) -eq 1) "(Funde: $($r.Funde -join ' | '); unlesbar: $($r.Unlesbar -join ' | '))"
}

try {
    New-Item -ItemType Directory -Force $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Write-SandboxFile 'config/process.json' (($def | ConvertTo-Json -Depth 10) + "`n")
    Write-SandboxFile '.github/CODEOWNERS' "# erfunden`n*   @jemand`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'basis')
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', 'HEAD')

    Write-Host 'Passender Aufbau:'
    $r = Run (New-Antworten)
    Check 'kein Fund, nichts unlesbar, Exit 0' ($r.Funde.Count -eq 0 -and $r.Unlesbar.Count -eq 0 -and (Get-AbschlussExit 0 0) -eq 0) "(Funde: $($r.Funde -join ' | '); unlesbar: $($r.Unlesbar -join ' | '))"
    Check 'die nicht lesbaren Regeln stehen als Luecken da' (@($r.Luecken | Where-Object { $_ -like '*umgehen*' }).Count -eq 1 -and $r.Luecken.Count -ge 6)

    Write-Host 'Je Abweichung ein Fund:'
    Check-Fund 'Pflicht-Check fehlt' { param($t) $t['rulesets/1'].rules[1].parameters.required_status_checks = @($t['rulesets/1'].rules[1].parameters.required_status_checks | Select-Object -First 2) } "*Pflicht-Check 'regeln' fehlt*"
    Check-Fund 'Pflicht-Check zu viel' { param($t) $t['rulesets/1'].rules[1].parameters.required_status_checks += @{ context = 'fremd' } } "*'fremd'*"
    Check-Fund 'Pflicht-Check aus jeder Quelle' { param($t) $t['rulesets/1'].rules[1].parameters.required_status_checks[2].Remove('integration_id') } "*'regeln'*andere Quelle*"
    Check-Fund 'Ausnahme in der Tag-Regel' { param($t) $t['rulesets/3'].conditions = @{ ref_name = @{ include = @('refs/tags/v*'); exclude = @('refs/tags/v1*') } } } "*'tags: fest' nimmt*v1*"
    Check-Fund 'Anfrage ohne Code-Owner' { param($t) $t['rulesets/1'].rules[0].parameters.require_code_owner_review = $false } '*Code-Owner*'
    Check-Fund 'Loeschschutz fehlt' { param($t) $t['rulesets/2'].rules = @(@{ type = 'non_fast_forward' }) } '*deletion*'
    Check-Fund 'Versions-Tags verschiebbar' { param($t) $t['rulesets/3'].rules = @(@{ type = 'deletion' }) } '*update*'
    Check-Fund 'Reviewer fehlt' { param($t) $t['environments'].environments[0].protection_rules = @(@{ type = 'branch_policy' }) } "*'release'*Freigabe*"
    Check-Fund 'Reviewer, wo keiner stehen soll' { param($t) $t['environments'].environments[1].protection_rules += @{ type = 'required_reviewers' } } "*'sign'*Freigabe*"
    Check-Fund 'zugelassener Zweig anders' { param($t) $t['environments/release/deployment-branch-policies'].branch_policies += @{ name = 'feat/*'; type = 'branch' } } "*'release'*feat/*"
    Check-Fund 'Tag-Regel als Zweig-Regel' { param($t) $t['environments/sign/deployment-branch-policies'].branch_policies[0].type = 'branch' } "*'sign'*"
    Check-Fund 'Umgebung fehlt' { param($t) $t['environments'].environments = @($t['environments'].environments | Where-Object { $_.name -ne 'sign' }) } "*'sign' fehlt*"

    $t = New-Antworten; $t['rulesets/2'].enforcement = 'disabled'
    $r = Run $t
    Check 'abgeschaltete Regel zaehlt nicht' (@($r.Funde | Where-Object { $_ -like '*deletion*' }).Count -eq 1 -and @($r.Funde | Where-Object { $_ -like '*abgeschaltet*' -or $_ -like "*'main: Schutz'*nicht aktiv*" }).Count -eq 1) "(Funde: $($r.Funde -join ' | '))"

    Write-Host 'Nicht lesbar ist nie gruen:'
    $t = New-Antworten; $t.Remove('rulesets/1')
    $r = Run $t
    Check 'Regel-Detail fehlt: unlesbar, Exit 2' ($r.Unlesbar.Count -ge 1 -and (Get-AbschlussExit $r.Funde.Count $r.Unlesbar.Count) -eq 2) "(unlesbar: $($r.Unlesbar -join ' | '))"
    Check 'und keine Folge-Funde aus der halben Liste' ($r.Funde.Count -eq 0) "(Funde: $($r.Funde -join ' | '))"
    $t = New-Antworten; $t.Remove('environments/release/deployment-branch-policies')
    $r = Run $t
    Check 'Zweig-Regeln fehlen: unlesbar, kein Fund' ($r.Unlesbar.Count -eq 1 -and $r.Funde.Count -eq 0) "(Funde: $($r.Funde -join ' | '))"

    Write-Host 'Geschuetzte Zone und CODEOWNERS gegen origin/main:'
    $other = [ordered]@{ github_gate = $def.github_gate; github_environments = $def.github_environments; protected_zone = @{ include = @(@{ path = '.claude/**' }, @{ path = 'neu.ps1' }); exclude = @() } }
    Write-SandboxFile 'config/process.json' (($other | ConvertTo-Json -Depth 10) + "`n")
    $r = Run (New-Antworten)
    Check 'Zone am Rechner anders als bei GitHub: ein Fund' ($r.Funde.Count -eq 1 -and $r.Funde[0] -like '*Zone*') "(Funde: $($r.Funde -join ' | '))"
    Write-SandboxFile 'config/process.json' (($def | ConvertTo-Json -Depth 10) + "`n")
    Write-SandboxFile '.github/CODEOWNERS' "/docs/ @jemand`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'owners'); Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', 'HEAD')
    $r = Run (New-Antworten)
    Check 'CODEOWNERS ohne Zeile fuer alles: ein Fund' ($r.Funde.Count -eq 1 -and $r.Funde[0] -like '*CODEOWNERS*') "(Funde: $($r.Funde -join ' | '))"

    Write-Host 'Funde ins Backlog nur auf Verlangen:'
    $backlog = Join-Path $box 'BACKLOG.md'
    [System.IO.File]::WriteAllText($backlog, "# erfunden`n", $u8)
    $null = Add-AbschlussFunde @('Regel-Abgleich: erfundener Fund') $sandbox $backlog
    $null = Add-AbschlussFunde @('Regel-Abgleich: erfundener Fund') $sandbox $backlog
    $lines = @(Read-BacklogEntries $backlog)
    Check 'eine Zeile, Quelle ohne Sprint, kein Doppel' ($lines.Count -eq 1 -and $lines[0].Source -eq 'sprint-abschluss')
} finally {
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_abschluss_abgleich_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_abschluss_abgleich_test: gruen' -ForegroundColor Green }
exit ([Math]::Min($script:failed, 255))
