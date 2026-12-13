#Requires -Version 7.6
# sprint_evidence.ps1 -- haelt nach einer Pruefung ihren Beleg fest (letzter Schritt jeder Pruefung). Der Ergebnis-Text der Pruefung
# traegt je genau eine Zeile:
#   Stand: <Commit oder Plan-Fingerabdruck, mindestens 12 Zeichen>
#   Funde: <Zahl>
#   Abgelehnt: <Zahl>    (abgelehnte Funde, je mit Grund im Text)
# und hoechstens eine Zeile Erledigt: <Zahl> (offene Funde des Belegs davor, die dieser Lauf als behoben gesehen hat; ohne die
# Zeile bleiben sie offen).
# Code-Pruefungen (code, sicht, paritaet; bezahlt und recherche nur als Form): Stand = sauberer Kopf des Arbeitsordners, in dem der Aufruf laeuft.
# Der Beleg deckt den Bereich vom Ende der bisherigen Kette dieser Pruefung (am Anfang start.commit des Briefs) bis zum Kopf.
# Pruefung plan: Stand = eine mit scripts/dev/sprint_way.ps1 -Plan abgelegte Fassung; jede Runde ein eigener Beleg.
# Kein Beleg (Exit 1), wenn eine Zeile fehlt, der Stand nicht passt, der Arbeitsordner nicht sauber ist oder der Brief nicht mehr
# zum Fingerabdruck im Register passt. Schreibt nur in den Haupt-Checkout (.claude/sprint/belege/<sprint>/<paket>/) und haengt
# danach die Zeile zum Beleg an das Tagebuch (scripts/lib/journal.ps1). Scheitert die Zeile, bleibt der Beleg.
# Bibliothek: scripts/lib/sprint_evidence.ps1. Test: scripts/dev/sprint_evidence_test.ps1.
# Usage: .\scripts\dev\sprint_evidence.ps1 -Sprint s12 -Paket d2 -Pruefung code -Bericht <datei>
#        -MainRoot nur fuer den Test.
# Exit-Code 0 = Beleg und Tagebuch-Zeile geschrieben; 1 = kein Beleg; 2 = Beleg steht, Tagebuch-Zeile fehlt (Grund auf stderr).
param([string]$Sprint, [string]$Paket, [string]$Pruefung, [string]$Bericht, [string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')

try {
    if (-not $Sprint -or -not $Paket -or -not $Pruefung -or -not $Bericht) { throw '-Sprint, -Paket, -Pruefung und -Bericht angeben.' }
    $file = (Resolve-Path -LiteralPath $Bericht).Path
    $b = Write-SprintEvidence -MainRoot $MainRoot -Sprint $Sprint -Paket $Paket -Check $Pruefung -ReportFile $file -RepoDir (Get-Location).Path
    if ($Pruefung -ceq $SprintPlanCheck) {
        Write-Output "Beleg plan Runde $($b.runde): Fassung $($b.plan_sha256.Substring(0, 12)), Funde $($b.funde), abgelehnt $($b.abgelehnt), offen $($b.offen)."
    } else {
        Write-Output "Beleg ${Pruefung}: $($b.von.Substring(0, 12))..$($b.bis.Substring(0, 12)), Funde $($b.funde), abgelehnt $($b.abgelehnt), erledigt $([int]$b.erledigt) von $([int]$b.offen_vorher), offen $($b.offen)."
        if ($b.offen) { Write-Output 'Offene Funde: einarbeiten, committen, Prüfung über die Änderung noch einmal laufen lassen und neu belegen; ihr Ergebnis-Text nennt die behobenen mit Erledigt: <Zahl>.' }
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
try {
    $null = Add-JournalEvidence -Main (Get-SprintMainRoot $MainRoot) -Obj $b
} catch {
    [Console]::Error.WriteLine("Beleg steht, Tagebuch-Zeile fehlt: $($_.Exception.Message) Nicht neu belegen, sondern .\scripts\dev\journal_add.ps1 -Nachtragen.")
    exit 2
}
exit 0
