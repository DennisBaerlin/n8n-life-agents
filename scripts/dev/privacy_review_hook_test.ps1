#Requires -Version 7.6
# Test der Sperre vor jedem Push: .claude/hooks/dev_cycle_guard.ps1 (wie Claude Code, JSON auf stdin), scripts/privacy_outgoing.ps1 und
# scripts/privacy_review_stamp.ps1, alle als Kopie in einem Wegwerf-Repo mit Wegwerf-Remote. Kein Substrat, keine Kosten, kein Netz.
# Alle Werte sind erfunden. prek startet ihn, sobald eine der Dateien sich aendert. Mit prek (Resolve-Prek) zusaetzlich der echte
# Release-Ablauf per git push gegen das Wegwerf-Remote; ohne prek entfaellt dieser Teil (skip).
# Der Hook laeuft wie in settings.json ueber .claude/hooks/guard_gate.sh und lib/guard_dispatch.ps1 (Pflicht-Nachweis:
# kein Sperr-Fall faellt am Tor durch; scripts/lib/hook_runner.ps1, braucht Git-Bash). HOOK_VIA_GATE=0: direkt.
# Usage:  .\scripts\dev\privacy_review_hook_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$u8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
Clear-GitEnvironment
Set-HookTestContainerEnv
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$id = [guid]::NewGuid().ToString('N').Substring(0, 12)
$sandbox = Join-Path $env:TEMP "privrev_hook_$id"
$bare = Join-Path $env:TEMP "privrev_remote_$id"
New-Item -ItemType Directory -Force $sandbox, $bare | Out-Null
$failed = 0

function New-SandboxCommit([string]$Message, [string]$Line = $Message) {
    Add-Content -LiteralPath (Join-Path $sandbox 'doc.txt') -Value $Line -Encoding UTF8
    Invoke-SandboxGit @('add', '-A')
    Invoke-SandboxGit @('commit', '-q', '-m', $Message)
}
Initialize-GitSandbox $sandbox
Invoke-SandboxGit @('init', '-q', '--bare', '-b', 'main', $bare)
New-Item -ItemType Directory -Force (Join-Path $sandbox '.claude\hooks'), (Join-Path $sandbox 'scripts') | Out-Null
Copy-HookSet (Join-Path $sandbox '.claude\hooks') @('dev_cycle_guard.ps1')
foreach ($name in 'privacy_lint.ps1', 'owner_fact_lint.ps1', 'privacy_outgoing.ps1', 'privacy_review_stamp.ps1', 'release_pin_guard.ps1', 'main_push_guard.ps1',
    'ratchet_guard.ps1', 'lib\ratchet.ps1', 'lib\owner_vermerk.ps1', 'lib\owner_machine.ps1', 'lib\ui_text_review.ps1', 'lib\release_images.ps1', 'lib\ci_wait.ps1', 'lib\main_push.ps1', 'lib\git_names.ps1', 'lib\github_runs.ps1', 'lib\github_app.ps1', 'lib\lint_allowlist.ps1', 'build\privacy_lint_allowlist.json') {
    $dst = Join-Path $sandbox "scripts\$name"
    New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
    Copy-Item (Join-Path $repo "scripts\$name") $dst
}
Write-SandboxFile '.gitignore' ".local/`n.env`n.claude/owner_grant.txt`n"
Write-SandboxFile '.env' "OWNER_CHAT_ID=12345678`n"
Write-SandboxFile '.local\privacy_denylist.txt' "Zauberwort`n"
Write-SandboxFile 'doc.txt' "eins`n"
Invoke-SandboxGit @('add', '-A')
Invoke-SandboxGit @('commit', '-q', '-m', 'eins')
# Release-Tags (v*) prueft der Hook auch auf den master-Image-Pin (eigener Test release_pin_guard_test.ps1): hier passt er immer.
$composeRel = 'provisioning\compose\compose.yml'
Write-SandboxFile $composeRel "x-images:`n  master: &img_master `${LA_MASTER_IMAGE:?LA_MASTER_IMAGE fehlt (kein Release-Pin)}`n"
Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'compose')
Write-SandboxFile $composeRel "x-images:`n  master: &img_master `${LA_MASTER_IMAGE:-ghcr.io/beispiel/repo/master@sha256:$('ab' * 32)}`n"
Invoke-SandboxGit @('commit', '-q', '-am', 'pin')
Invoke-SandboxGit @('remote', 'add', 'origin', $bare)
$hook = Join-Path $sandbox '.claude\hooks\dev_cycle_guard.ps1'
$outgoing = Join-Path $sandbox 'scripts\privacy_outgoing.ps1'
$stampDir = Join-Path $sandbox '.local\privacy_review_stamps'

