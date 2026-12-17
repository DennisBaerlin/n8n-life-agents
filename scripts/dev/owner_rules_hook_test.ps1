#Requires -Version 7.6
# owner_rules_hook_test.ps1 -- Hook .claude/hooks/enforce_owner_rules.ps1 wie in settings.json ueber guard_gate.sh und
# lib/guard_dispatch.ps1 (scripts/lib/hook_runner.ps1; die anderen Waechter sind stumme Attrappen, es entscheidet nur dieser):
# jede Charta-Sperre fuer Shell-Befehle sperrt ihren Fall und laesst die Gegenprobe durch. Die Regeln selbst prueft
# scripts/dev/rule_guards_test.ps1 ausfuehrlich; hier zaehlt der Weg vom Tool-Aufruf bis zum deny. Wegwerf-Repo, kein Netz (die Anfrage-Daten
# der Sperren R1 und R13 liefert eine Attrappe von github_runs.ps1 aus fake_pr.json).
# Usage:  .\scripts\dev\owner_rules_hook_test.ps1    Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\owner_vermerk.ps1')
. (Join-Path $PSScriptRoot '..\lib\merge_record.ps1')
$sandbox = Join-Path $env:TEMP ('owner_rules_hook_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$failed = 0

function Test-Case([string]$Name, [bool]$ExpectDeny, [string]$Command, [string]$Session = 'local_lead', [string]$Cwd = $sandbox, [string]$Contains = '') {
    $payload = @{ tool_name = 'PowerShell'; tool_input = @{ command = $Command }; cwd = $Cwd } | ConvertTo-Json -Compress -Depth 5
    $out = Invoke-HookProcess -Hook $script:hook -Payload $payload -Tool 'PowerShell' -Env @{ CLAUDE_CODE_HOST_SESSION_ID = $Session } -RemoveGitEnv
    $denied = $out -match '"permissionDecision":"deny"'
    $ok = ($denied -eq $ExpectDeny) -and (-not $Contains -or $out.Contains($Contains))
    if ($ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name (deny erwartet=$ExpectDeny, Ausgabe: $out)" -ForegroundColor Red; $script:failed++ }
}

try {
    Clear-GitEnvironment
    New-Item -ItemType Directory -Force $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    $hookDir = Join-Path $sandbox '.claude\hooks'
    Copy-HookSet $hookDir @('.claude\hooks\enforce_owner_rules.ps1')
    $script:hook = Join-Path $hookDir 'enforce_owner_rules.ps1'
    New-Item -ItemType Directory -Force (Join-Path $sandbox 'scripts\lib') | Out-Null
    foreach ($l in 'rule_guards.ps1', 'owner_vermerk.ps1', 'ui_text_review.ps1', 'session_role.ps1', 'merge_record.ps1') { Copy-Item (Join-Path $PSScriptRoot "..\lib\$l") (Join-Path $sandbox 'scripts\lib\') }
    # Attrappe statt github_runs.ps1: liest die eine Anfrage aus fake_pr.json neben sich; ohne Datei oder andere Nummer: nicht lesbar.
    Write-SandboxFile 'scripts\lib\github_runs.ps1' @'
function Get-PullRequestInfo([string]$Selector) {
    $f = Join-Path $PSScriptRoot 'fake_pr.json'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    $p = ConvertFrom-Json ([System.IO.File]::ReadAllText($f))
    if ("$($p.number)" -cne $Selector) { return $null }
    return @{ Base = [string]$p.base; HeadOid = [string]$p.head; Files = @($p.files) }
}
'@
    $fakePr = Join-Path $sandbox 'scripts\lib\fake_pr.json'
    Write-SandboxFile '.gitignore' ".claude/`n.local/`nscripts/`n"
    Write-SandboxFile 'readme.txt' "eins`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    Invoke-SandboxGit @('branch', '-M', 'main')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/ui')
    Write-SandboxFile 'packages/core/locales/de.json' "{`n  `"core.demo.x`": `"Hallo`"`n}`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'text')
    $uiHead = ([string](& git -C $sandbox rev-parse HEAD)).Trim()
    Invoke-SandboxGit @('checkout', '-q', 'main')
    # Anmeldung der Leitung wie scripts/lib/sprint_start.ps1 (Register-SprintLead) sie schreibt.
    New-Item -ItemType Directory -Force (Join-Path $sandbox '.claude\sprint') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\lead.json'), "{ `"id`": `"local_lead`", `"sprint`": `"s1`", `"since`": `"2026-01-01T00:00:00Z`" }`n")
    $leadPush = Join-Path $sandbox '.claude\worktrees\lead-push'
    New-Item -ItemType Directory -Force $leadPush | Out-Null

    Write-Host '(1) Gates nie umgehen'
    Test-Case 'commit --no-verify gesperrt' $true 'git commit --no-verify -m x' -Contains 'GATE-SPERRE'
    Test-Case 'commit normal frei' $false 'git commit -m x'
    Test-Case 'git status frei' $false 'git status'

    Write-Host '(2) Push'
    Test-Case 'Unter-Session pusht: gesperrt' $true 'git push origin feat/ui' 'local_child'
    Test-Case 'Leitung pusht aus fremdem Ordner: gesperrt' $true 'git push origin feat/ui' -Contains 'lead-push'
    Test-Case 'Leitung pusht aus lead-push: frei' $false 'git push origin feat/ui' -Cwd $leadPush
    Test-Case 'Leitung pusht main ohne Vermerk: gesperrt' $true 'git push origin main' -Cwd $leadPush

    Write-Host '(3) Abnahme vor Merge nach main'
    Test-Case 'Merge mit Nutzer-Text ohne Abnahme: gesperrt' $true 'git merge feat/ui' -Contains 'ABNAHME-SPERRE'
    $vp = Get-OwnerVermerkPath $sandbox 'abnahme' $uiHead
    New-Item -ItemType Directory -Force (Split-Path $vp) | Out-Null
    [System.IO.File]::WriteAllText($vp, "Art: abnahme`nRef: $uiHead`nWortlaut: ja, passt`n")
    Test-Case 'lokaler Merge mit Abnahme: frei (Gegenprobe; den Push sperrt R12b)' $false 'git merge feat/ui'

    Write-Host '(3b) Einspielen nach main nur ueber pr_merge.ps1 mit Beleg fuer genau den Kopf'
    [System.IO.File]::WriteAllText($fakePr, (@{ number = 7; base = 'main'; head = $uiHead; files = @('packages/core/locales/de.json') } | ConvertTo-Json))
    $pm = ".\scripts\dev\pr_merge.ps1 -Pr 7 -Head $uiHead"
    Test-Case 'pr_merge.ps1 mit Abnahme, ohne Beleg: gesperrt' $true $pm -Contains 'fehlt der Beleg'
    $other = 'c' * 40
    $rec = Get-MergeRecordPath $sandbox 's1' 'p1' $other
    New-Item -ItemType Directory -Force (Split-Path $rec) | Out-Null
    [System.IO.File]::WriteAllText($rec, (ConvertTo-MergeRecordText 's1' 'p1' 'feat/ui' $other '2026-01-01T10:00:00Z' 'main' ('b' * 40)))
    Test-Case 'pr_merge.ps1 mit Beleg fuer einen anderen Kopf: gesperrt' $true $pm -Contains 'EINSPIEL-SPERRE'
    $rec = Get-MergeRecordPath $sandbox 's1' 'p1' $uiHead
    [System.IO.File]::WriteAllText($rec, (ConvertTo-MergeRecordText 's1' 'p1' 'feat/ui' $uiHead '2026-01-01T10:00:00Z' 'main' ('b' * 40)))
    Test-Case 'pr_merge.ps1 mit Abnahme und Beleg: frei (Gegenprobe)' $false $pm
    Test-Case 'gh pr merge mit Beleg und --match-head-commit: gesperrt' $true "gh pr merge 7 --match-head-commit $uiHead" -Contains 'auch mit Beleg'
    Test-Case 'gh pr merge --auto mit Beleg: gesperrt' $true 'gh pr merge 7 --auto' -Contains '--auto'
    Test-Case 'gh pr merge --disable-auto: frei' $false 'gh pr merge 7 --disable-auto'
    Test-Case 'sprint_merge.ps1 aus einer Unter-Session: gesperrt' $true '.\scripts\dev\sprint_merge.ps1 -Sprint s1 -Package p1' 'local_child' -Contains 'Nur die angemeldete Sprint-Leitung'
    Test-Case 'sprint_merge.ps1 der Leitung: frei (bereitet nur vor)' $false '.\scripts\dev\sprint_merge.ps1 -Sprint s1 -Package p1'

    Write-Host '(4) Wort-Tor: Fehler fallen in die sichere Richtung (Tor trifft = Bibliothek laden)'
    # Hook-Kopie mit kaputtem Tor: ein werfendes Tor und eine leere Tabelle laden die Bibliothek; der Push bleibt gesperrt.
    $hookText = [System.IO.File]::ReadAllText($script:hook)
    $variants = [ordered]@{
        'Tor wirft'      = $hookText.Replace('function Test-RuleGuardGate([string]$Command) {', 'function Test-RuleGuardGate([string]$Command) { throw ''Tor kaputt''')
        'Tabelle leer'   = $hookText.Replace('function Get-RuleGuardWords {', 'function Get-RuleGuardWords { return [ordered]@{} }' + "`n" + 'function Get-RuleGuardWordsAlt {')
    }
    foreach ($v in $variants.Keys) {
        if ($variants[$v] -eq $hookText) { Write-Host "  [FAIL] $v`: Hook-Kopie nicht veraendert (Ankertext fehlt)" -ForegroundColor Red; $script:failed++; continue }
        [System.IO.File]::WriteAllText($script:hook, $variants[$v])
        Test-Case "$v`: Unter-Session pusht weiter gesperrt" $true 'git push origin feat/ui' 'local_child' -Contains 'PUSH-SPERRE'
    }
    [System.IO.File]::WriteAllText($script:hook, $hookText)
    # Befehl, den guard_gate.sh weitergibt ($ ist kein sicheres Zeichen), ohne Tor-Wort: Tor frei.
    $free = 'Get-ChildItem $x'
    Test-Case 'Tor frei: Befehl ohne Tor-Wort frei' $false $free 'local_child'

    Write-Host '(5) Fail-closed'
    Remove-Item (Join-Path $sandbox 'scripts\lib\rule_guards.ps1')
    Test-Case 'Bibliothek fehlt: gesperrt' $true 'git status'
    Test-Case 'Bibliothek fehlt, Tor frei: frei (das Tor entscheidet vor der Bibliothek)' $false $free 'local_child'
} finally { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }

if ($failed) { Write-Host "owner_rules_hook_test: $failed Fehler" -ForegroundColor Red } else { Write-Host 'owner_rules_hook_test: alle gruen' -ForegroundColor Green }
exit $failed
