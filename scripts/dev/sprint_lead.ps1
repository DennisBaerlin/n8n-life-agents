#Requires -Version 7.6
# sprint_lead.ps1 -- Anmeldung der Sprint-Leitung: Ist schon eine andere Session angemeldet, wird die Anmeldung abgelehnt.
# Bibliothek, Ablage und Schnittstelle: scripts/lib/sprint_start.ps1.
# Bis die Sperren auf diese Anmeldung umgestellt sind, bleibt .claude/lead_session.txt die Wahrheit (Naeheres in der Bibliothek).
#   -Anmelden -Sprint s<n>  die aufrufende Session (CLAUDE_CODE_HOST_SESSION_ID) wird Leitung; dieselbe Session erneut: unveraendert
#                           (gleicher Sprint; ein anderer Sprint wird abgelehnt).
#   -Zeigen                 wer angemeldet ist.
#   -Abmelden               nur die angemeldete Session selbst und nur ohne belegten Platz. Eine abgestuerzte Leitung traegt
#                           scripts/dev/sprint_lead_release.ps1 aus.
# Usage: .\scripts\dev\sprint_lead.ps1 -Anmelden -Sprint s13
#        .\scripts\dev\sprint_lead.ps1 -Zeigen
#        .\scripts\dev\sprint_lead.ps1 -Abmelden
#        -MainRoot und -SessionId nur fuer den Test (scripts/dev/sprint_start_test.ps1).
# Exit-Code 0 = ok; 1 = abgelehnt oder Fehlbedienung (Grund auf stderr). 2 = fremde -SessionId ausserhalb des Tests.
param([switch]$Anmelden, [switch]$Zeigen, [switch]$Abmelden, [string]$Sprint, [string]$MainRoot,
    [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
$why = if ("$SessionId" -cne "$env:CLAUDE_CODE_HOST_SESSION_ID") { Get-TestOnlySwitchReason -Switch SessionId -MainRoot $MainRoot -ScriptRoot $PSScriptRoot -Instead 'Die eigene Kennung kommt aus der Umgebung (CLAUDE_CODE_HOST_SESSION_ID).' }
if ($why) { [Console]::Error.WriteLine($why); exit 2 }

# Meldung ueber stderr statt unbehandelter Ausnahme: Die Fehleransicht von pwsh bricht lange Zeilen um.
try {
    if (@(@($Anmelden, $Zeigen, $Abmelden) | Where-Object { $_ }).Count -ne 1) { throw 'Genau einen Modus angeben: -Anmelden, -Zeigen oder -Abmelden.' }
    if ($Anmelden) {
        $l = Register-SprintLead -MainRoot $MainRoot -Id $SessionId -Sprint $Sprint
        Write-Output "Sprint-Leitung angemeldet: $($l.id) (Sprint $($l.sprint), seit $($l.since))."
    } elseif ($Zeigen) {
        $l = Get-SprintLead $MainRoot
        if ($l) { Write-Output "Sprint-Leitung: $($l.id) (Sprint $($l.sprint), seit $($l.since))." } else { Write-Output 'Keine Sprint-Leitung angemeldet.' }
    } else {
        Unregister-SprintLead -MainRoot $MainRoot -Id $SessionId
        Write-Output "Sprint-Leitung abgemeldet: $SessionId."
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
