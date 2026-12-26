#Requires -Version 7.6
# commit_checked_test.ps1 -- prueft scripts/dev/commit_checked.ps1 in einem Wegwerf-Repo (kein Netz, kein Docker):
# Erfolg, abgelehnter Commit (pre-commit-Haken), Titel weicht ab, fehlende Datei, leere Datei, -Title, zweizeiliger Titel.
# Usage: .\scripts\dev\commit_checked_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
$script:failed = 0
$Script = Join-Path $PSScriptRoot 'commit_checked.ps1'
$u8 = New-Object System.Text.UTF8Encoding($false)
function Check([string]$name, [bool]$ok, $detail) {
    if ($ok) { Write-Host "[PASS] $name" } else { Write-Host "[FAIL] $name"; if ($detail) { Write-Host ($detail | Out-String) }; $script:failed++ }
}
Clear-GitEnvironment
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('cc_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    & git -C $sandbox config user.name Test; & git -C $sandbox config user.email test@example.com
    Write-SandboxFile 'a.txt' "eins`n"; Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'chore: start')
    $exe = (Get-Process -Id $PID).Path
    # Startet das Skript im Wegwerf-Repo als eigenen Prozess (wie eine Kette); liefert Ausgabe und Exit-Code.
    function Run-Cc([string[]]$a) { Push-Location $sandbox; try { $o = & $exe -NoProfile -ExecutionPolicy Bypass -File $Script @a 2>&1 | Out-String; @{ out = $o; code = $LASTEXITCODE } } finally { Pop-Location } }
    function Msg([string]$text) { $p = Join-Path $sandbox '..\cc_msg.txt'; [IO.File]::WriteAllText($p, $text, $u8); (Resolve-Path $p).Path }

    # Der Haken wartet zwei Sekunden: Die Dauer muss die Haken einschliessen.
    $slow = Join-Path $sandbox '.git/hooks/pre-commit'
    [IO.File]::WriteAllText($slow, "#!/bin/sh`nsleep 2`n", $u8)
    Write-SandboxFile 'a.txt' "zwei`n"; Invoke-SandboxGit @('add', '-A')
    $r = Run-Cc @('-MessageFile', (Msg "feat: zweiter Stand`n`nText`n"))
    Check 'Erfolg: Exit 0 und Titel in der Meldung' ($r.code -eq 0 -and $r.out -match 'COMMIT OK' -and $r.out -match 'feat: zweiter Stand') $r
    Check 'Erfolg: Meldung nennt die Dauer samt Haken (der Wochen-Bericht liest sie)' ($r.out -match '(?m)^COMMIT OK: [0-9a-f]{9} feat: zweiter Stand \((\d+) s\)\s*$' -and [int]$Matches[1] -ge 2) $r
    Remove-Item $slow -Force
    Check 'Erfolg: HEAD hat den Titel' (([string](& git -C $sandbox log -1 --format=%s)) -eq 'feat: zweiter Stand')

    Write-SandboxFile 'a.txt' "drei`n"; Invoke-SandboxGit @('add', '-A')
    $r = Run-Cc @('-MessageFile', (Msg "fix: dritter Stand,`nder auf zwei Zeilen steht`n`nText`n"))
    Check 'Titel ueber zwei Zeilen = Betreff wie git ihn speichert' ($r.code -eq 0 -and $r.out -match 'fix: dritter Stand, der auf zwei Zeilen steht') $r

    Write-SandboxFile 'a.txt' "vier`n"; Invoke-SandboxGit @('add', '-A')
    $r = Run-Cc @('-MessageFile', (Msg "fix: vierter Stand`n"), '-Title', 'fix: etwas anderes')
    Check 'Titel weicht ab = Exit 1 mit beiden Titeln' ($r.code -eq 1 -and $r.out -match 'COMMIT-TITEL ABWEICHEND' -and $r.out -match 'etwas anderes' -and $r.out -match 'vierter Stand') $r

    # Haken lehnt ab: Exit 1, HEAD bleibt.
    $hook = Join-Path $sandbox '.git/hooks/pre-commit'
    [IO.File]::WriteAllText($hook, "#!/bin/sh`nexit 1`n", $u8)
    Write-SandboxFile 'a.txt' "fuenf`n"; Invoke-SandboxGit @('add', '-A')
    $headVor = [string](& git -C $sandbox rev-parse HEAD)
    $r = Run-Cc @('-MessageFile', (Msg "feat: abgelehnt`n"))
    Check 'abgelehnter Commit = Exit 1 und Meldung' ($r.code -eq 1 -and $r.out -match 'COMMIT GESCHEITERT') $r
    Check 'abgelehnter Commit: HEAD unveraendert' (([string](& git -C $sandbox rev-parse HEAD)) -eq $headVor)
    Remove-Item $hook -Force

    $r = Run-Cc @('-MessageFile', (Join-Path $sandbox 'gibt-es-nicht.txt'))
    Check 'fehlende Message-Datei = Exit 1, nichts committet' ($r.code -eq 1 -and $r.out -match 'NICHT VERSUCHT') $r
    $r = Run-Cc @('-MessageFile', (Msg "`n`n"))
    Check 'Datei ohne Titel = Exit 1' ($r.code -eq 1 -and $r.out -match 'kein Titel') $r
}
finally { Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue; Remove-Item (Join-Path ([IO.Path]::GetTempPath()) 'cc_msg.txt') -Force -ErrorAction SilentlyContinue }
Write-Host "commit_checked_test: $script:failed Fehler."
exit $script:failed
