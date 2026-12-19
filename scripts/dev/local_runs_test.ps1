#Requires -Version 7.6
# Sperre fuer volle Docker-Laeufe auf dem Entwickler-Rechner (scripts/lib/local_runs.ps1): ohne Owner-Fenster gestoppt mit dem Befehl
# fuer das Fenster und dem Weg ueber GitHub, auch mit gesetzter LIFEAGENTS_LOCAL_FULL; im offenen Owner-Fenster (bezahlt oder nicht) und
# auf einem GitHub-Runner frei; pre_push_check faehrt die Docker-Haken nur auf dem Runner. Waechter: jedes
# Skript aus $LocalFullRunScripts ruft die Sperre vor dem ersten Docker-Schritt (als Text geprueft, nichts gestartet), jedes Skript
# mit Sperr-Aufruf steht dort, und die Haken-Liste fuer pre_push_check.ps1 nennt genau deren Haken. Jedes Skript (ohne *_test.ps1),
# das bootstrap_test_db/-stack startet, steht dort oder in $LocalContainerScripts. Die Gegenprobe am echten db_test.ps1 steht in
# scripts/dev/db_test_full_run_test.ps1.
# Usage: .\scripts\dev\local_runs_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\local_runs.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
function Get-Throw([scriptblock]$Do) { try { & $Do; return '' } catch { return $_.Exception.Message } }

# Eine gesetzte LIFEAGENTS_LOCAL_FULL gibt nichts frei: jeder Fall unten laeuft mit gesetzter Variable.
$savedFull = $env:LIFEAGENTS_LOCAL_FULL
$env:LIFEAGENTS_LOCAL_FULL = 'Owner 30.11.: GitHub gestoert'
try {
    $m = Get-Throw { Assert-LocalFullRunAllowed -What 'db_test ueber alle Dateien' -EnvCi '' -OwnerWindow $false }
    Check 'ohne Owner-Fenster gestoppt, auch mit gesetzter LIFEAGENTS_LOCAL_FULL' ($m -match 'voller Prueflauf gestoppt') $m
    $first = ($m -split "`n")[0]
    Check 'erster Satz: was passiert, warum GitHub, dass es am Owner-Fenster haengt' ($first -match 'gestoppt' -and $first -match 'db_test ueber alle Dateien' -and $first -match 'GitHub' -and $first -match 'Owner-Fenster') $first
    Check 'Meldung nennt den Befehl fuer das Fenster auf eigener Zeile' ($m -match '(?m)^\s*\.\\scripts\\grant_owner_window\.ps1\s*$') $m
    Check 'Meldung nennt den Ort des Befehls und wer neu startet' ($m -match 'im Haupt-Ordner des Repos' -and $m -match 'startet die Session den Lauf neu') $m
    Check 'Meldung sagt, dass die Variable nichts mehr freigibt' ($m -match 'LIFEAGENTS_LOCAL_FULL gibt nichts mehr frei') $m
    Check 'Weg ueber GitHub als Hinweis an die Session' ($m -match '(?m)^Fuer die Session: Ohne Fenster pusht die Leitung' -and $m -match 'workflow_run\.ps1 -Workflow free-gates') $m
    Check 'Meldung nennt, was ohne Fenster erlaubt bleibt' ($m -match 'db_test\.ps1 -Filter' -and $m -match 'Commit-Haken') $m
    Check 'Meldung ist ASCII (Aufrufer stellen UTF-8 erst danach)' ($m -notmatch '[^\x00-\x7F]') $m
    Check 'Teil fuer den Owner steht fuer sich: Leerzeile nach dem Befehl, dann der Absatz an die Session' ($m -match '(?m)^\s*\.\\scripts\\grant_owner_window\.ps1\n\nFuer die Session:') $m
    Check 'auf einem GitHub-Runner frei' ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvCi 'true' -OwnerWindow $false }) -eq '') ''
    Check 'im offenen Owner-Fenster frei (unbezahlter voller Lauf)' ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvCi '' -OwnerWindow $true }) -eq '') ''
    Check 'bezahlter Lauf im offenen Owner-Fenster frei' ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -PaidRun -EnvCi '' -OwnerWindow $true }) -eq '') ''
    $m = Get-Throw { Assert-LocalFullRunAllowed -What 'x' -PaidRun -EnvCi '' -OwnerWindow $false }
    $first = ($m -split "`n")[0]
    Check 'bezahlter Lauf bei geschlossenem Fenster gestoppt, Meldung nennt den Befehl' ($first -match 'bezahlter Testlauf gestoppt' -and $m -match '(?m)^\s*\.\\scripts\\grant_owner_window\.ps1\s*$') $m
    Check 'bezahlter Lauf: kein Weg ueber GitHub (laeuft nur am Rechner)' ($m -notmatch 'GitHub' -and $m -notmatch 'workflow_run') $m
    # pre_push_check.ps1 faehrt die Docker-Haken nur auf einem GitHub-Runner, auch im offenen Fenster (ein Push im Fenster bleibt leicht).
    Check 'Test-LocalFullRunAllowed: mit Variable falsch, auf GitHub-Runner wahr' (-not (Test-LocalFullRunAllowed -EnvCi '') -and (Test-LocalFullRunAllowed -EnvCi 'true')) ''
    $env:LIFEAGENTS_LOCAL_FULL = ''
    $m = Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvCi '' -OwnerWindow $false }
    Check 'ohne Variable kein Satz ueber die Variable' ($m -notmatch 'LIFEAGENTS_LOCAL_FULL') $m
    # Ohne -OwnerWindow fragt die Sperre die Datei im Haupt-Checkout; das Urteil muss dem der Hooks gleichen.
    . (Join-Path $PSScriptRoot '..\..\.claude\hooks\lib\grant_window.ps1')
    $hook = [bool](Test-GrantWindow 'owner_grant.txt')
    $open = ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvCi '' }) -eq '')
    Check 'ohne -OwnerWindow gilt dasselbe Fenster wie fuer die Hooks' ($open -eq $hook) "Sperre=$open Hook=$hook"
} finally { $env:LIFEAGENTS_LOCAL_FULL = $savedFull }
# Die Ausgabe beim Oeffnen des Fensters nennt alles, was das Fenster freigibt, samt Loeschen. Als Text geprueft: Das Skript
# startet nur der Owner.
$win = [System.IO.File]::ReadAllText((Join-Path (git -C $PSScriptRoot rev-parse --show-toplevel) 'scripts/grant_owner_window.ps1')) -replace '"\s*\+\s*\r?\n\s*''', ''
$winRx = 'Owner-Fenster offen fuer \$Minutes Min \(bis \$\(.+?\)\. Solange es offen ist, darf jede Session auf diesem Rechner bezahlte Tests starten, ' +
    'volle Prueflaeufe starten und die Dev-Instanz zuruecksetzen \(loescht deren Daten, reset_dev_instance\)\.'
