#Requires -Version 7.6
# new_brief.ps1 -- erzeugt den Standard-Teil eines Briefs an eine Unter-Session: Ausgangs-Commit (lokales main des
# Haupt-Checkouts), Session-ID der Leitung (.claude/lead_session.txt), eigene Container-Namen mit freien Ports und den
# Verweis auf den Skill /unter-session, der die festen Regeln traegt. Die Leitung ergaenzt Owner-Entscheide und Aufgabe.
# Freie Ports: DB ueber Find-FreeDbPort (scripts/lib/substrate_reservations.ps1, zaehlt fremde Reservierungen und
# `docker ps`), n8n ab 5681 gegen `docker ps` und Eintraege n8nport-<port> derselben Liste (zwei Briefe vor dem ersten Start
# bekaemen sonst denselben Port). Ohne -Reserve nur lesend; -Reserve traegt beide Ports ein, bevor der Brief entsteht.
# Vorher `git fetch` und `git log origin/main..main` (fremde ungepushte Commits klaert die Leitung, docs/reference/sessions.md
# *Brief an eine Unter-Session*).
# Ein Brief, den die Uebergabe-Sperre (scripts/dev/lead_handover_guard.ps1) als "neue Leitung starten" liest, faellt schon hier
# durch (gleiche Erkennung, scripts/lib/lead_start_text.ps1), vor jeder Reservierung: sonst erst beim Start, wenn der Owner wartet.
# -Art (Pflicht): "liest" oder "aendert". Bei aendert steht der Rahmen /feature fest im Brief (Text: $rahmen unten), bei liest
# "kein Commit".
# Ein Sprint zur Zeit: Nennt das Kuerzel (s11-k5) einen anderen Sprint als die Zeile "Sprint:" des Stands, faellt der Brief durch,
# vor jeder Reservierung (dieselbe Erkennung wie der Start-Waechter, scripts/lib/sprint_end_order.ps1). Ist dann kein Stand lesbar:
# ebenfalls Abbruch (fail-closed).
#
# Usage:  .\scripts\dev\new_brief.ps1 -Kuerzel ab -Art aendert -OwnerWortlaut '<Auftrag des Owners woertlich>' [-Aufgabe "<Text>"] [-Out <datei>] [-Reserve]
#         .\scripts\dev\new_brief.ps1 -Kuerzel cd -Art liest -OwnerWortlaut '<Wortlaut>' -Aufgabe "<Text>"
#         -LeadFile, -ReservationsFile, -InUsePorts, -Head, -StandFile nur fuer den Test (scripts/dev/new_brief_test.ps1).
# Exit-Code 0 = Brief erzeugt; 1 = Fehlbedienung (Kuerzel, -Art oder Owner-Wortlaut fehlt, Brief startet eine Leitung, anderer Sprint) oder kein freier Port.
param(
    [Parameter(Mandatory)][string]$Kuerzel,
    [string]$Aufgabe = '<Aufgabe, Dateigruppe, woran "fertig" erkennbar ist; Aufgaben-Skill (/test-task, /docs-task, /mini-app-task, /ui-task) als Ergaenzung>',
    [string]$OwnerWortlaut,
    # Kein Mandatory/ValidateSet: ein fehlender Pflicht-Parameter fragt interaktiv nach und haengt im Hintergrund; hier Meldung + Exit 1.
    [string]$Art,
    [string]$Out, [switch]$Reserve,
    [string]$LeadFile, [string]$ReservationsFile, [string]$InUsePorts, [string]$Head, [string]$StandFile
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\substrate_reservations.ps1')
. (Join-Path $PSScriptRoot '..\lib\lead_start_text.ps1')
. (Join-Path $PSScriptRoot '..\lib\sprint_end_order.ps1')

# Container-Namen landen in docker- und Reservierungs-Zeilen (Trenner `|`); nur Kleinbuchstaben, Ziffern, Bindestrich.
if ($Kuerzel -notmatch '^[a-z0-9][a-z0-9-]{1,15}$') { Write-Error "Kuerzel '$Kuerzel' ungueltig: 2-16 Zeichen a-z, 0-9, Bindestrich." ; exit 1 }
# Owner-Charta: einen Owner-Auftrag nie im Brief verkleinern. Darum geht sein Wortlaut unveraendert mit, vor jeder Reservierung geprueft.
if (-not $OwnerWortlaut -or -not $OwnerWortlaut.Trim()) { Write-Error 'Owner-Wortlaut fehlt (-OwnerWortlaut): der Auftrag des Owners geht woertlich in den Brief. Kein Brief erzeugt.'; exit 1 }
if ($Art -notin @('liest', 'aendert')) { Write-Error "-Art fehlt oder ist ungueltig ('$Art'): 'liest' (liest nur, kein Commit) oder 'aendert' (Zyklus /feature). Kein Brief erzeugt."; exit 1 }
$hit = Get-LeadStartMatch $Aufgabe
if ($hit) { Write-Error "Auftrag liest sich wie ein Leitungs-Start ('$hit'): die Uebergabe-Sperre lehnt den Start ab. Den Skill-Verweis durch den Inhalt ersetzen. Kein Brief erzeugt."; exit 1 }
# Der Owner-Wortlaut geht unveraendert mit (Charta 7): Trifft er, kann nur der Owner ihn anders fassen.
$hit = Get-LeadStartMatch $OwnerWortlaut
if ($hit) { Write-Error "Owner-Wortlaut liest sich wie ein Leitungs-Start ('$hit'): die Uebergabe-Sperre lehnt den Start ab, und der Wortlaut bleibt unveraendert. Den Owner ueber die Karte fragen, wie die Session starten soll. Kein Brief erzeugt."; exit 1 }

$main = Split-Path -Parent ((git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir).Trim())
$sprintLabels = @($Kuerzel)
if (@(Get-SprintOrderMentions $Kuerzel).Count) {
    if (-not $StandFile) { $StandFile = Join-Path $main '.claude\plans\leitung-stand.md' }
    $current = Get-SprintOrderNumber (Read-SprintOrderText $StandFile)
    if ($null -eq $current) { Write-Error "$($script:SprintOrderTag): Kein Stand mit Zeile 'Sprint: S<n>' ($StandFile); ohne ihn laesst sich nicht pruefen, ob der Brief zum laufenden Sprint gehoert. Kein Brief erzeugt."; exit 1 }
    $foreign = Get-ForeignSprint $sprintLabels $current
    $check = "& '" + (Join-Path $main 'scripts\dev\sprint_end_check.ps1') + "'"
    if ($null -ne $foreign) { Write-Error ((Get-SprintOrderForeignMessage $foreign $current 'Dieser Brief' $check) + ' Kein Brief erzeugt.'); exit 1 }
}
if (-not $LeadFile) { $LeadFile = Join-Path $main '.claude\lead_session.txt' }
if (-not $ReservationsFile) { $ReservationsFile = Get-SlotReservationFile }
# Komma-Liste als Text: ein int[]-Parameter kommt bei -File-Aufrufen nicht als Liste an.
$inUse = if ($PSBoundParameters.ContainsKey('InUsePorts')) { @($InUsePorts -split ',' | Where-Object { $_.Trim() } | ForEach-Object { [int]$_ }) } else { @(Get-DockerHostPorts) }
if (-not $Head) { $Head = (git -C $main rev-parse --short=12 main).Trim() }

$leadId = $null
if (Test-Path -LiteralPath $LeadFile) { $leadId = @([IO.File]::ReadAllLines($LeadFile, $Utf8) | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0] }
if (-not $leadId) { $leadId = '<Session-ID der Leitung: get_session self>' }

$db = "$Kuerzel-dbtest"; $n8n = "$Kuerzel-n8ntest"
$res = @(Read-SlotReservations -File $ReservationsFile)
$dbPort = Find-FreeDbPort -Reservations $res -InUse $inUse -Own $db
if (-not $dbPort) { Write-Error 'Kein freier DB-Port in 55432..55471.'; exit 1 }
$takenN8n = @($res | Where-Object { $_.Container -like 'n8nport-*' -and $_.By -ne $n8n } | ForEach-Object { [int]($_.Container -replace '^n8nport-', '') })
$n8nPort = @(5681..5720 | Where-Object { $inUse -notcontains $_ -and $takenN8n -notcontains $_ })[0]
if (-not $n8nPort) { Write-Error 'Kein freier n8n-Port in 5681..5720.'; exit 1 }
if ($Reserve) {
    $got = Add-DbPortReservation -File $ReservationsFile -By $db -Port $dbPort -InUse $inUse
    if (-not $got) { Write-Error "DB-Port $dbPort inzwischen belegt; Skript erneut starten."; exit 1 }
    # Erst unter der Sperre steht fest, welcher n8n-Port frei ist; die Wahl oben ist nur die Anzeige ohne -Reserve.
    $n8nPort = Add-N8nPortReservation -File $ReservationsFile -By $n8n -InUse $inUse
    if (-not $n8nPort) { [void](Remove-SlotReservation -File $ReservationsFile -Container (Get-DbPortEntryName $dbPort)); Write-Error 'Kein freier n8n-Port in 5681..5720.'; exit 1 }
}

# Fester Rahmen je Art: der Zyklus aus /feature fuer jede aendernde Unter-Session, sonst nur lesen.
$rahmen = if ($Art -eq 'aendert') {
    @"
- **Rahmen: ``/feature``** (fest, nicht weglassen): Plan-Datei mit Zeilen ``Plan-Reviewer:`` und ``Denkstufe:``, Pruefung Plan (``/pruefung-plan``) wo ``/feature`` §2 sie verlangt, Plan-Datei an die Leitung statt Plan-Karte, nach dem Owner-Ja Test zuerst, Bau, Pruefung Code (``/pruefung-code``: ``/code-review`` und ``code-check``) auf den Diff, Bericht mit Review-Beleg und Zeile ``aendert Regeln: ja/nein``. Aufgaben-Skills (``/test-task``, ``/docs-task``, ``/mini-app-task``, ``/ui-task``) ergaenzen den Rahmen.
"@
} else {
    @"
- **Rahmen: liest nur** -- keine Datei im Repo aendern, kein Commit; Ergebnis als Bericht an die Leitung oder Notiz im Notizordner.
"@
}

$brief = @"
# Brief: $Kuerzel

Lade zuerst den Skill ``/unter-session``: Er traegt die festen Regeln fuer jede Unter-Session (Stand-Datei, Fragen ueber die Leitung, Privacy-Stempel, Bericht, kein Push).

- **Ausgangs-Commit:** ``$Head`` (main). Zuerst ``git log -1``; steht der Worktree woanders: ``git merge --ff-only $Head`` oder die Abweichung melden.
$($rahmen.TrimEnd())
- **Leitung:** ``$leadId`` -- Nachrichten per ``SendMessage`` an diese ID.
- **Eigene Container:** ``DBTEST_CONTAINER=$db``, ``DBTEST_PG_PORT=$dbPort``, ``N8NTEST_CONTAINER=$n8n``, `N8NTEST_PORT=$n8nPort`; in jedem Aufruf setzen, auch bei `git push`.
- **Pruefen:** vor fertig lokal `db_test.ps1 -Filter` fuer die eigenen Dateien und `scripts/pre_push_check.ps1 -Branch` (ohne Docker-Teile); volle Laeufe (db_test ohne Filter, Test-Verbund, Suiten, Schema-Upgrade) nur ueber die Leitung auf GitHub (Push + Handstart). Lokal brechen sie ab (`scripts/lib/local_runs.ps1`).
- **Owner-Entscheide (Wortlaut der Karte):** <Frage -> gewaehlte Antwort, oder "keine">
- **Leitungs-Vorschlag:** <getrennt vom Owner-Wort; begruendet uebernehmen oder weglassen, oder "keiner">
- **Nutzer-Texte:** Jeder Text, den Nutzer lesen (Bot-Nachrichten, Karten, Knoepfe, Erinnerungen, Textkatalog), laeuft ueber ``/ui-task``: erster Satz = was passiert und was es fuer den Nutzer heisst (``docs/reference/ui.md`` Regel 22), Pruefung Sicht (``/pruefung-sicht``), Laien-Pruefstempel vor dem Push.

## Owner-Wortlaut (unveraendert, Massstab fuer "fertig")

$OwnerWortlaut

## Aufgabe

$Aufgabe
"@

if ($Out) { [IO.File]::WriteAllText($Out, $brief + "`n", $Utf8); Write-Output "Brief geschrieben: $Out" } else { Write-Output $brief }

if ($Reserve) {
    Write-Output "Leitung: DB-Port $dbPort fuer $db und n8n-Port $n8nPort fuer $n8n reserviert."
} else {
    Write-Output ''
    Write-Output "Leitung vor dem Start: .\scripts\reserve_substrate_slot.ps1 -DbPort $dbPort -By $db  (oder dieses Skript mit -Reserve)"
}
exit 0
