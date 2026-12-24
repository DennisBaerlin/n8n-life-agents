#Requires -Version 7.6
# rule_guards_test.ps1 -- Sperren aus scripts/lib/rule_guards.ps1 und Vermerke aus scripts/lib/owner_vermerk.ps1: jede Regel
# sperrt ihren Fall und laesst die Gegenprobe durch. Pruef-Funktionen mit Attrappen-Abfragen, Invoke-RuleGuards und
# scripts/dev/owner_vermerk.ps1 gegen ein Wegwerf-Repo; Anfrage-Daten (R13) kommen aus einer Attrappe der App. Kein Docker, kein Netz.
# Usage: .\scripts\dev\rule_guards_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\rule_guards.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')

# Wort-Tor des Hooks (.claude/hooks/enforce_owner_rules.ps1): Tabelle und Tor kommen per AST aus dem Hook, keine Kopie.
$gateHook = Join-Path $PSScriptRoot '..\..\.claude\hooks\enforce_owner_rules.ps1'
$gateAst = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $gateHook).Path, [ref]$null, [ref]$null)
foreach ($fn in 'Get-RuleGuardWords', 'Test-RuleGuardWord', 'Test-RuleGuardGate') {
    $def = $gateAst.Find({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq $fn }, $true)
    if (-not $def) { throw "enforce_owner_rules.ps1: Funktion $fn fehlt (Wort-Tor)" }
    . ([scriptblock]::Create($def.Extent.Text))
}
# Waechter (a): jede Regel, die Invoke-RuleGuards ruft, bekommt eine gleichnamige Huelle, die jedes Sperr-Urteil mit Befehl merkt.
# So zaehlen auch die Faelle ueber Huellen wie Main/Role, vorab berechnetes $r und Invoke-RuleGuards selbst.
$rgAst = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path (Join-Path $PSScriptRoot '..\lib\rule_guards.ps1')).Path, [ref]$null, [ref]$null)
$irgAst = $rgAst.Find({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Invoke-RuleGuards' }, $true)
$irgCalls = @($irgAst.Body.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true))
$script:ruleNames = @($irgCalls | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -like 'Test-*Rule' } | Select-Object -Unique)
$script:ruleOrig = @{}; $script:ruleVerdicts = [System.Collections.Generic.List[object]]::new()
foreach ($rn in $script:ruleNames) {
    $script:ruleOrig[$rn] = (Get-Item "function:$rn").ScriptBlock
    Set-Item "function:script:$rn" ([scriptblock]::Create(
        "`$r = & `$script:ruleOrig['$rn'] @args; if (`$r) { `$script:ruleVerdicts.Add([pscustomobject]@{ Rule = '$rn'; Command = [string]`$args[0] }) }; `$r"))
}

$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok) {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name" -ForegroundColor Red }
}
function Blocks([string]$Name, $Reason, [string]$Contains) { Assert $Name ([bool]$Reason -and ([string]$Reason).Contains($Contains)) }
function Passes([string]$Name, $Reason) { Assert $Name (-not $Reason) }

Write-Host '(1) Oberflaechen-Pfade'
Assert 'Textkatalog' (Test-UiSurfacePath 'packages/finance/locales/de.json')
Assert 'Bild-Karte' (Test-UiSurfacePath 'packages/core/build/cards/konten.mjs')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
Assert 'Karten-Beispieldaten nicht' (-not (Test-UiSurfacePath 'packages/core/build/cards/examples/konten.json'))
Assert 'Mini-App' (Test-UiSurfacePath 'packages/core/build/app/index.html')
Assert 'App-Funktion' (Test-UiSurfacePath 'packages/finance/db/migrations/R__fn_app_screen_depot.sql')
Assert 'Wizard-Oberflaeche' (Test-UiSurfacePath 'provisioning/wizard/ui/index.html')
Assert 'Desktop-Oberflaeche' (Test-UiSurfacePath 'provisioning/desktop/ui/main.js')
Assert 'Doku-Site' (Test-UiSurfacePath 'docs/site/content/_index.md')
Assert 'Skript nicht' (-not (Test-UiSurfacePath 'scripts/size_lint.ps1'))
Assert 'andere Funktion nicht' (-not (Test-UiSurfacePath 'packages/finance/db/migrations/R__fn_create_account.sql'))

