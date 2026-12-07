#Requires -Version 7.6
# sprint_end_order.ps1 -- reine Logik der Sperre "ein Sprint zur Zeit, feste Abfolge" (Owner-Regel: keine zwei Sprints parallel).
# Abfolge: Sprint laeuft -> Release (Tag) -> Sprint-Ende-Checkliste 1-8 (/leitung Abschnitt 4) -> Uebergabe -> frische Leitung beginnt
# den naechsten Sprint mit frischem Stand. Massstab ist die Zeile "Sprint: S<n>" des Stands (leitung-stand.md im Haupt-Checkout).
# Nutzer: scripts/dev/lead_handover_guard.ps1 (start_session der Leitung), scripts/dev/new_brief.ps1 (Kuerzel, -Prozess),
# .claude/hooks/sprint_end_guard.ps1 (Schreibwege auf die Zeile "Sprint:"). Keine Datei-, Prozess- oder Netzzugriffe ausser
# Read-SprintOrderText. Tests: scripts/dev/lead_handover_guard_test.ps1, scripts/dev/new_brief_test.ps1, scripts/dev/sprint_end_guard_test.ps1.
. (Join-Path $PSScriptRoot 'sprint_end.ps1')   # ConvertFrom-SprintEndStand, $script:SprintEndShellVerbs

$script:SprintOrderTag = 'EIN-SPRINT-SPERRE'
$script:SprintOrderFlow = 'Abfolge: Sprint fertig bauen -> Release (Tag) -> Sprint-Ende-Checkliste 1-8 -> Übergabe -> die frische Leitung beginnt den nächsten Sprint mit frischem Stand. Es läuft immer nur ein Sprint.'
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

# Meldung fuer einen Start oder Brief, der einen anderen Sprint nennt. $Check = Befehl der Sprint-Ende-Pruefung.
function Get-SprintOrderForeignMessage([int]$Foreign, [int]$Current, [string]$What, [string]$Check) {
    if ($Foreign -gt $Current) {
        return "$($script:SprintOrderTag): $What gehört zu Sprint S$Foreign, laufend ist Sprint S$Current (Zeile 'Sprint:' im Stand). $($script:SprintOrderFlow) Nächster Schritt: Sprint S$Current abschließen (Prüfung: $Check); die Sessions für S$Foreign startet erst die frische Leitung."
    }
    return "$($script:SprintOrderTag): $What nennt Sprint S$Foreign, der ist vorbei; laufend ist Sprint S$Current. $($script:SprintOrderFlow) Nächster Schritt: offene Arbeit aus S$Foreign gehört in den laufenden Sprint, also Titel, Name und Kürzel mit S$Current bzw. s$Current- benennen."
}

# Entscheidung fuer start_session der Leitung; '' = frei. StandText $null = Stand nicht lesbar. LeadSince = Zeitpunkt, seit dem die
# aufrufende Session als Leitung eingetragen ist (Schreibzeit von .claude/lead_session.txt); liegt er vor "Übergabe:" des Stands, ist
# sie die alte Leitung im Uebergabe-Fenster (frischer Stand geschrieben, Uebergabe noch nicht vollzogen).
function Get-SprintOrderStartBlock($ToolInput, [string]$StandText, $LeadSince, [string]$Check) {
    $current = Get-SprintOrderNumber $StandText
    if ($null -eq $current) {
        return "$($script:SprintOrderTag): Der Stand (.claude/plans/leitung-stand.md) hat keine lesbare Zeile 'Sprint: S<n>'; ohne sie lässt sich nicht prüfen, ob der Start zum laufenden Sprint gehört. Nächster Schritt: die Zeile im Stand ergänzen (Vorlage docs/reference/sessions.md *Stand-Datei*), dann erneut starten."
    }
    $stand = ConvertFrom-SprintEndStand $StandText
    if ($stand.Uebergabe -and $LeadSince -and -not (Test-SprintEndNewLead $stand $LeadSince)) {
        return "$($script:SprintOrderTag): Die Übergabe läuft: Der frische Stand für Sprint S$current ist geschrieben ('Übergabe: $($stand.Uebergabe.ToString('yyyy-MM-dd HH:mm'))'), diese Leitung ist die alte. $($script:SprintOrderFlow) Nächster Schritt: Schritt 8 und 9 der Checkliste (Übergabe-Memory, register_sub_session.ps1 -Handover; Prüfung: $Check); Sessions für S$current startet die frische Leitung, die der Owner mit 'du bist die Leitung' startet."
    }
    $foreign = Get-ForeignSprint @(Get-SprintOrderStartLabels $ToolInput) $current
    if ($null -ne $foreign) { return (Get-SprintOrderForeignMessage $foreign $current 'Dieser Session-Start' $Check) }
    return ''
}

# Ergebnis eines Edit-/Write-Aufrufs auf die Stand-Datei; $null = nicht bestimmbar (Edit, dessen old_string fehlt: das Werkzeug scheitert selbst).
function Get-SprintOrderEditResult([string]$ToolName, $ToolInput, [string]$CurrentText) {
    if ($ToolName -eq 'Write') { return [string]$ToolInput.content }
    if ($ToolName -ne 'Edit') { return $null }
    $old = [string]$ToolInput.old_string; $new = [string]$ToolInput.new_string
    if (-not $CurrentText -or -not $old -or $CurrentText.IndexOf($old, [StringComparison]::Ordinal) -lt 0) { return $null }
    if ($ToolInput.replace_all -eq $true) { return $CurrentText.Replace($old, $new) }
    $i = $CurrentText.IndexOf($old, [StringComparison]::Ordinal)
    return $CurrentText.Substring(0, $i) + $new + $CurrentText.Substring($i + $old.Length)
}

