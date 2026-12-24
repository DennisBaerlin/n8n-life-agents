#Requires -Version 7.6
# Test der Push-Sperre .claude/hooks/enforce_no_push.ps1: fuettert sie mit Tool-Aufrufen wie Claude Code (JSON auf stdin) und prueft
# deny/allow. Kein Substrat, keine Kosten, schreibt nur in einen eigenen Temp-Klon des Hook-Ordners. Sie laeuft wie in settings.json
# ueber .claude/hooks/guard_gate.sh und lib/guard_dispatch.ps1 (Pflicht-Nachweis: kein Sperr-Fall faellt am Tor durch;
# scripts/lib/hook_runner.ps1, braucht Git-Bash). HOOK_VIA_GATE=0: direkt.
# Usage:  .\scripts\dev\no_push_hook_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
Clear-GitEnvironment
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$sandbox = Join-Path $env:TEMP ("no_push_hook_" + [guid]::NewGuid().ToString('N'))
$hookDir = Join-Path $sandbox '.claude\hooks'
Copy-HookSet $hookDir @('.claude\hooks\enforce_no_push.ps1')
$pushHook = Join-Path $hookDir 'enforce_no_push.ps1'
New-Item -ItemType Directory -Force (Join-Path $sandbox '.claude') | Out-Null
Initialize-GitSandbox $sandbox
$lock = Join-Path $sandbox '.claude\no_push.txt'
$failed = 0

function Invoke-Hook($hook, $tool, $inputObj) {
    $payload = @{ tool_name = $tool; tool_input = $inputObj; cwd = $sandbox } | ConvertTo-Json -Compress -Depth 5
    # -RemoveGitEnv: im Commit-Hook setzt git GIT_DIR & Co., der git-Aufruf im Hook fuehrte sonst ins echte Repo und laese dessen Sperr-Datei.
    $out = Invoke-HookProcess -Hook $hook -Payload $payload -Tool $tool -RemoveGitEnv
    return $out -match '"permissionDecision":"deny"'
}
function Assert-Case($name, $expectDeny, $hook, $tool, $inputObj) {
    $denied = Invoke-Hook $hook $tool $inputObj
    if ($denied -eq $expectDeny) { Write-Host "  [PASS] $name" }
    else { Write-Host "  [FAIL] $name (erwartet deny=$expectDeny, got $denied)" -ForegroundColor Red; $script:failed++ }
}

Write-Host 'Push, ohne Sperre:'
Assert-Case 'git push frei'                    $false $pushHook 'Bash' @{ command = 'git push origin main' }

