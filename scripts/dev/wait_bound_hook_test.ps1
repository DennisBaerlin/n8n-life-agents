#Requires -Version 7.6
# Test des Hooks .claude/hooks/enforce_wait_bound.ps1 und der Erkennung .claude/hooks/lib/wait_bound.ps1: Die Leitung startet keine Wache
# im Hintergrund, deren Hoechstdauer nicht auf eigener Uhr durchgesetzt wird. Faellt jede Sperre rot (deny) und gruen (frei), auch bei
# Umgehungen durch Verpackung (pwsh -Command, verschachtelte Anfuehrungszeichen, Variable/iex, -EncodedCommand, Skript ausserhalb des Repos),
# dazu die Ausnahme session_watch -Follow, Monitor/ScheduleWakeup und der Ausfall des Hooks selbst (sichtbar, nur wo eine Wache starten
# wuerde). Bash|PowerShell laufen wie in settings.json ueber guard_gate.sh und lib/guard_dispatch.ps1 (Pflicht-Nachweis: kein Sperr-Fall
# faellt am Tor durch, auch 'sleep 600' ohne Schluesselwort; scripts/lib/hook_runner.ps1, braucht Git-Bash). Erfundene Eingaben, schreibt
# nur in einen eigenen Temp-Klon des Hook-Ordners.
# Usage:  .\scripts\dev\wait_bound_hook_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
$sandbox = Join-Path $env:TEMP ('wait_bound_hook_' + [guid]::NewGuid().ToString('N'))
$outside = Join-Path $env:TEMP ('wait_bound_outside_' + [guid]::NewGuid().ToString('N'))
$hookDir = Join-Path $sandbox '.claude\hooks'
Copy-HookSet $hookDir @('.claude\hooks\enforce_wait_bound.ps1')
New-Item -ItemType Directory -Force $outside | Out-Null
$hook = Join-Path $hookDir 'enforce_wait_bound.ps1'
$leadFile = Join-Path $sandbox '.claude\lead_session.txt'
[System.IO.File]::WriteAllText($leadFile, "local_lead`r`n")
$failed = 0
$lastOut = ''