Check 'Ausgabe des Owner-Fensters nennt bezahlte Tests, volle Prueflaeufe und das Loeschen der Dev-Instanz' ($win -match $winRx) ''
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
# Jede getrackte Skript-Datei einmal gelesen: Der Haken laeuft bei jedem Skript-Commit, die Lesezeit zaehlt (Charta 17).
$scripts = @(git -C $repo ls-files '*.ps1' '*.sh')
$texts = @{}
foreach ($s in $scripts) { $texts[$s] = [System.IO.File]::ReadAllText((Join-Path $repo $s)) }
# Rueckrichtung: Wer die Sperre ruft, startet einen vollen Lauf und steht in der Liste (ausser der Sperre und diesem Test).
$callers = @($scripts | Where-Object { $_ -like '*.ps1' -and $_ -notin 'scripts/lib/local_runs.ps1', 'scripts/dev/local_runs_test.ps1' } |
        Where-Object { $texts[$_] -match '(?m)^[^#\r\n]*Assert-LocalFullRunAllowed -What' })
$missing = @($callers | Where-Object { -not $LocalFullRunScripts.Contains($_) })
Check 'jedes Skript mit Sperr-Aufruf steht in $LocalFullRunScripts' (-not $missing.Count) ($missing -join ', ')
# Die Auflistungen (-ListJobs im Planungs-Job von free-gates.yml, -ListSuites/-ListScripts fuer Tests und ci_suite_paths) laufen auch
# lokal; die Sperre darf erst danach greifen.
$rfgLines = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts/dev/run_free_gates.ps1')) -split "\r?\n"
$lastList = @(0..($rfgLines.Count - 1) | Where-Object { $rfgLines[$_] -match '^\s*if \(\$List\w+\).*\bexit 0' })[-1]
$rfgGuard = @(0..($rfgLines.Count - 1) | Where-Object { $rfgLines[$_] -match '^[^#]*Assert-LocalFullRunAllowed -What' })[0]
Check 'run_free_gates: Sperre erst nach allen -List*-Ausgaengen' ($null -ne $lastList -and $null -ne $rfgGuard -and $rfgGuard -gt $lastList) "List bis $($lastList + 1), Sperre $($rfgGuard + 1)"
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

