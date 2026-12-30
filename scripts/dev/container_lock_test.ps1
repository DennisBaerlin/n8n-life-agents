#Requires -Version 7.6
# Test der Sperre je Test-Container (scripts/lib/container_lock.ps1): ein zweiter Lauf auf demselben Container bricht ab, ein
# Kind-Prozess der haltenden Kette laeuft durch, eine verwaiste Sperre (Prozess tot, PID wiederverwendet) ist frei. Dazu der echte
# Weg von db_test.ps1 (bricht vor jedem Docker-Schritt ab, wenn seine Test-DB gehalten wird) und die Verdrahtung: jeder Einstieg,
# der eine Test-DB oder ein Substrat veraendert, nimmt die Sperre.
# Kein Docker, kein Netz; Sperren in einem eigenen Ordner (TEST_CONTAINER_LOCK_DIR), nie im echten.
# Usage:  .\scripts\dev\container_lock_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$lib = Join-Path $repo 'scripts\lib\container_lock.ps1'
. $lib
$psExe = (Get-Process -Id $PID).Path
$failed = 0
function Assert-True([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('container_lock_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$prevDir = $env:TEST_CONTAINER_LOCK_DIR; $prevHeld = $env:TEST_CONTAINER_LOCKS
$env:TEST_CONTAINER_LOCK_DIR = Join-Path $tmp 'locks'
$env:TEST_CONTAINER_LOCKS = $null
New-Item -ItemType Directory -Force $tmp | Out-Null

# Ein Versuch in einem eigenen Prozess: 'frei' oder 'belegt' (Meldung der Sperre) oder die Fehlermeldung.
$tryScript = Join-Path $tmp 'try.ps1'
[System.IO.File]::WriteAllText($tryScript, "param([string]`$Name)`n. '$lib'`ntry { Enter-TestContainerLock `$Name -Purpose 'probe'; 'frei' } catch { if (`"`$_`" -match 'ist belegt') { 'belegt' } else { `"fehler: `$_`" } }`n")
function Invoke-Try([string]$Name, [hashtable]$Env = @{}) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psExe
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$tryScript`" -Name $Name"
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd(); [void]$p.StandardError.ReadToEnd(); $p.WaitForExit()
    return $out.Trim()
}

# Halter: nimmt die Sperre, startet als Kind einen Versuch (erbt TEST_CONTAINER_LOCKS), wartet auf die Stopp-Datei.
$holdScript = Join-Path $tmp 'hold.ps1'
[System.IO.File]::WriteAllText($holdScript, @"
param([string]`$Name, [string]`$Ready, [string]`$Stop, [string]`$ChildOut)
. '$lib'
Enter-TestContainerLock `$Name -Purpose 'halter'
`$child = & '$psExe' -NoProfile -ExecutionPolicy Bypass -File '$tryScript' -Name `$Name
[System.IO.File]::WriteAllText(`$ChildOut, ([string]`$child).Trim())
[System.IO.File]::WriteAllText(`$Ready, 'ok')
while (-not (Test-Path `$Stop)) { Start-Sleep -Milliseconds 100 }
"@)
function Start-Holder([string]$Name) {
    $h = @{ Ready = Join-Path $tmp "$Name.ready"; Stop = Join-Path $tmp "$Name.stop"; ChildOut = Join-Path $tmp "$Name.child" }
    $h.P = Start-Process -FilePath $psExe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$holdScript`"", '-Name', $Name, '-Ready', "`"$($h.Ready)`"", '-Stop', "`"$($h.Stop)`"", '-ChildOut', "`"$($h.ChildOut)`"" -PassThru -WindowStyle Hidden
    $deadline = (Get-Date).AddSeconds(60)
    while (-not (Test-Path $h.Ready) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
    return $h
}
function Stop-Holder($h) {
    [System.IO.File]::WriteAllText($h.Stop, 'x')
    if (-not $h.P.WaitForExit(30000)) { Stop-Process -Id $h.P.Id -Force -ErrorAction SilentlyContinue }
}

try {
    Write-Host 'Zweiter Lauf auf demselben Container:'
    $h = Start-Holder 'c1'
    Assert-True 'Halter bereit' (Test-Path $h.Ready)
    Assert-True 'zweiter Prozess, gleicher Name: belegt' ((Invoke-Try 'c1') -eq 'belegt')
    Assert-True 'Kind der haltenden Kette: frei' ([System.IO.File]::ReadAllText($h.ChildOut) -eq 'frei') ([System.IO.File]::ReadAllText($h.ChildOut))
    Assert-True 'anderer Container: frei' ((Invoke-Try 'c2') -eq 'frei')
    Assert-True 'fremde Kette mit gefaelschter Variable: belegt' ((Invoke-Try 'c1' @{ TEST_CONTAINER_LOCKS = 'c1=1' }) -eq 'belegt')
    $info = Read-TestContainerLock (Join-Path $env:TEST_CONTAINER_LOCK_DIR 'c1.lock')
    Assert-True 'Sperrdatei nennt Halter und Zweck' ($info.Pid -eq $h.P.Id -and $info.Purpose -eq 'halter')

    Write-Host 'Echter Weg db_test.ps1 (bricht vor Docker ab):'
    $dbProbe = & $psExe -NoProfile -ExecutionPolicy Bypass -Command "`$env:DBTEST_CONTAINER = 'c1'; try { & '$(Join-Path $repo 'scripts\db_test.ps1')' -Filter 'gibt_es_nicht_*.sql' 2>&1 | Out-Null; 'lief' } catch { if (`"`$_`" -match 'ist belegt') { 'belegt' } else { `"fehler: `$_`" } }"
    Assert-True 'db_test auf gehaltener Test-DB: belegt' (([string]$dbProbe).Trim() -eq 'belegt') ([string]$dbProbe)

    Write-Host 'Verwaiste Sperren:'
    Stop-Holder $h
    Assert-True 'nach Ende des Halters: frei' ((Invoke-Try 'c1') -eq 'frei')
    $f = Join-Path $env:TEST_CONTAINER_LOCK_DIR 'c3.lock'
    [System.IO.File]::WriteAllText($f, "999999`n1`nalt`n2020-01-01 00:00:00`n")
    Assert-True 'toter Prozess: frei' ((Invoke-Try 'c3') -eq 'frei')
    [System.IO.File]::WriteAllText($f, "$PID`n12345`nalt`n2020-01-01 00:00:00`n")
    Assert-True 'PID wiederverwendet (andere Startzeit): frei' ((Invoke-Try 'c3') -eq 'frei')

    $f6 = Join-Path $env:TEST_CONTAINER_LOCK_DIR 'c6.lock'
    [System.IO.File]::WriteAllText($f6, '')
    Assert-True 'leere Sperrdatei liest sich nicht als PID 0' ($null -eq (Read-TestContainerLock $f6))
    (Get-Item $f6).LastWriteTimeUtc = [datetime]::UtcNow.AddSeconds(-30)
    Assert-True 'leer und alt (Schreiber gestorben): frei' ((Invoke-Try 'c6') -eq 'frei')

    Write-Host 'Interaktives Terminal (nur pruefen, nicht sperren):'
    Assert-True 'ohne -File/-Command: interaktiv' (Test-TestInteractiveHost @('pwsh.dll'))
    Assert-True '-NoProfile allein: interaktiv' (Test-TestInteractiveHost @('powershell.exe', '-NoProfile'))  # ps-edition: muster
    Assert-True 'Terminal der Desktop-App (-NoProfile -NoExit -Command): interaktiv' (Test-TestInteractiveHost @('pwsh.exe', '-NoProfile', '-NoExit', '-Command', 'x'))
    Assert-True '-noe -c (Kurzform): interaktiv' (Test-TestInteractiveHost @('pwsh.dll', '-noe', '-c', 'x'))
    Assert-True '-NoExit mit -NonInteractive: nicht interaktiv' (-not (Test-TestInteractiveHost @('pwsh.dll', '-NoExit', '-NonInteractive', '-Command', 'x')))
    foreach ($a in @(@('pwsh.dll', '-NoProfile', '-File', 'x.ps1'), @('pwsh.dll', '-c', 'x'), @('pwsh.dll', '-NonInteractive', '-Command', 'x'),
                     @('powershell.exe', '-ExecutionPolicy', 'Bypass', '-f', 'x.ps1'), @('pwsh.dll', '-EncodedCommand', 'eA=='), @('pwsh.dll', '-Comm', 'x'))) {  # ps-edition: muster
        Assert-True "$($a[1..($a.Count-1)] -join ' '): nicht interaktiv" (-not (Test-TestInteractiveHost $a))
    }

    Write-Host 'Eigener Prozess:'
    Enter-TestContainerLock 'c4' -Purpose 'selbst'
    $twice = $true; try { Enter-TestContainerLock 'c4' -Purpose 'selbst' } catch { $twice = $false }
    Assert-True 'zweimal im selben Prozess: frei' $twice
    Assert-True 'Variable traegt die eigene Sperre' ($env:TEST_CONTAINER_LOCKS -split ';' -contains "c4=$PID")
    Exit-TestContainerLock 'c4'
    Assert-True 'Exit gibt die eigene Sperre frei' (-not (Test-Path (Join-Path $env:TEST_CONTAINER_LOCK_DIR 'c4.lock')) -and $env:TEST_CONTAINER_LOCKS -notmatch 'c4=')
    $h2 = Start-Holder 'c5'
    Exit-TestContainerLock 'c5'
    Assert-True 'Exit laesst fremde Sperre stehen' (Test-Path (Join-Path $env:TEST_CONTAINER_LOCK_DIR 'c5.lock'))
    Stop-Holder $h2

    Write-Host 'Verdrahtung:'
    $read = { param($rel) [System.IO.File]::ReadAllText((Join-Path $repo $rel)) }
    foreach ($rel in 'scripts\db_test.ps1', 'scripts\bootstrap_test_db.ps1', 'scripts\dev\run_free_gates.ps1', 'scripts\dev\bootstrap_test_stack.ps1') {
        Assert-True "$rel nimmt die Sperre" ((& $read $rel) -match '(?m)^[^#\n]*Enter-TestContainerLock\b')
    }
    foreach ($rel in 'scripts\dev\enable_mock_llm.ps1', 'scripts\dev\enable_mock_telegram.ps1', 'scripts\dev\enable_mock_paperless.ps1') {
        Assert-True "$rel nimmt die Sperre" ((& $read $rel) -match '(?m)^[^#\n]*\bGet-TestMockContext\b')
    }
    Assert-True 'test_stack: Get-TestMockContext nimmt die Sperre' ((& $read 'scripts\lib\test_stack.ps1') -match 'function Get-TestMockContext\([^)]*\) \{\s*Enter-TestSubstrateLock\b')
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'scripts\dev\test_n8n_state.ps1'), [ref]$tokens, [ref]$errs)
    # Erste veraendernde Aktion eines Laufs: nimmt die Sperre selbst oder ruft einen Helfer, der sie nimmt.
    $mutating = 'Initialize-AgentTestState', 'Invoke-TestCaseSetup', 'Clear-MockTelegramRequests', 'Clear-ContainerLogFiles',
        'Restart-TestLlmGateway', 'Clear-HitlPending'
    $fns = @{}
    foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) { $fns[$fn.Name] = $fn.Body.Extent.Text }
    $direct = @($fns.Keys | Where-Object { $fns[$_] -match 'Enter-TestSubstrateLock' })
    foreach ($m in $mutating) {
        $ok = $fns.ContainsKey($m) -and ($direct -contains $m -or @($direct | Where-Object { $fns[$m] -match "\b$([regex]::Escape($_))\b" }).Count -gt 0)
        Assert-True "test_n8n_state: $m nimmt die Sperre" $ok
    }
    Assert-True 'test_n8n_state laedt die Sperren-Bibliothek' ([System.IO.File]::ReadAllText((Join-Path $repo 'scripts\dev\test_n8n_state.ps1')) -match "(?m)^[^#\n]*lib\\container_lock\.ps1")
    $old = @(Get-ChildItem (Join-Path $repo 'scripts') -Recurse -File -Filter '*.ps1' | Where-Object { $_.Name -ne 'container_lock_test.ps1' -and [System.IO.File]::ReadAllText($_.FullName) -match 'run_free_gates\.lock' })
    Assert-True 'alte Sperrdatei run_free_gates.lock nirgends mehr' ($old.Count -eq 0) (($old | ForEach-Object Name) -join ', ')
}
finally {
    $env:TEST_CONTAINER_LOCK_DIR = $prevDir; $env:TEST_CONTAINER_LOCKS = $prevHeld
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "container_lock_test: $failed Fehler."
exit $failed
