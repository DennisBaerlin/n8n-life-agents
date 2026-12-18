#Requires -Version 7.6
# sprint_end_numbers.ps1 -- Sprint-Ende: rechnet die fehlenden Messpunkte nach und zeigt die Zahlen zu Tempo und Auslastung. Nach
# jedem Einspielen aufrufen, nicht erst am Sprint-Ende: Ein Lauf kostet einen Abruf, ohne Anmeldung gehen 60 je Stunde, 10 bleiben
# frei. Fehlt etwas, holt der naechste Aufruf (eine Stunde spaeter) den Rest. Reihe und Ergebnis liegen im Haupt-Checkout unter .local.
# Bibliothek: scripts/lib/sprint_end_numbers.ps1. Test: scripts/dev/sprint_end_numbers_test.ps1.
# Usage: .\scripts\dev\sprint_end_numbers.ps1 [-Record] [-NoFetch]
#        -Record schreibt je Fund eine Zeile ins Backlog und legt numbers.txt fuer die Uebergabe ab; ohne ist der Lauf eine Probe. -NoFetch liest GitHub nicht (zu Laeufen dann
#        kein Urteil). -MainRoot, -BacklogFile, -ProcessFile, -LogRoot, -AppRoot nur fuer den Test.
# Dazu der Verbrauch je Paket und Modell aus den Sitzungs-Protokollen von Claude Code (Eingabe, Ausgabe, Cache geschrieben, Cache gelesen
# getrennt, je Antwort einmal, Unteragenten mit); ein fehlendes Feld in einer Protokoll-Zeile ist ein Fehler (Exit 2).
# Dazu Start-Menge, Menge je Paket und Notizen in Byte mit Vorwert (nur Anzeige; fehlender Gedaechtnis-Ordner heisst "nicht vorhanden").
# Exit-Code 0 = ohne Fund, 1 = Fund, 2 = unvollstaendig oder Fehler (nie als gruen werten).
param([switch]$Record, [switch]$NoFetch, [string]$MainRoot, [string]$BacklogFile, [string]$ProcessFile, [string]$LogRoot, [string]$AppRoot)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_end_numbers.ps1')

try {
    $r = Invoke-SprintCloseNumbers -MainRoot $MainRoot -ProcessFile $ProcessFile -NoFetch:$NoFetch -Archive:$Record -LogRoot $LogRoot -AppRoot $AppRoot
    foreach ($l in $r.Lines) { Write-Output $l }
    foreach ($f in $r.Findings) { Write-Output "FUND: $f" }
    if ($Record -and $r.Records.Count) { Add-SprintCloseFindings $r.Records (Get-SprintMainRoot $MainRoot) $BacklogFile }
    exit $r.Code
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
