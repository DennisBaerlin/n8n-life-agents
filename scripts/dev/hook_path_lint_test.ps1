#Requires -Version 7.6
# Fehl- und Gutfaelle von scripts/hook_path_lint.ps1 in einem Wegwerf-Baum (-Root): ein relatives, ein nicht
# verankertes oder ein auf eine fehlende Datei zeigendes Hook-Kommando muss rot werden; verankerte Pfade und
# Kommandos ohne Skriptdatei gruen; ein Hook ohne Eintrag, Test oder Commit-Haken rot; ein Hook-Kommando oder eine
# Commit-Pruefung in powershell statt pwsh rot. Dazu der echte Baum: er muss gruen sein. Kein Docker, kein git.
# Usage: .\scripts\dev\hook_path_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = Join-Path $PSScriptRoot '..\hook_path_lint.ps1'
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0

. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')

# Eine settings.json mit genau einem Hook-Kommando; {ROOT} wird durch den Wegwerf-Baum ersetzt.
function New-Settings([string]$Command) {
    $json = @{ hooks = @{ PreToolUse = @(@{ matcher = 'Bash'; hooks = @(@{ type = 'command'; command = $Command }) }) } } | ConvertTo-Json -Depth 8
    return $json
}

# Ein Hook gilt erst mit Test und Commit-Haken als vollstaendig; die Pfad-Faelle bekommen beides dazu, damit nur ihr Gegenstand zaehlt.
$T = 'scripts/dev/guard_test.ps1'   # lint-ignore: erfundene Datei im Wegwerf-Baum
$C = '.pre-commit-config.yaml'
$testBody = "Copy-Item '.claude\hooks\guard.ps1'"
function New-Config([string]$Filter) { "repos:`n  - repo: local`n    hooks:`n      - id: guard`n        entry: pwsh -File scripts/dev/guard_test.ps1`n        files: $Filter`n" }

function Test-Case([string]$Name, [hashtable]$Files, [bool]$ExpectRed, [string]$ExpectText, [switch]$IncludeLocal, [switch]$Bare) {
    if ($Files.ContainsKey($H) -and -not $Bare) { $Files[$T] = $testBody; $Files[$C] = New-Config '^\.claude/hooks/' }
    $more = @(); if ($IncludeLocal) { $more += '-IncludeLocal' }
    Test-LintCase -Lint $lint -Name $Name -Files $Files -ExpectRed $ExpectRed -ExpectText $ExpectText -LintArgs $more
}

$H = '.claude/hooks/guard.ps1'
$S = '.claude/settings.json'
$L = '.claude/settings.local.json'
$ps = 'pwsh -NoProfile -ExecutionPolicy Bypass -File'
$script = 'Write-Output ok'

Test-Case 'relativer Pfad ist rot' @{
    $S = New-Settings "$ps `"$H`""
    $H = $script
} $true 'settings.json'
Test-Case 'relativer Pfad mit ./ ist rot' @{
    $S = New-Settings "$ps `"./$H`""
    $H = $script
} $true 'nicht verankert'
Test-Case 'Pfad ueber CLAUDE_PROJECT_DIR mit vorhandener Datei ist gruen' @{
    $S = New-Settings "$ps `"`$CLAUDE_PROJECT_DIR/$H`""
    $H = $script
} $false ''
Test-Case 'Pfad ueber geschweifte CLAUDE_PROJECT_DIR ist gruen' @{
    $S = New-Settings "$ps `"`${CLAUDE_PROJECT_DIR}/$H`""
    $H = $script
} $false ''
Test-Case 'verankerter Pfad auf fehlende Datei ist rot' @{
    $S = New-Settings "$ps `"`$CLAUDE_PROJECT_DIR/.claude/hooks/missing.ps1`""
} $true 'existiert nicht'
Test-Case 'Kommando ohne Skriptdatei ist gruen' @{
    $S = New-Settings 'echo hallo'
} $false ''
Test-Case 'kaputtes JSON ist rot' @{
    $S = '{ "hooks": '
} $true 'kein gueltiges JSON'
Test-Case 'fehlende settings.json ist rot' @{
    'README.md' = 'x'
} $true 'fehlt'
Test-Case 'relativer Pfad in settings.local.json ist rot (mit -IncludeLocal)' @{
    $S = New-Settings "$ps `"`$CLAUDE_PROJECT_DIR/$H`""
    $L = New-Settings "$ps `"$H`""
    $H = $script
} $true 'settings.local.json' -IncludeLocal
Test-Case 'settings.local.json zaehlt ohne -IncludeLocal nicht (nicht getrackt)' @{
    $S = New-Settings "$ps `"`$CLAUDE_PROJECT_DIR/$H`""
    $L = New-Settings "$ps `"$H`""
    $H = $script
} $false ''

# Host der Commit-Pruefungen. Pfade zusammengesetzt: doc_lint liest ausgeschriebene Repo-Pfade als Verweise auf echte Dateien.
$C = '.pre-commit-config.yaml'
$D = 'scripts'
$ok = New-Settings 'echo hallo'
Test-Case 'Commit-Pruefung mit powershell ist rot' @{
    $S = $ok
    $C = "      - id: a`n        entry: pwsh -File x`n      - id: b`n        entry: powershell -NoProfile -File x`n"  # ps-edition: muster
} $true '.pre-commit-config.yaml:4'
Test-Case 'Commit-Pruefung mit powershell.exe ist rot' @{  # ps-edition: muster
    $S = $ok
    $C = "        entry: powershell.exe -File x`n"  # ps-edition: muster
} $true 'pwsh'
Test-Case 'Commit-Pruefungen mit pwsh und anderen Programmen sind gruen' @{
    $S = $ok
    $C = "        # entry: powershell -File alt`n        entry: pwsh -File x`n        entry: prek run shellcheck`n"  # ps-edition: muster
} $false ''