# Ist der Pfad die Stand-Datei der Leitung?
function Test-SprintOrderStandPath([string]$Path) {
    return ([string]$Path).Replace('\', '/') -match '(?i)(^|/)\.claude/plans/leitung-stand\.md$'
}

# Entscheidung fuer einen Schreibweg auf die Stand-Datei; '' = frei. CurrentText $null = Stand existiert nicht (archiviert).
# NewText = Inhalt danach. ArchText = Text der ersten Datei aus "Vorgänger:" des neuen Inhalts ($null = fehlt).
# Regel: Die Zeile "Sprint:" bleibt, solange der Sprint laeuft. Ein neuer Sprint S<n+1> beginnt nur mit frischem Stand, dessen
# "Vorgänger:" auf den archivierten Stand von S<n> zeigt und der "Übergabe:" traegt (Schritt 7 der Checkliste).
function Get-SprintOrderStandBlock([string]$CurrentText, [string]$NewText, [string]$ArchText, [string]$Check) {
    $cur = Get-SprintOrderNumber $CurrentText
    $new = Get-SprintOrderNumber $NewText
    # [string]-Parameter machen aus $null ''; ein leerer Stand zaehlt wie ein fehlender.
    if ($CurrentText -and $null -eq $cur) { return '' }   # schon kaputter Stand: die Reparatur bleibt frei
    if ($null -ne $cur -and $new -eq $cur) { return '' }
    $flow = $script:SprintOrderFlow
    if ($null -ne $cur -and $null -eq $new) {
        return "$($script:SprintOrderTag): Die Zeile 'Sprint: S$cur' bleibt im Stand, solange Sprint S$cur läuft; ohne sie prüft keine Sperre mehr, welcher Sprint läuft. Nächster Schritt: die Zeile stehen lassen."
    }
    if ($null -eq $new) { return '' }   # neue Datei ohne Sprint-Zeile: kein Sprint-Wechsel
    $tail = "Nächster Schritt: Sprint-Ende-Checkliste bis Schritt 7 (Stand und Tagebuch nach .local/leitung-stand-archiv/ verschieben), dann frischer Stand mit 'Sprint: S<n+1>', 'Vorgänger: <Archiv-Stand>, <Archiv-Tagebuch>' und 'Übergabe:'. Prüfung: $Check"
    if ($null -ne $cur) {
        return "$($script:SprintOrderTag): Die Zeile 'Sprint:' im Stand bleibt S$cur, solange Sprint S$cur läuft (gewollt: S$new). $flow $tail"
    }
    $newStand = ConvertFrom-SprintEndStand $NewText
    $arch = Get-SprintOrderNumber $ArchText
    $why = if (-not $newStand.Vorgaenger.Count) { "der frische Stand nennt keinen 'Vorgänger:'" }
    elseif ($null -eq $arch) { "der archivierte Stand aus 'Vorgänger:' fehlt oder hat keine Zeile 'Sprint:'" }
    elseif ($new -ne $arch + 1) { "nach Sprint S$arch kommt S$($arch + 1), nicht S$new" }
    elseif (-not $newStand.Uebergabe) { "dem frischen Stand fehlt die Zeile 'Übergabe:'" }
    else { '' }
    if (-not $why) { return '' }
    return "$($script:SprintOrderTag): Sprint S$new beginnt nur mit frischem Stand nach archiviertem Vorgänger; hier $why. $flow $tail"
}

# Shell-Befehl, der die Stand-Datei schreibt und dabei die Zeile "Sprint:" anfasst: der Inhalt danach ist nicht bestimmbar, darum
# gesperrt, ausser jede genannte Zeile "Sprint: S<n>" ist der laufende Sprint. Lesen und Verschieben ins Archiv (ohne "Sprint:") bleiben frei.
function Get-SprintOrderShellBlock([string]$Command, [string]$CurrentText) {
    if ($Command -notmatch '(?i)leitung-stand\.md') { return '' }
    if ($Command -notmatch '(?i)Sprint\s*:') { return '' }
    $writes = $false
    foreach ($seg in ($Command -split '(?:;|\r?\n|\|\||&&|\|)')) {
        if ($seg -notmatch '(?i)leitung-stand\.md') { continue }
        $tokens = @($seg -split '\s+' | ForEach-Object { $_.TrimStart('&', '.', '(', '$').ToLowerInvariant() } | Where-Object { $_ })
        if (@($tokens | Where-Object { $script:SprintEndShellVerbs -contains $_ }).Count) { $writes = $true }
        if ($seg -match '(?i)\[(System\.)?IO\.File\]::(Write|Append|Move|Copy|Replace)' -or $seg -match '(?i)(?<![-=<])>>?\s*[''"]?[^|;\r\n]*leitung-stand\.md' -or $seg -match '(?i)\bsed\b.*\s-i') { $writes = $true }
    }
    if (-not $writes) { return '' }
    $cur = Get-SprintOrderNumber $CurrentText
    $named = @([regex]::Matches($Command, '(?i)Sprint\s*:\s*S(\d+)\b') | ForEach-Object { [int]$_.Groups[1].Value })
    if ($null -ne $cur -and $named.Count -and -not ($named | Where-Object { $_ -ne $cur })) { return '' }
    return "$($script:SprintOrderTag): Die Zeile 'Sprint:' im Stand nur mit dem Edit- oder Write-Werkzeug ändern (dort prüft die Sperre den Inhalt danach). $($script:SprintOrderFlow)"
}
