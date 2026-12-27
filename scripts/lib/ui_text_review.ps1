#Requires -Version 7.6
# ui_text_review.ps1 -- Laien-Pruefung von Nutzer-Texten (Skill /clarify, preview.md): welche Dateien Nutzer-Texte sind,
# was sich zwischen zwei Staenden daran aendert, und ob ein Push von Laien-Pruefstempeln gedeckt ist.
# Nutzer laden: scripts/ui_text_review_stamp.ps1 (Stempel), scripts/dev/build_text_review.ps1 (Text-Vorschau),
# scripts/privacy_outgoing.ps1 -Check (Sperre vor jedem Push). Test: scripts/dev/ui_text_review_stamp_test.ps1.
#
# Nutzer-Texte = der Textkatalog (feste Nutzertexte stehen nur dort, ui_literal_lint; auch die Mini-App liest ihn), die
# Vorlagen der Bild-Karten (ohne die erzeugten Farben tokens.mjs und die Beispieldaten) und die Text-Dateien der Oberflaechen von
# Mini-App, Wizard und Desktop-App (html/js/json/md/txt, ohne Stile und Bilder: die prueft die Owner-Abnahme) und die
# Terminal-Meldungen der Installations-Skripte (provisioning/lib/*.sh; die Vorschau zeigt den ganzen Diff, auch Code-Zeilen, die
# Laien-Pruefung liest nur die Meldungen). Doku-Dateien haben ihren eigenen Ablauf in /clarify, preview.md.
# Stempel: .local/ui_text_review_stamps/<commit>.json im Haupt-Checkout, {commit, base, ...}. Ein Stempel deckt jeden Commit X mit
# base < X <= commit. Merge-Commits zaehlen nur, wenn ihr kombinierter Diff (--cc, also eine Konflikt-Aufloesung) Nutzer-Texte aendert.

function Test-UiTextPath([string]$Path) {
    if ($Path -match '^packages/[^/]+/locales/[^/]+\.json$') { return $true }
    if (Test-UiTextSurfaceFile $Path) { return $true }
    return $Path -match '^packages/core/build/cards/' -and $Path -notmatch '^packages/core/build/cards/(tokens\.mjs$|examples/)'
}

# Text-Dateien der Oberflaechen Mini-App, Wizard, Desktop-App; die Vorschau zeigt ihren Diff (kein Schluessel-Katalog).
function Test-UiTextSurfaceFile([string]$Path) {
    if ($Path -notmatch '\.(html|js|mjs|json|md|txt|sh)$') { return $false }
    return ($Path -match '^packages/[^/]+/build/app/' -or $Path -match '^provisioning/wizard/(ui/|flow\.js$)' -or $Path -match '^provisioning/desktop/ui/' -or $Path -match '^provisioning/lib/[^/]+\.sh$')
}

function Get-UiTextStampDir([string]$MainRoot) { Join-Path $MainRoot '.local\ui_text_review_stamps' }

# Wirft bei git-Fehler: eine leere Ausgabe hiesse sonst "keine Text-Aenderung" und der Push waere frei. -AllowFail nur dort,
# wo Scheitern eine Antwort ist (Datei fehlt im Stand, kein gemeinsamer Vorfahre).
function Invoke-UiTextGit([string]$RepoRoot, [string[]]$GitArgs, [switch]$AllowFail) {
    $out = @(& git -C $RepoRoot -c core.quotepath=off @GitArgs 2> $null)
    if ($LASTEXITCODE -ne 0 -and -not $AllowFail) { throw "Laien-Pruefung: git $($GitArgs[0]) nicht lesbar (Exit $LASTEXITCODE): $($GitArgs -join ' ')" }
    $out
}

# $true, wenn $A Vorfahre von $B ist oder gleich.
function Test-UiTextAncestor([string]$RepoRoot, [string]$A, [string]$B) {
    & git -C $RepoRoot merge-base --is-ancestor $A $B 2> $null
    return $LASTEXITCODE -eq 0
}

function Read-UiTextStamps([string]$MainRoot) {
    $u8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-UiTextStampDir $MainRoot) -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try { $s = [System.IO.File]::ReadAllText($f.FullName, $u8) | ConvertFrom-Json } catch { continue }
        if ($s.commit -match '^[0-9a-f]{40}$' -and $s.base -match '^[0-9a-f]{40}$') { $s }
    }
}