# Auch der Workflow-Bau startet pwsh: kein Sonderweg mehr.
Test-Case 'Workflow-Bau in powershell ist rot' @{
    $S = $ok
    $C = "        entry: powershell -NoProfile -ExecutionPolicy Bypass -File $D/build/build.ps1 -VerifyWorkflows`n"  # ps-edition: muster
} $true 'pwsh'
Test-Case 'Workflow-Bau-Test in powershell ist rot' @{
    $S = $ok
    $C = "        entry: powershell -NoProfile -File $D/dev/workflow_drift_test.ps1`n"  # ps-edition: muster
} $true 'pwsh'
Test-Case 'Workflow-Bau in pwsh ist gruen' @{
    $S = $ok
    $C = "        entry: pwsh -NoProfile -ExecutionPolicy Bypass -File $D/build/build.ps1 -VerifyWorkflows`n        entry: pwsh -NoProfile -File $D/dev/workflow_drift_test.ps1`n"
} $false ''
# Hooks in settings.json starten pwsh, auch ihr Test laeuft dort.
$hookTest = { param($shell) "      - id: g`n        entry: $shell -NoProfile -File $D/dev/owner_window_hook_test.ps1`n        always_run: true`n" }
foreach ($row in @(@('powershell', $true), @('powershell.exe', $true), @('pwsh', $false))) {  # ps-edition: muster
    Test-Case "Hook-Kommando mit $($row[0])" @{ $S = New-Settings "$($row[0]) -NoProfile -File `"`$CLAUDE_PROJECT_DIR/$H`""; $H = $script; "$D/dev/owner_window_hook_test.ps1" = $testBody; $C = (& $hookTest 'pwsh') } $row[1] $(if ($row[1]) { 'Hook-Kommando startet powershell' } else { '' }) -Bare  # ps-edition: muster
}
Test-Case 'Hook-Test in powershell ist rot' @{ $S = New-Settings "pwsh -NoProfile -File `"`$CLAUDE_PROJECT_DIR/$H`""; $H = $script; "$D/dev/owner_window_hook_test.ps1" = $testBody; $C = (& $hookTest 'powershell') } $true 'owner_window_hook_test' -Bare  # ps-edition: muster

