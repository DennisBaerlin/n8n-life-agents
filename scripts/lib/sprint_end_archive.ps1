#Requires -Version 7.6
# sprint_end_archive.ps1 -- Stand, Tagebuch, Register und Plaene eines Sprints ins Archiv (.local/sprint-archive/<sprint>/) und
# daraus die Uebergabe-Datei (.claude/sprint/handover.md). Kopiert nur: nichts wird verschoben, geloescht oder im Archiv ueberschrieben;
# eine geaenderte Quelle bekommt eine weitere Kopie (~2, ~3). Das Tagebuch laeuft als eine Datei ueber alle Sprints weiter, den Stand
# schreibt die naechste Sprint-Leitung neu. Alles bleibt ausserhalb des Repos. Dot-sourcen; Einstieg scripts/dev/sprint_end_archive.ps1.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
. (Join-Path $PSScriptRoot 'sprint_end_common.ps1')
. (Join-Path $PSScriptRoot 'journal.ps1')   # Test-Journal

# Abschnitte des Stands, die in die Uebergabe gehen (Anfang der Ueberschrift). Die der alten Form nur, wenn der Stand sie hat.
$SprintCloseHandoverSections = '## Sperren', '## Merge-Reihenfolge', '## Owner-Freigaben', '## Wartet auf den Owner'
$SprintCloseOwnerQuestions = '## Offene Fragen an den Owner'
# Eine Zeile mit dieser Marke schuetzt beim Aufraeumen (Test-SprintEndMark), gleich in welchem Abschnitt; die neue Leitung schreibt den
# Stand neu, darum muss jede solche Zeile in die Uebergabe.
$SprintCloseKeepMarks = 'bleibt:', 'Owner klärt:'

# Kopie nach $Destination; weicht die juengste vorhandene Kopie ab, unter dem naechsten freien Namen. -> Pfad der Kopie mit gleichem Inhalt.
# Zaehler mit ~: Ein Plan darf selbst auf -2 enden.
function Copy-SprintCloseArchiveFile([string]$Source, [string]$Destination) {
    $hash = (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash
    $dir = Split-Path $Destination -Parent
    [System.IO.Directory]::CreateDirectory($dir) | Out-Null
    $base = [System.IO.Path]::GetFileNameWithoutExtension($Destination); $ext = [System.IO.Path]::GetExtension($Destination)
    $last = $null
    for ($i = 1; ; $i++) {
        $file = if ($i -eq 1) { $Destination } else { Join-Path $dir "$base~$i$ext" }
        if (-not [System.IO.File]::Exists($file)) { break }
        $last = $file
    }
    if ($last -and (Get-FileHash -LiteralPath $last -Algorithm SHA256).Hash -ceq $hash) { return $last }
    [System.IO.File]::Copy($Source, $file)
    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -cne $hash) { throw "Kopie weicht ab: $file" }
    return $file
}

function Get-SprintCloseSection([string]$Text, [string]$Heading) {
    $inside = $false
    foreach ($l in ($Text -split "\r?\n")) {
        if ($l -match '^## ') { $inside = $l.StartsWith($Heading, [StringComparison]::Ordinal); continue }
        if ($inside -and $l.Trim()) { $l }
    }
}

# Offene Funde (ohne Storys), eilige zuerst, dann die aeltesten.
function Get-SprintCloseFindingLines([string]$BacklogFile, [datetime]$Today) {
    foreach ($e in @(Read-BacklogEntries $BacklogFile | Where-Object { $_.Art -ceq 'Fund' } | Sort-Object @{ e = { [int](-not $_.Urgent) } }, Date)) {
        $day = [datetime]::MinValue
        $age = if ([datetime]::TryParseExact($e.Date, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, 'None', [ref]$day)) { "$(($Today - $day).Days) Tage" } else { 'Alter unbekannt' }
        "$($e.Line) (seit $age)"
    }
}

# -> @{ Code; Lines }. Code 0 = fertig; 1 = Tagebuch fehlerhaft, nichts archiviert; 2 = Stand, beide Tagebuecher oder Backlog fehlen.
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

    $code = 0
    $u = [System.Collections.Generic.List[string]]::new()
    $u.Add("# Übergabe nach Sprint $($info.Name.ToUpperInvariant())")
    $u.Add('')
    $u.Add("Geschrieben am $((Get-Date).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)); Sprint-Start $(if ($info.Start) { $info.Start.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) } else { 'unbekannt' }).")
    $u.Add("Archiv: $dir")
    $u.Add("Stand (Kopie): $($copies['leitung-stand.md']). Die neue Sprint-Leitung schreibt den Stand neu.")
    $u.Add($(if ($hasDiary) { "Tagebuch: läuft als eine Datei weiter (Kopie: $($copies['tagebuch.md']))." } else { "Altes Tagebuch (Kopie): $($copies['leitung-journal.md'])." }))

    $u.Add(''); $u.Add('## Zahlen')
    $numbers = Join-Path $dir 'numbers.txt'
    if ([System.IO.File]::Exists($numbers)) { foreach ($l in ((Read-SprintText $numbers) -split "\r?\n")) { if ($l.Trim()) { $u.Add($l) } } }
    else { $u.Add('nicht gemessen') }

    $u.Add(''); $u.Add('## Offene Funde')
    if (-not $BacklogFile) { $BacklogFile = Join-Path $main '.local\BACKLOG.md' }
    try { foreach ($l in @(Get-SprintCloseFindingLines $BacklogFile (Get-Date).Date)) { $u.Add($l) } }
    catch { $u.Add("Backlog nicht lesbar: $($_.Exception.Message)"); $lines.Add('Backlog nicht lesbar.'); $code = 2 }

    $u.Add(''); $u.Add('## Offene Arbeitspakete')
    $open = @((Read-SprintRegister $main $info.Name).pakete | Where-Object { $_ -and $_.state -ne 'fertig' })
    if (-not [System.IO.File]::Exists($sources['register.json'])) { $u.Add('kein Register für diesen Sprint') }
    elseif (-not $open.Count) { $u.Add('keine') }
    foreach ($p in $open) { $u.Add("- $($info.Name)-$($p.paket): $($p.state)") }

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
