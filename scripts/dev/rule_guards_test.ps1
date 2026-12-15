#Requires -Version 7.6
# rule_guards_test.ps1 -- Sperren aus scripts/lib/rule_guards.ps1 und Vermerke aus scripts/lib/owner_vermerk.ps1: jede Regel
# sperrt ihren Fall und laesst die Gegenprobe durch. Pruef-Funktionen mit Attrappen-Abfragen, Invoke-RuleGuards und
# scripts/dev/owner_vermerk.ps1 gegen ein Wegwerf-Repo; GitHub-Laeufe (R13) kommen aus einer Attrappe. Kein Docker, kein Netz.
# Usage: .\scripts\dev\rule_guards_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\rule_guards.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')

# Attrappe statt GitHub (ueberdeckt Get-WorkflowRuns aus github_runs.ps1): Invoke-RuleGuards fragt sonst das echte Repo.
$script:fakeRuns = @(); $script:fakeFail = $false
function Get-WorkflowRuns([string]$Query, [string]$Workflow) {
    if ($script:fakeFail) { throw 'offline' }
    return $script:fakeRuns
}
function New-FakeRun([string]$Wf, [string]$Sha, [string]$Status = 'completed', [string]$Conclusion = 'success', [string]$Event = 'pull_request',
    [string]$Title = 'x', [string]$Created = '2026-01-01T10:00:00Z') {
    [pscustomobject]@{ name = $Wf; path = ".github/workflows/$Wf.yml"; head_sha = $Sha; status = $Status; conclusion = $Conclusion; event = $Event
        display_title = $Title; created_at = $Created; head_branch = 'feat/ui'; pull_requests = @() }
}
function New-GreenRuns([string]$Sha) { @((New-FakeRun 'ci' $Sha), (New-FakeRun 'free-gates' $Sha), (New-FakeRun 'genericity' $Sha)) }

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
Blocks 'Leitung nicht eindeutig: auch eine genannte Kennung pusht nicht' (Test-SubSessionPushRule 'git push origin feat/x' 'local_a' $null $false 'Quellen widersprechen sich') 'nicht eindeutig'
Passes 'Leitung nicht eindeutig, kein Push' (Test-SubSessionPushRule 'git status' 'local_a' $null $false 'Quellen widersprechen sich')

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
Passes 'integ frei' (Test-ProtectedPushRule 'git push origin integ/s5' $resolve $isTag $onFeat $has)
$approved["push|$('b' * 40)"] = $true
Passes 'main mit Vermerk' (Test-ProtectedPushRule 'git push origin main' $resolve $isTag $onFeat $has)
Blocks 'Vermerk fuer anderen Stand zaehlt nicht' (Test-ProtectedPushRule 'git push origin HEAD:main' $resolve $isTag $onFeat $has) 'PUSH-SPERRE'

