#Requires -Version 7.6
# sprint_end_archive.ps1 -- Plaene, Tagebuch und altes Tagebuch eines Sprints wandern ins Archiv (.local/sprint-archive/<sprint>/), der Stand
# wird kopiert, daraus entsteht die Uebergabe-Datei (.claude/sprint/handover.md). Verschoben wird mit einem Umbenennen je Datei
# ([IO.File]::Move, am selben Laufwerk atomar), nie kopiert und geloescht: Bricht der Lauf ab, liegt jede Datei an genau einem Ort, und
# eine Wiederholung vollendet es. Vorher prueft der Lauf alles (Kette, die drei Teile, Laufwerk, git) und bewegt bei einem Fehler nichts.
# Das Tagebuch beginnt je Sprint neu (erste Zeile Gehakt | tagebuch-neu). Es bleiben liegen: Dateien, die git verfolgt, Brief und Plan eines
# noch offenen Pakets und Dateien, die der Stand mit "bleibt:" nennt. Kopie bleiben Stand (die naechste Leitung schreibt ihn neu) und
# Uebergabe; das Register bleibt an seinem Platz. Nichts wird im Archiv ueberschrieben: Weicht eine Datei ab, bekommt sie den naechsten
# Namen der Reihe (~2, ~3). Alles bleibt ausserhalb des Repos. Dot-sourcen; Einstieg scripts/dev/sprint_end_archive.ps1.
. (Join-Path $PSScriptRoot 'sprint_end_common.ps1')
. (Join-Path $PSScriptRoot 'journal.ps1')   # Test-Journal, Get-JournalArchived

# Abschnitte des Stands, die in die Uebergabe gehen, sofern der Stand sie hat (Anfang der Ueberschrift).
$SprintCloseHandoverSections = '## Sperren', '## Merge-Reihenfolge', '## Owner-Freigaben', '## Wartet auf den Owner'
$SprintCloseOwnerQuestions = '## Offene Fragen an den Owner'

# Ohne diese drei Teile des Sprints keine Uebergabe (Datei im Archiv, Befehl, der sie anlegt).
$SprintCloseRequiredParts = [ordered]@{
    'numbers.txt' = '.\scripts\dev\sprint_end_numbers.ps1 -Record'
    'compare.txt' = '.\scripts\dev\sprint_end_compare.ps1 -Record'
    'cleanup.txt' = '.\scripts\dev\sprint_end_cleanup_card.ps1'
}

# Erste Zeile des neuen Tagebuchs: Der Sprint steht darin, damit eine Wiederholung nichts doppelt verschiebt.
$SprintCloseRenewalRx = '^- \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2} \| Gehakt \| tagebuch-neu \| Neubeginn nach (?<sprint>s[0-9]{1,3});'

function Get-SprintCloseSection([string]$Text, [string]$Heading) {
    $inside = $false
    foreach ($l in ($Text -split "\r?\n")) {
        if ($l -match '^## ') { $inside = $l.StartsWith($Heading, [StringComparison]::Ordinal); continue }
        if ($inside -and $l.Trim()) { $l }
    }
}

# Quelle einer Backlog-Zeile fuer einen liegen gebliebenen Teil eines Sprint-Umfangs.
$SprintCloseRestMark = '^Rest s[0-9]{1,3}\b'

# Backlog-Eintraege als Zeilen mit Alter, eilige zuerst, dann die aeltesten.
function Format-SprintCloseEntries([object[]]$Entries, [datetime]$Today) {
    foreach ($e in @($Entries | Sort-Object @{ e = { [int](-not $_.Urgent) } }, Date)) {
        $day = [datetime]::MinValue
        $age = if ([datetime]::TryParseExact($e.Date, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, 'None', [ref]$day)) { "$(($Today - $day).Days) Tage" } else { 'Alter unbekannt' }
        "$($e.Line) (seit $age)"
    }
}

# Massstab der Reihenfolge: die letzte Zeile Einspielen dieses Sprints im Tagebuch, auch im archivierten; ohne sie $null. -> @{ At (UTC); Source }.
function Get-SprintCloseLastMerge([string]$Main, [string]$Sprint) {
    $rows = @(Get-SprintCloseDiary $Main) + @(foreach ($f in @(Get-JournalArchived $Main $Sprint)) { Get-SprintCloseDiary $Main $f })
    $last = @($rows | Where-Object { $_.Art -ceq 'Einspielen' -and $_.Bezug.StartsWith("$Sprint-", [StringComparison]::OrdinalIgnoreCase) } | Sort-Object At | Select-Object -Last 1)
    if ($last.Count) { return [pscustomobject]@{ At = $last[0].At; Source = 'letzten Einspielen im Tagebuch' } }
    return $null
}

