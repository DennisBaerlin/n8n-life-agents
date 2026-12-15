#Requires -Version 7.6
# sprint_end.ps1 -- liest den Stand der Leitung (Marker, Phase des Sprint-Endes) und baut die Meldung "Sprint-Ende faellig". Keine Datei-,
# Prozess- oder Netzzugriffe: Die Quellen liest scripts/lib/sprint_end_data.ps1, der Test scripts/dev/sprint_end_data_test.ps1 fuettert
# erfundene Werte. Nutzer: sprint_end_common.ps1, sprint_end_cleanup.ps1 und sprint_end_order.ps1 (Stand), lage.ps1 und release_ready.ps1
# (Meldung). Den Ablauf des Sprint-Endes beschreibt /sprint-lead Abschnitt 7.
#
# Marker im Stand (Vorlage docs/reference/sessions.md *Stand-Datei*): "Sprint: S7", "Sprint-Start: <yyyy-MM-dd HH:mm>", "Sprint-Ende: <..>" (die Leitung beginnt das
# Sprint-Ende), "Sprint läuft weiter: vX.Y.Z -- Owner: <Wortlaut>" (Hotfix-Tag mitten im Sprint), im frischen Stand "Vorgänger: <Stand>,
# <Tagebuch>" und "Übergabe: <..>" (archiviert). Ausnahmen je Zeile im Stand: "bleibt: <Grund>" (Session, Worktree, Zweig), "Owner klärt: <Zweig>".

