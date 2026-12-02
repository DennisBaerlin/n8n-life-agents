#Requires -Version 7.6
# session_watch.ps1 -- reine Entscheidungslogik des Lagebilds (scripts/dev/session_watch.ps1 liest die Quellen und ruft sie).
# Keine Datei-, Prozess- oder Netzzugriffe; der Test scripts/dev/session_watch_test.ps1 fuettert erfundene Werte.
# Quellen in Rangfolge: Status-Zettel -> Herzschlag-/Ausgangs-Dateien -> Rueckfall (Prozessbaum, Transkript, tasks-Ausgabe).
# Fristablauf meldet nur, er beendet nichts.

# Programme, die auf Windows keine CPU verbrauchen, waehrend die Arbeit draussen laeuft: CPU-Stille ist dort kein Haenger.
$script:ExternalLeaves = @('git-remote-https', 'git-remote-http', 'gh', 'docker', 'ssh', 'scp', 'curl')
# Dauerhafte Begleiter jeder CLI-Session; sie belegen keine Arbeit.
$script:IdleProcesses = @('conhost.exe', 'claude.exe')

# Zeitwert aus JSON (DateTime, aus Text-Quellen ISO-Text) oder Epoch-Millisekunden (App-Datei) -> UTC; $null, wenn unlesbar.
function ConvertTo-WatchTime($v) {
    if ($null -eq $v -or "$v" -eq '') { return $null }
    if ($v -is [datetime]) { return $v.ToUniversalTime() }
    if ($v -is [long] -or $v -is [int] -or $v -is [double] -or $v -is [decimal]) { return ([datetime]'1970-01-01T00:00:00').AddMilliseconds([double]$v) }
    $d = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse("$v", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) { return $d.UtcDateTime }
    return $null
}

function Get-LatestTime([object[]]$times) {
    $best = $null
    foreach ($t in $times) { if ($t -and (-not $best -or $t -gt $best)) { $best = $t } }
    $best
}

# Das Repo ist oeffentlich und die Ausgabe landet in Chats: Pfade, Adressen und der Benutzername kommen nie hinein.
function Get-SafeText([string]$text, [int]$max = 60) {
    if (-not $text) { return '' }
    $t = $text -replace '[A-Za-z][A-Za-z0-9+.-]*://\S*', '' -replace '\S*@\S+', '' -replace '(?<![A-Za-z])[A-Za-z]:[\\/]\S*', ''
    $t = $t -replace '\\\\\S+', '' -replace '~[\\/]\S*', '' -replace '(?<![\w.])/(home|Users|root|mnt|[a-z])/\S*', ''
    if ($env:USERNAME) { $t = $t -replace [regex]::Escape($env:USERNAME), '' }
    $t = ($t -replace '\s+', ' ').Trim()
    if ($t.Length -gt $max) { $t = $t.Substring(0, $max) }
    $t
}

# Kurzname eines Prozess-Schritts: Skriptname aus der Befehlszeile, sonst Programmname. Nie die Befehlszeile selbst.
function Get-StepName($proc) {
    $m = [regex]::Matches("$($proc.CommandLine)", '([\w.-]+)\.(ps1|sh|js|py)(?![\w])')
    if ($m.Count) { return Get-SafeText $m[$m.Count - 1].Groups[1].Value }
    Get-SafeText ($proc.Name -replace '\.exe$', '')
}

function Test-CliProcess($p) {
    $p.Name -eq 'claude.exe' -and ($p.ExecutablePath -like '*claude-code*' -or $p.CommandLine -match '--resume[= ]')
}

