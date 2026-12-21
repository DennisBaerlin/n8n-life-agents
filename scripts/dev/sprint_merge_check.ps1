#Requires -Version 7.6
# sprint_merge_check.ps1 -- Pruefung vor der Anfrage eines Arbeitszweigs nach main (Leitung). Lehnt ab, wenn:
#   brief / fingerabdruck   Brief von Hand geaendert oder Fingerabdruck weicht vom Register ab;
#   zweig / abzweig         Zweig fehlt oder start.commit des Briefs ist kein Vorfahre;
#   main                    der Zweig enthaelt den Kopf von main nicht (origin/main, ohne Remote main);
#   dateien                 eine geaenderte Datei trifft kein Muster des Briefs (geaendert = merge-base(Kopf, main)..Kopf, auch fuer
#                           zone, plan und beleg);
#   zone                    eine geaenderte Datei der geschuetzten Zone steht nicht einzeln im Brief;
#   plan                    kein abgelegter Plan (jedes Paket legt vor dem Bau einen ab);
#   beleg <pruefung>        verlangter Beleg fehlt fuer den Stand des Zweigs oder hat offene Funde (plan: kein Beleg zu einer Fassung);
#                           bei code zaehlen Eintraege auf der Liste nicht als offen, solange ihre Backlog-Zeile steht; die Zahl steht
#                           auch bei OK dahinter (auf der Liste: n).
#   freigabe                riskanter Plan oder Kosten/Abweichung ohne Ja des Owners zur zuletzt abgelegten Fassung;
#   testrun                 eine im Zweig angelegte oder geaenderte Testdatei (Art test-case) hat keinen gruenen Beleg "Fall gelaufen" zu
#                           ihrem heutigen Inhalt (sprint_evidence.ps1 -TestFile); eine geloeschte braucht keinen;
#   repro                   Fehler-Paket (Brief cause: bug) ohne Nachstellung, oder "über <Eingang>" ohne roten Fall-Beleg auf einem
#                           frueheren und gruenen auf einem spaeteren Stand mit gleichem Inhalt der Testdatei. testrun und repro nur fuer
#                           Briefe ab Form 3; aeltere zeigen "Brief vor der Regel" (Uebergang). Ob das Rot der Fehler war und der Lauf die
#                           Testdatei fuhr, liest die Pruefung Code;
#   konfig                  die gemeinsame .git/config traegt einen fremden core.worktree oder ist nicht lesbar
#                           (Get-SharedWorktreeConfig, scripts/lib/git_sandbox.ps1).
# Mit -Final prueft es statt eines Pakets den aktuellen Sammel-Zweig des Sprints (scripts/lib/sprint_collect.ps1, Test-SprintCollect):
#   main                    der Sammel-Zweig enthaelt den Kopf von main nicht (Weg: sprint_merge.ps1 -Rebuild);
#   kette                   ein Commit seiner ersten Eltern-Linie seit main ist kein Merge mit Zeile "Collect-Package:";
#   pakete                  ein eingespieltes Paket hat keinen Beleg collect-<kopf12>.json oder keinen Text fuer genau diesen Kopf;
#   dateien / zone          eine geaenderte Datei passt zu keinem Brief der eingespielten Pakete bzw. steht als Datei der Zone in keinem
#                           einzeln; dazu konfig wie oben. Der Beleg mit -Record liegt im Ordner collect.branch.
# Laeuft nur aus dem Haupt-Checkout: Skript, Zonen-Liste, Ablauf-Datei, Register und Belege sind dann die des Haupt-Checkouts,
# vom Zweig zaehlen nur seine Commits. Nur lesend; mit -Record schreibt es bei Exit 0 den Beleg einspielen-<kopf12>.json mit Ziel main
# und dem geprueften Kopf von main, den R13 vor pr_merge.ps1 verlangt (scripts/lib/merge_record.ps1). Bibliothek:
# scripts/lib/sprint_evidence.ps1, scripts/lib/sprint_collect.ps1. Test: scripts/dev/sprint_evidence_test.ps1, sprint_merge_test.ps1.
# Usage: .\scripts\dev\sprint_merge_check.ps1 -Sprint s12 -Paket d2 -Zweig <Arbeitszweig> [-Record]
#        .\scripts\dev\sprint_merge_check.ps1 -Sprint s15 -Final [-Record]
#        -MainRoot nur fuer den Test (hebt die Pruefung "aus dem Haupt-Checkout" auf).
# Exit-Code 0 = OK; 1 = abgelehnt oder Fehlbedienung.
param([string]$Sprint, [string]$Paket, [string]$Zweig, [string]$MainRoot, [switch]$Record, [switch]$Final)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_collect.ps1')

