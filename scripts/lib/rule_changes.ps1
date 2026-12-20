#Requires -Version 7.6
# rule_changes.ps1 -- Rechnung hinter dem Check "rule-changes" einer Anfrage auf main (.github/workflows/rules.yml): welche geaenderten Dateien
# zur geschuetzten Zone gehoeren, welche zu den Grenz-Dateien und welche zum Wissen (config/process.json, protected_zone, limit_files und knowledge), mit den geaenderten Zeilen
# je Datei. Laeuft im Job "rule-changes" unter pull_request_target, nur aus dem Stand von main: Skript, Zonen-Liste und Ablauf-Datei sind
# die des Hauptstands, von der Anfrage wird nur gelesen (git fetch, git diff ohne externe Diff-Programme und ohne textconv), nie Code
# ausgefuehrt. Der Job ist selbst der Check; das Skript schreibt Titel und Liste per PATCH in dessen eigenen Check-Run und in die
# Job-Zusammenfassung, den Titel dazu als Annotation an den Lauf. Dot-sourcen. Test: scripts/dev/rule_changes_test.ps1 (ohne Netz); Invoke-RuleWorkflow ist der Einstieg fuer den
# Ablauf, Invoke-RuleCheck rechnet und schreibt.
. (Join-Path $PSScriptRoot 'process.ps1')
. (Join-Path $PSScriptRoot 'git_names.ps1')   # Get-GitDiffNameBytes, ConvertFrom-RuleNameList

# 'zone' | 'limit' | 'knowledge' | $null. Zone geht vor, dann Grenz-Dateien (die Unter-CLAUDE.md sind beides, bis ihr backlog-Ausloeser in config/process.json
# erfuellt ist). Ein Pfad, den Test-ProtectedPath nicht lesen kann (Punkt oder Leerzeichen am Ende, Doppelpunkt), zaehlt als Zone:
# im Zweifel sichtbar.
function Get-RuleChangeClass([string]$Path, $Def) {
    $p = $Path -replace '\\', '/'
    $zone = try { Test-ProtectedPath $p $Def } catch { $true }
    if ($zone) { return 'zone' }
    foreach ($g in @(Get-LimitFiles $Def)) { if ($p -match (ConvertTo-CiGlobRegex $g)) { return 'limit' } }
    foreach ($g in @($Def.knowledge | Where-Object { $_ })) { if ($p -match (ConvertTo-CiGlobRegex $g)) { return 'knowledge' } }
    return $null
}

# Zeilen mit + oder - davor aus den Bytes von `git diff -U0` einer Datei, ohne die Kopfzeilen vor dem ersten @@ (eine geloeschte Zeile
# "-- x" steht im Abschnitt als "--- x"); Zeilen enden nur an \n. Gesucht wird in Latin-1 (ein Zeichen je Byte, Stelle = Byte-Stelle)
# per .NET-Regex, ohne PowerShell-Schritt je Zeile (Job-Zeitlimit 5 Min). Gelesen werden nur Zeilen, die der Bericht zeigen kann: die
# ersten $MaxLines, solange $Budget.Chars (Zeichen-Grenze des ganzen Textes, Dateien in Bericht-Reihenfolge) nicht verbraucht ist;
# eine gezeigte Zeile ist mindestens so lang wie ihr Anteil, spaetere fallen also unter die Kuerzung. Die uebrigen Eintraege bleiben
# $null und zaehlen nur ("and N more lines"); Get-RuleChangeReport bricht ab, wenn eine davon vor der Kuerzung stuende.
# Mehrere Abschnitte derselben Datei (Wechsel Datei <-> Link: loeschen, dann neu anlegen) zaehlen alle, ihre Kopfzeilen ("--- a/x",
# "+++ /dev/null") nicht. Im Abschnitt beginnt keine Zeile mit "diff", -U0 hat keine Kontextzeilen.
function Get-RuleDiffLines {
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes, [Parameter(Mandatory)][int]$MaxLines, [Parameter(Mandatory)][hashtable]$Budget)
    $text = [System.Text.Encoding]::Latin1.GetString($Bytes)
    $h = if ($text.StartsWith('@@', [StringComparison]::Ordinal)) { 0 } else { $text.IndexOf("`n@@", [StringComparison]::Ordinal) }
    if ($h -lt 0) { return , [string[]]@() }
    $rx = [regex]::new('(?m)^[+-][^\n]*'); $body = $text.Substring($h)
    $heads = [System.Collections.Generic.List[int[]]]::new(); $p = 0; $skip = 0
    while (($d = $body.IndexOf("`ndiff --git ", $p, [StringComparison]::Ordinal)) -ge 0) {
        $e = $body.IndexOf("`n@@", $d + 1, [StringComparison]::Ordinal); if ($e -lt 0) { $e = $body.Length }
        $heads.Add([int[]]@($d, $e)); $skip += $rx.Count($body.Substring($d, $e - $d)); $p = $e
    }
    $out = [string[]]::new($rx.Count($body) - $skip)
    $m = $rx.Match($body); $k = 0
    while ($m.Success -and $k -lt $MaxLines -and $Budget.Chars -gt 0) {
        $inHead = $false; foreach ($r in $heads) { if ($m.Index -ge $r[0] -and $m.Index -lt $r[1]) { $inHead = $true } }
        if (-not $inHead) {
            $out[$k] = ConvertFrom-RuleLineBytes $Bytes ($h + $m.Index) $m.Length
            $Budget.Chars -= [Math]::Min($out[$k].Length, 2000) + 1
            $k++
        }
        $m = $m.NextMatch()
    }
    return , $out
}

