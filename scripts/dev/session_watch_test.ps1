#Requires -Version 7.6
# session_watch_test.ps1 -- prueft scripts/dev/session_watch.ps1 und scripts/lib/session_watch.ps1 gegen erfundene
# App-Session-Dateien, Zettel, Herzschlag-Dateien, Transkripte und Prozess-Schnappschuesse in Wegwerf-Ordnern.
# Kein echter Prozess, kein Netz, kein Docker. Laeuft unter PowerShell 7.
# Usage: .\scripts\dev\session_watch_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
$script:roots = @()
$Script = Join-Path $PSScriptRoot 'session_watch.ps1'
$Lib = Join-Path $PSScriptRoot '..\lib\session_watch.ps1'
$Lead = 'local_lead'
$Utf8 = New-Object System.Text.UTF8Encoding($false)

function Check([string]$name, [bool]$ok, $detail) {
    if ($ok) { Write-Host "[PASS] $name" }
    else { Write-Host "[FAIL] $name"; if ($detail) { Write-Host ($detail | Out-String) }; $script:failed++ }
}
function Iso([double]$minAgo) { (Get-Date).ToUniversalTime().AddMinutes(-$minAgo).ToString('o') }
function Epoch([double]$minAgo) { [long](((Get-Date).ToUniversalTime().AddMinutes(-$minAgo) - [datetime]'1970-01-01').TotalMilliseconds) }
function Save([string]$path, [string]$text) {
    New-Item -ItemType Directory -Force (Split-Path -Parent $path) | Out-Null
    [IO.File]::WriteAllText($path, $text, $Utf8)
}
function SaveJson([string]$path, $obj) { Save $path (ConvertTo-Json -InputObject $obj -Depth 8) }

