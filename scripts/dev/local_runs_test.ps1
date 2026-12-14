#Requires -Version 7.6
# Sperre fuer volle Docker-Laeufe auf dem Entwickler-Rechner (scripts/lib/local_runs.ps1): ohne Ausnahme gesperrt mit dem Weg ueber
# GitHub, auf einem GitHub-Runner frei, Ausnahme mit Begruendung ausreichender Laenge; bezahlte Laeufe (-PaidRun) frei im offenen Owner-Fenster. Waechter: jedes
# Skript aus $LocalFullRunScripts ruft die Sperre vor dem ersten Docker-Schritt (als Text geprueft, nichts gestartet), jedes Skript
# mit Sperr-Aufruf steht dort, und die Haken-Liste fuer pre_push_check.ps1 nennt genau deren Haken. Die Gegenprobe am echten
# db_test.ps1 steht in scripts/dev/db_test_full_run_test.ps1.
# Usage: .\scripts\dev\local_runs_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\local_runs.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
function Get-Throw([scriptblock]$Do) { try { & $Do; return '' } catch { return $_.Exception.Message } }

$m = Get-Throw { Assert-LocalFullRunAllowed -What 'db_test ueber alle Dateien' -EnvReason '' -EnvCi '' }
Check 'ohne Ausnahme gesperrt' ($m -match 'Voller Lauf lokal gesperrt') $m
Check 'Meldung nennt den Weg ueber GitHub (Leitung pusht, Handstart)' ($m -match 'Leitung pusht' -and $m -match 'workflow_run\.ps1 -Workflow free-gates') $m
Check 'Meldung nennt, was lokal erlaubt bleibt (auch bezahlte Suiten im Owner-Fenster)' ($m -match 'db_test\.ps1 -Filter' -and $m -match 'Owner-Fenster') $m
Check 'Meldung nennt, was gestartet werden sollte' ($m -match 'db_test ueber alle Dateien') $m
Check 'auf einem GitHub-Runner frei' ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvReason '' -EnvCi 'true' }) -eq '') ''
Check 'Ausnahme mit Begruendung frei' ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvReason 'Owner 30.11.: GitHub gestoert' -EnvCi '' }) -eq '') ''
$m = Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvReason 'weil' -EnvCi '' }
Check 'zu kurze Begruendung gesperrt, Meldung sagt warum' ($m -match 'zu kurz') $m
Check 'Test-LocalFullRunAllowed folgt derselben Regel' (-not (Test-LocalFullRunAllowed -EnvReason '' -EnvCi '') -and (Test-LocalFullRunAllowed -EnvReason '' -EnvCi 'true')) ''

# --- Bezahlte Suiten: das offene Owner-Fenster ist das Owner-Wort, nur fuer -PaidRun -------------------------------------------
Check 'bezahlter Lauf im offenen Owner-Fenster frei' ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -PaidRun -EnvReason '' -EnvCi '' -OwnerWindow $true }) -eq '') ''
$m = Get-Throw { Assert-LocalFullRunAllowed -What 'x' -PaidRun -EnvReason '' -EnvCi '' -OwnerWindow $false }
Check 'bezahlter Lauf bei geschlossenem Fenster gesperrt, Meldung nennt das Fenster' ($m -match 'Voller Lauf lokal gesperrt' -and $m -match 'Owner-Fenster ist zu') $m
$m = Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvReason '' -EnvCi '' -OwnerWindow $true }
Check 'Owner-Fenster gibt ohne -PaidRun nichts frei (Push faehrt keine Docker-Haken lokal)' ($m -match 'Voller Lauf lokal gesperrt') $m
# Ohne -OwnerWindow fragt die Sperre die Datei im Haupt-Checkout; das Urteil muss dem der Hooks gleichen.
. (Join-Path $PSScriptRoot '..\..\.claude\hooks\lib\grant_window.ps1')
$hook = [bool](Test-GrantWindow 'owner_grant.txt')
$open = ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -PaidRun -EnvReason '' -EnvCi '' }) -eq '')
Check 'ohne -OwnerWindow gilt dasselbe Fenster wie fuer die Hooks' ($open -eq $hook) "Sperre=$open Hook=$hook"
$txt = [System.IO.File]::ReadAllText((Join-Path (git -C $PSScriptRoot rev-parse --show-toplevel) 'scripts/dev/bootstrap_test_stack.ps1'))
Check 'Test-Verbund meldet -RealLlm als bezahlten Lauf' ($txt -match 'Assert-LocalFullRunAllowed -What [^\r\n]*-PaidRun:\$RealLlm') ''