# Ordnet jeder Session ihren CLI-Prozess zu. Anker ist --resume=<cliSessionId>; eine frisch gestartete Session hat das nicht,
# dann zaehlt die Startzeit gegen createdAt. Mehrdeutig -> kein Prozess (Pid), aber auch nie "weg" (Possible).
function Resolve-CliProcesses($sessions, $procs) {
    $cli = @($procs | Where-Object { Test-CliProcess $_ })
    $result = @{}; $unassigned = @()
    foreach ($p in $cli) {
        $m = [regex]::Match("$($p.CommandLine)", '--resume[= ]"?([A-Za-z0-9_-]+)')
        if ($m.Success) {
            foreach ($s in $sessions) { if ($s.cli -and $s.cli -eq $m.Groups[1].Value) { $result[$s.id] = @{ proc = $p; possible = $true } } }
        } else { $unassigned += $p }
    }
    $candidates = @{}
    foreach ($s in $sessions) {
        if ($result.ContainsKey($s.id)) { continue }
        $c = @()
        if ($s.createdAt) { $c = @($unassigned | Where-Object { $_.Started -ge $s.createdAt.AddMinutes(-1) -and $_.Started -le $s.createdAt.AddMinutes(3) }) }
        $candidates[$s.id] = $c
    }
    foreach ($id in $candidates.Keys) {
        $c = @($candidates[$id])
        $shared = $false
        if ($c.Count -eq 1) { $shared = @($candidates.Keys | Where-Object { $_ -ne $id -and (@($candidates[$_] | ForEach-Object { $_.ProcessId }) -contains $c[0].ProcessId) }).Count -gt 0 }
        $one = $null
        if ($c.Count -eq 1 -and -not $shared) { $one = $c[0] }
        $result[$id] = @{ proc = $one; possible = ($c.Count -gt 0) }
    }
    $result
}

# Nachfahren eines Prozesses. Windows vergibt PIDs neu: Ein Kind zaehlt nur, wenn es nach dem Elternteil gestartet ist.
function Get-ProcessTree($root, $procs) {
    $seen = @{ "$($root.ProcessId)" = $true }
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue(@{ proc = $root; depth = 0 })
    while ($queue.Count) {
        $n = $queue.Dequeue()
        foreach ($p in $procs) {
            if ($p.ParentProcessId -ne $n.proc.ProcessId -or $seen.ContainsKey("$($p.ProcessId)") -or $p.Started -lt $n.proc.Started) { continue }
            $seen["$($p.ProcessId)"] = $true
            $child = @{ proc = $p; depth = $n.depth + 1 }
            $queue.Enqueue($child)
            $child
        }
    }
}

# Arbeitende Nachfahren mit Blatt-Schritt: das tiefste, zuletzt gestartete Programm.
function Get-ProcessWork($root, $procs) {
    $nodes = @(Get-ProcessTree $root $procs | Where-Object { $script:IdleProcesses -notcontains $_.proc.Name })
    if (-not $nodes.Count) { return $null }
    $leaf = ($nodes | Sort-Object @{ e = { $_.depth }; Descending = $true }, @{ e = { $_.proc.Started }; Descending = $true } | Select-Object -First 1).proc
    $pids = @{}
    foreach ($n in $nodes) { $pids["$($n.proc.ProcessId)"] = [double]$n.proc.Cpu }
    @{ pids = $pids; step = (Get-StepName $leaf); external = ($script:ExternalLeaves -contains ($leaf.Name -replace '\.exe$', '')) }
}

# Aktivitaet je PID (die CPU-Summe faellt, wenn ein Kind endet, und taeuscht so): neue oder verschwundene PID oder
# CPU-Zuwachs einer PID. Ohne Verlauf ist nichts bekannt (known=$false); die Messung beginnt dann jetzt.
function Update-ProcessActivity($previous, [hashtable]$pids, [datetime]$now) {
    if (-not $previous) { return @{ activity = $now; known = $false } }
    $changed = @($previous.pids.Keys).Count -ne $pids.Count
    foreach ($k in $pids.Keys) {
        if (-not $previous.pids.ContainsKey($k) -or ($pids[$k] - $previous.pids[$k]) -gt 0.05) { $changed = $true }
    }
    if ($changed -or -not $previous.activity) { return @{ activity = $now; known = $true } }
    @{ activity = $previous.activity; known = $true }
}