function Get-HookOutput([string]$Command) {
    $payload = @{ tool_name = 'Bash'; tool_input = @{ command = $Command }; cwd = $sandbox } | ConvertTo-Json -Compress -Depth 5
    $out = Invoke-HookProcess -Hook $hook -Payload $payload -Tool 'Bash' -WorkingDirectory $sandbox
    return $out
}
function Test-Denied([string]$Command) {
    return (Get-HookOutput $Command) -match '"permissionDecision":"deny"'
}
function Assert-Case([string]$Name, [bool]$ExpectDeny, [string]$Command) {
    $denied = Test-Denied $Command
    if ($denied -eq $ExpectDeny) { Write-Host "  [PASS] $Name" }
    else { Write-Host "  [FAIL] $Name (erwartet deny=$ExpectDeny, got $denied)" -ForegroundColor Red; $script:failed++ }
}
function Assert-True([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name" -ForegroundColor Red; $script:failed++ }
}
# Ruft privacy_outgoing.ps1 als eigenen Prozess; liefert Exit-Code und Hash.
function Invoke-Outgoing([string[]]$ScriptArgs = @(), [hashtable]$Environment = @{}) {
    foreach ($k in $Environment.Keys) { Set-Item "Env:$k" $Environment[$k] }
    try {
        $out = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $outgoing @ScriptArgs)
        $code = $LASTEXITCODE
    } finally {
        foreach ($k in $Environment.Keys) { Set-Item "Env:$k" $null }
    }
    @{ code = $code; hash = [string](@($out | Where-Object { $_ -match '^[0-9a-f]{64}$' }) | Select-Object -Last 1) }
}
# Setzt einen Stempel direkt, mit denselben Feldern wie das Stempel-Skript (dessen Pruefungen von Baum und Lint haben unten eigene Faelle).
function Add-Stamp([string[]]$ScriptArgs) {
    $line = [string](@(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $outgoing @ScriptArgs -Manifest) | Where-Object { $_ -match '^\{' } | Select-Object -Last 1)
    if (-not $line) { throw 'kein Hash' }
    $m = $line | ConvertFrom-Json
    New-Item -ItemType Directory -Force $stampDir | Out-Null
    $body = @{ hash = $m.hash; commits = @($m.commits); header = @($m.header) } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText((Join-Path $stampDir "$($m.hash).json"), $body, $u8)
}
# Schreibt den Pruef-Text; ein Fehler darf nie als leerer oder alter Text durchgehen.
function Get-ReviewText([string]$Source, [string]$File) {
    if (Test-Path -LiteralPath $File) { Remove-Item -LiteralPath $File }
    $r = Invoke-Outgoing @('-Ref', $Source, '-OutFile', $File)
    if ($r.code -ne 0 -or -not $r.hash) { throw "Pruef-Text nicht erzeugt (Exit $($r.code))" }
    [System.IO.File]::ReadAllText($File, $u8)
}
$publish = 'git ' + 'push origin'
$publishBare = 'git ' + 'push'

Write-Host 'Ohne Stempel:'
Assert-Case 'Neuer Stand gesperrt'           $true  "$publish main"
Assert-Case 'Ohne Refspec gesperrt'          $true  $publishBare
Assert-Case 'Mit -u gesperrt'                $true  "git push -u origin main"
Assert-Case 'Mit -c davor gesperrt'          $true  "git -c x=1 push origin main"
Assert-Case 'Im zweiten Befehl gesperrt'     $true  "git status; $publish main"
Assert-Case 'Text in Argument frei'          $false "git log --grep `"$publish main`""
Assert-Case 'Ref loeschen frei'              $false "$publish --delete altes"
Assert-Case 'Ziel loeschen frei'             $false "$publish :altes"
Assert-Case 'Unbekannter Stand gesperrt'     $true  "$publish gibtsnicht"

Write-Host 'Stempel gilt genau fuer einen Stand:'
Add-Stamp @('-Ref', 'main')
Assert-Case 'Gestempelter Stand frei'        $false "$publish main"
Assert-Case 'Ohne Refspec gleicher Stempel'  $false $publishBare
# Ein Hook-'ask' wird in der Desktop-App zur Genehmigung des Owners; ein freier Push kommt ohne Rueckfrage durch.
Assert-True 'Gestempelter Stand ohne Rueckfrage' ((Get-HookOutput "$publish main") -notmatch '"permissionDecision":"ask"')
Assert-Case 'Anderer Zielname gesperrt'      $true  "$publish main:refs/heads/anders"
New-SandboxCommit 'zwei'
Assert-Case 'Neuer Commit gesperrt'          $true  "$publish main"
Add-Stamp @('-Ref', 'main')
Assert-Case 'Neu gestempelt frei'            $false "$publish main"
Invoke-SandboxGit @('commit', '-q', '--amend', '-m', 'zwei anders')
Assert-Case 'Geaenderter Commit-Text gesperrt' $true "$publish main"
Remove-Item $stampDir -Recurse -Force

Write-Host 'Lint bleibt davor:'
Add-Stamp @('-Ref', 'main', '-DestRef', 'zauberwort')
Assert-Case 'Stempel ersetzt das Lint nicht'  $true  "$publish main:zauberwort"

Write-Host 'Nur Unbekanntes ist ausgehend:'
Invoke-SandboxGit @('push', '-q', 'origin', 'main')
Assert-Case 'Nichts ausgehend: frei'          $false "$publish main"
Assert-True 'Nichts ausgehend: kein Hash'     (-not (Invoke-Outgoing @('-Ref', 'main')).hash)
Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/a')
Assert-Case 'Nur neuer Branch-Name gesperrt'  $true  "$publish feat/a"
New-SandboxCommit 'hin' 'Zeile-hin'
$before = Get-Content -LiteralPath (Join-Path $sandbox 'doc.txt') -Encoding UTF8 | Where-Object { $_ -ne 'Zeile-hin' }
[System.IO.File]::WriteAllLines((Join-Path $sandbox 'doc.txt'), [string[]]$before, $u8)
Invoke-SandboxGit @('add', '-A')
Invoke-SandboxGit @('commit', '-q', '-m', 'weg')
$text = Join-Path $sandbox '.local\outgoing.txt'
$content = Get-ReviewText 'feat/a' $text
Assert-True 'Text zeigt die wieder geloeschte Zeile' ($content -match '\+Zeile-hin')
Assert-True 'Text zeigt beide Commit-Texte'   (($content -match 'hin') -and ($content -match 'weg'))
Assert-True 'Text zeigt den neuen Branch-Namen' ($content -match 'Branch-Name: feat/a')
Assert-True 'Text ohne Bekanntes vom Remote'  ($content -notmatch 'zwei anders')
Invoke-SandboxGit @('checkout', '-q', 'main')
New-SandboxCommit 'auf-main' 'Zeile-main'
Invoke-SandboxGit @('push', '-q', 'origin', 'main')
Invoke-SandboxGit @('checkout', '-q', 'feat/a')
Invoke-SandboxGit @('merge', '-q', '--no-edit', '-X', 'theirs', 'main')
$content = Get-ReviewText 'feat/a' $text
Assert-True 'Merge: Commit von main nicht erneut im Text' ($content -notmatch '(?m)^auf-main$')
Assert-True 'Merge: eigene Commits weiter im Text' ($content -match '\+Zeile-hin')
Write-SandboxFile 'docs\fn_catalog.md' "Generiert-Inhalt`n"
Write-SandboxFile 'packages\x\workflows\a.json' "Generiert-Workflow`n"
Write-SandboxFile 'packages\x\build\workflows\tools\a.ps1' "Quelle-Workflow`n"
Invoke-SandboxGit @('add', '-A')
Invoke-SandboxGit @('commit', '-q', '-m', 'nur-generiert')
$content = Get-ReviewText 'feat/a' $text
$withGenerated = (Invoke-Outgoing @('-Ref', 'feat/a')).hash
Assert-True 'Generierte Datei nicht im Text'  ($content -notmatch 'Generiert-Inhalt')
Assert-True 'Generierter Workflow nicht im Text' ($content -notmatch 'Generiert-Workflow')
Assert-True 'Quelle unter build/workflows im Text' ($content -match 'Quelle-Workflow')
Assert-True 'Commit-Text trotzdem im Text'    ($content -match 'nur-generiert')
Write-SandboxFile 'docs\fn_catalog.md' "Generiert-Inhalt2`n"
Invoke-SandboxGit @('add', '-A')
Invoke-SandboxGit @('commit', '-q', '--amend', '-m', 'nur-generiert')
Assert-True 'Hash deckt generierte Dateien ab' ((Invoke-Outgoing @('-Ref', 'feat/a')).hash -ne $withGenerated)
Invoke-SandboxGit @('checkout', '-q', 'main')