# Absoluter Pfad: der Baum-Pfad steht erst nach dem Anlegen fest, darum ein eigener Fall.
$root = New-TestTree @{ $H = $script; $T = $testBody; $C = (New-Config '^\.claude/hooks/') }
try {
    $abs = (Join-Path $root $H).Replace('\', '/')
    [System.IO.File]::WriteAllText((Join-Path $root $S), (New-Settings "$ps `"$abs`""), $u8)
    $out = (& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $lint -Root $root) -join "`n"
    if ($LASTEXITCODE -eq 0) { Write-Host '  PASS absoluter Pfad auf vorhandene Datei ist gruen' -ForegroundColor Green }
    else { Write-Host "  FAIL absoluter Pfad auf vorhandene Datei: $out" -ForegroundColor Red; $fails++ }
} finally { Remove-Item -Recurse -Force $root }

# Eintrag, Test und Commit-Haken je Datei unter .claude/hooks.
$registered = New-Settings "$ps `"`$CLAUDE_PROJECT_DIR/$H`""
$wired = New-Config '^\.claude/hooks/'
Test-Case 'Hook ohne Eintrag in settings.json ist rot' @{
    $S = New-Settings 'echo hallo'
    $H = $script; $T = $testBody; $C = $wired
} $true 'steht in keinem Kommando' -Bare
$G = '.claude/hooks/gate.sh'
$V = '.claude/hooks/lib/disp.ps1'
$gateTest = "$testBody`nCopy-Item '.claude\hooks\gate.sh'`nCopy-Item '.claude\hooks\lib\disp.ps1'"
Test-Case 'Waechter hinter eingebundenem Verteiler ist gruen' @{
    $S = New-Settings "source `"`$CLAUDE_PROJECT_DIR/$G`" shell"
    $G = 'pwsh -File "$d/lib/disp.ps1"'; $V = "`$g = @('guard.ps1')"
    $H = $script; $T = $gateTest; $C = $wired
} $false '' -Bare
Test-Case 'Waechter nur im Kommentar des Verteilers ist rot' @{
    $S = New-Settings "source `"`$CLAUDE_PROJECT_DIR/$G`" shell"
    $G = 'pwsh -File "$d/lib/disp.ps1"'; $V = "# 'guard.ps1'`n`$g = 1"
    $H = $script; $T = $gateTest; $C = $wired
} $true 'steht in keinem Kommando' -Bare
# (I) Ein eingetragenes Hook-Skript liest stdin ausdruecklich als UTF-8.
$raw = '$x = [Console]::In.ReadToEnd()'
$utf8Read = '$x = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd()'
Test-Case 'Hook liest stdin in der Konsolen-Codepage: rot' @{ $S = $registered; $H = $raw } $true 'guard.ps1:1: liest stdin'
Test-Case 'Hook liest stdin als UTF-8: gruen' @{ $S = $registered; $H = "[Console]::InputEncoding | Out-Null`n$utf8Read" } $false ''
Test-Case 'Hook verwirft stdin nur: gruen' @{ $S = $registered; $H = '$null = [Console]::In.ReadToEnd()' } $false ''
Test-Case 'rohes Lesen nur im Kommentar: gruen' @{ $S = $registered; $H = "# $raw`n$utf8Read" } $false ''
$DG = 'scripts/dev/stop.ps1'   # lint-ignore: erfundene Datei im Wegwerf-Baum
Test-Case 'eingetragenes Skript ausserhalb von hooks liest roh: rot' @{ $S = New-Settings "$ps `"`$CLAUDE_PROJECT_DIR/$DG`""; $DG = $raw } $true 'stop.ps1:1: liest stdin' -Bare
Test-Case 'Bibliothek eines Hooks liest roh: rot' @{
    $S = $registered; $C = $wired
    $H = ". (Join-Path `$PSScriptRoot 'lib\win.ps1')"
    $T = "$testBody, '.claude\hooks\lib\win.ps1'"
    '.claude/hooks/lib/win.ps1' = $raw
} $true 'win.ps1:1: liest stdin' -Bare
Test-Case 'Waechter nur hinter dem Verteiler liest roh als Rueckfall: gruen' @{
    $S = New-Settings "source `"`$CLAUDE_PROJECT_DIR/$G`" shell"
    $G = 'pwsh -File "$d/lib/disp.ps1"'; $V = "`$g = @('guard.ps1')"
    $H = $raw; $T = $gateTest; $C = $wired
} $false '' -Bare

# (H) git init/config in Tests und Hooks erst nach geleerter git-Umgebung.
$GT = 'scripts/dev/repo_test.ps1'   # lint-ignore: erfundene Datei im Wegwerf-Baum
$clear = ". (Join-Path `$PSScriptRoot '..\lib\git_sandbox.ps1')`nClear-GitEnvironment"
Test-Case 'git init ohne Clear-GitEnvironment ist rot'   @{ $S = $ok; $GT = "& git -C `$tmp init -q" } $true 'git init/config ohne' -Bare
Test-Case 'git -c x config ohne Clear ist rot'           @{ $S = $ok; $GT = "git -c a=b -C `"`$t`" config user.name t" } $true 'repo_test.ps1:1' -Bare
Test-Case 'git init nach Clear-GitEnvironment ist gruen'  @{ $S = $ok; $GT = "$clear`ngit -C `$tmp init -q" } $false '' -Bare
Test-Case 'Initialize-GitSandbox vor git config ist gruen' @{ $S = $ok; $GT = "Initialize-GitSandbox `$tmp`ngit -C `$tmp config user.name t" } $false '' -Bare
Test-Case 'Clear erst nach git init ist rot'             @{ $S = $ok; $GT = "git init -q`n$clear" } $true 'repo_test.ps1:1' -Bare
Test-Case 'Clear nur im Kommentar ist rot'               @{ $S = $ok; $GT = "# Clear-GitEnvironment`ngit init -q" } $true 'repo_test.ps1:2' -Bare
Test-Case 'Commit-Message init ist gruen'                @{ $S = $ok; $GT = "git -C `$m -c user.name=t commit -q --allow-empty -m init" } $false '' -Bare
Test-Case 'Ausnahme-Marke ist gruen'                     @{ $S = $ok; $GT = "git config --get core.worktree   # git-env: ok liest nur" } $false '' -Bare
Test-Case 'git config im Hook ohne Clear ist rot'        @{ $S = New-Settings "$ps `"`$CLAUDE_PROJECT_DIR/$H`""; $H = "git config core.x y"; $T = $testBody; $C = $wired } $true 'guard.ps1:1' -Bare
Test-Case 'Hook ohne Test ist rot' @{
    $S = $registered; $H = $script; $C = $wired
} $true 'kein Test in scripts/dev' -Bare
Test-Case 'Nennung nur im Kommentar des Tests ist rot' @{
    $S = $registered; $H = $script; $C = $wired
    $T = "# prueft .claude/hooks/guard.ps1`nWrite-Output ok"
} $true 'kein Test in scripts/dev' -Bare
Test-Case 'gleichnamiges Skript ausserhalb von hooks zaehlt nicht' @{
    $S = $registered; $H = $script; $C = $wired
    $T = "& scripts/guard.ps1"
} $true 'kein Test in scripts/dev' -Bare
Test-Case 'Test ohne passenden files-Filter ist rot' @{
    $S = $registered; $H = $script; $T = $testBody
    $C = New-Config '^scripts/'
} $true 'kein Commit-Haken' -Bare
Test-Case 'Test mit always_run ist gruen' @{
    $S = $registered; $H = $script; $T = $testBody
    $C = (New-Config '^scripts/') -replace 'files: \S+', 'always_run: true'
} $false '' -Bare
Test-Case 'Test, den nur der Zuruf-Lauf startet, ist rot' @{
    $S = $registered; $H = $script; $T = $testBody
    $C = $wired + "        stages: [manual]`n"
} $true 'kein Commit-Haken' -Bare
Test-Case 'Test nur im Namen eines Hakens ist rot' @{
    $S = $registered; $H = $script; $T = $testBody
    $C = $wired.Replace('entry: pwsh -File scripts/dev/guard_test.ps1', "name: wie guard_test.ps1`n        entry: pwsh -File scripts/other.ps1")   # lint-ignore: erfundene Pfade
} $true 'kein Commit-Haken' -Bare
Test-Case 'gleichnamige Bibliothek aus scripts/lib bindet nichts ein' @{
    $S = $registered; $C = $wired
    $H = ". (Join-Path `$PSScriptRoot '..\..\scripts\lib\win.ps1')"
    $T = "$testBody, '.claude\hooks\lib\win.ps1'"
    '.claude/hooks/lib/win.ps1' = $script
} $true 'bindet die Bibliothek ein' -Bare
Test-Case 'Bibliothek, die kein Hook einbindet, ist rot' @{
    $S = $registered; $H = $script; $C = $wired
    $T = "$testBody, '.claude\hooks\lib\win.ps1'"
    '.claude/hooks/lib/win.ps1' = $script
} $true 'bindet die Bibliothek ein' -Bare
Test-Case 'eingebundene und getestete Bibliothek ist gruen' @{
    $S = $registered; $C = $wired
    $H = ". (Join-Path `$PSScriptRoot 'lib\win.ps1')"
    $T = "$testBody, '.claude\hooks\lib\win.ps1'"
    '.claude/hooks/lib/win.ps1' = $script
} $false '' -Bare

# Der echte Baum.
$real = (& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $lint) -join "`n"
if ($LASTEXITCODE -eq 0) { Write-Host '  PASS echte settings.json ist gruen' -ForegroundColor Green }
else { Write-Host "  FAIL echte settings.json: $real" -ForegroundColor Red; $fails++ }

if ($fails -eq 0) { Write-Host 'hook_path_lint_test: OK' -ForegroundColor Green }
else { Write-Host "hook_path_lint_test: $fails Fehler" -ForegroundColor Red }
exit $fails