# Letzter Werkzeug-Aufruf im Transkript ohne Ergebnis (Name), sonst ''. Nur der letzte Aufruf zaehlt: aeltere abgelehnte
# Aufrufe bleiben ohne Ergebnis stehen. Nur echte Gespraechszeilen, api-request-blob u. a. enthalten Kopien.
# Rueckwaerts gesucht: nur der letzte Aufruf zaehlt, die aelteren Zeilen muessen nicht geparst werden.
function Get-PendingToolUse([string[]]$lines) {
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        if ($lines[$i] -notlike '*"tool_use"*') { continue }
        try { $o = $lines[$i] | ConvertFrom-Json } catch { continue }
        if ($o.type -ne 'assistant' -or -not $o.message.content -or $o.message.content -is [string]) { continue }
        $use = @($o.message.content | Where-Object { $_.type -eq 'tool_use' }) | Select-Object -Last 1
        if (-not $use) { continue }
        for ($j = $i + 1; $j -lt $lines.Count; $j++) {
            if (-not $lines[$j].Contains([string]$use.id)) { continue }
            try { $r = $lines[$j] | ConvertFrom-Json } catch { continue }
            if ($r.type -ne 'user' -or $r.message.content -is [string]) { continue }
            if (@($r.message.content | Where-Object { $_.type -eq 'tool_result' -and $_.tool_use_id -eq $use.id }).Count) { return '' }
        }
        return (Get-SafeText $use.name)
    }
    ''
}

# Fristmarke eines stillen Laufs (selbst lesen / anstossen / Owner); jede Marke ist fuer -Follow ein eigener Wechsel.
function Get-StillLevel([int]$minutes) {
    if ($minutes -ge 30) { return 30 }
    if ($minutes -ge 15) { return 15 }
    10
}

# Zustand einer Session. $in: note (state, since, lastBeat, bg), runs (name, step, started, lastOutput, expectUntil,
# alive, exitCode, ended), cliPossible, work (Get-ProcessWork), activity (Update-ProcessActivity), pending, transcriptAt,
# taskExit, createdAt, edgeAt, ciRed, hasCli. $limits: still, external, grace, rest (Minuten).
function Get-SessionState($in, $limits, [datetime]$now) {
    $age = { param($t) if ($t) { [int][Math]::Max(0, [Math]::Floor(($now - $t).TotalMinutes)) } else { $null } }
    $make = {
        param($state, $since, $step, $level)
        $min = & $age $since
        $label = $state; $key = $state
        if ($state -eq 'still') { $label = "still $min min"; $key = "still:$level" }
        @{ state = $state; label = $label; key = $key; minutes = $min; step = $step }
    }

    $note = $in.note
    $noteState = ''
    if ($note) { $noteState = $note.state }
    $runs = @($in.runs | Where-Object { $_ })
    $isOver = { param($r) $null -ne $r.exitCode -and (-not $r.started -or -not $r.ended -or $r.ended -ge $r.started) }
    # Eine Huelle, deren Lebenszeichen ausbleibt, ist weg: Ihr alter Herzschlag haelt die Session nicht "beschaeftigt".
    $active = @($runs | Where-Object { -not (& $isOver $_) -and (-not $_.alive -or ($now - $_.alive).TotalMinutes -le 5) })
    $lastExit = $runs | Where-Object { & $isOver $_ } | Sort-Object { $_.ended } -Descending | Select-Object -First 1

    $step = ''
    $running = $active | Sort-Object { Get-LatestTime @($_.lastOutput, $_.started) } -Descending | Select-Object -First 1
    if ($running) { $step = if ($running.step) { $running.step } else { $running.name } }
    elseif ($in.work) { $step = $in.work.step }
    elseif ($in.pending) { $step = "wartet auf: $($in.pending)" }
    elseif ($note -and @($note.bg).Count) { $step = @($note.bg)[0] }

    $noteSince = $null
    if ($note) { $noteSince = $note.since }

    if (@('working', 'waiting_bg', 'blocked') -contains $noteState -and -not $in.cliPossible) {
        return & $make 'tot' $note.lastBeat $step
    }
    if ($noteState -eq 'blocked') { return & $make 'blocked' $noteSince 'Freigabe' }
    if ($noteState -eq 'api_error') { return & $make 'rot' $noteSince 'API-Fehler' }
    if ($lastExit -and $lastExit.exitCode -ne 0) {
        # Arbeitet die Session oder ein neuerer Lauf seit dem Fehlschlag, ist er bereits in Arbeit.
        $handled = ($noteState -eq 'working' -and $note.lastBeat -gt $lastExit.ended) -or
            @($active | Where-Object { $_.started -gt $lastExit.ended }).Count
        if (-not $handled) { return & $make 'rot' $lastExit.ended $lastExit.name }
    }
    if ($in.ciRed) { return & $make 'rot' $null $in.ciRed }

    $finished = @('done', 'ended', 'idle') -contains $noteState -and -not $active.Count
    # idle_prompt kann einen Zug ueberschreiben, der noch auf Hintergrund-Laeufe wartet.
    if ($finished -and $noteState -eq 'idle' -and (@($note.bg).Count -or $in.work)) { $finished = $false }
    if ($finished) {
        $state = 'fertig'
        if ($noteSince -and ($now - $noteSince).TotalMinutes -gt $limits.rest) { $state = 'ruht' }
        return & $make $state $noteSince ''
    }

    if (-not $note -and -not $active.Count -and -not $in.work -and -not $in.pending) {
        $last = Get-LatestTime @($in.transcriptAt, $in.edgeAt)
        if ($in.transcriptAt -and ($now - $in.transcriptAt).TotalMinutes -gt $limits.rest) { return & $make 'ruht' $in.transcriptAt '' }
        return & $make 'ohne Zettel' $last ''
    }

    if ($active.Count) {
        $times = @($active | ForEach-Object { Get-LatestTime @($_.lastOutput, $_.started) })
        if ($note) { $times += $note.lastBeat }
        $progress = Get-LatestTime $times
    } else {
        $times = @()
        if ($note) { $times += $note.lastBeat }
        if ($in.pending) { $times += $in.transcriptAt }
        if ($in.work) { $times += $in.activity.activity }
        $progress = Get-LatestTime $times
        # Erste Probe eines lebenden Baums: Es gibt noch keinen Vergleich, also weder Alarm noch eine erfundene Dauer.
        if ($in.work -and -not $in.activity.known) { return & $make 'arbeitet' $null $step }
    }

    $young = ($in.createdAt -and ($now - $in.createdAt).TotalMinutes -lt $limits.grace) -or
        @($active | Where-Object { $_.started -and ($now - $_.started).TotalMinutes -lt $limits.grace }).Count
    $expected = @($active | Where-Object { $_.expectUntil -and $_.expectUntil -gt $now }).Count
    if ($young -or $expected -or -not $progress) { return & $make 'arbeitet' $progress $step }

    $minutes = & $age $progress
    if ($in.work -and $in.work.external) {
        if ($minutes -lt $limits.external) { return & $make 'wartet-extern' $progress $in.work.step }
    } elseif ($minutes -lt $limits.still) { return & $make 'arbeitet' $progress $step }
    & $make 'still' $progress $step (Get-StillLevel $minutes)
}