# Geaenderte Dateien fuer $Range, roh per -z ueber --output: Ueber die pwsh-Ausgabe wuerde ein \r im Namen zu einer Teilung, der
# Name kaeme verfaelscht an und zaehlte nicht als Regel-Datei. -> @{ Files (nur gueltiges UTF-8); NotUtf8 (locker gelesen) }
function Get-RuleChangedFiles([string]$Range) {
    $names = ConvertFrom-RuleNameList (Get-GitDiffNameBytes @($Range))
    return [pscustomobject]@{ Files = $names.Ok.ToArray(); NotUtf8 = $names.NotUtf8.ToArray() }
}

# Nur die Abschnitte der Datei $File aus dem Diff ueber ":(literal)$File" ($Paths: --name-only -z derselben Pfadangabe). Der Pfad
# trifft auch den Ordner gleichen Namens (aus der Datei x wird x/..., auch bei einem Unter-Repository x); dessen Dateien stehen in der
# Liste unter eigenem Namen. Gibt es sie, ist x kein Typwechsel mit zwei Abschnitten (x und x/... nie auf derselben Seite), dann
# gehoert zu jedem Abschnitt genau ein Name, gleiche Reihenfolge. Ohne sie sind es die Abschnitte eines Typwechsels von x (Datei <->
# Link), alle fuer x. Ein Ausschluss "x/" in der Pfadangabe naehme ein Unter-Repository x mit.
function Select-RuleOwnSections([byte[]]$Bytes, [string[]]$Paths, [string]$File) {
    if (-not @($Paths | Where-Object { $_.StartsWith("$File/", [StringComparison]::Ordinal) }).Count) { return , $Bytes }
    $sections = Get-RuleDiffSections $Bytes
    if ($Paths.Count -ne $sections.Count) { throw 'Diff sections and names of one rule file do not match' }
    $keep = [System.Collections.Generic.List[byte]]::new()
    for ($i = 0; $i -lt $Paths.Count; $i++) { if ($Paths[$i] -ceq $File) { $keep.AddRange([byte[]]$sections[$i]) } }
    return , $keep.ToArray()
}

# Abschnitte (Bytes) der Ausgabe von git diff; jeder beginnt mit "diff --git " am Zeilenanfang.
function Get-RuleDiffSections([byte[]]$Bytes) {
    $text = [System.Text.Encoding]::Latin1.GetString($Bytes)
    $starts = [System.Collections.Generic.List[int]]::new(); $p = 0
    if ($text.StartsWith('diff --git ', [StringComparison]::Ordinal)) { $starts.Add(0) }
    while (($d = $text.IndexOf("`ndiff --git ", $p, [StringComparison]::Ordinal)) -ge 0) { $starts.Add($d + 1); $p = $d + 1 }
    $parts = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $starts.Count; $i++) {
        $s = $starts[$i]; $e = if ($i + 1 -lt $starts.Count) { $starts[$i + 1] } else { $Bytes.Length }
        $part = [byte[]]::new($e - $s); [Array]::Copy($Bytes, $s, $part, 0, $e - $s); $parts.Add($part)
    }
    return , $parts
}

# Bytes von `git diff -U0` fuer $Range und die Pfadangaben $Spec, ueber --output in die Datei $Out (nicht ueber die pwsh-Ausgabe:
# die teilt auch an einem einzelnen \r).
function Get-RuleFileDiff([string]$Range, [string[]]$Spec, [string]$Out) {
    & git -c core.quotepath=off diff --no-ext-diff --no-textconv --no-renames --no-color -U0 "--output=$Out" $Range -- @Spec
    if ($LASTEXITCODE -ne 0) { throw "git diff -U0 $Range failed for one file" }
    return , [System.IO.File]::ReadAllBytes($Out)
}

# Regel-Dateien in Bericht-Reihenfolge: ohne Doppelte, ordinal sortiert, Zone vor Grenz-Dateien vor Wissen. Namen woertlich wie von git: Sie sind die
# Schluessel der Zeilen (ein \ im Namen ist unter Linux ein Zeichen); nur die Einordnung liest \ als / (im Zweifel Zone). Bericht und
# Invoke-RuleCheck (Zeichen-Grenze beim Lesen) nutzen dieselbe Reihenfolge.
function Get-RuleReportFiles([string[]]$Files, $Def) {
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $list = [string[]]@($Files | Where-Object { $_ } | ForEach-Object { "$_" } | Where-Object { $seen.Add($_) })
    [Array]::Sort($list, [StringComparer]::Ordinal)
    $zone = @(); $limit = @(); $know = @()
    foreach ($f in $list) {
        switch (Get-RuleChangeClass $f $Def) { 'zone' { $zone += $f } 'limit' { $limit += $f } 'knowledge' { $know += $f } }
    }
    return [pscustomobject]@{ Zone = $zone; Limit = $limit; Knowledge = $know }
}

