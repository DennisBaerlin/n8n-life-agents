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
Passes 'ohne Adressliste offen' (Test-ProxmoxRule 'ssh root@pve.example.test' @() 'local_b' 'local_op')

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
$helpers = 'Get-OwnerMainRoot', 'Join-Path', 'Test-Path', 'Read-FirstLine', 'git'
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