function Invoke-Gate([string]$Tool, $ToolInput, [string]$Session = 'local_lead') {
    $payload = @{ tool_name = $Tool; tool_input = $ToolInput; cwd = $sandbox } | ConvertTo-Json -Compress -Depth 6
    $script:lastOut = Invoke-HookProcess -Hook $hook -Payload $payload -Tool $Tool -Env @{ CLAUDE_CODE_HOST_SESSION_ID = $Session } -RemoveGitEnv
    return $script:lastOut -match '"permissionDecision":"deny"'
}
# Monitor und ScheduleWakeup haben einen eigenen Eintrag in settings.json (kein Verteiler): der Hook laeuft direkt, JSON auf stdin.
function Invoke-Direct([string]$Tool, $ToolInput, [string]$Session = 'local_lead') {
    $payload = @{ tool_name = $Tool; tool_input = $ToolInput; cwd = $sandbox } | ConvertTo-Json -Compress -Depth 6
    $psi = New-Object System.Diagnostics.ProcessStartInfo((Get-Process -Id $PID).Path)
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$hook`""
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    foreach ($k in @($psi.EnvironmentVariables.Keys | Where-Object { $_ -like 'GIT_*' })) { $psi.EnvironmentVariables.Remove($k) }
    $psi.EnvironmentVariables['CLAUDE_CODE_HOST_SESSION_ID'] = $Session
    $p = [System.Diagnostics.Process]::Start($psi)
    $err = $p.StandardError.ReadToEndAsync()
    $p.StandardInput.Write($payload); $p.StandardInput.Close()
    $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit(); [void]$err.Wait(5000)
    $script:lastOut = $out
    return $out -match '"permissionDecision":"deny"'
}
function Assert-Case([string]$Name, [bool]$ExpectDeny, [bool]$Got, [string]$Detail = '') {
    if ($Got -eq $ExpectDeny) { Write-Host "  [PASS] $Name" }
    else { Write-Host "  [FAIL] $Name (erwartet deny=$ExpectDeny, got $Got) $Detail" -ForegroundColor Red; $script:failed++ }
}
function Bg([string]$Tool, [string]$Cmd, [string]$Session = 'local_lead') { return (Invoke-Gate $Tool @{ command = $Cmd; run_in_background = $true } $Session) }

$wb = "& '$repo\scripts\dev\watch_bounded.ps1'"
$ps = 'PowerShell'

Write-Host 'Wachen ohne erzwungene Hoechstdauer im Hintergrund: abgelehnt'
Assert-Case 'gh run watch'                                    $true (Bg $ps 'gh run watch 123456789 --exit-status')
Assert-Case 'gh run watch in Schleife (Dauerschleife)'  $true (Bg $ps 'foreach ($i in 111111111,222222222) { gh run watch $i --interval 60 *> $null; "$i " + (gh run view $i --json conclusion) }')
Assert-Case 'Schleife mit Start-Sleep und Abfrage'            $true (Bg $ps 'foreach ($i in 1..120) { $s = Invoke-RestMethod https://api.github.com/x; if ($s.ok) { break }; Start-Sleep 30 }')
Assert-Case 'Bash: until-Schleife mit curl und sleep'         $true (Bg 'Bash' 'until curl -s https://www.githubstatus.com/api/v2/status.json | grep -q none; do sleep 20; done')
Assert-Case 'Bash: nur "sleep 600" (kein Schluesselwort des Tors)' $true (Bg 'Bash' 'sleep 600')
Assert-Case 'PowerShell: nur Start-Sleep 900'                 $true (Bg $ps 'Start-Sleep 900')
Assert-Case 'githubstatus abfragen'                           $true (Bg $ps 'Invoke-RestMethod https://www.githubstatus.com/api/v2/components.json')
Assert-Case 'check_ci_status -Wait in Schleife (je Aufruf 90 min)' $true (Bg $ps "foreach (`$w in 'ci','genericity') { .\scripts\check_ci_status.ps1 -Wait `$w -Sha abc1234 }")
Assert-Case 'Kette: Start-Sleep; check_ci_status -Wait; weiterer Befehl' $true (Bg $ps 'Start-Sleep 30; .\scripts\check_ci_status.ps1 -Wait free-gates -Sha abc1234; .\scripts\main_push_guard.ps1 -Ref abc1234')
Assert-Case 'Schleife mit Zaehler mal Sleep (Rechnung im Text zaehlt nie)' $true (Bg $ps 'foreach ($i in 1..10) { Start-Sleep 60 }')
Assert-Case 'Get-Content -Wait / tail -f'                     $true (Bg $ps 'Get-Content C:\x\log.txt -Wait')
Assert-Case 'Wait-Process'                                    $true (Bg $ps 'Wait-Process -Id 4711')

Write-Host 'Umgehungen durch Verpackung: abgelehnt'
Assert-Case 'pwsh -Command mit doppelten Anfuehrungszeichen'   $true (Bg $ps 'pwsh -NoProfile -Command "gh run watch 5"')
Assert-Case 'pwsh -Command mit einfachen Anfuehrungszeichen'   $true (Bg $ps "pwsh -NoProfile -Command 'gh run watch 5'")
Assert-Case 'verschachtelt: pwsh in pwsh mit escapten Zeichen' $true (Bg $ps 'pwsh -Command "pwsh -Command \"Start-Sleep 600\""')
Assert-Case 'bash -c mit verschachtelten Anfuehrungszeichen'   $true (Bg 'Bash' 'bash -c "bash -c ''sleep 900''"')
Assert-Case 'Variable mit dem Befehl, ausgefuehrt per ScriptBlock' $true (Bg $ps "`$c = 'gh run watch 7'; & ([scriptblock]::Create(`$c))")
Assert-Case 'Invoke-Expression (Text nicht pruefbar)'          $true (Bg $ps "`$c = 'gh run' + ' watch 1'; Invoke-Expression `$c")
Assert-Case 'iex'                                              $true (Bg $ps "iex (`$a + `$b)")
Assert-Case '-EncodedCommand'                                  $true (Bg $ps 'pwsh -EncodedCommand ZwBoACAAcgB1AG4AIAB3AGEAdABjAGgAIAA1AA==')
Assert-Case 'Here-String mit dem Befehl'                       $true (Bg $ps "pwsh -Command @'`ngh run watch 5`n'@")
$loopScript = Join-Path $outside 'wait_loop.ps1'
[System.IO.File]::WriteAllText($loopScript, "while (`$true) { gh run view 5; Start-Sleep 30 }`n")
Assert-Case 'Skript ausserhalb des Repos mit Schleife (Scratchpad)' $true (Bg $ps "& '$loopScript'")
Assert-Case 'dasselbe per pwsh -File und relativ gerufen'      $true (Bg $ps "pwsh -NoProfile -File $loopScript")
$shScript = Join-Path $outside 'wait_loop.sh'
[System.IO.File]::WriteAllText($shScript, "#!/bin/bash`nwhile true; do sleep 30; done`n")
Assert-Case 'Shell-Skript ausserhalb des Repos mit Schleife'    $true (Bg 'Bash' "bash $($shScript.Replace('\', '/'))")

Write-Host 'Starter mit Fristen ueber der Decke oder mit Anhang: abgelehnt'
Assert-Case 'watch_bounded -MaxMinutes 20'                     $true (Bg $ps "$wb -MaxMinutes 20 -Command 'gh run watch 5'")
Assert-Case 'watch_bounded -MaxMinutes 16'                     $true (Bg $ps "$wb -MaxMinutes 16 -Command 'gh run watch 5'")
Assert-Case 'watch_bounded -MaxMinutes 90'                     $true (Bg $ps "$wb -MaxMinutes 90 -Command 'gh run watch 5'")
Assert-Case 'watch_bounded mit angehaengter zweiter Wache'      $true (Bg $ps "$wb -MaxMinutes 12 -Command 'gh run watch 5'; gh run watch 6")
Assert-Case 'check_ci_status -Wait -TimeoutMin 90 (alte Schreibweise)' $true (Bg $ps '.\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234 -TimeoutMin 90')
Assert-Case 'watch_bounded mit $( ) im doppelt gequoteten Befehl (liefe vor dem Starter)' $true (Bg $ps "$wb -Command `"`$(gh run watch 5)`"")
Assert-Case 'Meldung nennt den fertigen erlaubten Aufruf mit dem Befehl darin' $true (Bg $ps 'gh run watch 5 --exit-status')
Assert-Case 'Meldung: watch_bounded.ps1 -MaxMinutes 12 -Command und der Befehl' $true ((Bg $ps 'gh run watch 5 --exit-status') -and ($lastOut -match 'watch_bounded\.ps1' -and $lastOut -match '-MaxMinutes 12 -Command' -and $lastOut -match 'gh run watch 5 --exit-status'))

Write-Host 'Erlaubt: begrenzte Wachen, Arbeit, Ausnahme'
Assert-Case 'watch_bounded -MaxMinutes 12 -Command gh run watch'   $false (Bg $ps "$wb -MaxMinutes 12 -Command 'gh run watch 5'")
Assert-Case 'watch_bounded mit der Kette der Leitung'              $false (Bg $ps "$wb -MaxMinutes 12 -Command 'Start-Sleep 30; .\scripts\check_ci_status.ps1 -Wait free-gates -Sha abc1234; .\scripts\main_push_guard.ps1 -Ref abc1234'")
Assert-Case 'watch_bounded ohne -MaxMinutes (Standard 12 im Skript)' $false (Bg $ps "$wb -Command 'gh run watch 5'")
Assert-Case 'watch_bounded -MaxMinutes 15 (die Decke selbst)'     $false (Bg $ps "$wb -MaxMinutes 15 -Command 'gh run watch 5'")
Assert-Case 'Standard-Wecker: nur schlafen unter der Frist des Starters (-MaxMinutes 12 -Command Start-Sleep 700)' $false (Bg $ps "$wb -MaxMinutes 12 -Command 'Start-Sleep 700'")
Assert-Case 'Standard-Wecker mit dem Pfad des Haupt-Checkouts (Form der Leitung)' $false (Bg $ps "& 'C:\_Repositories\n8n-life-agents\scripts\dev\watch_bounded.ps1' -MaxMinutes 12 -Command 'Start-Sleep 700'")
Assert-Case 'lange Variante: Start-Sleep 1200 ohne Starter: abgelehnt' $true (Bg $ps 'Start-Sleep 1200')
Assert-Case 'lange Variante: Starter mit -MaxMinutes 20 und Start-Sleep 1200: abgelehnt' $true (Bg $ps "$wb -MaxMinutes 20 -Command 'Start-Sleep 1200'")
Assert-Case 'Standard-Wecker mit angehaengtem zweiten Schlaf: abgelehnt' $true (Bg $ps "$wb -MaxMinutes 12 -Command 'Start-Sleep 700'; Start-Sleep 900")
Assert-Case 'Meldung bei einer Wache nennt den Standard-Wecker mit Start-Sleep 700' $true ((Bg $ps 'gh run watch 5') -and $lastOut -match [regex]::Escape("-MaxMinutes 12 -Command 'Start-Sleep 700'"))
Assert-Case 'Bash: pwsh -File watch_bounded.ps1 ...'               $false (Bg 'Bash' "pwsh -NoProfile -File $($repo.Replace('\', '/'))/scripts/dev/watch_bounded.ps1 -MaxMinutes 10 -Command 'gh run watch 5'")
Assert-Case 'check_ci_status -Wait mit mehreren Workflows'         $false (Bg $ps '.\scripts\check_ci_status.ps1 -Wait ci,genericity,free-gates -Sha abc1234')
Assert-Case 'check_ci_status -Wait -MaxMinutes 12'                 $false (Bg $ps '.\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234 -MaxMinutes 12')
Assert-Case 'Set-Location davor, dann check_ci_status -Wait'       $false (Bg $ps 'Set-Location C:\repo; .\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234')
Assert-Case 'session_watch.ps1 -Follow (benannte Ausnahme)'        $false (Bg $ps '.\scripts\dev\session_watch.ps1 -Follow')
Assert-Case 'session_watch -Follow mit angehaengter Wache: abgelehnt' $true (Bg $ps '.\scripts\dev\session_watch.ps1 -Follow; gh run watch 5')
Assert-Case 'Arbeit: Test-Verbund bauen'                           $false (Bg $ps '.\scripts\dev\bootstrap_test_stack.ps1 -Reset')
Assert-Case 'Arbeit: Suiten'                                       $false (Bg $ps '.\scripts\dev\run_free_gates.ps1 -Suites mr_estate')
Assert-Case 'Arbeit: git push'                                     $false (Bg $ps 'git push origin feat/x')
Assert-Case 'Arbeit: Bash docker build'                            $false (Bg 'Bash' 'docker build -t x .')
Assert-Case 'Skript ausserhalb des Repos ohne Wartecode'           $false (Bg $ps "& '$(Join-Path $outside 'ok.ps1')'")
[System.IO.File]::WriteAllText((Join-Path $outside 'ok.ps1'), "Write-Output 'fertig'`n")
Assert-Case 'Skript ausserhalb des Repos ohne Wartecode (Datei da)' $false (Bg $ps "& '$(Join-Path $outside 'ok.ps1')'")

Write-Host 'Nicht betroffen: Vordergrund, andere Sessions'
Assert-Case 'Vordergrund: Start-Sleep 5'                      $false (Invoke-Gate $ps @{ command = 'Start-Sleep 5' })
Assert-Case 'Vordergrund: gh run watch'                       $false (Invoke-Gate $ps @{ command = 'gh run watch 5'; run_in_background = $false })
Assert-Case 'Unter-Session: Wache im Hintergrund frei'        $false (Bg $ps 'gh run watch 5' 'local_child')
Assert-Case 'ohne Session-Kennung: frei'                      $false (Bg $ps 'gh run watch 5' '')
Assert-Case 'Leitung ohne Eintrag (keine lead_session.txt): frei' $false (& { Remove-Item $leadFile -Force; $r = Bg $ps 'gh run watch 5'; [System.IO.File]::WriteAllText($leadFile, "local_lead`r`n"); $r })

Write-Host 'Monitor und ScheduleWakeup'
Assert-Case 'Monitor in der Leitung: abgelehnt, Meldung nennt watch_bounded' $true ((Invoke-Direct 'Monitor' @{ description = 'x'; command = 'gh run watch 5' }) -and $lastOut -match 'watch_bounded\.ps1')
Assert-Case 'Monitor: die Meldung nennt als erstes den Standard-Wecker' $true ((Invoke-Direct 'Monitor' @{ description = 'x' }) -and $lastOut -match 'Start-Sleep 700')
Assert-Case 'Monitor in einer Unter-Session: frei'            $false (Invoke-Direct 'Monitor' @{ description = 'x' } 'local_child')
Assert-Case 'ScheduleWakeup 1800 s: abgelehnt (hoechstens 900)' $true ((Invoke-Direct 'ScheduleWakeup' @{ delaySeconds = 1800; prompt = 'p'; reason = 'r' }) -and $lastOut -match '900')
Assert-Case 'ScheduleWakeup 1800 s: die Meldung nennt den Standard-Wecker' $true ((Invoke-Direct 'ScheduleWakeup' @{ delaySeconds = 1800; prompt = 'p' }) -and $lastOut -match 'Start-Sleep 700')
Assert-Case 'ScheduleWakeup 901 s: abgelehnt'                 $true (Invoke-Direct 'ScheduleWakeup' @{ delaySeconds = 901; prompt = 'p'; reason = 'r' })
Assert-Case 'ScheduleWakeup 900 s: frei'                      $false (Invoke-Direct 'ScheduleWakeup' @{ delaySeconds = 900; prompt = 'p'; reason = 'r' })
Assert-Case 'ScheduleWakeup 600 s: frei'                      $false (Invoke-Direct 'ScheduleWakeup' @{ delaySeconds = 600; prompt = 'p'; reason = 'r' })
Assert-Case 'ScheduleWakeup ohne delaySeconds: abgelehnt'     $true (Invoke-Direct 'ScheduleWakeup' @{ prompt = 'p' })
Assert-Case 'ScheduleWakeup 1800 in einer Unter-Session: frei' $false (Invoke-Direct 'ScheduleWakeup' @{ delaySeconds = 1800 } 'local_child')

Write-Host 'Ausfall des Hooks selbst: sichtbar, nur wo eine Wache starten wuerde'
# (a) kaputte Eingabe (abgeschnittenes JSON) in der Leitung
$bad = '{"tool_name":"PowerShell","tool_input":{"command":"x","run_in_background":true'
$o = Invoke-HookProcess -Hook $hook -Payload $bad -Tool 'PowerShell' -Env @{ CLAUDE_CODE_HOST_SESSION_ID = 'local_lead' } -RemoveGitEnv
Assert-Case 'unlesbare Eingabe in der Leitung: deny mit sichtbarem Grund' $true ($o -match '"permissionDecision":"deny"' -and $o -match 'AUSGEFALLEN') $o
$o = Invoke-HookProcess -Hook $hook -Payload $bad -Tool 'PowerShell' -Env @{ CLAUDE_CODE_HOST_SESSION_ID = 'local_child' } -RemoveGitEnv
Assert-Case 'unlesbare Eingabe in einer Unter-Session: frei' $false ($o -match '"permissionDecision":"deny"')
# Vordergrund-Faelle mit 'git status': ein Befehl ohne Schluesselwort ueberspringt schon das Tor (guard_gate.sh), der Hook liefe gar nicht.
# (b) kaputte Leitungs-Datei (Ordner statt Datei): Hintergrund-Aufruf deny, Vordergrund frei
Remove-Item $leadFile -Force; New-Item -ItemType Directory -Path $leadFile | Out-Null
Assert-Case 'kaputte lead_session.txt, Hintergrund-Aufruf: deny, Meldung "AUSGEFALLEN"' $true ((Bg $ps 'Write-Output hallo') -and $lastOut -match 'AUSGEFALLEN')
Assert-Case 'kaputte lead_session.txt, Vordergrund: frei (keine Sperre aller Arbeit)' $false (Invoke-Gate $ps @{ command = 'git status' })
Remove-Item $leadFile -Recurse -Force; [System.IO.File]::WriteAllText($leadFile, "local_lead`r`n")
# (c) Bibliothek fehlt (Ausnahme beim Laden)
$libFile = Join-Path $hookDir 'lib\wait_bound.ps1'; $libBak = "$libFile.bak"
Move-Item $libFile $libBak
Assert-Case 'Bibliothek fehlt, Hintergrund-Aufruf: deny mit "AUSGEFALLEN"' $true ((Bg $ps 'Write-Output hallo') -and $lastOut -match 'AUSGEFALLEN')
$errLog = Join-Path $sandbox '.local\wait_guard_errors.log'
Remove-Item $errLog -ErrorAction SilentlyContinue
Assert-Case 'Bibliothek fehlt, Vordergrund: frei' $false (Invoke-Gate $ps @{ command = 'git status' })
Assert-Case 'Bibliothek fehlt, Vordergrund: der Fehler steht mit Zeit als Zeile in .local/wait_guard_errors.log (nicht still)' $false (-not ((Test-Path $errLog) -and ((Get-Content $errLog -Raw) -match '\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} .+')))
Assert-Case 'Bibliothek fehlt, Monitor: deny' $true (Invoke-Direct 'Monitor' @{ description = 'x' })
Move-Item $libBak $libFile

Write-Host 'Verdrahtung und ASCII'
$settings = [System.IO.File]::ReadAllText((Join-Path $repo '.claude\settings.json'))
Assert-Case 'settings.json: Eintrag fuer Monitor|ScheduleWakeup mit dem Hook' $false (-not ($settings -match '"matcher":\s*"Monitor\|ScheduleWakeup"' -and $settings -match 'enforce_wait_bound\.ps1'))
Assert-Case 'Verteiler: enforce_wait_bound.ps1 steht in $ShellGuards' $false ((Get-GateGuardNames) -notcontains 'enforce_wait_bound')
foreach ($f in '.claude\hooks\enforce_wait_bound.ps1', '.claude\hooks\lib\wait_bound.ps1') {
    $bytes = [System.IO.File]::ReadAllBytes((Join-Path $repo $f))
    Assert-Case "$f ist ASCII (Hook-Dateien: stdout in der OEM-Codepage)" $false (@($bytes | Where-Object { $_ -gt 127 }).Count -gt 0)
}
$gate = [System.IO.File]::ReadAllText((Join-Path $repo '.claude\hooks\guard_gate.sh'))
Assert-Case 'guard_gate.sh: ein Aufruf mit run_in_background wird nie uebersprungen' $false (-not $gate.Contains('*run_in_background*'))

Remove-Item $sandbox, $outside -Recurse -Force -ErrorAction SilentlyContinue
if ($failed -eq 0) { Write-Host 'PASS wait_bound_hook_test' -ForegroundColor Green } else { Write-Host "wait_bound_hook_test: $failed Fehler" -ForegroundColor Red }
exit $failed
