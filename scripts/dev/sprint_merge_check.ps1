#Requires -Version 7.6
# sprint_merge_check.ps1 -- Pruefung vor dem Einspielen eines Arbeitszweigs in den Sammel-Zweig (Leitung). Lehnt ab, wenn:
#   brief / fingerabdruck   Brief von Hand geaendert oder Fingerabdruck weicht vom Register ab;
#   zweig / abzweig         Zweig fehlt oder start.commit des Briefs ist kein Vorfahre;
#   dateien                 eine geaenderte Datei trifft kein Muster des Briefs;
#   zone                    eine geaenderte Datei der geschuetzten Zone steht nicht einzeln im Brief;
#   plan                    normaler Weg (aus den wirklich geaenderten Dateien) ohne abgelegten Plan;
#   beleg <pruefung>        verlangter Beleg fehlt fuer den Stand des Zweigs oder hat offene Funde (plan: kein Beleg zu einer Fassung);
#   freigabe                riskanter Plan oder Kosten/Abweichung ohne Ja des Owners zur zuletzt abgelegten Fassung;
#   wissen                  eine Wissens-Datei ausserhalb der Zone bekommt einen neuen Satz zum Ablauf;
#   konfig                  die gemeinsame .git/config traegt einen fremden core.worktree oder ist nicht lesbar
#                           (Get-SharedWorktreeConfig, scripts/lib/git_sandbox.ps1).
# Laeuft nur aus dem Haupt-Checkout: Skript, Zonen-Liste, Ablauf-Datei, Register und Belege sind dann die des Haupt-Checkouts,
# vom Zweig zaehlen nur seine Commits. Nur lesend; mit -Record schreibt es bei Exit 0 den Beleg einspielen-<kopf12>.json, den R13 vor
# dem Einspielen verlangt (scripts/lib/merge_record.ps1), mit dem Ziel aus dem Register (integ_branch); fehlt es, kein Beleg und Exit 1. Bibliothek: scripts/lib/sprint_evidence.ps1. Test: scripts/dev/sprint_evidence_test.ps1.
# Usage: .\scripts\dev\sprint_merge_check.ps1 -Sprint s12 -Paket d2 -Zweig <Arbeitszweig> [-Record]
#        -MainRoot nur fuer den Test (hebt die Pruefung "aus dem Haupt-Checkout" auf).
# Exit-Code 0 = OK; 1 = abgelehnt oder Fehlbedienung.
param([string]$Sprint, [string]$Paket, [string]$Zweig, [string]$MainRoot, [switch]$Record)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_evidence.ps1')
. (Join-Path $PSScriptRoot '..\lib\merge_record.ps1')

try {
    if (-not $Sprint -or -not $Paket -or -not $Zweig) { throw '-Sprint, -Paket und -Zweig angeben.' }
    if (-not $MainRoot) {
        $own = [System.IO.Path]::GetFullPath("$(Invoke-SprintGit $PSScriptRoot @('rev-parse', '--show-toplevel'))".Trim()).TrimEnd('\', '/')
        $main = [System.IO.Path]::GetFullPath((Get-SprintMainRoot '')).TrimEnd('\', '/')
        if ($own -ne $main) { throw "Nur aus dem Haupt-Checkout ($main) starten, nicht aus einem Arbeitsordner ($own): sonst prüfte Code des Zweigs sich selbst." }
    }
    # Zuerst, und auch wenn die Pruefung danach scheitert: ein fremder core.worktree lenkte das Einspielen in einen anderen Ordner.
    . (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
    $cfgBad = try {
        $c = Get-SharedWorktreeConfig $(if ($MainRoot) { $MainRoot } else { Get-SprintMainRoot '' })
        if ($c.Value) { "core.worktree = $($c.Value) in $($c.ConfigPath); entfernen: .\scripts\git_config_guard.ps1" }
    } catch { "gemeinsame git-Config nicht lesbar: $($_.Exception.Message)" }
    Write-Output $(if ($cfgBad) { "ABGELEHNT  konfig: $cfgBad" } else { 'OK         konfig' })
    $m = Test-SprintMerge $MainRoot $Sprint $Paket $Zweig
    foreach ($r in $m.Results) { Write-Output $(if ($r.Ok) { "OK         $($r.Punkt)" } else { "ABGELEHNT  $($r.Punkt): $($r.Grund)" }) }
    $bad = @($m.Results | Where-Object { -not $_.Ok }).Count + [int][bool]$cfgBad
    if ($bad) { Write-Output "Prüfung vor dem Einspielen: ABGELEHNT ($bad Punkte)"; exit 1 }
    Write-Output "Prüfung vor dem Einspielen: OK ($Zweig bei $($m.Head.Substring(0, 12)))"
    if ($Record) {
        # Ziel nur aus dem Register: Der Sammel-Zweig heisst nicht immer integ/<sprint>, ein gebauter Name traefe den falschen.
        # Roh gelesen: Read-SprintRegister gibt nur sprint und pakete zurueck.
        $target = [string](Read-SprintJson (Get-SprintRegisterPath (Get-SprintMainRoot $MainRoot) $Sprint)).integ_branch
        if (-not (Test-MergeRecordTarget $target)) { throw "Kein Beleg geschrieben: Im Register von $Sprint fehlt integ_branch (der Sammel-Zweig integ/<name>) oder steht nicht so da. Nachtragen nur durch die Leitung: .\scripts\dev\sprint_integ_worktree.ps1 -Branch <sammel-zweig>; danach erneut mit -Record." }
        # Kopf nach der Pruefung erneut lesen: Ein Commit waehrend der Pruefung bekaeme sonst den Beleg des Stands davor.
        $now = "$(Invoke-SprintGit (Get-SprintMainRoot $MainRoot) @('rev-parse', '--verify', "$Zweig^{commit}"))".Trim()
        if ($now -cne $m.Head) { throw "Zweig $Zweig steht jetzt bei $($now.Substring(0, 12)), geprueft wurde $($m.Head.Substring(0, 12)); erneut pruefen." }
        $f = Get-MergeRecordPath (Get-SprintMainRoot $MainRoot) $Sprint $Paket $m.Head
        Write-SprintFile $f (ConvertTo-MergeRecordText $Sprint $Paket $Zweig $m.Head (Get-SprintNow) $target)
        Write-Output "Beleg geschrieben: $f"
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
