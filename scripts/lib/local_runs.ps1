#Requires -Version 7.6
# Volle Prueflaeufe mit Docker laufen auf GitHub, nicht auf dem Entwickler-Rechner: mehrere Sessions mit eigenen Containern brachten
# Docker Desktop an seine Speichergrenze (WSL-Distro gestoppt, alle Laeufe tot). Lokal bleiben db_test -Filter (einzelne Dateien) und
# die Commit-Haken ohne Docker. Jeder volle Lauf ruft am Anfang Assert-LocalFullRunAllowed und bricht ohne Ausnahme sofort ab,
# bevor ein Container startet. Test: scripts/dev/local_runs_test.ps1 (auch, dass jeder dieser Starts die Sperre ruft).
#
# Ausnahme (z. B. GitHub gestoert) nur mit Owner-Wort: $env:LIFEAGENTS_LOCAL_FULL='<Begruendung, wer hat es wann erlaubt>'.
# Bezahlte Suiten (Verbund mit echter KI, -PaidRun) laufen nur lokal: Dort ist das offene Owner-Fenster (grant_owner_window.ps1)
# das Owner-Wort, ein zweites davor hielte jeden bezahlten Lauf an. Nur dort, damit ein Push im Fenster nicht die Docker-Haken
# lokal faehrt (pre_push_check.ps1 fragt Test-LocalFullRunAllowed).
# Auf GitHub-Runnern (GITHUB_ACTIONS=true) gehoert der Rechner dem Lauf: dort gilt die Sperre nicht.

$LocalFullRunMinReason = 15

# Haken der Stufe manual, deren Skript die Sperre ruft: pre_push_check.ps1 ueberspringt sie lokal (laufen in CI, siehe
# scripts/ci_prek_shard.ps1 -Elsewhere), statt mitten im Lauf abzubrechen.
$LocalFullRunHooks = @('db-test', 'schema-upgrade-test', 'apt-repo-test')

# Owner-Fenster offen? Dieselbe Suche wie die Hooks (nur .claude/owner_grant.txt im Haupt-Checkout, abgelaufen = zu, Fehler = zu).
function Test-OwnerWindowOpen {
    try {
        . (Join-Path $PSScriptRoot '..\..\.claude\hooks\lib\grant_window.ps1')
        return [bool](Test-GrantWindow 'owner_grant.txt')
    } catch { return $false }
}

# $true, wenn ein voller Lauf hier laufen darf; -Env* nur fuer den Test.
function Test-LocalFullRunAllowed {
    param([string]$EnvReason = $env:LIFEAGENTS_LOCAL_FULL, [string]$EnvCi = $env:GITHUB_ACTIONS)
    if ($EnvCi -eq 'true') { return $true }
    return ("$EnvReason".Trim().Length -ge $LocalFullRunMinReason)
}

# -What: was gestartet werden sollte (fuer die Meldung). -PaidRun: Lauf fuer bezahlte Suiten, das offene Owner-Fenster gibt frei.
# Wirft mit dem Weg ueber GitHub; mit Ausnahme nur ein Hinweis. -Env*/-OwnerWindow nur fuer den Test.
function Assert-LocalFullRunAllowed {
    param([Parameter(Mandatory)][string]$What, [switch]$PaidRun, [string]$EnvReason = $env:LIFEAGENTS_LOCAL_FULL,
          [string]$EnvCi = $env:GITHUB_ACTIONS, [object]$OwnerWindow = $null)
    if ($EnvCi -eq 'true') { return }
    $reason = "$EnvReason".Trim()
    if ($reason.Length -ge $LocalFullRunMinReason) {
        Write-Host "Voller Lauf lokal als Ausnahme ($What): $reason" -ForegroundColor Yellow
        return
    }
    if ($PaidRun) {
        if ($null -eq $OwnerWindow) { $OwnerWindow = Test-OwnerWindowOpen }
        if ($OwnerWindow) { Write-Host "Bezahlter Lauf lokal im Owner-Fenster ($What)." -ForegroundColor Yellow; return }
    }
    $short = if ($reason) { " (Begruendung '$reason' zu kurz, mindestens $LocalFullRunMinReason Zeichen)" } else { '' }
    $paid = if ($PaidRun) { ' Bezahlter Lauf: Owner-Fenster ist zu, der Owner oeffnet es mit scripts/grant_owner_window.ps1.' } else { '' }
    throw ("Voller Lauf lokal gesperrt: $What laeuft auf GitHub. Weg: die Leitung pusht den Branch, dann Handstart " +
           "(.\scripts\dev\workflow_run.ps1 -Workflow free-gates bzw. ci/genericity -Ref <branch>). Lokal erlaubt: db_test.ps1 -Filter fuer die " +
           "eigenen Dateien, die Commit-Haken und bezahlte Suiten im offenen Owner-Fenster. Ausnahme nur mit Owner-Wort: " +
           "`$env:LIFEAGENTS_LOCAL_FULL='<Begruendung>'$short.$paid")
}
