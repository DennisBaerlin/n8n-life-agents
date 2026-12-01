#Requires -Version 5.1
# container_lock.ps1 -- Sperre je Test-Container (Test-DB, n8n-Substrat): ein Lauf haelt seinen Container, ein zweiter bricht
# mit klarer Meldung ab. Zwei Laeufe auf demselben Container zerstoeren sich gegenseitig (db_test baut die DB neu, eine Suite
# leert den Telegram-Mitschnitt der anderen). Laden per Dot-Sourcing.
#   Enter-TestContainerLock <name> [-Purpose <text>]   nimmt die Sperre fuer die Lebensdauer dieses Prozesses (keine Freigabe noetig)
# Sperrdatei: %TEMP%\lifeagents-container-locks\<name>.lock (rechnerweit, alle Worktrees sehen sie; TEST_CONTAINER_LOCK_DIR nur
# fuer den Test). Inhalt: PID, Startzeit des Prozesses (Ticks UTC), Zweck, Beginn. Angelegt mit CreateNew (atomar).
# Frei ist die Sperre, wenn der haltende Prozess tot ist oder die PID inzwischen einem anderen Prozess gehoert (Startzeit weicht ab).
# Durch laufen: derselbe Prozess (eine Suite per & im Lauf von run_free_gates) und jeder Nachfahre der haltenden Kette: der Halter
# schreibt <name>=<pid> nach TEST_CONTAINER_LOCKS, Kind-Prozesse erben die Variable.
# Interaktives Terminal (Owner startet ein Skript direkt): nur Pruefung gegen fremde Sperren, keine eigene (Test-TestInteractiveHost).
# Test: scripts/dev/container_lock_test.ps1.

function Get-TestContainerLockDir {
    if ($env:TEST_CONTAINER_LOCK_DIR) { return $env:TEST_CONTAINER_LOCK_DIR }
    return (Join-Path ([System.IO.Path]::GetTempPath()) 'lifeagents-container-locks')
}

# Startzeit eines Prozesses in Ticks (UTC); 0 = tot oder nicht pruefbar. Eigene Laeufe sind Prozesse desselben Benutzers, ihre
# Startzeit ist lesbar; ist sie es nicht, gehoert die PID inzwischen einem fremden (z. B. erhoehten) Prozess -> verwaist.
function Get-TestProcessStartTicks([int]$ProcessId) {
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return [long]0 }
    try { return [long]$p.StartTime.ToUniversalTime().Ticks } catch { return [long]0 }
}

# Inhalt der Sperrdatei; $null, solange sie leer oder halb geschrieben ist (PID fehlt oder ist kein echter Prozess).
function Read-TestContainerLock([string]$File) {
    try {
        $lines = @([System.IO.File]::ReadAllLines($File))
        if ($lines.Count -lt 2 -or [int]$lines[0] -le 0) { return $null }
        return [pscustomobject]@{ Pid = [int]$lines[0]; Ticks = [long]$lines[1]; Purpose = [string]$lines[2]; Started = [string]$lines[3]; Raw = ($lines -join "`n") }
    } catch { return $null }
}

# Interaktives Terminal (ohne -File/-Command/-NonInteractive): Skripte laufen im Prozess des Terminals, eine Sperre bis zum
# Prozessende hielte den Container, bis das Terminal geschlossen wird. Dort wird nur geprueft, nicht gesperrt.
# -NoExit bleibt interaktiv, auch mit -Command: So startet das Terminal der Desktop-App seine Shell (laedt per -Command die
# Terminal-Einbindung), und ohne diese Ausnahme hielt das offene Terminal die Sperre stundenlang.
function Test-TestInteractiveHost([string[]]$CommandLine = [Environment]::GetCommandLineArgs()) {
    $args0 = @($CommandLine | Select-Object -Skip 1)
    if ($args0 | Where-Object { $_ -match '^-(?i:noni(n(t(e(r(a(c(t(i(ve?)?)?)?)?)?)?)?)?)?)$' }) { return $false }
    if ($args0 | Where-Object { $_ -match '^-(?i:noe(x(it?)?)?)$' }) { return $true }
    return -not ($args0 | Where-Object { $_ -match '^-(?i:f(ile)?|c(o(m(m(a(nd?)?)?)?)?)?|e(c|n(c(o(d(e(d(c(o(m(m(a(nd?)?)?)?)?)?)?)?)?)?)?)?)?)$' })
}