# Geaenderte Zeilen je Datei aus `git diff -U0` mehrerer Dateien (ohne Farbe): Pfad -> Liste der Zeilen mit + oder - davor. Geloeschte
# Dateien stehen unter ihrem alten Pfad; eine Datei ohne Textzeilen (binaer, nur Rechte) steht mit leerer Liste da. Gross/klein zaehlt.
function ConvertFrom-RuleDiff([string[]]$DiffLines) {
    $files = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal); $cur = $null; $old = $null; $inHunk = $false
    foreach ($l in $DiffLines) {
        if ($l -match '^diff --git a/(.+) b/(.+)$') { $cur = $Matches[2]; $old = $Matches[1]; $inHunk = $false; $files[$cur] = [System.Collections.Generic.List[string]]::new(); continue }
        if ($null -eq $cur) { continue }
        if ($l.StartsWith('@@')) { $inHunk = $true; continue }
        if (-not $inHunk) {
            if ($l -eq '+++ /dev/null' -and $old -ne $cur) { $lines = $files[$cur]; $files.Remove($cur); $cur = $old; $files[$cur] = $lines }
            continue
        }
        if ($l -match '^[+-]') { $files[$cur].Add($l) }
    }
    return $files
}

# Bericht fuer den Check: @{ Conclusion; Title; Summary; Text; Zone; Limit; Knowledge }. Immer success (ein Job kennt kein neutral; failure
# setzt nur Invoke-RuleCheck); "changes rules: N files" zaehlt Zone und Grenz-Dateien, sonst "no rule file"; Wissen steht getrennt im Text.
# $Diff: Zeilen von `git diff -U0` oder schon Pfad -> Zeilen.
# Je Datei hoechstens $MaxLines Zeilen, der Text hoechstens $MaxChars Zeichen (GitHub nimmt je Feld 65535).
function Get-RuleChangeReport([string[]]$Files, $Diff, $Def, [int]$MaxLines = 30, [int]$MaxChars = 60000) {
    $diff = if ($Diff -is [System.Collections.IDictionary]) { $Diff } else { ConvertFrom-RuleDiff @($Diff) }
    $rf = Get-RuleReportFiles $Files $Def; $zone = @($rf.Zone); $limit = @($rf.Limit); $know = @($rf.Knowledge)
    # Nicht gelesene Zeile (Get-RuleDiffLines): Merkzeichen, das keine gezeigte Zeile enthalten kann (NUL zeigt sie als \u{0000}).
    $unread = "$([char]0)unread$([char]0)"
    $block = {
        param([string]$Head, [string[]]$List)
        $out = @("## $Head ($($List.Count))", '')
        foreach ($f in $List) {
            # Mit Komma als Ganzes: Die Liste kann Millionen Eintraege haben, ein @() zoege jeden einzeln durch die Pipeline.
            $lines = if ($diff.Contains($f)) { , $diff[$f] } else { , [string[]]@() }
            $out += "### <code>$(ConvertTo-RuleShownName $f)</code>"
            if (-not $lines.Count) { $out += '_no text line (new and empty, binary or mode only)_'; $out += ''; continue }
            $out += '```diff'
            # Ueber den Index, nicht Select-Object -First: das laesst $null-Eintraege still fallen (pwsh 7.6).
            $out += @(for ($i = 0; $i -lt [Math]::Min($MaxLines, $lines.Count); $i++) { if ($null -eq $lines[$i]) { $unread } else { ConvertTo-RuleShownLine $lines[$i] } })
            $out += '```'
            if ($lines.Count -gt $MaxLines) { $out += "_... and $($lines.Count - $MaxLines) more lines_" }
            $out += ''
        }
        return , $out
    }
    $text = @()
    if ($zone.Count) { $text += & $block 'Protected zone' $zone }
    if ($limit.Count) { $text += & $block 'Limits (size ceilings, exception lists)' $limit }
    if ($know.Count) { $text += & $block 'Knowledge' $know }
    $t = ($text -join "`n")
    if ($t.Length -gt $MaxChars) {
        # Schnitt an einer Zeilengrenze (keine halbe Entitaet), ohne angeschnittene Ueberschrift; ein offener diff-Block wird geschlossen,
        # sonst stuende der Hinweis im Code-Block.
        $cut = $t.Substring(0, $MaxChars); $nl = $cut.LastIndexOf("`n"); if ($nl -gt 0) { $cut = $cut.Substring(0, $nl) }
        $keep = [System.Collections.Generic.List[string]]::new([string[]]($cut -split "`n"))
        # Am Ende keine Ueberschrift ohne Eintrag und kein leerer diff-Block.
        while ($keep.Count -and ($keep[$keep.Count - 1] -eq '' -or $keep[$keep.Count - 1].StartsWith('#') -or $keep[$keep.Count - 1] -ceq '```diff')) { $keep.RemoveAt($keep.Count - 1) }
        if ((@($keep | Where-Object { $_ -ceq '```' -or $_ -ceq '```diff' }).Count % 2) -eq 1) { $keep.Add('```') }
        $t = ($keep -join "`n") + "`n`n_List shortened; the full list is in the Files changed tab._"
    }
    if ($t.Contains($unread)) { throw 'An unread rule line would be shown (limits or file order differ between reading and report)' }
    $n = $zone.Count + $limit.Count
    $title = if ($n) { "changes rules: $n $(if ($n -eq 1) { 'file' } else { 'files' })" } else { 'no rule file' }
    $summary = "Protected zone: $($zone.Count) file(s). Limits: $($limit.Count) file(s). Knowledge: $($know.Count) file(s). Computed with the zone list and script from main; no code from the pull request runs."
    return [pscustomobject]@{
        Conclusion = 'success'
        Title = $title; Summary = $summary; Text = $t; Zone = $zone; Limit = $limit; Knowledge = $know
    }
}