function Get-SprintEndField([string[]]$Lines, [string]$Key) {
    foreach ($l in $Lines) {
        $m = [regex]::Match($l, '^' + [regex]::Escape($Key) + ':\s*(.+?)\s*$')
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return $null
}

function ConvertTo-SprintEndTime([string]$Text) {
    if (-not $Text) { return $null }
    $m = [regex]::Match($Text, '\d{4}-\d{2}-\d{2} \d{2}:\d{2}')
    if (-not $m.Success) { return $null }
    return [datetime]::ParseExact($m.Value, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)
}

function ConvertFrom-SprintEndStand([string]$Text) {
    $lines = @($Text -split "\r?\n")
    # Ein Hotfix-Tag entschuldigt nur mit Owner-Wortlaut in derselben Zeile.
    $weiter = @(foreach ($l in $lines) { $m = [regex]::Match($l, '^Sprint läuft weiter:\s*(v\d+\.\d+\.\d+).*Owner:\s*\S'); if ($m.Success) { $m.Groups[1].Value } })
    $vorg = Get-SprintEndField $lines 'Vorgänger'
    [pscustomobject]@{
        Sprint     = Get-SprintEndField $lines 'Sprint'
        Start      = ConvertTo-SprintEndTime (Get-SprintEndField $lines 'Sprint-Start')
        Ende       = ConvertTo-SprintEndTime (Get-SprintEndField $lines 'Sprint-Ende')
        Uebergabe  = ConvertTo-SprintEndTime (Get-SprintEndField $lines 'Übergabe')
        Weiter     = $weiter
        Vorgaenger = @(if ($vorg) { $vorg -split '\s*,\s*' | Where-Object { $_ } })
        Text       = $Text
    }
}

# LeadSince = seit wann die eingetragene Leitung angemeldet ist (Schreibzeit von .claude/lead_session.txt, register_sub_session.ps1
# behaelt sie bei Nachtraegen). Ab der Zeile "Übergabe:" ist es die neue Leitung: Die Uebergabe ist vorbei, die Zeile bleibt stehen.
function Test-SprintEndNewLead($Stand, $LeadSince) { [bool]($Stand.Uebergabe -and $LeadSince -and $LeadSince -ge $Stand.Uebergabe) }

# Eine Zeile des Stands, die Mark (Regex) und Needle (woertlich, ohne Gross-/Kleinschreibung) zugleich enthaelt.
function Test-SprintEndMark([string]$StandText, [string]$Needle, [string]$Mark) {
    if (-not $Needle) { return $false }
    foreach ($l in ($StandText -split "\r?\n")) {
        if ($l -match $Mark -and $l.IndexOf($Needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    }
    return $false
}

# Das Archiv zaehlt nur, wenn es aelter als der neue Stand ist (gegen die Datei-Zeit) und der archivierte Stand eine Sprint-Ende-Quelle trug.
function Test-SprintEndArchiveFresh($Stand, $Archived, $ArchiveTime, [object[]]$Tags) {
    if (-not $Archived -or -not $Archived.Start) { return [pscustomobject]@{ Ok = $false; Reason = 'der archivierte Stand hat keinen Sprint-Start' } }
    if (-not $ArchiveTime) { return [pscustomobject]@{ Ok = $false; Reason = 'die Archiv-Dateien aus "Vorgänger:" fehlen' } }
    if ($ArchiveTime -ge $Stand.Start) { return [pscustomobject]@{ Ok = $false; Reason = 'das Archiv ist nicht älter als der neue Sprint-Start' } }
    $tag = @($Tags | Where-Object { $_.Time -gt $Archived.Start -and $_.Time -le $ArchiveTime -and $Archived.Weiter -notcontains $_.Name })
    if (-not $Archived.Ende -and -not $tag.Count) { return [pscustomobject]@{ Ok = $false; Reason = 'der archivierte Stand hatte keine Sprint-Ende-Quelle' } }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

# Phase: kein | faellig | laeuft | uebergabe | unbekannt. Tags = stabile Release-Tags @{Name; Time}.
function Get-SprintEndPhase($Stand, [object[]]$Tags, $Archived, $ArchiveTime) {
    if (-not $Stand -or -not $Stand.Start) { return [pscustomobject]@{ Phase = 'unbekannt'; Reason = 'Stand ohne Sprint-Start' } }
    $due = @($Tags | Where-Object { $_.Time -gt $Stand.Start -and $Stand.Weiter -notcontains $_.Name })
    if ($Stand.Ende) { return [pscustomobject]@{ Phase = 'laeuft'; Reason = "Sprint-Ende seit $($Stand.Ende.ToString('yyyy-MM-dd HH:mm'))" } }
    if ($due.Count) { return [pscustomobject]@{ Phase = 'faellig'; Reason = "Tag $((($due | ForEach-Object { $_.Name }) -join ', ')) ist neuer als der Sprint-Start; Zeile 'Sprint-Ende: <Get-Date>' in den Stand" } }
    if ($Stand.Uebergabe) {
        $f = Test-SprintEndArchiveFresh $Stand $Archived $ArchiveTime $Tags
        if ($f.Ok) { return [pscustomobject]@{ Phase = 'uebergabe'; Reason = 'frischer Stand nach dem Archiv' } }
        return [pscustomobject]@{ Phase = 'kein'; Reason = "Sprint-Ende nicht erklärt ($($f.Reason))" }
    }
    return [pscustomobject]@{ Phase = 'kein'; Reason = 'Sprint-Ende nicht erklärt (kein neuer stabiler Tag, keine Zeile Sprint-Ende:)' }
}

# Kurzmeldung fuer Lage und Prompt-Einblendung; leer, wenn kein Sprint-Ende ansteht.
function Get-SprintEndNotice($Stand, [object[]]$Tags, $Archived, $ArchiveTime, $LeadSince) {
    $p = Get-SprintEndPhase $Stand $Tags $Archived $ArchiveTime
    $way = 'Ablauf: /sprint-lead Abschnitt 7'
    switch ($p.Phase) {
        'faellig' { "Sprint-Ende fällig: $($p.Reason). $way" }
        'laeuft' { "Sprint-Ende läuft ($($p.Reason)). $way" }
        'uebergabe' { if (Test-SprintEndNewLead $Stand $LeadSince) { '' } else { "Übergabe läuft. $way" } }
        default { '' }
    }
}