# Eine Zeile je Zustandswechsel; ein Schrittwechsel innerhalb desselben Zustands ist keiner.
function Compare-WatchRows($previous, $current, [datetime]$now) {
    $time = $now.ToLocalTime().ToString('HH:mm')
    $old = @{}
    foreach ($r in @($previous)) { if ($r) { $old[$r.id] = $r } }
    foreach ($r in @($current)) {
        if (-not $r) { continue }
        $p = $old[$r.id]
        $old.Remove($r.id)
        if ($p -and $p.key -eq $r.key) { continue }
        $from = 'neu'
        if ($p) { $from = $p.label }
        $line = "$time $($r.worktree) $from → $($r.label)"
        if ($r.step) { $line += " ($($r.step))" }
        $line
    }
    foreach ($p in $old.Values) { "$time $($p.worktree) $($p.label) → weg" }
}

function Format-WatchTable($rows, [switch]$Ci, [switch]$Titles) {
    $cols = @(
        @{ h = 'Zustand'; k = 'label' }, @{ h = 'Worktree'; k = 'worktree' }, @{ h = 'seit'; k = 'since' },
        @{ h = 'Schritt'; k = 'step' }, @{ h = 'letzter Lauf'; k = 'run' }, @{ h = 'Commit'; k = 'commit' }
    )
    if ($Ci) { $cols += @{ h = 'CI'; k = 'ci' } }
    $cols += @{ h = 'Hinweis'; k = 'hint' }
    if ($Titles) { $cols += @{ h = 'Titel'; k = 'title' } }
    foreach ($c in $cols) {
        $c.w = $c.h.Length
        foreach ($r in @($rows)) { $c.w = [Math]::Max($c.w, "$($r[$c.k])".Length) }
    }
    ($cols | ForEach-Object { $_.h.PadRight($_.w) }) -join '  '
    foreach ($r in @($rows)) { (($cols | ForEach-Object { "$($r[$_.k])".PadRight($_.w) }) -join '  ') + ' ' }
}
