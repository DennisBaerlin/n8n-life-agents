#Requires -Version 7.6
# sprint_way.ps1 -- Weg eines Arbeitspakets beim Start: aus den Dateien des Briefs (Muster gegen start.commit aufgeloest; eine
# einzeln genannte Datei ohne Treffer und jedes Muster mit '*' zaehlen auch als neu angelegt) Arten, Form der Pruefung Plan (kurz/voll),
# riskant ja/nein, Pruefungen mit Beleg-Pflicht und ob der Plan das Ja des Owners braucht. Jedes Paket legt einen Plan ab. Die Pruefung vor dem Einspielen rechnet den Weg aus den wirklich geaenderten Dateien neu.
#   -Plan <datei>   legt den Plan ab: neueste Fassung neben den Brief (.claude/plans/<sprint>/plan-<paket>.md im Haupt-Checkout),  comment-lint: ok Ablage-Pfad, kein Plan-Verweis
#                   jede Fassung unveraenderlich in den Beleg-Ordner; ohne die Zeilen aus way.plan_card.lines und way.plan_lines nichts.
# Schreibt nur mit -Plan, und nur im Haupt-Checkout. Bibliothek: scripts/lib/sprint_evidence.ps1.
# Usage: .\scripts\dev\sprint_way.ps1 -Sprint s12 -Paket d2
#        .\scripts\dev\sprint_way.ps1 -Sprint s12 -Paket d2 -Plan .claude\plans\plan-d2.md
#        -MainRoot nur fuer den Test (scripts/dev/sprint_way_test.ps1).
# Exit-Code 0 = ok; 1 = abgelehnt oder Fehlbedienung (Grund auf stderr).
param([string]$Sprint, [string]$Paket, [string]$Plan, [string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_evidence.ps1')

try {
    if (-not $Sprint -or -not $Paket) { throw '-Sprint und -Paket angeben.' }
    $pk = Get-SprintPackage $MainRoot $Sprint $Paket -Strict
    $def = Get-SprintMainDef $pk.Main
    $files = Resolve-SprintBriefFiles $pk.Main $pk.Brief.start.commit @($pk.Brief.files)
    $way = Get-SprintWay $def $files
    Write-Output "Weg $Sprint-$Paket (aus den Dateien des Briefs bei $("$($pk.Brief.start.commit)".Substring(0, 12))):"
    foreach ($l in (Format-SprintWay $way)) { Write-Output "  $l" }
    if ($Plan) {
        $r = Save-SprintPlan $MainRoot $Sprint $Paket $Plan
        $lineCard = @($r.Lines.GetEnumerator() | Where-Object { -not (Test-SprintPlanLineNone "$($_.Value)") } | ForEach-Object { "$($_.Key): $($_.Value)" })
        Write-Output "Plan abgelegt: $($r.Path)"
        Write-Output "Fingerabdruck: $($r.Sha)"
        if ($way.PlanCard -or $lineCard.Count) {
            $why = @($(if ($way.PlanCard) { "riskant ($($way.RiskyKinds -join ', '))" }) + $lineCard) -join '; '
            Write-Output "Ja des Owners nötig ($why). Die Leitung zeigt dem Owner den Plan; erst mit seinem Wortlaut: .\scripts\dev\sprint_approval.ps1 -Sprint $Sprint -Paket $Paket -Plan $($r.Sha.Substring(0, 12))"
        } else { Write-Output 'Ja des Owners: nicht nötig.' }
    } else {
        $cur = Get-SprintCurrentPlan $pk $def
        Write-Output $(if ($cur) { "Abgelegter Plan: $($pk.PlanPath), Fassung $($cur.Sha.Substring(0, 12))" } else { "Noch kein Plan abgelegt: .\scripts\dev\sprint_way.ps1 -Sprint $Sprint -Paket $Paket -Plan <datei>" })
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
