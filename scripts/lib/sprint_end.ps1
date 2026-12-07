#Requires -Version 7.6
# sprint_end.ps1 -- reine Entscheidungslogik der Sprint-Ende-Pruefung (/leitung §4, docs/reference/sessions.md *Sprint-Ende*): Phase des
# Stands, die Schritte 1 bis 8 und was eine Uebergabe-Handlung davon verlangt. Keine Datei-, Prozess- oder Netzzugriffe: Die Quellen
# liest scripts/lib/sprint_end_data.ps1, der Test scripts/dev/sprint_end_check_test.ps1 fuettert erfundene Werte.
# Nutzer: scripts/dev/sprint_end_check.ps1 (Bericht), .claude/hooks/sprint_end_guard.ps1 (Sperre), scripts/dev/sprint_end_stop.ps1
# (Stop-Hook), scripts/dev/lage.ps1 und scripts/dev/release_ready.ps1 (Meldung "Sprint-Ende faellig").
#
# Marker im Stand (Vorlage /leitung §5): "Sprint: S7", "Sprint-Start: <yyyy-MM-dd HH:mm>", "Sprint-Ende: <..>" (die Leitung beginnt die
# Checkliste), "Sprint läuft weiter: vX.Y.Z -- Owner: <Wortlaut>" (Hotfix-Tag mitten im Sprint), im frischen Stand "Vorgänger: <Stand>,
# <Tagebuch>" und "Übergabe: <..>" (Schritt 7 getan), "Leitung <Sprint>: <local_ID>" (nach der Uebergabe liest Schritt 6 sie aus dem
# archivierten Stand). Ausnahmen je Zeile im Stand: "bleibt: <Grund>" (Session, Worktree, Zweig), "Owner klärt: <Zweig>".

$script:SprintEndTitles = @('', 'Live-Update und Nachschau', 'Sessions', 'Worktrees', 'Zweige', 'Container und Docker', 'Prozess-Session', 'Archiv', 'Übergabe-Memory')
$script:SprintEndBell = [char]::ConvertFromUtf32(0x1F514)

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

function New-SprintEndResult([int]$Step, [string[]]$Open) {
    $o = @($Open | Where-Object { $_ })
    [pscustomobject]@{ Step = $Step; Title = $script:SprintEndTitles[$Step]; Ok = ($o.Count -eq 0); Open = $o }
}

function Test-SprintEndNachschau([string]$StandText, [string]$JournalText, [object[]]$Tags, $Start, [datetime]$Now) {
    $open = @()
    $done = { param($tag) $JournalText -match ('(?m)^- .*Erledigt:.*Nachschau.*' + [regex]::Escape($tag)) }
    foreach ($l in ($StandText -split "\r?\n")) {
        $m = [regex]::Match($l, '^Nachschau f(?:ä|ae)llig:\s*(?<t>\d{4}-\d{2}-\d{2} \d{2}:\d{2}).*?(?<tag>v\d+\.\d+\.\d+)')
        if (-not $m.Success) { continue }
        $due = ConvertTo-SprintEndTime $m.Groups['t'].Value
        if ($due -lt $Now -and -not (& $done $m.Groups['tag'].Value)) {
            $open += "$($m.Groups['tag'].Value): Nachschau seit $($due.ToString('yyyy-MM-dd HH:mm')) fällig, im Tagebuch fehlt 'Erledigt: Nachschau $($m.Groups['tag'].Value)'"
        }
    }
    if ($Start) {
        foreach ($t in @($Tags | Where-Object { $_.Time -gt $Start })) {
            $listed = $StandText -match ('(?m)^Nachschau f(?:ä|ae)llig:.*' + [regex]::Escape($t.Name))
            if (-not $listed -and -not (& $done $t.Name)) { $open += "$($t.Name): weder Zeile 'Nachschau fällig:' im Stand noch 'Erledigt: Nachschau' im Tagebuch" }
        }
    }
    New-SprintEndResult 1 $open
}

