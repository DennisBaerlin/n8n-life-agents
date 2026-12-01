#Requires -Version 7.6
# run_watched.ps1 -- Huelle fuer lange Laeufe: Ausgabe Zeile fuer Zeile nach stdout und in ein Log, daneben ein Herzschlag
# und am Ende der Ausgang. Der Leser (scripts/lib/session_watch.ps1) erkennt daran "arbeitet", "still", "rot", "fertig".
# Ablage %TEMP%\run_watched\<Session>\ (nie im Repo):
#   <name>.log        alle Zeilen (stdout und stderr)
#   <name>.beat.json  {started, last_output, last_line_kurz, expect_until, alive, worktree}
#   <name>.exit.json  {exit_code, started, finished, duration_s}; fehlt, solange der Lauf nicht zu Ende ist
# <Session> = $env:CLAUDE_CODE_SESSION_ID, sonst die des neuesten Status-Zettels dieses Worktrees, sonst der Worktree-Name.
# Aufruf:  .\scripts\dev\run_watched.ps1 -Name prek -ExpectMinutes 20 -- prek run --all-files
#          .\scripts\dev\run_watched.ps1 -Name db -- .\scripts\db_test.ps1
#   -ExpectMinutes N  erwartete Dauer: bis dahin gilt Stille nicht als Haenger.
#   -AliveSeconds N   Herzschlag ohne Ausgabe (Standard 60).
# Exit-Code = der des Befehls; 127 = Befehl nicht gefunden; 255 = falscher Aufruf oder Fehler der Huelle.
# Die Huelle beendet nie einen Prozess. Test: scripts/dev/run_watched_test.ps1.

# Ohne param-Block: Schalter des gestarteten Befehls (-Reset, -File ...) duerfen nicht an die Huelle gebunden werden.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\session_status.ps1')
. (Join-Path $PSScriptRoot '..\lib\native_process.ps1')

$name = ''; $expect = 0; $aliveSeconds = 60
$i = 0
while ($i + 1 -lt $args.Count) {
    $a = "$($args[$i])"
    if ($a -eq '-Name') { $name = "$($args[$i + 1])" }
    elseif ($a -eq '-ExpectMinutes') { $expect = [int]$args[$i + 1] }
    elseif ($a -eq '-AliveSeconds') { $aliveSeconds = [Math]::Max(1, [int]$args[$i + 1]) }
    else { break }
    $i += 2
}
# '--' kommt nur bei "powershell -File" an; aus einer laufenden Shell schluckt PowerShell es.
if ($i -lt $args.Count -and "$($args[$i])" -eq '--') { $i++ }
# Ein ungequotetes a,b kommt aus einer laufenden Shell als Array an.
$command = @(for (; $i -lt $args.Count; $i++) { @($args[$i]) -join ',' })
if ($name -notmatch '^[A-Za-z0-9_-][A-Za-z0-9._-]{0,39}$' -or $command.Count -eq 0) {
    [Console]::Error.WriteLine('Aufruf: run_watched.ps1 -Name <kurz> [-ExpectMinutes N] [-AliveSeconds N] -- <befehl ...>')
    exit 255
}

