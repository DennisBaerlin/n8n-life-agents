#Requires -Version 7.6
# sprint_slot.ps1 -- Zaehler fuer gleichzeitige Arbeits-Sessions (Hoechstzahl limits.max_sessions in config/process.json) und Start-
# Angaben je Arbeitspaket. Startet selbst nie eine Session: Den Start macht die Sprint-Leitung mit start_session und den Werten von
# -Belegen. Nur die angemeldete Sprint-Leitung (scripts/dev/sprint_lead.ps1). Bibliothek und Register: scripts/lib/sprint_start.ps1.
#   -Belegen -Paket p   nur aus "bereit": lehnt ab, wenn die Hoechstzahl erreicht ist (belegt + laeuft); sonst Abzweig (lokaler
#                       integ/<sprint>, der den Kopf von main enthalten muss, sonst main), freie Ports reservieren, Brief um die
#                       Start-Angaben ergaenzen, Werte fuer start_session ausgeben (Modell, Denkstufe, source_branch, Start-Text).
#   -Laeuft -Paket p -Id local_... -Branch <zweig>   nach dem Start: Session und ihren Zweig eintragen (den Zweig nennt das
#                       Ergebnis von start_session, sonst git worktree list); die Pruefung vor dem Einspielen lehnt dann jeden anderen ab.
#   -MoveBase -Paket p -Commit <sha>   Abzweig eines belegten oder laufenden Pakets auf einen neueren Stand des Sammel-Zweigs setzen,
#                       etwa nachdem ein Paket eingespielt wurde, auf dem es aufbaut. Hat das Paket schon einen Beleg am Code:
#                       Exit 1, nichts geschrieben. Gibt den git-Befehl aus, der den Arbeitsordner nachzieht.
#   -Fertig -Paket p    nach Einspielen oder Verwerfen, auch fuer ein nie gestartetes Paket: Platz und eigene Port-Reservierungen frei.
#                       Mit -Sprint s<n> ein Paket eines frueheren Sprints (abgestuerzte Leitung); es zaehlt bis dahin mit.
#   -Zeigen             alle Pakete mit Zustand.
#   -Vorschlag          freie Plaetze fuellen: freie Plaetze und die aeltesten bereiten Pakete; aendert nichts, startet nichts.
# Usage: .\scripts\dev\sprint_slot.ps1 -Belegen -Paket d1
#        .\scripts\dev\sprint_slot.ps1 -Laeuft -Paket d1 -Id local_... -Branch feat/...
#        .\scripts\dev\sprint_slot.ps1 -MoveBase -Paket d1 -Commit <sha>
#        .\scripts\dev\sprint_slot.ps1 -Fertig -Paket d1
#        .\scripts\dev\sprint_slot.ps1 -Vorschlag
#        -MainRoot, -SessionId, -ProcessFile, -InUsePorts (Komma-Liste statt docker ps) nur fuer den Test (scripts/dev/sprint_start_test.ps1).
# Exit-Code 0 = ok; 1 = abgelehnt oder Fehlbedienung (Grund auf stderr). 2 = fremde -SessionId ausserhalb des Tests.
param([switch]$Belegen, [switch]$Laeuft, [switch]$Fertig, [switch]$Zeigen, [switch]$Vorschlag, [switch]$MoveBase, [string]$Paket, [string]$Id,
    [string]$Sprint, [string]$Branch, [string]$Commit,
    [string]$MainRoot, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID, [string]$ProcessFile, [string]$InUsePorts)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
$why = if ("$SessionId" -cne "$env:CLAUDE_CODE_HOST_SESSION_ID") { Get-TestOnlySwitchReason -Switch SessionId -MainRoot $MainRoot -ScriptRoot $PSScriptRoot -Instead 'Die eigene Kennung kommt aus der Umgebung (CLAUDE_CODE_HOST_SESSION_ID).' }
if ($why) { [Console]::Error.WriteLine($why); exit 2 }

