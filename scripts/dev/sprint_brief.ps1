#Requires -Version 7.6
# sprint_brief.ps1 -- schreibt den Brief eines Arbeitspakets: Owner-Wortlaut unveraendert, Aufgabe, Weg aus der Ablauf-Datei, Zusatz
# fuer die Aufgabenart, Dateien mit Satz zum Besitz, Satz zur geschuetzten Zone, Modell und Denkstufe der Rolle, Nachschau-Punkt
# (review_point der Ablauf-Datei; fehlt er oder ist er keine positive Zahl, kein Brief). Das Paket steht danach
# als "bereit" im Register; Abzweig und Container fuellt erst scripts/dev/sprint_slot.ps1 -Belegen ein.
# Wortlaut, Aufgabe und Weg stehen nur im Maschinenteil (ab version 2); der Text verweist darauf. Ein Brief mit version 1 traegt sie
# noch im Text, bleibt lesbar und behaelt seine Form (Neuschreiben, Belegen, -Extend). version 3 traegt dazu cause (-Cause).
# Nur die angemeldete Sprint-Leitung (scripts/dev/sprint_lead.ps1). Aufbau, Ort und Maschinenteil: scripts/lib/sprint_start.ps1.
# Einen eigenen Brief im Zustand bereit schreibt ein erneuter Aufruf neu; einen belegten oder einen, den das Register nicht kennt, nie.
# -Extend -Paket p -Dateien '<a>,<b>': ergaenzt die Dateien eines offenen Pakets (belegt, laeuft oder fertig mit vorbereiteter, noch
#   nicht eingespielter Anfrage), schreibt Brief und Fingerabdruck neu und die Tagebuch-Zeile Extension. Lehnt ab: Paket nicht offen,
#   Brief von Hand geaendert, eine Datei eines anderen offenen oder bereiten Pakets (Mechanik: Expand-SprintBrief in scripts/lib/sprint_start.ps1).
#   -Paket          1-12 Zeichen a-z, 0-9, Bindestrich; Brief: <Haupt-Checkout>/.claude/plans/<sprint>/brief-<paket>.md  comment-lint: ok Ablage-Pfad
#   -Rolle          eine Rolle work_* aus config/process.json; Modell und Denkstufe kommen nur von dort.
#   -WortlautDatei  der Owner-Wortlaut als Datei, Byte fuer Byte uebernommen; nur CRLF wird LF, Leerzeilen am Ende fallen weg.
#   -AufgabeDatei   Aufgabe mit "Fertig, wenn", als Datei.
#   -Dateien        Komma-Liste repo-relativer Muster; eine Datei der geschuetzten Zone gilt nur einzeln genannt (ohne *).
#                   -Dateien und -Zusatz nehmen 'a,b' wie a,b; nach der ersten Ausgabezeile ist schon alles geschrieben.
#   -Zusatz         Komma-Liste aus den Skills der Gruppe build ohne build-feature (config/process.json), oder weglassen.
#   -Cause          Pflicht: bug (das Paket behebt einen Fehler; es kommt nur mit der Zeile Nachstellung weiter) oder task (Auftrag).
#                   Die Leitung entscheidet bei jedem Brief; der Brief traegt das Feld cause (Form 3), Bericht und Anfrage zeigen es.
# Usage: .\scripts\dev\sprint_brief.ps1 -Paket d1 -Rolle work_design -WortlautDatei <datei> -AufgabeDatei <datei> -Dateien 'scripts/dev/x.ps1,scripts/lib/x.ps1' -Cause task [-Zusatz build-ui]
#        .\scripts\dev\sprint_brief.ps1 -Extend -Paket d1 -Dateien 'scripts/dev/y.ps1'
#        -MainRoot, -SessionId, -ProcessFile nur fuer den Test (scripts/dev/sprint_start_test.ps1).
# Exit-Code 0 = Brief geschrieben; 1 = kein Brief (Grund auf stderr). 2 = fremde -SessionId ausserhalb des Tests, oder (-Extend) Brief
# erweitert, aber Tagebuch-Zeile nicht geschrieben.
param([switch]$Extend, [string]$Paket, [string]$Rolle, [string]$WortlautDatei, [string]$AufgabeDatei, [string[]]$Dateien, [string[]]$Zusatz,
    [string]$Cause, [string]$MainRoot, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID, [string]$ProcessFile)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')   # bringt scripts/lib/sprint_start.ps1 mit; Tagebuch fuer -Extend
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
$why = if ("$SessionId" -cne "$env:CLAUDE_CODE_HOST_SESSION_ID") { Get-TestOnlySwitchReason -Switch SessionId -MainRoot $MainRoot -ScriptRoot $PSScriptRoot -Instead 'Die eigene Kennung kommt aus der Umgebung (CLAUDE_CODE_HOST_SESSION_ID).' }
if ($why) { [Console]::Error.WriteLine($why); exit 2 }

