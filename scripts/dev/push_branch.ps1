#Requires -Version 5.1
# push_branch.ps1 -- Push eines Arbeits- oder Integrations-Branches durch die Leitung (Skill /coordinate Abschnitt 3 *Push-Regeln*).
# Pusht nur aus <Haupt-Checkout>\.claude\worktrees\lead-push (legt den Ordner an, stellt ihn losgeloest auf den Branch-Kopf).
# Verweigert (Exit 2), wenn lead-push uncommittete Aenderungen hat, dort schon ein Push laeuft (Sperrdatei
# <git-dir>/push_branch.lock mit PID), die Push-Sperre liegt (.claude/no_push.txt in lead-push oder im Haupt-Checkout), der Stempel
# der Modell-Pruefung oder der Laien-Pruefstempel fuer Nutzer-Texte fehlt (scripts/privacy_outgoing.ps1 -Check) oder das Ziel main bzw. ein Tag ist. Grund: Die Wachter in
# .claude/hooks/ sehen nur den Befehlstext `git push`; dieses Skript pusht selbst und muss deren Pruefungen fuer Branches selbst
# tragen. main und Tags laufen weiter ueber den Hook-Weg (main_push_guard, Release-Tag-Sperre).
# Setzt eigene DBTEST_*/N8NTEST_* fuer den Pre-Push-db_test (gesetzte Werte bleiben; DB-Port ueber die Reservierung),
# schreibt die Push-Ausgabe ungekuerzt in eine Log-Datei und startet die GitHub-Laeufe nur nach erfolgreichem Push.
# Einen selbst angelegten DB-Test-Container baut es danach ab (scripts/bootstrap_test_db.ps1 -Down, gibt auch den Port frei):
# Der Pre-Push-db_test laesst ihn sonst stehen, und mehrere stehende Test-DBs fuellten den Speicher. -KeepDb behaelt ihn fuer
# mehrere Pushs hintereinander (Wiederverwendung nach Schema-Hash).
#
# Usage:  .\scripts\dev\push_branch.ps1 -Branch integ/s5 [-Remote origin] [-NoRuns] [-KeepDb]
#         -RepoDir, -StampScript, -GhScript, -DbDownScript, -LogDir, -ReservationsFile, -InUsePorts nur fuer den Test (scripts/dev/push_branch_test.ps1).
# Exit-Code 0 = gepusht (und Laeufe gestartet), 1 = Push gescheitert (Log nennt den Grund), 2 = verweigert, 3 = Lauf-Start gescheitert.
param(
    [Parameter(Mandatory)][string]$Branch,
    [string]$Remote = 'origin',
    [string[]]$Workflows = @('free-gates', 'ci', 'genericity'),
    [switch]$NoRuns, [switch]$KeepDb,
    [string]$RepoDir, [string]$StampScript, [string]$GhScript, [string]$DbDownScript, [string]$LogDir, [string]$ReservationsFile, [string]$InUsePorts
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\substrate_reservations.ps1')

function Stop-Refused([string]$why) { Write-Output "VERWEIGERT: $why"; exit 2 }

# Native Aufrufe unter 'Continue': PS 5.1 macht Stderr sonst zum Abbruch, git schreibt Fortschritt nach Stderr.
function Invoke-Native([string]$exe, [string[]]$argList) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $o = @(& $exe @argList 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $prev }
    @{ out = $o; code = $LASTEXITCODE }
}

if ($Branch -match '^(refs/heads/)?(main|master)$' -or $Branch -match '^(refs/tags/|v\d)') {
    Stop-Refused "Ziel '$Branch': main und Tags nur ueber den Hook-Weg (git push im eigenen Aufruf, /coordinate Abschnitt 3)."
}
$Branch = $Branch -replace '^refs/heads/', ''
if (-not $RepoDir) { $RepoDir = $PSScriptRoot }
if (-not $StampScript) { $StampScript = Join-Path $PSScriptRoot '..\privacy_outgoing.ps1' }

