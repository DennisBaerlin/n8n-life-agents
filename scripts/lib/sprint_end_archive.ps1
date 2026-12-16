#Requires -Version 7.6
# sprint_end_archive.ps1 -- Stand, Tagebuch, Register und Plaene eines Sprints ins Archiv (.local/sprint-archive/<sprint>/) und
# daraus die Uebergabe-Datei (.claude/sprint/handover.md). Kopiert nur: nichts wird verschoben, geloescht oder im Archiv ueberschrieben;
# eine geaenderte Quelle bekommt eine weitere Kopie (~2, ~3). Das Tagebuch laeuft als eine Datei ueber alle Sprints weiter, den Stand
# schreibt die naechste Sprint-Leitung neu. Alles bleibt ausserhalb des Repos. Dot-sourcen; Einstieg scripts/dev/sprint_end_archive.ps1.
. (Join-Path $PSScriptRoot 'sprint_end_common.ps1')
. (Join-Path $PSScriptRoot 'journal.ps1')   # Test-Journal

# Abschnitte des Stands, die in die Uebergabe gehen, sofern der Stand sie hat (Anfang der Ueberschrift).
$SprintCloseHandoverSections = '## Sperren', '## Merge-Reihenfolge', '## Owner-Freigaben', '## Wartet auf den Owner'
$SprintCloseOwnerQuestions = '## Offene Fragen an den Owner'

# Ohne diese drei Teile des Sprints keine Uebergabe (Datei im Archiv, Befehl, der sie anlegt).
$SprintCloseRequiredParts = [ordered]@{
    'numbers.txt' = '.\scripts\dev\sprint_end_numbers.ps1 -Record'
    'compare.txt' = '.\scripts\dev\sprint_end_compare.ps1 -Record'
    'cleanup.txt' = '.\scripts\dev\sprint_end_cleanup_card.ps1'
}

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

# Massstab der Reihenfolge: die letzte Zeile Einspielen dieses Sprints im Tagebuch; ohne sie $null. -> @{ At (UTC); Source }.
function Get-SprintCloseLastMerge([string]$Main, [string]$Sprint) {
    $last = @(Get-SprintCloseDiary $Main | Where-Object { $_.Art -ceq 'Einspielen' -and $_.Bezug.StartsWith("$Sprint-", [StringComparison]::OrdinalIgnoreCase) } | Sort-Object At | Select-Object -Last 1)
    if ($last.Count) { return [pscustomobject]@{ At = $last[0].At; Source = 'letzten Einspielen im Tagebuch' } }
    return $null
}

# -> @{ Code; Lines }. Code 0 = fertig; 1 = Tagebuch fehlerhaft, nichts archiviert; 2 = Stand, beide Tagebuecher oder Backlog fehlen,
# oder Zahlen, Vergleich bzw. Aufraeum-Liste fehlen im Archiv oder sind dort nur aelter als das letzte Einspielen (Massstab oben;
# dann ist kopiert, aber keine Uebergabe geschrieben).
function Invoke-SprintCloseArchive {
    param([string]$MainRoot, [string]$Sprint, [string]$BacklogFile)
    $main = Get-SprintMainRoot $MainRoot
    $lines = [System.Collections.Generic.List[string]]::new()
    $done = { param($Code) return [pscustomobject]@{ Code = $Code; Lines = $lines.ToArray() } }
    $standFile = Get-SprintCloseStandFile $main ''
    if (-not [System.IO.File]::Exists($standFile)) { $lines.Add("Stand fehlt: $standFile"); return (& $done 2) }
    $info = Get-SprintCloseInfo $main $standFile $Sprint

    $diary = Get-JournalPath $main
    $journal = Join-Path $main '.claude\plans\leitung-journal.md'
    $hasDiary = [System.IO.File]::Exists($diary)
    if ($hasDiary) {
        $check = Test-Journal $main
        if ($check.Findings.Count) {
            $lines.Add('Tagebuch fehlerhaft, nichts archiviert (scripts/dev/journal_check.ps1):')
            foreach ($f in $check.Findings) { $lines.Add("  Zeile $($f.Line): $($f.Kind) $($f.Name)") }
            return (& $done 1)
        }
    } elseif (-not [System.IO.File]::Exists($journal)) { $lines.Add('Weder das neue noch das alte Tagebuch ist da; nichts archiviert.'); return (& $done 2) }
    else { $lines.Add('Das neue Tagebuch fehlt (bis G1 normal): archiviert wird das alte.') }

    $dir = Get-SprintCloseArchiveDir $main $info.Name
    $plans = Join-Path $main ".claude\plans\$($info.Name)"
    $sources = [ordered]@{ 'leitung-stand.md' = $standFile; 'tagebuch.md' = $diary; 'leitung-journal.md' = $journal; 'register.json' = (Get-SprintRegisterPath $main $info.Name) }
    if ([System.IO.Directory]::Exists($plans)) {
        foreach ($f in [System.IO.Directory]::GetFiles($plans, '*', [System.IO.SearchOption]::AllDirectories)) {
            $sources["plans\$([System.IO.Path]::GetRelativePath($plans, $f))"] = $f
        }
    }
    $copies = @{}
    foreach ($name in $sources.Keys) {
        if ([System.IO.File]::Exists($sources[$name])) { $copies[$name] = Copy-SprintCloseArchiveFile $sources[$name] (Join-Path $dir $name) }
    }
    $lines.Add("Archiv: $dir ($($copies.Count) Datei(en))")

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

    $code = 0
    $u = [System.Collections.Generic.List[string]]::new()
    $u.Add("# Übergabe nach Sprint $($info.Name.ToUpperInvariant())")
    $u.Add('')
    $u.Add("Geschrieben am $((Get-Date).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)); Sprint-Start $(if ($info.Start) { $info.Start.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) } else { 'unbekannt' }).")
    $u.Add("Archiv: $dir")
    $u.Add("Stand (Kopie): $($copies['leitung-stand.md']). Die neue Sprint-Leitung schreibt den Stand neu.")
    $u.Add($(if ($hasDiary) { "Tagebuch: läuft als eine Datei weiter (Kopie: $($copies['tagebuch.md']))." } else { "Altes Tagebuch (Kopie): $($copies['leitung-journal.md'])." }))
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
    $open = @((Read-SprintRegister $main $info.Name).pakete | Where-Object { $_ -and $_.state -ne 'fertig' })
    if (-not [System.IO.File]::Exists($sources['register.json'])) { $u.Add('kein Register für diesen Sprint') }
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
    $keep = @($info.Text -split "\r?\n" | Where-Object { $l = $_; @($SprintCloseKeepMarks | Where-Object { $l -match $_ }).Count })
    if ($keep.Count) { foreach ($l in $keep) { $u.Add($l) } } else { $u.Add('(keine)') }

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