try {
    if ($Extend) {
        $main = Get-SprintMainRoot $MainRoot
        $lead = Get-SprintLeadFor $main $SessionId
        # Pakete mit vorbereiteter Anfrage: Bezug der Einspielen-Zeile ist "<sprint>-<paket> <kopf12>" (scripts/dev/sprint_merge.ps1).
        $rx = '^' + [regex]::Escape("$($lead.sprint)-") + '(?<p>[a-z0-9][a-z0-9-]{0,11}) [0-9a-f]{12}\z'
        # Nach dem Sprint-Ende-Neubeginn des Tagebuchs steht die Zeile im Archiv des Sprints.
        $rows = @(Get-SprintCloseDiary $main 3>$null) + @(foreach ($f in @(Get-JournalArchived $main $lead.sprint)) { Get-SprintCloseDiary $main $f 3>$null })
        $prepared = @($rows | Where-Object { $_.Art -ceq 'Einspielen' -and $_.Bezug -cmatch $rx } | ForEach-Object { [regex]::Match($_.Bezug, $rx).Groups['p'].Value } | Select-Object -Unique)
        $x = Expand-SprintBrief -MainRoot $MainRoot -SessionId $SessionId -Paket $Paket -Files @($Dateien) -Prepared $prepared -ProcessFile $ProcessFile
        # Select-Object -First beendet das Skript an der ersten Ausgabezeile still: erst die Zeile schreiben, dann ausgeben.
        $row = $false; $lost = ''
        try {
            $line = Add-JournalLine $main 'Extension' "$($x.Sprint)-$Paket" "$($x.Lead): $($x.New -join ', ')"
            $row = $true
        } catch { $lost = " ($($_.Exception.Message))" }
        finally {
            if (-not $row) { [Console]::Error.WriteLine("Tagebuch-Zeile fehlt$lost; der Brief ist erweitert. Die Lücke von Hand vermerken: .\scripts\dev\journal_add.ps1 -Art Gehakt -Text 'Extension $($x.Sprint)-$Paket ohne Zeile: $($x.New -join ', ')'") }
        }
        $code = if ($row) { 0 } else { 2 }
        $global:LASTEXITCODE = $code
        Write-Output "Brief erweitert: $($x.Path) (neu: $($x.New -join ', '))."
        if ($row) { Write-Output "Tagebuch: $line" }
        exit $code
    }
    if (-not $Cause) { throw '-Cause fehlt: bug (das Paket behebt einen Fehler) oder task (Auftrag). Die Leitung entscheidet das bei jedem Brief; kein Brief geschrieben.' }
    $a = @{ MainRoot = $MainRoot; SessionId = $SessionId; Paket = $Paket; Role = $Rolle; WortlautFile = $WortlautDatei
        AufgabeFile = $AufgabeDatei; Files = @($Dateien); Addons = @($Zusatz); ProcessFile = $ProcessFile; Cause = $Cause }
    $path = New-SprintBrief @a
    Write-Output "Brief geschrieben: $path (Paket $Paket bereit). Start: .\scripts\dev\sprint_slot.ps1 -Belegen -Paket $Paket"
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