# Live-Update (Release-Ablauf: die Leitung startet es selbst mit scripts/live_update.ps1): Live muss der neueste stabile Tag laufen.
# $LiveVersion = Ausgabe von `lifeagents version` oder $null (nicht lesbar; entschuldigt nur der Owner-Vermerk sprintende live).
function Test-SprintEndLive($LiveVersion, [object[]]$Tags, [string[]]$Excused) {
    $newest = @($Tags | Where-Object { $_ -and $_.Name -cmatch '^v\d+\.\d+\.\d+$' } | Sort-Object -Property Time -Descending) | Select-Object -First 1
    if (-not $newest) { return @() }
    $live = "$LiveVersion".Trim()
    if (-not $live) {
        if ($Excused -contains 'live') { return @() }
        return @("Live-Version nicht lesbar (nicht prüfbar); neuester Tag $($newest.Name)")
    }
    if ($live -ceq $newest.Name) { return @() }
    $shown = if ($live -cmatch '^v\d+\.\d+\.\d+(?:-rc\.\d+)?$') { $live } else { 'keine Release-Version' }
    return @("Live läuft $shown, neuester Tag $($newest.Name): .\scripts\live_update.ps1 -Tag $($newest.Name)")
}

# Sessions = @{Id; Title; Archived; SpawnedFrom; Worktree; Branch; Created; Cli}, schon auf den Repo-Ordner gefiltert.
function Test-SprintEndSessions([object[]]$Sessions, [string]$LeadId, [string]$ProcessId, [string]$StandText) {
    $open = @()
    foreach ($s in $Sessions) {
        if ($s.Archived -or $s.Id -eq $LeadId -or $s.Id -eq $ProcessId) { continue }
        if ($s.Title -and $s.Title.StartsWith($script:SprintEndBell)) { $open += "Routine-Session '$($s.Title)' ($($s.Id)): archivieren"; continue }
        if (-not $s.SpawnedFrom) { continue }
        if (Test-SprintEndMark $StandText $s.Id '(?i)bleibt:') { continue }
        $open += "Session '$($s.Title)' ($($s.Id)): archivieren oder im Stand 'bleibt: <Grund>'"
    }
    New-SprintEndResult 2 $open
}