# Ausgangsstand der Pruefung fuer $Head: der juengste gestempelte Vorfahre (die Pruefung setzt dort fort), sonst der Abzweig vom
# veroeffentlichten main (origin/main zuerst: ein lokal schon vorgespultes main enthielte die ungepruefften Commits selbst).
# So muss ein Bericht genau die Text-Aenderungen seit dem letzten Stempel abdecken, nie weniger.
function Get-UiTextReviewBase([string]$RepoRoot, [string]$MainRoot, [string]$Head) {
    $best = $null
    foreach ($s in @(Read-UiTextStamps $MainRoot)) {
        if ($s.commit -eq $Head -or -not (Test-UiTextAncestor $RepoRoot $s.commit $Head) -or -not (Test-UiTextStampValid $RepoRoot $MainRoot $s)) { continue }
        if (-not $best -or (Test-UiTextAncestor $RepoRoot $best $s.commit)) { $best = $s.commit }
    }
    if ($best) { return $best }
    foreach ($ref in 'origin/main', 'main') {
        $mb = [string](@(Invoke-UiTextGit $RepoRoot @('merge-base', $Head, $ref) -AllowFail) | Select-Object -First 1)
        if ($mb) { return $mb.Trim() }
    }
    throw "Kein Ausgangsstand fuer $Head (weder Stempel noch main)."
}

function Get-UiTextJsonMap([string]$RepoRoot, [string]$Rev, [string]$Path) {
    $map = [ordered]@{}
    $raw = (Invoke-UiTextGit $RepoRoot @('show', "${Rev}:$Path") -AllowFail) -join "`n"
    if (-not $raw.Trim()) { return $map }
    foreach ($p in ($raw | ConvertFrom-Json).PSObject.Properties) { $map[$p.Name] = [string]$p.Value }
    return $map
}

# Ordinal sortiert und ohne Doppel. Sort-Object vergleicht kulturabhaengig (Windows, Linux-Runner und Spracheinstellung ordnen "a-b"/"ab"/"aB" und
# "en-GB"/"en" verschieden), der Fingerabdruck haengt aber an der Reihenfolge.
function Get-UiTextOrdinalSorted([string[]]$Items) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($i in $Items) { if ($null -ne $i) { [void]$set.Add($i) } }
    $arr = [string[]]@($set)
    [Array]::Sort($arr, [System.StringComparer]::Ordinal)
    $arr
}

# Aenderungen an Nutzer-Texten zwischen $Base und $Head: je deutscher Katalog-Schluessel {file, key, before, after}, jede andere
# Datei (andere Sprachen, Karten-Vorlagen) nur als Pfad in files. Reihenfolge ordinal (Datei, Schluessel): Vorschau und Stempel laufen
# oft unter verschiedenen PowerShell-Versionen und muessen denselben Fingerabdruck rechnen.
function Get-UiTextChanges([string]$RepoRoot, [string]$Base, [string]$Head) {
    $files = @(Get-UiTextOrdinalSorted @(Invoke-UiTextGit $RepoRoot @('diff', '--name-only', '--no-renames', $Base, $Head) | Where-Object { Test-UiTextPath $_ }))
    $keys = @(); $other = @()
    foreach ($f in $files) {
        if ($f -notmatch '/locales/de\.json$') { $other += $f; continue }
        $a = Get-UiTextJsonMap $RepoRoot $Base $f
        $b = Get-UiTextJsonMap $RepoRoot $Head $f
        foreach ($k in @(Get-UiTextOrdinalSorted (@($a.Keys) + @($b.Keys)))) {
            $before = if ($a.Contains($k)) { $a[$k] } else { $null }
            $after = if ($b.Contains($k)) { $b[$k] } else { $null }
            if ($before -cne $after) { $keys += [pscustomobject]@{ file = $f; key = $k; before = $before; after = $after } }
        }
    }
    [pscustomobject]@{ keys = $keys; files = $other }
}