# Ein `git fetch` fuer Get-RulePullHead (Standard von -Fetch; im Test ersetzt): $GitArgs = origin plus Kennung oder Refspec.
# -> @{ Ok; Message } mit Exit-Code und der letzten nichtleeren Fehlerzeile von git.
function Invoke-RuleGitFetch([string[]]$GitArgs) {
    $out = @(& git fetch --quiet --no-tags @GitArgs 2>&1 | ForEach-Object { "$_" } | Where-Object { $_.Trim() })
    return [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Message = "exit ${LASTEXITCODE}: $(if ($out.Count) { $out[-1] })" }
}

# Holt den Kopf der Anfrage und stellt fest, dass $HeadSha als Commit vorliegt, sonst wirft es. Erst per Kennung (git fetch origin
# <HeadSha>; die Kennung ist der Inhalt, der Commit kann nicht auf einem anderen Stand stehen), als Rueckfall ueber refs/pull/<n>/head
# mit Vergleich des Verweises gegen $HeadSha: Einmal hat GitHub den Verweis nicht angelegt (Ursache unbekannt); ob es bei einer Fork-Anfrage die
# nackte Kennung herausgibt, ist nicht belegt. Beide Wege zweimal, dazwischen $PauseSeconds Pause. Eine eigene Schleife statt
# Invoke-CiRetry: ci_retry.ps1 traegt auch Docker-Funktionen, ci_hub_lint hielte den Job dann fuer einen Docker-Job. Die Meldung nennt
# je Weg nur Tatsachen (Exit-Code, letzte Fehlerzeile von git als druckbares ASCII, gekuerzt: sie steht in Summary und Log).
function Get-RulePullHead([string]$Number, [string]$HeadSha, [scriptblock]$Fetch, [double]$PauseSeconds = 5) {
    if (-not $Fetch) { $Fetch = { param([string[]]$A) Invoke-RuleGitFetch $A } }
    $why = ''
    for ($try = 1; $try -le 2; $try++) {
        if ($try -gt 1) { Start-Sleep -Milliseconds ([int]($PauseSeconds * 1000)) }
        $why = Get-RulePullHeadOnce $Number $HeadSha $Fetch
        if (-not $why) { return }
    }
    throw "Head of the pull request cannot be fetched ($why). Re-run the check; if that does not help, push a new state."
}

# Ein Durchgang von Get-RulePullHead: leer = Kopf liegt als Commit vor, sonst die Tatsachen je Weg.
function Get-RulePullHeadOnce([string]$Number, [string]$HeadSha, [scriptblock]$Fetch) {
    $fact = { param($Result) $m = ("$($Result.Message)" -replace '[^\x20-\x7E]+', ' ').Trim(); if ($m.Length -gt 200) { $m.Substring(0, 200) + '...' } else { $m } }
    $why = [System.Collections.Generic.List[string]]::new()
    $r = & $Fetch @('origin', $HeadSha)
    if ($r.Ok) {
        $null = & git cat-file -e "$HeadSha^{commit}"
        if ($LASTEXITCODE -eq 0) { return '' }
        $why.Add('by commit id: fetched, but the commit is not present')
    } else { $why.Add("by commit id: $(& $fact $r)") }
    $r = & $Fetch @('origin', "+refs/pull/$Number/head:refs/remotes/pr/head")
    if ($r.Ok) {
        $got = "$(& git rev-parse refs/remotes/pr/head)".Trim()
        if ($got -eq $HeadSha) { return '' }
        $why.Add("via refs/pull/$Number/head: head is now $got instead of $HeadSha (newer state, its own run follows)")
    } else { $why.Add("via refs/pull/$Number/head: $(& $fact $r)") }
    return ($why -join '; ')
}