# Ein Push-Weg, ein Ort: gepusht wird nur aus <Haupt-Checkout>\.claude\worktrees\lead-push, losgeloest auf dem Branch-Kopf; dort
# laufen die Pre-Push-Hooks. Aus dem Ordner einer Session wuerde der Pre-Push-Lauf deren ungestagte Arbeit beiseitelegen (dieselbe
# Regel fuer git push: R12c in scripts/lib/rule_guards.ps1). Fehlt der Ordner, legt das Skript ihn an.
$common = (Invoke-Native 'git' @('-C', $RepoDir, 'rev-parse', '--path-format=absolute', '--git-common-dir')).out | Select-Object -First 1
if (-not $common) { Stop-Refused "$RepoDir ist kein git-Ordner." }
$main = Split-Path -Parent ([IO.Path]::GetFullPath("$common".Trim()))
$head = (Invoke-Native 'git' @('-C', $main, 'rev-parse', '--verify', '--quiet', "refs/heads/$Branch^{commit}")).out | Select-Object -First 1
if (-not $head) { Stop-Refused "Branch '$Branch' gibt es lokal nicht." }
$head = "$head".Trim()
$wt = [IO.Path]::GetFullPath((Join-Path $main '.claude\worktrees\lead-push'))

foreach ($d in @($main, $wt)) {
    if (Test-Path -LiteralPath (Join-Path $d '.claude\no_push.txt')) { Stop-Refused 'Push-Sperre liegt (.claude/no_push.txt); aufheben kann nur der Owner im Terminal.' }
}

$known = $false
foreach ($l in (Invoke-Native 'git' @('-C', $main, 'worktree', 'list', '--porcelain')).out) {
    if ($l -match '^worktree (.+)$' -and [IO.Path]::GetFullPath($Matches[1]) -eq $wt) { $known = $true }
}
if (-not $known) {
    if (Test-Path -LiteralPath $wt) { Stop-Refused "$wt ist kein git-Worktree; Ordner pruefen und entfernen, dann neu aufrufen." }
    $add = Invoke-Native 'git' @('-C', $main, 'worktree', 'add', '--detach', $wt, $head)
    if ($add.code -ne 0) { Stop-Refused "Push-Ordner lead-push nicht angelegt: $($add.out -join ' ')" }
}

$gitDir = ((Invoke-Native 'git' @('-C', $wt, 'rev-parse', '--absolute-git-dir')).out | Select-Object -First 1).Trim()
$lock = Join-Path $gitDir 'push_branch.lock'
if (Test-Path -LiteralPath $lock) {
    $old = 0; [void][int]::TryParse(([IO.File]::ReadAllText($lock, $Utf8)).Trim(), [ref]$old)
    if ($old -and (Get-Process -Id $old -ErrorAction SilentlyContinue)) { Stop-Refused "In lead-push laeuft schon ein Push (PID $old); erst dessen Ende abwarten." }
}

$dirty = @((Invoke-Native 'git' @('-C', $wt, 'status', '--porcelain', '--untracked-files=no')).out | Where-Object { $_.Trim() })
if ($dirty.Count) { Stop-Refused "Push-Ordner lead-push hat $($dirty.Count) uncommittete Aenderung(en); dort wird nie gearbeitet: pruefen, dann git -C $wt checkout -- ." }
$co = Invoke-Native 'git' @('-C', $wt, 'checkout', '--detach', '--quiet', $head)
if ($co.code -ne 0) { Stop-Refused "lead-push nicht auf $Branch gestellt: $($co.out -join ' ')" }

Push-Location $wt
try { $stamp = Invoke-Native (Get-Process -Id $PID).Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $StampScript, '-Check', '-Ref', $Branch, '-Remote', $Remote, '-DestRef', $Branch) }
finally { Pop-Location }
if ($stamp.code -ne 0) { Stop-Refused "Pruefstempel fehlt oder ist nicht pruefbar (Exit $($stamp.code)): $($stamp.out -join ' ') Datenschutz: /privacy-review; Nutzer-Texte: /ui-task (Laien-Pruefstempel)." }