# Fingerabdruck einer Aenderungsmenge; Text-Vorschau und Stempel muessen denselben haben.
function Get-UiTextChangesHash($Changes) {
    # Eigene Form statt ConvertTo-Json: Hashtables ordnet pwsh je Prozess zufaellig;
    # Vorschau und Stempel liefen dann unter verschiedenen Fingerabdruecken. Steuerzeichen trennen, [char]0 steht fuer "fehlt".
    $rec = @($Changes.keys | ForEach-Object {
            (@($_.file, $_.key, $_.before, $_.after) | ForEach-Object { if ($null -eq $_) { [string][char]0 } else { $_ } }) -join [char]0x1f
        }) + @($Changes.files | ForEach-Object { "file$([char]0x1f)$_" })
    $canon = $rec -join [char]0x1e
    $sha = [System.Security.Cryptography.SHA256]::Create()
    -join ($sha.ComputeHash((New-Object System.Text.UTF8Encoding($false)).GetBytes($canon)) | ForEach-Object { $_.ToString('x2') })
}

# Commits eines Bereichs ($Revs wie fuer git rev-list, z. B. "<tip> --not --remotes=origin" oder "base..head"), die Nutzer-Texte
# aendern (volle Hashes). Bereich statt Hash-Liste: Sammel-Pushes tragen Hunderte Commits, als Argumente stiesse das an die
# Windows-Grenze von 32K Zeichen, und ueber stdin haengt PowerShell ein Zeilenende an jeden Hash. --cc: bei Merges nur Konflikt-Aufloesungen.
function Get-UiTextCommits([string]$RepoRoot, [string[]]$Revs) {
    $withText = @(); $cur = $null
    foreach ($line in @(Invoke-UiTextGit $RepoRoot (@('log', '--cc', '--format=@%H', '--name-only') + $Revs))) {
        if ($line -match '^@([0-9a-f]{40})$') { $cur = $Matches[1] }
        elseif ($cur -and (Test-UiTextPath $line) -and $withText -notcontains $cur) { $withText += $cur }
    }
    $withText
}

