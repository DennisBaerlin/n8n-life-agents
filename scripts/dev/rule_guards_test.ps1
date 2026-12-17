#Requires -Version 7.6
# rule_guards_test.ps1 -- Sperren aus scripts/lib/rule_guards.ps1 und Vermerke aus scripts/lib/owner_vermerk.ps1: jede Regel
# sperrt ihren Fall und laesst die Gegenprobe durch. Pruef-Funktionen mit Attrappen-Abfragen, Invoke-RuleGuards und
# scripts/dev/owner_vermerk.ps1 gegen ein Wegwerf-Repo; Anfrage-Daten (R1, R13) kommen aus einer Attrappe der App. Kein Docker, kein Netz.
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

Write-Host '(3) Unter-Sessions pushen nie'
Blocks 'Unter-Session git push' (Test-SubSessionPushRule 'git push origin feat/x' 'local_b' 'local_a') 'PUSH-SPERRE'
Blocks 'Unter-Session push_branch' (Test-SubSessionPushRule '.\scripts\dev\push_branch.ps1 -Branch feat/x' 'local_b' 'local_a') 'PUSH-SPERRE'
Passes 'Leitung pusht' (Test-SubSessionPushRule 'git push origin feat/x' 'local_a' 'local_a')
Passes 'ohne Leitungs-Datei offen' (Test-SubSessionPushRule 'git push origin feat/x' 'local_b' $null)
Passes 'ohne Kennung offen' (Test-SubSessionPushRule 'git push origin feat/x' $null 'local_a')
Passes 'Unter-Session ohne Push' (Test-SubSessionPushRule 'git status' 'local_b' 'local_a')
Blocks 'Arbeits-Session ohne bekannte Leitung' (Test-SubSessionPushRule 'git push origin feat/x' 'local_b' $null $true) 'Unter-Sessions pushen nie'
Blocks 'Arbeits-Session, die zugleich Leitung waere' (Test-SubSessionPushRule 'git push origin feat/x' 'local_a' 'local_a' $true) 'PUSH-SPERRE'
Blocks 'Leitung nicht eindeutig: auch eine genannte Kennung pusht nicht' (Test-SubSessionPushRule 'git push origin feat/x' 'local_a' $null $false 'Anmeldung nicht lesbar') 'nicht eindeutig'
Passes 'Leitung nicht eindeutig, kein Push' (Test-SubSessionPushRule 'git status' 'local_a' $null $false 'Anmeldung nicht lesbar')

