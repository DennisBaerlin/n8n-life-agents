#Requires -Version 7.6
# Test der Hooks .claude/hooks/enforce_sub_session_questions.ps1, enforce_lead_start_first.ps1 und enforce_no_push.ps1: fuettert sie mit Tool-Aufrufen wie Claude
# Code (JSON auf stdin) und prueft deny/allow. Kein Substrat, keine Kosten, schreibt nur in einen eigenen Temp-Klon des Hook-Ordners.
# enforce_no_push laeuft wie in settings.json ueber .claude/hooks/guard_gate.sh und lib/guard_dispatch.ps1 (Pflicht-Nachweis:
# kein Sperr-Fall faellt am Tor durch; scripts/lib/hook_runner.ps1, braucht Git-Bash). HOOK_VIA_GATE=0: direkt.
# Usage:  .\scripts\dev\lead_guard_hook_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
Clear-GitEnvironment
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$sandbox = Join-Path $env:TEMP ("lead_guard_hook_" + [guid]::NewGuid().ToString('N'))
$hookDir = Join-Path $sandbox '.claude\hooks'
Copy-HookSet $hookDir @('.claude\hooks\enforce_sub_session_questions.ps1', '.claude\hooks\enforce_lead_start_first.ps1', '.claude\hooks\enforce_no_push.ps1')
$askHook = Join-Path $hookDir 'enforce_sub_session_questions.ps1'
$pushHook = Join-Path $hookDir 'enforce_no_push.ps1'
$agentHook = Join-Path $hookDir 'enforce_lead_start_first.ps1'
# Die Fragen-Sperre liest die Rolle aus dem Register des Haupt-Checkouts (scripts/lib/session_role.ps1): Wegwerf-Repo mit Bibliothek.
New-Item -ItemType Directory -Force (Join-Path $sandbox 'scripts\lib'), (Join-Path $sandbox '.claude\sprint') | Out-Null
Initialize-GitSandbox $sandbox
Copy-Item (Join-Path $repo 'scripts\lib\session_role.ps1') (Join-Path $sandbox 'scripts\lib\')
$register = Join-Path $sandbox '.claude\sprint\s1.json'
function Set-Register([string[]]$Rows) {
    $p = @($Rows | ForEach-Object { $id, $st = $_ -split ':'; "{ `"paket`": `"p$($id.Length)$st`", `"state`": `"$st`", `"session`": `"$id`" }" })
    [System.IO.File]::WriteAllText($register, "{ `"sprint`": `"s1`", `"pakete`": [ $($p -join ', ') ] }`n")
}
$leadFile = Join-Path $sandbox '.claude\lead_session.txt'
$list = Join-Path $sandbox '.claude\sub_sessions.txt'
$lock = Join-Path $sandbox '.claude\no_push.txt'
$failed = 0

function Invoke-Hook($hook, $tool, $inputObj, $sessionId) {
    $payload = @{ tool_name = $tool; tool_input = $inputObj; cwd = $sandbox } | ConvertTo-Json -Compress -Depth 5
    # -RemoveGitEnv: im Commit-Hook setzt git GIT_DIR & Co., der git-Aufruf im Hook fuehrte sonst ins echte Repo und laese dessen Leitungs-Dateien.
    $out = Invoke-HookProcess -Hook $hook -Payload $payload -Tool $tool -Env @{ CLAUDE_CODE_HOST_SESSION_ID = $sessionId } -RemoveGitEnv
    return $out -match '"permissionDecision":"deny"'
}
function Assert-Case($name, $expectDeny, $hook, $tool, $inputObj, $sessionId = 'local_lead') {
    $denied = Invoke-Hook $hook $tool $inputObj $sessionId
    if ($denied -eq $expectDeny) { Write-Host "  [PASS] $name" }
    else { Write-Host "  [FAIL] $name (erwartet deny=$expectDeny, got $denied)" -ForegroundColor Red; $script:failed++ }
}
$wrap = 'mcp__ccd_turn__wrap_up'
$q = @{ questions = @(@{ question = 'x' }) }

Write-Host 'Fragen, ohne Register:'
Assert-Case 'Frage erlaubt'                    $false $askHook 'AskUserQuestion' $q 'local_child'
[System.IO.File]::WriteAllText($list, "local_child`r`n")
Assert-Case 'Uebergang: alte Liste sub_sessions.txt zaehlt weiter' $true $askHook 'AskUserQuestion' $q 'local_child'
Assert-Case 'Uebergang: nicht in der alten Liste, kein Register: Frage erlaubt' $false $askHook 'AskUserQuestion' $q 'local_other'
Remove-Item $list -Force

Set-Register @('local_child:laeuft', 'local_child2:laeuft', 'local_done:fertig', 'local_seat:belegt')
Write-Host 'Fragen, mit Register:'
Assert-Case 'Unter-Session: AskUserQuestion'   $true  $askHook 'AskUserQuestion' $q 'local_child'
Assert-Case 'Zweiter Eintrag im Register'      $true  $askHook 'AskUserQuestion' $q 'local_child2'
Assert-Case 'Eintrag fertig: Frage erlaubt'    $false $askHook 'AskUserQuestion' $q 'local_done'
Assert-Case 'Eintrag belegt: Frage erlaubt'    $false $askHook 'AskUserQuestion' $q 'local_seat'
Assert-Case 'Unter-Session: wrap_up mit ask'   $true  $askHook $wrap @{ recap = 'r'; ask = 'Mergen?' } 'local_child'
Assert-Case 'Unter-Session: wrap_up, Knoepfe'  $true  $askHook $wrap @{ recap = 'r'; actions = @(@{ label = 'Ja' }) } 'local_child'
Assert-Case 'Unter-Session: Knoepfe als Text'  $true  $askHook $wrap @{ recap = 'r'; actions = '[{"label":"Ja"}]' } 'local_child'
Assert-Case 'Unter-Session: nur Bericht'       $false $askHook $wrap @{ recap = 'r' } 'local_child'
Assert-Case 'Unter-Session: leere Knoepfe'     $false $askHook $wrap @{ recap = 'r'; actions = '[]' } 'local_child'
Assert-Case 'Leitung darf fragen'              $false $askHook 'AskUserQuestion' $q 'local_lead'
Assert-Case 'Leitung: wrap_up mit ask'         $false $askHook $wrap @{ recap = 'r'; ask = 'Mergen?' } 'local_lead'
Assert-Case 'Keine Kennung: fail-open'         $false $askHook 'AskUserQuestion' $q ''

$ag = @{ description = 'x'; prompt = 'y' }
Write-Host 'Unteragenten, ohne Leitungs-Datei:'
Assert-Case 'Agent frei'                       $false $agentHook 'Agent' $ag 'local_lead'
[System.IO.File]::WriteAllText($leadFile, "local_lead`r`n")
Write-Host 'Unteragenten, Leitung eingetragen, keine Unter-Session:'
Assert-Case 'Leitung: Agent gesperrt'          $true  $agentHook 'Agent' $ag 'local_lead'
Assert-Case 'Leitung: alter Name Task'         $true  $agentHook 'Task' $ag 'local_lead'
Assert-Case 'Andere Session: Agent frei'       $false $agentHook 'Agent' $ag 'local_other'
Assert-Case 'Keine Kennung: fail-open'         $false $agentHook 'Agent' $ag ''
[System.IO.File]::WriteAllText($list, "`r`n")
Assert-Case 'Leere Liste: gesperrt'            $true  $agentHook 'Agent' $ag 'local_lead'
[System.IO.File]::WriteAllText($list, "local_child`r`n")
Assert-Case 'Nach erster Unter-Session frei'   $false $agentHook 'Agent' $ag 'local_lead'
Remove-Item $list -Force
[System.IO.File]::WriteAllText($leadFile, "local_lead`r`nno-starts`r`n")
Assert-Case 'Sprint ohne Starts: frei'         $false $agentHook 'Agent' $ag 'local_lead'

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
Write-Host "lead_guard_hook_test: $failed Fehler."
exit $failed