Write-Host 'Tags:'
Invoke-SandboxGit @('tag', '-a', 'v1.0.0', '-m', 'Text-eins')
Assert-Case 'Tag-Push gesperrt'               $true  "$publish v1.0.0"
Add-Stamp @('-Ref', 'v1.0.0')
$tagTip = [string](& git -C $sandbox rev-parse 'v1.0.0^{commit}')
Assert-True 'Tag-Stempel: Ref als Tag-Name = Commit-Hash mit -DestRef' ((Invoke-Outgoing @('-Ref', 'v1.0.0')).hash -eq (Invoke-Outgoing @('-Ref', $tagTip, '-DestRef', 'v1.0.0')).hash)
Assert-Case 'Tag-Push gestempelt frei'        $false "$publish v1.0.0"
Assert-True 'Tag-Text im Pruef-Text'          ((Get-ReviewText 'v1.0.0' $text) -match 'Text-eins')
Invoke-SandboxGit @('tag', '-f', '-a', 'v1.0.0', '-m', 'Text-zwei')
Assert-Case 'Anderer Tag-Text gesperrt'       $true  "$publish v1.0.0"
Assert-Case 'Tag bleibt lokal: Branch-Push frei' $false "$publish main"
Assert-Case 'Mit --tags gesperrt'             $true  "$publish main --tags"
Add-Stamp @('-Ref', 'main', '-AllTags')
Assert-Case 'Mit --tags gestempelt frei'      $false "$publish main --tags"

Write-Host 'gh release create:'
Remove-Item $stampDir -Recurse -Force
Assert-Case 'Unbekannter Tag gesperrt'        $true  'gh release create v9.9.9'
Assert-Case 'Lokaler Tag gesperrt'            $true  'gh release create v1.0.0'
Invoke-SandboxGit @('push', '-q', 'origin', 'v1.0.0')
Assert-Case 'Tag und Commits oeffentlich: frei' $false 'gh release create v1.0.0'
Assert-Case 'gh release view frei'            $false 'gh release view v1.0.0'

Write-Host 'Push nur mit eigenen Test-Containern:'
$noEnv = @{ N8NTEST_CONTAINER = ''; N8NTEST_PORT = ''; DBTEST_CONTAINER = ''; DBTEST_PG_PORT = '' }
function Get-ContainerVerdict([string]$Command) {
    $p = @{ tool_name = 'Bash'; tool_input = @{ command = $Command }; cwd = $sandbox } | ConvertTo-Json -Compress -Depth 5
    $out = Invoke-HookProcess -Hook $hook -Payload $p -Tool 'Bash' -Env $noEnv -WorkingDirectory $sandbox
    if ($out -match '"permissionDecision":"deny"' -and $out -match 'TEST-CONTAINER') { return 'container' }
    return 'anders'
}
$psVars = "`$env:N8NTEST_CONTAINER = 'a'; `$env:N8NTEST_PORT = '1'; `$env:DBTEST_CONTAINER = 'b'; `$env:DBTEST_PG_PORT = '2'"
foreach ($c in @(@('ohne Variablen gesperrt', 'container', 'git push origin feat/a'),
                 @('git -C ohne Variablen gesperrt', 'container', "git -C $sandbox push origin HEAD"),
                 @('drei von vier gesperrt', 'container', "`$env:N8NTEST_CONTAINER = 'a'; `$env:N8NTEST_PORT = '1'; `$env:DBTEST_CONTAINER = 'b'; git push origin feat/a"),
                 @('Name nur im Text gesperrt', 'container', 'git push origin feat/a  # N8NTEST_CONTAINER N8NTEST_PORT DBTEST_CONTAINER DBTEST_PG_PORT'),
                 @('leere Werte gesperrt', 'container', "`$env:N8NTEST_CONTAINER = ''; `$env:N8NTEST_PORT = ''; `$env:DBTEST_CONTAINER = ''; `$env:DBTEST_PG_PORT = ''; git push origin feat/a"),
                 @('Bash leere Werte gesperrt', 'container', "N8NTEST_CONTAINER='' N8NTEST_PORT='' DBTEST_CONTAINER='' DBTEST_PG_PORT='' git push origin feat/a"),
                 @('$null gesperrt', 'container', "`$env:N8NTEST_CONTAINER = `$null; `$env:N8NTEST_PORT = '1'; `$env:DBTEST_CONTAINER = 'b'; `$env:DBTEST_PG_PORT = '2'; git push origin feat/a"),
                 @('Loesch-Push frei', 'anders', 'git push origin --delete feat/alt'),
                 @('Loesch-Push mit :ziel frei', 'anders', 'git push origin :feat/alt'),
                 @('PowerShell-Zuweisungen frei', 'anders', "$psVars; git push origin feat/a"),
                 @('Bash-Praefix frei', 'anders', 'N8NTEST_CONTAINER=a N8NTEST_PORT=1 DBTEST_CONTAINER=b DBTEST_PG_PORT=2 git push origin feat/a'),
                 @('ohne Push frei', 'anders', 'git status'))) {
    $v = Get-ContainerVerdict $c[2]
    Assert-True "Container: $($c[0])" ($v -eq $c[1])
}
Assert-True 'Container: geerbte Umgebung genuegt' (-not ((Invoke-HookProcess -Hook $hook -Payload (@{ tool_name = 'Bash'; tool_input = @{ command = 'git push origin feat/a' }; cwd = $sandbox } | ConvertTo-Json -Compress) -Tool 'Bash' -WorkingDirectory $sandbox) -match 'TEST-CONTAINER'))