# Laufwerk (Wurzel) eines Pfades, Verknuepfungen und Junctions aufgeloest, auch wenn der Pfad noch nicht da ist (dann zaehlt der
# naechste vorhandene Ordner darueber). Verschieben ist nur am selben Laufwerk ein Umbenennen.
function Get-SprintCloseVolume([string]$Path) {
    $p = [System.IO.Path]::GetFullPath($Path)
    for ($round = 0; $round -lt 40; $round++) {
        $changed = $false
        for ($cur = $p; $cur; $cur = [System.IO.Path]::GetDirectoryName($cur)) {
            $info = if ([System.IO.Directory]::Exists($cur)) { [System.IO.DirectoryInfo]::new($cur) } elseif ([System.IO.File]::Exists($cur)) { [System.IO.FileInfo]::new($cur) } else { $null }
            # Nur Verknuepfungen (Reparse-Punkte) loesen; die Wurzel eines Laufwerks ist keine und wirft beim Aufloesen.
            $target = if ($info -and ($info.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { $info.ResolveLinkTarget($true) }
            if ($target) { $p = $target.FullName + $p.Substring($cur.Length); $changed = $true; break }
        }
        if (-not $changed) { break }
    }
    return [System.IO.Path]::GetPathRoot($p)
}

# Ein Umbenennen statt Kopieren; Namenskonflikt -> naechster Name der Reihe (~2). Steht dort schon derselbe Inhalt (Rest eines frueheren
# Laufs), wird nur die Quelle gestrichen. -> Pfad im Archiv.
function Move-SprintCloseArchiveFile([string]$Source, [string]$Destination) {
    $hash = Get-SprintFileSha256 $Source
    [System.IO.Directory]::CreateDirectory((Split-Path $Destination -Parent)) | Out-Null
    $s = Get-SprintCloseArchiveSeries $Destination
    if ($s.Last -and (Get-SprintFileSha256 $s.Last) -ceq $hash) { [System.IO.File]::Delete($Source); return $s.Last }
    [System.IO.File]::Move($Source, $s.Next)
    if ((Get-SprintFileSha256 $s.Next) -cne $hash) { throw "Verschobene Datei weicht ab: $($s.Next)" }
    return $s.Next
}

# Erste Zeile des Tagebuchs ist die Neubeginn-Zeile eines Sprints -> dessen Name, sonst $null.
function Get-SprintCloseRenewalSprint([string]$DiaryFile) {
    if (-not [System.IO.File]::Exists($DiaryFile)) { return $null }
    $rows = Split-JournalText (Read-SprintText $DiaryFile)
    if ($rows.Count -and $rows[0] -match $SprintCloseRenewalRx) { return $Matches.sprint }
    return $null
}

# Tagebuch ins Archiv und die erste Zeile des neuen, beides unter der Tagebuch-Sperre: Keine Schreiber-Zeile landet dazwischen und
# bricht die Kette des neuen. -> Pfad des archivierten Tagebuchs. Ohne -Move (Abbruch nach dem Verschieben) nur das neue.
function Invoke-SprintCloseDiaryRenewal([string]$Main, [string]$Sprint, [string]$Dir, [switch]$Move) {
    $diary = Get-JournalPath $Main
    $mutex = [System.Threading.Mutex]::new($false, (Get-SprintLockName $diary))
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne($JournalLockWaitMs) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw "Tagebuch seit $($JournalLockWaitMs / 1000) s von einer anderen Session belegt." }
        $dest = Join-Path $Dir 'tagebuch.md'
        $archived = if ($Move) { Move-SprintCloseArchiveFile $diary $dest } else { (Get-SprintCloseArchiveSeries $dest).Last }
        $null = Add-JournalLine $Main 'Gehakt' 'tagebuch-neu' "Neubeginn nach $Sprint; das bisherige Tagebuch liegt im Archiv: $archived"
        return $archived
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# -> @{ Code; Lines }. Code 0 = fertig; 1 = Tagebuch fehlerhaft, nichts bewegt; 2 = Stand, beide Tagebuecher oder Backlog fehlen,
# Zahlen, Vergleich bzw. Aufraeum-Liste fehlen im Archiv oder sind dort nur aelter als das letzte Einspielen (Massstab oben), das
# Archiv liegt an einem anderen Laufwerk, oder das Verschieben brach ab (dann liegt jede Datei an einem Ort, keine Uebergabe).
function Invoke-SprintCloseArchive {
    param([string]$MainRoot, [string]$Sprint, [string]$BacklogFile)
    $main = Get-SprintMainRoot $MainRoot
    $lines = [System.Collections.Generic.List[string]]::new()
    $done = { param($Code) return [pscustomobject]@{ Code = $Code; Lines = $lines.ToArray() } }
    $standFile = Get-SprintCloseStandFile $main ''
    if (-not [System.IO.File]::Exists($standFile)) { $lines.Add("Stand fehlt: $standFile"); return (& $done 2) }
    $info = Get-SprintCloseInfo $main $standFile $Sprint
    $dir = Get-SprintCloseArchiveDir $main $info.Name

    # --- 1. Pruefen: bis hierher bewegt der Lauf nichts ---
    $diary = Get-JournalPath $main
    $journal = Join-Path $main '.claude\plans\leitung-journal.md'
    $hasDiary = [System.IO.File]::Exists($diary)
    $hasJournal = [System.IO.File]::Exists($journal)
    $archivedDiaries = @(Get-JournalArchived $main $info.Name)
    $archivedJournal = (Get-SprintCloseArchiveSeries (Join-Path $dir 'leitung-journal.md')).Last
    if ($hasDiary) {
        $check = Test-Journal $main
        if ($check.Findings.Count) {
            $lines.Add('Tagebuch fehlerhaft, nichts archiviert (scripts/dev/journal_check.ps1):')
            foreach ($f in $check.Findings) { $lines.Add("  Zeile $($f.Line): $($f.Kind) $($f.Name)") }
            return (& $done 1)
        }
    } elseif (-not $hasJournal -and -not $archivedDiaries.Count -and -not $archivedJournal) { $lines.Add('Weder das neue noch das alte Tagebuch ist da; nichts archiviert.'); return (& $done 2) }
    elseif ($hasJournal -and -not $archivedDiaries.Count) { $lines.Add('Das neue Tagebuch fehlt (bis G1 normal): archiviert wird das alte.') }
    # Das Tagebuch gehoert diesem Sprint, ausser es beginnt schon mit der Neubeginn-Zeile dieses oder eines spaeteren Sprints
    # (Wiederholung; ein spaeterer Sprint wird nie ins Archiv des frueheren gezogen).
    $renewedAfter = if ($hasDiary) { Get-SprintCloseRenewalSprint $diary }
    $moveDiary = $hasDiary -and ($null -eq $renewedAfter -or [int]$renewedAfter.Substring(1) -lt [int]$info.Name.Substring(1))
    # Abbruch zwischen Verschieben und Neubeginn: Das Archiv hat das Tagebuch, das neue fehlt noch.
    $startNew = -not $hasDiary -and $archivedDiaries.Count -gt 0

    $merged = Get-SprintCloseLastMerge $main $info.Name
    $unordered = if (-not $merged) { "Reihenfolge nicht geprüft: kein Einspielen von $($info.Name) im Tagebuch." }
    if ($unordered) { $lines.Add($unordered) }
    $parts = @{}
    $stale = [System.Collections.Generic.List[string]]::new()
    foreach ($n in $SprintCloseRequiredParts.Keys) {
        $last = (Get-SprintCloseArchiveSeries (Join-Path $dir $n)).Last
        # Tagebuch und git-Zeit zaehlen in ganzen Sekunden: Ein Teil aus derselben Sekunde gilt als aelter, im Zweifel neu ablegen.
        if ($last -and $merged -and [System.IO.File]::GetLastWriteTimeUtc($last) -lt $merged.At.AddSeconds(1)) { $stale.Add([System.IO.Path]::GetFileName($last)); $last = $null }
        if ($last) { $parts[$n] = $last } else { $lines.Add("Übergabe nicht geschrieben: $n fehlt im Archiv. Anlegen mit $($SprintCloseRequiredParts[$n])") }
    }
    if ($stale.Count) { $lines.Add("Abgelegt vor dem $($merged.Source) ($($merged.At.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture))), zählt darum nicht: $($stale -join ', ').") }
    if ($parts.Count -lt $SprintCloseRequiredParts.Count) { return (& $done 2) }

    $plans = Join-Path $main ".claude\plans\$($info.Name)"
    $reg = Read-SprintRegister $main $info.Name
    $standKeep = @($info.Text -split "\r?\n" | Where-Object { $l = $_; @($SprintCloseKeepMarks | Where-Object { $l -match $_ }).Count })
    $tracked = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $git = Invoke-SprintCloseGit $main @('ls-files', '--', ".claude/plans/$($info.Name)")
    if ($git.Code -eq 0) { foreach ($t in $git.Out) { $null = $tracked.Add($t.Trim()) } }
    # Ein echtes Repo, dessen Liste nicht kommt: Ohne sie wuerden verfolgte Dateien verschoben (git sieht dann Loeschungen).
    elseif (Test-Path -LiteralPath (Join-Path $main '.git')) { $lines.Add("git ls-files scheiterte (Exit $($git.Code)): Ohne die Liste der verfolgten Dateien wird nichts verschoben."); return (& $done 2) }

    # Offene Pakete (Register): Brief und Plan bleiben, damit die Pruefung vor der Anfrage, sprint_merge und sprint_report sie lesen.
    # Ein Paket, das nicht fertig ist, ist offen; ein fertiges, wenn seine Anfrage vorbereitet und noch nicht in main ist. Nicht pruefbar = offen.
    $rxPrepared = '^' + [regex]::Escape("$($info.Name)-") + '(?<p>[a-z0-9][a-z0-9-]{0,11}) [0-9a-f]{12}\z'
    $prepared = @(@(Get-SprintCloseDiary $main 3>$null) + @(foreach ($f in $archivedDiaries) { Get-SprintCloseDiary $main $f 3>$null }) |
            Where-Object { $_.Art -ceq 'Einspielen' -and $_.Bezug -cmatch $rxPrepared } | ForEach-Object { [regex]::Match($_.Bezug, $rxPrepared).Groups['p'].Value } | Select-Object -Unique)
    $baseCommit = ''
    try { $baseCommit = (Get-SprintBase $main $info.Name).Commit } catch { $baseCommit = '' }
    $openFiles = @{}
    foreach ($p in @($reg.pakete | Where-Object { $_ })) {
        $open = $true
        if ($p.state -eq 'fertig') {
            try { $open = Test-SprintEntryOpen $main $p $prepared $baseCommit } catch { $open = $true }
        }
        if ($open) { foreach ($n in "brief-$($p.paket).md", "plan-$($p.paket).md") { $openFiles[$n] = "Paket $($p.paket) ist offen" } }
    }

    $toMove = [System.Collections.Generic.List[object]]::new()
    $stay = [System.Collections.Generic.List[string]]::new()
    if ([System.IO.Directory]::Exists($plans)) {
        $all = [string[]]@([System.IO.Directory]::GetFiles($plans, '*', [System.IO.SearchOption]::AllDirectories))
        [System.Array]::Sort($all, [System.StringComparer]::Ordinal)
        foreach ($f in $all) {
            $rel = [System.IO.Path]::GetRelativePath($plans, $f)
            $repoRel = ".claude/plans/$($info.Name)/" + $rel.Replace('\', '/')
            $why = $null
            if ($tracked.Contains($repoRel)) { $why = 'git verfolgt sie' }
            elseif (@($standKeep | Where-Object { $_.Contains($repoRel) -or $_.Contains($repoRel.Replace('/', '\')) }).Count) { $why = 'der Stand nennt sie mit bleibt:' }
            elseif ($rel -notmatch '[\\/]' -and $openFiles.ContainsKey($rel)) { $why = $openFiles[$rel] }
            if ($why) { $stay.Add("$repoRel ($why)") } else { $toMove.Add([pscustomobject]@{ Path = $f; Rel = $rel }) }
        }
    }
    foreach ($s in $stay) { $lines.Add("Bleibt liegen: $s") }

    # Verschieben ist nur am selben Laufwerk ein Umbenennen; sonst kopiert .NET und loescht danach (nicht atomar).
    $archiveVolume = Get-SprintCloseVolume $dir
    $others = @(@($(if ($toMove.Count) { $plans }), $(if ($hasJournal) { $journal }), $(if ($moveDiary) { $diary })) | Where-Object { $_ } |
            Where-Object { (Get-SprintCloseVolume $_) -ine $archiveVolume })
    if ($others.Count) {
        $lines.Add("Das Archiv ($dir) liegt auf einem anderen Laufwerk ($archiveVolume) als $($others -join ', '): Dort wäre Verschieben kein Umbenennen mehr, und ein Abbruch ließe Dateien doppelt oder verloren zurück. Nichts verschoben; das Archiv auf dasselbe Laufwerk legen.")
        return (& $done 2)
    }

    # --- 2. Verschieben: eine Datei nach der anderen, das Tagebuch zuletzt ---
    $copies = @{}
    $moved = 0
    $current = ''
    try {
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
        $copies['leitung-stand.md'] = Copy-SprintCloseArchiveFile $standFile (Join-Path $dir 'leitung-stand.md')
        foreach ($f in $toMove) { $current = $f.Path; $null = Move-SprintCloseArchiveFile $f.Path (Join-Path $dir "plans\$($f.Rel)"); $moved++ }
        if ($hasJournal) { $current = $journal; $null = Move-SprintCloseArchiveFile $journal (Join-Path $dir 'leitung-journal.md'); $moved++ }
        if ($moveDiary -or $startNew) { $current = $diary; $null = Invoke-SprintCloseDiaryRenewal $main $info.Name $dir -Move:$moveDiary; if ($moveDiary) { $moved++ } }
    } catch {
        $lines.Add("Verschieben abgebrochen bei ${current}: $($_.Exception.Message)")
        $lines.Add('Jede Datei liegt an genau einem Ort, keine Übergabe geschrieben. Das Hindernis beseitigen und den Lauf wiederholen: Er macht dort weiter.')
        return (& $done 2)
    }
    if ([System.IO.Directory]::Exists($plans)) {
        foreach ($d in @([System.IO.Directory]::GetDirectories($plans, '*', [System.IO.SearchOption]::AllDirectories) | Sort-Object { $_.Length } -Descending) + $plans) {
            if (-not @(Get-ChildItem -LiteralPath $d -Force).Count) { [System.IO.Directory]::Delete($d) }
        }
    }
    $lines.Add("Archiv: $dir ($($moved + $copies.Count) Datei(en), davon $moved verschoben)")

    # --- 3. Uebergabe ---
    $code = 0
    $u = [System.Collections.Generic.List[string]]::new()
    $u.Add("# Übergabe nach Sprint $($info.Name.ToUpperInvariant())")
    $u.Add('')
    $u.Add("Geschrieben am $((Get-Date).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)); Sprint-Start $(if ($info.Start) { $info.Start.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) } else { 'unbekannt' }).")
    $u.Add("Archiv: $dir")
    $u.Add("Stand (Kopie): $($copies['leitung-stand.md']). Die neue Sprint-Leitung schreibt den Stand neu.")
    $lastDiary = (Get-SprintCloseArchiveSeries (Join-Path $dir 'tagebuch.md')).Last
    if ($lastDiary) { $u.Add("Tagebuch: beginnt je Sprint neu (erste Zeile: Neubeginn nach $($info.Name)); das bisherige liegt im Archiv: $lastDiary") }
    $lastJournal = (Get-SprintCloseArchiveSeries (Join-Path $dir 'leitung-journal.md')).Last
    if ($lastJournal) { $u.Add("Altes Tagebuch (im Archiv): $lastJournal") }
    foreach ($s in $stay) { $u.Add("Bleibt liegen: $s") }
    $archivedPlans = Join-Path $dir 'plans'
    $archivedFiles = if ([System.IO.Directory]::Exists($archivedPlans)) { [System.IO.Directory]::GetFiles($archivedPlans, '*', [System.IO.SearchOption]::AllDirectories) } else { @() }
    foreach ($s in @($archivedFiles | Where-Object { [System.IO.Path]::GetFileName($_) -match '(?i)soll' })) { $u.Add("Soll im Archiv: $s") }
    # Die naechste Leitung liest nur die Datei: Ohne Massstab steht dort, dass die Reihenfolge nicht geprueft ist.
    if ($unordered) { $u.Add($unordered) }

    if (-not $BacklogFile) { $BacklogFile = Join-Path $main '.local\BACKLOG.md' }
    $entries = @(); $unread = $null
    try { $entries = @(Read-BacklogEntries $BacklogFile) }
    catch { $unread = "Backlog nicht lesbar: $($_.Exception.Message)"; $lines.Add('Backlog nicht lesbar.'); $code = 2 }
    $today = (Get-Date).Date

    # Alle Sprints, auch Storys: Ein Rest, den niemand aufgenommen hat, darf nicht verschwinden.
    $u.Add(''); $u.Add('## Offener Rest früherer Umfänge (aus dem Backlog)')
    $rest = @(Format-SprintCloseEntries @($entries | Where-Object { $_.Source -match $SprintCloseRestMark }) $today)
    if ($unread) { $u.Add($unread) } elseif (-not $rest.Count) { $u.Add('(keine Zeile mit der Marke Rest s<n> im Backlog)') }
    foreach ($l in $rest) { $u.Add($l) }

    $u.Add(''); $u.Add('## Offene Arbeitspakete')
    $open = @($reg.pakete | Where-Object { $_ -and $_.state -ne 'fertig' })
    if (-not [System.IO.File]::Exists((Get-SprintRegisterPath $main $info.Name))) { $u.Add('kein Register für diesen Sprint') }
    elseif (-not $open.Count) { $u.Add('keine') }
    foreach ($p in $open) { $u.Add("- $($info.Name)-$($p.paket): $($p.state)") }

    foreach ($p in @(@('## Zahlen', 'numbers.txt'), @('## Regel-Abgleich', 'compare.txt'), @('## Aufräumen', 'cleanup.txt'))) {
        $when = [System.IO.File]::GetLastWriteTime($parts[$p[1]]).ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)
        $u.Add(''); $u.Add("$($p[0]) ($([System.IO.Path]::GetFileName($parts[$p[1]])), $when)")
        foreach ($l in ((Read-SprintText $parts[$p[1]]) -split "\r?\n")) { if ($l.Trim()) { $u.Add($l) } }
    }

    $u.Add(''); $u.Add('## Offene Funde')
    $finds = @(Format-SprintCloseEntries @($entries | Where-Object { $_.Art -ceq 'Fund' -and $_.Source -notmatch $SprintCloseRestMark }) $today)
    if ($unread) { $u.Add($unread) } elseif (-not $finds.Count) { $u.Add('(keine)') }
    foreach ($l in $finds) { $u.Add($l) }

    $u.Add(''); $u.Add("$SprintCloseOwnerQuestions (aus dem Stand)")
    $part = @(Get-SprintCloseSection $info.Text $SprintCloseOwnerQuestions)
    if ($part.Count) { foreach ($l in $part) { $u.Add($l) } } else { $u.Add('(keine)') }

    $u.Add(''); $u.Add('## Bleibt / Owner klärt (aus dem Stand)')
    if ($standKeep.Count) { foreach ($l in $standKeep) { $u.Add($l) } } else { $u.Add('(keine)') }

    $u.Add(''); $u.Add("## Geschützte Zweige (aus $SprintCloseProtectedRel)")
    $protected = Read-SprintCloseProtected $main
    if ($null -eq $protected) { $u.Add('Liste fehlt, ist leer oder nicht lesbar: Das Aufräumen behält alles, bis sie da ist.') }
    elseif (-not $protected.Lines.Count) { $u.Add('(keine)') }
    else { foreach ($l in $protected.Lines) { $u.Add($l) } }

    foreach ($head in $SprintCloseHandoverSections) {
        $part = @(Get-SprintCloseSection $info.Text $head)
        if (-not $part.Count -and -not @($info.Text -split "\r?\n" | Where-Object { $_.StartsWith($head, [StringComparison]::Ordinal) }).Count) { continue }
        $u.Add(''); $u.Add("$head (aus dem Stand)")
        if ($part.Count) { foreach ($l in $part) { $u.Add($l) } } else { $u.Add('(kein Eintrag im Stand)') }
    }

    $target = Join-Path (Get-SprintDir $main) 'handover.md'
    Write-SprintFile $target (($u -join "`n") + "`n")
    $null = Copy-SprintCloseArchiveFile $target (Join-Path $dir 'handover.md')
    $lines.Add("Übergabe-Datei: $target")
    return (& $done $code)
}