Write-Host '(5) Merge mit Oberflaechen-Aenderung nur mit Owner-Abnahme'
$files = @{ 'feat/ui' = @('packages/finance/locales/de.json', 'scripts/x.ps1'); 'feat/db' = @('packages/finance/db/migrations/R__fn_x.sql') }  # lint-ignore: erfundener Pfad im Wegwerf-Repo
$changed = { param($base, $rev) $files[$rev] }.GetNewClosure()
$hashOf['feat/ui'] = 'e' * 40; $hashOf['feat/db'] = 'f' * 40
$onInteg = { 'integ/s5-2026-12' }
Blocks 'Merge UI nach integ' (Test-MergeAbnahmeRule 'git merge --no-ff feat/ui -m "Merge"' $onInteg $resolve $changed $has) 'noch nicht abgenommen'
Blocks 'Meldung nennt Datei und Aufruf' (Test-MergeAbnahmeRule 'git merge feat/ui' $onInteg $resolve $changed $has) 'locales/de.json'
Blocks 'signierter Merge (-S)' (Test-MergeAbnahmeRule 'git merge -S feat/ui' $onInteg $resolve $changed $has) 'ABNAHME-SPERRE'
Blocks 'Merge UI nach main' (Test-MergeAbnahmeRule 'git merge feat/ui' $onMain $resolve $changed $has) 'ABNAHME-SPERRE'
$hashOf['origin/feat/ui'] = '1' * 40; $files['origin/feat/ui'] = $files['feat/ui']
$cfiles = { param($rev) if ($rev -like '*ui*') { @('packages/core/build/app/index.html') } else { @('scripts/y.ps1') } }  # lint-ignore: erfundener Pfad im Wegwerf-Repo
$prs = @{ '12' = @{ Base = 'integ/s5-2026-12'; HeadOid = '2' * 40; Files = @('docs/site/content/x.md') }; '13' = @{ Base = 'feat/x'; HeadOid = '3' * 40; Files = @('docs/site/content/x.md') } }  # lint-ignore: erfundene Pfade
$pr = { param($s) $prs[$s] }.GetNewClosure()
Blocks 'pull in integ' (Test-MergeAbnahmeRule 'git pull origin feat/ui' $onInteg $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Blocks 'pull mit unbekanntem Stand' (Test-MergeAbnahmeRule 'git pull origin gibts-nicht' $onInteg $resolve $changed $has $cfiles $pr) 'nicht pruefbar'
Passes 'pull im Arbeits-Branch' (Test-MergeAbnahmeRule 'git pull origin feat/ui' $onFeat $resolve $changed $has $cfiles $pr)
Blocks 'cherry-pick in integ' (Test-MergeAbnahmeRule 'git cherry-pick feat/ui' $onInteg $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Blocks 'cherry-pick-Bereich in main' (Test-MergeAbnahmeRule 'git cherry-pick main..feat/ui' $onMain $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Passes 'cherry-pick ohne Oberflaeche' (Test-MergeAbnahmeRule 'git cherry-pick feat/db' $onInteg $resolve $changed $has $cfiles $pr)
Passes 'cherry-pick --continue' (Test-MergeAbnahmeRule 'git cherry-pick --continue' $onInteg $resolve $changed $has $cfiles $pr)
Blocks 'rebase von integ auf UI-Stand' (Test-MergeAbnahmeRule 'git rebase feat/ui' $onInteg $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Blocks 'rebase mit Ziel-Branch integ' (Test-MergeAbnahmeRule 'git rebase feat/ui integ/s5' $onFeat $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Passes 'rebase des Arbeits-Branch' (Test-MergeAbnahmeRule 'git rebase feat/ui' $onFeat $resolve $changed $has $cfiles $pr)
Blocks 'gh pr merge nach integ' (Test-MergeAbnahmeRule 'gh pr merge 12 --squash' $onFeat $resolve $changed $has $cfiles $pr) 'ABNAHME-SPERRE'
Passes 'gh pr merge in Arbeits-Branch' (Test-MergeAbnahmeRule 'gh pr merge 13' $onFeat $resolve $changed $has $cfiles $pr)
Blocks 'gh pr merge nicht lesbar' (Test-MergeAbnahmeRule 'gh pr merge 99' $onFeat $resolve $changed $has $cfiles $pr) 'nicht pruefbar'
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
Passes 'Merge ohne Oberflaeche' (Test-MergeAbnahmeRule 'git merge feat/db' $onInteg $resolve $changed $has)
Passes 'Merge in Arbeits-Branch' (Test-MergeAbnahmeRule 'git merge feat/ui' $onFeat $resolve $changed $has)
Passes 'merge --abort' (Test-MergeAbnahmeRule 'git merge --abort' $onInteg $resolve $changed $has)
$approved["abnahme|$('e' * 40)"] = $true
Passes 'Merge mit Abnahme' (Test-MergeAbnahmeRule 'git merge feat/ui' $onInteg $resolve $changed $has)

Write-Host '(5b) Merge nach integ nur mit gruenem ci-Lauf (der grosse Lauf kommt an der Anfrage integ -> main)'
$gDb = 'f' * 40; $gUi = 'e' * 40; $gPr = '2' * 40
$vermerk = @{}
$hasG = { param($art, $ref) $vermerk.ContainsKey("$art|$ref") }.GetNewClosure()
$ctx = @{ Runs = @(); Fail = $false; Contained = $false; Record = $true; OnMain = $false; MergeHead = $false; Items = @() }
$getRuns = { param($sha) if ($ctx.Fail) { throw 'offline' }; @($ctx.Runs) }.GetNewClosure()
$isContained = { param($h) $ctx.Contained }.GetNewClosure()
$hasRec = { param($h, $t, $r) $ctx.Record }.GetNewClosure()
$onMainSb = { param($h, $d) $ctx.OnMain }.GetNewClosure()
$mergeHeadSb = { param($d) $ctx.MergeHead }.GetNewClosure()
function Green([string]$Cmd, [scriptblock]$Branch = $onInteg) {
    Test-IntegGreenRule $Cmd $Branch $resolve $hasG $getRuns $cfiles $pr $isContained '' $ctx.Items $hasRec $onMainSb $mergeHeadSb
}
$ctx.Runs = New-GreenRuns $gDb
Passes 'ci gruen (free-gates und genericity auch)' (Green 'git merge feat/db')
$ctx.Runs = @((New-FakeRun 'free-gates' $gDb), (New-FakeRun 'genericity' $gDb))
Blocks 'ci fehlt: Name und Zustand' (Green 'git merge feat/db') 'ci (kein Lauf)'
$ctx.Runs = @((New-FakeRun 'ci' $gDb), (New-FakeRun 'free-gates' $gDb 'completed' 'failure'), (New-FakeRun 'genericity' $gDb))
Passes 'free-gates rot zaehlt vor integ nicht' (Green 'git merge feat/db')
$ctx.Runs = @((New-FakeRun 'ci' $gDb), (New-FakeRun 'genericity' $gDb 'in_progress' ''))
Passes 'genericity laeuft noch, free-gates fehlt: egal' (Green 'git merge feat/db')
$ctx.Runs = @((New-FakeRun 'ci' $gDb 'completed' 'skipped'), (New-FakeRun 'free-gates' $gDb), (New-FakeRun 'genericity' $gDb))
Blocks 'uebersprungen ist nicht gruen' (Green 'git merge feat/db') 'ci (nicht gruen)'
$ctx.Runs = @((New-FakeRun 'ci' $gDb 'in_progress' ''))
Blocks 'ci laeuft noch' (Green 'git merge feat/db') 'ci (laeuft noch)'
$ctx.Runs = @((New-FakeRun 'ci' $gDb 'completed' 'success' 'workflow_dispatch' 'ci'))
Passes 'Handstart von ci zaehlt' (Green 'git merge feat/db')
$ctx.Runs = New-GreenRuns $gUi
$r = Green 'git merge feat/db'
Blocks 'Laeufe nur auf anderem Stand: ci genannt' $r 'ci (kein Lauf)'
Assert 'Meldung verlangt den grossen Lauf nicht' ($r -notmatch 'free-gates|genericity')
Blocks 'Meldung: Handstart und Warten' $r 'workflow_run.ps1 -Workflow ci -Ref feat/db'
Blocks 'Meldung: voller Hash im Warte-Aufruf' $r "check_ci_status.ps1 -Wait ci -Sha $gDb"
Blocks 'Meldung: grosser Lauf kommt auf integ' $r 'integ'
Blocks 'Meldung: Vermerk-Aufruf' $r "-Art merge-ungeprueft -Ref '$gDb'"
$ctx.Runs = @((New-FakeRun 'ci' $gDb 'completed' 'failure' 'pull_request' 'x' '2026-01-01T10:00:00Z'), (New-FakeRun 'ci' $gDb 'completed' 'success' 'pull_request' 'x' '2026-01-01T11:00:00Z'),
    (New-FakeRun 'free-gates' $gDb), (New-FakeRun 'genericity' $gDb))
Passes 'neuer gruener Anlauf nach Rot gilt' (Green 'git merge feat/db')
$ctx.Fail = $true
Blocks 'GitHub nicht erreichbar: gesperrt' (Green 'git merge feat/db') 'nicht abrufbar'
Passes 'Ziel feat-Branch: kein Netz noetig' (Green 'git merge feat/db' $onFeat)
Passes 'Ziel main: main_push_guard zustaendig' (Green 'git merge feat/db' $onMain)
Passes 'merge --abort' (Green 'git merge --abort')
$ctx.Fail = $false; $ctx.Runs = @()
Passes 'Ziel feat-Branch ohne Laeufe' (Green 'git pull origin feat/ui' $onFeat)
Passes 'Ziel main ohne Laeufe' (Green 'git cherry-pick feat/db' $onMain)
Passes 'normaler Befehl' (Green 'git commit -F msg.txt')
Blocks 'pull in integ' (Green 'git pull origin feat/ui') 'GRUEN-SPERRE'
Blocks 'cherry-pick in integ' (Green 'git cherry-pick feat/db') 'GRUEN-SPERRE'
Blocks 'cherry-pick-Bereich: Kopf zaehlt' (Green 'git cherry-pick main..feat/db') "-Sha $gDb"
Blocks 'rebase auf Stand' (Green 'git rebase feat/db') 'GRUEN-SPERRE'
Blocks 'gh pr merge nach integ' (Green 'gh pr merge 12 --squash' $onFeat) 'GRUEN-SPERRE'
Blocks 'gh pr merge: Hash des PR-Kopfs' (Green 'gh pr merge 12' $onFeat) "-Sha $gPr"
Passes 'gh pr merge in Arbeits-Branch' (Green 'gh pr merge 13' $onFeat)
Blocks 'gh pr merge nicht lesbar' (Green 'gh pr merge 99' $onFeat) 'nicht pruefbar'
Blocks 'Stand nicht aufloesbar' (Green 'git merge gibts-nicht') 'aufloesen'
$ctx.Runs = New-GreenRuns $gPr
Passes 'gh pr merge mit gruenen Laeufen' (Green 'gh pr merge 12' $onFeat)
$ctx.Runs = @(); $ctx.Contained = $true
Passes 'schon enthaltener Stand' (Green 'git merge feat/db')
Blocks 'PR-Merge zaehlt nie als enthalten' (Green 'gh pr merge 12' $onFeat) 'GRUEN-SPERRE'
$ctx.Contained = $false
Blocks 'ohne Vermerk gesperrt' (Green 'git merge feat/db') 'GRUEN-SPERRE'
$vermerk["merge-ungeprueft|$gDb"] = $true
Passes 'Vermerk fuer genau diesen Commit' (Green 'git merge feat/db')
Blocks 'Vermerk fuer anderen Commit zaehlt nicht' (Green 'git merge feat/ui') 'GRUEN-SPERRE'
$vermerk.Clear(); $vermerk["abnahme|$gDb"] = $true
Blocks 'Abnahme ersetzt die Gruen-Pruefung nicht' (Green 'git merge feat/db') 'GRUEN-SPERRE'

Write-Host '(5c) Beleg der Pruefung vor dem Einspielen (R13); git merge --continue nur bei offenem Merge'
$vermerk.Clear(); $ctx.Runs = New-GreenRuns $gDb; $ctx.Record = $false
$r = Green 'git merge feat/db'
Blocks 'gruen, aber ohne Beleg: gesperrt' $r 'EINSPIEL-SPERRE'
Blocks 'Meldung nennt -Record und den Zweig, Sprint unbekannt' $r 'sprint_merge_check.ps1 -Sprint <sprint> -Paket <paket> -Zweig feat/db -Record'
Assert 'Meldung baut keinen Sprint aus dem Zweig-Namen' ($r -notmatch '-Sprint s5-2026-12')
$ctx.Record = $true
Passes 'gruen mit Beleg' (Green 'git merge feat/db')
$ctx.Record = $false; $ctx.OnMain = $true
Passes 'Kopf liegt schon auf origin/main: kein Beleg noetig' (Green 'git merge feat/db')
$ctx.OnMain = $false; $ctx.Runs = @(); $vermerk["merge-ungeprueft|$gDb"] = $true
Blocks 'Vermerk merge-ungeprueft ersetzt den Beleg nicht' (Green 'git merge feat/db') 'EINSPIEL-SPERRE'
$ctx.Record = $true
Passes 'Vermerk und Beleg: frei wie bisher' (Green 'git merge feat/db')
$vermerk.Clear(); $ctx.Runs = New-GreenRuns $gDb; $ctx.Record = $false
Passes 'Ziel feat-Branch: kein Beleg noetig' (Green 'git merge feat/db' $onFeat)
Blocks 'merge --continue im Sammel-Zweig ohne MERGE_HEAD' (Green 'git merge --continue') 'kein MERGE_HEAD'
$ctx.MergeHead = $true
Passes 'merge --continue bei offenem Merge' (Green 'git merge --continue')
Passes 'git commit bei offenem Merge' (Green 'git commit -F msg.txt')
$ctx.MergeHead = $false
Passes 'merge --continue im Arbeits-Branch: nicht Sache dieser Regel' (Green 'git merge --continue' $onFeat)
$ctx.Record = $true

Write-Host '(5d) sprint_merge.ps1 zaehlt als Einspielen nach integ/<sprint> (R1, R13), nur durch die Leitung'
$sm = '.\scripts\dev\sprint_merge.ps1'
$regs = @{ 's14' = [pscustomobject]@{ pakete = @([pscustomobject]@{ paket = 'd2'; branch = 'feat/ui'; state = 'laeuft' }) }
    's15' = [pscustomobject]@{ integ_branch = 'main'; pakete = @([pscustomobject]@{ paket = 'd2'; branch = 'feat/ui'; state = 'laeuft' }) }
    's16' = [pscustomobject]@{ integ_branch = 'integ'; pakete = @([pscustomobject]@{ paket = 'd2'; branch = 'feat/ui'; state = 'laeuft' }) }
    's17' = [pscustomobject]@{ integ_branch = 'integ/../main'; pakete = @([pscustomobject]@{ paket = 'd2'; branch = 'feat/ui'; state = 'laeuft' }) }
    's18' = [pscustomobject]@{ integ_branch = 'Integ/s18'; pakete = @([pscustomobject]@{ paket = 'd2'; branch = 'feat/ui'; state = 'laeuft' }) }
    's13' = [pscustomobject]@{ integ_branch = 'integ/s13-g1'; pakete = @([pscustomobject]@{ paket = 'd2'; branch = 'feat/ui'; state = 'laeuft' }, [pscustomobject]@{ paket = 'd3'; state = 'laeuft' }) } }
$readReg = { param($root, $s) if ($s -eq 'kaputt') { throw 'JSON kaputt' }; $regs[$s] }.GetNewClosure()
function Items([string]$Cmd) { Get-SprintMergeItems $Cmd 'C:\repo' 'C:\repo' $resolve $changed $readReg }
$it = @(Items "$sm -Sprint s13 -Package d2")
Assert 'Zweig und Ziel aus dem Register (integ_branch, kein gebauter Name)' ($it.Count -eq 1 -and $it[0].Target -eq 'integ/s13-g1' -and $it[0].Rev -eq 'feat/ui' -and $it[0].Root -eq 'C:\repo')
$it = @(Items "& '$sm' -Sprint s13 -Package d2 -Branch feat/db -NoFetch")
Assert 'mit & und -Branch' ($it.Count -eq 1 -and $it[0].Rev -eq 'feat/db')
$it = @(Items "$sm s13 d2 feat/db")
Assert 'Woerter ohne Schalter der Reihe nach' ($it.Count -eq 1 -and $it[0].Target -eq 'integ/s13-g1' -and $it[0].Rev -eq 'feat/db')
$it = @(Items "$sm -Sp s13 -P d2 -B feat/db")
Assert 'eindeutige Kurzformen' ($it.Count -eq 1 -and $it[0].Rev -eq 'feat/db')
$it = @(Items "pwsh -NoProfile -ExecutionPolicy Bypass -File $sm -Sprint s13 -Package d2")
Assert 'ueber pwsh -File' ($it.Count -eq 1 -and $it[0].Rev -eq 'feat/ui')
$it = @(Items "cd C:\x; $sm -Sprint:s13 -Package:d2 -MainRoot D:\klon")
Assert '-Schalter:Wert und -MainRoot des Aufrufs' ($it.Count -eq 1 -and $it[0].Root -eq 'D:\klon')
Blocks '-S ist nicht eindeutig (Sprint, SessionId)' (Items "$sm -S s13 -Package d2") 'nicht eindeutig'
Blocks 'Wert erst zur Laufzeit' (Items "$sm -Sprint `$s -Package d2") 'zur Laufzeit'
Blocks 'ohne -Package' (Items "$sm -Sprint s13") 'ohne -Sprint oder -Package'
Blocks 'Paket ohne Zweig im Register' (Items "$sm -Sprint s13 -Package d3") 'kein Zweig'
Blocks 'Paket fehlt im Register' (Items "$sm -Sprint s13 -Package d9") 'kein Zweig'
Blocks 'Register nicht lesbar' (Items "$sm -Sprint kaputt -Package d2") 'nicht lesbar'
Blocks 'Register ohne integ_branch: gesperrt, Meldung nennt den Weg' (Items "$sm -Sprint s14 -Package d2") 'sprint_integ_worktree.ps1'
Blocks 'Register ohne integ_branch, auch mit -Branch' (Items "$sm -Sprint s14 -Package d2 -Branch feat/db") 'integ_branch'
Blocks 'integ_branch ist kein Sammel-Zweig' (Items "$sm -Sprint s15 -Package d2") 'integ_branch'
# Ein Muster fuer den Sammel-Zweig (Test-MergeRecordTarget): was der Beleg nie annaehme, sperrt schon hier, mit einer Meldung je Fehler.
Blocks 'integ_branch nur integ: schon die Sperre, nicht erst der Beleg' (Items "$sm -Sprint s16 -Package d2") 'sprint_integ_worktree.ps1'
Blocks 'integ_branch mit ..' (Items "$sm -Sprint s17 -Package d2") 'integ_branch'
Blocks 'integ_branch mit grossem I' (Items "$sm -Sprint s18 -Package d2") 'integ_branch'
foreach ($v in 'integ/s13-g1', 'integ/a', 'integ/a/b-1.x') { Assert "Sammel-Zweig gueltig: $v" (Test-MergeRecordTarget $v) }
foreach ($v in '', 'integ', 'integ/', 'main', 'Integ/a', 'integ/../a', 'integ/a b', 'integ//a', 'integ/.a', 'x/integ/a') { Assert "kein Sammel-Zweig: '$v'" (-not (Test-MergeRecordTarget $v)) }
$m = Items "$sm -Sprint s99 -Package d2"
Assert 'Register fehlt ganz: erster Satz nennt es so' ($m -is [string] -and $m -cmatch '^EINSPIEL-SPERRE: Register von s99 nicht gefunden' -and $m -notmatch 'steht kein Sammel-Zweig')
Blocks 'Aufruf ueber Variable mit dem Namen, Meldung nennt das Edit-Werkzeug' (Items "`$x = '$sm'; & `$x -Sprint s13 -Package d2") 'mit dem Edit-Werkzeug'
Blocks 'Invoke-Expression mit dem Namen' (Items "Invoke-Expression '$sm -Sprint s13 -Package d2'") 'weder als Aufruf noch zum Lesen'
Blocks 'Start-Process mit dem Namen' (Items "Start-Process pwsh -ArgumentList '-File scripts\dev\sprint_merge.ps1'") 'Start-Process'
$x = Items "Get-Content $sm"; Assert 'Lesen: Get-Content' ($x.Count -eq 0)
$x = Items "Select-String -Path x sprint_merge.ps1; git log -- scripts/dev/sprint_merge.ps1"; Assert 'Lesen: Select-String und git log' ($x.Count -eq 0)
$x = Items "`$s = '.\scripts\x.ps1'; & `$s"; Assert 'Aufruf ueber Variable ohne den Namen' ($x.Count -eq 0)
$x = Items '.\scripts\dev\sprint_merge_check.ps1 -Sprint s13 -Paket d2 -Zweig feat/ui'; Assert 'Gegenprobe: ein anderes Skript am Anfang' ($x.Count -eq 0)
# Weitere Shells und Hueller: der Text einer Shell wird nachgelesen; was weder Aufruf noch Lesen ist, bleibt gesperrt.
$enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("& $sm -Sprint s13 -Package d2"))
foreach ($c in @("pwsh -Command `"& $sm -Sprint s13 -Package d2`"", "pwsh -NoProfile -c `"$sm -Sprint s13 -Package d2`"", "powershell -EncodedCommand $enc",   # ps-edition: muster
        "pwsh -enc $enc", "cmd /c $sm -Sprint s13 -Package d2", "bash -c `"pwsh -File scripts/dev/sprint_merge.ps1 -Sprint s13 -Package d2`"",
        "Write-Output `"`$($sm -Sprint s13 -Package d2)`"")) {
    $it = @(Items $c)
    Assert "Shell-Text nachgelesen: $($c.Substring(0, [Math]::Min(40, $c.Length)))" ($it.Count -eq 1 -and $it[0].Target -eq 'integ/s13-g1' -and $it[0].Rev -eq 'feat/ui')
}
foreach ($c in @('pwsh -EncodedCommand !!nicht-lesbar!!', "Invoke-Command -ScriptBlock { $sm -Sprint s13 -Package d2 }", "Start-Job { & $sm -Sprint s13 -Package d2 }",
        "if (`$true) { $sm -Sprint s13 -Package d2 }", "Get-Item x | ForEach-Object { $sm -Sprint s13 -Package d2 }", "Get-Content ($sm -Sprint s13 -Package d2)",
        "`$p = '$sm'; pwsh -File `$p -Sprint s13 -Package d2", "`$t = Get-Content -Raw $sm; [scriptblock]::Create(`$t).Invoke()",
        "Get-Item x | % { & '$sm' -Sprint s13 -Package d2 }", "node tool.js scripts\dev\sprint_merge.ps1", "Invoke-Item $sm",
        ".\scripts\dev\other.ps1 scripts\dev\sprint_merge.ps1")) {
    Blocks "offen, gesperrt: $($c.Substring(0, [Math]::Min(40, $c.Length)))" (Items $c) 'EINSPIEL-SPERRE'
}
foreach ($c in @("pwsh -c `"Get-Content $sm`"", "`$l = Get-Content $sm -Encoding utf8", "[IO.File]::ReadAllText((Resolve-Path $sm))",
        "Add-Content -Path notiz.md -Value `"sprint_merge.ps1 faehrt -Record selbst`"", "`$p = '$sm'; `$t = [IO.File]::ReadAllText(`$p); `$t = `$t.Replace('a', 'b')",
        "Write-Output `"Treffer sprint_merge.ps1: `$(@(`$hits).Count)`"", "wc -l < <(git show HEAD:scripts/dev/sprint_merge.ps1)",
        "@'`nfix: sprint_merge.ps1 runs the check itself`n'@ | Set-Content msg.txt", "Add-Content notiz.md sprint_merge.ps1",
        ".\scripts\dev\commit_checked.ps1 scripts/dev/sprint_merge.ps1", "& .\scripts\dev\commit_checked.ps1 scripts/dev/sprint_merge.ps1",
        "prek run --files scripts/dev/sprint_merge.ps1", ".\scripts\hook_path_lint.ps1 scripts/dev/sprint_merge.ps1", ".\scripts\comment_lint.ps1 $sm",
        "Set-Content $sm x", "x | Out-File $sm", "Copy-Item $sm C:\tmp\a.ps1", "Move-Item $sm C:\tmp\a.ps1", "Remove-Item $sm",
        "git add scripts/dev/sprint_merge.ps1; .\scripts\dev\commit_checked.ps1 -MessageFile C:\tmp\msg.txt")) {
    $x = Items $c; Assert "Text und Lesen frei: $($c.Substring(0, [Math]::Min(40, $c.Length)))" ($x.Count -eq 0)
}# R1 und R13 mit den Eintraegen des Skript-Aufrufs.
$ui = Items "$sm -Sprint s13 -Package d2"; $db = Items "$sm -Sprint s13 -Package d2 -Branch feat/db"
$approved.Remove("abnahme|$gUi")
Blocks 'R1: Oberflaeche ueber das Skript ohne Abnahme' (Test-MergeAbnahmeRule 'x' $onFeat $resolve $changed $has $cfiles $pr '' $ui) 'ABNAHME-SPERRE'
$approved["abnahme|$gUi"] = $true
Passes 'R1: mit Abnahme' (Test-MergeAbnahmeRule 'x' $onFeat $resolve $changed $has $cfiles $pr '' $ui)
$approved.Remove("abnahme|$gUi")
Blocks 'R1: Sperr-Text des Skript-Teils kommt durch' (Test-MergeAbnahmeRule 'x' $onFeat $resolve $changed $has $cfiles $pr '' 'EINSPIEL-SPERRE: x') 'EINSPIEL-SPERRE'
$ctx.Items = $db; $ctx.Runs = @()
Blocks 'R13: ueber das Skript ohne gruenen Lauf' (Green 'x' $onFeat) 'GRUEN-SPERRE'
$ctx.Runs = New-GreenRuns $gDb; $ctx.Record = $false
Blocks 'R13: gruen, ohne Beleg' (Green 'x' $onFeat) 'sprint_merge.ps1 -Sprint s13 -Package d2'
$ctx.Record = $true
Passes 'R13: gruen mit Beleg' (Green 'x' $onFeat)
$ctx.Contained = $true; $ctx.Record = $false
Blocks 'R13: Skript-Eintrag zaehlt nie als enthalten' (Green 'x' $onFeat) 'EINSPIEL-SPERRE'
$ctx.Contained = $false; $ctx.Record = $true; $ctx.Items = @()
$lead = 'lead-1'
Passes 'Rolle: Leitung ruft sprint_merge' (Test-SprintMergeRoleRule "$sm -Sprint s13 -Package d2" $lead $lead)
Blocks 'Rolle: Arbeits-Session' (Test-SprintMergeRoleRule "$sm -Sprint s13 -Package d2" 'work-1' $lead) 'Nur die angemeldete Sprint-Leitung'
Blocks 'Rolle: ohne bekannte Leitung' (Test-SprintMergeRoleRule "$sm -Sprint s13 -Package d2" $lead '') 'nicht eindeutig'
Blocks 'Rolle: Aufruf ueber Variable' (Test-SprintMergeRoleRule "`$x='$sm'; & `$x" 'work-1' $lead) 'EINSPIEL-SPERRE'
Passes 'Rolle: Lesen ist frei' (Test-SprintMergeRoleRule "Get-Content $sm" 'work-1' $lead)
# Beleg-Datei: Schreiben (Form) und Lesen an einer Adresse.
$recRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('merge_record_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    $h = '1' * 40
    $f = Get-MergeRecordPath $recRoot 's13' 'd2' $h
    New-Item -ItemType Directory -Force (Split-Path $f) | Out-Null
    [System.IO.File]::WriteAllText($f, (ConvertTo-MergeRecordText 's13' 'd2' 'feat/x' $h '2026-12-14T10:00:00Z' 'integ/a'))
    Assert 'Beleg: gefunden fuer genau sein Ziel integ/a' (Test-MergeRecord $recRoot $h 'integ/a')
    Assert 'Beleg: fuer integ/a gilt nicht fuer integ/b' (-not (Test-MergeRecord $recRoot $h 'integ/b'))
    Assert 'Beleg: Ziel wird nicht aus dem Sprint-Ordner gebaut (integ/s13 zaehlt nicht)' (-not (Test-MergeRecord $recRoot $h 'integ/s13'))
    Assert 'Beleg: anderes Ziel als integ zaehlt nicht' (-not (Test-MergeRecord $recRoot $h 'main'))
    Assert 'Beleg: leeres Ziel zaehlt nicht' (-not (Test-MergeRecord $recRoot $h ''))
    Assert 'Beleg: anderer Hash mit gleichen 12 Zeichen zaehlt nicht' (-not (Test-MergeRecord $recRoot ('1' * 12 + '2' * 28) 'integ/a'))
    Assert 'Beleg: kurzer Kopf zaehlt nicht' (-not (Test-MergeRecord $recRoot ('1' * 12) 'integ/a'))
    Assert 'Beleg: Ziel mit .. zaehlt nicht' (-not (Test-MergeRecord $recRoot $h 'integ/../a'))
    $f2 = Get-MergeRecordPath $recRoot 's14' 'e1' $h; New-Item -ItemType Directory -Force (Split-Path $f2) | Out-Null
    [System.IO.File]::WriteAllText($f2, (ConvertTo-MergeRecordText 's14' 'e1' 'feat/x' $h '2026-12-14T10:00:00Z' 'integ/b'))
    Assert 'Beleg: sucht ueber alle Sprint-Ordner, Ziel und Kopf entscheiden' ((Test-MergeRecord $recRoot $h 'integ/b') -and (Test-MergeRecord $recRoot $h 'integ/a'))
    Remove-Item -LiteralPath $f2 -Force
    $noTarget = (ConvertTo-MergeRecordText 's13' 'd2' 'feat/x' $h '2026-12-14T10:00:00Z' 'integ/a') -replace '(?m)^\s*"target":.*\r?\n', ''
    [System.IO.File]::WriteAllText($f, $noTarget)
    Assert 'Beleg: ohne Feld target zaehlt nicht' (-not (Test-MergeRecord $recRoot $h 'integ/a'))
    [System.IO.File]::WriteAllText($f, (ConvertTo-MergeRecordText 's13' 'd9' 'feat/x' $h '2026-12-14T10:00:00Z' 'integ/a'))
    Assert 'Beleg: Paket im Inhalt passt nicht zum Ordner' (-not (Test-MergeRecord $recRoot $h 'integ/a'))
    [System.IO.File]::WriteAllText($f, (ConvertTo-MergeRecordText 's99' 'd2' 'feat/x' $h '2026-12-14T10:00:00Z' 'integ/a'))
    Assert 'Beleg: Sprint im Inhalt passt nicht zum Ordner' (-not (Test-MergeRecord $recRoot $h 'integ/a'))
    [System.IO.File]::WriteAllText($f, '{ kaputt')
    Assert 'Beleg: kaputtes JSON zaehlt nicht' (-not (Test-MergeRecord $recRoot $h 'integ/a'))
    $threw = $false; try { ConvertTo-MergeRecordText 's13' 'd2' 'feat/x' $h 'z' '' } catch { $threw = $true }
    Assert 'Beleg-Text: ohne Ziel wird abgelehnt' $threw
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
    Invoke-SandboxGit @('branch', '-M', 'main'); Invoke-SandboxGit @('checkout', '-q', '-b', 'integ/s5')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/ui')
    Write-SandboxFile 'packages/demo/locales/de.json' "{}`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'text')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    $tip = (& git -C $sandbox rev-parse HEAD).Trim()
    Invoke-SandboxGit @('checkout', '-q', 'integ/s5')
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
    $script:fakeRuns = @()
    Blocks 'echter Merge mit Abnahme, aber ohne gruene Laeufe' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox) 'GRUEN-SPERRE'
    Passes 'echter Merge: schon enthaltener Stand (main) braucht keine Laeufe' (Invoke-RuleGuards 'git merge main' $sandbox 'local_a' $sandbox)
    $script:fakeRuns = New-GreenRuns $tip
    Blocks 'echter Merge mit Abnahme und gruenen Laeufen, ohne Beleg der Pruefung' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox) 'EINSPIEL-SPERRE'
    $rec = Get-MergeRecordPath $sandbox 's5' 'g1' $tip; New-Item -ItemType Directory -Force (Split-Path $rec) | Out-Null
    [System.IO.File]::WriteAllText($rec, (ConvertTo-MergeRecordText 's5' 'g1' 'feat/ui' $tip '2026-12-01T10:00:00Z' 'integ/s5'))
    Passes 'echter Merge mit Abnahme, gruenen Laeufen und Beleg' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox)
    $script:fakeFail = $true
    Blocks 'echter Merge, GitHub nicht erreichbar' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox) 'nicht abrufbar'
    $script:fakeFail = $false; $script:fakeRuns = @()
    & pwsh -NoProfile -File $writer -Art merge-ungeprueft -Ref feat/ui -MainRoot $sandbox -Wortlaut '  ' | Out-Null
    Assert 'merge-ungeprueft ohne Wortlaut abgelehnt' ($LASTEXITCODE -eq 1)
    & pwsh -NoProfile -File $writer -Art merge-ungeprueft -Ref feat/ui -MainRoot $sandbox -Wortlaut 'ja, ohne gruene Pruefung' -Datum '2026-12-01 10:00' | Out-Null
    Assert 'merge-ungeprueft geschrieben' ($LASTEXITCODE -eq 0 -and (Test-OwnerVermerk $sandbox 'merge-ungeprueft' $tip))
    Passes 'echter Merge mit Vermerk merge-ungeprueft' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox)
    Invoke-SandboxGit @('checkout', '-q', 'feat/ui')
    Write-SandboxFile 'packages/demo/locales/de.json' "{`"a`":1}`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'mehr text')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('checkout', '-q', 'integ/s5')
    Blocks 'neuer Stand braucht neue Abnahme' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox) 'ABNAHME-SPERRE'
    Blocks 'echter cherry-pick ohne Abnahme' (Invoke-RuleGuards 'git cherry-pick feat/ui' $sandbox 'local_a' $sandbox) 'ABNAHME-SPERRE'
    Invoke-SandboxGit @('checkout', '-q', 'main')
    Blocks 'echter Merge nach main: Dateiliste nicht lesbar ist nie frei' (Invoke-RuleGuards 'git merge gibts-nicht' $sandbox 'local_a' $sandbox) 'nicht lesbar'
    Invoke-SandboxGit @('checkout', '-q', 'integ/s5')
    & pwsh -NoProfile -File $writer -Art decke -Ref 'ohne-raute' -MainRoot $sandbox -Wortlaut 'ja' | Out-Null
    Assert 'decke ohne Datei#Eintrag abgelehnt' ($LASTEXITCODE -eq 1)
    Blocks 'echter Push main' (Invoke-RuleGuards 'git push origin main' $sandbox 'local_a' $sandbox) 'PUSH-SPERRE'
    Blocks 'echtes git merge --continue im Sammel-Zweig ohne offenen Merge' (Invoke-RuleGuards 'git merge --continue' $sandbox 'local_a' $sandbox) 'kein MERGE_HEAD'

    # Anmeldung der Leitung wie scripts/lib/sprint_start.ps1 (Register-SprintLead) sie schreibt.
    New-Item -ItemType Directory -Force -Path (Join-Path $sandbox '.claude\sprint') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\lead.json'), "{ `"id`": `"local_a`", `"sprint`": `"s5`", `"since`": `"2026-01-01T00:00:00Z`" }`n")
    Blocks 'echte Unter-Session' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_b' $sandbox) 'PUSH-SPERRE'
    Blocks 'echtes sprint_merge.ps1 durch eine andere Session' (Invoke-RuleGuards '.\scripts\dev\sprint_merge.ps1 -Sprint s5 -Package g1 -Branch feat/ui' $sandbox 'local_b' $sandbox) 'Nur die angemeldete Sprint-Leitung'
    Blocks 'echtes sprint_merge.ps1 der Leitung: ohne Register kein Ziel' (Invoke-RuleGuards '.\scripts\dev\sprint_merge.ps1 -Sprint s5 -Package g1 -Branch feat/ui' $sandbox 'local_a' $sandbox) 'Register von s5 nicht gefunden'
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\s5.json'), "{ `"pakete`": [] }`n")
    Blocks 'echtes sprint_merge.ps1 der Leitung: Register ohne integ_branch' (Invoke-RuleGuards '.\scripts\dev\sprint_merge.ps1 -Sprint s5 -Package g1 -Branch feat/ui' $sandbox 'local_a' $sandbox) 'sprint_integ_worktree.ps1 -Branch'
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\s5.json'), "{ `"integ_branch`": `"integ/s5`", `"pakete`": [] }`n")
    Blocks 'echtes sprint_merge.ps1 der Leitung: neuer Stand ohne Abnahme (R1 ueber das Skript)' (Invoke-RuleGuards '.\scripts\dev\sprint_merge.ps1 -Sprint s5 -Package g1 -Branch feat/ui' $sandbox 'local_a' $sandbox) 'ABNAHME-SPERRE'
    Blocks 'echte Leitung aus fremdem Ordner' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_a' $sandbox) 'lead-push'
    Passes 'echte Leitung aus lead-push' (Invoke-RuleGuards "git -C $(Join-Path $sandbox '.claude\worktrees\lead-push') push origin feat/ui" $sandbox 'local_a' $sandbox)
    # Uebergang (scripts/lib/session_role.ps1): die alte Leitungs-Datei allein zaehlt wie heute; widersprechen sich die Quellen, pusht niemand.
    Remove-Item -LiteralPath (Join-Path $sandbox '.claude\sprint\lead.json') -Force
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\lead_session.txt'), "local_a`n")
    Passes 'Leitung nur ueber die alte Datei, aus lead-push' (Invoke-RuleGuards "git -C $(Join-Path $sandbox '.claude\worktrees\lead-push') push origin feat/ui" $sandbox 'local_a' $sandbox)
    Blocks 'Leitung nur ueber die alte Datei, Unter-Session' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_b' $sandbox) 'PUSH-SPERRE'
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\lead.json'), "{ `"id`": `"local_c`", `"sprint`": `"s5`", `"since`": `"2026-01-01T00:00:00Z`" }`n")
    Blocks 'Quellen widersprechen sich: auch die alte Leitung pusht nicht' (Invoke-RuleGuards "git -C $(Join-Path $sandbox '.claude\worktrees\lead-push') push origin feat/ui" $sandbox 'local_a' $sandbox) 'nicht eindeutig'
    Blocks 'Quellen widersprechen sich: auch die neue Leitung pusht nicht' (Invoke-RuleGuards "git -C $(Join-Path $sandbox '.claude\worktrees\lead-push') push origin feat/ui" $sandbox 'local_c' $sandbox) 'nicht eindeutig'
    Remove-Item -LiteralPath (Join-Path $sandbox '.claude\lead_session.txt') -Force
} finally {
    if (Test-Path $sandbox) { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }
}