# --- Waechter: jeder volle Docker-Start ruft die Sperre vor dem ersten Docker-Schritt; Haken-Liste = Haken dieser Skripte ----------
# Die Skripte werden nur als Text gelesen, nie gestartet: Die Sperre haengt an einer Zeile in Dateien ausserhalb der geschuetzten
# Zone. Den Abbruch des echten db_test.ps1 vor Docker prueft scripts/dev/db_test_full_run_test.ps1.
# Grenze: Ein neues Skript mit vollem Lauf, das weder die Sperre ruft noch einen Haken hat, ist hier nicht erkennbar.
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel)
# '' = in Ordnung, sonst der Grund. Docker-Schritt: das Wort docker als Befehl oder ein Start ueber bootstrap_test_db/-stack.
function Get-FullRunGuardFinding([string]$Text) {
    $lines = $Text -split "\r?\n"; $guard = -1; $docker = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $code = $lines[$i] -replace '(^|\s)#.*$', ''
        if ($guard -lt 0 -and $code -match '\bAssert-LocalFullRunAllowed -What\b') { $guard = $i }
        if ($docker -lt 0 -and $code -match '(?<![\w$.-])docker(\.exe)?(?![\w.-])|bootstrap_test_(db|stack)\.ps1') { $docker = $i }
    }
    if ($guard -lt 0) { return 'ruft Assert-LocalFullRunAllowed nicht' }
    if ($docker -ge 0 -and $docker -lt $guard) { return "Docker-Schritt in Zeile $($docker + 1) vor der Sperre (Zeile $($guard + 1))" }
    return ''
}
foreach ($rel in $LocalFullRunScripts.Keys) {
    $why = Get-FullRunGuardFinding ([System.IO.File]::ReadAllText((Join-Path $repo $rel)))
    Check "$rel ruft die Sperre vor dem ersten Docker-Schritt" (-not $why) $why
}
$dbText = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts/db_test.ps1'))
Check 'Gegenfall: Kopie von db_test.ps1 ohne die Sperr-Zeile ist rot' ((Get-FullRunGuardFinding ($dbText -replace '(?m)^.*Assert-LocalFullRunAllowed -What.*$', '')) -match 'nicht') ''
Check 'Gegenfall: Docker-Schritt vor der Sperre ist rot' ((Get-FullRunGuardFinding "docker ps`nAssert-LocalFullRunAllowed -What 'x'`n") -match 'vor der Sperre') ''
Check 'Gegenfall: Erwaehnung in einem Kommentar zaehlt nicht' ((Get-FullRunGuardFinding "# docker ps`nAssert-LocalFullRunAllowed -What 'x'`n") -eq '') ''
# Rueckrichtung: Wer die Sperre ruft, startet einen vollen Lauf und steht in der Liste (ausser der Sperre und diesem Test).
$callers = @(git -C $repo ls-files '*.ps1' | Where-Object { $_ -notin 'scripts/lib/local_runs.ps1', 'scripts/dev/local_runs_test.ps1' } |
        Where-Object { [System.IO.File]::ReadAllText((Join-Path $repo $_)) -match '(?m)^[^#\r\n]*Assert-LocalFullRunAllowed -What' })
$missing = @($callers | Where-Object { -not $LocalFullRunScripts.Contains($_) })
Check 'jedes Skript mit Sperr-Aufruf steht in $LocalFullRunScripts' (-not $missing.Count) ($missing -join ', ')
$cfg = [System.IO.File]::ReadAllText((Join-Path $repo '.pre-commit-config.yaml'))
foreach ($rel in $LocalFullRunScripts.Keys) {
    $id = $LocalFullRunScripts[$rel]
    if (-not $id) { continue }
    $blk = [regex]::Match($cfg, "(?ms)^\s*- id:\s*$([regex]::Escape($id))\s*$.*?(?=^\s*- id:|\z)").Value
    Check "Haken $id startet $rel" ($blk -match [regex]::Escape($rel)) ''
}
# Ein weiterer Haken, der eines dieser Skripte startet, liefe sonst lokal beim Push mit und braeche dort ab.
$other = @([regex]::Matches($cfg, '(?m)^\s*- id:\s*(\S+)\s*$') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -notin $LocalFullRunHooks } | Where-Object {
        $blk = [regex]::Match($cfg, "(?ms)^\s*- id:\s*$([regex]::Escape($_))\s*$.*?(?=^\s*- id:|\z)").Value
        $entry = [regex]::Match($blk, '(?m)^\s*entry:\s*(.+)$').Groups[1].Value
        @($LocalFullRunScripts.Keys | Where-Object { $entry -match [regex]::Escape($_) }).Count })
Check 'kein anderer Haken startet ein Skript mit vollem Lauf' (-not $other.Count) ($other -join ', ')

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