function Get-RunSessionKey($Place) {
    if ($env:CLAUDE_CODE_SESSION_ID -match '^[A-Za-z0-9-]{1,64}$') { return $env:CLAUDE_CODE_SESSION_ID }
    if (-not $Place) { return 'unknown' }
    $dir = Get-SessionStatusDir $Place.Main
    if (Test-Path -LiteralPath $dir) {
        foreach ($f in Get-ChildItem -LiteralPath $dir -Filter '*.json' -File | Sort-Object LastWriteTime -Descending) {
            try { if (([System.IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json).worktree -eq $Place.Worktree) { return $f.BaseName } } catch { }
        }
    }
    return ($Place.Worktree -replace '[^A-Za-z0-9._-]', '_')
}

function Write-Beat([int]$Tries = 5) {
    $beat = [ordered]@{
        started = Get-IsoTime $started
        last_output = if ($script:lastOutput) { Get-IsoTime $script:lastOutput } else { $null }
        last_line_kurz = $script:lastLine
        expect_until = if ($expect -gt 0) { Get-IsoTime $started.AddMinutes($expect) } else { $null }
        alive = Get-IsoTime (Get-Date)
        worktree = $worktree
    }
    # Nicht geschrieben: der Stand bleibt offen, der Takt versucht es wieder.
    if (Write-AtomicText $beatFile (ConvertTo-Json $beat -Compress) $Tries) {
        $script:beatAt = Get-Date
        $script:dirty = $false
    } else { $script:dirty = $true }
}

# Der erste Treffer nach einer Pause schreibt sofort, danach hoechstens alle 5 s; der Rest holt der Takt nach.
function Write-Line([string]$Line) {
    [Console]::Out.WriteLine($Line)
    $log.WriteLine($Line)
    $script:lastOutput = Get-Date
    $short = Get-ShortText $Line 60
    if ($short) { $script:lastLine = $short }
    $script:dirty = $true
    if (((Get-Date) - $script:lineBeatAt).TotalSeconds -ge 5) { Write-Beat; $script:lineBeatAt = Get-Date }
}

$code = 255
$log = $null
$exitFile = $null
$started = Get-Date
try {
    $here = (Get-Location -PSProvider FileSystem).ProviderPath
    $place = Get-SessionRepoPlace $here
    $worktree = if ($place) { $place.Worktree } else { '' }
    $outDir = Join-Path (Join-Path ([System.IO.Path]::GetTempPath()) 'run_watched') (Get-RunSessionKey $place)
    New-Item -ItemType Directory -Force $outDir | Out-Null
    $beatFile = Join-Path $outDir "$name.beat.json"
    $exitFile = Join-Path $outDir "$name.exit.json"
    # Der Ausgang des vorigen Laufs darf nie als der dieses Laufs gelesen werden.
    Remove-Item -LiteralPath $exitFile -Force -ErrorAction SilentlyContinue
    $stream = New-Object System.IO.FileStream((Join-Path $outDir "$name.log"), 'Create', 'Write', 'ReadWrite, Delete')
    $log = New-Object System.IO.StreamWriter($stream, (New-Object System.Text.UTF8Encoding($false)))
    $log.AutoFlush = $true
    $script:lastOutput = $null; $script:lastLine = ''; $script:lineBeatAt = [datetime]::MinValue; $script:beatAt = [datetime]::MinValue
    Write-Beat

    $found = @(Get-Command $command[0] -CommandType Application, ExternalScript -ErrorAction SilentlyContinue)
    if ($found.Count -eq 0) {
        Write-Line "run_watched: Befehl nicht gefunden: $($command[0])"
        $code = 127
    } else {
        $exe = $found[0].Source
        $rest = @($command | Select-Object -Skip 1)
        if ($exe -match '\.ps1$') {
            $rest = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $exe) + $rest
            $exe = (Get-Process -Id $PID).Path
        }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = ConvertTo-NativeArgLine $rest
        $psi.WorkingDirectory = $here
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $p = [System.Diagnostics.Process]::Start($psi)

        $readers = @($p.StandardOutput, $p.StandardError)
        $reads = @($readers[0].ReadLineAsync(), $readers[1].ReadLineAsync())
        $quietSince = Get-Date
        while ($reads[0] -or $reads[1]) {
            $open = [System.Threading.Tasks.Task[]]@($reads | Where-Object { $_ })
            $null = [System.Threading.Tasks.Task]::WaitAny($open, 200)
            foreach ($s in 0, 1) {
                # Obergrenze je Runde: ein Dauerschreiber auf einem Strom hungert den anderen und den Takt nicht aus.
                for ($n = 0; $n -lt 200 -and $reads[$s] -and $reads[$s].IsCompleted; $n++) {
                    $line = $reads[$s].Result
                    if ($null -eq $line) { $reads[$s] = $null; break }
                    Write-Line $line
                    $quietSince = Get-Date
                    $reads[$s] = $readers[$s].ReadLineAsync()
                }
            }
            $sinceBeat = ((Get-Date) - $script:beatAt).TotalSeconds
            if (($script:dirty -and $sinceBeat -ge 5) -or $sinceBeat -ge $aliveSeconds) { Write-Beat }
            # Ein Enkel-Prozess kann die Pipe offen halten, obwohl der Befehl zu Ende ist.
            if ($p.HasExited -and ((Get-Date) - $quietSince).TotalSeconds -ge 3) { break }
        }
        $p.WaitForExit()
        $code = $p.ExitCode
    }
} catch {
    [Console]::Error.WriteLine("run_watched: $($_.Exception.Message)")
    $code = 255
} finally {
    if ($log) {
        # Ende: laenger versuchen, danach kommt keiner mehr; ohne exit.json saehe der Lauf abgebrochen aus.
        Write-Beat 100
        $log.Dispose()
        $finished = Get-Date
        $end = [ordered]@{
            exit_code = $code; started = Get-IsoTime $started; finished = Get-IsoTime $finished
            duration_s = [int][Math]::Round(($finished - $started).TotalSeconds)
        }
        if (-not (Write-AtomicText $exitFile (ConvertTo-Json $end -Compress) 100)) {
            [Console]::Error.WriteLine('run_watched: Ausgangs-Datei nicht geschrieben')
        }
    }
}
exit $code