try {
    if ($Final) { if (-not $Sprint -or $Paket -or $Zweig) { throw 'Mit -Final nur -Sprint angeben (kein -Paket, kein -Zweig).' } }
    elseif (-not $Sprint -or -not $Paket -or -not $Zweig) { throw '-Sprint, -Paket und -Zweig angeben.' }
    if (-not $MainRoot) {
        $own = [System.IO.Path]::GetFullPath("$(Invoke-SprintGit $PSScriptRoot @('rev-parse', '--show-toplevel'))".Trim()).TrimEnd('\', '/')
        $main = [System.IO.Path]::GetFullPath((Get-SprintMainRoot '')).TrimEnd('\', '/')
        if ($own -ne $main) { throw "Nur aus dem Haupt-Checkout ($main) starten, nicht aus einem Arbeitsordner ($own): sonst prüfte Code des Zweigs sich selbst." }
    }
    # Zuerst, und auch wenn die Pruefung danach scheitert: ein fremder core.worktree lenkte git-Befehle in einen anderen Ordner.
    . (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
    $cfgBad = try {
        $c = Get-SharedWorktreeConfig $(if ($MainRoot) { $MainRoot } else { Get-SprintMainRoot '' })
        if ($c.Value) { "core.worktree = $($c.Value) in $($c.ConfigPath); entfernen: .\scripts\git_config_guard.ps1" }
    } catch { "gemeinsame git-Config nicht lesbar: $($_.Exception.Message)" }
    Write-Output $(if ($cfgBad) { "ABGELEHNT  konfig: $cfgBad" } else { 'OK         konfig' })
    if ($Final) {
        $m = Test-SprintCollect $MainRoot $Sprint
        $Paket = $SprintCollectDirName; $Zweig = $m.Branch
    } else { $m = Test-SprintMerge $MainRoot $Sprint $Paket $Zweig }
    foreach ($r in $m.Results) { Write-Output "$(if ($r.Ok) { "OK         $($r.Punkt)" } else { "ABGELEHNT  $($r.Punkt): $($r.Grund)" })$(if ($r.Note) { " ($($r.Note))" })" }
    $bad = @($m.Results | Where-Object { -not $_.Ok }).Count + [int][bool]$cfgBad
    if ($bad) { Write-Output "Prüfung vor dem Einspielen: ABGELEHNT ($bad Punkte)"; exit 1 }
    Write-Output "Prüfung vor dem Einspielen: OK ($Zweig bei $($m.Head.Substring(0, 12)))"
    if ($Record) {
        # Kopf nach der Pruefung erneut lesen: Ein Commit waehrend der Pruefung bekaeme sonst den Beleg des Stands davor.
        $now = "$(Invoke-SprintGit (Get-SprintMainRoot $MainRoot) @('rev-parse', '--verify', "$Zweig^{commit}"))".Trim()
        if ($now -cne $m.Head) { throw "Zweig $Zweig steht jetzt bei $($now.Substring(0, 12)), geprueft wurde $($m.Head.Substring(0, 12)); erneut pruefen." }
        $f = Get-MergeRecordPath (Get-SprintMainRoot $MainRoot) $Sprint $Paket $m.Head
        Write-SprintFile $f (ConvertTo-MergeRecordText $Sprint $Paket $Zweig $m.Head (Get-SprintNow) 'main' $m.MainHead)
        Write-Output "Beleg geschrieben: $f"
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