function Enter-TestContainerLock {
    param([Parameter(Mandatory)][string]$Container, [string]$Purpose)
    if (-not $Purpose) {
        $caller = @(Get-PSCallStack | Where-Object { $_.ScriptName } | Select-Object -Last 1)
        $Purpose = if ($caller) { Split-Path -Leaf $caller[0].ScriptName } else { 'unbekannt' }
    }
    $dir = Get-TestContainerLockDir
    $null = [System.IO.Directory]::CreateDirectory($dir)
    $file = Join-Path $dir (($Container -replace '[^\w.-]', '_') + '.lock')
    $held = @([string]$env:TEST_CONTAINER_LOCKS -split ';' | Where-Object { $_ })
    $busy = { param($i) "Container '$Container' ist belegt: $($i.Purpose) (PID $($i.Pid), seit $($i.Started)). Zwei Laeufe auf demselben Container zerstoeren sich gegenseitig (DB neu gebaut, Mitschnitt geleert). Abwarten oder eigene Container setzen (N8NTEST_CONTAINER/N8NTEST_PORT, DBTEST_CONTAINER/DBTEST_PG_PORT; CLAUDE.md *Scripts*)." }
    if (Test-TestInteractiveHost) {
        $info = Read-TestContainerLock $file
        if ($info -and $info.Pid -ne $PID -and $held -notcontains "$Container=$($info.Pid)") {
            $ticks = Get-TestProcessStartTicks $info.Pid
            if ($ticks -ne 0 -and $ticks -eq $info.Ticks) { throw (& $busy $info) }
        }
        return
    }
    for ($try = 0; $try -lt 25; $try++) {
        try {
            $fs = [System.IO.File]::Open($file, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
            try {
                $myTicks = Get-TestProcessStartTicks $PID
                $text = "$PID`n$myTicks`n$Purpose`n$([datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss'))`n"
                $bytes = [System.Text.Encoding]::ASCII.GetBytes($text)
                $fs.Write($bytes, 0, $bytes.Length)
            } finally { $fs.Dispose() }
            $env:TEST_CONTAINER_LOCKS = (@($held | Where-Object { $_ -notlike "$Container=*" }) + "$Container=$PID") -join ';'
            return
        } catch [System.IO.IOException] {
            $info = Read-TestContainerLock $file
            if (-not $info) {
                # Gerade im Schreiben; laenger als 10 s leer heisst: der Schreiber starb zwischen Anlegen und Schreiben.
                $age = [datetime]::UtcNow - [System.IO.File]::GetLastWriteTimeUtc($file)
                if ($age.TotalSeconds -gt 10) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue } else { Start-Sleep -Milliseconds 200 }
                continue
            }
            if ($info.Pid -eq $PID -or $held -contains "$Container=$($info.Pid)") { return }   # eigener Prozess oder Eltern-Kette
            $ticks = Get-TestProcessStartTicks $info.Pid
            $alive = ($ticks -ne 0 -and $ticks -eq $info.Ticks)
            if ($alive) { throw (& $busy $info) }
            # Verwaist: nur loeschen, wenn die Datei noch dieselbe ist (ein anderer Lauf koennte sie eben neu angelegt haben).
            $again = Read-TestContainerLock $file
            if ($again -and $again.Raw -eq $info.Raw) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        }
    }
    throw "Sperre fuer Container '$Container' nicht anlegbar ($file)."
}

# Sperre des Substrats (N8NTEST_CONTAINER) fuer scripts/dev/test_n8n_state.ps1: dort ruft sie jeder Helfer, mit dem ein Lauf das
# Substrat zuerst veraendert (Mitschnitt leeren ueber Clear-ContainerLogFiles, Fall vorbereiten, Nachricht oder Cron ausloesen,
# Gateway neu starten). HITL-Fortsetzung und Knopf-Nachricht folgen immer auf eine davon. Lesende Helfer nehmen keine.
function Enter-TestSubstrateLock { Enter-TestContainerLock $(if ($env:N8NTEST_CONTAINER) { $env:N8NTEST_CONTAINER } else { 'lifeagents-n8ntest' }) }

# Gibt eigene Sperren vor dem Prozessende frei (fuer Skripte, die im Prozess des Aufrufers laufen, z. B. run_free_gates).
# Fremde Sperren und die der Eltern-Kette bleiben unberuehrt.
function Exit-TestContainerLock([string[]]$Container) {
    foreach ($c in $Container) {
        $file = Join-Path (Get-TestContainerLockDir) (($c -replace '[^\w.-]', '_') + '.lock')
        $info = Read-TestContainerLock $file
        if ($info -and $info.Pid -eq $PID) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        $env:TEST_CONTAINER_LOCKS = (@([string]$env:TEST_CONTAINER_LOCKS -split ';' | Where-Object { $_ -and $_ -ne "$c=$PID" })) -join ';'
    }
}