# Worktrees = @{Path; Branch} unter .claude/worktrees (ohne Haupt-Checkout). lead-push bleibt immer stehen.
function Test-SprintEndWorktrees([object[]]$Worktrees, [object[]]$Sessions, $Process, [bool]$ProcessUnmerged, [string]$StandText) {
    $open = @()
    foreach ($w in $Worktrees) {
        $leaf = Split-Path -Leaf ([string]$w.Path)
        if ($leaf -eq 'lead-push') { continue }
        $s = @($Sessions | Where-Object { $_.Worktree -and ([string]$_.Worktree).Replace('\', '/') -ieq ([string]$w.Path).Replace('\', '/') }) | Select-Object -First 1
        if ($s -and -not $s.Archived) { continue }
        if ($s -and $Process -and $s.Id -eq $Process.Id -and $ProcessUnmerged) { continue }
        if (Test-SprintEndMark $StandText $leaf '(?i)bleibt:') { continue }
        $why = if ($s) { 'Session archiviert' } else { 'keine Session' }
        $open += "$leaf ($why): Status prüfen, dann git worktree remove"
    }
    New-SprintEndResult 3 $open
}

# Zweige = @{Name; Plus} (Plus = Zeilen mit + aus git cherry main <zweig>); Name ohne origin/. $null = Quelle nicht lesbar.
function Get-SprintEndBranchOpen([object[]]$Branches, [string]$Where, $ProcessBranch, [bool]$ProcessUnmerged, [string]$StandText) {
    $open = @()
    foreach ($b in $Branches) {
        $n = [string]$b.Name
        if ($n -in @('main', 'HEAD')) { continue }
        if ($ProcessBranch -and $n -eq $ProcessBranch -and $ProcessUnmerged) { continue }
        if ($n -like 'integ/*' -and $b.Plus -gt 0) { continue }
        if (Test-SprintEndMark $StandText $n '(?i)bleibt:') { continue }
        if ($b.Plus -eq 0) {
            $tail = if ($Where -eq 'GitHub') { 'löschen auf Owner-Wort' } else { 'löschen' }
            $open += "$Where $n`: steckt ganz in main, $tail"
        } elseif (-not (Test-SprintEndMark $StandText $n 'Owner kl(?:ä|ae)rt')) {
            $open += "$Where $n`: $($b.Plus) Commit(s) nicht in main, mergen oder im Stand 'Owner klärt: $n'"
        }
    }
    $open
}

function Test-SprintEndBranches($Local, $Remote, $ProcessBranch, [bool]$ProcessUnmerged, [string]$StandText, [string[]]$Excused) {
    $open = @()
    if ($null -eq $Local) { $open += 'lokale Zweige nicht lesbar (nicht prüfbar)' } else { $open += Get-SprintEndBranchOpen $Local 'lokal' $ProcessBranch $ProcessUnmerged $StandText }
    if ($null -eq $Remote) { if ($Excused -notcontains 'github') { $open += 'Zweige auf GitHub nicht lesbar (git fetch --prune origin gescheitert, nicht prüfbar)' } }
    else { $open += Get-SprintEndBranchOpen $Remote 'GitHub' $ProcessBranch $ProcessUnmerged $StandText }
    New-SprintEndResult 4 $open
}

# Docker = @{Available; StoppedOwn; OrphanVolumes; StaleImages; WorktreeOrphans}; BefundErledigt = Zahl der erledigt-Zeilen im Befund-Eingang.
function Test-SprintEndDocker($Docker, [int]$BefundErledigt, [string[]]$Excused) {
    $open = @()
    if (-not $Docker -or -not $Docker.Available) {
        if ($Excused -notcontains 'docker') { $open += 'Docker nicht erreichbar (nicht prüfbar)' }
    } else {
        foreach ($c in @($Docker.StoppedOwn)) { if ($c) { $open += "Container $c`: gestoppt, eigener Rest" } }
        if ($Docker.OrphanVolumes -gt 0) { $open += "$($Docker.OrphanVolumes) verwaiste anonyme Volumes" }
        foreach ($i in @($Docker.StaleImages)) { if ($i) { $open += "Image $i`: alter eigener Stand" } }
        foreach ($c in @($Docker.WorktreeOrphans)) { if ($c) { $open += "Container $c`: sein Worktree existiert nicht mehr" } }
        if ($open.Count) { $open += 'Aufräumen: .\scripts\dev\docker_cleanup.ps1 (Liste), dann -Apply' }
    }
    if ($BefundErledigt -gt 0) { $open += "Befund-Eingang: $BefundErledigt erledigt-Zeile(n) löschen" }
    New-SprintEndResult 5 $open
}

# Die Zeile "Erledigt: Prozess-Session <Sprint> <local_ID>" im Tagebuch; liefert die ID der letzten passenden Zeile oder $null.
function Get-SprintEndProcessId([string]$JournalText, [string]$Sprint) {
    $id = $null
    foreach ($m in [regex]::Matches($JournalText, '(?m)^- .*Erledigt:\s*Prozess-Session\s+(?<s>\S+)\s+(?<id>local_[0-9a-f-]+)')) {
        if (-not $Sprint -or $m.Groups['s'].Value -ieq $Sprint) { $id = $m.Groups['id'].Value }
    }
    return $id
}

# Die Leitung, die ein Stand nennt: erste Zeile "Leitung[ <Sprint>]: `local_...`" (Vorlage docs/reference/sessions.md *Stand-Datei*).
function Get-SprintEndStandLead([string]$StandText) {
    $m = [regex]::Match($StandText, '(?m)^Leitung(?:[ \t]+[^:\s]+)?:[ \t]*`?(?<id>local_[0-9A-Za-z-]+)')
    if ($m.Success) { return $m.Groups['id'].Value }
    return $null
}

function Test-SprintEndProcess([string]$JournalText, [string]$Sprint, $Start, [object[]]$Sessions, [string]$LeadId, [string]$SelfId, [string[]]$FinishedIds, [string]$NotLeadHint) {
    $id = Get-SprintEndProcessId $JournalText $Sprint
    if (-not $id) { return (New-SprintEndResult 6 @("im Tagebuch fehlt 'Erledigt: Prozess-Session $Sprint <local_ID>'")) }
    $open = @()
    $s = @($Sessions | Where-Object { $_.Id -eq $id }) | Select-Object -First 1
    if ($id -eq $SelfId) { $open += "$id ist die eigene Session, nicht die Prozess-Session" }
    elseif (-not $s) { $open += "$id ist keine bekannte Session" }
    else {
        if ($s.SpawnedFrom -ne $LeadId) { $open += "$id wurde nicht von der Leitung gestartet$NotLeadHint" }
        if ($Start -and $s.Created -le $Start) { $open += "$id wurde vor dem Sprint-Start gestartet" }
        if (-not ($s.Archived -or $FinishedIds -contains $id)) { $open += "$id läuft noch (nicht beendet oder archiviert)" }
    }
    New-SprintEndResult 6 $open
}

function Test-SprintEndArchive($Phase) {
    switch ($Phase.Phase) {
        'uebergabe' { New-SprintEndResult 7 @() }
        'laeuft' { New-SprintEndResult 7 @('Stand und Tagebuch sind noch nicht archiviert (frischer Stand mit "Vorgänger:" und "Übergabe:" fehlt)') }
        default { New-SprintEndResult 7 @($Phase.Reason) }
    }
}

# Dateien = @{Name; Time} im Memory-Ordner des Projekts; Index = Text von MEMORY.md.
function Test-SprintEndMemory([object[]]$Files, [string]$IndexText, $ArchiveTime) {
    if (-not $ArchiveTime) { return (New-SprintEndResult 8 @('erst nach Schritt 7')) }
    $f = @($Files | Where-Object { $_.Name -like 'sprint-*-end-handover*.md' -and $_.Time -gt $ArchiveTime })
    if (-not $f.Count) { return (New-SprintEndResult 8 @('keine Datei sprint-*-end-handover*.md im Memory-Ordner, die jünger als das Archiv ist')) }
    if (-not ($f | Where-Object { $IndexText.Contains($_.Name) -or $IndexText.Contains(($_.Name -replace '\.md$', '')) })) {
        return (New-SprintEndResult 8 @("$($f[0].Name) steht nicht in MEMORY.md"))
    }
    New-SprintEndResult 8 @()
}

# Alles zusammen. $D (Daten, siehe sprint_end_data.ps1): Stand, StandText, JournalText, Archived, ArchStandText, ArchJournalText,
# ArchiveTime, Tags, Now, Sessions, LeadId, SelfId, Worktrees, Local, Remote, Docker, BefundErledigt, MemoryFiles, MemoryIndex,
# FinishedIds, ProcessUnmerged, Excused, LiveVersion. Sessions $null = App-Dateien nicht lesbar, LiveVersion $null = Live nicht lesbar.
function Invoke-SprintEnd($D) {
    $stand = ConvertFrom-SprintEndStand $D.StandText
    $archived = if ($D.ArchStandText) { ConvertFrom-SprintEndStand $D.ArchStandText } else { $null }
    $phase = Get-SprintEndPhase $stand $D.Tags $archived $D.ArchiveTime
    $post = ($phase.Phase -eq 'uebergabe')
    $evStand = if ($post) { $D.ArchStandText } else { $D.StandText }
    $evJournal = if ($post) { $D.ArchJournalText } else { $D.JournalText }
    $evSprint = if ($post) { $archived.Sprint } else { $stand.Sprint }
    $evStart = if ($post) { $archived.Start } else { $stand.Start }
    $exceptions = $D.StandText + "`n" + $D.ArchStandText
    $procId = Get-SprintEndProcessId $evJournal $evSprint
    $sessions = $D.Sessions
    $proc = if ($procId -and $sessions) { @($sessions | Where-Object { $_.Id -eq $procId }) | Select-Object -First 1 } else { $null }
    $results = @()
    $nach = Test-SprintEndNachschau $evStand $evJournal $D.Tags $evStart $D.Now
    $results += New-SprintEndResult 1 (@($nach.Open) + @(Test-SprintEndLive $D.LiveVersion $D.Tags $D.Excused))
    if ($null -eq $sessions) {
        $appOpen = if ($D.Excused -contains 'app-dateien') { @() } else { @('App-Session-Dateien nicht lesbar (nicht prüfbar)') }
        $results += New-SprintEndResult 2 $appOpen
        $results += New-SprintEndResult 3 $appOpen
    } else {
        $results += Test-SprintEndSessions $sessions $D.LeadId $procId $exceptions
        $results += Test-SprintEndWorktrees $D.Worktrees $sessions $proc ([bool]$D.ProcessUnmerged) $exceptions
    }
    $procBranch = if ($proc) { $proc.Branch } else { $null }
    $results += Test-SprintEndBranches $D.Local $D.Remote $procBranch ([bool]$D.ProcessUnmerged) $exceptions $D.Excused
    $results += Test-SprintEndDocker $D.Docker ([int]$D.BefundErledigt) $D.Excused
    # Nach der Uebergabe nennt die Leitungs-Datei schon die neue Leitung; die Prozess-Session des archivierten Sprints hat dessen Leitung
    # gestartet, sie steht im archivierten Stand. Fehlt die Zeile dort, bleibt es beim Vergleich mit der Leitungs-Datei.
    $procLead = $D.LeadId; $hint = ''
    if ($post) {
        $archLead = Get-SprintEndStandLead $D.ArchStandText
        if ($archLead) { $procLead = $archLead; $hint = " des archivierten Sprints ($archLead)" }
        else { $hint = ' (der archivierte Stand hat keine Zeile "Leitung: <local_ID>")' }
    }
    $results += Test-SprintEndProcess $evJournal $evSprint $evStart $sessions $procLead $D.SelfId $D.FinishedIds $hint
    $results += Test-SprintEndArchive $phase
    $results += Test-SprintEndMemory $D.MemoryFiles $D.MemoryIndex $(if ($post) { $D.ArchiveTime } else { $null })
    [pscustomobject]@{ Phase = $phase; Stand = $stand; Results = $results }
}

# Billige Fassung fuer den Stop-Hook und die Meldungen: nur Phase sowie Schritt 7 und 8 (kein Docker, kein Netz, keine App-Dateien).
# $D braucht StandText, ArchStandText, ArchiveTime, Tags, MemoryFiles, MemoryIndex; LeadSince, soweit eine Leitung eingetragen ist.
function Invoke-SprintEndCheap($D) {
    $stand = ConvertFrom-SprintEndStand $D.StandText
    $archived = if ($D.ArchStandText) { ConvertFrom-SprintEndStand $D.ArchStandText } else { $null }
    $phase = Get-SprintEndPhase $stand $D.Tags $archived $D.ArchiveTime
    $post = ($phase.Phase -eq 'uebergabe')
    $results = @((Test-SprintEndArchive $phase), (Test-SprintEndMemory $D.MemoryFiles $D.MemoryIndex $(if ($post) { $D.ArchiveTime } else { $null })))
    [pscustomobject]@{ Phase = $phase; Stand = $stand; Results = $results; LeadSince = $D.LeadSince }
}
# Grund, warum eine Uebergabe-Handlung noch gesperrt ist; '' = frei. Aktion: archiv (Schritt 7), memory (Schritt 8), uebergabe (danach).
function Get-SprintEndBlock($Report, [string]$Action) {
    $upto = switch ($Action) { 'archiv' { 6 } 'memory' { 7 } 'uebergabe' { 8 } default { 8 } }
    $p = $Report.Phase.Phase
    if ($Action -eq 'archiv' -and $p -notin @('laeuft', 'uebergabe')) { return "Sprint-Ende nicht erklärt: $($Report.Phase.Reason)" }
    if ($Action -ne 'archiv' -and $p -ne 'uebergabe') { return "erst nach Schritt 7 (Archiv): $($Report.Phase.Reason)" }
    $open = @($Report.Results | Where-Object { $_.Step -le $upto -and -not $_.Ok -and -not ($_.Step -eq 7 -and $Action -eq 'archiv') })
    if (-not $open.Count) { return '' }
    $o = $open[0]
    return "Schritt $($o.Step) ($($o.Title)) offen: $($o.Open -join '; ')"
}

function Format-SprintEndReport($Report) {
    $out = @("Phase: $($Report.Phase.Phase) -- $($Report.Phase.Reason)")
    foreach ($r in $Report.Results) {
        if ($r.Ok) { $out += "OK     $($r.Step) $($r.Title)" }
        else { $out += "OFFEN  $($r.Step) $($r.Title)"; foreach ($o in $r.Open) { $out += "         - $o" } }
    }
    $out
}

# Kurzmeldung fuer Lage und Prompt-Einblendung; leer, wenn kein Sprint-Ende ansteht.
function Get-SprintEndNotice($Stand, [object[]]$Tags, $Archived, $ArchiveTime, [string]$CheckCommand, $LeadSince) {
    $p = Get-SprintEndPhase $Stand $Tags $Archived $ArchiveTime
    switch ($p.Phase) {
        'faellig' { "Sprint-Ende fällig: $($p.Reason). Prüfung: $CheckCommand" }
        'laeuft' { "Sprint-Ende läuft ($($p.Reason)). Prüfung: $CheckCommand" }
        'uebergabe' { if (Test-SprintEndNewLead $Stand $LeadSince) { '' } else { "Übergabe läuft. Prüfung: $CheckCommand" } }
        default { '' }
    }
}

# Stop-Hook: Grund, das Zug-Ende anzuhalten; leer = frei. Schritt 7 oder 8 offen in einer Phase mit Sprint-Ende; nach dem Archiv nur,
# bis sich die neue Leitung angemeldet hat. Die Phase selbst bleibt: Pruefung und Sperre der Uebergabe-Handlungen urteilen unveraendert.
function Get-SprintEndStopReason($Report, [string]$CheckCommand) {
    if ($Report.Phase.Phase -notin @('faellig', 'laeuft', 'uebergabe')) { return '' }
    if ($Report.Phase.Phase -eq 'uebergabe' -and (Test-SprintEndNewLead $Report.Stand $Report.LeadSince)) { return '' }
    $open = @($Report.Results | Where-Object { -not $_.Ok })
    if (-not ($open | Where-Object { $_.Step -in @(7, 8) })) { return '' }
    $lines = @($open | ForEach-Object { "Schritt $($_.Step) $($_.Title): $($_.Open[0])" })
    return "SPRINT-ENDE OFFEN (Phase $($Report.Phase.Phase)): $($lines -join ' | '). Die Leitung übergibt, hört auf oder leert die Sitzung erst nach grüner Prüfung: $CheckCommand"
}

# --- Uebergabe-Handlungen erkennen (nur Schreibwege; Lesen bleibt frei) ----------------------------------------------------------
# Rang der Handlungen: uebergabe (3) > memory (2) > archiv (1); der hoechste Treffer eines Befehls gilt.
$script:SprintEndActionRank = @{ '' = 0; 'archiv' = 1; 'memory' = 2; 'uebergabe' = 3 }
$script:SprintEndShellVerbs = @('move-item', 'mv', 'copy-item', 'cp', 'set-content', 'add-content', 'out-file', 'new-item', 'rename-item', 'remove-item',
    'rm', 'del', 'erase', 'rmdir', 'rd', 'tee', 'tee-object', 'ni', 'mi', 'ri', 'sc', 'ac', 'ren', 'rni', 'move', 'copy', 'cpi', 'mvi')

function Get-SprintEndPathAction([string]$Path) {
    $p = ([string]$Path).Replace('\', '/').ToLowerInvariant()
    if ($p -match '(^|/)\.claude/lead_session\.txt$') { return 'uebergabe' }
    if ($p -match '(^|/)sprint-[^/]*end-handover[^/]*\.md$') { return 'memory' }
    if ($p -match '(^|/)\.local/leitung-stand-archiv(/|$)') { return 'archiv' }
    return ''
}

function Get-SprintEndShellAction([string]$Command) {
    $best = ''
    if ($Command -match '(?i)register_sub_session' -and $Command -match '(?i)-Handover\b') { $best = 'uebergabe' }
    $targets = @(
        @{ Rx = 'lead_session\.txt'; Action = 'uebergabe' },
        @{ Rx = 'sprint-[^\s''"/\\]*end-handover'; Action = 'memory' },
        @{ Rx = 'leitung-stand-archiv'; Action = 'archiv' })
    foreach ($seg in ($Command -split '(?:;|\r?\n|\|\||&&|\|)')) {
        $tokens = @($seg -split '\s+' | ForEach-Object { $_.TrimStart('&', '.', '(', '$').ToLowerInvariant() } | Where-Object { $_ })
        $verb = @($tokens | Where-Object { $script:SprintEndShellVerbs -contains $_ }).Count -gt 0
        $dotnet = $seg -match '(?i)\[(System\.)?IO\.(File|Directory)\]::(Write|Append|Move|Copy|Delete|Create|Replace)' -or $seg -match '(?i)\.(MoveTo|CopyTo)\('
        $gitmv = $seg -match '(?i)\bgit\s+(-C\s+\S+\s+)?mv\b'
        foreach ($t in $targets) {
            if ($seg -notmatch ('(?i)' + $t.Rx)) { continue }
            $redirect = $seg -match ('(?i)(?<![-=<])>>?\s*[''"]?[^|;\r\n]*' + $t.Rx)
            if (($verb -or $dotnet -or $gitmv -or $redirect) -and $script:SprintEndActionRank[$t.Action] -gt $script:SprintEndActionRank[$best]) { $best = $t.Action }
        }
    }
    return $best
}

# Handlung eines Hook-Aufrufs: archiv | memory | uebergabe | ''. SelfId = Kennung der aufrufenden Session ("self" gilt immer als sie selbst).
function Get-SprintEndHandoverAction([string]$ToolName, $ToolInput, [string]$SelfId) {
    $isSelf = { param($v) $v -and ($v -eq 'self' -or $v -eq $SelfId) }
    switch -Regex ($ToolName) {
        '^(Edit|Write|NotebookEdit)$' { return (Get-SprintEndPathAction ([string]($ToolInput.file_path ?? $ToolInput.notebook_path))) }
        '^(Bash|PowerShell)$' { return (Get-SprintEndShellAction ([string]$ToolInput.command)) }
        '^mcp__ccd_session_mgmt__set_session_title$' {
            if ((& $isSelf ([string]$ToolInput.session_id)) -and ([string]$ToolInput.title) -notmatch '\[Leitung\]') { return 'uebergabe' }
        }
        '^mcp__ccd_sidebar__set_pinned$' {
            if ((& $isSelf ([string]$ToolInput.session_id)) -and $ToolInput.pinned -eq $false) { return 'uebergabe' }
        }
        '^mcp__ccd_session_mgmt__(clear_session|archive_session)$' {
            if ((& $isSelf ([string]$ToolInput.session_id)) -or (& $isSelf ([string]$ToolInput.session))) { return 'uebergabe' }
        }
    }
    return ''
}