# Netz- und git-Teil je Anfrage (Aufrufer: Invoke-RuleWorkflow): holt den Kopf der Anfrage, vergleicht ihn mit dem ausgecheckten main
# (merge-base, wie "Files changed") und schreibt Titel, Summary und Liste in den eigenen Check-Run des Jobs ($CheckRunId aus
# job.check_run_id) sowie in die Job-Zusammenfassung ($SummaryFile, GITHUB_STEP_SUMMARY): Die Web-Seiten zeigen die Ausgabe eines
# Job-Check-Runs nicht, die Zusammenfassung steht auf der Lauf-Seite; der Titel geht zusaetzlich als Annotation an den Lauf.
# Ergebnis und Status setzt der Runner, der PATCH nie. failure, wenn Rechnung oder PATCH scheitern oder die Kennung nicht nur
# Ziffern hat (dann ohne Netz-Aufruf: checks: write gilt fuers ganze Repo).
# $Patch(uri, body) ersetzt im Test den Netz-Aufruf.
function Invoke-RuleCheck {
    param([Parameter(Mandatory)][string]$Repo, [string]$Number, [string]$HeadSha, [string]$CheckRunId, [string]$SummaryFile, [string]$Token, [scriptblock]$Patch, [scriptblock]$Fetch, [double]$PauseSeconds = 5)
    try {
        if ($Number -cnotmatch '^[0-9]+\z' -or $HeadSha -cnotmatch '^[0-9a-f]{40}\z') { throw "Pull request $Number / head $HeadSha not readable" }
        Get-RulePullHead $Number $HeadSha $Fetch $PauseSeconds
        $range = "HEAD...$HeadSha"
        $c = Get-RuleChangedFiles $range
        $def = Get-ProcessDef
        # Ein Name ohne gueltiges UTF-8 zaehlt nur, wenn er als Regel-Datei eingeordnet wuerde; dann laut, sonst bliebe er ungezeigt.
        if (@($c.NotUtf8 | Where-Object { Get-RuleChangeClass $_ $def }).Count) { throw 'A changed rule file name is not UTF-8' }
        # Zeilen je Regel-Datei einzeln (Pfad woertlich): kein Zuordnen ueber Kopfzeilen, die git fuer besondere Namen escaped.
        $diff = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
        # Ausgabe ueber --output in eine Datei und nur an \n geteilt: pwsh teilt die Ausgabe nativer Programme auch an einem einzelnen
        # \r, der Rest einer Regel-Zeile fiele dann still weg. Jedes \r bleibt und erscheint als \u{000D}, auch am Zeilenende: Ein
        # Wechsel LF -> CRLF waere sonst ein gleich aussehendes -/+ Paar.
        # Dateien in der Reihenfolge des Berichts: Die Zeichen-Grenze trifft dann dieselben Zeilen wie die Kuerzung im Bericht.
        $maxLines = 30; $maxChars = 60000; $budget = @{ Chars = $maxChars }
        $rf = Get-RuleReportFiles $c.Files $def; $ordered = @($rf.Zone) + @($rf.Limit) + @($rf.Knowledge)
        $out = [System.IO.Path]::GetTempFileName()
        try {
            foreach ($f in $ordered) {
                $bytes = Get-RuleFileDiff $range @(":(literal)$f") $out
                if ([System.Text.Encoding]::Latin1.GetString($bytes).Contains("`ndiff --git ")) {
                    # Reihenfolge der Abschnitte ist gefragt, darum ohne Teilung in gueltig/ungueltig: Locker gelesen genuegt, ein Name
                    # unter $f/ ist nie gleich $f.
                    $names = Get-GitDiffNameBytes @($range, '--', ":(literal)$f")
                    $own = [System.Text.UTF8Encoding]::new($false, $false).GetString($names).Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)
                    $bytes = Select-RuleOwnSections $bytes $own $f
                }
                # Eine geaenderte Datei hat immer mindestens den Kopf "diff --git"; leer heisst, der Name traf nichts (still waere das
                # "keine Textzeile").
                if (-not $bytes.Length) { throw 'git diff shows nothing for one changed rule file (name not matched)' }
                $diff[$f] = Get-RuleDiffLines $bytes $maxLines $budget
            }
        } finally { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
        $r = Get-RuleChangeReport $c.Files $diff $def -MaxLines $maxLines -MaxChars $maxChars
    } catch {
        $r = [pscustomobject]@{ Conclusion = 'failure'; Title = 'computation failed'; Summary = "Could not determine the rule files of the pull request: $($_.Exception.Message)"; Text = '' }
    }
    if ($CheckRunId -cnotmatch '^[0-9]+\z') {
        $r.Conclusion = 'failure'; $r.Title = "check output not written ($($r.Title))"
        $r.Summary = "Check run id '$CheckRunId' not readable (job.check_run_id), check output not written. $($r.Summary)"
    } else {
        $body = @{ name = 'rule-changes'; output = @{ title = $r.Title; summary = $r.Summary; text = $r.Text } } | ConvertTo-Json -Depth 5 -Compress
        if (-not $Patch) {
            $Patch = {
                param($Uri, $Json)
                $null = Invoke-RestMethod -Method Patch -Uri $Uri -Headers (Get-RuleApiHeaders $Token) -Body ([System.Text.Encoding]::UTF8.GetBytes($Json)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 20
            }
        }
        try { $null = & $Patch "https://api.github.com/repos/$Repo/check-runs/$CheckRunId" $body }
        catch { $r.Conclusion = 'failure'; $r.Title = "check output not written ($($r.Title))"; $r.Summary = "Writing the check output failed: $($_.Exception.Message). $($r.Summary)" }
    }
    if ($SummaryFile) {
        $md = "# rule-changes: $($r.Title)`n`n$($r.Summary)`n`n$($r.Text)`n"
        [System.IO.File]::AppendAllText($SummaryFile, $md, [System.Text.UTF8Encoding]::new($false))
    }
    # Titel als Annotation an den Lauf (notice, bei failure error).
    $kind = if ($r.Conclusion -eq 'failure') { 'error' } else { 'notice' }
    Write-Host "::${kind} title=$(ConvertTo-RuleCommandValue $r.Title -Property)::$(ConvertTo-RuleCommandValue $r.Summary)"
    # Summary traegt Fehlertexte (git, API) roh: Ein Zeilenumbruch darin ergaebe eine Zeile mit :: am Anfang, also einen Befehl an den
    # Runner (falscher Hinweis, add-mask). Namen im Text sind kodiert; die Sperre bis zum zufaelligen Token je Lauf haelt beides.
    $stop = [guid]::NewGuid().ToString('N')
    Write-Host "::stop-commands::$stop"
    Write-Host "rule-changes: $($r.Conclusion) - $($r.Title)"
    Write-Host $r.Summary
    # Im Log die Namen lesbar statt als Entitaeten; Unsichtbares bleibt als \u{XXXX} sichtbar.
    if ($r.Text) { Write-Host (@($r.Text -split "`n" | ForEach-Object { if ($_.StartsWith('### <code>')) { [System.Net.WebUtility]::HtmlDecode($_) } else { $_ } }) -join "`n") }
    Write-Host "::${stop}::"
    return $r
}

# Eine Zeile aus $Length Bytes ab $Start. Gueltiges UTF-8 in einem .NET-Aufruf; sonst steht jedes ungueltige Byte einzeln als
# Ersatzzeichen U+DC80..U+DCFF (Verfahren surrogateescape aus PEP 383), das ConvertTo-RuleShownLine als \x{XX} zeigt: Ein lockerer
# Decoder machte daraus U+FFFD (verschiedene Bytes saehen gleich aus), ein strenger verloere die Zeile. Byte fuer Byte (ein
# PowerShell-Schritt je Byte) nur die ersten $MaxBytes; die ergeben mindestens $MaxBytes/3 UTF-16-Einheiten, mehr als die 2000, die
# ConvertTo-RuleShownLine zeigt. Fuer den Rest steht ein Fuellzeichen je Zeichen, das das Byte-Lesen ergaebe (gueltige Folgen per
# Regex in Latin-1 gezaehlt): Er wird nie gezeigt, nur im Kuerzungs-Vermerk gezaehlt.
function ConvertFrom-RuleLineBytes([byte[]]$Bytes, [int]$Start, [int]$Length, [int]$MaxBytes = 8000) {
    $strict = [System.Text.UTF8Encoding]::new($false, $true)
    try { return $strict.GetString($Bytes, $Start, $Length) } catch [System.Text.DecoderFallbackException] { }
    $end = $Start + $Length; $stop = [Math]::Min($end, $Start + $MaxBytes)
    $sb = [System.Text.StringBuilder]::new(); $i = $Start
    while ($i -lt $stop) {
        $n = Get-RuleUtf8Length $Bytes $i $end
        if ($n -eq 0) { $null = $sb.Append([char](0xDC00 + $Bytes[$i])); $i++; continue }
        $null = $sb.Append($strict.GetString($Bytes, $i, $n)); $i += $n   # vorab geprueft, wirft nicht
    }
    if ($i -lt $end) {
        $rest = [System.Text.Encoding]::Latin1.GetString($Bytes, $i, $end - $i)
        $chars = $rest.Length - [regex]::Count($rest, '[\xC2-\xDF][\x80-\xBF]') -
            2 * [regex]::Count($rest, '(?:\xE0[\xA0-\xBF]|[\xE1-\xEC\xEE\xEF][\x80-\xBF]|\xED[\x80-\x9F])[\x80-\xBF]') -
            3 * [regex]::Count($rest, '(?:\xF0[\x90-\xBF]|[\xF1-\xF3][\x80-\xBF]|\xF4[\x80-\x8F])[\x80-\xBF]{2}')
        $null = $sb.Append('.', $chars)
    }
    return $sb.ToString()
}

# Laenge der gueltigen UTF-8-Folge ab $I (vor $End), 0 wenn ungueltig. Grenzen nach RFC 3629: keine Ueberlaengen (C0, C1, E0 80..9F,
# F0 80..8F), keine Ersatzzeichen (ED A0..BF), nichts ueber U+10FFFF (F4 90.., F5..FF); dieselben Grenzen in den Zaehl-Regex von
# ConvertFrom-RuleLineBytes. Ohne Ausnahme, die je Byte viel kostete.
function Get-RuleUtf8Length([byte[]]$Bytes, [int]$I, [int]$End) {
    $b = $Bytes[$I]
    if ($b -lt 0x80) { return 1 }
    $n = 0; $lo = 0x80; $hi = 0xBF
    if ($b -ge 0xC2 -and $b -le 0xDF) { $n = 2 }
    elseif ($b -ge 0xE0 -and $b -le 0xEF) { $n = 3; if ($b -eq 0xE0) { $lo = 0xA0 } elseif ($b -eq 0xED) { $hi = 0x9F } }
    elseif ($b -ge 0xF0 -and $b -le 0xF4) { $n = 4; if ($b -eq 0xF0) { $lo = 0x90 } elseif ($b -eq 0xF4) { $hi = 0x8F } }
    else { return 0 }
    if ($I + $n -gt $End) { return 0 }
    if ($Bytes[$I + 1] -lt $lo -or $Bytes[$I + 1] -gt $hi) { return 0 }
    for ($k = 2; $k -lt $n; $k++) { if ($Bytes[$I + $k] -lt 0x80 -or $Bytes[$I + $k] -gt 0xBF) { return 0 } }
    return $n
}

# Dateiname der Anfrage als reiner Text in Markdown (Check-Run, Job-Zusammenfassung): ausser A-Z, a-z, 0-9, / . - jedes Zeichen als
# HTML-Entitaet, denn im <code>-Tag liest GitHub weiter Markdown (Backtick, <!--, Link, Betonung). Unsichtbares (Test-RuleHiddenRune)
# steht sichtbar als \u{XXXX}, ein echter \ als \\: Sonst saehe ein Name wie ein anderer aus.
function ConvertTo-RuleShownName([string]$Name) {
    $sb = [System.Text.StringBuilder]::new()
    foreach ($ru in $Name.EnumerateRunes()) {
        $v = $ru.Value
        if (($v -ge 0x30 -and $v -le 0x39) -or ($v -ge 0x41 -and $v -le 0x5A) -or ($v -ge 0x61 -and $v -le 0x7A) -or $v -in 0x2F, 0x2E, 0x2D) { $null = $sb.Append([char]$v) }
        elseif ($v -eq 0x5C) { $null = $sb.Append('&#92;&#92;') }
        elseif (Test-RuleHiddenRune $ru) { $null = $sb.Append(('&#92;u&#x7B;{0:X4}&#x7D;' -f $v)) }
        else { $null = $sb.Append(('&#x{0:X};' -f $v)) }
    }
    return $sb.ToString()
}

# Geaenderte Zeile im diff-Block (dort liest GitHub kein Markdown): Unsichtbares sichtbar als \u{XXXX}, ein ungueltiges Byte
# (ConvertFrom-RuleLineBytes) als \x{XX}; Tabulator und Varianten-Waehler direkt nach einem Symbol (Emoji) bleiben. Sonst stuende im
# Bericht eine andere Regel als die eingespielte (Richtungswechsel, Null-Breite, \r). Eindeutig: Ein Lauf von \ vor u{, x{ oder vor
# einer Markierung wird verdoppelt, also hat eine Markierung immer eine ungerade Zahl \ davor, Text eine gerade; jeder andere \ bleibt,
# so lesen sich Regex und Pfade wie im Original. Ab $Max UTF-16-Einheiten gekuerzt mit Vermerk in Zeichen: Der Text haelt ohnehin
# nur 60000 Zeichen, und die Zeichen-Pruefung kostet je Zeichen einen Aufruf.
function ConvertTo-RuleShownLine([string]$Line, [int]$Max = 2000) {
    $tail = ''
    if ($Line.Length -gt $Max) {
        $cut = if ([char]::IsHighSurrogate($Line[$Max - 1])) { $Max - 1 } else { $Max }   # kein halbes Zeichen (sonst U+FFFD)
        # Zeichen = UTF-16-Einheiten minus Ersatzpaare, ohne je Zeichen ein Objekt (die Zeile kann Megabytes lang sein).
        $s = $Line.Substring($cut); $k = $s.Length - [regex]::Count($s, '[\uD800-\uDBFF][\uDC00-\uDFFF]')
        $tail = " ... ($k more $(if ($k -eq 1) { 'character' } else { 'characters' }))"; $Line = $Line.Substring(0, $cut)
    }
    $Line = $Line -creplace '(\\+)(?=[ux]\{)', '$1$1'
    if ($Line -cmatch '^[\x20-\x7E\t]*$') { return $Line + $tail }
    # Codepunkte; ein einzelnes Ersatzzeichen (D800..DFFF, aus einem ungueltigen Byte) bleibt als eigener Wert stehen.
    $cp = [System.Collections.Generic.List[int]]::new()
    for ($k = 0; $k -lt $Line.Length; $k++) {
        if ([char]::IsHighSurrogate($Line[$k]) -and $k + 1 -lt $Line.Length -and [char]::IsLowSurrogate($Line[$k + 1])) { $cp.Add([char]::ConvertToUtf32($Line[$k], $Line[$k + 1])); $k++ }
        else { $cp.Add([int]$Line[$k]) }
    }
    $isSur = { param([int]$V) $V -ge 0xD800 -and $V -le 0xDFFF }
    $hiddenAt = { param([int]$I) $v = $cp[$I]
        if ($v -eq 0x09) { return $false }
        if (& $isSur $v) { return $true }
        if ($v -in 0xFE0E, 0xFE0F -and $I -gt 0 -and -not (& $isSur $cp[$I - 1]) -and
            "$([System.Text.Rune]::GetUnicodeCategory([System.Text.Rune]::new($cp[$I - 1])))" -eq 'OtherSymbol') { return $false }
        return Test-RuleHiddenRune ([System.Text.Rune]::new($v)) }
    $sb = [System.Text.StringBuilder]::new()
    $i = 0
    while ($i -lt $cp.Count) {
        $v = $cp[$i]
        if ($v -eq 0x5C) {
            $j = $i; while ($j -lt $cp.Count -and $cp[$j] -eq 0x5C) { $j++ }
            $n = $j - $i; if ($j -lt $cp.Count -and (& $hiddenAt $j)) { $n *= 2 }
            $null = $sb.Append('\' * $n); $i = $j; continue
        }
        if ($v -ge 0xDC80 -and $v -le 0xDCFF) { $null = $sb.Append(('\x{{{0:X2}}}' -f ($v - 0xDC00))) }
        elseif (& $hiddenAt $i) { $null = $sb.Append(('\u{{{0:X4}}}' -f $v)) }
        else { $null = $sb.Append([char]::ConvertFromUtf32($v)) }
        $i++
    }
    return $sb.ToString() + $tail
}

# Zeichen ohne sichtbare oder mit taeuschender Form ausser dem Leerzeichen: Steuer- und Formatzeichen, Zeilen- und Absatztrenner,
# Leerraum, kombinierende Zeichen ohne eigene Breite, private und nicht vergebene Codepunkte, leere Buchstaben (Hangul-Fueller,
# Braille-Leerzeichen).
function Test-RuleHiddenRune([System.Text.Rune]$Rune) {
    $v = $Rune.Value
    if ($v -eq 0x20) { return $false }
    if ($v -in 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800) { return $true }
    return "$([System.Text.Rune]::GetUnicodeCategory($Rune))" -in 'Control', 'Format', 'LineSeparator', 'ParagraphSeparator', 'SpaceSeparator',
        'NonSpacingMark', 'EnclosingMark', 'PrivateUse', 'OtherNotAssigned'
}

# Wert fuer einen Workflow-Befehl (::notice title=...::...): % und Zeilenumbrueche immer, in Eigenschaften auch : und , kodiert
# (Kodierung von @actions/core); sonst endet der Titel "changes rules: N files" am ersten Doppelpunkt.
function ConvertTo-RuleCommandValue([string]$Value, [switch]$Property) {
    $v = $Value.Replace('%', '%25').Replace("`r", '%0D').Replace("`n", '%0A')
    if ($Property) { $v = $v.Replace(':', '%3A').Replace(',', '%2C') }
    return $v
}

function Get-RuleApiHeaders([string]$Token) {
    return @{ Authorization = "Bearer $Token"; Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28'; 'User-Agent' = 'lifeagents-rules' }
}

# Einstieg fuer rules.yml. $Ref ist github.ref des Laufs: Nur auf main sind Ablauf-Datei, Skript und Zonen-Liste die des Hauptstands
# (pull_request_target setzt den Standard-Zweig; die Pruefung haelt das fest). Nummer und Kopf kommen aus dem Ereignis.
function Invoke-RuleWorkflow {
    param([Parameter(Mandatory)][string]$Repo, [string]$Ref, [string]$Number, [string]$HeadSha, [string]$CheckRunId, [string]$SummaryFile, [string]$Token, [scriptblock]$Patch, [scriptblock]$Fetch, [double]$PauseSeconds = 5)
    if ($Ref -ne 'refs/heads/main') { throw "Run on '$Ref' instead of refs/heads/main: script and zone list would not come from main" }
    return Invoke-RuleCheck -Repo $Repo -Number $Number -HeadSha $HeadSha -CheckRunId $CheckRunId -SummaryFile $SummaryFile -Token $Token -Patch $Patch -Fetch $Fetch -PauseSeconds $PauseSeconds
}