Write-Host 'Pruefstempel nur ueber sein Skript:'
Assert-Case 'Stempel per Umleitung'           $true  "echo {} > .local/privacy_review_stamps/$('a' * 64).json"
Assert-Case 'Stempel per Copy-Item'           $true  'Copy-Item x.json .local\PRIVACY_REVIEW_STAMPS\'
Assert-Case 'Stempel-Ordner lesen'            $true  'ls .local/privacy_review_stamps'
Assert-Case 'Laien-Stempel per Umleitung'     $true  'echo {} > .local/ui_text_review_stamps/abc.json'
Assert-Case 'Stempel per Glob'                $true  'cp /tmp/x.json .local/privacy_review_stamp*/'
Assert-Case 'Stempel per zusammengesetztem Namen' $true "Copy-Item x.json (Join-Path .local ('privacy_review_' + 'stamps'))"
Assert-Case 'Schreiben nach .local mit Platzhalter' $true 'cp x.json .local/priv*/a.json'
Assert-Case 'Schreiben nach .local mit Variable'  $true "Copy-Item x.json `"`$root\.local\`$d\a.json`""
Assert-Case '.local lesen mit Platzhalter frei'   $false 'ls .local/*.md'
Assert-Case 'Datenschutz-Hook-Test frei'      $false '.\scripts\dev\privacy_review_hook_test.ps1'
Assert-Case 'Kurzname per Umleitung'          $true  'echo {} > .local/PRIVAC~1/a.json'
Assert-Case 'Stempel-Skript in Commit-Message frei' $false 'git commit -m "fix privacy_review_stamp args"'
Assert-Case '.local schreiben, $ anderswo frei' $false "Add-Content .local\BACKLOG.md `"`$note`""
Assert-Case 'Umleitung nach .local mit $env frei' $false "`$env:DBTEST_CONTAINER = 'x'; .\scripts\db_test.ps1 > C:\r\.local\dbtest.log"
Assert-Case 'Join-Path auf .local mit Variable gesperrt' $true "Copy-Item x.json (Join-Path .local `$d)"
Assert-True 'Sperre ohne ausgeschriebenes Ziel nennt den Weg' ((Get-HookOutput "Copy-Item x.json (Join-Path .local `$d)") -match 'Ziel ausschreiben')
Assert-True 'Sperre beim Stempel-Ordner selbst ohne diesen Hinweis' ((Get-HookOutput 'ls .local/privacy_review_stamps') -notmatch 'Ziel ausschreiben')
Assert-Case 'Laien-Stempel-Skript frei'       $false '.\scripts\ui_text_review_stamp.ps1 -Ref HEAD'
Assert-Case 'Stempel-Skript frei'             $false '.\scripts\privacy_review_stamp.ps1 -Ref HEAD'
Assert-Case 'Stempel-Pruefung frei'           $false '.\scripts\privacy_outgoing.ps1 -Check'
# Eine Umleitung, die Ausgaben nur verwirft oder zusammenlegt, schreibt keine Datei; jede echte daneben bleibt gesperrt.
$redirectCases = @(
    @('Lesen, Fehler verworfen: frei', $false, 'Bash', 'ls -d .local/* 2>/dev/null | head'),
    @('Lesen, Ausgaben zusammengelegt: frei', $false, 'Bash', 'grep -n x .local/$d/a.md 2>&1 | head'),
    @('Lesen, alles verworfen: frei', $false, 'Bash', 'cat .local/*.md &>/dev/null; echo ok'),
    @('Lesen in Klammern: frei', $false, 'Bash', '(ls .local/*.md 2> /dev/null)'),
    @('PowerShell, Fehler verworfen: frei', $false, 'PowerShell', 'Get-ChildItem .local\*.md 2>$null | Select-Object Name'),
    @('PowerShell, alles verworfen: frei', $false, 'PowerShell', 'Get-Content .local\$d\a.md *>$null'),
    @('Umleitung nach verworfenen Fehlern', $true, 'Bash', 'echo {} 2>/dev/null > .local/priv*/a.json'),
    @('Umleitung vor verworfenen Fehlern', $true, 'Bash', 'echo {} > .local/PRIVAC~1/a.json 2>/dev/null'),
    @('Umleitung >& in eine Datei', $true, 'Bash', 'echo {} >&.local/$d/a.json'),
    @('Kopieren mit verworfenen Fehlern', $true, 'Bash', 'cp x.json .local/$d/ 2>/dev/null'),
    @('Stempel-Ordner lesen, Fehler verworfen', $true, 'Bash', 'ls .local/privacy_review_stamps 2>/dev/null'),
    @('Bash: $null ist dort eine Variable', $true, 'Bash', 'null=.local/$d/a.json; echo {} >$null'),
    @('PowerShell startet bash mit eigenem $null', $true, 'PowerShell', 'bash -c ''null=.local/$d/a.json; echo {} >$null'''),
    @('Ziel geht hinter /dev/null weiter', $true, 'Bash', 'x=/../../.local/$d/a.json; echo {} >/dev/null$x'),
    @('PowerShell: Variable, die mit null beginnt', $true, 'PowerShell', '$nullx = ".local\$d\a.json"; "{}" >$nullx'),
    @('PowerShell: Umleitung vor verworfenen Fehlern', $true, 'PowerShell', '"{}" > .local\$d\a.json 2>$null'),
    # In einem Zitat oder Skriptblock entscheidet erst ein zweites Programm, was das Ziel ist.
    @('PowerShell leert $null im Zitat fuer bash', $true, 'PowerShell', 'bash -c "echo {} >$null .local/$d/a.json"'),
    @('PowerShell leert $null im Zitat fuer iex', $true, 'PowerShell', 'iex "''{}'' >$null .local\$d\a.json"'),
    @('bash kennt den zerlegten Namen', $true, 'PowerShell', 'bash -c ''declare nu\ll=.local/$d/a.json; echo {} >$null'''),
    @('Skriptblock geht als Text an bash', $true, 'PowerShell', 'bash -c {declare nu\ll=.local/$d/a.json; echo x >$null}'),
    @('Bash: Zitat wird umgebaut und ausgefuehrt', $true, 'Bash', 'x=''echo {} >/dev/null .local/$d/a.json''; eval "${x/\/dev\/null /}"'),
    @('Bash: maskiertes Zitat macht die Grenzen unsicher', $true, 'Bash', 'echo \''; x=''echo {} >/dev/null .local/$d/a.json'''),
    @('Bash: Zitat im Zitat', $true, 'Bash', 'eval "$(printf %s "echo {} >/dev/null .local/$d/a.json" | sed s,/dev/null,,)"'),
    @('Bash: Heredoc',$true, 'Bash', "sed 's#/dev/null##' <<E | bash`necho {} >/dev/null .local/`$d/a.json`nE"),
    @('Bash: geschuetztes Leerzeichen gehoert zum Namen', $true, 'Bash', "echo {} >/dev/null$([char]0xA0)/../../.local/`$d/a.json"),
    @('Bash: maskiertes > ist Text, kein Operator', $true, 'Bash', 'n=1; eval echo x \>>/dev/null .local/probe_$n.txt'),
    @('Bash: Zitat hinter verschachteltem ${', $true, 'Bash', 'x="${u:-${v}"echo {} >/dev/null .local/$d/a.json"}"; eval "${x/\/dev\/null /}"'),
    @('Bash: Zitat im Vorgabewert', $true, 'Bash', 'x="${u:-"echo {} >/dev/null .local/$d/a.json"}"; eval "$x"'),
    @('PowerShell: unsichtbares Zeichen im Namen', $true, 'PowerShell', "`${nu$([char]0x200D)ll} = `".local\`$d\a.json`"; 'x' >`${nu$([char]0x200D)ll}"),
    @('PowerShell: unlesbarer Befehl bleibt gesperrt', $true, 'PowerShell', 'Get-Content .local\$d\a.md 2>$null; if ('),
    @('PowerShell, Ausgaben zusammengelegt: frei', $false, 'PowerShell', 'Get-Content .local\$d\a.md 2>&1'),
    @('Lesen neben einem Zitat: frei',$false, 'Bash', 'grep -n "a b" .local/$d/a.md 2>/dev/null'),
    @('PowerShell, in if-Block: frei', $false, 'PowerShell', 'if ($x) { Get-ChildItem .local\*.md 2>$null }')
)
$redirectDenied = @(Invoke-HookCases -Cases $redirectCases -Context @{ Hook = $hook; Dir = $sandbox } -Run {
        param($Case, $Context)
        $payload = @{ tool_name = $Case[2]; tool_input = @{ command = $Case[3] }; cwd = $Context.Dir } | ConvertTo-Json -Compress -Depth 5
        (Invoke-HookProcess -Hook $Context.Hook -Payload $payload -Tool $Case[2] -WorkingDirectory $Context.Dir) -match '"permissionDecision":"deny"'
    })
for ($i = 0; $i -lt $redirectCases.Count; $i++) { Assert-True $redirectCases[$i][0] ($redirectDenied[$i] -eq $redirectCases[$i][1]) }
function Test-RawDenied([string]$Tool, [string]$Payload) {
    return (Invoke-HookProcess -Hook $hook -Payload $Payload -Tool $Tool -WorkingDirectory $sandbox) -match '"permissionDecision":"deny"'
}
function New-FilePayload([string]$Tool, [string]$Path) { @{ tool_name = $Tool; tool_input = @{ file_path = $Path; content = '{}' }; cwd = $sandbox } | ConvertTo-Json -Compress }
Assert-True 'Stempel per Write gesperrt'      (Test-RawDenied 'Write' (New-FilePayload 'Write' (Join-Path $stampDir 'x.json')))
Assert-True 'Stempel per Edit gesperrt'       (Test-RawDenied 'Edit' (New-FilePayload 'Edit' (Join-Path $stampDir 'x.json')))
Assert-True 'Kurzname per Write gesperrt'     (Test-RawDenied 'Write' (New-FilePayload 'Write' (Join-Path $sandbox '.local\PRIVAC~1\x.json')))
Assert-True 'Laien-Stempel-Bericht per Write gesperrt' (Test-RawDenied 'Write' (New-FilePayload 'Write' (Join-Path $sandbox '.local\ui_text_review_stamps\abc.report.md')))
Assert-True 'Stempel-Skript per Edit frei'    (-not (Test-RawDenied 'Edit' (New-FilePayload 'Edit' (Join-Path $sandbox 'scripts\privacy_review_stamp.ps1'))))
Assert-True 'kaputte Eingabe mit Stempel-Ordner gesperrt' (Test-RawDenied '' '{kaputt echo x > .local/privacy_review_stamps/a.json')
Assert-True 'kaputte Eingabe ohne Bezug frei' (-not (Test-RawDenied '' '{kaputt git status'))

Write-Host 'Wie prek pre-push (nur Umgebungsvariablen):'
Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/b')
New-SandboxCommit 'bee'
$prekEnv = @{ PRE_COMMIT_TO_REF = [string](& git -C $sandbox rev-parse HEAD); PRE_COMMIT_REMOTE_NAME = 'origin'; PRE_COMMIT_REMOTE_BRANCH = 'refs/heads/feat/b' }
Assert-True 'prek: ohne Stempel Exit 1'       ((Invoke-Outgoing @('-Check') $prekEnv).code -eq 1)
Add-Stamp @('-Ref', 'feat/b')
Assert-True 'prek: Stempel aus -Ref passt'    ((Invoke-Outgoing @('-Check') $prekEnv).code -eq 0)
Assert-Case 'Hook: derselbe Stempel passt'    $false "$publish feat/b"
Assert-Case 'Hook: HEAD derselbe Stempel'     $false "$publish HEAD"
Invoke-SandboxGit @('push', '-q', 'origin', 'feat/b')

Write-Host 'Fail-closed:'
New-SandboxCommit 'cee'
$moved = "$outgoing.weg"
Move-Item $outgoing $moved
Assert-Case 'Skript fehlt: gesperrt'          $true  "$publish feat/b"
Move-Item $moved $outgoing
Assert-True 'Unbekanntes Remote: Exit 2'      ((Invoke-Outgoing @('-Check', '-Remote', 'gibtsnicht')).code -eq 2)

Write-Host 'Mitwirkende (ohne Liste, ohne echte Chat-ID):'
$savedList = [System.IO.File]::ReadAllText((Join-Path $sandbox '.local\privacy_denylist.txt'), $u8)
Remove-Item (Join-Path $sandbox '.local\privacy_denylist.txt'), (Join-Path $sandbox '.env')
Assert-Case 'Ohne .env: kein Stempel noetig'  $false "$publish feat/b"
Write-SandboxFile '.env' "OWNER_CHAT_ID=0`n"
Assert-Case 'OWNER_CHAT_ID=0: kein Stempel noetig' $false "$publish feat/b"
Assert-True '-Check frei'                     ((Invoke-Outgoing @('-Check')).code -eq 0)
Write-SandboxFile '.env' "OWNER_CHAT_ID=12345678`n"
Assert-Case 'Echte Chat-ID ohne Liste: gesperrt' $true "$publish feat/b"
Write-SandboxFile '.local\privacy_denylist.txt' $savedList

# --- Stempel-Skript: nur mit sauberem Baum und gruenen Lints, ein Owner-Fenster ist nicht noetig -----------------------
Write-Host 'Stempel-Skript:'
if (Test-Path $stampDir) { Remove-Item $stampDir -Recurse -Force }
function Invoke-Stamp([string[]]$ScriptArgs = @()) {
    & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sandbox 'scripts\privacy_review_stamp.ps1') @ScriptArgs *> $null; return $LASTEXITCODE
}
function Assert-Stamp([string]$Name, [bool]$ExpectStamp, [string[]]$ScriptArgs = @()) {
    if (Test-Path $stampDir) { Remove-Item $stampDir -Recurse -Force }
    $code = Invoke-Stamp $ScriptArgs
    $hash = (Invoke-Outgoing $ScriptArgs).hash
    $ok = if ($ExpectStamp) { $code -eq 0 -and (Test-Path (Join-Path $stampDir "$hash.json")) } else { $code -ne 0 -and -not (Test-Path $stampDir) }
    if ($ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name (Exit $code)" -ForegroundColor Red; $script:failed++ }
}
Assert-Stamp 'Ohne Owner-Fenster, Baum sauber: Stempel' $true
Assert-Case 'Stempel aus dem Skript gibt frei' $false "$publish feat/b"
$body = [System.IO.File]::ReadAllText((Get-ChildItem $stampDir | Select-Object -First 1).FullName, $u8) | ConvertFrom-Json
Assert-True 'Stempel enthaelt nur Hashes und Zeitpunkt, keinen Text' ((@($body.PSObject.Properties.Name | Sort-Object) -join ',') -eq 'commit,commits,hash,header,reviewed_at' -and -not (@($body.commits) + @($body.header) | Where-Object { $_ -notmatch '^[0-9a-f]{40,64}$' }))
Invoke-SandboxGit @('tag', '-a', 'v2.0.0', '-m', 'Text-drei')
Assert-Stamp 'Mit -AllTags: Stempel' $true @('-AllTags')
Assert-Case 'Mit --tags frei'                 $false "$publish feat/b --tags"
Assert-Case 'Derselbe Push ohne Tags frei'    $false "$publish feat/b"
Invoke-SandboxGit @('tag', '-d', 'v2.0.0')
# Ein Tag (Name, Tagger, ganzer Text) ist eine Einheit der Deckung: umgestellte, gekuerzte oder aus einem anderen Tag desselben
# Stempels geliehene Textzeilen sind nicht geprueft.
Write-Host 'Tag-Text als Einheit:'
Invoke-SandboxGit @('tag', '-a', 'v4.0.0', '-m', 'Zeile-A', '-m', 'Zeile-B')
Invoke-SandboxGit @('tag', '-a', 'v4.1.0', '-m', 'Zeile-C')
$allTags = @('-Ref', 'feat/b', '-Remote', 'origin', '-DestRef', 'feat/b', '-AllTags')
Remove-Item $stampDir -Recurse -Force
Add-Stamp $allTags
Assert-True 'Tags gestempelt: gedeckt'          ((Invoke-Outgoing (@('-Check') + $allTags)).code -eq 0)
foreach ($case in @(
        @{ name = 'Tag-Zeilen umgestellt: nicht gedeckt'; msg = @('-m', 'Zeile-B', '-m', 'Zeile-A') },
        @{ name = 'Tag-Text gekuerzt: nicht gedeckt'; msg = @('-m', 'Zeile-B') },
        @{ name = 'Zeile eines anderen Tags: nicht gedeckt'; msg = @('-m', 'Zeile-A', '-m', 'Zeile-C') })) {
    Invoke-SandboxGit (@('tag', '-f', '-a', 'v4.0.0') + $case.msg)
    Assert-True $case.name ((Invoke-Outgoing (@('-Check') + $allTags)).code -eq 1)
}
Invoke-SandboxGit @('tag', '-f', '-a', 'v4.0.0', '-m', 'Zeile-A', '-m', 'Zeile-B')
Assert-True 'Tag-Text wiederhergestellt: gedeckt' ((Invoke-Outgoing (@('-Check') + $allTags)).code -eq 0)
Invoke-SandboxGit @('tag', '-d', 'v4.0.0')
Invoke-SandboxGit @('tag', '-d', 'v4.1.0')
# Claude pusht den Sammel-Branch, nachdem die Session ihren Branch gestempelt hat: das Remote kennt dann einen Teil der
# Commits, das Ausgehende schrumpft, der Hash aendert sich. Der Stempel deckt weiter, was nur Gepruefftes enthaelt.
Write-Host 'Remote kennt einen Teil schon:'
Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/c')
New-SandboxCommit 'ce-eins'
$part = [string](& git -C $sandbox rev-parse HEAD)
New-SandboxCommit 'ce-zwei'
$branchC = @('-Ref', 'feat/c', '-Remote', 'origin', '-DestRef', 'feat/c')
if (Test-Path $stampDir) { Remove-Item $stampDir -Recurse -Force }
Assert-True 'Stempel ueber den ganzen Branch' ((Invoke-Stamp $branchC) -eq 0)
$fullHash = (Invoke-Outgoing $branchC).hash
Invoke-SandboxGit @('push', '-q', 'origin', "${part}:refs/heads/integ")
Assert-True 'Teil oeffentlich: anderer Hash'  ((Invoke-Outgoing $branchC).hash -ne $fullHash)
Assert-True 'Teil oeffentlich: Stempel gilt weiter' ((Invoke-Outgoing (@('-Check') + $branchC)).code -eq 0)
Assert-Case 'Hook: Teil oeffentlich frei'     $false "$publish feat/c"
Assert-True 'Anderer Zielname: nicht gedeckt' ((Invoke-Outgoing @('-Check', '-Ref', 'feat/c', '-Remote', 'origin', '-DestRef', 'feat/x')).code -eq 1)
New-SandboxCommit 'ce-drei'
Assert-True 'Neuer Commit: nicht gedeckt'     ((Invoke-Outgoing (@('-Check') + $branchC)).code -eq 1)
Invoke-SandboxGit @('checkout', '-q', 'feat/b')
Invoke-SandboxGit @('push', '-q', 'origin', 'feat/b')
Remove-Item $stampDir -Recurse -Force
Assert-True 'Nichts ausgehend: kein Hash'     (-not (Invoke-Outgoing).hash)
Assert-True 'Nichts ausgehend: Stempel-Skript Exit 0' ((Invoke-Stamp) -eq 0)
Assert-True 'Nichts ausgehend: kein Stempel'  (-not (Test-Path $stampDir))
New-SandboxCommit 'dee'
Write-SandboxFile 'neu.txt' 'x'
Assert-Stamp 'Baum nicht sauber: kein Stempel' $false
Remove-Item (Join-Path $sandbox 'neu.txt')
Write-SandboxFile '.claude\launch.json' "{}`n"
Invoke-SandboxGit @('add', '-A')
Invoke-SandboxGit @('commit', '-q', '-m', 'vorschau')
Write-SandboxFile '.claude\launch.json' "{`"configurations`": []}`n"
Assert-Stamp 'Nur launch.json geaendert: Stempel' $true
Write-SandboxFile 'neu.txt' 'x'
Assert-Stamp 'launch.json und weitere Datei: kein Stempel' $false
Remove-Item (Join-Path $sandbox 'neu.txt')
Invoke-SandboxGit @('add', '.claude/launch.json')
Assert-Stamp 'launch.json gestagt: kein Stempel' $false
Invoke-SandboxGit @('reset', '-q', '--hard')
Write-SandboxFile 'adresse.txt' ('192.168.' + '178.99' + "`n")
Invoke-SandboxGit @('add', '-A')
Invoke-SandboxGit @('commit', '-q', '-m', 'vier')
Assert-Stamp 'Lint rot: kein Stempel' $false

# --- Mehrere Ziele in einem Push: prek prueft nur das erste, der Hook jedes ---------------------------------------------------
Write-Host 'Angehobene Grenze im Push: frei, die Anhebung zeigt rule-changes in der Anfrage bei GitHub:'
$capOld = '{"headroom_pct":10,"files":[{"path":"a.ps1","lines":900}]}'
Invoke-SandboxGit @('checkout', '-q', 'main')
Write-SandboxFile 'scripts\build\size_budget.json' $capOld
Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'decken'); Invoke-SandboxGit @('push', '-q', 'origin', 'main')
Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/sauber'); New-SandboxCommit 'sauber'
Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/hebt', 'main')
Write-SandboxFile 'scripts\build\size_budget.json' ($capOld -replace '900', '970')
Invoke-SandboxGit @('commit', '-q', '-am', 'hebt')
Add-Stamp @('-Ref', 'feat/sauber', '-DestRef', 'feat/sauber'); Add-Stamp @('-Ref', 'feat/hebt', '-DestRef', 'feat/hebt')
Assert-Case 'Nur das saubere Ziel: frei'                 $false "$publish feat/sauber"
Assert-Case 'Nur das Ziel mit Anhebung: frei'            $false "$publish feat/hebt"
Assert-Case 'Zwei Ziele, das zweite hebt an: frei'       $false "$publish feat/sauber feat/hebt"
Assert-Case 'Zwei Ziele ohne Anhebung: frei'             $false "$publish feat/sauber main"
Invoke-SandboxGit @('checkout', '-q', 'main')

# --- Tag-Push-Mechanik (Stempel, Teilmengen-Regel): Commit, main-Push, Tag-Push mit echtem git push gegen das Wegwerf-Remote ---------------------
# Der Stempel haengt am Ausgehenden gegen den Remote-Stand. Ein Tag-Stempel vor dem main-Push enthaelt den Pin-Commit noch;
# nach dem main-Push ist er veraltet (anderer Hash), erst ein neuer Stempel gibt den Tag-Push frei (Mechanik:
# scripts/privacy_outgoing.ps1 -Check). Der git pre-push-Hook ist der echte von prek (Gate privacy_outgoing -Check), fehlt prek, entfaellt der Teil.
Write-Host 'Echter Release-Ablauf (git push gegen das Wegwerf-Remote):'
. (Join-Path $repo 'scripts\lib\devenv.ps1')
$prek = Resolve-Prek
if (-not $prek) {
    Write-Host '  [skip] prek nicht gefunden -> kein echter pre-push-Hook' -ForegroundColor DarkGray
} else {
    function Invoke-SandboxPush([string[]]$PushArgs) {
        & git -C $sandbox -c user.name=Test -c user.email=test@example.com @('push', '-q') @PushArgs *> $null; return $LASTEXITCODE
    }
    Write-SandboxFile '.pre-commit-config.yaml' ("repos:`n  - repo: local`n    hooks:`n      - id: stamp`n        name: stamp`n        language: system`n" +
        "        entry: pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/privacy_outgoing.ps1 -Check`n        pass_filenames: false`n        always_run: true`n        stages: [pre-push]`n")
    Invoke-SandboxGit @('checkout', '-q', 'main')
    # Die Konfig bleibt ungetrackt (kein Commit noetig); das Remote kennt den Stand von main bis hierher.
    & $prek -C $sandbox install --hook-type pre-push *> $null
    Assert-True 'echter Hook verdrahtet' (Test-Path (Join-Path $sandbox '.git\hooks\pre-push'))
    if (Test-Path $stampDir) { Remove-Item $stampDir -Recurse -Force }
    New-SandboxCommit 'pin-commit'
    Invoke-SandboxGit @('tag', '-a', 'v3.0.0', '-m', 'Release drei')
    Assert-True 'main-Push ohne Stempel: echter Hook lehnt ab' ((Invoke-SandboxPush @('origin', 'main')) -ne 0)
    # Tag-Stempel vor dem main-Push (Text enthaelt noch den Pin-Commit): Nach dem main-Push ist der Hash ein anderer, das Ausgehende
    # aber eine Teilmenge des Geprueften -> der fruehe Stempel deckt den Tag-Push. Ein geaenderter Tag-Text dagegen nicht.
    Add-Stamp @('-Ref', 'v3.0.0')
    $earlyTagHash = (Invoke-Outgoing @('-Ref', 'v3.0.0')).hash
    Add-Stamp @('-Ref', 'main')
    Assert-True 'main-Push mit Stempel: frei' ((Invoke-SandboxPush @('origin', 'main')) -eq 0)
    Assert-True 'Tag nach main-Push: anderer Hash' ((Invoke-Outgoing @('-Ref', 'v3.0.0')).hash -ne $earlyTagHash)
    Assert-Case 'Tag-Push mit fruehem Stempel frei' $false "$publish v3.0.0"
    Invoke-SandboxGit @('tag', '-f', '-a', 'v3.0.0', '-m', 'Release drei anders')
    Assert-Case 'Tag-Push mit geaendertem Text gesperrt' $true "$publish v3.0.0"
    Add-Stamp @('-Ref', 'v3.0.0')
    Assert-Case 'Tag-Push nach neuem Stempel frei' $false "$publish v3.0.0"
    Assert-True 'echter Tag-Push gelingt' ((Invoke-SandboxPush @('origin', 'v3.0.0')) -eq 0)
    Assert-True 'Tag liegt im Remote' ([bool](& git -C $sandbox ls-remote --tags origin 'refs/tags/v3.0.0'))
    Assert-True 'danach nichts mehr ausgehend' (-not (Invoke-Outgoing @('-Ref', 'v3.0.0')).hash)
}

Remove-Item $sandbox, $bare -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "privacy_review_hook_test: $failed Fehler."
exit $failed
