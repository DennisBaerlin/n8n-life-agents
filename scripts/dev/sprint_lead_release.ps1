#Requires -Version 7.6
# sprint_lead_release.ps1 -- traegt eine abgestuerzte Sprint-Leitung aus, damit sich eine neue anmelden kann.
# Eigene Datei, damit genau auf ihr die Erlauben-Karte liegen kann (Frage-Regel in .claude/settings.json, dort noch nicht
# eingetragen; bis dahin gilt dafuer das Owner-Wort im Chat). Die Kennung muss die angemeldete sein: So trifft ein verspaeteter Aufruf nie eine inzwischen neue Leitung.
# Bibliothek, Ablage und Schnittstelle: scripts/lib/sprint_start.ps1.
# Usage: .\scripts\dev\sprint_lead_release.ps1 -Id local_...
#        -MainRoot nur fuer den Test (scripts/dev/sprint_start_test.ps1).
# Exit-Code 0 = ausgetragen; 1 = keine oder eine andere Leitung angemeldet, Kennung ungueltig (Grund auf stderr).
param([string]$Id, [string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')

try {
    Unregister-SprintLead -MainRoot $MainRoot -Id $Id -Foreign
    Write-Output "Sprint-Leitung ausgetragen: $Id. Die neue Leitung meldet sich mit scripts/dev/sprint_lead.ps1 -Anmelden an."
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