# Meldungszeilen eines Berichts des Pruef-Agenten. Erkennungszeichen ist das feste Ende "Sicherheit: hoch|mittel|niedrig"
# (Format: .claude/agents/reviewer.md, Antwort), nicht der Zeilenanfang: Der Agent beginnt Meldungen nicht immer mit "Regel".
function Get-UiTextReportFindings([string[]]$Lines) {
    @($Lines | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^Regel\b' -or $_ -match 'Sicherheit:\s*(hoch|mittel|niedrig)\b' })
}

# Grund, warum ein Bericht des Pruef-Agenten (Zeilen) noch keinen Stempel traegt; '' = vollstaendig. Format: .claude/agents/reviewer.md, Antwort.
function Get-UiTextReportProblem([string[]]$Lines) {
    $lines = @($Lines | ForEach-Object { $_.Trim() })
    if (-not ($lines | Where-Object { $_ -match '^Gepr(ü|ue)ft:' })) { return "ohne Zeile 'Geprueft:' (Ausgabe des Pruef-Agenten)" }
    $findings = @(Get-UiTextReportFindings $lines)
    if ($findings.Count -eq 0 -and -not ($lines -contains 'Keine Meldung.')) { return "ohne Meldungen und ohne 'Keine Meldung.'" }
    $open = @($findings | Where-Object { $_ -notmatch '(→|->)\s*(behoben|begr(ü|ue)ndet:\s*\S.*)$' })
    if ($open.Count -gt 0) { return "$($open.Count) Meldung(en) ohne '-> behoben' oder '-> begruendet: <Grund>'" }
    return ''
}

# Grund, warum die fertigen Nachrichten (nachrichten.md, Vorlage: scripts/dev/build_text_review.ps1) noch keinen Stempel tragen; '' = gut.
# Einzelne Saetze koennen verstaendlich sein und die ganze Karte trotzdem nicht: Deshalb steht jeder geaenderte Text in mindestens einer
# Nachricht, so wie sie im Chat ankommt, oder unter "Ohne Nachricht" mit Grund, und der Leser ohne Projektwissen erzaehlt jede Nachricht nach.
function Get-UiTextMessagesProblem([string]$Messages, $Changes, [string[]]$ReportLines) {
    if ($Messages -match '<ausfuellen') { return 'nachrichten.md hat offene Felder (<ausfuellen>)' }
    $parts = [regex]::Split($Messages, '(?m)^## Ohne Nachricht\s*$')
    $shown = @()
    foreach ($b in [regex]::Matches($parts[0], '(?ms)^## (Nachricht \d+)\b.*?(?=^## |\z)')) {
        $name = $b.Groups[1].Value
        $m = [regex]::Match($b.Value, '<!-- texte: (.*?) -->')
        if ($m.Success) { $shown += @($m.Groups[1].Value -split '[,\s]+' | Where-Object { $_ }) }
        if ($b.Value -notmatch '(?m)^Vorher: \S') { return "$name ohne Zeile 'Vorher: <was davor geschah>'" }
        $body = ($b.Value -replace '(?m)^## .*$', '' -replace '<!--.*?-->', '' -replace '(?m)^Vorher: .*$', '').Trim()
        if (-not $body) { return "$name ohne Text der Nachricht" }
        if ($b.Value -match '\{[a-z_]+\}') { return "$name zeigt den Platzhalter $($Matches[0]) statt eines Beispielwerts" }
        if (@($ReportLines | Where-Object { $_ -match "^\W*$name\W*:\s*\S" }).Count -eq 0) { return "bericht.md ohne Zeile '${name}: <was der Leser ohne Projektwissen verstanden hat>'" }
    }
    $excused = @()
    if ($parts.Count -gt 1) { $excused = @([regex]::Matches($parts[1], '(?m)^- (\S+):[ \t]*\S') | ForEach-Object { $_.Groups[1].Value }) }
    $open = @($Changes.keys | Where-Object { $null -ne $_.after -and $shown -cnotcontains $_.key -and $excused -cnotcontains $_.key } | ForEach-Object { $_.key })
    if ($open.Count -gt 0) { return "$($open.Count) geaenderte Texte in keiner fertigen Nachricht und ohne Grund: $(@($open | Select-Object -First 5) -join ', ')" }
    return ''
}

function Get-UiTextFileHash([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    -join ($sha.ComputeHash([System.IO.File]::ReadAllBytes($Path)) | ForEach-Object { $_.ToString('x2') })
}

# Ein Stempel zaehlt nur, wenn er nachrechenbar ist: Der Fingerabdruck passt zur echten Text-Aenderung base..commit, und der
# mitgespeicherte Bericht <commit>.report.md passt zum Hash und ist vollstaendig. Eine von Hand angelegte Datei deckt so nichts.
# Schreibschutz des Ordners: dev_cycle_guard (wie bei den Datenschutz-Stempeln).
function Test-UiTextStampValid([string]$RepoRoot, [string]$MainRoot, $Stamp) {
    try { $changes = Get-UiTextChanges $RepoRoot $Stamp.base $Stamp.commit } catch { return $false }
    if ($Stamp.PSObject.Properties['net_unchanged'] -and $Stamp.net_unchanged -eq $true) { return $changes.keys.Count -eq 0 -and $changes.files.Count -eq 0 }
    if ([string]$Stamp.changes_sha256 -ne (Get-UiTextChangesHash $changes)) { return $false }
    $report = Join-Path (Get-UiTextStampDir $MainRoot) "$($Stamp.commit).report.md"
    if (-not (Test-Path -LiteralPath $report) -or [string]$Stamp.report_sha256 -ne (Get-UiTextFileHash $report)) { return $false }
    return (Get-UiTextReportProblem @([System.IO.File]::ReadAllLines($report, (New-Object System.Text.UTF8Encoding($false))))) -eq ''
}

# Ausgehende Commits mit Nutzer-Texten, die kein gueltiger Stempel deckt (kurze Hashes). Leer = frei.
function Get-UiTextUncovered([string]$RepoRoot, [string]$MainRoot, [string[]]$Revs, [string]$Tip) {
    $withText = @(Get-UiTextCommits $RepoRoot $Revs)
    if ($withText.Count -eq 0) { return }
    $stamps = @(Read-UiTextStamps $MainRoot | Where-Object { (Test-UiTextAncestor $RepoRoot $_.commit $Tip) -and (Test-UiTextStampValid $RepoRoot $MainRoot $_) })
    foreach ($c in $withText) {
        $covered = $false
        foreach ($s in $stamps) {
            if ((Test-UiTextAncestor $RepoRoot $c $s.commit) -and -not (Test-UiTextAncestor $RepoRoot $c $s.base)) { $covered = $true; break }
        }
        if (-not $covered) { $c.Substring(0, 8) }
    }
}
