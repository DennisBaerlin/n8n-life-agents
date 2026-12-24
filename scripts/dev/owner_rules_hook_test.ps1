#Requires -Version 7.6
# owner_rules_hook_test.ps1 -- Hook .claude/hooks/enforce_owner_rules.ps1 wie in settings.json ueber guard_gate.sh und
# lib/guard_dispatch.ps1 (scripts/lib/hook_runner.ps1; die anderen Waechter sind stumme Attrappen, es entscheidet nur dieser):
# jede Sperre fuer Shell-Befehle sperrt ihren Fall und laesst die Gegenprobe durch. Die Regeln selbst prueft
# scripts/dev/rule_guards_test.ps1 ausfuehrlich; hier zaehlt der Weg vom Tool-Aufruf bis zum deny. Wegwerf-Repo, kein Netz (die Anfrage-Daten
# der Sperre R13 liefert eine Attrappe von github_runs.ps1 aus fake_pr.json).
# Usage:  .\scripts\dev\owner_rules_hook_test.ps1    Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
$sandbox = Join-Path $env:TEMP ('owner_rules_hook_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$failed = 0

function Test-Case([string]$Name, [bool]$ExpectDeny, [string]$Command, [string]$Session = 'local_a', [string]$Cwd = $sandbox, [string]$Contains = '', [string]$Tool = 'PowerShell') {
    $payload = @{ tool_name = $Tool; tool_input = @{ command = $Command }; cwd = $Cwd } | ConvertTo-Json -Compress -Depth 5
    $out = Invoke-HookProcess -Hook $script:hook -Payload $payload -Tool $Tool -Env @{ CLAUDE_CODE_HOST_SESSION_ID = $Session } -RemoveGitEnv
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
    foreach ($l in 'rule_guards.ps1', 'owner_vermerk.ps1', 'owner_machine.ps1', 'ui_text_review.ps1') { Copy-Item (Join-Path $PSScriptRoot "..\lib\$l") (Join-Path $sandbox 'scripts\lib\') }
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
    Write-Host '(1) Gates nie umgehen'
    Test-Case 'commit --no-verify gesperrt' $true 'git commit --no-verify -m x' -Contains 'GATE-SPERRE'
    Test-Case 'commit normal frei' $false 'git commit -m x'
    Test-Case 'git status frei' $false 'git status'

    Write-Host '(2) Push'
    Test-Case 'Arbeits-Zweig: frei' $false 'git push origin feat/ui'
    Test-Case 'main ohne Vermerk: gesperrt' $true 'git push origin main' -Contains 'PUSH-SPERRE'

    Write-Host '(3) Merge nach main: keine Abnahme-Sperre mehr (Abnahme = Ja des Owners bei GitHub)'
    Test-Case 'lokaler Merge mit Nutzer-Text ohne Vermerk: frei (den Push sperrt R12b)' $false 'git merge feat/ui'

    Write-Host '(3b) Einspielen nach main nur ueber pr_merge.ps1'
    [System.IO.File]::WriteAllText($fakePr, (@{ number = 7; base = 'main'; head = $uiHead; files = @('packages/core/locales/de.json') } | ConvertTo-Json))
    $pm = ".\scripts\dev\pr_merge.ps1 -Pr 7 -Head $uiHead"
    Test-Case 'gh pr merge nach main mit Nutzer-Text: weiter gesperrt (R13)' $true 'gh pr merge 7' -Contains 'EINSPIEL-SPERRE'
    Test-Case 'pr_merge.ps1: frei (prueft Ja, Stand und Kopf selbst)' $false $pm
    Test-Case 'gh pr merge mit --match-head-commit: gesperrt' $true "gh pr merge 7 --match-head-commit $uiHead" -Contains 'EINSPIEL-SPERRE'
    Test-Case 'gh pr merge --auto: gesperrt' $true 'gh pr merge 7 --auto' -Contains '--auto'
    Test-Case 'gh pr merge --disable-auto: frei' $false 'gh pr merge 7 --disable-auto'

    Write-Host '(3c) Listen der Owner-Maschine: Eine fehlende sperrt, auch aus einem fremden Ordner'
    $local = Join-Path $sandbox '.local'; New-Item -ItemType Directory -Force $local | Out-Null
    $foreign = "$sandbox-fremd"; New-Item -ItemType Directory -Force $foreign | Out-Null
    foreach ($tool in 'PowerShell', 'Bash') {
        Test-Case "$tool, fremde Maschine ohne Listen: ssh frei" $false 'ssh root@pve.example.test' -Tool $tool
    }
    [System.IO.File]::WriteAllText((Join-Path $local 'privacy_denylist.txt'), "erfunden`n")
    foreach ($tool in 'PowerShell', 'Bash') {
        Test-Case "$tool, Adressliste fehlt: ssh gesperrt" $true 'ssh root@pve.example.test' -Tool $tool -Contains 'proxmox_hosts.txt fehlt oder ist leer'
        Test-Case "$tool, Zweig-Liste fehlt: Hochladen gesperrt" $true 'git push origin feat/ui' -Tool $tool -Contains 'protected-branches.txt fehlt oder ist leer'
    }
    Test-Case 'Adressliste fehlt, Befehl aus fremdem Ordner: gesperrt' $true 'ssh root@pve.example.test' -Cwd $foreign -Contains 'proxmox_hosts.txt fehlt oder ist leer'
    Test-Case 'Listen fehlen: git status frei' $false 'git status'
    [System.IO.File]::WriteAllText((Join-Path $local 'proxmox_hosts.txt'), "pve.example.test`n")
    [System.IO.File]::WriteAllText((Join-Path $local 'protected-branches.txt'), "feat/geheim | erfundener Grund`n")
    [System.IO.File]::WriteAllText((Join-Path $local 'proxmox_operator_session.txt'), "local_op`n")
    foreach ($tool in 'PowerShell', 'Bash') {
        Test-Case "$tool, Proxmox-Adresse: gesperrt" $true 'ssh root@pve.example.test' -Tool $tool -Contains 'Operator-Session'
        Test-Case "$tool, anderer Rechner: frei" $false 'ssh root@lifeagents.example.test' -Tool $tool
        Test-Case "$tool, geschuetzten Zweig hochladen: gesperrt" $true 'git push origin feat/geheim' -Tool $tool -Contains 'wird nie hochgeladen'
        Test-Case "$tool, geschuetzten Zweig loeschen: gesperrt" $true 'git branch -D feat/geheim' -Tool $tool -Contains 'wird nie geloescht'
        Test-Case "$tool, anderen Zweig hochladen: frei" $false 'git push origin feat/ui' -Tool $tool
        Test-Case "$tool, anderen Zweig loeschen: frei" $false 'git branch -D feat/alt' -Tool $tool
    }
    Test-Case 'Operator-Session darf auf den Server' $false 'ssh root@pve.example.test' -Session 'local_op'
    Test-Case 'Proxmox-Adresse aus fremdem Ordner: gesperrt' $true 'ssh root@pve.example.test' -Cwd $foreign -Contains 'Operator-Session'
    Test-Case 'geschuetzten Zweig aus fremdem Ordner loeschen: gesperrt' $true "git -C '$sandbox' branch -D feat/geheim" -Cwd $foreign -Contains 'wird nie geloescht'
    Test-Case 'Loeschen bei GitHub ueber gh: gesperrt' $true 'gh api -X DELETE repos/example/repo/git/refs/heads/feat/geheim' -Contains 'wird nie geloescht'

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
        Test-Case "$v`: Push nach main weiter gesperrt" $true 'git push origin main' -Contains 'PUSH-SPERRE'
    }
    [System.IO.File]::WriteAllText($script:hook, $hookText)
    # Befehl, den guard_gate.sh weitergibt ($ ist kein sicheres Zeichen), ohne Tor-Wort: Tor frei.
    $free = 'Get-ChildItem $x'
    Test-Case 'Tor frei: Befehl ohne Tor-Wort frei' $false $free

    Write-Host '(5) Fail-closed'
    Remove-Item (Join-Path $sandbox 'scripts\lib\rule_guards.ps1')
    Test-Case 'Bibliothek fehlt: gesperrt' $true 'git status'
    Test-Case 'Bibliothek fehlt, Tor frei: frei (das Tor entscheidet vor der Bibliothek)' $false $free
} finally { Remove-Item -Recurse -Force $sandbox, "$sandbox-fremd" -ErrorAction SilentlyContinue }

if ($failed) { Write-Host "owner_rules_hook_test: $failed Fehler" -ForegroundColor Red } else { Write-Host 'owner_rules_hook_test: alle gruen' -ForegroundColor Green }
exit $failed