# --- Wer Test-DB oder Test-Verbund startet, steht in einer der zwei Listen ---------------------------------------------------------
# Merkmal ist der Aufruf (scripts/lib/script_loads.ps1), nicht die Erwaehnung: ein Skript, das den Pfad nur liest oder nennt, zaehlt nicht.
. (Join-Path $PSScriptRoot '..\lib\script_loads.ps1')
$starters = 'scripts/bootstrap_test_db.ps1', 'scripts/dev/bootstrap_test_stack.ps1'
function Test-StartsContainer([string]$File, [string]$Text) { [bool]@(Get-LoadedScripts $File $Text $starters).Count }
# Kandidat ist jede Datei, die einen der zwei Dateinamen enthaelt (ohne Gross-/Kleinschreibung, Backtick-Escapes entfernt). Nie enger als
# die Erkennung: Ein Treffer dort verlangt ein Literal, dessen letzter Pfadteil der Dateiname ist, ebenfalls ohne Gross-/Kleinschreibung.
# Skripte aus $LocalFullRunScripts entfallen: Sie stehen schon in einer Liste, ihre Sperre prueft der Abschnitt oben.
function Test-MayStart([string]$Text) { $t = $Text.Replace('`', ''); @($starters | Where-Object { $t.IndexOf((Split-Path $_ -Leaf), [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count -gt 0 }
function Test-Counts([string]$File, [string]$Text) { (Test-MayStart $Text) -and (Test-StartsContainer $File $Text) }
$candidates = @($scripts | Where-Object { $_ -notmatch '_test\.ps1$' -and $_ -notin $starters -and -not $LocalFullRunScripts.Contains($_) -and (Test-MayStart $texts[$_]) })
$found = @($candidates | Where-Object { Test-StartsContainer $_ $texts[$_] })
$unlisted = @($found | Where-Object { -not $LocalFullRunScripts.Contains($_) -and -not $LocalContainerScripts.Contains($_) })
Check 'jedes Skript, das bootstrap_test_db/-stack startet, steht in einer der zwei Listen' (-not $unlisted.Count) ($unlisted -join ', ')
$stale = @($LocalContainerScripts.Keys | Where-Object { $_ -notin $found })
Check 'jeder Eintrag in $LocalContainerScripts startet noch eines der beiden' (-not $stale.Count) ($stale -join ', ')
$both = @($LocalContainerScripts.Keys | Where-Object { $LocalFullRunScripts.Contains($_) })
Check 'kein Skript steht in beiden Listen' (-not $both.Count) ($both -join ', ')
Check 'jeder Eintrag in $LocalContainerScripts nennt einen Grund' (-not @($LocalContainerScripts.Values | Where-Object { -not "$_".Trim() }).Count) ''
Check 'Gegenfall: Aufruf mit & ueber $PSScriptRoot zaehlt' (Test-StartsContainer 'scripts/<neu>.ps1' "& `"`$PSScriptRoot\bootstrap_test_db.ps1`" -Down`n") ''
Check 'Gegenfall: Aufruf ueber Variable und -File zaehlt' (Test-StartsContainer 'scripts/dev/<neu>.ps1' "`$b = Join-Path `$PSScriptRoot 'bootstrap_test_stack.ps1'`npwsh -NoProfile -File `$b -Reset`n") ''
Check 'Gegenfall: Pfad nur gelesen zaehlt nicht (wie ci_tempo_lint)' (-not (Test-StartsContainer 'scripts/<neu>.ps1' "`$boot = Join-Path `$Root 'scripts/dev/bootstrap_test_stack.ps1'`n`$t = [System.IO.File]::ReadAllText(`$boot)`n")) ''
Check 'Gegenfall: Pfad nur als Muster in einer Liste zaehlt nicht (wie integ_culprit)' (-not (Test-StartsContainer 'scripts/lib/<neu>.ps1' "`$globs = @('scripts/db_test.ps1', 'scripts/bootstrap_test_db.ps1')`n")) ''
Check 'Gegenfall: Pfad nur in einer Meldung zaehlt nicht' (-not (Test-StartsContainer 'scripts/<neu>.ps1' "throw 'erst .\scripts\dev\bootstrap_test_stack.ps1 -Reset'`n")) ''
# Kandidaten-Wahl und Erkennung zusammen, wie der Abschnitt oben sie faehrt: Aufrufe ohne Anfuehrungszeichen und in anderer Schreibweise.
Check 'Aufruf ohne Anfuehrungszeichen: .\scripts\bootstrap_test_db.ps1' (Test-Counts 'scripts/dev/<neu>.ps1' ".\scripts\bootstrap_test_db.ps1 -Down`n") ''
Check 'Aufruf ohne Anfuehrungszeichen: & $PSScriptRoot\bootstrap_test_db.ps1' (Test-Counts 'scripts/<neu>.ps1' "& `$PSScriptRoot\bootstrap_test_db.ps1 -Down`n") ''
Check 'Aufruf ohne Anfuehrungszeichen: pwsh -File scripts/dev/bootstrap_test_stack.ps1' (Test-Counts 'scripts/dev/<neu>.ps1' "pwsh -NoProfile -File scripts/dev/bootstrap_test_stack.ps1 -Reset`n") ''
Check 'Aufruf in anderer Schreibweise: & $PSScriptRoot\Bootstrap_Test_DB.ps1' (Test-Counts 'scripts/<neu>.ps1' "& `$PSScriptRoot\Bootstrap_Test_DB.ps1 -Down`n") ''
Check 'Befehlstext in einer Variablen: pwsh -Command $cmd' (Test-Counts 'scripts/<neu>.ps1' "`$cmd = '& ./scripts/bootstrap_test_db.ps1 -Down'`npwsh -NoProfile -Command `$cmd`n") ''
Check 'Gegenfall: Kandidat ja, Erkennung nein (reine Meldung)' ((Test-MayStart "throw 'erst .\scripts\dev\bootstrap_test_stack.ps1 -Reset'") -and -not (Test-Counts 'scripts/<neu>.ps1' "throw 'erst .\scripts\dev\bootstrap_test_stack.ps1 -Reset'`n")) ''

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