# Ein Szenario ist ein eigener Wegwerf-Ordner; Faelle beeinflussen sich so nicht.
function New-Scenario {
    $r = Join-Path ([IO.Path]::GetTempPath()) ('watch_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force $r | Out-Null
    $script:roots += $r
    SaveJson (Join-Path $r 'sprint\lead.json') @{ id = $Lead; sprint = 's1'; since = '2026-01-01T00:00:00Z' }
    @{ root = $r; procs = New-Object System.Collections.ArrayList }
}
function Add-Session($sc, [string]$name, $opt = @{}) {
    $cli = if ($opt.ContainsKey('cli')) { $opt.cli } else { "cli-$name" }
    $wt = Join-Path $sc.root "wt\$name"
    if (-not $opt.deleted) { New-Item -ItemType Directory -Force $wt | Out-Null }
    $o = @{
        sessionId = "local_$name"; worktreeName = $name; worktreePath = $wt; branch = "feat/$name"
        title = "Titel $name"; isArchived = [bool]$opt.archived; createdAt = (Epoch 300); lastTurnEdgeAt = (Epoch 5)
        spawnedFrom = @{ sessionId = $(if ($opt.spawnedBy) { $opt.spawnedBy } else { $Lead }) }
        pendingSystemReminder = 'KOEDER_PRIVAT'
    }
    if ($cli) { $o.cliSessionId = $cli }
    if ($opt.createdMinAgo) { $o.createdAt = (Epoch $opt.createdMinAgo) }
    SaveJson (Join-Path $sc.root "app\a\b\local_$name.json") $o
}
function Add-Note($sc, [string]$name, [string]$state, [double]$sinceMin, [double]$beatMin, $bg = @()) {
    SaveJson (Join-Path $sc.root "status\cli-$name.json") @{
        state = $state; since = (Iso $sinceMin); last_beat = (Iso $beatMin); worktree = $name
        bg = @($bg | ForEach-Object { @{ name = $_; type = 'shell' } }); waiting_for = $(if ($state -eq 'blocked') { 'permission' } else { '' }); hook = 'Stop'
    }
}
function Add-Run($sc, [string]$name, [string]$run, [double]$startedMin, [double]$outputMin, $opt = @{}) {
    $dir = Join-Path $sc.root "runs\cli-$name"
    $b = @{ started = (Iso $startedMin); last_output = (Iso $outputMin); last_line_kurz = $(if ($opt.line) { $opt.line } else { 'workflow_drift_test' }); expect_until = $null; alive = (Iso 0.2) }
    if ($opt.expectInMin) { $b.expect_until = (Iso (-$opt.expectInMin)) }
    SaveJson (Join-Path $dir "$run.beat.json") $b
    if ($opt.ContainsKey('exit')) { SaveJson (Join-Path $dir "$run.exit.json") @{ exit_code = $opt.exit; started = (Iso $startedMin); finished = (Iso $opt.endedMin); duration_s = 12 } }
}
function Add-Proc($sc, [int]$procId, [int]$parent, [string]$name, [double]$startedMin, [string]$cmd = '', [double]$cpu = 0) {
    $exe = if ($name -eq 'claude.exe') { 'X:\fake\claude-code\1\claude.exe' } else { "X:\fake\$name" }
    [void]$sc.procs.Add(@{ ProcessId = $procId; ParentProcessId = $parent; Name = $name; ExecutablePath = $exe; CommandLine = $cmd; CreationDate = (Iso $startedMin); Cpu = $cpu })
}
function Add-Cli($sc, [int]$procId, [string]$name, [double]$startedMin = 200) { Add-Proc $sc $procId 1 'claude.exe' $startedMin "claude.exe --output-format x --resume=cli-$name" }
function Add-Transcript($sc, [string]$name, [string[]]$lines, [double]$ageMin) {
    $f = Join-Path $sc.root "projects\P--$name\cli-$name.jsonl"
    Save $f (($lines -join "`n") + "`n")
    (Get-Item $f).LastWriteTime = (Get-Date).AddMinutes(-$ageMin)
}
function Add-TaskOutput($sc, [string]$name, [string]$text) { Save (Join-Path $sc.root "tasks\h\cli-$name\tasks\t1.output") $text }
function Set-History($sc, [string]$name, [double]$activityMin, [hashtable]$pids) {
    SaveJson (Join-Path $sc.root 'state.json') @{ sessions = @{ "local_$name" = @{ activity = (Iso $activityMin); pids = $pids } } }
}
function Get-WatchArgs($sc) {
    SaveJson (Join-Path $sc.root 'procs.json') @($sc.procs.ToArray())
    $r = $sc.root
    @{
        AppRoot = (Join-Path $r 'app'); SprintDir = (Join-Path $r 'sprint')
        StatusDir = (Join-Path $r 'status'); RunRoot = (Join-Path $r 'runs'); TasksRoot = (Join-Path $r 'tasks')
        ProjectsRoot = (Join-Path $r 'projects'); ProcessFile = (Join-Path $r 'procs.json'); StateFile = (Join-Path $r 'state.json')
    }
}
function Run-Watch($sc, $extra = @{}) {
    $a = Get-WatchArgs $sc
    foreach ($k in $extra.Keys) { $a[$k] = $extra[$k] }
    try {
        $out = & $Script @a 6>&1 | Out-String -Width 400
        @{ out = $out; rc = $LASTEXITCODE }
    } catch { @{ out = "$_"; rc = -1 } }
}
function Row($res, [string]$state, [string]$wt) { $res.out -match "(?m)^$state\s+$([regex]::Escape($wt))\s" }
function Line($res, [string]$wt) { @($res.out -split "`n" | Where-Object { $_ -match "\s$([regex]::Escape($wt))\s" })[0] }

$use = '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"mcp__Claude_Browser__preview_start","input":{}}]}}'
$res = '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}'
$old = '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t0","name":"Edit","input":{}}]}}'
$blob = '{"type":"api-request-blob","message":{"content":[{"type":"tool_use","id":"t9","name":"SendMessage","input":{}}]}}'
$txt = '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"fertig"}]}}'

try {
    # 1: Zug-Ende mit laufendem Hintergrund-Lauf und frischem Herzschlag
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'
    Add-Note $s 'beta' 'waiting_bg' 30 30 @('prek'); Add-Run $s 'beta' 'prek' 30 1
    $r = Run-Watch $s
    Check '01_waiting_bg_mit_herzschlag_arbeitet' ((Row $r 'arbeitet' 'beta') -and $r.rc -eq 0) $r

    # Hintergrund-Lauf ohne Huelle: Der Kurzname aus dem Zettel ist der Schritt.
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'; Add-Note $s 'beta' 'waiting_bg' 12 12 @('free-gates')
    $r = Run-Watch $s
    Check '01b_zettel_bg_name_ist_schritt' ((Row $r 'still 12 min' 'beta') -and (Line $r 'beta') -match 'free-gates' -and $r.out -notmatch 'System\.|@\{') $r

    # 2: Herzschlag aelter als die Frist; mit expect_until in der Zukunft kein Alarm
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'
    Add-Note $s 'beta' 'waiting_bg' 30 30 @('prek'); Add-Run $s 'beta' 'prek' 30 12
    $r = Run-Watch $s
    Check '02a_herzschlag_alt_still_mit_schritt' ((Row $r 'still 12 min' 'beta') -and $r.out -match 'workflow_drift_test' -and $r.rc -eq 1) $r
    Add-Run $s 'beta' 'prek' 30 12 @{ expectInMin = 15 }
    $r = Run-Watch $s
    Check '02b_expect_until_zukunft_arbeitet' ((Row $r 'arbeitet' 'beta') -and $r.rc -eq 0) $r
    Add-Run $s 'beta' 'prek' 2 12
    $r = Run-Watch $s
    Check '02c_anlauf_kein_alarm' (Row $r 'arbeitet' 'beta') $r

    # 3: Ausgangs-Datei entscheidet
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'
    Add-Note $s 'beta' 'done' 2 2; Add-Run $s 'beta' 'dbtest' 20 4 @{ exit = 1; endedMin = 4 }
    $r = Run-Watch $s
    Check '03a_exit_1_rot' ((Row $r 'rot' 'beta') -and $r.rc -eq 1 -and $r.out -match 'dbtest Exit 1' -and (Line $r 'beta') -match '\s4 min\s') $r
    Add-Run $s 'beta' 'dbtest' 20 4 @{ exit = 0; endedMin = 4 }
    $r = Run-Watch $s
    Check '03b_exit_0_und_done_fertig' ((Row $r 'fertig' 'beta') -and $r.rc -eq 0) $r
    Add-Note $s 'beta' 'working' 1 1; Add-Run $s 'beta' 'dbtest' 20 4 @{ exit = 1; endedMin = 4 }
    $r = Run-Watch $s
    Check '03c_rot_weicht_neuer_arbeit' (Row $r 'arbeitet' 'beta') $r
    Add-Note $s 'beta' 'done' 90 90; Add-Run $s 'beta' 'dbtest' 120 100 @{ exit = 0; endedMin = 100 }
    $r = Run-Watch $s
    Check '03d_lange_fertig_ruht' (Row $r 'ruht' 'beta') $r
    Add-Note $s 'beta' 'api_error' 2 2
    $r = Run-Watch $s
    Check '03e_api_fehler_rot' ((Row $r 'rot' 'beta') -and $r.out -match 'API') $r

    # 4: Zettel sagt laeuft, kein CLI-Prozess
    $s = New-Scenario; Add-Session $s 'beta'; Add-Note $s 'beta' 'working' 20 2
    $r = Run-Watch $s
    Check '04a_ohne_prozess_tot' ((Row $r 'tot' 'beta') -and $r.rc -eq 1) $r
    # Eine frisch gestartete Session hat kein --resume: Zuordnung ueber die Startzeit, nie "tot" geraten.
    $s = New-Scenario; Add-Session $s 'neu' @{ createdMinAgo = 20 }; Add-Note $s 'neu' 'working' 20 2
    Add-Proc $s 100 1 'claude.exe' 19.5 'claude.exe --output-format x'
    $r = Run-Watch $s
    Check '04b_frische_session_ueber_startzeit' (Row $r 'arbeitet' 'neu') $r
    Add-Session $s 'zwilling' @{ createdMinAgo = 20 }; Add-Note $s 'zwilling' 'working' 20 2
    Add-Proc $s 101 1 'claude.exe' 19.5 'claude.exe --output-format x'
    $r = Run-Watch $s
    Check '04c_mehrdeutig_nie_tot' ((Row $r 'arbeitet' 'neu') -and (Row $r 'arbeitet' 'zwilling')) $r

    # 5: haengende Freigabe sofort
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'; Add-Note $s 'beta' 'blocked' 0.1 0.1
    $r = Run-Watch $s
    Check '05_blocked_sofort' ((Row $r 'blocked' 'beta') -and $r.rc -eq 1) $r

    # 6: Rueckfall ueber den Prozessbaum, je PID statt Summe
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'
    Add-Proc $s 101 100 'pwsh.exe' 40 'pwsh -File scripts/dev/workflow_drift_test.ps1' 10
    Add-Proc $s 103 101 'node.exe' 0.5 'node build.js' 1
    Set-History $s 'beta' 25 @{ '101' = 10; '102' = 25 }
    $r = Run-Watch $s
    Check '06a_neuer_pid_trotz_fallender_summe_arbeitet' ((Row $r 'arbeitet' 'beta') -and (Line $r 'beta') -match 'Hooks fehlen') $r
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'
    Add-Proc $s 101 100 'pwsh.exe' 40 'pwsh -File scripts/dev/workflow_drift_test.ps1' 10
    Set-History $s 'beta' 12 @{ '101' = 10 }
    $r = Run-Watch $s
    Check '06b_ohne_cpu_zuwachs_still' ((Row $r 'still 12 min' 'beta') -and $r.out -match 'workflow_drift_test' -and $r.rc -eq 1) $r
    $s.procs[1].Cpu = 11
    $r = Run-Watch $s
    Check '06c_cpu_zuwachs_je_pid_arbeitet' (Row $r 'arbeitet' 'beta') $r
    Remove-Item (Join-Path $s.root 'state.json')
    $r = Run-Watch $s
    Check '06d_ohne_verlauf_seit_unbekannt' ((Row $r 'arbeitet' 'beta') -and (Line $r 'beta') -match '\?') $r
    $r = Run-Watch $s
    Check '06e_zweiter_aufruf_nutzt_verlauf' ((Row $r 'arbeitet' 'beta') -and (Test-Path (Join-Path $s.root 'state.json'))) $r

    # 7: Blatt wartet auf aussen
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'
    Add-Proc $s 101 100 'git.exe' 14 'git push'
    Add-Proc $s 102 101 'git-remote-https.exe' 14 'git remote-https origin https://example.invalid/x.git'
    Set-History $s 'beta' 14 @{ '101' = 0; '102' = 0 }
    $r = Run-Watch $s
    Check '07a_git_remote_wartet_extern' ((Row $r 'wartet-extern' 'beta') -and $r.rc -eq 0) $r
    Set-History $s 'beta' 25 @{ '101' = 0; '102' = 0 }
    $r = Run-Watch $s
    Check '07b_extern_ueber_frist_still' (Row $r 'still 25 min' 'beta') $r

    # 8: tasks-Ausgabe mit Startzeile ist kein Ende, solange der Baum lebt
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'
    Add-Proc $s 101 100 'pwsh.exe' 5 'pwsh -File scripts/dev/run_free_gates.ps1'
    Add-TaskOutput $s 'beta' "Start free gates`n"
    Add-Transcript $s 'beta' @($use, $res, $txt) 5
    $r = Run-Watch $s
    Check '08a_startzeile_ist_nicht_fertig' ((Row $r 'arbeitet' 'beta') -and -not (Row $r 'fertig' 'beta')) $r
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'
    Add-TaskOutput $s 'beta' "x`n[exited with code 3]`n"
    $r = Run-Watch $s
    Check '08b_exit_zeile_als_letzter_lauf' ((Line $r 'beta') -match 'Task Exit 3') $r

    # 9: wiederverwendete PID (Kind aelter als Elternteil) gehoert nicht in den Baum
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta' 30
    Add-Proc $s 102 100 'git-remote-https.exe' 90 'git remote-https'
    $r = Run-Watch $s
    Check '09_alte_pid_nicht_im_baum' (-not (Row $r 'wartet-extern' 'beta') -and $r.out -notmatch 'git-remote') $r

    # 10: Transkript-Rueckfall (kein Zettel, kein Prozess)
    $s = New-Scenario
    foreach ($n in 'haengt', 'frisch', 'ruht') { Add-Session $s $n }
    Add-Session $s 'geloescht' @{ deleted = $true }
    Add-Session $s 'fix_x.1'
    Add-Transcript $s 'haengt' @($use) 120
    Add-Transcript $s 'frisch' @($use) 1
    Add-Transcript $s 'ruht' @($old, $use, $res, $blob, $txt) 600
    Add-Transcript $s 'geloescht' @($use) 120
    Add-Transcript $s 'fix_x.1' @($use) 120
    $r = Run-Watch $s
    Check '10a_exit_zwei' ($r.rc -eq 2) $r
    Check '10b_haengt_gemeldet' ((Row $r 'still 120 min' 'haengt') -and (Line $r 'haengt') -match 'preview_start') $r
    Check '10c_sonderzeichen_im_namen_gemeldet' (Row $r 'still 120 min' 'fix_x.1') $r
    Check '10d_frisch_nicht_still' (Row $r 'arbeitet' 'frisch') $r
    Check '10e_ruht_nicht_still' (Row $r 'ruht' 'ruht') $r
    Check '10f_geloeschter_worktree_ignoriert' ($r.out -notmatch 'geloescht') $r
    $r = Run-Watch $s @{ TailBytes = -5 }
    Check '10g_skriptfehler_exit_255' ($r.rc -eq 255) $r

    # 11: App-Datei als Quelle
    $s = New-Scenario
    Add-Session $s 'ohnecli' @{ cli = '' }
    Add-Session $s 'archiviert' @{ archived = $true }
    Add-Session $s 'fremd' @{ spawnedBy = 'local_andere' }
    Add-Session $s 'liste' @{ spawnedBy = 'local_andere' }
    SaveJson (Join-Path $s.root 'sprint\s1.json') @{ sprint = 's1'; pakete = @(@{ paket = 'x'; state = 'laeuft'; session = 'local_liste' }, @{ paket = 'y'; state = 'fertig'; session = 'local_regfertig' }) }
    Add-Session $s 'regfertig' @{ spawnedBy = 'local_andere' }
    Save (Join-Path $s.root 'sub_sessions.txt') "local_altliste`n"
    Add-Session $s 'altliste' @{ spawnedBy = 'local_andere' }
    Save (Join-Path $s.root 'app\a\b\local_kaputt.json') '{ kein json'
    $r = Run-Watch $s
    Check '11a_ohne_cli_id_hinweis_kein_abbruch' ($r.rc -eq 0 -and (Line $r 'ohnecli') -match 'Quelle unlesbar') $r
    Check '11b_archiviert_und_fremd_fehlen' ($r.out -notmatch 'archiviert' -and $r.out -notmatch 'fremd') $r
    Check '11c_register_laeuft_zaehlt' ([bool](Line $r 'liste')) $r
    Check '11c_register_fertig_und_alte_liste_zaehlen_nicht' (-not (Line $r 'regfertig') -and -not (Line $r 'altliste')) $r
    Check '11d_kaputte_datei_gemeldet' ($r.out -match 'Quelle unlesbar: 1') $r

    $s = New-Scenario; Add-Session $s 'fremd' @{ spawnedBy = 'local_andere' }
    $r = Run-Watch $s
    Check '11e_keine_session_leere_tabelle' ($r.rc -eq 0 -and $r.out -match 'Keine beobachtete Unter-Session') $r

    # 12: -Follow meldet je Zustandswechsel genau eine Zeile
    $has = Test-Path $Lib
    if ($has) { . $Lib }
    $now = (Get-Date).ToUniversalTime()
    $mk = { param($state, $level, $step) @{ id = 'local_beta'; worktree = 'beta'; state = $state; label = $(if ($level) { "$state $level min" } else { $state }); key = "$state$level"; step = $step } }
    if ($has) {
        $n0 = @(Compare-WatchRows @(& $mk 'arbeitet' 0 'a') @(& $mk 'arbeitet' 0 'b') $now)
        $n1 = @(Compare-WatchRows @(& $mk 'arbeitet' 0 'a') @(& $mk 'still' 10 'workflow_drift_test') $now)
        $n2 = @(Compare-WatchRows @(& $mk 'still' 10 'x') @(& $mk 'still' 15 'x') $now)
        $n3 = @(Compare-WatchRows @() @(& $mk 'arbeitet' 0 'a') $now)
        $n4 = @(Compare-WatchRows @(& $mk 'fertig' 0 '') @() $now)
    }
    Check '12a_schrittwechsel_keine_zeile' ($has -and $n0.Count -eq 0) $n0
    Check '12b_wechsel_genau_eine_zeile' ($has -and $n1.Count -eq 1 -and $n1[0] -match '^\d\d:\d\d beta arbeitet .+ still 10 min \(workflow_drift_test\)$') $n1
    Check '12c_naechste_fristmarke_eine_zeile' ($has -and $n2.Count -eq 1 -and $n2[0] -match 'still 15 min') $n2
    Check '12d_neu_und_weg' ($has -and $n3.Count -eq 1 -and $n3[0] -match 'neu .+ arbeitet' -and $n4.Count -eq 1 -and $n4[0] -match 'weg') (@($n3) + @($n4))
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'; Add-Note $s 'beta' 'blocked' 1 1
    $r = Run-Watch $s @{ Follow = $true; MaxIterations = 2; IntervalSeconds = 0 }
    Check '12e_follow_ohne_wechsel_nur_tabelle' ($r.rc -eq 0 -and @($r.out -split "`n" | Where-Object { $_ -match '\sbeta\s' }).Count -eq 1) $r

    # 13: Datenschutz der Ausgabe
    $s = New-Scenario; Add-Session $s 'beta'; Add-Cli $s 100 'beta'
    # Zur Laufzeit zusammengesetzt, sonst haelt privacy_lint den Koeder selbst fuer einen echten Benutzerpfad.
    $bait = 'C:\' + 'Users\KOEDERPFAD'
    Add-Proc $s 101 100 'git-remote-https.exe' 5 "git remote-https origin https://KOEDERUSER@example.invalid/KOEDERREPO.git $bait\x"
    Add-Note $s 'beta' 'waiting_bg' 5 5 @('push'); Add-Run $s 'beta' 'push' 20 15 @{ line = "$bait\skript.ps1 https://example.invalid/KOEDERREPO" }
    Add-TaskOutput $s 'beta' "https://example.invalid/KOEDERREPO`n"
    $r = Run-Watch $s
    Check '13a_keine_pfade_urls_koeder' ($r.out -notmatch 'KOEDER' -and $r.out -notmatch '://' -and $r.out -notmatch '[A-Za-z]:\\' -and (Line $r 'beta')) $r
    Check '13b_titel_nur_auf_wunsch' ($r.out -notmatch 'Titel beta' -and (Run-Watch $s @{ Titles = $true }).out -match 'Titel beta') $r

    # 15: Berechtigungs-Modus gegen den der Leitung (ihr Zettel unter ihrer cliSessionId)
    $s = New-Scenario
    Add-Session $s 'lead'
    foreach ($n in 'beta', 'gamma', 'delta') { Add-Session $s $n; Add-Note $s $n 'done' 1 1 }
    foreach ($m in @(@('lead', 'auto'), @('beta', 'acceptEdits'), @('gamma', 'auto'), @('delta', 'x y'))) {
        $f = Join-Path $s.root "status\cli-$($m[0]).json"
        $o = if (Test-Path $f) { [IO.File]::ReadAllText($f) | ConvertFrom-Json } else { [pscustomobject]@{ state = 'working'; since = (Iso 1); last_beat = (Iso 1) } }
        $o | Add-Member -NotePropertyName mode -NotePropertyValue $m[1] -Force
        SaveJson $f $o
    }
    $r = Run-Watch $s
    Check '15a_abweichender_modus_markiert' ((Line $r 'beta') -match 'Modus acceptEdits \(Leitung auto\)') $r
    Check '15b_gleicher_modus_ohne_hinweis' ((Line $r 'gamma') -and (Line $r 'gamma') -notmatch 'Modus') $r
    Check '15c_unerwarteter_modus_nicht_gezeigt' ((Line $r 'delta') -and (Line $r 'delta') -notmatch 'Modus') $r
    Check '15d_leitung_nicht_beobachtet' ($r.out -notmatch '\slead\s') $r
    Remove-Item (Join-Path $s.root 'status\cli-lead.json')
    Check '15e_ohne_leitungs_zettel_kein_hinweis' ((Run-Watch $s).out -notmatch 'Modus') $r

    # 14: nur lesend
    $bad = 'Stop-Process', 'taskkill', '\.Kill\(', 'Stop-Service', 'Stop-Job', 'docker\s+(stop|rm|kill)', 'Invoke-CimMethod', '\bkill\s'
    $text = @($Script, $Lib) | Where-Object { Test-Path $_ } | ForEach-Object { [IO.File]::ReadAllText($_) }
    $hits = @($bad | Where-Object { ($text -join "`n") -match $_ })
    Check '14_skript_ohne_beendende_befehle' (@($text).Count -eq 2 -and $hits.Count -eq 0) $hits
} finally {
    foreach ($r in $script:roots) { Remove-Item -Recurse -Force $r -ErrorAction SilentlyContinue }
}
if ($script:failed) { Write-Host "$($script:failed) rot" -ForegroundColor Red } else { Write-Host 'alle gruen' -ForegroundColor Green }
exit $script:failed