Write-Host '(3b) Leitung pusht nur aus lead-push'
$main = 'C:\repo'; $lp = 'C:\repo\.claude\worktrees\lead-push'
Blocks 'Push aus Session-Worktree (cwd)' (Test-PushLocationRule 'git push origin feat/x' 'C:\repo\.claude\worktrees\p2' $main 'local_a' 'local_a') 'lead-push'
Blocks 'Push per git -C in Session-Worktree' (Test-PushLocationRule 'git -C C:\repo\.claude\worktrees\p2 push origin feat/x' $lp $main 'local_a' 'local_a') 'PUSH-SPERRE'
Blocks 'Push aus Haupt-Checkout' (Test-PushLocationRule 'git push origin main' $main $main 'local_a' 'local_a') 'PUSH-SPERRE'
Blocks 'cd in Session-Worktree, dann push' (Test-PushLocationRule 'Set-Location C:\repo\.claude\worktrees\p2; git push origin feat/x' $lp $main 'local_a' 'local_a') 'PUSH-SPERRE'
Blocks 'relativer Pfad aus lead-push hinaus' (Test-PushLocationRule 'git -C ..\p2 push origin feat/x' $lp $main 'local_a' 'local_a') 'PUSH-SPERRE'
Passes 'Push aus lead-push (cwd)' (Test-PushLocationRule 'git push origin feat/x' $lp $main 'local_a' 'local_a')
Passes 'Push per git -C lead-push' (Test-PushLocationRule "git -C $lp push origin feat/x" 'C:\repo\.claude\worktrees\p2' $main 'local_a' 'local_a')
Passes 'cd lead-push, dann push' (Test-PushLocationRule "cd $lp; git checkout --detach abc; git push origin feat/x" $main $main 'local_a' 'local_a')
Passes 'Gross-/Kleinschreibung des Pfads egal' (Test-PushLocationRule 'git push origin feat/x' 'c:\REPO\.claude\worktrees\Lead-Push' $main 'local_a' 'local_a')
Passes 'kein Push' (Test-PushLocationRule 'git -C C:\repo\.claude\worktrees\p2 status' $lp $main 'local_a' 'local_a')
Passes 'git -c ist kein Ordner' (Test-PushLocationRule 'git -c core.x=1 push origin feat/x' $lp $main 'local_a' 'local_a')
Passes 'nicht die Leitung (R12a zustaendig)' (Test-PushLocationRule 'git push origin feat/x' $main $main 'local_b' 'local_a')
Passes 'ohne Leitungs-Datei offen' (Test-PushLocationRule 'git push origin feat/x' $main $main 'local_a' $null)
# Kurzname (8.3) im Arbeitsordner, Langform im Haupt-Checkout (TEMP des CI-Runners): derselbe Ordner. Nur wo das Laufwerk Kurznamen fuehrt.
$snRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('rule_guards_langer_name_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$snLead = Join-Path $snRoot '.claude\worktrees\lead-push'
New-Item -ItemType Directory -Force $snLead | Out-Null
try {
    $snShort = ([string](cmd /c "for %I in (`"$snLead`") do @echo %~sI")).Trim()
    if ($snShort -and $snShort.IndexOf('~') -ge 0) {
        Passes 'Kurzname des lead-push-Ordners zaehlt als lead-push' (Test-PushLocationRule 'git push origin feat/x' $snShort $snRoot 'local_a' 'local_a')
        Blocks 'Kurzname eines anderen Ordners bleibt gesperrt' (Test-PushLocationRule 'git push origin feat/x' (Split-Path -Parent $snShort) $snRoot 'local_a' 'local_a') 'PUSH-SPERRE'
    } else { Write-Host '  [SKIP] Laufwerk ohne Kurznamen (8.3)' }
} finally { Remove-Item -Recurse -Force $snRoot -ErrorAction SilentlyContinue }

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

Write-Host '(5) Merge mit Oberflaechen-Aenderung nur mit Owner-Abnahme'
$files = @{ 'feat/ui' = @('packages/finance/locales/de.json', 'scripts/x.ps1'); 'feat/db' = @('packages/finance/db/migrations/R__fn_x.sql') }  # lint-ignore: erfundener Pfad im Wegwerf-Repo
$changed = { param($base, $rev) $files[$rev] }.GetNewClosure()
$hashOf['feat/ui'] = 'e' * 40; $hashOf['feat/db'] = 'f' * 40
$onRel = { 'rel/s5-2026-12' }
Blocks 'Merge UI nach main mit -m' (Test-MergeAbnahmeRule 'git merge --no-ff feat/ui -m "Merge"' $onMain $resolve $changed $has) 'noch nicht abgenommen'
Blocks 'Meldung nennt Datei und Aufruf' (Test-MergeAbnahmeRule 'git merge feat/ui' $onMain $resolve $changed $has) 'locales/de.json'
Blocks 'signierter Merge (-S)' (Test-MergeAbnahmeRule 'git merge -S feat/ui' $onMain $resolve $changed $has) 'ABNAHME-SPERRE'
Blocks 'Merge UI nach main' (Test-MergeAbnahmeRule 'git merge feat/ui' $onMain $resolve $changed $has) 'ABNAHME-SPERRE'
Blocks 'Merge UI nach master' (Test-MergeAbnahmeRule 'git merge feat/ui' { 'master' } $resolve $changed $has) 'ABNAHME-SPERRE'
Passes 'Merge UI in einen anderen Zweig mit Schraegstrich' (Test-MergeAbnahmeRule 'git merge feat/ui' $onRel $resolve $changed $has)
$hashOf['origin/feat/ui'] = '1' * 40; $files['origin/feat/ui'] = $files['feat/ui']
$cfiles = { param($rev) if ($rev -like '*ui*') { @('packages/core/build/app/index.html') } else { @('scripts/y.ps1') } }  # lint-ignore: erfundener Pfad im Wegwerf-Repo
$prs = @{ '12' = @{ Base = 'main'; HeadOid = '2' * 40; Files = @('docs/site/content/x.md') }; '13' = @{ Base = 'feat/x'; HeadOid = '3' * 40; Files = @('docs/site/content/x.md') } }  # lint-ignore: erfundene Pfade
$pr = { param($s) $prs[$s] }.GetNewClosure()
Blocks 'pull in main' (Test-MergeAbnahmeRule 'git pull origin feat/ui' $onMain $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Blocks 'pull mit unbekanntem Stand' (Test-MergeAbnahmeRule 'git pull origin gibts-nicht' $onMain $resolve $changed $has $cfiles $pr) 'nicht pruefbar'
Passes 'pull im Arbeits-Branch' (Test-MergeAbnahmeRule 'git pull origin feat/ui' $onFeat $resolve $changed $has $cfiles $pr)
Blocks 'cherry-pick in main' (Test-MergeAbnahmeRule 'git cherry-pick feat/ui' $onMain $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Blocks 'cherry-pick-Bereich in main' (Test-MergeAbnahmeRule 'git cherry-pick main..feat/ui' $onMain $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Passes 'cherry-pick ohne Oberflaeche' (Test-MergeAbnahmeRule 'git cherry-pick feat/db' $onMain $resolve $changed $has $cfiles $pr)
Passes 'cherry-pick --continue' (Test-MergeAbnahmeRule 'git cherry-pick --continue' $onMain $resolve $changed $has $cfiles $pr)
Blocks 'rebase von main auf UI-Stand' (Test-MergeAbnahmeRule 'git rebase feat/ui' $onMain $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Blocks 'rebase mit Ziel-Branch main' (Test-MergeAbnahmeRule 'git rebase feat/ui main' $onFeat $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Passes 'rebase des Arbeits-Branch' (Test-MergeAbnahmeRule 'git rebase feat/ui' $onFeat $resolve $changed $has $cfiles $pr)
Blocks 'gh pr merge nach main' (Test-MergeAbnahmeRule 'gh pr merge 12 --squash' $onFeat $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Passes 'gh pr merge in Arbeits-Branch' (Test-MergeAbnahmeRule 'gh pr merge 13' $onFeat $resolve $changed $has $cfiles $pr)
Blocks 'gh pr merge nicht lesbar' (Test-MergeAbnahmeRule 'gh pr merge 99' $onFeat $resolve $changed $has $cfiles $pr) 'nicht pruefbar'
Passes 'gh pr merge --disable-auto bringt nichts hinein' (Test-MergeAbnahmeRule 'gh pr merge 99 --disable-auto' $onFeat $resolve $changed $has $cfiles $pr)
$approved["abnahme|$('2' * 40)"] = $true
Passes 'gh pr merge mit Abnahme' (Test-MergeAbnahmeRule 'gh pr merge 12' $onFeat $resolve $changed $has $cfiles $pr)
# scripts/dev/pr_merge.ps1 spielt ueber die App nach main ein: wie gh pr merge (Ziel, Kopf und Dateien aus der Anfrage); -Check liest nur.
$prs['24'] = @{ Base = 'main'; HeadOid = '4' * 40; Files = @('docs/site/content/x.md') }  # lint-ignore: erfundener Pfad
$prs['25'] = @{ Base = 'main'; HeadOid = '5' * 40; Files = @('scripts/y.ps1') }  # lint-ignore: erfundener Pfad
$pmH = '4' * 40
Blocks 'pr_merge.ps1 nach main ohne Abnahme' (Test-MergeAbnahmeRule ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $pmH" $onFeat $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE: Owner hat PR 24'
Blocks 'pr_merge.ps1 ueber pwsh -File' (Test-MergeAbnahmeRule "pwsh -NoProfile -File scripts/dev/pr_merge.ps1 -Pr 24 -Head $pmH" $onFeat $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE: Owner hat PR 24'
Blocks 'pr_merge.ps1 mit Kurzform -P und Stellung' (Test-MergeAbnahmeRule "& .\scripts\dev\pr_merge.ps1 24 $pmH" $onFeat $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE: Owner hat PR 24'
Blocks 'pr_merge.ps1 ohne -Pr' (Test-MergeAbnahmeRule ".\scripts\dev\pr_merge.ps1 -Head $pmH" $onFeat $resolve $changed $has $cfiles $pr) 'nicht pruefbar'
Blocks 'pr_merge.ps1 Anfrage nicht lesbar' (Test-MergeAbnahmeRule ".\scripts\dev\pr_merge.ps1 -Pr 99 -Head $pmH" $onFeat $resolve $changed $has $cfiles $pr) 'nicht pruefbar'
Blocks 'pr_merge.ps1 mit Variable' (Test-MergeAbnahmeRule ".\scripts\dev\pr_merge.ps1 -Pr `$n -Head $pmH" $onFeat $resolve $changed $has $cfiles $pr) 'nicht pruefbar'
Blocks 'pr_merge.ps1 ueber Invoke-Expression' (Test-MergeAbnahmeRule "Invoke-Expression '.\scripts\dev\pr_merge.ps1 -Pr 24 -Head $pmH'" $onFeat $resolve $changed $has $cfiles $pr) 'Edit-Werkzeug'
Blocks 'pr_merge.ps1 ueber Start-Process' (Test-MergeAbnahmeRule "Start-Process pwsh -ArgumentList '-File scripts/dev/pr_merge.ps1 -Pr 24'" $onFeat $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Passes 'pr_merge.ps1 ohne Oberflaeche' (Test-MergeAbnahmeRule ".\scripts\dev\pr_merge.ps1 -Pr 25 -Head $('5' * 40)" $onFeat $resolve $changed $has $cfiles $pr)
Passes 'pr_merge.ps1 -Check liest nur' (Test-MergeAbnahmeRule ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $pmH -Check" $onFeat $resolve $changed $has $cfiles $pr)
Passes 'pr_merge.ps1 lesen' (Test-MergeAbnahmeRule 'Get-Content scripts\dev\pr_merge.ps1; Select-String -Path scripts\dev\pr_merge.ps1 -Pattern Pr' $onFeat $resolve $changed $has $cfiles $pr)
Passes 'pr_merge.ps1 im Commit-Text' (Test-MergeAbnahmeRule 'git commit -m "feat: scripts/dev/pr_merge.ps1 -Pr 24"' $onFeat $resolve $changed $has $cfiles $pr)
Passes 'anderes Skript' (Test-MergeAbnahmeRule '.\scripts\dev\sprint_merge_check.ps1 -Sprint s5 -Package a' $onFeat $resolve $changed $has $cfiles $pr)
$approved["abnahme|$pmH"] = $true
Passes 'pr_merge.ps1 mit Abnahme' (Test-MergeAbnahmeRule ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $pmH" $onFeat $resolve $changed $has $cfiles $pr)
Blocks 'Dateiliste wirft: gesperrt statt frei' (Test-MergeAbnahmeRule 'git merge feat/ui' $onMain $resolve { throw 'git diff: Exit 128' } $has) 'nicht lesbar'
Passes 'Merge ohne Oberflaeche' (Test-MergeAbnahmeRule 'git merge feat/db' $onMain $resolve $changed $has)
Passes 'Merge in Arbeits-Branch' (Test-MergeAbnahmeRule 'git merge feat/ui' $onFeat $resolve $changed $has)
Passes 'merge --abort' (Test-MergeAbnahmeRule 'git merge --abort' $onMain $resolve $changed $has)
$approved["abnahme|$('e' * 40)"] = $true
Passes 'Merge mit Abnahme' (Test-MergeAbnahmeRule 'git merge feat/ui' $onMain $resolve $changed $has)

Write-Host '(5b) Einspielen nach main nur ueber pr_merge.ps1 mit Beleg fuer genau den Kopf (R13)'
$recs = @{}
$hasRec = { param($h) $recs.ContainsKey($h) }.GetNewClosure()
function Main([string]$Cmd) { Test-MainMergeRule $Cmd $pr $hasRec }
$r = Main ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $pmH"
Blocks 'pr_merge.ps1 ohne Beleg: gesperrt' $r 'fehlt der Beleg'
Blocks 'Meldung nennt den Weg ueber die Leitung' $r 'sprint_merge.ps1 -Sprint <s> -Package <p>'
$recs[$pmH] = $true
Passes 'pr_merge.ps1 mit Beleg fuer genau diesen Kopf' (Main ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $pmH")
Passes 'pr_merge.ps1 mit Beleg, Kurzform und Stellung' (Main "& .\scripts\dev\pr_merge.ps1 24 $pmH")
Blocks 'pr_merge.ps1: Beleg fuer anderen Kopf zaehlt nicht' (Main ".\scripts\dev\pr_merge.ps1 -Pr 25 -Head $('5' * 40)") 'fehlt der Beleg'
Blocks 'pr_merge.ps1 ohne -Head' (Main '.\scripts\dev\pr_merge.ps1 -Pr 24') 'ohne vollen Kopf'
Blocks 'pr_merge.ps1 mit kurzem Kopf' (Main '.\scripts\dev\pr_merge.ps1 -Pr 24 -Head 44444444') 'ohne vollen Kopf'
Blocks 'pr_merge.ps1: Anfrage nicht lesbar zaehlt als main' (Main ".\scripts\dev\pr_merge.ps1 -Pr 99 -Head $('9' * 40)") 'fehlt der Beleg'
Passes 'pr_merge.ps1 -Check ohne Beleg' (Main ".\scripts\dev\pr_merge.ps1 -Pr 25 -Head $('5' * 40) -Check")
Passes 'pr_merge.ps1 in einen Arbeits-Branch' (Main ".\scripts\dev\pr_merge.ps1 -Pr 13 -Head $('3' * 40)")
Blocks 'pr_merge.ps1 mit Variable' (Main ".\scripts\dev\pr_merge.ps1 -Pr `$n -Head $pmH") 'nicht pruefbar'
Blocks 'pr_merge.ps1 ueber Start-Process' (Main "Start-Process pwsh -ArgumentList '-File scripts/dev/pr_merge.ps1 -Pr 24'") 'Start-Process'
Blocks 'pr_merge.ps1 ueber Invoke-Expression' (Main "Invoke-Expression '.\scripts\dev\pr_merge.ps1 -Pr 24 -Head $pmH'") 'weder als Aufruf'
Passes 'pr_merge.ps1 lesen' (Main 'Get-Content scripts\dev\pr_merge.ps1')
$recs['2' * 40] = $true
Blocks 'gh pr merge nach main: auch mit Beleg gesperrt' (Main 'gh pr merge 12 --squash') 'auch mit Beleg'
$r = Main "gh pr merge 12 --match-head-commit $('2' * 40)"
Blocks 'gh pr merge --match-head-commit mit Beleg: gesperrt' $r 'EINSPIEL-SPERRE'
Blocks 'Meldung nennt den einzigen Weg' $r 'pr_merge.ps1 -Pr <n> -Head <sha40>'
Blocks 'gh pr merge --auto mit Beleg: gesperrt' (Main 'gh pr merge 12 --auto --merge') '--auto nach main ist gesperrt'
Blocks 'gh pr merge, Anfrage nicht lesbar' (Main 'gh pr merge 99') 'EINSPIEL-SPERRE'
Blocks 'gh pr merge --auto, Anfrage nicht lesbar' (Main 'gh pr merge 99 --auto') '--auto'
Passes 'gh pr merge --disable-auto schaltet nur ab' (Main 'gh pr merge 12 --disable-auto')
Passes 'gh pr merge in einen Arbeits-Branch' (Main 'gh pr merge 13')
Passes 'lokales git merge in main: Sache von R1 und R12b' (Main 'git merge feat/db')
Passes 'normaler Befehl' (Main 'git commit -F msg.txt')

Write-Host '(5c) sprint_merge.ps1 (Anfrage vorbereiten) nur durch die Leitung; Aufrufe werden sicher gelesen'
$sm = '.\scripts\dev\sprint_merge.ps1'
$lead = 'lead-1'
function Role([string]$Cmd, [string]$Who = $lead) { Test-SprintMergeRoleRule $Cmd $Who $lead }
Passes 'Rolle: Leitung ruft sprint_merge' (Role "$sm -Sprint s13 -Package d2")
Blocks 'Rolle: Arbeits-Session' (Role "$sm -Sprint s13 -Package d2" 'work-1') 'Nur die angemeldete Sprint-Leitung'
Blocks 'Rolle: ohne bekannte Leitung' (Test-SprintMergeRoleRule "$sm -Sprint s13 -Package d2" $lead '') 'nicht eindeutig'
Blocks 'Rolle: Aufruf ueber Variable, auch fuer die Leitung' (Role "`$x = '$sm'; & `$x -Sprint s13 -Package d2") 'mit dem Edit-Werkzeug'
Blocks 'Rolle: Invoke-Expression mit dem Namen' (Role "Invoke-Expression '$sm -Sprint s13 -Package d2'") 'weder als Aufruf noch zum Lesen'
Passes 'Rolle: Lesen ist frei' (Role "Get-Content $sm" 'work-1')
Passes 'Rolle: Select-String und git log' (Role 'Select-String -Path x sprint_merge.ps1; git log -- scripts/dev/sprint_merge.ps1' 'work-1')
Passes 'Rolle: Aufruf ueber Variable ohne den Namen' (Role "`$s = '.\scripts\x.ps1'; & `$s" 'work-1')
Passes 'Rolle: ein anderes Skript am Anfang' (Role '.\scripts\dev\sprint_merge_check.ps1 -Sprint s13 -Paket d2 -Zweig feat/ui' 'work-1')
function Calls([string]$Cmd) { Get-ScriptCalls $Cmd 'sprint_merge' }
$c = Calls "Start-Process pwsh -ArgumentList '-File scripts\dev\sprint_merge.ps1'"
Assert 'Start-Process mit dem Namen: Aufruf ohne lesbare Argumente' ($c.Calls.Count -eq 1 -and $null -eq $c.Calls[0] -and -not $c.Unresolved)
# Weitere Shells und Hueller: der Text einer Shell wird nachgelesen; was weder Aufruf noch Lesen ist, bleibt gesperrt.
$enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("& $sm -Sprint s13 -Package d2"))
foreach ($cmd in @("pwsh -Command `"& $sm -Sprint s13 -Package d2`"", "pwsh -NoProfile -c `"$sm -Sprint s13 -Package d2`"", "powershell -EncodedCommand $enc",   # ps-edition: muster
        "pwsh -enc $enc", "cmd /c $sm -Sprint s13 -Package d2", "bash -c `"pwsh -File scripts/dev/sprint_merge.ps1 -Sprint s13 -Package d2`"",
        "Write-Output `"`$($sm -Sprint s13 -Package d2)`"")) {
    $c = Calls $cmd
    Assert "Shell-Text nachgelesen: $($cmd.Substring(0, [Math]::Min(40, $cmd.Length)))" ($c.Calls.Count -eq 1 -and -not $c.Unresolved -and @($c.Calls[0]) -contains 's13')
}
foreach ($cmd in @('pwsh -EncodedCommand !!nicht-lesbar!!', "Invoke-Command -ScriptBlock { $sm -Sprint s13 -Package d2 }", "Start-Job { & $sm -Sprint s13 -Package d2 }",
        "if (`$true) { $sm -Sprint s13 -Package d2 }", "Get-Item x | ForEach-Object { $sm -Sprint s13 -Package d2 }", "Get-Content ($sm -Sprint s13 -Package d2)",
        "`$p = '$sm'; pwsh -File `$p -Sprint s13 -Package d2", "`$t = Get-Content -Raw $sm; [scriptblock]::Create(`$t).Invoke()",
        "Get-Item x | % { & '$sm' -Sprint s13 -Package d2 }", "node tool.js scripts\dev\sprint_merge.ps1", "Invoke-Item $sm",
        ".\scripts\dev\other.ps1 scripts\dev\sprint_merge.ps1")) {
    Blocks "offen, gesperrt: $($cmd.Substring(0, [Math]::Min(40, $cmd.Length)))" (Role $cmd) 'EINSPIEL-SPERRE'
}
foreach ($cmd in @("pwsh -c `"Get-Content $sm`"", "`$l = Get-Content $sm -Encoding utf8", "[IO.File]::ReadAllText((Resolve-Path $sm))",
        "Add-Content -Path notiz.md -Value `"sprint_merge.ps1 faehrt -Record selbst`"", "`$p = '$sm'; `$t = [IO.File]::ReadAllText(`$p); `$t = `$t.Replace('a', 'b')",
        "Write-Output `"Treffer sprint_merge.ps1: `$(@(`$hits).Count)`"", "wc -l < <(git show HEAD:scripts/dev/sprint_merge.ps1)",
        "@'`nfix: sprint_merge.ps1 runs the check itself`n'@ | Set-Content msg.txt", "Add-Content notiz.md sprint_merge.ps1",
        ".\scripts\dev\commit_checked.ps1 scripts/dev/sprint_merge.ps1", "& .\scripts\dev\commit_checked.ps1 scripts/dev/sprint_merge.ps1",
        "prek run --files scripts/dev/sprint_merge.ps1", ".\scripts\hook_path_lint.ps1 scripts/dev/sprint_merge.ps1", ".\scripts\comment_lint.ps1 $sm",
        "Set-Content $sm x", "x | Out-File $sm", "Copy-Item $sm C:\tmp\a.ps1", "Move-Item $sm C:\tmp\a.ps1", "Remove-Item $sm",
        "git add scripts/dev/sprint_merge.ps1; .\scripts\dev\commit_checked.ps1 -MessageFile C:\tmp\msg.txt")) {
    $c = Calls $cmd; Assert "Text und Lesen frei: $($cmd.Substring(0, [Math]::Min(40, $cmd.Length)))" ($c.Calls.Count -eq 0 -and -not $c.Unresolved)
}
# Beleg-Datei: Schreiben (Form) und Lesen an einer Adresse.
$recRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('merge_record_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    $h = '1' * 40
    $f = Get-MergeRecordPath $recRoot 's13' 'd2' $h
    New-Item -ItemType Directory -Force (Split-Path $f) | Out-Null
    $mh = 'b' * 40
    $text = ConvertTo-MergeRecordText 's13' 'd2' 'feat/x' $h '2026-12-14T10:00:00Z' 'main' $mh
    [System.IO.File]::WriteAllText($f, $text)
    Assert 'Beleg: gefunden fuer Ziel main' (Test-MergeRecord $recRoot $h 'main')
    Assert 'Beleg: nennt den Kopf von main, gegen den geprueft wurde' (($text | ConvertFrom-Json).main -eq $mh)
    Assert 'Beleg: anderes Ziel zaehlt nicht (master)' (-not (Test-MergeRecord $recRoot $h 'master'))
    Assert 'Beleg: leeres Ziel zaehlt nicht' (-not (Test-MergeRecord $recRoot $h ''))
    Assert 'Beleg: anderer Hash mit gleichen 12 Zeichen zaehlt nicht' (-not (Test-MergeRecord $recRoot ('1' * 12 + '2' * 28) 'main'))
    Assert 'Beleg: kurzer Kopf zaehlt nicht' (-not (Test-MergeRecord $recRoot ('1' * 12) 'main'))
    Remove-Item -LiteralPath $f -Force
    $f2 = Get-MergeRecordPath $recRoot 's14' 'e1' $h; New-Item -ItemType Directory -Force (Split-Path $f2) | Out-Null
    [System.IO.File]::WriteAllText($f2, (ConvertTo-MergeRecordText 's14' 'e1' 'feat/x' $h '2026-12-14T10:00:00Z' 'main' $mh))
    Assert 'Beleg: sucht ueber alle Sprint-Ordner' (Test-MergeRecord $recRoot $h 'main')
    Remove-Item -LiteralPath $f2 -Force
    [System.IO.File]::WriteAllText($f, ($text -replace '"target": "main"', '"target": "rel/s13"'))
    Assert 'Beleg mit einem anderen Ziel als main zaehlt nicht (auch ein alter)' (-not (Test-MergeRecord $recRoot $h 'main'))
    $noTarget = $text -replace '(?m)^\s*"target":.*\r?\n', ''
    [System.IO.File]::WriteAllText($f, $noTarget)
    Assert 'Beleg: ohne Feld target zaehlt nicht' (-not (Test-MergeRecord $recRoot $h 'main'))
    [System.IO.File]::WriteAllText($f, (ConvertTo-MergeRecordText 's13' 'd9' 'feat/x' $h '2026-12-14T10:00:00Z' 'main' $mh))
    Assert 'Beleg: Paket im Inhalt passt nicht zum Ordner' (-not (Test-MergeRecord $recRoot $h 'main'))
    [System.IO.File]::WriteAllText($f, (ConvertTo-MergeRecordText 's99' 'd2' 'feat/x' $h '2026-12-14T10:00:00Z' 'main' $mh))
    Assert 'Beleg: Sprint im Inhalt passt nicht zum Ordner' (-not (Test-MergeRecord $recRoot $h 'main'))
    [System.IO.File]::WriteAllText($f, '{ kaputt')
    Assert 'Beleg: kaputtes JSON zaehlt nicht' (-not (Test-MergeRecord $recRoot $h 'main'))
    $threw = $false; try { ConvertTo-MergeRecordText 's13' 'd2' 'feat/x' $h 'z' '' $mh } catch { $threw = $true }
    Assert 'Beleg-Text: ohne Ziel wird abgelehnt' $threw
    $threw = $false; try { ConvertTo-MergeRecordText 's13' 'd2' 'feat/x' $h 'z' 'rel/s13' $mh } catch { $threw = $true }
    Assert 'Beleg-Text: Ziel ausser main wird abgelehnt' $threw
    foreach ($v in '', 'Main', 'master', 'main ', 'origin/main') { Assert "kein Ziel eines Belegs: '$v'" (-not (Test-MergeRecordTarget $v)) }
    Assert 'Ziel eines Belegs: main' (Test-MergeRecordTarget 'main')
    $threw = $false; try { Get-MergeRecordPath $recRoot '..' 'd2' $h } catch { $threw = $true }
    Assert 'Beleg-Pfad: Name .. wird abgelehnt' $threw
} finally { Remove-Item -Recurse -Force $recRoot -ErrorAction SilentlyContinue }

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

    $r = Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox
    Blocks 'echter Merge ohne Vermerk' $r 'ABNAHME-SPERRE'
    & pwsh -NoProfile -File $writer -Art abnahme -Ref feat/ui -MainRoot $sandbox -Wortlaut '  ' | Out-Null
    Assert 'Vermerk ohne Wortlaut abgelehnt' ($LASTEXITCODE -eq 1)
    Assert 'kein Vermerk geschrieben' (-not (Test-OwnerVermerk $sandbox 'abnahme' $tip))
    & pwsh -NoProfile -File $writer -Art abnahme -Ref feat/x-gibts-nicht -MainRoot $sandbox -Wortlaut 'ja' | Out-Null
    Assert 'unbekannter Branch abgelehnt' ($LASTEXITCODE -eq 1)
    & pwsh -NoProfile -File $writer -Art abnahme -Ref feat/ui -MainRoot $sandbox -Wortlaut 'ja, so mergen' -Datum '2026-12-01 10:00' | Out-Null
    Assert 'Vermerk geschrieben' ($LASTEXITCODE -eq 0 -and (Test-OwnerVermerk $sandbox 'abnahme' $tip))
    # Fremde -Session nur im Testbetrieb: ohne -MainRoot und gegen das echte Repo Exit 2 (nur -List, liest), im Wegwerf-Repo frei.
    $foreignSession = if ("$env:CLAUDE_CODE_HOST_SESSION_ID" -ceq 'local_fremd') { 'local_fremd2' } else { 'local_fremd' }
    $o = & pwsh -NoProfile -File $writer -List -Session $foreignSession 2>&1 | Out-String
    Assert 'Vermerk mit fremder -Session ohne -MainRoot: Exit 2' ($LASTEXITCODE -eq 2 -and $o -match '-Session abgelehnt: Die eigene Kennung kommt aus der Umgebung')
    & pwsh -NoProfile -File $writer -List -Session $foreignSession -MainRoot (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path *> $null
    Assert 'Vermerk mit fremder -Session gegen das echte Repo: Exit 2' ($LASTEXITCODE -eq 2)
    & pwsh -NoProfile -File $writer -Art abnahme -Ref feat/ui -MainRoot $sandbox -Wortlaut 'ja, so mergen' -Session $foreignSession -Datum '2026-12-01 10:00' | Out-Null
    Assert 'Vermerk mit fremder -Session im Wegwerf-Repo: frei' ($LASTEXITCODE -eq 0)
    Passes 'echter Merge mit Abnahme in main (lokal; den Push sperrt R12b)' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox)
    & pwsh -NoProfile -File $writer -Art merge-ungeprueft -Ref feat/ui -MainRoot $sandbox -Wortlaut 'ja' *> $null
    Assert 'Vermerk-Art merge-ungeprueft gibt es nicht mehr' ($LASTEXITCODE -ne 0 -and -not (Test-OwnerVermerk $sandbox 'merge-ungeprueft' $tip))
    Invoke-SandboxGit @('checkout', '-q', 'feat/ui')
    Write-SandboxFile 'packages/demo/locales/de.json' "{`"a`":1}`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'mehr text')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('checkout', '-q', 'main')
    Blocks 'neuer Stand braucht neue Abnahme' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox) 'ABNAHME-SPERRE'
    Blocks 'echter cherry-pick ohne Abnahme' (Invoke-RuleGuards 'git cherry-pick feat/ui' $sandbox 'local_a' $sandbox) 'ABNAHME-SPERRE'
    Blocks 'echter Merge nach main: Dateiliste nicht lesbar ist nie frei' (Invoke-RuleGuards 'git merge gibts-nicht' $sandbox 'local_a' $sandbox) 'nicht lesbar'
    & pwsh -NoProfile -File $writer -Art decke -Ref 'ohne-raute' -MainRoot $sandbox -Wortlaut 'ja' | Out-Null
    Assert 'decke ohne Datei#Eintrag abgelehnt' ($LASTEXITCODE -eq 1)
    Blocks 'echter Push main' (Invoke-RuleGuards 'git push origin main' $sandbox 'local_a' $sandbox) 'PUSH-SPERRE'

    # Anmeldung der Leitung wie scripts/lib/sprint_start.ps1 (Register-SprintLead) sie schreibt.
    New-Item -ItemType Directory -Force -Path (Join-Path $sandbox '.claude\sprint') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\lead.json'), "{ `"id`": `"local_a`", `"sprint`": `"s5`", `"since`": `"2026-01-01T00:00:00Z`" }`n")
    Blocks 'echte Unter-Session' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_b' $sandbox) 'PUSH-SPERRE'
    Blocks 'echtes sprint_merge.ps1 durch eine andere Session' (Invoke-RuleGuards '.\scripts\dev\sprint_merge.ps1 -Sprint s5 -Package g1' $sandbox 'local_b' $sandbox) 'Nur die angemeldete Sprint-Leitung'
    Passes 'echtes sprint_merge.ps1 der Leitung: bereitet nur vor, spielt nichts ein' (Invoke-RuleGuards '.\scripts\dev\sprint_merge.ps1 -Sprint s5 -Package g1' $sandbox 'local_a' $sandbox)
    Blocks 'echte Leitung aus fremdem Ordner' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_a' $sandbox) 'lead-push'
    Passes 'echte Leitung aus lead-push' (Invoke-RuleGuards "git -C $(Join-Path $sandbox '.claude\worktrees\lead-push') push origin feat/ui" $sandbox 'local_a' $sandbox)
    # Die alte Leitungs-Datei .claude/lead_session.txt macht niemanden zur Leitung; eine unlesbare Anmeldung: niemand pusht.
    Remove-Item -LiteralPath (Join-Path $sandbox '.claude\sprint\lead.json') -Force
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\lead_session.txt'), "local_a`n")
    Passes 'nur alte Leitungs-Datei: keine Leitung, andere Session wie ohne Leitung' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_b' $sandbox)
    Remove-Item -LiteralPath (Join-Path $sandbox '.claude\lead_session.txt') -Force
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\lead.json'), '{ "id": ')
    Blocks 'Anmeldung unlesbar: auch die Leitung pusht nicht' (Invoke-RuleGuards "git -C $(Join-Path $sandbox '.claude\worktrees\lead-push') push origin feat/ui" $sandbox 'local_a' $sandbox) 'nicht eindeutig'
    Blocks 'Anmeldung unlesbar: andere Session pusht nicht' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_b' $sandbox) 'nicht eindeutig'
    Remove-Item -LiteralPath (Join-Path $sandbox '.claude\sprint\lead.json') -Force
} finally {
    if (Test-Path $sandbox) { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }
}

Write-Host '(7b) Ordner des Befehls: Merge in einem anderen Worktree (dort master)'
$prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
Clear-GitEnvironment
$sb2 = Join-Path ([System.IO.Path]::GetTempPath()) ("rule_guards_wt_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    New-Item -ItemType Directory -Force -Path $sb2 | Out-Null
    $sandbox = $sb2   # Invoke-SandboxGit/Write-SandboxFile arbeiten in $sandbox des Aufrufers
    Initialize-GitSandbox $sb2
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    Write-SandboxFile 'README.md' "x`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'base')
    Invoke-SandboxGit @('branch', '-M', 'main'); Invoke-SandboxGit @('checkout', '-q', '-b', 'master')
    Write-SandboxFile 'packages/demo/locales/de.json' "{}`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'ui, schon abgenommen')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/x')
    Write-SandboxFile 'scripts/x.ps1' "x`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'nur Skript')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('checkout', '-q', 'master'); Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/y')
    Write-SandboxFile 'packages/demo/locales/fr.json' "{}`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'neue UI-Datei')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('checkout', '-q', 'main')
    $wt = Join-Path $sb2 '.claude\worktrees\rel-wt'
    Invoke-SandboxGit @('worktree', 'add', '-q', $wt, 'master')
    Passes 'Set-Location in den Worktree, Merge ohne neue UI-Datei: still' (Invoke-RuleGuards "Set-Location $wt; git merge --no-ff feat/x" $sb2 'local_a' $sb2)
    Passes 'cd in den Worktree, Merge ohne neue UI-Datei: still' (Invoke-RuleGuards "cd $wt && git merge --no-ff feat/x" $sb2 'local_a' $sb2)
    Passes 'git -C Worktree, Merge ohne neue UI-Datei: still' (Invoke-RuleGuards "git -C $wt merge --no-ff feat/x" $sb2 'local_a' $sb2)
    Passes 'Session-Ordner ist der Worktree selbst: still' (Invoke-RuleGuards 'git merge --no-ff feat/x' $wt 'local_a' $sb2)
    Blocks 'dasselbe in main (kein Ordnerwechsel): geerbte UI-Datei zaehlt, bleibt gesperrt' (Invoke-RuleGuards 'git merge --no-ff feat/x' $sb2 'local_a' $sb2) 'ABNAHME-SPERRE'
    Blocks 'Worktree: eine echte neue UI-Datei blockt weiter' (Invoke-RuleGuards "Set-Location $wt; git merge --no-ff feat/y" $sb2 'local_a' $sb2) 'ABNAHME-SPERRE'
    Blocks 'git -C Worktree: eine echte neue UI-Datei blockt weiter' (Invoke-RuleGuards "git -C $wt merge --no-ff feat/y" $sb2 'local_a' $sb2) 'ABNAHME-SPERRE'
    Blocks 'Ordner, den es nicht gibt: Standard (Arbeitsordner), nicht weniger streng' (Invoke-RuleGuards "Set-Location $(Join-Path $sb2 'gibt-es-nicht'); git merge --no-ff feat/x" $sb2 'local_a' $sb2) 'ABNAHME-SPERRE'
} finally {
    $ErrorActionPreference = $prevEap
    if (Test-Path $sb2) { & git -C $sb2 worktree prune 2>$null; Remove-Item -Recurse -Force $sb2 -ErrorAction SilentlyContinue }
}

Write-Host '(7c) Anfrage-Daten der Merge-Sperre ueber die App (kein gh, Abruf scheitert = gesperrt)'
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
    Blocks 'Abruf scheitert: gesperrt mit "nicht pruefbar"' $r 'nicht pruefbar'
    Assert 'die Sperre ruft kein gh' (-not (Test-Path $ghLog))
    Set-FakePr '12' 'feat/x' $h40 @('scripts/y.ps1')  # lint-ignore: erfundener Pfad
    Passes 'Abruf gelingt, Ziel Arbeits-Branch, keine UI-Datei: frei' (Invoke-RuleGuards 'gh pr merge 12 --squash' $sb3 'local_a' $sb3)
    Assert 'gh auch dann nicht gerufen' (-not (Test-Path $ghLog))
    Set-FakePr '12' 'main' $h40 @('packages/demo/locales/de.json')  # lint-ignore: erfundener Pfad
    Blocks 'UI-Datei nach main ohne Vermerk: ABNAHME-SPERRE wie bisher' (Invoke-RuleGuards 'gh pr merge 12' $sb3 'local_a' $sb3) 'ABNAHME-SPERRE'
    Blocks 'ohne Nummer: gesperrt (nicht pruefbar)' (Invoke-RuleGuards 'gh pr merge --auto' $sb3 'local_a' $sb3) 'nicht pruefbar'
    # Einspiel-Sperre (R13) durch das Tor: Beleg im Haupt-Checkout des Wegwerf-Repos, Anfrage-Daten aus der Attrappe der App.
    Set-FakePr '24' 'main' $h40 @('scripts/y.ps1')  # lint-ignore: erfundener Pfad
    Blocks 'pr_merge.ps1 nach main ohne Beleg' (Invoke-RuleGuards ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $h40" $sb3 'local_a' $sb3) 'fehlt der Beleg'
    $rec = Get-MergeRecordPath $sb3 's5' 'g1' $h40; New-Item -ItemType Directory -Force (Split-Path $rec) | Out-Null
    [System.IO.File]::WriteAllText($rec, (ConvertTo-MergeRecordText 's5' 'g1' 'feat/x' $h40 '2026-12-01T10:00:00Z' 'main' ('b' * 40)))
    Passes 'pr_merge.ps1 mit Beleg fuer genau diesen Kopf' (Invoke-RuleGuards ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $h40" $sb3 'local_a' $sb3)
    Blocks 'pr_merge.ps1: Beleg fuer anderen Kopf' (Invoke-RuleGuards ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $('c' * 40)" $sb3 'local_a' $sb3) 'fehlt der Beleg'
    Blocks 'gh pr merge nach main mit Beleg und --match-head-commit: gesperrt' (Invoke-RuleGuards "gh pr merge 24 --match-head-commit $h40" $sb3 'local_a' $sb3) 'auch mit Beleg'
    Blocks 'gh pr merge --auto nach main mit Beleg: gesperrt' (Invoke-RuleGuards 'gh pr merge 24 --auto' $sb3 'local_a' $sb3) '--auto'
    Passes 'gh pr merge --disable-auto: frei' (Invoke-RuleGuards 'gh pr merge 24 --disable-auto' $sb3 'local_a' $sb3)
    Assert 'gh auch bei der Einspiel-Sperre nicht gerufen' (-not (Test-Path $ghLog))
    $script:fakeApi = @{}
    Blocks 'pr_merge.ps1: Anfrage nicht abrufbar -> gesperrt' (Invoke-RuleGuards ".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $h40" $sb3 'local_a' $sb3) 'nicht pruefbar'
} finally {
    $env:PATH = $prevPath
    if (Test-Path $sb3) { Remove-Item -Recurse -Force $sb3 -ErrorAction SilentlyContinue }
}
$codeLines = @([System.IO.File]::ReadAllLines((Join-Path $PSScriptRoot '..\lib\rule_guards.ps1')) | Where-Object { $_ -notmatch '^\s*#' })
Assert 'rule_guards.ps1 ruft kein gh (nur das Wort der Befehls-Erkennung)' (-not @($codeLines | Where-Object { $_ -match '&\s*gh\b' }).Count)

Write-Host '(8) Heute gesperrte Umgehungsformen: Regel sperrt und Wort-Tor trifft'
# Nur Formen, die eine Regel heute sperrt; ein verschluesseltes git (pwsh -EncodedCommand) liest Test-NoVerifyRule nicht.
$encSm = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("& $sm -Sprint s13 -Package d2"))
$encPm = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(".\scripts\dev\pr_merge.ps1 -Pr 24 -Head $('c' * 40)"))
$evasions = @(
    @('bash -c', { Test-NoVerifyRule 'bash -c "git commit --no-verify -m x"' }, 'bash -c "git commit --no-verify -m x"'),
    @('cmd /c', { Test-NoVerifyRule 'cmd /c git commit --no-verify -m x' }, 'cmd /c git commit --no-verify -m x'),
    @('-EncodedCommand (sprint_merge)', { Role "powershell -EncodedCommand $encSm" 'work-1' }, "powershell -EncodedCommand $encSm"),   # ps-edition: muster
    @('-EncodedCommand (pr_merge)', { Main "pwsh -enc $encPm" }, "pwsh -enc $encPm"),
    @('unklar: -EncodedCommand nicht lesbar', { Role 'pwsh -EncodedCommand !!nicht-lesbar!!' 'work-1' }, 'pwsh -EncodedCommand !!nicht-lesbar!!'),
    @('unklar: Variablen-Kopf', { Role "`$x = '$sm'; & `$x -Sprint s13" 'work-1' }, "`$x = '$sm'; & `$x -Sprint s13"),
    @('unklar: Invoke-Command', { Role "Invoke-Command -ScriptBlock { $sm -Sprint s13 }" 'work-1' }, "Invoke-Command -ScriptBlock { $sm -Sprint s13 }"),
    @('unklar: Start-Job', { Role "Start-Job { & $sm -Sprint s13 }" 'work-1' }, "Start-Job { & $sm -Sprint s13 }"),
    @('unklar: pwsh -File mit Variable', { Role "`$p = '$sm'; pwsh -File `$p -Sprint s13" 'work-1' }, "`$p = '$sm'; pwsh -File `$p -Sprint s13"),
    @('Start-Process mit Variable', { Role "`$e = '$sm'; Start-Process `$e" 'work-1' }, "`$e = '$sm'; Start-Process `$e"),
    @('Start-Process mit Argument-Variable', { Main "`$a = '-File scripts/dev/pr_merge.ps1 -Pr 24'; Start-Process pwsh -ArgumentList `$a" }, "`$a = '-File scripts/dev/pr_merge.ps1 -Pr 24'; Start-Process pwsh -ArgumentList `$a")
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
$helpers = 'Get-OwnerMainRoot', 'Get-SessionRole', 'Join-Path', 'Test-Path', 'Read-FirstLine', 'git'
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