Write-Host '(2) Gates nie umgehen'
Blocks 'commit --no-verify' (Test-NoVerifyRule 'git commit --no-verify -m "x"') 'GATE-SPERRE'
Blocks 'commit -n' (Test-NoVerifyRule 'git commit -n -m x') 'GATE-SPERRE'
Blocks 'commit -an (Buendel)' (Test-NoVerifyRule 'git add . && git commit -an -m x') 'GATE-SPERRE'
Blocks 'push --no-verify' (Test-NoVerifyRule 'git push --no-verify origin feat/x') 'GATE-SPERRE'
Blocks 'git -C pfad commit --no-verify' (Test-NoVerifyRule 'git -C C:\x commit --no-verify') 'GATE-SPERRE'
Blocks 'core.hooksPath abschalten' (Test-NoVerifyRule 'git -c core.hooksPath=/dev/null commit -m x') 'GATE-SPERRE'
Blocks 'rebase --no-verify' (Test-NoVerifyRule 'git rebase --no-verify main') 'GATE-SPERRE'
Blocks 'SKIP= vor commit' (Test-NoVerifyRule 'SKIP=ratchet-guard git commit -m x') 'SKIP'
Blocks '$env:SKIP vor push' (Test-NoVerifyRule '$env:SKIP=''ratchet-guard''; git push origin feat/x') 'SKIP'
Blocks 'verschachtelte Shell' (Test-NoVerifyRule 'pwsh -NoProfile -c "git commit --no-verify -m x"') 'GATE-SPERRE'
Blocks 'merge --no-verify' (Test-NoVerifyRule 'git merge --no-ff -m x feat/x --no-verify') 'GATE-SPERRE'
Blocks 'pull --no-verify' (Test-NoVerifyRule 'git pull --no-verify origin main') 'GATE-SPERRE'
Blocks 'SKIP= vor merge' (Test-NoVerifyRule 'SKIP=ratchet-guard git merge feat/x') 'SKIP'
Blocks '$env:SKIP vor merge' (Test-NoVerifyRule '$env:SKIP=''ratchet-guard''; git merge feat/x') 'SKIP'
Blocks 'SKIP= vor pull' (Test-NoVerifyRule 'SKIP=ratchet-guard git pull') 'SKIP'
Blocks '$env:SKIP vor pull' (Test-NoVerifyRule '$env:SKIP = ''x''; git pull origin main') 'SKIP'
Passes 'pull ohne Schalter' (Test-NoVerifyRule 'git pull origin main')
Passes 'pull -n heisst --no-stat' (Test-NoVerifyRule 'git pull -n origin main')
Passes 'merge ohne Schalter' (Test-NoVerifyRule 'git merge --no-ff feat/x')
Blocks 'PREK_SKIP= vor commit' (Test-NoVerifyRule 'PREK_SKIP=ratchet-guard git commit -m x') 'SKIP'
Blocks 'PREK_SKIP= vor push' (Test-NoVerifyRule 'cd x && PREK_SKIP=a git push origin feat/x') 'SKIP'
Blocks '$env:PREK_SKIP vor merge' (Test-NoVerifyRule '$env:PREK_SKIP = ''a''; git merge feat/x') 'SKIP'
Passes 'PREK_SKIP ohne git-Aufruf mit Haken' (Test-NoVerifyRule 'PREK_SKIP=a git status')
Passes 'SKIP ohne git commit/push' (Test-NoVerifyRule 'SKIP=x git status')
Passes 'normaler Commit' (Test-NoVerifyRule 'git commit -F msg.txt')
Passes 'Nachricht mit -n als Wert' (Test-NoVerifyRule 'git commit -m -nightly')
Passes 'Nachricht in Anfuehrungszeichen' (Test-NoVerifyRule 'git commit -m "kein --no-verify mehr"')
Passes 'push -n ist Probelauf' (Test-NoVerifyRule 'git push -n origin feat/x')
Passes 'Text ohne git' (Test-NoVerifyRule 'Write-Host "--no-verify ist gesperrt"')
Blocks 'commit mit abgekuerztem Schalter' (Test-NoVerifyRule 'git commit --no-verif -m x') 'GATE-SPERRE'
Blocks 'push mit kuerzester Abkuerzung' (Test-NoVerifyRule 'git push --no-veri origin feat/x') 'GATE-SPERRE'
Blocks 'hooksPath klein geschrieben' (Test-NoVerifyRule 'git -c core.hookspath=/dev/null commit -m x') 'GATE-SPERRE'
Blocks 'hooksPath ueber --config-env' (Test-NoVerifyRule 'git --config-env=core.hooksPath=NOHOOKS commit -m x') 'GATE-SPERRE'
Blocks 'hooksPath ueber GIT_CONFIG_KEY' (Test-NoVerifyRule 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x') 'GATE-SPERRE'
Blocks 'hooksPath ueber $env:GIT_CONFIG_PARAMETERS' (Test-NoVerifyRule '$env:GIT_CONFIG_PARAMETERS = "''core.hooksPath=x''"; git commit -m x') 'GATE-SPERRE'
Blocks 'hooksPath dauerhaft setzen' (Test-NoVerifyRule 'git config core.hooksPath /dev/null') 'GATE-SPERRE'   # git-env: ok (Befehlstext fuer die Regel, kein Aufruf)
Blocks 'hooksPath dauerhaft setzen, --local' (Test-NoVerifyRule 'git config --local core.hookspath x') 'GATE-SPERRE'   # git-env: ok (Befehlstext)
Blocks 'hooksPath dauerhaft setzen, -f datei' (Test-NoVerifyRule 'git config -f .git/config core.hooksPath /dev/null') 'GATE-SPERRE'   # git-env: ok (Befehlstext)
Passes 'hooksPath lesen, -f datei' (Test-NoVerifyRule 'git config -f .git/config core.hooksPath')   # git-env: ok (Befehlstext)
Passes 'hooksPath lesen' (Test-NoVerifyRule 'git config --get core.hooksPath')   # git-env: ok (Befehlstext)
Passes 'hooksPath zuruecksetzen' (Test-NoVerifyRule 'git config --unset core.hooksPath')   # git-env: ok (Befehlstext)
Passes 'commit --no-verbose ist ein anderer Schalter' (Test-NoVerifyRule 'git commit --no-verbose -F msg.txt')
Passes 'commit --no-edit' (Test-NoVerifyRule 'git commit --amend --no-edit')

Write-Host '(4) Push auf main/Tag nur mit Owner-Vermerk'
$hashOf = @{ 'HEAD' = 'a' * 40; 'main' = 'b' * 40; 'refs/tags/v1.0.0' = 'c' * 40; 'feat/x' = 'd' * 40 }
$resolve = { param($rev) $hashOf[$rev] }.GetNewClosure()
$isTag = { param($n) $n -eq 'v1.0.0' }
$onFeat = { 'feat/x' }; $onMain = { 'main' }
$approved = @{}
$has = { param($art, $ref) $approved.ContainsKey("$art|$ref") }.GetNewClosure()
Blocks 'push origin main' (Test-ProtectedPushRule 'git push origin main' $resolve $isTag $onFeat $has) 'PUSH-SPERRE'
Blocks 'push HEAD:main' (Test-ProtectedPushRule 'git push origin HEAD:main' $resolve $isTag $onFeat $has) 'owner_vermerk.ps1 -Art push'
Blocks 'push ohne Refspec auf main' (Test-ProtectedPushRule 'git push' $resolve $isTag $onMain $has) 'PUSH-SPERRE'
Blocks 'Tag pushen' (Test-ProtectedPushRule 'git push origin v1.0.0' $resolve $isTag $onFeat $has) 'PUSH-SPERRE'
Blocks '--tags' (Test-ProtectedPushRule 'git push --tags' $resolve $isTag $onFeat $has) 'einzeln'
Blocks 'main loeschen' (Test-ProtectedPushRule 'git push origin :main' $resolve $isTag $onFeat $has) 'Loeschen'
Passes 'Arbeits-Branch frei' (Test-ProtectedPushRule 'git push origin feat/x' $resolve $isTag $onFeat $has)
Passes 'Push-Text in Commit-Nachricht ist kein Push' (Test-ProtectedPushRule 'git commit -m "docs: x; git push origin main"' $resolve $isTag $onFeat $has)
$approved["push|$('b' * 40)"] = $true
Passes 'main mit Vermerk' (Test-ProtectedPushRule 'git push origin main' $resolve $isTag $onFeat $has)
Blocks 'Vermerk fuer anderen Stand zaehlt nicht' (Test-ProtectedPushRule 'git push origin HEAD:main' $resolve $isTag $onFeat $has) 'PUSH-SPERRE'

Write-Host '(5) Merge eines Stands mit Nutzer-Oberflaeche: kein Abnahme-Vermerk (Abnahme = Ja des Owners bei GitHub)'
Assert 'die Abnahme-Sperre (R1) gibt es nicht mehr' (-not (Get-Command Test-MergeAbnahmeRule -ErrorAction SilentlyContinue))
$prs = @{ '12' = @{ Base = 'main'; HeadOid = '2' * 40; Files = @('docs/site/content/x.md') }; '13' = @{ Base = 'feat/x'; HeadOid = '3' * 40; Files = @('docs/site/content/x.md') } }  # lint-ignore: erfundene Pfade
$pr = { param($s) $prs[$s] }.GetNewClosure()
$prs['24'] = @{ Base = 'main'; HeadOid = '4' * 40; Files = @('docs/site/content/x.md') }  # lint-ignore: erfundener Pfad
$prs['25'] = @{ Base = 'main'; HeadOid = '5' * 40; Files = @('scripts/y.ps1') }  # lint-ignore: erfundener Pfad

Write-Host '(5b) Einspielen nach main nur ueber pr_merge.ps1, das Ja, Stand und Kopf selbst prueft (R13)'
function Main([string]$Cmd) { Test-MainMergeRule $Cmd $pr }
Passes 'pr_merge.ps1 ist frei (prueft selbst)' (Main ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $('4' * 40)")
Blocks 'gh pr merge nach main: gesperrt' (Main 'gh pr merge 12 --squash') 'EINSPIEL-SPERRE'
$r = Main "gh pr merge 12 --match-head-commit $('2' * 40)"
Blocks 'gh pr merge --match-head-commit: gesperrt' $r 'EINSPIEL-SPERRE'
Blocks 'Meldung nennt den einzigen Weg' $r 'pr_merge.ps1 -Pr <n> -Head <sha40>'
Blocks 'gh pr merge --auto: gesperrt' (Main 'gh pr merge 12 --auto --merge') '--auto nach main ist gesperrt'
Blocks 'gh pr merge, Anfrage nicht lesbar' (Main 'gh pr merge 99') 'EINSPIEL-SPERRE'
Blocks 'gh pr merge --auto, Anfrage nicht lesbar' (Main 'gh pr merge 99 --auto') '--auto'
Passes 'gh pr merge --disable-auto schaltet nur ab' (Main 'gh pr merge 12 --disable-auto')
Passes 'gh pr merge in einen Arbeits-Branch' (Main 'gh pr merge 13')
Passes 'lokales git merge in main: Sache von R12b' (Main 'git merge feat/db')
Passes 'normaler Befehl' (Main 'git commit -F msg.txt')
foreach ($gone in 'Test-SubSessionPushRule', 'Test-PushLocationRule', 'Test-SprintMergeRoleRule', 'Get-SessionRole') {
    Assert "Rollen-Sperre $gone gibt es nicht mehr" (-not (Get-Command $gone -ErrorAction SilentlyContinue))
}

Write-Host '(6) Proxmox nur ueber die Operator-Session'
$hosts = @('# Kommentar', 'pve.example.test', '192.0.2.10')
Blocks 'ssh aus fremder Session' (Test-ProxmoxRule 'ssh root@pve.example.test pct list' $hosts 'local_b' 'local_op') 'PROXMOX-SPERRE'
Blocks 'scp auf IP' (Test-ProxmoxRule 'scp a.txt root@192.0.2.10:/tmp/' $hosts 'local_b' 'local_op') 'PROXMOX-SPERRE'
Blocks 'ohne Operator-Datei gesperrt' (Test-ProxmoxRule 'ssh 192.0.2.10' $hosts 'local_b' $null) 'fehlt'
Passes 'Operator-Session darf' (Test-ProxmoxRule 'ssh root@pve.example.test' $hosts 'local_op' 'local_op')
Passes 'anderer Rechner' (Test-ProxmoxRule 'ssh root@lifeagents.example.test' $hosts 'local_b' 'local_op')
Passes 'Adresse als Teilwort nicht' (Test-ProxmoxRule 'ssh root@192.0.2.100' $hosts 'local_b' 'local_op')
$noHosts = 'proxmox_hosts.txt fehlt oder ist leer'
Blocks 'ohne Adressliste gesperrt' (Test-ProxmoxRule 'ssh root@pve.example.test' @() 'local_b' 'local_op') $noHosts
Blocks 'ohne Adressliste auch die Operator-Session gesperrt' (Test-ProxmoxRule 'ssh root@pve.example.test' $null 'local_op' 'local_op') $noHosts
foreach ($t in 'scp a.txt x:/tmp/', 'sftp x', 'rsync -a a/ x:/b', 'plink x ls', 'pscp a x:/b', 'C:\Windows\System32\OpenSSH\ssh.exe x') {
    Blocks "ohne Adressliste gesperrt: $t" (Test-ProxmoxRule $t @() 'local_b' 'local_op') $noHosts
}
Passes 'ohne Adressliste: Befehl ohne ssh-Programm frei' (Test-ProxmoxRule 'git status' @() 'local_b' 'local_op')
Passes 'ohne Adressliste: live_read.ps1 frei' (Test-ProxmoxRule '.\scripts\live_read.ps1 -Sql "select 1"' @() 'local_b' 'local_op')
Passes 'ohne Adressliste: live_update.ps1 frei' (Test-ProxmoxRule '.\scripts\live_update.ps1 -Tag v0.0.1' @() 'local_b' 'local_op')
Passes 'ohne Adressliste: ssh-keygen ist kein ssh' (Test-ProxmoxRule 'ssh-keygen -l -f k.pub' @() 'local_b' 'local_op')
$sshForms = [ordered]@{
    'HostName als Option'       = 'ssh -o HostName=192.0.2.10 kurz'
    'HostName in Anfuehrung'    = 'ssh -o "HostName 192.0.2.10" kurz'
    'ssh-Adresse mit Schema'    = 'ssh ssh://192.0.2.10:22'
    'Sprung-Rechner in Liste'   = 'ssh -J a.example.test,192.0.2.10 b.example.test'
    'Tunnel zur Weboberflaeche' = 'ssh -L 8006:192.0.2.10:8006 b.example.test'
    'grosse Buchstaben'         = 'ssh root@PVE.example.test'
    'Ersetzung $( )'            = 'out=$(ssh root@192.0.2.10 uptime)'
    'Ersetzung in Anfuehrung'   = 'out="$(ssh root@192.0.2.10 uptime)"'
    'Anfuehrung in Anfuehrung'  = 'out="$(ssh root@192.0.2.10 "pct list")"'
    'Klammer'                   ='(ssh root@192.0.2.10 uptime)'
    'Block in PowerShell'       = '1..2 | ForEach-Object {ssh root@192.0.2.10 uptime}'
    'bash -lc'                  = 'bash -lc "ssh root@192.0.2.10 uptime"'
    '&& ohne Leerzeichen'       = 'cd x&&ssh root@192.0.2.10'
    'Adresse in Variable'       = '$h = ''192.0.2.10''; ssh root@$h uptime'
    'Fortsetzung bash'          = "ssh -o BatchMode=yes \`n  root@192.0.2.10 uptime"
    'Fortsetzung PowerShell'    = "ssh -o BatchMode=yes ```n  root@192.0.2.10 uptime"
}
foreach ($k in $sshForms.Keys) { Blocks "Schreibweise: $k" (Test-ProxmoxRule $sshForms[$k] $hosts 'local_b' 'local_op') 'PROXMOX-SPERRE' }
Passes 'anderer Rechner im Tunnel' (Test-ProxmoxRule 'ssh -L 8006:192.0.2.100:8006 b.example.test' $hosts 'local_b' 'local_op')
Passes 'Commit-Text aus einem Heredoc ist kein Befehl' (Test-ProxmoxRule "git commit -m `"`$(cat <<'EOF'`nfix ssh guard`nEOF`n)`"" @() 'local_b' 'local_op')
Passes 'Adresse ohne ssh-Programm' (Test-ProxmoxRule 'ping 192.0.2.10' $hosts 'local_b' 'local_op')

Write-Host '(7) Wegwerf-Repo: Vermerk-Skript und echte Abfragen'
Clear-GitEnvironment
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("rule_guards_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    Write-SandboxFile 'README.md' "x`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'base')
    Invoke-SandboxGit @('branch', '-M', 'main')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/ui')
    Write-SandboxFile 'packages/demo/locales/de.json' "{}`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'text')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    $tip = (& git -C $sandbox rev-parse HEAD).Trim()
    Invoke-SandboxGit @('checkout', '-q', 'main')
    $writer = Join-Path $PSScriptRoot 'owner_vermerk.ps1'

    Passes 'echter Merge eines Stands mit Nutzer-Oberflaeche in main: frei (den Push sperrt R12b)' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox)
    Passes 'echter cherry-pick eines Stands mit Nutzer-Oberflaeche in main: frei' (Invoke-RuleGuards 'git cherry-pick feat/ui' $sandbox 'local_a' $sandbox)
    & pwsh -NoProfile -File $writer -Art push -Ref feat/ui -MainRoot $sandbox -Wortlaut '  ' | Out-Null
    Assert 'Vermerk ohne Wortlaut abgelehnt' ($LASTEXITCODE -eq 1)
    Assert 'kein Vermerk geschrieben' (-not (Test-OwnerVermerk $sandbox 'push' $tip))
    & pwsh -NoProfile -File $writer -Art push -Ref feat/x-gibts-nicht -MainRoot $sandbox -Wortlaut 'ja' | Out-Null
    Assert 'unbekannter Branch abgelehnt' ($LASTEXITCODE -eq 1)
    & pwsh -NoProfile -File $writer -Art push -Ref feat/ui -MainRoot $sandbox -Wortlaut 'ja, so pushen' -Datum '2026-12-01 10:00' | Out-Null
    Assert 'Vermerk geschrieben' ($LASTEXITCODE -eq 0 -and (Test-OwnerVermerk $sandbox 'push' $tip))
    # Fremde -Session nur im Testbetrieb: ohne -MainRoot und gegen das echte Repo Exit 2 (nur -List, liest), im Wegwerf-Repo frei.
    $foreignSession = if ("$env:CLAUDE_CODE_HOST_SESSION_ID" -ceq 'local_fremd') { 'local_fremd2' } else { 'local_fremd' }
    $o = & pwsh -NoProfile -File $writer -List -Session $foreignSession 2>&1 | Out-String
    Assert 'Vermerk mit fremder -Session ohne -MainRoot: Exit 2' ($LASTEXITCODE -eq 2 -and $o -match '-Session abgelehnt: Die eigene Kennung kommt aus der Umgebung')
    & pwsh -NoProfile -File $writer -List -Session $foreignSession -MainRoot (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path *> $null
    Assert 'Vermerk mit fremder -Session gegen das echte Repo: Exit 2' ($LASTEXITCODE -eq 2)
    & pwsh -NoProfile -File $writer -Art push -Ref feat/ui -MainRoot $sandbox -Wortlaut 'ja, so pushen' -Session $foreignSession -Datum '2026-12-01 10:00' | Out-Null
    Assert 'Vermerk mit fremder -Session im Wegwerf-Repo: frei' ($LASTEXITCODE -eq 0)
    foreach ($gone in 'merge-ungeprueft', 'abnahme', 'decke') {
        & pwsh -NoProfile -File $writer -Art $gone -Ref feat/ui -MainRoot $sandbox -Wortlaut 'ja' *> $null
        Assert "Vermerk-Art $gone gibt es nicht mehr" ($LASTEXITCODE -ne 0 -and -not (Test-OwnerVermerk $sandbox $gone $tip))
    }
    Blocks 'echter Push main' (Invoke-RuleGuards 'git push origin main' $sandbox 'local_a' $sandbox) 'PUSH-SPERRE'

    # Jede Session laedt ihren eigenen Zweig hoch, auch neben einer alten Anmeldung aus der Sprint-Zeit.
    New-Item -ItemType Directory -Force -Path (Join-Path $sandbox '.claude\sprint') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\lead.json'), "{ `"id`": `"local_a`" }`n")
    Passes 'Arbeits-Zweig: jede Session, trotz alter Anmeldung' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_b' $sandbox)
    Passes 'Arbeits-Zweig: ohne Session-Kennung' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox $null $sandbox)
} finally {
    if (Test-Path $sandbox) { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }
}