try {
    if (@(@($Belegen, $Laeuft, $Fertig, $Zeigen, $Vorschlag, $MoveBase) | Where-Object { $_ }).Count -ne 1) { throw 'Genau einen Modus angeben: -Belegen, -Laeuft, -Fertig, -Zeigen, -Vorschlag oder -MoveBase.' }
    if (($Belegen -or $Laeuft -or $Fertig -or $MoveBase) -and -not $Paket) { throw '-Paket fehlt.' }
    if ($Belegen) {
        # Splat statt if-Ausdruck: Ein if als Ausdruck rollt eine leere Liste zu $null aus, und $null hiesse "selbst lesen".
        $ports = @{}
        if ($PSBoundParameters.ContainsKey('InUsePorts')) { $ports.InUse = [int[]]@($InUsePorts -split ',' | Where-Object { $_.Trim() } | ForEach-Object { [int]$_ }) }
        $r = Add-SprintSlot -MainRoot $MainRoot -SessionId $SessionId -Paket $Paket -ProcessFile $ProcessFile @ports
        $e = $r.Entry
        Write-Output "Platz belegt: Paket $Paket ($($r.Busy) von $($r.Max) belegt). Brief: $($r.Path)"
        Write-Output 'Start mit start_session:'
        Write-Output "  model: $($e.model)"
        Write-Output "  effort: $($e.effort)"
        Write-Output "  source_branch: $($e.start.branch)"
        Write-Output "  prompt: Lies deinen Brief $($r.Path) vollständig und arbeite danach."
        Write-Output "Danach: .\scripts\dev\sprint_slot.ps1 -Laeuft -Paket $Paket -Id <Kennung aus start_session> -Branch <Zweig aus start_session>"
    } elseif ($Laeuft -or $Fertig) {
        $state = if ($Laeuft) { 'laeuft' } else { 'fertig' }
        $null = Set-SprintSlotState -MainRoot $MainRoot -SessionId $SessionId -Paket $Paket -State $state -Id $Id -Sprint $Sprint -Branch $Branch
        Write-Output "Paket $Paket ist jetzt $state."
    } elseif ($MoveBase) {
        $m = Move-SprintBase -MainRoot $MainRoot -SessionId $SessionId -Paket $Paket -Commit $Commit
        Write-Output "Abzweig von Paket $Paket verschoben: $($m.Old.Substring(0, 12)) -> $($m.New.Substring(0, 12)). Brief und Fingerabdruck sind neu."
        Write-Output "Für die Session, im Arbeitsordner: git merge --ff-only $($m.New) (hat der Zweig schon eigene Commits: git merge $($m.New))"
    } elseif ($Zeigen) {
        $main = Get-SprintMainRoot $MainRoot
        $lead = Get-SprintLeadFor $main $SessionId
        $reg = Read-SprintRegister $main $lead.sprint
        if (-not @($reg.pakete).Count) { Write-Output "Sprint $($lead.sprint): noch kein Paket." }
        foreach ($p in @($reg.pakete)) { Write-Output ("{0,-12} {1,-7} {2}/{3}  {4}" -f $p.paket, $p.state, $p.model, $p.effort, $(if ($p.session) { $p.session } else { '' })) }
    } else {
        $v = Get-SprintProposal -MainRoot $MainRoot -SessionId $SessionId -ProcessFile $ProcessFile
        $busyText = if ($v.Busy.Count) { @($v.Busy.label) -join ', ' } else { 'keine' }
        Write-Output "Freie Plätze: $($v.Free) von $($v.Max) (belegt: $busyText). Dieser Vorschlag startet nichts."
        foreach ($p in $v.Next) { Write-Output "  $($p.paket): Rolle $($p.role), Modell $($p.model), Denkstufe $($p.effort) -> .\scripts\dev\sprint_slot.ps1 -Belegen -Paket $($p.paket)" }
        if (-not $v.Next.Count) { Write-Output '  Kein bereites Paket für einen freien Platz.' }
        if ($v.Waiting) { Write-Output "Weitere bereite Pakete warten auf einen freien Platz: $($v.Waiting)." }
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
