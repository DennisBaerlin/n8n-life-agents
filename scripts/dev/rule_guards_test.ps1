#Requires -Version 5.1
# rule_guards_test.ps1 -- Sperren aus scripts/lib/rule_guards.ps1 und Vermerke aus scripts/lib/owner_vermerk.ps1: jede Regel
# sperrt ihren Fall und laesst die Gegenprobe durch. Pruef-Funktionen mit Attrappen-Abfragen, Invoke-RuleGuards und
# scripts/dev/owner_vermerk.ps1 gegen ein Wegwerf-Repo. Kein Docker, kein Netz.
# Usage: .\scripts\dev\rule_guards_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\rule_guards.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')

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
Passes 'SKIP ohne git commit/push' (Test-NoVerifyRule 'SKIP=x git status')
Passes 'normaler Commit' (Test-NoVerifyRule 'git commit -F msg.txt')
Passes 'Nachricht mit -n als Wert' (Test-NoVerifyRule 'git commit -m -nightly')
Passes 'Nachricht in Anfuehrungszeichen' (Test-NoVerifyRule 'git commit -m "kein --no-verify mehr"')
Passes 'push -n ist Probelauf' (Test-NoVerifyRule 'git push -n origin feat/x')
Passes 'Text ohne git' (Test-NoVerifyRule 'Write-Host "--no-verify ist gesperrt"')

Write-Host '(3) Unter-Sessions pushen nie'
Blocks 'Unter-Session git push' (Test-SubSessionPushRule 'git push origin feat/x' 'local_b' 'local_a') 'PUSH-SPERRE'
Blocks 'Unter-Session push_branch' (Test-SubSessionPushRule '.\scripts\dev\push_branch.ps1 -Branch feat/x' 'local_b' 'local_a') 'PUSH-SPERRE'
Passes 'Leitung pusht' (Test-SubSessionPushRule 'git push origin feat/x' 'local_a' 'local_a')
Passes 'ohne Leitungs-Datei offen' (Test-SubSessionPushRule 'git push origin feat/x' 'local_b' $null)
Passes 'ohne Kennung offen' (Test-SubSessionPushRule 'git push origin feat/x' $null 'local_a')
Passes 'Unter-Session ohne Push' (Test-SubSessionPushRule 'git status' 'local_b' 'local_a')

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
Passes 'Merge ohne Oberflaeche' (Test-MergeAbnahmeRule 'git merge feat/db' $onInteg $resolve $changed $has)
Passes 'Merge in Arbeits-Branch' (Test-MergeAbnahmeRule 'git merge feat/ui' $onFeat $resolve $changed $has)
Passes 'merge --abort' (Test-MergeAbnahmeRule 'git merge --abort' $onInteg $resolve $changed $has)
$approved["abnahme|$('e' * 40)"] = $true
Passes 'Merge mit Abnahme' (Test-MergeAbnahmeRule 'git merge feat/ui' $onInteg $resolve $changed $has)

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
$prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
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
    & powershell.exe -NoProfile -File $writer -Art abnahme -Ref feat/ui -MainRoot $sandbox -Wortlaut '  ' | Out-Null
    Assert 'Vermerk ohne Wortlaut abgelehnt' ($LASTEXITCODE -eq 1)
    Assert 'kein Vermerk geschrieben' (-not (Test-OwnerVermerk $sandbox 'abnahme' $tip))
    & powershell.exe -NoProfile -File $writer -Art abnahme -Ref feat/x-gibts-nicht -MainRoot $sandbox -Wortlaut 'ja' | Out-Null
    Assert 'unbekannter Branch abgelehnt' ($LASTEXITCODE -eq 1)
    & powershell.exe -NoProfile -File $writer -Art abnahme -Ref feat/ui -MainRoot $sandbox -Wortlaut 'ja, so mergen' -Datum '2026-12-01 10:00' | Out-Null
    Assert 'Vermerk geschrieben' ($LASTEXITCODE -eq 0 -and (Test-OwnerVermerk $sandbox 'abnahme' $tip))
    Passes 'echter Merge mit Vermerk' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox)
    Invoke-SandboxGit @('checkout', '-q', 'feat/ui')
    Write-SandboxFile 'packages/demo/locales/de.json' "{`"a`":1}`n"; Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'mehr text')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('checkout', '-q', 'integ/s5')
    Blocks 'neuer Stand braucht neue Abnahme' (Invoke-RuleGuards 'git merge feat/ui' $sandbox 'local_a' $sandbox) 'ABNAHME-SPERRE'
    Blocks 'echter cherry-pick ohne Abnahme' (Invoke-RuleGuards 'git cherry-pick feat/ui' $sandbox 'local_a' $sandbox) 'ABNAHME-SPERRE'
    & powershell.exe -NoProfile -File $writer -Art decke -Ref 'ohne-raute' -MainRoot $sandbox -Wortlaut 'ja' | Out-Null
    Assert 'decke ohne Datei#Eintrag abgelehnt' ($LASTEXITCODE -eq 1)
    Blocks 'echter Push main' (Invoke-RuleGuards 'git push origin main' $sandbox 'local_a' $sandbox) 'PUSH-SPERRE'

    New-Item -ItemType Directory -Force -Path (Join-Path $sandbox '.claude') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\lead_session.txt'), "local_a`n")
    Blocks 'echte Unter-Session' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_b' $sandbox) 'PUSH-SPERRE'
    Blocks 'echte Leitung aus fremdem Ordner' (Invoke-RuleGuards 'git push origin feat/ui' $sandbox 'local_a' $sandbox) 'lead-push'
    Passes 'echte Leitung aus lead-push' (Invoke-RuleGuards "git -C $(Join-Path $sandbox '.claude\worktrees\lead-push') push origin feat/ui" $sandbox 'local_a' $sandbox)
} finally {
    $ErrorActionPreference = $prevEap
    if (Test-Path $sandbox) { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host "rule_guards_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
