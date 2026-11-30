#Requires -Version 5.1
# session_status_hook_test.ps1 -- prueft .claude/hooks/session_status.ps1 mit erfundenen Hook-Eingaben in einem Wegwerf-Repo
# samt Worktree: je Ereignis der erwartete Status-Zettel (Vertrag mit scripts/lib/session_watch.ps1), kein Befehlstext und
# keine Pfade im Zettel, bei kaputter Eingabe Exit 0 ohne Zettel, Eigenzeit ueber dem Shell-Start im Rahmen.
# Laeuft mit der Shell, die den Test startet (powershell 5.1 oder pwsh 7). Kein Docker, kein Netz.
# Usage: .\scripts\dev\session_status_hook_test.ps1   Exit-Code = Anzahl roter Faelle.
. (Join-Path $PSScriptRoot '..\lib\ps51_env.ps1')
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\native_process.ps1')

$hook = (Resolve-Path (Join-Path $PSScriptRoot '..\..\.claude\hooks\session_status.ps1') -ErrorAction SilentlyContinue)
if (-not $hook) { Write-Host '[FAIL] .claude/hooks/session_status.ps1 fehlt'; exit 1 }
$hook = $hook.Path
$shell = (Get-Process -Id $PID).Path
$shellArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass')
$script:failed = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "[PASS] $Name" } else { Write-Host "[FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}

Clear-GitEnvironment
$root = Join-Path ([IO.Path]::GetTempPath()) ('sstatus_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$main = Join-Path $root 'repo'
$wt = Join-Path $main '.claude\worktrees\wt-alpha'
$outside = Join-Path $root 'plain'
$savedProject = $env:CLAUDE_PROJECT_DIR
New-Item -ItemType Directory -Force $main, $outside | Out-Null
try {
    Initialize-GitSandbox $main
    $sandbox = $main
    Write-SandboxFile 'a.txt' 'x'
    Invoke-SandboxGit @('add', 'a.txt')
    Invoke-SandboxGit @('commit', '-qm', 'init')
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'alpha', $wt)
    New-Item -ItemType Directory -Force (Join-Path $wt 'sub\deeper') | Out-Null
    $dir = Join-Path $main '.claude\session-status'

    # Ein Hook-Aufruf: Eingabe als JSON ueber stdin, dazu CLAUDE_PROJECT_DIR.
    function Invoke-Hook($Payload, [string]$ProjectDir = $wt) {
        $json = if ($Payload -is [string]) { $Payload } else { $Payload | ConvertTo-Json -Depth 8 -Compress }
        $env:CLAUDE_PROJECT_DIR = $ProjectDir
        return Invoke-NativeStdinBytes -FilePath $shell -ArgumentList ($shellArgs + @('-File', $hook)) -InputText $json -CaptureOutput
    }
    function New-Payload([string]$Id, [string]$Event, [hashtable]$More = @{}) {
        $p = @{ session_id = $Id; hook_event_name = $Event; cwd = $wt; transcript_path = (Join-Path $root 'secret-user\t.jsonl') }
        foreach ($k in $More.Keys) { $p[$k] = $More[$k] }
        return $p
    }
    function Get-Note([string]$Id) {
        $f = Join-Path $dir "$Id.json"
        if (-not (Test-Path $f)) { return $null }
        return [IO.File]::ReadAllText($f) | ConvertFrom-Json
    }
    function Get-NoteText([string]$Id) { return [IO.File]::ReadAllText((Join-Path $dir "$Id.json")) }

    # PostToolUse: Zettel im Haupt-Checkout, genau die vereinbarten Felder.
    $r = Invoke-Hook (New-Payload 's1' 'PostToolUse' @{ tool_name = 'Bash'; tool_input = @{ command = 'prek run --all-files' }; tool_response = 'ok' })
    $n = Get-Note 's1'
    Check 'posttooluse_exit_0' ($r.Code -eq 0) ($r.Output -join ' ')
    Check 'posttooluse_keine_ausgabe' (@($r.Output).Count -eq 0) ($r.Output -join ' ')
    Check 'posttooluse_zettel_im_haupt_checkout' ($null -ne $n)
    Check 'posttooluse_working' ($n.state -eq 'working' -and $n.worktree -eq 'wt-alpha' -and $n.hook -eq 'PostToolUse' -and $n.waiting_for -eq '')
    $fields = @($n.PSObject.Properties.Name | Sort-Object) -join ','
    Check 'felder_genau_wie_vertrag' ($fields -eq 'bg,hook,last_beat,mode,since,state,waiting_for,worktree') $fields
    Check 'bg_leeres_array' ((Get-NoteText 's1') -match '"bg":\s*\[\s*\]')
    Check 'zeiten_utc_iso' ((Get-NoteText 's1') -match '"since":\s*"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"' -and (Get-NoteText 's1') -match '"last_beat":\s*"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"')
    Check 'kein_befehlstext_im_zettel' ((Get-NoteText 's1') -notmatch 'prek|all-files|secret-user|repo')

    # since bleibt bei gleichem Zustand, last_beat wandert.
    $old = (Get-NoteText 's1') -replace '"since":\s*"[^"]*"', '"since":"2020-01-01T00:00:00Z"' -replace '"last_beat":\s*"[^"]*"', '"last_beat":"2020-01-01T00:00:00Z"'
    [IO.File]::WriteAllText((Join-Path $dir 's1.json'), $old)
    $null = Invoke-Hook (New-Payload 's1' 'PostToolUse')
    $t = Get-NoteText 's1'
    Check 'since_bleibt_last_beat_neu' ($t -match '"since":\s*"2020-01-01T00:00:00Z"' -and $t -notmatch '"last_beat":\s*"2020-01-01') $t

    # Stop ohne / mit laufenden Hintergrund-Laeufen.
    $null = Invoke-Hook (New-Payload 's1' 'Stop' @{ background_tasks = @(); last_assistant_message = 'Alles fertig, geheim' })
    $n = Get-Note 's1'
    Check 'stop_ohne_bg_done' ($n.state -eq 'done' -and @($n.bg).Count -eq 0 -and (Get-NoteText 's1') -notmatch 'geheim')
    Check 'zustandswechsel_setzt_since_neu' ((Get-NoteText 's1') -notmatch '"since":\s*"2020')
    $null = Invoke-Hook (New-Payload 's1' 'Stop')
    Check 'stop_ohne_feld_background_tasks_done' ((Get-Note 's1').state -eq 'done')
    # Erfundener Benutzerpfad, erst zur Laufzeit zusammengesetzt (privacy_lint).
    $fakeHome = 'C:' + '\Us' + 'ers'
    $bg = @(
        @{ id = 't1'; type = 'shell'; status = 'running'; description = ("Run prek over $fakeHome\secret-user\repo\x and https://example.com/token"); command = 'prek run --all-files --token hunter2' }
        @{ id = 't2'; type = 'subagent'; status = 'running'; description = ''; agent_type = 'Explore' }
        @{ id = 't3'; type = 'shell'; status = 'completed'; description = 'alt'; command = 'echo' }
    )
    $null = Invoke-Hook (New-Payload 's1' 'Stop' @{ background_tasks = $bg })
    $n = Get-Note 's1'
    $t = Get-NoteText 's1'
    Check 'stop_mit_bg_waiting_bg' ($n.state -eq 'waiting_bg' -and @($n.bg).Count -eq 2) $t
    Check 'bg_kurznamen_und_typ' (@($n.bg)[0].name -match 'Run prek' -and @($n.bg)[0].type -eq 'shell' -and @($n.bg)[1].name -eq 'subagent')
    Check 'bg_name_kurz' (@($n.bg)[0].name.Length -le 40)
    Check 'bg_ohne_befehl_pfad_url' ($t -notmatch 'hunter2|secret-user|example\.com|Users|all-files') $t
    $one = @(@{ id = 't1'; type = 'shell'; status = 'running'; description = 'Warten' })
    $null = Invoke-Hook (New-Payload 's1' 'Stop' @{ background_tasks = $one })
    Check 'bg_bleibt_array_bei_einem' ((Get-NoteText 's1') -match '"bg":\s*\[\s*\{')

    # Waehrend waiting_bg: Unteragent-Werkzeug und idle_prompt aendern den Zustand nicht.
    $null = Invoke-Hook (New-Payload 's1' 'PostToolUse' @{ agent_id = 'a1'; agent_type = 'Explore' })
    $n = Get-Note 's1'
    Check 'unteragent_laesst_waiting_bg' ($n.state -eq 'waiting_bg' -and @($n.bg).Count -eq 1 -and $n.hook -eq 'PostToolUse')
    $null = Invoke-Hook (New-Payload 's1' 'Notification' @{ notification_type = 'idle_prompt'; message = 'Claude is waiting' })
    Check 'idle_prompt_laesst_waiting_bg' ((Get-Note 's1').state -eq 'waiting_bg')

    # Notification.
    $null = Invoke-Hook (New-Payload 's2' 'Notification' @{ notification_type = 'permission_prompt'; message = 'Claude needs your permission to run delete-everything' })
    $n = Get-Note 's2'
    Check 'permission_prompt_blocked' ($n.state -eq 'blocked' -and $n.waiting_for -eq 'permission' -and (Get-NoteText 's2') -notmatch 'delete-everything|needs')
    $null = Invoke-Hook (New-Payload 's2' 'PostToolUse')
    $n = Get-Note 's2'
    Check 'nach_freigabe_wieder_working' ($n.state -eq 'working' -and $n.waiting_for -eq '')
    $null = Invoke-Hook (New-Payload 's2' 'Notification' @{ notification_type = 'idle_prompt' })
    $n = Get-Note 's2'
    Check 'idle_prompt_idle' ($n.state -eq 'idle' -and $n.waiting_for -eq 'input')
    $before = Get-NoteText 's2'
    $null = Invoke-Hook (New-Payload 's2' 'Notification' @{ notification_type = 'auth_success' })
    Check 'andere_notification_ohne_wirkung' ((Get-NoteText 's2') -eq $before)
    $null = Invoke-Hook (New-Payload 's9' 'Notification' @{ notification_type = 'auth_success' })
    Check 'andere_notification_ohne_zettel' ($null -eq (Get-Note 's9'))

    $null = Invoke-Hook (New-Payload 's2' 'StopFailure' @{ error = 'rate_limit'; error_details = '429' })
    Check 'stopfailure_api_error' ((Get-Note 's2').state -eq 'api_error')
    $null = Invoke-Hook (New-Payload 's2' 'SessionEnd' @{ reason = 'other' })
    Check 'sessionend_ended' ((Get-Note 's2').state -eq 'ended')

    # In Desktop-Sessions zeigt CLAUDE_PROJECT_DIR auch aus einem Worktree auf den Haupt-Checkout: der Worktree kommt aus cwd.
    $null = Invoke-Hook (New-Payload 'w1' 'PostToolUse') $main
    Check 'cwd_im_worktree_schlaegt_project_dir' ((Get-Note 'w1').worktree -eq 'wt-alpha') (Get-Note 'w1').worktree
    $null = Invoke-Hook (New-Payload 'w2' 'PostToolUse' @{ cwd = (Join-Path $wt 'sub\deeper') }) $main
    Check 'cwd_im_unterordner_des_worktrees' ((Get-Note 'w2').worktree -eq 'wt-alpha')
    # cwd wandert aus dem Repo oder in ein fremdes: der Worktree bleibt, nichts landet dort.
    $foreign = Join-Path $root 'foreign'
    New-Item -ItemType Directory -Force (Join-Path $foreign '.git') | Out-Null
    $null = Invoke-Hook (New-Payload 'w1' 'Stop' @{ cwd = $outside }) $main
    Check 'cwd_ausserhalb_behaelt_worktree' ((Get-Note 'w1').worktree -eq 'wt-alpha' -and (Get-Note 'w1').state -eq 'done')
    $null = Invoke-Hook (New-Payload 'w1' 'PostToolUse' @{ cwd = $foreign }) $main
    Check 'fremdes_repo_bekommt_nichts' ((Get-Note 'w1').worktree -eq 'wt-alpha' -and (Get-Note 'w1').state -eq 'working' -and -not (Test-Path (Join-Path $foreign '.claude')))
    $null = Invoke-Hook (New-Payload 'w3' 'PostToolUse' @{ cwd = $outside }) $main
    Check 'ohne_zettel_und_cwd_ausserhalb_zaehlt_project_dir' ((Get-Note 'w3').worktree -eq 'repo')
    # Ein Unteragent in eigenem Worktree benennt die Session nicht um.
    $null = Invoke-Hook (New-Payload 'w1' 'PostToolUse' @{ cwd = $main; agent_id = 'a1' }) $main
    Check 'unteragent_aendert_worktree_nicht' ((Get-Note 'w1').worktree -eq 'wt-alpha')

    # Rueckfaelle: Haupt-Checkout, ohne cwd, ohne CLAUDE_PROJECT_DIR, ohne Repo.
    $null = Invoke-Hook (New-Payload 's3' 'PostToolUse' @{ cwd = '' }) (Join-Path $wt 'sub\deeper')
    Check 'ohne_cwd_zaehlt_project_dir' ((Get-Note 's3').worktree -eq 'wt-alpha')
    $null = Invoke-Hook (New-Payload 's4' 'PostToolUse' @{ cwd = $main }) $main
    Check 'haupt_checkout_eigener_name' ((Get-Note 's4').worktree -eq 'repo')
    $null = Invoke-Hook (New-Payload 's5' 'PostToolUse') ''
    Check 'ohne_project_dir_zaehlt_cwd' ((Get-Note 's5').worktree -eq 'wt-alpha')
    $r = Invoke-Hook (New-Payload 's6' 'PostToolUse' @{ cwd = $outside }) $outside
    Check 'ohne_repo_nichts_und_exit_0' ($r.Code -eq 0 -and $null -eq (Get-Note 's6') -and -not (Test-Path (Join-Path $outside '.claude')))

    # Grosse Werkzeug-Ausgabe (ueber der JSON-Grenze von 5.1) liefert trotzdem den Zettel.
    $r = Invoke-Hook (New-Payload 's7' 'PostToolUse' @{ tool_response = ('x' * 3000000) })
    Check 'grosse_eingabe_working' ($r.Code -eq 0 -and (Get-Note 's7').state -eq 'working')

    # Berechtigungs-Modus: nur Buchstaben; fehlt er oder ist er unerwartet, bleibt der bekannte.
    $null = Invoke-Hook (New-Payload 'm1' 'PostToolUse' @{ permission_mode = 'acceptEdits' })
    Check 'modus_steht_im_zettel' ((Get-Note 'm1').mode -eq 'acceptEdits')
    $null = Invoke-Hook (New-Payload 'm1' 'Stop')
    Check 'modus_fehlt_bleibt' ((Get-Note 'm1').mode -eq 'acceptEdits')
    $null = Invoke-Hook (New-Payload 'm1' 'Stop' @{ permission_mode = 'C:\x y"z' })
    Check 'modus_unerwartet_bleibt' ((Get-Note 'm1').mode -eq 'acceptEdits' -and (Get-NoteText 'm1') -notmatch 'C:')
    $null = Invoke-Hook (New-Payload 'm1' 'Notification' @{ notification_type = 'idle_prompt'; permission_mode = 'auto' })
    Check 'modus_wechselt' ((Get-Note 'm1').mode -eq 'auto')
    $r = Invoke-Hook (New-Payload 'm2' 'PostToolUse' @{ permission_mode = 'plan'; tool_response = ('x' * 3000000) })
    Check 'modus_bei_grosser_eingabe' ((Get-Note 'm2').mode -eq 'plan')

    # PostToolUse laeuft async: startet er vor dem Stop-Hook und schreibt erst danach, bleibt der Stop-Zettel stehen.
    $null = Invoke-Hook (New-Payload 'r1' 'PostToolUse')
    $env:CLAUDE_PROJECT_DIR = $wt
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $shell
    $psi.Arguments = (($shellArgs + @('-File', "`"$hook`"")) -join ' ')
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false
    $late = [System.Diagnostics.Process]::Start($psi)
    Start-Sleep -Milliseconds 300
    $null = Invoke-Hook (New-Payload 'r1' 'Stop')
    $late.StandardInput.Write(((New-Payload 'r1' 'PostToolUse') | ConvertTo-Json -Compress)); $late.StandardInput.Close()
    [void]$late.StandardOutput.ReadToEnd(); $late.WaitForExit()
    Check 'spaeter_posttooluse_ueberschreibt_stop_nicht' ((Get-Note 'r1').state -eq 'done') (Get-NoteText 'r1')
    $null = Invoke-Hook (New-Payload 'r1' 'PostToolUse')
    Check 'naechster_posttooluse_wieder_working' ((Get-Note 'r1').state -eq 'working')

    # Kaputte Eingaben: Exit 0, kein Zettel, keine Ausgabe.
    $count = @(Get-ChildItem $dir -File).Count
    $bad = @(
        @{ n = 'kaputtes_json'; in = '{ "session_id": "s8", "hook_event_name": "Stop", ' }
        @{ n = 'leere_eingabe'; in = '' }
        @{ n = 'kein_objekt'; in = '[1,2]' }
        @{ n = 'ohne_session_id'; in = '{"hook_event_name":"Stop"}' }
        @{ n = 'session_id_mit_pfad'; in = '{"session_id":"..\\..\\evil","hook_event_name":"Stop"}' }
        @{ n = 'unbekanntes_ereignis'; in = '{"session_id":"s8","hook_event_name":"PreCompact"}' }
    )
    foreach ($b in $bad) {
        $r = Invoke-Hook $b.in
        Check "$($b.n)_exit_0_ohne_zettel" ($r.Code -eq 0 -and @($r.Output).Count -eq 0 -and @(Get-ChildItem $dir -File).Count -eq $count) ($r.Output -join ' ')
    }
    # Kaputter alter Zettel wird ersetzt; keine Temp-Dateien bleiben liegen.
    [IO.File]::WriteAllText((Join-Path $dir 's1.json'), '{kaputt')
    $null = Invoke-Hook (New-Payload 's1' 'PostToolUse')
    Check 'kaputter_alter_zettel_ersetzt' ((Get-Note 's1').state -eq 'working')
    Check 'keine_temp_dateien' (@(Get-ChildItem $dir -File | Where-Object { $_.Extension -ne '.json' }).Count -eq 0)

    # Laufzeit: Eigenzeit ueber dem Start derselben Shell mit leerer Skriptdatei, abwechselnd gemessen, je Minimum aus 7.
    # Ziel sind unter 200 ms (Ruhe: rund 180). Die Grenze hat Abstand und waechst mit dem Shell-Start, weil Fremdlast
    # (Commit-/Push-Haken, CI) beide streckt: bei 600 ms Start wurden ueber 400 ms Eigenzeit gemessen.
    $empty = Join-Path $root 'empty.ps1'
    [IO.File]::WriteAllText($empty, 'exit 0')
    $json = New-Payload 's1' 'PostToolUse' | ConvertTo-Json -Compress
    $base = @(); $full = @()
    foreach ($i in 1..7) {
        $base += (Measure-Command { $null = Invoke-NativeStdinBytes -FilePath $shell -ArgumentList ($shellArgs + @('-File', $empty)) -InputText $json -CaptureOutput }).TotalMilliseconds
        $full += (Measure-Command { $null = Invoke-Hook $json }).TotalMilliseconds
    }
    $minFull = ($full | Measure-Object -Minimum).Minimum
    $minBase = ($base | Measure-Object -Minimum).Minimum
    $own = $minFull - $minBase
    $limit = [Math]::Max(400, 1.5 * $minBase)
    $timing = "eigen {0:N0} ms, Grenze {1:N0}, gesamt {2:N0}, Shell-Start {3:N0}" -f $own, $limit, $minFull, $minBase
    Check 'eigenzeit_im_rahmen' ($own -lt $limit) $timing
    Write-Host "  Messung: $timing"

    # Lastunabhaengig: ein fremdes Programm je Werkzeug-Aufruf waere der teure Fehler.
    $code = foreach ($f in $hook, (Join-Path $PSScriptRoot '..\lib\session_status.ps1')) {
        [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $f).Path, [ref]$null, [ref]$null).FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { if ($_.GetCommandName()) { $_.GetCommandName() } }
    }
    $external = @($code | Where-Object { $_ -match '^(git|gh|docker|cmd|powershell|pwsh)(\.exe)?$|^(Start-Process|Start-Job|Invoke-WebRequest|Invoke-RestMethod)$' })
    Check 'hook_startet_kein_programm' (@($code).Count -gt 0 -and $external.Count -eq 0) ($external -join ', ')
} finally {
    $env:CLAUDE_PROJECT_DIR = $savedProject
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "session_status_hook_test: $($script:failed) Fehler" -ForegroundColor Red }
else { Write-Host 'session_status_hook_test: OK' -ForegroundColor Green }
exit $script:failed
