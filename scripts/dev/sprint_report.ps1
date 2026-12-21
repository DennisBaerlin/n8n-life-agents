#Requires -Version 7.6
# sprint_report.ps1 -- Bericht einer Arbeits-Session an die Leitung, erzeugt aus Brief, Belegen, Plan und Diff des Zweigs, in dem
# der Aufruf laeuft: Weg, Belege mit Zahlen, Plan-Runden, Faelle gelaufen (je Beleg Ort, Ergebnis, Stand, Testdateien), Zeile
# "Nachstellung: ...", geaenderte Dateien, Zeile "aendert Regeln: ja/nein" und eine Vorschau der
# Pruefung vor dem Einspielen. Die Vorschau laeuft mit dem Code des Arbeitsordners und ist nicht die Pruefung der Leitung
# (scripts/dev/sprint_merge_check.ps1 aus dem Haupt-Checkout). Frei geschrieben wird nur der Abschnitt Offen (-Offen <datei>).
# Nur lesend; Ausgabe auf stdout. Bibliothek: scripts/lib/sprint_evidence.ps1. Test: scripts/dev/sprint_evidence_test.ps1.
# Usage: .\scripts\dev\sprint_report.ps1 -Sprint s12 -Paket d2 [-Offen <datei>]
#        -MainRoot nur fuer den Test.
# Exit-Code 0 = Bericht erzeugt (auch wenn die Vorschau Ablehnungen zeigt); 1 = Fehlbedienung (Grund auf stderr).
param([string]$Sprint, [string]$Paket, [string]$Offen, [string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_evidence.ps1')

try {
    if (-not $Sprint -or -not $Paket) { throw '-Sprint und -Paket angeben.' }
    $file = if ($Offen) { (Resolve-Path -LiteralPath $Offen).Path }
    [Console]::Out.Write((Get-SprintReport $MainRoot $Sprint $Paket (Get-Location).Path $file))
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
