#Requires -Version 7.6
# Volle Prueflaeufe mit Docker laufen auf GitHub, nicht auf dem Entwickler-Rechner: mehrere Sessions mit eigenen Containern brachten
# Docker Desktop an seine Speichergrenze (WSL-Distro gestoppt, alle Laeufe tot). Lokal bleiben db_test -Filter (einzelne Dateien) und
# die Commit-Haken ohne Docker. Jeder volle Lauf ruft am Anfang Assert-LocalFullRunAllowed und bricht ohne Ausnahme sofort ab,
# bevor ein Container startet. Test: scripts/dev/local_runs_test.ps1 (auch, dass jeder dieser Starts die Sperre ruft).
#
# Ausnahme (z. B. GitHub gestoert, bezahlte Suiten mit -PaidRun) nur im offenen Owner-Fenster (scripts/grant_owner_window.ps1).
# Die Sperre sieht nur eine gueltige Fenster-Datei im Haupt-Checkout; dass der Owner sie oeffnete, sichern die Text-Abgleiche der
# Hooks enforce_owner_window (Shell) und enforce_app_window (Edit/Write) (Schutz vor Versehen). Ein offenes Fenster gibt allen Sessions zugleich volle Laeufe frei.
# pre_push_check.ps1 (Test-LocalFullRunAllowed) faehrt die Docker-Haken trotzdem nur auf GitHub, damit ein Push im Fenster leicht bleibt.
# Auf GitHub-Runnern (GITHUB_ACTIONS=true) gehoert der Rechner dem Lauf: dort gilt die Sperre nicht.

# Die eine Liste der Skripte, die einen vollen Lauf starten, mit ihrem Haken der Stufe manual ('' = ohne eigenen Haken; der
# Test-Verbund startet aus den Suiten). Jedes ruft die Sperre vor dem ersten Docker-Schritt; scripts/dev/local_runs_test.ps1
# prueft das als Text, auch dass jedes Skript mit Sperr-Aufruf hier steht.
$LocalFullRunScripts = [ordered]@{
    'scripts/db_test.ps1'                  = 'db-test'
    'scripts/dev/schema_upgrade_test.ps1'  = 'schema-upgrade-test'
    'scripts/dev/apt_repo_test.ps1'        = 'apt-repo-test'
    'scripts/dev/bootstrap_test_stack.ps1' = ''
    'scripts/dev/run_free_gates.ps1'       = ''
    'provisioning/kern/test/try.ps1'       = ''
}
# Skripte (ohne *_test.ps1), die bootstrap_test_db.ps1 oder bootstrap_test_stack.ps1 starten, ohne einen vollen Lauf zu sein; je
# der Grund. Wer eines der beiden startet und in keiner der zwei Listen steht, ist in local_runs_test rot.
$LocalContainerScripts = [ordered]@{
    'scripts/dev/push_branch.ps1'          = 'baut nach dem Hochladen nur die eigene Test-DB ab (-Down)'
    'scripts/dev/stop_test_containers.ps1' = 'baut nur ab (-Down), startet nichts'
}
# Haken dieser Skripte: pre_push_check.ps1 ueberspringt sie lokal (laufen in CI, siehe scripts/ci_prek_shard.ps1 -Elsewhere), statt
# mitten im Lauf abzubrechen.
$LocalFullRunHooks = @($LocalFullRunScripts.Values | Where-Object { $_ })

# Owner-Fenster offen? Dieselbe Suche wie die Hooks (nur .claude/owner_grant.txt im Haupt-Checkout, abgelaufen = zu, Fehler = zu).
function Test-OwnerWindowOpen {
    try {
        . (Join-Path $PSScriptRoot '..\..\.claude\hooks\lib\grant_window.ps1')
        return [bool](Test-GrantWindow 'owner_grant.txt')
    } catch { return $false }
}

# $true, wenn pre_push_check.ps1 die Docker-Haken fahren soll: nur auf einem GitHub-Runner. -EnvCi nur fuer den Test.
function Test-LocalFullRunAllowed {
    param([string]$EnvCi = $env:GITHUB_ACTIONS)
    return ($EnvCi -eq 'true')
}

# -What: was gestartet werden sollte (fuer die Meldung). -PaidRun: Lauf fuer bezahlte Suiten (eigener erster Satz, kein Weg ueber
# GitHub). Frei auf einem GitHub-Runner oder im offenen Owner-Fenster, sonst wirft es mit dem Befehl fuer das Fenster samt Ort.
# Die Meldung liest der Owner: erster Satz, was passiert und was es heisst. ASCII, weil Aufrufer die Ausgabe erst danach auf UTF-8
# stellen (apt_repo_test, schema_upgrade_test). -EnvCi/-OwnerWindow nur fuer den Test.
function Assert-LocalFullRunAllowed {
    param([Parameter(Mandatory)][string]$What, [switch]$PaidRun, [string]$EnvCi = $env:GITHUB_ACTIONS, [object]$OwnerWindow = $null)
    if ($EnvCi -eq 'true') { return }
    if ($null -eq $OwnerWindow) { $OwnerWindow = Test-OwnerWindowOpen }
    $kind = if ($PaidRun) { 'Bezahlter Lauf' } else { 'Voller Lauf' }
    if ($OwnerWindow) { Write-Host "$kind lokal im Owner-Fenster ($What)." -ForegroundColor Yellow; return }
    # Fester Ort fuer den Owner: Das Skript schreibt von jedem Checkout in den Haupt-Ordner, die Meldung nennt dessen Pfad.
    $main = try { Split-Path ([string](& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)) -Parent } catch { '' }
    $where = if ($main) { "im Haupt-Ordner des Repos ($main)" } else { 'im Haupt-Ordner des Repos' }
    if ($PaidRun) {
        $first = "Hier ist ein bezahlter Testlauf gestoppt ($What): Er laeuft nur auf diesem Rechner und nur bei offenem Owner-Fenster."
        $open = "Soll er laufen, oeffnet der Owner das Fenster im Terminal $where, danach startet die Session den Lauf neu:"
        $rest = 'Fuer die Session: Ohne Fenster bleibt der Lauf aus; erlaubt bleiben db_test.ps1 -Filter fuer die eigenen Dateien und die Commit-Haken.'
    } else {
        $first = "Hier ist ein voller Prueflauf gestoppt ($What): Er braucht viel Speicher und laeuft deshalb auf GitHub, auf diesem Rechner nur bei offenem Owner-Fenster."
        $open = "Soll er doch hier laufen (etwa weil GitHub gestoert ist), oeffnet der Owner das Fenster im Terminal $where, danach startet die Session den Lauf neu:"
        $rest = 'Fuer die Session: Ohne Fenster pusht Claude den Zweig und startet den Lauf auf GitHub (.\scripts\dev\workflow_run.ps1 -Workflow free-gates -Ref <branch>, ' +
                'fuer ci oder genericity derselbe Befehl). Erlaubt bleiben db_test.ps1 -Filter fuer die eigenen Dateien und die Commit-Haken.'
    }
    # Eine gesetzte LIFEAGENTS_LOCAL_FULL bewirkt nichts; die Meldung sagt es, damit niemand auf sie als Ausnahme baut.
    $old = if ("$env:LIFEAGENTS_LOCAL_FULL".Trim()) { "`nDie Variable LIFEAGENTS_LOCAL_FULL gibt nichts mehr frei." } else { '' }
    # Der Teil fuer den Owner (zwei Saetze und Befehl) steht fuer sich; nach einer Leerzeile folgt der Absatz an die Session.
    throw "$first`n$open`n    .\scripts\grant_owner_window.ps1`n`n$rest$old"
}