Write-Host '(7b) Listen der Owner-Maschine und geschuetzte Zweige (R14, R15) gegen ein Wegwerf-Repo'
Clear-GitEnvironment
$sb5 = Join-Path ([System.IO.Path]::GetTempPath()) ('rule_guards_zweig_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$wtG = "$sb5-wt"
function Set-List([string]$Name, $Text) {
    $f = Join-Path $sb5 ".local\$Name"
    if ($null -eq $Text) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } else { [System.IO.File]::WriteAllText($f, $Text) }
}
function Guard([string]$Cmd, [string]$Dir = $sb5) { Invoke-RuleGuards $Cmd $Dir 'local_b' $sb5 }
function New-Commit([string]$File) { Write-SandboxFile $File "$File`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', $File) }
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $sb5 '.local') | Out-Null
    $sandbox = $sb5
    Initialize-GitSandbox $sb5
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    Write-SandboxFile '.gitignore' ".local/`n"
    New-Commit 'basis.txt'
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', 'HEAD')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/geheim'); New-Commit 'geheim.txt'
    $gHash = ([string](& git -C $sb5 rev-parse HEAD)).Trim()
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/abgeleitet'); New-Commit 'abgeleitet.txt'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/geheim-2', 'main'); New-Commit 'zwei.txt'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/arbeit', 'main'); New-Commit 'arbeit.txt'
    Invoke-SandboxGit @('worktree', 'add', '-q', $wtG, 'feat/geheim')
    $wtBash = if ($IsWindows) { '/' + $wtG.Substring(0, 1).ToLowerInvariant() + $wtG.Substring(2).Replace('\', '/') } else { $wtG }

    # Ohne Listen auf einer fremden Maschine: nichts aendert sich.
    Passes 'fremde Maschine ohne Listen: ssh frei' (Guard 'ssh root@pve.example.test')
    Passes 'fremde Maschine ohne Listen: Hochladen frei' (Guard 'git push origin feat/arbeit')
    Passes 'fremde Maschine ohne Listen: Loeschen frei' (Guard 'git branch -D feat/arbeit')

    [System.IO.File]::WriteAllText((Join-Path $sb5 '.local\privacy_denylist.txt'), "erfunden`n")   # Merkmal der Owner-Maschine
    $noList = 'protected-branches.txt fehlt oder ist leer'
    $empty = [ordered]@{ 'fehlt' = $null; '0 Byte' = ''; 'nur Leerraum' = " `n`n"; 'nur BOM' = [string][char]0xFEFF; 'nur Kopfzeile' = "# Format: <name> | <grund>`n"; 'Zeile ohne Namen' = "| Grund`n" }
    foreach ($k in $empty.Keys) {
        Set-List 'proxmox_hosts.txt' $empty[$k]; Set-List 'protected-branches.txt' $empty[$k]
        Blocks "Adressliste ($k): ssh gesperrt" (Guard 'ssh root@pve.example.test') $noHosts
        Blocks "Zweig-Liste ($k): Hochladen gesperrt" (Guard 'git push origin feat/arbeit') $noList
        Blocks "Zweig-Liste ($k): Loeschen gesperrt" (Guard 'git branch -D feat/arbeit') $noList
    }
    Blocks 'Zweig-Liste fehlt: Loeschen bei GitHub gesperrt' (Guard 'git push origin --delete feat/arbeit') $noList
    Passes 'Zweig-Liste fehlt: Lesen frei' (Guard 'git branch --list')
    Passes 'Zweig-Liste fehlt: Commit frei' (Guard 'git commit -m x')
    Set-List 'proxmox_hosts.txt' "# keine`n"
    Blocks 'Adressliste "# keine" gilt als leer' (Guard 'ssh root@pve.example.test') $noHosts
    Set-List 'proxmox_hosts.txt' "# Server`npve.example.test | erfunden`n"
    Blocks 'Adressliste mit Grund: Server gesperrt' (Guard 'ssh root@pve.example.test') 'Operator-Session'
    Passes 'Adressliste da: anderer Rechner frei' (Guard 'ssh root@lifeagents.example.test')
    Set-List 'protected-branches.txt' "# keine`n"
    Passes 'Zweig-Liste "# keine": Hochladen frei' (Guard 'git push origin feat/arbeit')
    Passes 'Zweig-Liste "# keine": Loeschen frei' (Guard 'git branch -D feat/arbeit')

    Set-List 'protected-branches.txt' "# Kopf`nfeat/geheim | erfundener Grund`nfeat/nur-name`n"
    $up = 'wird nie hochgeladen'; $del = 'wird nie geloescht, umbenannt oder ueberschrieben'
    $share = 'unveroeffentlichte Commits eines geschuetzten Zweigs'; $unnamed = 'nennt den Zweig nicht ausgeschrieben'; $where = 'Ordner ist nicht erkennbar'
    $blocked = @(
        @($up, 'git push origin feat/geheim'), @($up, 'git push -u origin feat/geheim'), @($up, 'git push origin +feat/geheim'),
        @($up, 'git push origin feat/geheim:feat/anders'), @($up, 'git push origin feat/arbeit:feat/geheim'), @($up, 'git push origin refs/heads/feat/geheim'),
        @($up, 'git push origin FEAT/Geheim'), @($up, 'git push origin feat/arbeit feat/geheim'), @($up, 'git push origin feat/nur-name'),
        @($up, 'git checkout feat/geheim; git push'), @($up, 'x=$(git push origin feat/geheim)'), @($up, '(git push origin feat/geheim)'),
        @($up, 'cd x&&git push origin feat/geheim'), @($up, 'bash -lc "git push origin feat/geheim"'), @($up, "git push \`n origin feat/geheim"),
        @($up, "Set-Location '$wtG'; git push"), @($up, "cd '$wtG' && git push origin HEAD"), @($up, "cd $wtBash && git push origin @"),
        @($up, "git -C '$wtG' push origin HEAD:feat/anders"), @($up, "git -C $wtBash push 2>&1"), @($up, "git -C '$wtG' push origin 2>&1"),
        @($up, 'gh pr create --head feat/geheim --title x --body y'), @($up, 'gh pr create --head example:feat/geheim'),
        @($share, "git push origin ${gHash}:feat/anders"), @($share, 'git push origin feat/abgeleitet'), @($share, 'git push origin feat/geheim~0:feat/anders'),
        @($where, 'cd $ordner; git push'), @($where, 'git -C $wt push origin HEAD'), @($where, 'git --git-dir=x/.git push'),
        @($del, 'git push origin --delete feat/geheim'), @($del, 'git push -d origin feat/geheim'), @($del, 'git push origin --del feat/geheim'), @($del, 'git push origin :feat/geheim'),
        @($del, 'git branch -d feat/geheim'), @($del, 'git branch -D feat/geheim'), @($del, 'git branch --delete --force feat/geheim'), @($del, 'git branch -Df feat/geheim'),
        @($del, 'git branch -D feat/arbeit feat/geheim'), @($del, 'git branch -D FEAT/geheim'), @($del, 'git branch -m feat/geheim feat/neu'), @($del, 'git branch --move feat/geheim feat/neu'),
        @($del, "git -C '$wtG' branch -m feat/neu"), @($del, 'git branch -M feat/arbeit feat/geheim'), @($del, 'git branch -f feat/geheim main'), @($del, 'git branch --force feat/geheim main'),
        @($del, 'git branch -C feat/arbeit feat/geheim'), @($del, 'git checkout -B feat/geheim main'), @($del, 'git switch -C feat/geheim main'), @($del, 'git switch --force-create feat/geheim main'),
        @($del, 'git worktree add -B feat/geheim ../x main'), @($del, 'git update-ref -d refs/heads/feat/geheim'), @($del, 'git update-ref refs/heads/feat/geheim main'),
        @($del, 'git fetch origin main:feat/geheim'), @($del, 'git fetch origin +main:refs/heads/feat/geheim'), @($del, 'git pull origin main:feat/geheim'),
        @($del, "git -C '$wtG' reset --hard main"), @($del, "cd '$wtG'; git rebase main"), @($del, 'git rebase main feat/geheim'),
        @($del, 'gh api -X DELETE repos/example/repo/git/refs/heads/feat/geheim'), @($del, 'gh api --method DELETE repos/example/repo/git/refs/heads/feat%2Fgeheim'),
        @($del, 'Invoke-RestMethod -Method Delete -Uri https://api.github.com/repos/example/repo/git/refs/heads/feat/geheim'),
        @($unnamed, 'git branch --merged | ForEach-Object { git branch -D $_ }'), @($unnamed, 'git branch --merged | xargs git branch -d'), @($unnamed, 'git branch --merged | xargs -I{} git branch -D {}'),
        @($unnamed, 'git branch -D $(git branch --list "feat/*")'), @($unnamed, 'git push origin --delete $b'), @($unnamed, 'git update-ref --stdin'),
        @($unnamed, 'gh api -X DELETE repos/example/repo/git/refs/heads/$b')
    )
    foreach ($b in $blocked) { Blocks "gesperrt: $($b[1])" (Guard $b[1]) $b[0] }
    Assert 'keine Meldung nennt den Zweig' (-not @($blocked | Where-Object { "$(Guard $_[1])" -match 'feat/geheim' }).Count)

    $free = @(
        'git push origin feat/arbeit', 'git push -u origin feat/arbeit', 'git push', 'git push origin HEAD', 'git push origin HEAD:feat/arbeit', 'git push origin feat/arbeit 2>&1 | tail -5',
        'git push origin feat/geheim-2', 'git push origin --delete feat/geheim-2', 'git push origin :feat/arbeit',
        'git branch -d feat/arbeit', 'git branch -D feat/geheim-2', 'git branch -m feat/arbeit feat/neu', 'git branch -f feat/arbeit main', 'git checkout -B feat/arbeit main', 'git switch -C feat/neu main',
        'git branch', 'git branch --list feat/geheim', 'git branch --contains feat/geheim', 'git branch -vv', 'git branch feat/neu feat/geheim', 'git branch -f feat/arbeit feat/geheim',
        'git checkout feat/geheim', 'git switch feat/geheim', 'git checkout -b feat/neu feat/geheim', 'git log feat/geheim', 'git diff main...feat/geheim', 'git show feat/geheim', 'git merge feat/geheim',
        "git worktree add ../x feat/geheim", "git worktree remove '$wtG'", 'git fetch origin main', 'git fetch origin main:feat/arbeit', 'git pull origin main', 'git reset --hard main', 'git rebase main',
        "git -C '$wtG' commit -m x", "git -C '$wtG' reset", "git -C '$wtG' reset geheim.txt", "git -C '$wtG' reset --hard HEAD", "git -C '$wtG' status", "git -C '$wtG' rebase --abort",
        'git commit -m "feat/geheim nie hochladen"', 'git commit -m "docs: git branch -D feat/geheim"', 'git update-ref refs/heads/feat/arbeit main',
        'gh pr create --head feat/arbeit --title x', 'gh pr view 12', 'gh pr close 12 --delete-branch', 'gh api -X DELETE repos/example/repo/git/refs/heads/feat/arbeit',
        "Set-Location '$sb5'; git push origin feat/arbeit", "cd '$sb5' && git push", 'cd $ordner; git push origin feat/arbeit', 'cd $ordner; git reset --hard main',
        '.\scripts\dev\push_branch.ps1 -Branch feat/arbeit'
    )
    foreach ($f in $free) { Passes "frei: $f" (Guard $f) }
    # Umleitungen, Ersetzungen und ein Zweigwechsel im selben Befehl.
    $var = 'Zum Hochladen den Zweig mit Namen nennen'
    $blocked2 = @(
        @($up, "cd '$wtG'; git push -u origin `$(git branch --show-current)"), @($up, "cd '$wtG'; git push -u origin `"`$(git branch --show-current)`""),
        @($up, "cd '$wtG'; git push origin `"`$(git rev-parse --abbrev-ref HEAD)`""), @($var, '$b = git branch --show-current; git push origin $b'),
        @($var, 'git push origin "feat/$n"'), @($var, 'git push origin "refs/heads/*"'), @($var, 'git checkout $b; git push'),
        @($up, "cd '$wtG'; git push origin 2>`$null"), @($up, "cd '$wtG'; git push origin 2>/dev/null"), @($up, "cd '$wtG'; git push > log.txt"), @($up, "cd '$wtG'; git push *> `$null"),
        @($share, "cd '$wtG'; git checkout -b feat/neu; git push origin feat/neu"), @($share, 'git checkout feat/abgeleitet && git push'), @($share, 'git switch feat/abgeleitet; git push -u origin HEAD'),
        @($del, 'git checkout feat/geheim; git reset --hard main'), @($del, 'git checkout feat/geheim && git rebase main'), @($del, 'git switch feat/geheim; git branch -m feat/neu'),
        @($del, 'git rebase --onto main basis feat/geheim'), @($del, "cd '$wtG'; git rebase --onto main basis"), @($del, 'git update-ref -m grund refs/heads/feat/geheim main'),
        @($del, "cd '$wtG'; git branch -m `"`$(git branch --show-current)`" feat/neu"), @($del, "cd '$wtG'; git push origin --delete `$(git branch --show-current)"), @($del, "x=`"`$(git -C `"$sb5`" branch -D feat/geheim)`""),
        @($unnamed, 'cd $ordner; git push origin --delete $(git branch --show-current)'), @($share, 'git checkout -qb feat/neu feat/abgeleitet; git push'),
        @($share, 'git merge feat/abgeleitet && git push'), @($share, 'git reset --hard feat/abgeleitet; git push'), @($share, 'git branch feat/neu feat/abgeleitet; git push origin feat/neu'),
        @('PUSH-SPERRE', 'git push --branches origin'), @($up, "Set-Location C:\repo\`ngit push origin feat/geheim")
    )
    foreach ($b in $blocked2) { Blocks "gesperrt: $($b[1])" (Guard $b[1]) $b[0] }
    $free2 = @(
        'git branch -D feat/arbeit 2>$null', 'git push origin --delete feat/arbeit 2>$null', 'git push origin --delete feat/arbeit *> $null', "cd '$sb5' 2>/dev/null && git push", 'git push origin feat/arbeit > log.txt 2>&1',
        'git push -u origin $(git branch --show-current)', 'git checkout -b feat/neu && git push -u origin feat/neu', 'git checkout -- basis.txt; git push', 'git checkout basis.txt; git push',
        "cd '$wtG'; git checkout feat/arbeit; git reset --hard main", "cd '$wtG'; git checkout -b feat/neu; git reset --hard main", 'git branch --sort -committerdate', 'git branch -a --sort -creatordate',
        "git commit -m `"`$(cat <<'EOF'`nfix: git push origin `$b and git branch -D `$b`nEOF`n)`"", 'git push sicherung feat/arbeit', 'git rebase --onto main basis feat/arbeit',
        "git commit -m `"`$(cat <<'EOF'`nfix: `"git push origin `$b`" (Text)`nEOF`n)`"", "cd '$wtG'; git checkout -qb feat/neu; git reset --hard main", 'git merge main && git push', 'git branch -D feat/abgeleitet; git push',
        'git branch -m "$(git branch --show-current)" feat/neu', 'git push origin --delete $(git branch --show-current)'
    )
    foreach ($f in $free2) { Passes "frei: $f" (Guard $f) }
    Blocks 'main weiter nur mit Vermerk (R12b)' (Guard 'git push origin main') 'PUSH-SPERRE'

    # Schon veroeffentlichte gemeinsame Commits sperren nicht; ein geschuetzter Name ohne Zweig im Repo sperrt nur den Namen.
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/feat/oben', $gHash)
    Passes 'gemeinsame Commits schon bei GitHub: frei' (Guard 'git push origin feat/abgeleitet')
    Blocks 'nur auf origin, Ziel ist ein anderes Remote: gesperrt' (Guard 'git push sicherung feat/abgeleitet') $share
    Invoke-SandboxGit @('update-ref', '-d', 'refs/remotes/origin/feat/oben')
    Invoke-SandboxGit @('update-ref', 'refs/remotes/sicherung/feat/oben', $gHash)
    Blocks 'nur in einem anderen Remote: gesperrt' (Guard 'git push origin feat/abgeleitet') $share
    Passes 'schon auf dem Ziel-Remote: frei' (Guard 'git push sicherung feat/abgeleitet')
    Set-List 'protected-branches.txt' "feat/geheim-2 | erfunden`n"   # zuletzt vor feat/arbeit ausgecheckt
    Blocks 'zurueck zum vorigen Zweig, dann umschreiben: gesperrt' (Guard 'git checkout -; git reset --hard main') $del
    Set-List 'protected-branches.txt' "feat/nur-name | erfunden`n"
    Passes 'geschuetzter Zweig gibt es hier nicht: andere frei' (Guard 'git push origin feat/arbeit')
} finally {
    foreach ($d in $sb5, $wtG) { if (Test-Path $d) { Remove-Item -Recurse -Force $d -ErrorAction SilentlyContinue } }
}

Write-Host '(7c) Anfrage-Daten der Einspiel-Sperre ueber die App (kein gh, Abruf scheitert = gesperrt)'
# Attrappe statt GitHub (ueberdeckt Invoke-GitHubRepoApi aus github_runs.ps1): Pfad -> Antwort oder Skriptblock; unbekannt = 404-Wurf.
$script:fakeApi = @{}; $script:apiCalls = [System.Collections.Generic.List[string]]::new()
function Invoke-GitHubRepoApi([string]$PathAndQuery) {
    $script:apiCalls.Add($PathAndQuery)
    if (-not $script:fakeApi.ContainsKey($PathAndQuery)) { throw "404 $PathAndQuery" }
    $v = $script:fakeApi[$PathAndQuery]
    if ($v -is [scriptblock]) { return (& $v) }
    # Invoke-RestMethod gibt eine JSON-Liste als ein einziges Objekt aus; ein return zaehlte sie auf und verdeckte die Falle
    if ($v -is [System.Management.Automation.PSCustomObject] -and $v.PSObject.Properties['RestList']) { Write-Output -NoEnumerate -InputObject $v.RestList; return }
    return $v
}
function Set-FakePr([string]$Number, [string]$Base, [string]$Head, [string[]]$Paths, [object]$Changed = $null) {
    $script:fakeApi = @{
        "pulls/$Number" = @{ base = @{ ref = $Base }; head = @{ sha = $Head }; changed_files = $(if ($null -ne $Changed) { $Changed } else { $Paths.Count }) }
        "pulls/$Number/files?per_page=100&page=1" = @($Paths | ForEach-Object { @{ filename = $_ } })
    }
    $script:apiCalls.Clear()
}
$slug7c = 'example/repo'
$h40 = 'a' * 40
function Get-Pr([string]$Selector) { Get-PullRequestInfo $Selector -Slug $slug7c }

Set-FakePr '12' 'rel/s5' $h40 @('docs/site/content/x.md', 'scripts/y.ps1')  # lint-ignore: erfundene Pfade
$i = Get-Pr '12'
Assert 'vollstaendige Antwort: Ziel, Kopf-Hash, Dateien' ($i -and $i.Base -eq 'rel/s5' -and $i.HeadOid -eq $h40 -and @($i.Files).Count -eq 2 -and $i.Files[0] -eq 'docs/site/content/x.md')  # lint-ignore: erfundene Pfade
$i = Get-Pr 'https://github.com/example/repo/pull/12'
Assert 'Adresse dieses Repos geht wie die Nummer' ($i -and $i.HeadOid -eq $h40)
$script:apiCalls.Clear()
foreach ($bad in @('', 'feat/x', '#12', '12 --admin', 'https://github.com/andere/repo/pull/12', 'https://evil.example/example/repo/pull/12')) {
    Assert "Auswahl '$bad' ergibt keine Abfrage und keine Daten (gesperrt)" ($null -eq (Get-Pr $bad) -and $script:apiCalls.Count -eq 0)
}
Set-FakePr '12' 'main' $h40 @('a.txt', 'b.txt', 'c.txt') 5
Assert 'unvollstaendige Dateiliste (changed_files 5, 3 Pfade): kein Ergebnis' ($null -eq (Get-Pr '12'))
Set-FakePr '12' 'main' $h40 @('a.txt', 'b.txt')
$script:fakeApi['pulls/12/files?per_page=100&page=1'] = [pscustomobject]@{ RestList = @(@{ filename = 'a.txt' }, @{ filename = 'b.txt' }) }
$i = Get-Pr '12'
Assert 'Dateiliste als ein Objekt wie von Invoke-RestMethod: beide Pfade gelesen' ($i -and @($i.Files).Count -eq 2 -and $i.Files[1] -eq 'b.txt')
Set-FakePr '12' 'main' $h40 @('a.txt', 'a.txt')
Assert 'doppelter Pfad: kein Ergebnis' ($null -eq (Get-Pr '12'))
Set-FakePr '12' 'main' 'kein-hash' @('a.txt')
Assert 'Kopf-Hash unlesbar: kein Ergebnis' ($null -eq (Get-Pr '12'))
Set-FakePr '12' '' $h40 @('a.txt')
Assert 'Ziel-Zweig fehlt: kein Ergebnis' ($null -eq (Get-Pr '12'))
Set-FakePr '12' 'main' $h40 @('a.txt')
$n = 0; $script:fakeApi['pulls/12'] = { $script:n7c++; @{ base = @{ ref = 'main' }; head = @{ sha = $(if ($script:n7c -ge 2) { 'b' * 40 } else { $h40 }) }; changed_files = 1 } }.GetNewClosure()
$script:n7c = 0
Assert 'Kopf-Hash aendert sich waehrend des Blaetterns: kein Ergebnis' ($null -eq (Get-Pr '12'))
Set-FakePr '12' 'main' $h40 @('a.txt'); $script:fakeApi.Remove('pulls/12/files?per_page=100&page=1')
Assert 'Dateiliste nicht abrufbar (Wurf): kein Ergebnis' ($null -eq (Get-Pr '12'))
$script:fakeApi = @{}
Assert 'Anfrage nicht abrufbar (Wurf): kein Ergebnis' ($null -eq (Get-Pr '12'))
# Mehr als eine Seite
$script:fakeApi = @{
    'pulls/12' = @{ base = @{ ref = 'main' }; head = @{ sha = $h40 }; changed_files = 150 }
    'pulls/12/files?per_page=100&page=1' = @(1..100 | ForEach-Object { @{ filename = "d/f$_.txt" } })
    'pulls/12/files?per_page=100&page=2' = @(101..150 | ForEach-Object { @{ filename = "d/f$_.txt" } })
}
$i = Get-Pr '12'
Assert '150 Dateien auf zwei Seiten: alle da' ($i -and @($i.Files).Count -eq 150)

# Durch das Tor: kein gh, Abruf scheitert -> gesperrt
Clear-GitEnvironment
$sb3 = Join-Path ([System.IO.Path]::GetTempPath()) ('rule_guards_pr_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$ghDir = Join-Path $sb3 'bin'; $ghLog = Join-Path $sb3 'gh_calls.txt'
$prevPath = $env:PATH
try {
    New-Item -ItemType Directory -Force -Path $ghDir | Out-Null
    $sandbox = $sb3
    Initialize-GitSandbox $sb3
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    Write-SandboxFile 'README.md' "x`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'base')
    # gh-Attrappe: protokolliert jeden Aufruf und liefert eine gueltige Anfrage (mit gh liefe die Sperre damit durch)
    [System.IO.File]::WriteAllText((Join-Path $ghDir 'gh.ps1'), "Add-Content -LiteralPath '$ghLog' -Value (`$args -join ' ')`n'{`"baseRefName`":`"feat/x`",`"headRefOid`":`"$h40`",`"files`":[{`"path`":`"scripts/y.ps1`"}]}'`n")  # lint-ignore: erfundene Pfade
    $env:PATH = $ghDir + [System.IO.Path]::PathSeparator + $env:PATH
    $script:fakeApi = @{}
    $r = Invoke-RuleGuards 'gh pr merge 12 --squash' $sb3 'local_a' $sb3
    Blocks 'Abruf scheitert: zaehlt als main, gesperrt (R13)' $r 'EINSPIEL-SPERRE'
    Assert 'die Sperre ruft kein gh' (-not (Test-Path $ghLog))
    Set-FakePr '12' 'feat/x' $h40 @('scripts/y.ps1')  # lint-ignore: erfundener Pfad
    Passes 'Abruf gelingt, Ziel Arbeits-Branch, keine UI-Datei: frei' (Invoke-RuleGuards 'gh pr merge 12 --squash' $sb3 'local_a' $sb3)
    Assert 'gh auch dann nicht gerufen' (-not (Test-Path $ghLog))
    Set-FakePr '12' 'main' $h40 @('packages/demo/locales/de.json')  # lint-ignore: erfundener Pfad
    Blocks 'gh pr merge nach main mit UI-Datei: weiter gesperrt (R13)' (Invoke-RuleGuards 'gh pr merge 12' $sb3 'local_a' $sb3) 'EINSPIEL-SPERRE'
    Blocks 'ohne Nummer: gesperrt (R13)' (Invoke-RuleGuards 'gh pr merge --auto' $sb3 'local_a' $sb3) '--auto'
    Set-FakePr '24' 'main' $h40 @('scripts/y.ps1')  # lint-ignore: erfundener Pfad
    Passes 'pr_merge.ps1 nach main: frei, prueft selbst' (Invoke-RuleGuards ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $h40" $sb3 'local_a' $sb3)
    Blocks 'gh pr merge nach main mit --match-head-commit: gesperrt' (Invoke-RuleGuards "gh pr merge 24 --match-head-commit $h40" $sb3 'local_a' $sb3) 'EINSPIEL-SPERRE'
    Passes 'gh pr merge --disable-auto: frei' (Invoke-RuleGuards 'gh pr merge 24 --disable-auto' $sb3 'local_a' $sb3)
    Assert 'gh auch bei der Einspiel-Sperre nicht gerufen' (-not (Test-Path $ghLog))
} finally {
    $env:PATH = $prevPath
    if (Test-Path $sb3) { Remove-Item -Recurse -Force $sb3 -ErrorAction SilentlyContinue }
}
$codeLines = @([System.IO.File]::ReadAllLines((Join-Path $PSScriptRoot '..\lib\rule_guards.ps1')) | Where-Object { $_ -notmatch '^\s*#' })
Assert 'rule_guards.ps1 ruft kein gh (nur das Wort der Befehls-Erkennung)' (-not @($codeLines | Where-Object { $_ -match '&\s*gh\b' }).Count)

Write-Host '(8) Heute gesperrte Umgehungsformen: Regel sperrt und Wort-Tor trifft'
# Nur Formen, die eine Regel heute sperrt; ein verschluesseltes git (pwsh -EncodedCommand) liest Test-NoVerifyRule nicht.
$evasions = @(
    @('bash -c', { Test-NoVerifyRule 'bash -c "git commit --no-verify -m x"' }, 'bash -c "git commit --no-verify -m x"'),
    @('cmd /c', { Test-NoVerifyRule 'cmd /c git commit --no-verify -m x' }, 'cmd /c git commit --no-verify -m x')
)
foreach ($e in $evasions) {
    Assert "Umgehung $($e[0]): Regel sperrt" ([bool](& $e[1]))
    Assert "Umgehung $($e[0]): Tor trifft" (Test-RuleGuardGate $e[2])
}

Write-Host '(9) Waechter Wort-Tor: Tabelle Regel -> Woerter gegen Sperr-Urteile und Code'
# (a) Jedes Sperr-Urteil dieses Tests traf ein Wort aus der Tabellen-Zeile seiner Regel; das Tor selbst trifft.
function Get-GateMiss($Table) {
    @($script:ruleVerdicts | Where-Object { $v = $_; -not $Table.Contains($v.Rule) -or -not @($Table[$v.Rule] | Where-Object { Test-RuleGuardWord $v.Command $_ }).Count })
}
$words = Get-RuleGuardWords
$miss = Get-GateMiss $words
Assert "(a) $($script:ruleVerdicts.Count) Sperr-Urteile, jedes mit einem Wort seiner Tabellen-Zeile$(if ($miss) { ': fehlt bei ' + (($miss | ForEach-Object { "$($_.Rule) <$($_.Command)>" }) -join '; ') })" (-not $miss.Count)
$gateMiss = @($script:ruleVerdicts | Where-Object { -not (Test-RuleGuardGate $_.Command) })
Assert '(a) das Tor trifft jeden gesperrten Befehl' (-not $gateMiss.Count)
$unseen = @($words.Keys | Where-Object { $k = $_; -not @($script:ruleVerdicts | Where-Object { $_.Rule -eq $k }).Count })
Assert "(a) jede Regel der Tabelle hat mindestens ein Sperr-Urteil$(if ($unseen) { ': ohne ' + ($unseen -join ', ') })" (-not $unseen.Count)
$noGit = [ordered]@{}; foreach ($k in $words.Keys) { $noGit[$k] = @($words[$k] | Where-Object { $_ -ne 'git' }) }
Assert '(a) Gegenprobe: Tabelle ohne "git" faellt auf' ([bool](Get-GateMiss $noGit).Count)
# (b) Jeder Aufruf in Invoke-RuleGuards ist eine Regel der Tabelle oder ein bekannter Helfer, jede Regel der Tabelle wird gerufen;
# ein eigenes return mit Grund waere eine Sperre ohne Tabellen-Zeile. Aufrufe ueber Variablen nur in den Hilfs-Bloecken.
$helpers = 'Get-OwnerMainRoot', 'Join-Path', 'Split-Path', 'Test-Path', 'Read-FirstLine', 'Read-GuardList', 'Test-OwnerMachine', 'git'
function Get-TableDrift($Table) {
    $bad = [System.Collections.Generic.List[string]]::new()
    foreach ($c in $irgCalls) {
        $n = $c.GetCommandName()
        if ($n) { if ($n -notin $helpers -and -not $Table.Contains($n)) { $bad.Add("Aufruf ohne Tabellen-Zeile: $n") }; continue }
        $p = $c.Parent; while ($p -and $p -ne $irgAst.Body -and $p -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { $p = $p.Parent }
        if ($p -eq $irgAst.Body) { $bad.Add("Aufruf ueber Variable: $($c.Extent.Text)") }
    }
    $called = @($irgCalls | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
    foreach ($k in $Table.Keys) { if ($k -notin $called) { $bad.Add("Tabellen-Zeile ohne Aufruf: $k") } }
    foreach ($r in $irgAst.Body.FindAll({ param($a) $a -is [System.Management.Automation.Language.ReturnStatementAst] }, $true)) {
        $p = $r.Parent; while ($p -and $p -ne $irgAst.Body -and $p -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { $p = $p.Parent }
        if ($p -eq $irgAst.Body -and $r.Extent.Text -notin 'return $r', 'return $null') { $bad.Add("eigenes return: $($r.Extent.Text)") }
    }
    return , $bad
}
$drift = Get-TableDrift $words
Assert "(b) Tabelle und Invoke-RuleGuards stimmen ueberein$(if ($drift.Count) { ': ' + ($drift -join '; ') })" (-not $drift.Count)
$short = [ordered]@{}; foreach ($k in $words.Keys) { if ($k -ne 'Test-ProxmoxRule') { $short[$k] = $words[$k] } }
Assert '(b) Gegenprobe: Tabelle ohne eine Regel faellt auf' ([bool](Get-TableDrift $short).Count)

Write-Host ''
Write-Host "rule_guards_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
