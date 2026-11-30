#Requires -Version 5.1
# Volle Prueflaeufe mit Docker laufen auf GitHub, nicht auf dem Entwickler-Rechner: mehrere Sessions mit eigenen Containern brachten
# Docker Desktop an seine Speichergrenze (WSL-Distro gestoppt, alle Laeufe tot). Lokal bleiben db_test -Filter (einzelne Dateien) und
# die Commit-Haken ohne Docker. Jeder volle Lauf ruft am Anfang Assert-LocalFullRunAllowed und bricht ohne Ausnahme sofort ab,
# bevor ein Container startet. Test: scripts/dev/local_runs_test.ps1 (auch, dass jeder dieser Starts die Sperre ruft).
#
# Ausnahme (z. B. GitHub gestoert) nur mit Owner-Wort: $env:LIFEAGENTS_LOCAL_FULL='<Begruendung, wer hat es wann erlaubt>'.
# Auf GitHub-Runnern (GITHUB_ACTIONS=true) gehoert der Rechner dem Lauf: dort gilt die Sperre nicht.

$LocalFullRunMinReason = 15

# Haken der Stufe manual, deren Skript die Sperre ruft: pre_push_check.ps1 ueberspringt sie lokal (laufen in CI, siehe
# scripts/ci_prek_shard.ps1 -Elsewhere), statt mitten im Lauf abzubrechen.
$LocalFullRunHooks = @('db-test', 'schema-upgrade-test', 'apt-repo-test')

# $true, wenn ein voller Lauf hier laufen darf; -Env* nur fuer den Test.
function Test-LocalFullRunAllowed {
    param([string]$EnvReason = $env:LIFEAGENTS_LOCAL_FULL, [string]$EnvCi = $env:GITHUB_ACTIONS)
    if ($EnvCi -eq 'true') { return $true }
    return ("$EnvReason".Trim().Length -ge $LocalFullRunMinReason)
}

# -What: was gestartet werden sollte (fuer die Meldung). Wirft mit dem Weg ueber GitHub; mit Ausnahme nur ein Hinweis.
function Assert-LocalFullRunAllowed {
    param([Parameter(Mandatory)][string]$What, [string]$EnvReason = $env:LIFEAGENTS_LOCAL_FULL, [string]$EnvCi = $env:GITHUB_ACTIONS)
    if ($EnvCi -eq 'true') { return }
    $reason = "$EnvReason".Trim()
    if ($reason.Length -ge $LocalFullRunMinReason) {
        Write-Host "Voller Lauf lokal als Ausnahme ($What): $reason" -ForegroundColor Yellow
        return
    }
    $short = if ($reason) { " (Begruendung '$reason' zu kurz, mindestens $LocalFullRunMinReason Zeichen)" } else { '' }
    throw ("Voller Lauf lokal gesperrt: $What laeuft auf GitHub. Weg: die Leitung pusht den Branch, dann Handstart " +
           "(gh workflow run free-gates.yml bzw. ci.yml/genericity.yml --ref <branch>). Lokal erlaubt: db_test.ps1 -Filter fuer die " +
           "eigenen Dateien und die Commit-Haken. Ausnahme nur mit Owner-Wort: `$env:LIFEAGENTS_LOCAL_FULL='<Begruendung>'$short.")
}
