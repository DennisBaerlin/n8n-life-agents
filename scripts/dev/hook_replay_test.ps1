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
    foreach ($r in 'scripts/dev/hook_replay.ps1', 'scripts/lib/git_sandbox.ps1', 'scripts/lib/owner_machine.ps1', 'scripts/lib/session_role.ps1') { & $copy $r }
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
        $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Hook scripts/dev/lead_handover_guard.ps1 -Base 'HEAD~1' -Head HEAD -ProjectsDir $proj -StampFile $stamp -Workers 1 *>&1 | Out-String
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
    Assert-That (-not (Test-Path -LiteralPath $stamp)) 'mit -Head kein Vermerk (Nachweis an altem Stand)'
    Assert-That (($wtAfter -join '|') -eq ($wtBefore -join '|')) 'losgeloeste Worktrees wieder entfernt'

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
        param([hashtable]$Old, [hashtable]$New)
        Clear-GitEnvironment
        try {
            foreach ($set in $Old, $New) {
                foreach ($k in $set.Keys) { & $write $k $set[$k] }
                Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'Probe-Stand')
            }
            return (& pwsh -NoProfile -ExecutionPolicy Bypass -File $sbScript -Hook $guard -Base 'HEAD~1' -Head HEAD -ProjectsDir $proj2 -StampFile $stamp -Workers 1 *>&1 | Out-String)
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
    $o = & $probe @{ $guard = $reads } @{ $guard = $allow }
    Assert-That ($o -match 'neu durchgelassen: 1') "nur die alte Fassung liest: Ausschnitt da ($(& $flat $o))"

    Write-Host 'Commit-Haken -Check'
    $run = { param([string[]]$Staged) & pwsh -NoProfile -ExecutionPolicy Bypass -File $script -Check -StampFile $stamp -Staged ($Staged -join ',') *>&1 | Out-String; return $LASTEXITCODE }
    $hash = { param($rel) (git -C $repo hash-object -- (Join-Path $repo $rel)).Trim() }
    $res = & $run @('scripts/lib/answer_guard.ps1')
    Assert-That ($res[-1] -eq 1 -and ($res -join '') -match 'scripts/dev/answer_guard\.ps1' -and ($res -join '') -match 'notify_command_guard') 'Bibliothek ohne Vermerk gesperrt, Meldung nennt jede Sperre, die sie laedt'
    $res = & $run @('.claude/hooks/lib/wait_bound.ps1')
    Assert-That ($res[-1] -eq 1 -and ($res -join '') -match 'enforce_wait_bound') 'Hook-Bibliothek der Wache gesperrt'
    $res = & $run @('.claude/hooks/lib/grant_window.ps1')
    Assert-That ($res[-1] -eq 1 -and ($res -join '') -match 'enforce_owner_window' -and ($res -join '') -notmatch 'ohne Probe') 'Bibliothek hinter try { gefunden (Fenster-Sperren)'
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
Write-Host "$fail Fehler"
exit $fail
