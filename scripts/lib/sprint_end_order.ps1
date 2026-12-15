#Requires -Version 7.6
# sprint_end_order.ps1 -- reine Logik der Sperre "ein Sprint zur Zeit, feste Abfolge" (Owner-Regel: keine zwei Sprints parallel).
# Abfolge: Sprint laeuft -> Release (Tag) -> Sprint-Ende (/sprint-lead Abschnitt 7) -> Uebergabe -> frische Leitung beginnt
# den naechsten Sprint mit frischem Stand. Massstab ist die Zeile "Sprint: S<n>" des Stands (leitung-stand.md im Haupt-Checkout).
# Nutzer: scripts/dev/lead_handover_guard.ps1 (start_session der Leitung), scripts/dev/new_brief.ps1 (Kuerzel). Keine Datei-, Prozess-
# oder Netzzugriffe ausser Read-SprintOrderText. Tests: scripts/dev/lead_handover_guard_test.ps1, scripts/dev/new_brief_test.ps1.
. (Join-Path $PSScriptRoot 'sprint_end.ps1')   # ConvertFrom-SprintEndStand, Test-SprintEndNewLead

$script:SprintOrderTag = 'EIN-SPRINT-SPERRE'
$script:SprintOrderFlow = 'Abfolge: Sprint fertig bauen -> Release (Tag) -> Sprint-Ende (/sprint-lead Abschnitt 7) -> Übergabe -> die frische Leitung beginnt den nächsten Sprint mit frischem Stand. Es läuft immer nur ein Sprint.'
# Sprint-Kennung in Titel, Name oder Kuerzel: s11-k5, S11, [S11]; nicht mitten in einem Wort (ps9, fs7) und nicht in einer laengeren Zahl.
$script:SprintMentionRx = '(?i)(?<![a-z0-9])s(\d{1,3})(?![0-9])'

function Read-SprintOrderText([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false))
}

# Nummer aus der Zeile "Sprint: S<n>" eines Stand-Texts; $null ohne lesbare Zeile.
function Get-SprintOrderNumber([string]$StandText) {
    if (-not $StandText) { return $null }
    $s = (ConvertFrom-SprintEndStand $StandText).Sprint
    $m = [regex]::Match([string]$s, '^(?i)S(\d+)\b')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return $null
}

# Alle Sprint-Nummern, die ein Kennungs-Text (Titel, Name, Kuerzel) nennt.
function Get-SprintOrderMentions([string]$Text) {
    @([regex]::Matches([string]$Text, $script:SprintMentionRx) | ForEach-Object { [int]$_.Groups[1].Value })
}

# Die Kennungs-Texte eines start_session-Aufrufs: title, name, im Auftrag (prompt, background) nur die Kopfzeile "# Brief: <Kuerzel>"
# von new_brief.ps1 und eine Zeile "Sprint: S<n>". Fliesstext darf andere Sprints erwaehnen ("die S11-Sessions sind angehalten").
function Get-SprintOrderStartLabels($ToolInput) {
    $labels = @()
    foreach ($k in 'title', 'name') { if ($ToolInput -and $ToolInput.PSObject.Properties[$k]) { $labels += [string]$ToolInput.$k } }
    foreach ($k in 'prompt', 'background') {
        if (-not ($ToolInput -and $ToolInput.PSObject.Properties[$k])) { continue }
        $t = [string]$ToolInput.$k
        foreach ($m in [regex]::Matches($t, '(?m)^\s*#+\s*Brief:\s*(\S+)')) { $labels += $m.Groups[1].Value }
        foreach ($m in [regex]::Matches($t, '(?m)^\s*Sprint:\s*(S\d+)\b')) { $labels += $m.Groups[1].Value }
    }
    $labels
}

# Erste genannte Sprint-Nummer, die nicht der laufende Sprint ist; $null = alle passen (oder keine genannt). Eine Funktion fuer
# den Start-Waechter und new_brief.ps1.
function Get-ForeignSprint([string[]]$Labels, [int]$Current) {
    foreach ($l in $Labels) { foreach ($n in (Get-SprintOrderMentions $l)) { if ($n -ne $Current) { return $n } } }
    return $null
}

# Meldung fuer einen Start oder Brief, der einen anderen Sprint nennt.
function Get-SprintOrderForeignMessage([int]$Foreign, [int]$Current, [string]$What) {
    if ($Foreign -gt $Current) {
        return "$($script:SprintOrderTag): $What gehört zu Sprint S$Foreign, laufend ist Sprint S$Current (Zeile 'Sprint:' im Stand). $($script:SprintOrderFlow) Nächster Schritt: Sprint S$Current abschließen; die Sessions für S$Foreign startet erst die frische Leitung."
    }
    return "$($script:SprintOrderTag): $What nennt Sprint S$Foreign, der ist vorbei; laufend ist Sprint S$Current. $($script:SprintOrderFlow) Nächster Schritt: offene Arbeit aus S$Foreign gehört in den laufenden Sprint, also Titel, Name und Kürzel mit S$Current bzw. s$Current- benennen."
}

# Entscheidung fuer start_session der Leitung; '' = frei. StandText $null = Stand nicht lesbar. LeadSince = Zeitpunkt, seit dem die
# aufrufende Session als Leitung eingetragen ist (Schreibzeit von .claude/lead_session.txt); liegt er vor "Übergabe:" des Stands, ist
# sie die alte Leitung im Uebergabe-Fenster (frischer Stand geschrieben, Uebergabe noch nicht vollzogen).
function Get-SprintOrderStartBlock($ToolInput, [string]$StandText, $LeadSince) {
    $current = Get-SprintOrderNumber $StandText
    if ($null -eq $current) {
        return "$($script:SprintOrderTag): Der Stand (.claude/plans/leitung-stand.md) hat keine lesbare Zeile 'Sprint: S<n>'; ohne sie lässt sich nicht prüfen, ob der Start zum laufenden Sprint gehört. Nächster Schritt: die Zeile im Stand ergänzen (Vorlage docs/reference/sessions.md *Stand-Datei*), dann erneut starten."
    }
    $stand = ConvertFrom-SprintEndStand $StandText
    if ($stand.Uebergabe -and $LeadSince -and -not (Test-SprintEndNewLead $stand $LeadSince)) {
        return "$($script:SprintOrderTag): Die Übergabe läuft: Der frische Stand für Sprint S$current ist geschrieben ('Übergabe: $($stand.Uebergabe.ToString('yyyy-MM-dd HH:mm'))'), diese Leitung ist die alte. $($script:SprintOrderFlow) Nächster Schritt: die Übergabe nach /sprint-lead Abschnitt 7 abschließen; Sessions für S$current startet die frische Leitung, die der Owner mit 'du bist die Leitung' startet."
    }
    $foreign = Get-ForeignSprint @(Get-SprintOrderStartLabels $ToolInput) $current
    if ($null -ne $foreign) { return (Get-SprintOrderForeignMessage $foreign $current 'Dieser Session-Start') }
    return ''
}
