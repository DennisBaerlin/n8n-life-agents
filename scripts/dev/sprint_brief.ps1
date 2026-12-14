#Requires -Version 7.6
# sprint_brief.ps1 -- schreibt den Brief eines Arbeitspakets: Owner-Wortlaut unveraendert, Aufgabe, Weg aus der Ablauf-Datei, Zusatz
# fuer die Aufgabenart, Dateien mit Satz zum Besitz, Satz zur geschuetzten Zone, Modell und Denkstufe der Rolle. Das Paket steht danach
# als "bereit" im Register; Abzweig und Container fuellt erst scripts/dev/sprint_slot.ps1 -Belegen ein.
# Nur die angemeldete Sprint-Leitung (scripts/dev/sprint_lead.ps1). Aufbau, Ort und Maschinenteil: scripts/lib/sprint_start.ps1.
# Einen eigenen Brief im Zustand bereit schreibt ein erneuter Aufruf neu; einen belegten oder einen, den das Register nicht kennt, nie.
#   -Paket          1-12 Zeichen a-z, 0-9, Bindestrich; Brief: <Haupt-Checkout>/.claude/plans/<sprint>/brief-<paket>.md  comment-lint: ok Ablage-Pfad
#   -Rolle          eine Rolle work_* aus config/process.json; Modell und Denkstufe kommen nur von dort.
#   -WortlautDatei  der Owner-Wortlaut als Datei, Byte fuer Byte uebernommen; nur CRLF wird LF, Leerzeilen am Ende fallen weg.
#   -AufgabeDatei   Aufgabe mit "Fertig, wenn", als Datei.
#   -Dateien        Komma-Liste repo-relativer Muster; eine Datei der geschuetzten Zone gilt nur einzeln genannt (ohne *).
#   -Zusatz         Komma-Liste aus den Skills der Gruppe build ohne build-feature (config/process.json), oder weglassen.
# Usage: .\scripts\dev\sprint_brief.ps1 -Paket d1 -Rolle work_design -WortlautDatei <datei> -AufgabeDatei <datei> -Dateien 'scripts/dev/x.ps1,scripts/lib/x.ps1' [-Zusatz build-ui]
#        -MainRoot, -SessionId, -ProcessFile nur fuer den Test (scripts/dev/sprint_start_test.ps1).
# Exit-Code 0 = Brief geschrieben; 1 = kein Brief (Grund auf stderr). 2 = fremde -SessionId ausserhalb des Tests.
param([string]$Paket, [string]$Rolle, [string]$WortlautDatei, [string]$AufgabeDatei, [string]$Dateien, [string]$Zusatz,
    [string]$MainRoot, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID, [string]$ProcessFile)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
$why = if ("$SessionId" -cne "$env:CLAUDE_CODE_HOST_SESSION_ID") { Get-TestOnlySwitchReason -Switch SessionId -MainRoot $MainRoot -ScriptRoot $PSScriptRoot -Instead 'Die eigene Kennung kommt aus der Umgebung (CLAUDE_CODE_HOST_SESSION_ID).' }
if ($why) { [Console]::Error.WriteLine($why); exit 2 }

try {
    $a = @{ MainRoot = $MainRoot; SessionId = $SessionId; Paket = $Paket; Role = $Rolle; WortlautFile = $WortlautDatei
        AufgabeFile = $AufgabeDatei; Files = @($Dateien); Addons = @($Zusatz); ProcessFile = $ProcessFile }
    $path = New-SprintBrief @a
    Write-Output "Brief geschrieben: $path (Paket $Paket bereit). Start: .\scripts\dev\sprint_slot.ps1 -Belegen -Paket $Paket"
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
