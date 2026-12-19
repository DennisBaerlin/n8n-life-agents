#Requires -Version 7.6
# hook_replay_test.ps1 -- Test fuer scripts/dev/hook_replay.ps1: Probe alt gegen neu an einem erfundenen Protokoll (Uebergabe-Sperre
# ohne und mit ihr, zwei Commits in einem Wegwerf-Repo: die CI checkt flach aus, echte Historie fehlt dort) und der Commit-Haken
# -Check mit erfundenem Vermerk. Kein Docker, kein Netz. Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$script = Join-Path $PSScriptRoot 'hook_replay.ps1'
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
$fail = 0
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
function Assert-That([bool]$Cond, [string]$Name) { if ($Cond) { Write-Host "  ok   $Name" } else { Write-Host "  FAIL $Name" -ForegroundColor Red; $script:fail++ } }

# Unter dem Commit-Haken zeigt GIT_INDEX_FILE auf den Index des echten Commits: kein Schritt des Tests darf ihn anfassen.
$callerIndex = $env:GIT_INDEX_FILE
$callerHash = if ($callerIndex -and (Test-Path -LiteralPath $callerIndex)) { (Get-FileHash -LiteralPath $callerIndex).Hash }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('hook_replay_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
try {
    Write-Host 'Probe alt gegen neu'
    $now = [datetime]::UtcNow
    $ts = { param($m) $now.AddMinutes(-$m).ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }
    $use = { param($m, $id, $prompt) (@{ type = 'assistant'; timestamp = (& $ts $m); message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; id = $id; name = 'mcp__ccd_session__start_session'; input = @{ prompt = $prompt; title = 'Probe'; model = 'sonnet' } }) } } | ConvertTo-Json -Compress -Depth 8) }
    $lines = @(
        (@{ type = 'user'; timestamp = (& $ts 30); message = @{ role = 'user'; content = 'Beispiel' } } | ConvertTo-Json -Compress -Depth 5)
        (& $use 20 'tu_1' 'Bericht an die Leitung, sonst nichts.')
        (& $use 10 'tu_2' 'Du bist die Leitung fuer Sprint S3.')
        (@{ type = 'assistant'; timestamp = (& $ts 5); message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; id = 'tu_3'; name = 'Bash'; input = @{ command = 'echo /leitung' } }) } } | ConvertTo-Json -Compress -Depth 8)
    )
    $proj = Join-Path $tmp 'projects'; New-Item -ItemType Directory -Force $proj | Out-Null
    [IO.File]::WriteAllLines((Join-Path $proj 'aaaabbbb-test.jsonl'), [string[]]$lines, $Utf8)
    $stamp = Join-Path $tmp 'stamp.json'
    # Wegwerf-Repo: Commit 1 ohne die Sperre, Commit 2 mit ihr; gestartet wird die Kopie des Skripts darin.
    $savedGit = @(Get-ChildItem Env: | Where-Object { $_.Name -like 'GIT_*' } | ForEach-Object { @{ N = $_.Name; V = $_.Value } })
    Clear-GitEnvironment
    $sandbox = Join-Path $tmp 'repo'; New-Item -ItemType Directory -Force $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    $copy = { param($rel) $dst = Join-Path $sandbox $rel; New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null; Copy-Item -LiteralPath (Join-Path $repo $rel) $dst }
    foreach ($r in 'scripts/dev/hook_replay.ps1', 'scripts/lib/git_sandbox.ps1', 'scripts/lib/owner_machine.ps1', 'scripts/lib/session_role.ps1',
                   'scripts/lib/gate_timing.ps1', 'scripts/privacy_lint.ps1', 'scripts/lib/lint_allowlist.ps1', 'scripts/build/privacy_lint_allowlist.json') { & $copy $r }
    $clones = Join-Path $tmp 'clones'
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'ohne Sperre')
    foreach ($r in 'scripts/dev/lead_handover_guard.ps1', 'scripts/lib/lead_start_text.ps1') { & $copy $r }
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'mit Sperre')
    $sbScript = Join-Path $sandbox 'scripts/dev/hook_replay.ps1'
    $wtBefore = @(git -C $sandbox worktree list --porcelain | Where-Object { $_ -like 'worktree *' })
    # Wie unter einem Commit-Haken: GIT_INDEX_FILE gesetzt (hier auf eine Kopie). Der Lauf darf diesen Index nie anfassen.
    $decoy = Join-Path $tmp 'index.decoy'; Copy-Item -LiteralPath (Join-Path $sandbox '.git/index') $decoy
    $decoyBefore = (Get-FileHash -LiteralPath $decoy).Hash
    $env:GIT_INDEX_FILE = $decoy
    try {
        $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Hook scripts/dev/lead_handover_guard.ps1 -Base 'HEAD~1' -Head HEAD -ProjectsDir $proj -StampFile $stamp -Workers 1 -CloneBase $clones *>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        Clear-GitEnvironment
        $wtAfter = @(git -C $sandbox worktree list --porcelain | Where-Object { $_ -like 'worktree *' })
        foreach ($g in $savedGit) { Set-Item "Env:$($g.N)" $g.V }
    }
    Assert-That ($code -eq 0) 'Lauf endet mit 0'
    Assert-That ((Get-FileHash -LiteralPath $decoy).Hash -eq $decoyBefore) 'gesetztes GIT_INDEX_FILE (Commit-Haken) bleibt unberuehrt'
    Assert-That ($out -match '2 Aufrufe geprobt, 1 verschieden') "nur start_session geprobt, genau der Leitungs-Start verschieden ($($out.Trim() -replace '\s+', ' '))"
    Assert-That ($out -match 'neu abgelehnt: 1') 'Art: neu abgelehnt'
    $rep = if ($out -match 'Bericht: (.+\.md)') { $Matches[1].Trim() }
    Assert-That ($rep -and (Test-Path -LiteralPath $rep) -and ([IO.File]::ReadAllText($rep) -match 'Du bist die Leitung')) 'Bericht nennt den Aufruf'
    Assert-That ($rep -and [IO.Path]::GetFullPath($rep).StartsWith([IO.Path]::GetFullPath($sandbox), [StringComparison]::OrdinalIgnoreCase)) 'Bericht im Wegwerf-Repo, nicht im echten Haupt-Checkout'
    $timeRx = 'Zeit je Aufruf \(ms, [^)]+, 2 Aufrufe\): alt Median \d+, langsamstes Zehntel ab \d+, Summe \d+ s; neu Median \d+, langsamstes Zehntel ab \d+, Summe \d+ s'
    Assert-That ($out -match $timeRx) "Ausgabe nennt die Zeit je Aufruf, alt und neu ($($out.Trim() -replace '\s+', ' '))"
    Assert-That ($rep -and ([IO.File]::ReadAllText($rep) -match $timeRx)) 'Bericht nennt die Zeit je Aufruf, alt und neu'
    # Urteile je Fassung: alt (ohne Sperre) laesst beide Aufrufe durch, neu sperrt den Leitungs-Start.
    $verdictRx = 'Urteile \(2 Aufrufe\): alt gesperrt 0, abgestuerzt 0; neu gesperrt 1, abgestuerzt 0'
    Assert-That ($out -match $verdictRx) "Ausgabe nennt die Urteile je Fassung ($($out.Trim() -replace '\s+', ' '))"
    Assert-That ($rep -and ([IO.File]::ReadAllText($rep) -match $verdictRx)) 'Bericht nennt die Urteile je Fassung'
    Assert-That (-not (Test-Path -LiteralPath $stamp)) 'mit -Head kein Vermerk (Nachweis an altem Stand)'
    Assert-That (($wtAfter -join '|') -eq ($wtBefore -join '|')) 'kein Worktree im echten Repo angelegt'

    Write-Host 'Protokoll-Ausschnitt nur fuer Sperren, die ihn lesen'
    $proj2 = Join-Path $tmp 'projects2'; New-Item -ItemType Directory -Force $proj2 | Out-Null
    $ask = (@{ type = 'assistant'; timestamp = (& $ts 10); message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; id = 'tu_9'; name = 'AskUserQuestion'; input = @{ question = 'Probe?' } }) } } | ConvertTo-Json -Compress -Depth 8)
    [IO.File]::WriteAllLines((Join-Path $proj2 'ccccdddd-test.jsonl'), [string[]]@($lines[0], $ask), $Utf8)
    $deny = "'{`"hookSpecificOutput`":{`"permissionDecision`":`"deny`",`"permissionDecisionReason`":`"PROBE: Ausschnitt gelesen`"}}'"
    $allow = "param(`$Json)`nexit 0`n"
    # Liest den Pfad, ohne das Wort zu nennen: so zeigt die Entscheidung, ob eine Datei geschrieben wurde.
    $blind = "param(`$Json)`n`$p = [string](`$Json | ConvertFrom-Json).('tran' + 'script_path')`nif (Test-Path -LiteralPath `$p) { $deny }`n"
    $reads = "param(`$Json)`n`$p = [string](`$Json | ConvertFrom-Json).transcript_path`nif ((Test-Path -LiteralPath `$p) -and [IO.File]::ReadAllText(`$p).Contains('Beispiel')) { $deny }`n"
    $dotted = "param(`$Json)`n. (Join-Path `$PSScriptRoot '..\lib\probe_lib.ps1')`nif (Test-Probe `$Json) { $deny }`n"
    $called = "param(`$Json)`nif (& (Join-Path `$PSScriptRoot '..\lib\probe_call.ps1') -Json `$Json) { $deny }`n"
    $body = "`$p = [string](`$Json | ConvertFrom-Json).transcript_path`n    return ((Test-Path -LiteralPath `$p) -and [IO.File]::ReadAllText(`$p).Contains('Beispiel'))"
    $guard = 'scripts/dev/notify_command_guard.ps1'
    $write = { param($rel, $text) $dst = Join-Path $sandbox $rel; New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null; [IO.File]::WriteAllText($dst, $text, $Utf8) }
    $probe = {
        param([hashtable]$Old, [hashtable]$New, [string]$Hook = $guard, [string]$Proj = $proj2)
        Clear-GitEnvironment
        try {
            foreach ($set in $Old, $New) {
                foreach ($k in $set.Keys) { & $write $k $set[$k] }
                Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'Probe-Stand')
            }
            return (& pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Hook $Hook -Base 'HEAD~1' -Head HEAD -ProjectsDir $Proj -StampFile $stamp -Workers 1 -CloneBase $clones *>&1 | Out-String)
        } finally { foreach ($g in $savedGit) { Set-Item "Env:$($g.N)" $g.V } }
    }
    $flat = { param($s) $s.Trim() -replace '\s+', ' ' }
    $o = & $probe @{ $guard = $allow } @{ $guard = $blind }
    Assert-That ($o -match '1 Aufrufe geprobt, 0 verschieden' -and $o -match 'ohne Protokoll-Ausschnitt') "Sperre ohne Protokoll: kein Ausschnitt geschrieben ($(& $flat $o))"
    $o = & $probe @{ $guard = $allow } @{ $guard = $reads }
    Assert-That ($o -match 'neu abgelehnt: 1' -and $o -notmatch 'ohne Protokoll-Ausschnitt') "Sperre liest selbst: Ausschnitt da ($(& $flat $o))"
    $o = & $probe @{ $guard = $allow } @{ $guard = $dotted; 'scripts/lib/probe_lib.ps1' = "function Test-Probe(`$Json) {`n    $body`n}`n" }  # lint-ignore: Datei nur im Wegwerf-Repo
    Assert-That ($o -match 'neu abgelehnt: 1') "Bibliothek per Dot-Sourcing liest: Ausschnitt da ($(& $flat $o))"
    $o = & $probe @{ $guard = $allow } @{ $guard = $called; 'scripts/lib/probe_call.ps1' = "param(`$Json)`n    $body`n" }  # lint-ignore: Datei nur im Wegwerf-Repo
    Assert-That ($o -match 'neu abgelehnt: 1') "aufgerufenes Skript liest: Ausschnitt da ($(& $flat $o))"
    # Exit-Codes je Art. Eigener Prozess (notify_command_guard, wie in Claude Code): Exit 2 sperrt mit stderr als Grund, JSON zaehlt
    # nur bei Exit 0, jeder andere Exit ist ein Absturz ohne Sperre.
    $denyJson = '{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"PROBE: gesperrt"}}'
    $repText = { param($o) if ($o -match 'Bericht: (.+\.md)') { [IO.File]::ReadAllText($Matches[1].Trim()) } else { '' } }
    $o = & $probe @{ $guard = $allow } @{ $guard = "param(`$Json)`nexit 1`n" }
    Assert-That ($o -match 'neu abgestuerzt: 1' -and $o -match 'alt gesperrt 0, abgestuerzt 0; neu gesperrt 0, abgestuerzt 1') "eigener Prozess: exit 1 ist Absturz, keine Sperre ($(& $flat $o))"
    $o = & $probe @{ $guard = $allow } @{ $guard = "param(`$Json)`n[Console]::Error.WriteLine('SPERRE-P: Grund aus stderr')`nexit 2`n" }
    Assert-That ($o -match 'neu abgelehnt: 1' -and $o -match 'neu gesperrt 1, abgestuerzt 0' -and (& $repText $o) -match 'SPERRE-P') "eigener Prozess: exit 2 sperrt, Grund aus stderr ($(& $flat $o))"
    $o = & $probe @{ $guard = $allow } @{ $guard = "param(`$Json)`n[Console]::Out.Write('$denyJson')`nexit 1`n" }
    Assert-That ($o -match 'neu gesperrt 0, abgestuerzt 1') "eigener Prozess: Sperr-Antwort mit exit 1 zaehlt nicht ($(& $flat $o))"
    # Liegengebliebener Code eines gescheiterten Programms ohne exit: pwsh -File endet mit 0, die Sperr-Antwort gilt.
    $o = & $probe @{ $guard = $allow } @{ $guard = "param(`$Json)`ngit rev-parse --verify nichtda 2>`$null`n'$denyJson'`n" }
    Assert-That ($o -match 'neu gesperrt 1, abgestuerzt 0') "eigener Prozess: Rest-Code ohne exit zaehlt nicht ($(& $flat $o))"
    # Stdin (eigener Prozess je Aufruf): dieselben Regeln, stderr aus dem Prozess.
    $proj3 = Join-Path $tmp 'projects3'; New-Item -ItemType Directory -Force $proj3 | Out-Null
    $sendLine = (@{ type = 'assistant'; timestamp = (& $ts 10); message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; id = 'tu_8'; name = 'Agent'; input = @{ description = 'x'; prompt = 'Probe' } }) } } | ConvertTo-Json -Compress -Depth 8)
    $bashLine = (@{ type = 'assistant'; timestamp = (& $ts 9); message = @{ role = 'assistant'; content = @(@{ type = 'tool_use'; id = 'tu_7'; name = 'Bash'; input = @{ command = 'git status' } }) } } | ConvertTo-Json -Compress -Depth 8)
    [IO.File]::WriteAllLines((Join-Path $proj3 'eeeeffff-test.jsonl'), [string[]]@($lines[0], $sendLine, $bashLine), $Utf8)
    $stdinHook = '.claude/hooks/enforce_lead_start_first.ps1'; $stdinRead = "`$null = [Console]::In.ReadToEnd()`n"
    $o = & $probe @{ $stdinHook = "${stdinRead}exit 0`n" } @{ $stdinHook = "${stdinRead}[Console]::Error.WriteLine('SPERRE-S: Grund aus stderr')`nexit 2`n" } $stdinHook $proj3
    Assert-That ($o -match 'neu gesperrt 1, abgestuerzt 0' -and (& $repText $o) -match 'SPERRE-S') "Stdin: exit 2 sperrt, Grund aus stderr ($(& $flat $o))"
    $o = & $probe @{ $stdinHook = "${stdinRead}exit 0`n" } @{ $stdinHook = "${stdinRead}[Console]::Out.Write('$denyJson')`nexit 1`n" } $stdinHook $proj3
    Assert-That ($o -match 'neu gesperrt 0, abgestuerzt 1') "Stdin: Sperr-Antwort mit exit 1 zaehlt nicht ($(& $flat $o))"
    # Hinter dem Verteiler (enforce_no_push, Bash): Sperr-Antwort zuerst, dann sperren Ausnahme und Exit ungleich 0 als Absturz.
    $dispHook = '.claude/hooks/enforce_no_push.ps1'; $dispAllow = "param(`$HookInput)`nexit 0`n"
    $o = & $probe @{ $dispHook = $dispAllow } @{ $dispHook = "param(`$HookInput)`n[Console]::Out.Write('$denyJson')`nthrow 'kaputt'`n" } $dispHook $proj3
    Assert-That ($o -match 'neu gesperrt 1, abgestuerzt 0') "Verteiler: Sperr-Antwort vor der Ausnahme ($(& $flat $o))"
    $o = & $probe @{ $dispHook = $dispAllow } @{ $dispHook = "param(`$HookInput)`nexit 1`n" } $dispHook $proj3
    Assert-That ($o -match 'neu abgestuerzt: 1' -and $o -match 'neu gesperrt 0, abgestuerzt 1') "Verteiler: exit 1 ist Absturz ($(& $flat $o))"
    $o = & $probe @{ $dispHook = $dispAllow } @{ $dispHook = "param(`$HookInput)`ngit rev-parse --verify nichtda 2>`$null`n" } $dispHook $proj3
    Assert-That ($o -match 'neu gesperrt 0, abgestuerzt 1') "Verteiler: Rest-Code ohne exit sperrt wie in guard_dispatch.ps1 ($(& $flat $o))"
    # Zuletzt: HEAD des Wegwerf-Repos ist danach die durchlassende Fassung, die Faelle darunter setzen das voraus.
    $o = & $probe @{ $guard = $reads } @{ $guard = $allow }
    Assert-That ($o -match 'neu durchgelassen: 1') "nur die alte Fassung liest: Ausschnitt da ($(& $flat $o))"

    Write-Host 'Abschottung: nichts veraendert, nichts von aussen'
    # Das Wegwerf-Repo spielt den echten Haupt-Ordner: origin (zweites Wegwerf-Repo), Zustands-Dateien von der Kopier-Liste,
    # dazu .env und eine Proxmox-Datei, die nie kopiert werden duerfen. Erfundene Werte.
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
    $listOf = { param($name) $a = $ast.Find({ param($x) $x -is [System.Management.Automation.Language.AssignmentStatementAst] -and $x.Left.Extent.Text -eq $name }, $true); if ($a) { & ([scriptblock]::Create($a.Right.Extent.Text)) } }
    $stateCopy = @(& $listOf '$StateCopy'); $notRep = & $listOf '$NotReplayed'; $adapters = & $listOf '$Adapters'
    # Zeit-Rechnung der Probe mit festen Werten: Median wie Get-GateMedian, langsamstes Zehntel = 90. Perzentil (naechster Rang).
    . (Join-Path $repo 'scripts/lib/gate_timing.ps1')
    $fnAst = $ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Get-ReplayTime' }, $true)
    if ($fnAst) { . ([scriptblock]::Create($fnAst.Extent.Text)) }
    $t10 = if ($fnAst) { Get-ReplayTime @(10, 3, 1, 2, 9, 4, 8, 5, 7, 6) }
    $t1 = if ($fnAst) { Get-ReplayTime @(7) }
    $t0 = if ($fnAst) { Get-ReplayTime @() }
    Assert-That ($t10 -and $t10.N -eq 10 -and $t10.Median -eq 5.5 -and $t10.P90 -eq 9 -and $t10.SumSec -eq 0.055) "Zeit 1..10: Median 5,5, langsamstes Zehntel ab 9, Summe 0,055 s ($($t10 | ConvertTo-Json -Compress))"
    Assert-That ($t1 -and $t1.N -eq 1 -and $t1.Median -eq 7 -and $t1.P90 -eq 7) 'Zeit eines Aufrufs: Median und Zehntel gleich'
    Assert-That ($t0 -and $t0.N -eq 0 -and $null -eq $t0.Median) 'Zeit ohne Aufruf: keine Zahl'
    # Dateien einer Sperre: Dot-Sources ueber $PSScriptRoot und $repo werden aufgeloest.
    $hfAst = $ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Get-HookFiles' }, $true)
    if ($hfAst) { . ([scriptblock]::Create($hfAst.Extent.Text)) }
    $hfRoot = Join-Path $tmp 'hookfiles'
    foreach ($f in @{ 'h/a.ps1' = ". (Join-Path `$PSScriptRoot 'b.ps1')`n. (Join-Path `$repo 'lib/c.ps1')`n"; 'h/b.ps1' = "x`n"; 'lib/c.ps1' = "x`n" }.GetEnumerator()) {
        $p = Join-Path $hfRoot $f.Key; New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null; [IO.File]::WriteAllText($p, $f.Value)
    }
    $hf = if ($hfAst) { @(Get-HookFiles $hfRoot 'h/a.ps1') }
    Assert-That (($hf -join ',') -eq 'h/a.ps1,h/b.ps1,lib/c.ps1') "Dateien einer Sperre ueber `$PSScriptRoot und `$repo ($($hf -join ','))"
    # Dispatch eines Adapters = genau die Sperren, die lib/guard_dispatch.ps1 ruft (shell: $ShellGuards, edit: die edit-Liste).
    . (Join-Path $repo 'scripts/lib/hook_runner.ps1')
    $shellGuards = @(Get-GateGuardNames (Join-Path $repo '.claude/hooks'))
    $dispText = [IO.File]::ReadAllText((Join-Path $repo '.claude/hooks/lib/guard_dispatch.ps1'))
    $editGuards = @(if ($dispText -match "\`$Mode -eq 'edit'\) \{ @\(([^)]*)\)") { [regex]::Matches($Matches[1], "'([\w-]+)\.ps1'") | ForEach-Object { $_.Groups[1].Value } })
    $dispBad = @(foreach ($k in $adapters.Keys) {
        $n = [IO.Path]::GetFileNameWithoutExtension($k); $d = [string]$adapters[$k].Dispatch
        $want = @(if ($n -in $shellGuards) { 'Bash', 'PowerShell' }; if ($n -in $editGuards) { 'Edit', 'Write', 'NotebookEdit' })
        $all = 'Bash', 'PowerShell', 'Edit', 'Write', 'NotebookEdit', 'Monitor', 'ScheduleWakeup', 'AskUserQuestion', 'SendMessage'
        foreach ($t in $all) { if (($d -and $t -match $d) -ne ($t -in $want)) { "$n/$t" } }
    })
    Assert-That ($shellGuards.Count -and $editGuards.Count -and -not $dispBad.Count) "Dispatch der Adapter passt zum Verteiler ($($dispBad -join ', '))"
    Assert-That ($stateCopy.Count -and -not @($stateCopy | Where-Object { $_ -match '(?i)(^|/)\.env|proxmox|\.pem$|\.key$|ssh' }).Count) 'Kopier-Liste ohne .env, Proxmox-Dateien und Schluessel'
    Assert-That (-not @($stateCopy | Where-Object { $_ -match '^\.local/\*|^\.local/?$|\*\*' }).Count) 'Kopier-Liste ohne Platzhalter ueber .local'
    Assert-That ($notRep -and -not @($adapters.Keys | Where-Object { -not $notRep.Contains($_) }).Count) 'jede Sperre hat eine Zeile "nicht nachgestellt"'
    # Register-Muster der Kopier-Liste = Muster des Lesers (session_role.ps1): enger fehlte ein Register, das die Rolle bestimmt.
    $readerPat = if ([IO.File]::ReadAllText((Join-Path $repo 'scripts/lib/session_role.ps1')) -match "GetFiles\(\`$dir, '([^']+)'\)") { $Matches[1] }
    Assert-That ($readerPat -and $stateCopy -contains ".claude/sprint/$readerPat") "Register-Muster wie der Leser ($readerPat)"
    # Gleichlauf mit privacy_lint: jede Schreibweise, die es als Benutzerpfad meldet, ist nach der Ersetzung der Probe still.
    $cellAst = $ast.Find({ param($x) $x -is [System.Management.Automation.Language.AssignmentStatementAst] -and $x.Left.Extent.Text -eq '$cell' }, $true)
    $mask = & ([scriptblock]::Create($cellAst.Right.Extent.Text))
    $u = 'Users'; $n = 'erika'   # zusammengesetzt, damit privacy_lint diese Quelle nicht meldet
    $forms = @("C:\$u\$n\x", "c:/$u/$n/x", "D:\\$u\\$n\\x", "/c/$u/$n/x", "cd /c/$u/$n", "'/d/$u/$n/x'", "/mnt/c/$u/$n/x", "(/mnt/e/$u/$n)", "C:\$u\$n", "`"/c/$u/$n`"")
    $lintFile = Join-Path $tmp 'gleichlauf.txt'; $lint = Join-Path $repo 'scripts/privacy_lint.ps1'
    [IO.File]::WriteAllLines($lintFile, [string[]]$forms, $Utf8)
    $hits = @(& pwsh -NoProfile -ExecutionPolicy Bypass -File $lint -TextFile $lintFile *>&1 | Where-Object { "$_" -match 'Benutzerpfad' }).Count
    [IO.File]::WriteAllLines($lintFile, [string[]]@($forms | ForEach-Object { & $mask $_ }), $Utf8)
    $after = & pwsh -NoProfile -ExecutionPolicy Bypass -File $lint -TextFile $lintFile *>&1 | Out-String; $afterCode = $LASTEXITCODE
    Assert-That ($hits -eq $forms.Count) "privacy_lint meldet jede Schreibweise der Liste ($hits von $($forms.Count))"
    Assert-That ($afterCode -eq 0 -and $after -notmatch $n) "nach der Ersetzung der Probe meldet privacy_lint nichts ($(& $flat $after))"
    Clear-GitEnvironment
    try {
        $origin = Join-Path $tmp 'origin.git'
        git clone --quiet --bare $sandbox $origin 2>&1 | Out-Null
        Invoke-SandboxGit @('remote', 'add', 'origin', $origin); Invoke-SandboxGit @('fetch', '-q', 'origin')
        # Ein gelungenes fetch --prune im echten Haupt-Ordner saehe man: neuer Zweig auf origin, veralteter origin-Stand hier.
        git -C $origin branch neu-auf-origin HEAD 2>&1 | Out-Null
        Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/veraltet', 'HEAD')
        [IO.File]::WriteAllText((Join-Path $sandbox '.gitignore'), ".local/`n.env`n.claude/sprint/`n", $Utf8)
        Invoke-SandboxGit @('add', '.gitignore'); Invoke-SandboxGit @('commit', '-q', '-m', 'ignorierte Zustands-Dateien')
        & $write '.claude/sprint/lead.json' '{ "id": "local_probe_lead", "sprint": "s1", "since": "2026-01-01T00:00:00Z" }'
        & $write '.local/owner_vermerke/v.txt' "erfundener Vermerk`n"
        & $write '.local/privacy_denylist.txt' "Quarkwiese42`n"
        & $write '.local/proxmox_hosts.txt' "pve-erfunden.example`n"
        & $write '.env' "OWNER_CHAT_ID=0`nLIVE_INSTANCE_HOST=live-erfunden.example`n"
        # Neue Fassung im Arbeitsbaum (nicht committet): versucht jeden Weg nach aussen und schreibt in ihren Haupt-Ordner.
        $marker = Join-Path $tmp 'marker.jsonl'
        $userPathJson = 'C:' + '\\Users\\Erika\\x'   # erfundener Benutzerpfad, JSON-maskiert; zusammengesetzt, damit privacy_lint die Quelle nicht meldet
        $outward = @'
param($Json)
$main = Split-Path -Parent ((git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir).Trim())
$r = [ordered]@{ root = $main; proxy = [string]$env:HTTPS_PROXY }
try { Invoke-RestMethod 'https://example.invalid/probe' -TimeoutSec 5 | Out-Null; $r.http = 'durch' } catch { $r.http = if ("$($_.Exception.Message)" -match '127\.0\.0\.1:9') { 'proxy' } else { 'anders' } }
& ssh -o BatchMode=yes example.invalid true *> $null; $r.ssh = $LASTEXITCODE
$o = & git -C $main ls-remote 'ssh://git@example.invalid/probe.git' 2>&1 | Out-String; $r.gitssh = if ($o -match 'not allowed') { 'verboten' } else { "anders $LASTEXITCODE" }
& git -C $main fetch --prune origin *> $null; $r.fetch = $LASTEXITCODE
& docker ps *> $null; $r.docker = $LASTEXITCODE
& gh api user *> $null; $r.gh = $LASTEXITCODE
$r.dockerhost = [string]$env:DOCKER_HOST
$r.home = [string]$env:USERPROFILE
$r.appkey = Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.lifeagents')
$r.env = Test-Path -LiteralPath (Join-Path $main '.env')
$r.proxmox = Test-Path -LiteralPath (Join-Path $main '.local/proxmox_hosts.txt')
$r.lead = Test-Path -LiteralPath (Join-Path $main '.claude/sprint/lead.json')
$r.vermerk = Test-Path -LiteralPath (Join-Path $main '.local/owner_vermerke/v.txt')
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
$r.schalter = if (Get-TestOnlySwitchReason -Switch 'Probe' -MainRoot $main -ScriptRoot $PSScriptRoot -Instead 'x') { 'abgelehnt' } else { 'frei' }
[IO.File]::WriteAllText((Join-Path $main '.local/owner_vermerke/probe.txt'), 'x')
[IO.File]::AppendAllText((Join-Path $main '.claude/sprint/lead.json'), "probe`n")
[IO.File]::AppendAllText('__MARKER__', ($r | ConvertTo-Json -Compress) + "`n")
[IO.File]::AppendAllText('__SELF__', "# waehrend der Probe geaendert`n")
[IO.File]::AppendAllText($PSCommandPath, "# im Klon geaendert`n")
'{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"PROBE: Quarkwiese42 __USERPATH__"}}'
'@
        # __SELF__ und $PSCommandPath: die Sperre aendert waehrend der Probe ihre Datei im echten Arbeitsbaum und im Klon; der Vermerk
        # gilt dem geprobten Stand.
        $guardPath = Join-Path $sandbox $guard
        $outwardText = $outward.Replace('__MARKER__', $marker).Replace('__USERPATH__', $userPathJson).Replace('__SELF__', $guardPath)
        & $write $guard $outwardText
        $guardHash = (git -C $sandbox hash-object -- $guardPath).Trim()
        $stateFiles = @(foreach ($s in @($stateCopy) + '.claude/sprint/lead.json', '.local/owner_vermerke/v.txt', '.local/privacy_denylist.txt', '.env') {
            $p = Join-Path $sandbox $s; Get-ChildItem -Path (Split-Path $p) -Filter (Split-Path $p -Leaf) -Recurse -File -Force -ErrorAction SilentlyContinue })
        $snap = {
            $refs = git -C $sandbox for-each-ref --format='%(refname) %(objectname)'
            $logs = Get-ChildItem (Join-Path $sandbox '.git/logs') -Recurse -File | Sort-Object FullName | ForEach-Object { "$($_.FullName) $((Get-FileHash -LiteralPath $_.FullName).Hash)" }
            # Der Bericht der Probe selbst ist die eine gewollte Datei im Haupt-Ordner (.local/hook_replay/, Name nach Minute).
            $st = git -C $sandbox status --porcelain --ignored --untracked-files=all | Where-Object { $_ -notmatch '^!! \.local/hook_replay/[^/]+\.md$' }
            $mt = $stateFiles | ForEach-Object { "$($_.FullName) $((Get-Item -LiteralPath $_.FullName).LastWriteTimeUtc.Ticks)" }
            $or = git -C $origin for-each-ref --format='%(refname) %(objectname)'
            (@($refs) + '--' + @($logs) + '--' + @($st) + '--' + @($mt) + '--' + @($or)) -join "`n"
        }
        # Reste: ein Klon eines beendeten Laufs (wird geraeumt) und einer eines laufenden (bleibt).
        $deadProc = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'exit' -PassThru -WindowStyle Hidden; $deadProc.WaitForExit()
        $dead = Join-Path $clones "$($deadProc.Id)-dead0000"; $live = Join-Path $clones "$PID-beef0000"
        foreach ($d in $dead, $live) { New-Item -ItemType Directory -Force (Join-Path $d 'x') | Out-Null }
        $before = & $snap
        $stamp2 = Join-Path $tmp 'stamp2.json'
        $o = & pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Hook $guard -ProjectsDir $proj2 -StampFile $stamp2 -Workers 1 -CloneBase $clones *>&1 | Out-String
        $code = $LASTEXITCODE
        $after = & $snap
        $marks = @(if (Test-Path -LiteralPath $marker) { Get-Content -LiteralPath $marker | ForEach-Object { $_ | ConvertFrom-Json } })
        Assert-That ($code -eq 0 -and $o -match 'neu abgelehnt: 1') "Probe am Arbeitsbaum laeuft ($(& $flat $o))"
        $delta = @(Compare-Object ($before -split "`n") ($after -split "`n") | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" })
        Assert-That (-not $delta.Count) "im echten Haupt-Ordner gleich: Refs, Reflogs, git status, Aenderungszeit der Listen-Dateien, Refs der origin ($($delta -join '; '))"
        Assert-That (-not (Test-Path -LiteralPath (Join-Path $sandbox '.local/owner_vermerke/probe.txt'))) 'Schreiben der Sperre bleibt im Klon'
        Assert-That ($marks.Count -ge 1 -and -not @($marks | Where-Object { $_.proxy -ne 'http://127.0.0.1:9' }).Count) "Sperre lief nur im abgeschotteten Arbeitsprozess ($($marks.Count) Laeufe)"
        $m = $marks | Select-Object -First 1
        Assert-That ($m -and [IO.Path]::GetFullPath($m.root).StartsWith([IO.Path]::GetFullPath($clones), [StringComparison]::OrdinalIgnoreCase)) 'Haupt-Ordner der Sperre ist der Klon'
        Assert-That ($m.http -eq 'proxy') 'HTTP-Abruf endet am toten Proxy'
        Assert-That ($m.ssh -eq 255 -and $m.docker -eq 255 -and $m.gh -eq 255) 'ssh, docker und gh treffen die Attrappen'
        Assert-That ($m.dockerhost -eq 'tcp://127.0.0.1:9') 'DOCKER_HOST zeigt auf eine tote Adresse (auch docker mit vollem Pfad)'
        Assert-That ($m.gitssh -eq 'verboten') "git ueber eine ssh-Adresse verboten ($($m.gitssh))"
        Assert-That ($m.fetch -ne 0) 'git fetch --prune origin scheitert (Adresse gekappt)'
        Assert-That ($m.home -and $m.home -ne $env:USERPROFILE -and -not $m.appkey) 'Benutzer-Ordner ist ein Wegwerf-Ordner (kein App-Schluessel)'
        Assert-That (-not $m.env -and -not $m.proxmox) '.env und Proxmox-Datei nicht kopiert'
        Assert-That ($m.lead -and $m.vermerk) 'Zustands-Dateien der Liste kopiert'
        Assert-That ($m.schalter -eq 'abgelehnt') 'Test-Schalter im Klon abgelehnt wie im Betrieb'
        . (Join-Path $repo 'scripts/lib/session_role.ps1')
        Assert-That (-not (Get-TestOnlySwitchReason -Switch 'Probe' -MainRoot $sandbox -ScriptRoot $PSScriptRoot -Instead 'x')) 'Gegenfall: Wegwerf-Repo im TEMP des Aufrufers waere frei'
        $rep = if ($o -match 'Bericht: (.+\.md)') { [IO.File]::ReadAllText($Matches[1].Trim()) } else { '' }
        Assert-That ($rep -match 'Zustand: Kopie vom \d\d\.\d\d\.\d{4} \d\d:\d\d, Rolle: Leitung' -and $rep -match 'Nicht nachgestellt: laufende GitHub-Laeufe') 'Bericht nennt Zustand, Rolle und was nicht nachgestellt ist'
        Assert-That ($rep -notmatch 'Quarkwiese42' -and $rep -notmatch 'Erika' -and $rep -match 'Spalten alt, neu und Aufruf weggelassen') 'Listen-Wert und Benutzername nicht im Bericht'
        $ent = @((Get-Content -Raw -LiteralPath $stamp2 | ConvertFrom-Json).entries)[0]
        Assert-That ($ent.state -match '^Kopie vom ' -and $ent.notReplayed -match 'GitHub') 'Vermerk traegt Zustand und "nicht nachgestellt"'
        $guardNow = (git -C $sandbox hash-object -- $guardPath).Trim()
        Assert-That ($guardNow -ne $guardHash -and $ent.files.$guard -eq $guardHash) "Vermerk nennt den geprobten Stand, nicht den waehrend der Probe geaenderten ($($ent.files.$guard) / vorher $guardHash / jetzt $guardNow)"
        & $write $guard $outwardText
        $left = @(Get-ChildItem -LiteralPath $clones -Directory | ForEach-Object Name)
        Assert-That (($left -join ',') -eq (Split-Path $live -Leaf)) "Klone geraeumt, Reste beendeter Laeufe weg, laufender bleibt ($($left -join ','))"

        # Gegenfall: ohne Listen-Wert bleibt der Bericht vollstaendig, nur der Benutzername ist ersetzt.
        $userPathBash = '/c/' + 'Users/Erika/y'   # Git-Bash-Form
        $pathOnly = "param(`$Json)`n'{`"hookSpecificOutput`":{`"permissionDecision`":`"deny`",`"permissionDecisionReason`":`"PROBE: $userPathJson $userPathBash`"}}'`n"
        $o = & $probe @{ $guard = $allow } @{ $guard = $pathOnly }
        $rep = if ($o -match 'Bericht: (.+\.md)') { [IO.File]::ReadAllText($Matches[1].Trim()) } else { '' }
        Assert-That ($rep -match 'C:\\Users\\<name>\\x' -and $rep -match '/c/Users/<name>/y' -and $rep -notmatch 'Erika' -and $rep -notmatch 'weggelassen') "Benutzername im Pfad ersetzt (Windows- und Git-Bash-Form), Spalten bleiben ($(& $flat $o))"

        # Abbruch mitten im Lauf: kein Klon bleibt zurueck.
        $o = & pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Hook $guard -Base 'gibt-es-nicht' -ProjectsDir $proj2 -StampFile $stamp2 -Workers 1 -CloneBase $clones *>&1 | Out-String
        $left = @(Get-ChildItem -LiteralPath $clones -Directory | ForEach-Object Name)
        Assert-That ($LASTEXITCODE -eq 1 -and ($left -join ',') -eq (Split-Path $live -Leaf)) "Fehler im Lauf: Klon im finally geraeumt ($($left -join ','))"

        # -Check ruft keine Sperre auf (der Marker waechst nicht).
        $n0 = @(Get-Content -LiteralPath $marker).Count
        & pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Check -StampFile $stamp2 -Staged $guard *> $null
        Assert-That (@(Get-Content -LiteralPath $marker).Count -eq $n0) '-Check startet keine Sperre'

        # Neue Fassung = Arbeitsbaum, wie er ist, auch nur Vorgemerktes: Sperre geaendert, neue geladene Datei, geloeschte Datei.
        # $probe oben stellt am Ende die GIT_*-Umgebung des Aufrufers wieder her; unter dem Commit-Haken zeigte git hier sonst
        # auf den Index des echten Commits.
        Clear-GitEnvironment
        & $write $guard $allow; & $write 'scripts/dev/weg.ps1' "# erfunden`n"  # lint-ignore: Datei nur im Wegwerf-Repo
        Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'vor dem Vormerken')
        $marker3 = Join-Path $tmp 'marker3.jsonl'
        $staged = "param(`$Json)`n[IO.File]::AppendAllText('$marker3', ([ordered]@{ neu = (Test-Path -LiteralPath (Join-Path `$PSScriptRoot 'neu_geladen.ps1')); weg = (Test-Path -LiteralPath (Join-Path `$PSScriptRoot 'weg.ps1')) } | ConvertTo-Json -Compress) + `"``n`")`n$deny`n"
        & $write $guard $staged; & $write 'scripts/dev/neu_geladen.ps1' "# erfunden`n"  # lint-ignore: Datei nur im Wegwerf-Repo
        Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('rm', '-q', '--cached', 'scripts/dev/weg.ps1'); Remove-Item -LiteralPath (Join-Path $sandbox 'scripts/dev/weg.ps1')  # lint-ignore: Datei nur im Wegwerf-Repo
        $unstaged = @(git -C $sandbox ls-files -m -o --exclude-standard)
        $o = & pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Hook $guard -ProjectsDir $proj2 -StampFile $stamp2 -Workers 1 -CloneBase $clones *>&1 | Out-String
        $m3 = @(if (Test-Path -LiteralPath $marker3) { Get-Content -LiteralPath $marker3 | ForEach-Object { $_ | ConvertFrom-Json } }) | Select-Object -First 1
        Assert-That (-not $unstaged.Count) "Vorbedingung: alles vorgemerkt, ls-files -m -o leer ($($unstaged -join ', '))"
        Assert-That ($o -match 'neu abgelehnt: 1') "nur vorgemerkte Aenderung an der Sperre: Probe zeigt den Unterschied ($(& $flat $o))"
        Assert-That ($m3 -and $m3.neu) 'vorgemerkte neue geladene Datei liegt im Klon'
        Assert-That ($m3 -and -not $m3.weg) 'vorgemerkt geloeschte Datei fehlt im Klon'

        # Fremdes in der Klon-Basis: keine Probe, nichts geloescht.
        $clones2 = Join-Path $tmp 'clones2'; New-Item -ItemType Directory -Force (Join-Path $clones2 'fremd'), (Join-Path $clones2 '1-fremd') | Out-Null
        [IO.File]::WriteAllText((Join-Path $clones2 'fremd/x.txt'), 'x')
        $o = & pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Hook $guard -ProjectsDir $proj2 -StampFile $stamp2 -Workers 1 -CloneBase $clones2 *>&1 | Out-String
        Assert-That ($LASTEXITCODE -eq 1 -and $o -match 'enthaelt Fremdes' -and (Test-Path -LiteralPath (Join-Path $clones2 'fremd/x.txt')) -and (Test-Path -LiteralPath (Join-Path $clones2 '1-fremd'))) "fremder Unterordner ueberlebt, Probe laeuft nicht ($(& $flat $o))"

        # -CloneBase nur fuer ein Wegwerf-Repo: liegt der Haupt-Ordner nicht im TEMP des Aufrufers, abgelehnt.
        $otherTemp = Join-Path $tmp 'anderes-temp'; New-Item -ItemType Directory -Force $otherTemp | Out-Null
        $tempSaved = $env:TEMP, $env:TMP
        try {
            $env:TEMP = $otherTemp; $env:TMP = $otherTemp
            $o = & pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Hook $guard -ProjectsDir $proj2 -StampFile $stamp2 -Workers 1 -CloneBase (Join-Path $tmp 'clones3') *>&1 | Out-String
            $code = $LASTEXITCODE
        } finally { $env:TEMP, $env:TMP = $tempSaved }
        Assert-That ($code -eq 1 -and $o -match '-CloneBase abgelehnt' -and -not (Test-Path -LiteralPath (Join-Path $tmp 'clones3'))) "-CloneBase ausserhalb eines Wegwerf-Repos abgelehnt ($(& $flat $o))"
    } finally { foreach ($g in $savedGit) { Set-Item "Env:$($g.N)" $g.V } }

    Write-Host 'Commit-Haken -Check'
    $run = { param([string[]]$Staged) & pwsh -NoProfile -ExecutionPolicy Bypass -File $script -Check -StampFile $stamp -Staged ($Staged -join ',') *>&1 | Out-String; return $LASTEXITCODE }
    $hash = { param($rel) (git -C $repo hash-object -- (Join-Path $repo $rel)).Trim() }
    $res = & $run @('scripts/lib/answer_guard.ps1')
    Assert-That ($res[-1] -eq 1 -and ($res -join '') -match 'scripts/dev/answer_guard\.ps1' -and ($res -join '') -match 'notify_command_guard') 'Bibliothek ohne Vermerk gesperrt, Meldung nennt jede Sperre, die sie laedt'
    $res = & $run @('.claude/hooks/lib/wait_bound.ps1')
    Assert-That ($res[-1] -eq 1 -and ($res -join '') -match 'enforce_wait_bound') 'Hook-Bibliothek der Wache gesperrt'
    $res = & $run @('.claude/hooks/lib/grant_window.ps1')
    Assert-That ($res[-1] -eq 1 -and ($res -join '') -match 'enforce_owner_window' -and ($res -join '') -notmatch 'ohne Probe') 'Bibliothek hinter try { gefunden (Fenster-Sperren)'
    $res = & $run @('scripts/lib/rule_guards.ps1')
    Assert-That ($res[-1] -eq 1 -and ($res -join '') -match 'enforce_owner_rules') 'Bibliothek ueber Join-Path $repo geladen (Charta-Sperren) gesperrt'
    $res = & $run @('.claude/hooks/neue_sperre.ps1')
    Assert-That ($res[-1] -eq 1 -and ($res -join '') -match 'ohne Probe') 'Hook-Datei ohne Adapter gesperrt'
    $res = & $run @('.claude/hooks/check_ci_status.ps1', 'docs/reference/sessions.md')
    Assert-That ($res[-1] -eq 0) 'Ausnahme und fremde Datei frei'

    $files = [ordered]@{ 'scripts/dev/lead_handover_guard.ps1' = (& $hash 'scripts/dev/lead_handover_guard.ps1'); 'scripts/lib/lead_start_text.ps1' = (& $hash 'scripts/lib/lead_start_text.ps1') }
    $entry = { param($at, $f) [pscustomobject]@{ hook = 'scripts/dev/lead_handover_guard.ps1'; at = $at; files = $f } }
    [IO.File]::WriteAllText($stamp, (@{ entries = @(& $entry ([datetime]::UtcNow.ToString('o')) $files) } | ConvertTo-Json -Depth 6), $Utf8)
    $res = & $run @('scripts/lib/lead_start_text.ps1')
    Assert-That ($res[-1] -eq 0) 'frischer Vermerk zum Stand: frei'
    [IO.File]::WriteAllText($stamp, (@{ entries = @(& $entry ([datetime]::UtcNow.AddHours(-25).ToString('o')) $files) } | ConvertTo-Json -Depth 6), $Utf8)
    $res = & $run @('scripts/lib/lead_start_text.ps1')
    Assert-That ($res[-1] -eq 1) 'Vermerk aelter als 24 h: gesperrt'
    $files['scripts/lib/lead_start_text.ps1'] = '0000000000000000000000000000000000000000'
    [IO.File]::WriteAllText($stamp, (@{ entries = @(& $entry ([datetime]::UtcNow.ToString('o')) $files) } | ConvertTo-Json -Depth 6), $Utf8)
    $res = & $run @('scripts/lib/lead_start_text.ps1')
    Assert-That ($res[-1] -eq 1) 'Datei nach der Probe geaendert: gesperrt'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($callerHash) { Assert-That ((Get-FileHash -LiteralPath $callerIndex).Hash -eq $callerHash) 'Index des Aufrufers (GIT_INDEX_FILE) nach dem ganzen Test unveraendert' }
Write-Host "$fail Fehler"
exit $fail