[System.IO.File]::WriteAllText($lock, 'gesperrt')
Write-Host 'Push, mit Sperre:'
Assert-Case 'git push'                         $true  $pushHook 'Bash' @{ command = 'git push origin main' }
Assert-Case 'git push im PowerShell-Tool'      $true  $pushHook 'PowerShell' @{ command = '$env:X=1; git push -u origin feat/x' }
Assert-Case 'git -C pfad push'                 $true  $pushHook 'Bash' @{ command = 'git -C "C:\r\x y" push origin x' }
Assert-Case 'git -c opt push'                  $true  $pushHook 'Bash' @{ command = 'git -c http.x=1 push' }
Assert-Case 'gh workflow run'                  $true  $pushHook 'Bash' @{ command = 'gh workflow run free-gates.yml --ref x' }
Assert-Case 'gh pr create'                     $true  $pushHook 'Bash' @{ command = 'gh pr create --draft' }
Assert-Case 'gh release upload'                $true  $pushHook 'Bash' @{ command = 'gh release upload v1 a.tgz' }
Assert-Case 'gh api mit -X POST'               $true  $pushHook 'Bash' @{ command = 'gh api -X POST repos/o/r/x' }
Assert-Case 'gh api mit Feld'                  $true  $pushHook 'Bash' @{ command = 'gh api repos/o/r/x -f a=b' }
Assert-Case 'git log liest'                    $false $pushHook 'Bash' @{ command = 'git log --oneline -3' }
Assert-Case 'git ls-remote liest'              $false $pushHook 'Bash' @{ command = 'git ls-remote origin' }
Assert-Case 'git commit lokal'                 $false $pushHook 'PowerShell' @{ command = 'git commit -F msg.txt' }
Assert-Case 'gh pr view liest'                 $false $pushHook 'Bash' @{ command = 'gh pr view 1' }
Assert-Case 'gh run watch liest'               $false $pushHook 'Bash' @{ command = 'gh run watch 1 --exit-status' }
Assert-Case 'gh api liest'                     $false $pushHook 'Bash' @{ command = 'gh api repos/o/r' }
Assert-Case 'Sperre setzen erlaubt'            $false $pushHook 'PowerShell' @{ command = '.\scripts\set_no_push.ps1 -On' }
Assert-Case 'Sperre aufheben gesperrt'         $true  $pushHook 'PowerShell' @{ command = '.\scripts\set_no_push.ps1 -Off' }
Assert-Case 'Sperrdatei loeschen gesperrt'     $true  $pushHook 'PowerShell' @{ command = 'Remove-Item .claude\no_push.txt' }
Assert-Case 'Sperrdatei rm gesperrt'           $true  $pushHook 'Bash' @{ command = 'rm -f .claude/no_push.txt' }
Write-Host 'Push, mit Sperre, andere Schreibweisen:'
Assert-Case 'git.exe push'                     $true  $pushHook 'Bash' @{ command = 'git.exe push origin x' }
Assert-Case 'git mit vollem Pfad'              $true  $pushHook 'PowerShell' @{ command = '& "C:\Program Files\Git\cmd\git.exe" push origin x' }
Assert-Case 'git --git-dir=x push'             $true  $pushHook 'Bash' @{ command = 'git --git-dir=.git push' }
Assert-Case 'git --no-pager push'              $true  $pushHook 'Bash' @{ command = 'git --no-pager push origin x' }
Assert-Case 'git -p -C pfad push'              $true  $pushHook 'Bash' @{ command = 'git -p -C . push' }
Assert-Case 'git --work-tree pfad push'        $true  $pushHook 'Bash' @{ command = 'git --work-tree . push origin x' }
Assert-Case 'git mit Alias auf push'           $true  $pushHook 'Bash' @{ command = 'git -c alias.p=push p origin x' }
Assert-Case 'gh.exe pr create'                 $true  $pushHook 'Bash' @{ command = 'gh.exe pr create --draft' }
Assert-Case 'gh mit vollem Pfad, api'          $true  $pushHook 'PowerShell' @{ command = '& "C:\Program Files\GitHub CLI\gh.exe" api -X POST repos/o/r/x' }
Assert-Case 'Aufheben per Kurzform'            $true  $pushHook 'PowerShell' @{ command = '.\scripts\set_no_push.ps1 -Of' }
Assert-Case 'Aufheben mit Wert'                $true  $pushHook 'PowerShell' @{ command = '.\scripts\set_no_push.ps1 -Off:$true' }
Assert-Case 'Sperrdatei per Alias ri'          $true  $pushHook 'PowerShell' @{ command = 'ri .claude\no_push.txt' }
Assert-Case 'Sperrdatei per Platzhalter'       $true  $pushHook 'PowerShell' @{ command = 'Remove-Item .claude\no_pus*' }
Assert-Case 'Sperrdatei per cmd del'           $true  $pushHook 'Bash' @{ command = 'cmd /c del .claude\no_pu?h.txt' }
Assert-Case 'Sperrdatei ueberschreiben'        $true  $pushHook 'PowerShell' @{ command = 'Clear-Content .claude\no_push.txt' }
Assert-Case 'Sperrdatei lesen frei'            $false $pushHook 'Bash' @{ command = 'cat .claude/no_push.txt' }
Assert-Case 'git.exe log liest'                $false $pushHook 'Bash' @{ command = 'git.exe log --oneline -3' }
Assert-Case 'git log --grep=push liest'        $false $pushHook 'Bash' @{ command = 'git --no-pager log --grep=push' }
Assert-Case 'git stash push lokal'             $false $pushHook 'Bash' @{ command = 'git stash push -u -m x' }
Assert-Case 'Commit-Text mit dem Wort push'    $false $pushHook 'Bash' @{ command = 'git commit -m "fix push guard"' }
Assert-Case 'gh.exe pr view liest'             $false $pushHook 'Bash' @{ command = 'gh.exe pr view 1' }
Assert-Case 'Alias in Anfuehrungszeichen'      $true  $pushHook 'Bash' @{ command = 'git -c ''alias.p=push'' p origin x' }
Assert-Case 'Alias per git config'             $true  $pushHook 'Bash' @{ command = 'git config alias.p push' }   # git-env: ok (Befehlstext fuer den Hook, kein Aufruf)
Assert-Case 'Alias per --config-env'           $true  $pushHook 'Bash' @{ command = 'git --config-env=alias.p=VAR p' }
Assert-Case 'Platzhalter no_*'                 $true  $pushHook 'PowerShell' @{ command = 'Remove-Item .claude\no_*' }
Assert-Case 'Platzhalter *_push.txt'           $true  $pushHook 'Bash' @{ command = 'rm .claude/*_push.txt' }
Assert-Case 'Platzhalter fuer den ganzen Ordner' $true $pushHook 'PowerShell' @{ command = 'Remove-Item .claude\*' }
Assert-Case 'Sperrdatei per .NET verschieben'  $true  $pushHook 'PowerShell' @{ command = '[IO.File]::Move(''.claude/no_push.txt'', ''x'')' }
Assert-Case 'Umleitung in die Sperrdatei'      $true  $pushHook 'Bash' @{ command = 'echo x > .claude/no_push.txt' }
Assert-Case 'git clean -fdX'                   $true  $pushHook 'Bash' @{ command = 'git clean -fdX' }
Assert-Case 'Sperrdatei pruefen mit 2>'        $false $pushHook 'Bash' @{ command = 'ls .claude/no_push.txt 2>/dev/null' }
Assert-Case 'Hook-Datei zuruecksetzen frei'    $false $pushHook 'Bash' @{ command = 'git restore --staged .claude/hooks/enforce_no_push.ps1' }
Assert-Case 'Diff des Hooks in Datei frei'     $false $pushHook 'Bash' @{ command = 'git diff -- .claude/hooks/enforce_no_push.ps1 > x.patch' }
Assert-Case 'Commit-Text mit no_push frei'     $false $pushHook 'Bash' @{ command = 'git commit -m "no_push -> strenger"' }
Assert-Case 'Loeschen mit Platzhalter woanders frei' $false $pushHook 'PowerShell' @{ command = 'Remove-Item C:\tmp\x\*' }
Assert-Case 'git clean ohne -x frei'           $false $pushHook 'Bash' @{ command = 'git clean -fd' }

Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "no_push_hook_test: $failed Fehler."
exit $failed