$slug = (($Branch.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-'))
if ($slug.Length -gt 24) { $slug = $slug.Substring(0, 24).Trim('-') }
$inUse = if ($PSBoundParameters.ContainsKey('InUsePorts')) { @($InUsePorts -split ',' | Where-Object { $_.Trim() } | ForEach-Object { [int]$_ }) } else { @(Get-DockerHostPorts) }
if (-not $ReservationsFile) { $ReservationsFile = Get-SlotReservationFile }
$ownDb = -not $env:DBTEST_CONTAINER
if ($ownDb) {
    $env:DBTEST_CONTAINER = "push-$slug-dbtest"
    $p = Add-DbPortReservation -File $ReservationsFile -By $env:DBTEST_CONTAINER -InUse $inUse
    if (-not $p) { Stop-Refused 'Kein freier DB-Test-Port (55432..55471).' }
    $env:DBTEST_PG_PORT = "$p"
}
if (-not $env:N8NTEST_CONTAINER) {
    $env:N8NTEST_CONTAINER = "push-$slug-n8ntest"
    $env:N8NTEST_PORT = "$(@(5681..5720 | Where-Object { $inUse -notcontains $_ })[0])"
}
$envLine = "DBTEST_CONTAINER=$env:DBTEST_CONTAINER DBTEST_PG_PORT=$env:DBTEST_PG_PORT N8NTEST_CONTAINER=$env:N8NTEST_CONTAINER N8NTEST_PORT=$env:N8NTEST_PORT"

if (-not $LogDir) { $LogDir = Join-Path ([IO.Path]::GetTempPath()) 'push_branch' }
New-Item -ItemType Directory -Force $LogDir | Out-Null
$logFile = Join-Path $LogDir ('{0}-{1}.log' -f $slug, (Get-Date -Format 'yyyyMMdd-HHmmss'))

[IO.File]::WriteAllText($lock, "$PID", $Utf8)
try {
    Write-Output "Push $Branch ($($head.Substring(0, 12))) aus $wt nach $Remote; $envLine"
    $push = Invoke-Native 'git' @('-C', $wt, 'push', $Remote, "refs/heads/${Branch}:refs/heads/$Branch")
    [IO.File]::WriteAllLines($logFile, [string[]](@("# git push $Remote $Branch", "# $envLine", "# Exit $($push.code)") + $push.out), $Utf8)
} finally {
    Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue
    if ($ownDb -and -not $KeepDb) {
        if (-not $DbDownScript) { $DbDownScript = Join-Path $PSScriptRoot '..\bootstrap_test_db.ps1' }
        $down = Invoke-Native (Get-Process -Id $PID).Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $DbDownScript, '-Down')
        if ($down.code -ne 0) { Write-Output "Test-DB $env:DBTEST_CONTAINER nicht abgebaut (Exit $($down.code)); von Hand: .\scripts\bootstrap_test_db.ps1 -Down" }
        # -Down gibt den Port nur frei, wenn ein Container lief; ohne db_test-Lauf (Doku-Push, frueherer Hook rot) bliebe er reserviert.
        [void](Remove-SlotReservation -File $ReservationsFile -Container (Get-DbPortEntryName ([int]$env:DBTEST_PG_PORT)))
    }
}

$key = @($push.out | Where-Object { $_ -match '->|rejected|error|fatal|FAIL|Failed|hook' })
if (-not $key.Count) { $key = @($push.out | Select-Object -Last 10) }
$key | Select-Object -Last 15 | ForEach-Object { Write-Output "  $_" }
Write-Output "Log: $logFile"
if ($push.code -ne 0) { Write-Output "PUSH ROT (Exit $($push.code)); keine GitHub-Laeufe gestartet."; exit 1 }

if ($NoRuns) { Write-Output 'Gepusht; Laeufe nicht gestartet (-NoRuns).'; exit 0 }
$bad = 0
foreach ($wf in $Workflows) {
    $r = if ($GhScript) { Invoke-Native (Get-Process -Id $PID).Path @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $GhScript, 'workflow', 'run', "$wf.yml", '--ref', $Branch) }
         else { Invoke-Native 'gh' @('workflow', 'run', "$wf.yml", '--ref', $Branch) }
    if ($r.code -ne 0) { $bad++; Write-Output "Lauf $wf nicht gestartet: $($r.out -join ' ')" }
    else { Write-Output "Warten als Hintergrund-Befehl: .\scripts\check_ci_status.ps1 -Wait $wf -Sha $head" }
}
if ($bad) { exit 3 }
exit 0