Write-Host '(7b) Ordner des Befehls: Merge im Worktree eines Sammel-Branchs'
$prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
Clear-GitEnvironment
$sb2 = Join-Path ([System.IO.Path]::GetTempPath()) ("rule_guards_wt_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    New-Item -ItemType Directory -Force -Path $sb2 | Out-Null
    $sandbox = $sb2   # Invoke-SandboxGit/Write-SandboxFile arbeiten in $sandbox des Aufrufers
    Initialize-GitSandbox $sb2
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    Write-SandboxFile 'README.md' "x`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'base')
    Invoke-SandboxGit @('branch', '-M', 'main'); Invoke-SandboxGit @('checkout', '-q', '-b', 'integ/s5')
    Write-SandboxFile 'packages/demo/locales/de.json' "{}`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'ui, schon abgenommen')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/x')
    Write-SandboxFile 'scripts/x.ps1' "x`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'nur Skript')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('checkout', '-q', 'integ/s5'); Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/y')
    Write-SandboxFile 'packages/demo/locales/fr.json' "{}`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'neue UI-Datei')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('checkout', '-q', 'main')
    $wt = Join-Path $sb2 '.claude\worktrees\integ-s5'
    Invoke-SandboxGit @('worktree', 'add', '-q', $wt, 'integ/s5')
    $tipX = (& git -C $sb2 rev-parse feat/x).Trim()
    $script:fakeRuns = New-GreenRuns $tipX
    $recX = Get-MergeRecordPath $sb2 's5' 'g1' $tipX; New-Item -ItemType Directory -Force (Split-Path $recX) | Out-Null
    [System.IO.File]::WriteAllText($recX, (ConvertTo-MergeRecordText 's5' 'g1' 'feat/x' $tipX '2026-12-01T10:00:00Z' 'integ/s5'))
    Passes 'Set-Location in den Worktree, Merge ohne neue UI-Datei: still' (Invoke-RuleGuards "Set-Location $wt; git merge --no-ff feat/x" $sb2 'local_a' $sb2)
    Passes 'cd in den Worktree, Merge ohne neue UI-Datei: still' (Invoke-RuleGuards "cd $wt && git merge --no-ff feat/x" $sb2 'local_a' $sb2)
    Passes 'git -C Worktree, Merge ohne neue UI-Datei: still' (Invoke-RuleGuards "git -C $wt merge --no-ff feat/x" $sb2 'local_a' $sb2)
    Passes 'Session-Ordner ist der Worktree selbst: still' (Invoke-RuleGuards 'git merge --no-ff feat/x' $wt 'local_a' $sb2)
    Blocks 'dasselbe in main (kein Ordnerwechsel): geerbte UI-Datei zaehlt, bleibt gesperrt' (Invoke-RuleGuards 'git merge --no-ff feat/x' $sb2 'local_a' $sb2) 'ABNAHME-SPERRE'
    Blocks 'Worktree: eine echte neue UI-Datei blockt weiter' (Invoke-RuleGuards "Set-Location $wt; git merge --no-ff feat/y" $sb2 'local_a' $sb2) 'ABNAHME-SPERRE'
    Blocks 'git -C Worktree: eine echte neue UI-Datei blockt weiter' (Invoke-RuleGuards "git -C $wt merge --no-ff feat/y" $sb2 'local_a' $sb2) 'ABNAHME-SPERRE'
    Blocks 'Ordner, den es nicht gibt: Standard (Arbeitsordner), nicht weniger streng' (Invoke-RuleGuards "Set-Location $(Join-Path $sb2 'gibt-es-nicht'); git merge --no-ff feat/x" $sb2 'local_a' $sb2) 'ABNAHME-SPERRE'
    $script:fakeRuns = @()
    Blocks 'Worktree-Merge ohne gruene Laeufe: GRUEN-SPERRE gilt weiter (Ziel integ)' (Invoke-RuleGuards "Set-Location $wt; git merge --no-ff feat/x" $sb2 'local_a' $sb2) 'GRUEN-SPERRE'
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

Set-FakePr '12' 'integ/s5' $h40 @('docs/site/content/x.md', 'scripts/y.ps1')  # lint-ignore: erfundene Pfade
$i = Get-Pr '12'
Assert 'vollstaendige Antwort: Ziel, Kopf-Hash, Dateien' ($i -and $i.Base -eq 'integ/s5' -and $i.HeadOid -eq $h40 -and @($i.Files).Count -eq 2 -and $i.Files[0] -eq 'docs/site/content/x.md')  # lint-ignore: erfundene Pfade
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
    Set-FakePr '12' 'integ/s5' $h40 @('packages/demo/locales/de.json')  # lint-ignore: erfundener Pfad
    Blocks 'UI-Datei nach integ ohne Vermerk: ABNAHME-SPERRE wie bisher' (Invoke-RuleGuards 'gh pr merge 12' $sb3 'local_a' $sb3) 'ABNAHME-SPERRE'
    Blocks 'ohne Nummer: gesperrt (nicht pruefbar)' (Invoke-RuleGuards 'gh pr merge --auto' $sb3 'local_a' $sb3) 'nicht pruefbar'
    # R13 getrennt: Invoke-RuleGuards bricht nach der Abnahme-Regel ab, die Gruen-Regel braucht ein eigenes PrInfo ueber dieselbe Funktion
    $script:fakeApi = @{ }
    $prReal = { param($sel) Get-PullRequestInfo $sel -Slug $slug7c }
    $branchOf = { 'feat/x' }; $resolveOf = { param($rev) $null }; $hasNone = { param($a, $r) $false }
    Blocks 'Gruen-Sperre: Abruf scheitert -> nicht pruefbar' (Test-IntegGreenRule 'gh pr merge 12' $branchOf $resolveOf $hasNone { @() } { param($r) @() } $prReal { $false } $sb3) 'nicht pruefbar'
    Set-FakePr '12' 'integ/s5' $h40 @('scripts/y.ps1')  # lint-ignore: erfundener Pfad
    $script:fakeRuns = @()
    Blocks 'Gruen-Sperre: Daten gelesen, kein gruener ci-Lauf -> GRUEN-SPERRE' (Test-IntegGreenRule 'gh pr merge 12' $branchOf $resolveOf $hasNone { @() } { param($r) @() } $prReal { $false } $sb3) 'GRUEN-SPERRE'
} finally {
    $env:PATH = $prevPath
    if (Test-Path $sb3) { Remove-Item -Recurse -Force $sb3 -ErrorAction SilentlyContinue }
}
$codeLines = @([System.IO.File]::ReadAllLines((Join-Path $PSScriptRoot '..\lib\rule_guards.ps1')) | Where-Object { $_ -notmatch '^\s*#' })
Assert 'rule_guards.ps1 ruft kein gh (nur das Wort der Befehls-Erkennung)' (-not @($codeLines | Where-Object { $_ -match '&\s*gh\b' }).Count)

Write-Host ''
Write-Host "rule_guards_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
