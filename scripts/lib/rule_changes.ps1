#Requires -Version 7.6
# rule_changes.ps1 -- Rechnung hinter dem Check "rule-changes" einer Anfrage auf main (.github/workflows/rules.yml): welche geaenderten Dateien
# zur geschuetzten Zone gehoeren und welche zum Wissen (config/process.json, protected_zone und knowledge), mit den geaenderten Zeilen
# je Datei. Laeuft unter workflow_run (ci einer Anfrage) oder als Handstart, beides nur aus dem Stand von main: Skript, Zonen-Liste und
# Ablauf-Datei sind die des Hauptstands, von der Anfrage wird nur gelesen (git fetch, git diff ohne externe Diff-Programme und ohne
# textconv), nie Code ausgefuehrt. Dot-sourcen. Test: scripts/dev/rule_changes_test.ps1 (ohne Netz); Invoke-RuleWorkflow ist der
# Einstieg fuer den Ablauf, Invoke-RuleCheck rechnet und legt den Check je Anfrage an.
. (Join-Path $PSScriptRoot 'process.ps1')
. (Join-Path $PSScriptRoot 'ci_required_run.ps1')   # Get-GitChangedFiles

# 'zone' | 'knowledge' | $null. Zone geht vor (die Unter-CLAUDE.md sind bis F1 beides). Ein Pfad, den Test-ProtectedPath nicht lesen
# kann (Punkt oder Leerzeichen am Ende, Doppelpunkt), zaehlt als Zone: im Zweifel sichtbar.
function Get-RuleChangeClass([string]$Path, $Def) {
    $p = $Path -replace '\\', '/'
    $zone = try { Test-ProtectedPath $p $Def } catch { $true }
    if ($zone) { return 'zone' }
    foreach ($g in @($Def.knowledge | Where-Object { $_ })) { if ($p -match (ConvertTo-CiGlobRegex $g)) { return 'knowledge' } }
    return $null
}

# Zeilen mit + oder - davor aus `git diff -U0` einer Datei, ohne die Kopfzeilen vor dem ersten @@ (eine geloeschte Zeile "-- x"
# steht im Abschnitt als "--- x").
function Get-RuleDiffLines([string[]]$DiffLines) {
    $inHunk = $false
    return @(foreach ($l in $DiffLines) { if ($l.StartsWith('@@')) { $inHunk = $true } elseif ($inHunk -and $l -match '^[+-]') { $l } })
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

# Bericht fuer den Check: @{ Conclusion; Title; Summary; Text; Zone; Knowledge }. neutral + "changes rules: N files" bei Zone,
# sonst success + "no rule file"; Wissen steht getrennt im Text. $Diff: Zeilen von `git diff -U0` oder schon Pfad -> Zeilen.
# Je Datei hoechstens $MaxLines Zeilen, der Text hoechstens $MaxChars Zeichen (GitHub nimmt je Feld 65535).
function Get-RuleChangeReport([string[]]$Files, $Diff, $Def, [int]$MaxLines = 30, [int]$MaxChars = 60000) {
    $diff = if ($Diff -is [System.Collections.IDictionary]) { $Diff } else { ConvertFrom-RuleDiff @($Diff) }
    $zone = @(); $know = @(); $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $list = [string[]]@($Files | Where-Object { $_ } | ForEach-Object { "$_" -replace '\\', '/' } | Where-Object { $seen.Add($_) })
    [Array]::Sort($list, [StringComparer]::Ordinal)
    foreach ($f in $list) {
        switch (Get-RuleChangeClass $f $Def) { 'zone' { $zone += $f } 'knowledge' { $know += $f } }
    }
    $block = {
        param([string]$Head, [string[]]$List)
        $out = @("## $Head ($($List.Count))", '')
        foreach ($f in $List) {
            $lines = @(if ($diff.Contains($f)) { $diff[$f] } else { @() })
            $out += "### ``$f``"
            if (-not $lines.Count) { $out += '_no text line (new and empty, binary, mode only or renamed)_'; $out += ''; continue }
            $out += '```diff'
            $out += @($lines | Select-Object -First $MaxLines)
            $out += '```'
            if ($lines.Count -gt $MaxLines) { $out += "_... and $($lines.Count - $MaxLines) more lines_" }
            $out += ''
        }
        return , $out
    }
    $text = @()
    if ($zone.Count) { $text += & $block 'Protected zone' $zone }
    if ($know.Count) { $text += & $block 'Knowledge' $know }
    $t = ($text -join "`n")
    if ($t.Length -gt $MaxChars) { $t = $t.Substring(0, $MaxChars) + "`n`n_List shortened; the full list is in the Files changed tab._" }
    $title = if ($zone.Count) { "changes rules: $($zone.Count) $(if ($zone.Count -eq 1) { 'file' } else { 'files' })" } else { 'no rule file' }
    $summary = "Protected zone: $($zone.Count) file(s). Knowledge: $($know.Count) file(s). Computed with the zone list and script from main; no code from the pull request runs."
    return [pscustomobject]@{
        Conclusion = $(if ($zone.Count) { 'neutral' } else { 'success' })
        Title = $title; Summary = $summary; Text = $t; Zone = $zone; Knowledge = $know
    }
}

# Netz- und git-Teil je Anfrage (Aufrufer: Invoke-RuleWorkflow): holt den Kopf der Anfrage, vergleicht ihn mit dem ausgecheckten main
# (merge-base, wie "Files changed"), legt den Check "rule-changes" auf $HeadSha an. Scheitert die Rechnung, bekommt der Check failure mit dem
# Grund; scheitert das Anlegen selbst, scheitert der Job und der Pflicht-Check fehlt (zu statt offen). $Post(uri, body) ersetzt im Test
# den Netz-Aufruf.
function Invoke-RuleCheck {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Number, [Parameter(Mandatory)][string]$HeadSha, [string]$Token, [scriptblock]$Post)
    try {
        if ($Number -notmatch '^\d+$' -or $HeadSha -notmatch '^[0-9a-f]{40}$') { throw "Pull request $Number / head $HeadSha not readable" }
        $null = & git fetch --quiet --no-tags origin "+refs/pull/$Number/head:refs/remotes/pr/head"
        if ($LASTEXITCODE -ne 0) { throw 'Head of the pull request cannot be fetched' }
        $got = "$(& git rev-parse refs/remotes/pr/head)".Trim()
        if ($got -ne $HeadSha) { throw "Head of the pull request is now $got instead of $HeadSha (newer state, its own run follows)" }
        $range = "HEAD...$HeadSha"
        $c = Get-GitChangedFiles @($range)
        if (-not $c.Ok) { throw "git diff $range failed" }
        # Zeilen je Regel-Datei einzeln (Pfad woertlich): kein Zuordnen ueber Kopfzeilen, die git fuer besondere Namen escaped.
        $def = Get-ProcessDef
        $diff = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
        foreach ($f in @($c.Files | Where-Object { Get-RuleChangeClass $_ $def })) {
            $raw = @(& git --literal-pathspecs -c core.quotepath=off diff --no-ext-diff --no-textconv --no-renames --no-color -U0 $range -- $f)
            if ($LASTEXITCODE -ne 0) { throw "git diff -U0 $range failed for one file" }
            $diff[$f] = Get-RuleDiffLines $raw
        }
        $r = Get-RuleChangeReport $c.Files $diff $def
    } catch {
        $r = [pscustomobject]@{ Conclusion = 'failure'; Title = 'computation failed'; Summary = "Could not determine the rule files of the pull request: $($_.Exception.Message)"; Text = '' }
    }
    $body = @{ name = 'rule-changes'; head_sha = $HeadSha; status = 'completed'; conclusion = $r.Conclusion
        output = @{ title = $r.Title; summary = $r.Summary; text = $r.Text } } | ConvertTo-Json -Depth 5 -Compress
    if (-not $Post) {
        $Post = {
            param($Uri, $Json)
            $null = Invoke-RestMethod -Method Post -Uri $Uri -Headers (Get-RuleApiHeaders $Token) -Body ([System.Text.Encoding]::UTF8.GetBytes($Json)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 20
        }
    }
    $null = & $Post "https://api.github.com/repos/$Repo/check-runs" $body
    Write-Host "rule-changes: $($r.Conclusion) - $($r.Title)"
    if ($r.Text) { Write-Host $r.Text }
    return $r
}

function Get-RuleApiHeaders([string]$Token) {
    return @{ Authorization = "Bearer $Token"; Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28'; 'User-Agent' = 'lifeagents-rules' }
}

# Nummern der offenen Anfragen auf $Base mit Kopf $HeadSha. Der Lauf von ci kennt die Nummer nicht verlaesslich (pull_requests darf leer
# sein, der Zweig-Filter von workflow_run prueft nur den Kopf-Zweig), darum ueber die Liste; sie enthaelt auch Anfragen aus Forks. ci laeuft
# ohne Zweig-Filter, ein gleicher Kopf kann also zugleich auf integ/* zeigen. Ein API-Fehler wirft: Der Lauf wird rot statt still gruen.
# $Get(uri) ersetzt im Test den Netz-Aufruf.
function Find-RulePullRequests {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$HeadSha, [string]$Token, [string]$Base = 'main', [scriptblock]$Get)
    if ($HeadSha -notmatch '^[0-9a-f]{40}$') { throw "Head $HeadSha not readable" }
    if (-not $Get) { $Get = { param($Uri) Invoke-RestMethod -Uri $Uri -Headers (Get-RuleApiHeaders $Token) -TimeoutSec 20 } }
    $found = [System.Collections.Generic.List[string]]::new()
    for ($page = 1; ; $page++) {
        # Invoke-RestMethod gibt die JSON-Liste als ein einziges Objekt aus, @() allein zaehlte 1; die Pipe zaehlt auf (rule_changes_test)
        $list = @(& $Get "https://api.github.com/repos/$Repo/pulls?state=open&base=$Base&per_page=100&page=$page" | ForEach-Object { $_ })
        foreach ($p in $list) { if ("$($p.head.sha)" -eq $HeadSha -and "$($p.base.ref)" -eq $Base) { $found.Add("$($p.number)") } }
        if ($list.Count -lt 100) { break }
    }
    return , [string[]]$found
}

# Kopf einer Anfrage fuer den Handstart: aus der API, nie aus der Eingabe. $null, wenn die Anfrage nicht offen auf $Base zeigt (geschlossen,
# zusammengefuehrt, anderes Ziel): Der Pflicht-Check zaehlt nur an einer offenen Anfrage nach main, und ein roter Lauf dafuer faerbte die
# CI-Ampel von main, obwohl am Hauptstand nichts kaputt ist. Eine ungueltige Nummer und jeder API-Fehler (auch 404) werfen weiter.
function Get-RulePullHead {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Number, [string]$Token, [string]$Base = 'main', [scriptblock]$Get)
    if ($Number -notmatch '^\d+$') { throw "Pull request $Number not readable" }
    if (-not $Get) { $Get = { param($Uri) Invoke-RestMethod -Uri $Uri -Headers (Get-RuleApiHeaders $Token) -TimeoutSec 20 } }
    $p = & $Get "https://api.github.com/repos/$Repo/pulls/$Number"
    if ("$($p.state)" -ne 'open' -or "$($p.base.ref)" -ne $Base) { return $null }
    return "$($p.head.sha)"
}

# Einstieg fuer rules.yml. $Ref ist github.ref des Laufs: Nur auf main sind Ablauf-Datei, Skript und Zonen-Liste die des Hauptstands (ein
# Handstart mit --ref <Zweig> naehme sie aus dem Zweig). Mit $Number (Handstart) genau diese Anfrage, sonst alle offenen Anfragen auf
# main mit Kopf $HeadSha (workflow_run); keine Anfrage = kein Check. Gibt die Berichte von Invoke-RuleCheck zurueck.
function Invoke-RuleWorkflow {
    param([Parameter(Mandatory)][string]$Repo, [string]$Ref, [string]$HeadSha, [string]$Number, [string]$Token, [scriptblock]$Get, [scriptblock]$Post)
    if ($Ref -ne 'refs/heads/main') { throw "Run on '$Ref' instead of refs/heads/main: script and zone list would not come from main" }
    $todo = if ($Number) {
        $h = Get-RulePullHead -Repo $Repo -Number $Number -Token $Token -Get $Get
        if (-not $h) { Write-Host "rule-changes: pull request $Number is no longer open on main (closed or already merged); no check created, nothing to check."; return @() }
        @([pscustomobject]@{ Number = $Number; HeadSha = $h })
    } else {
        $nums = Find-RulePullRequests -Repo $Repo -HeadSha $HeadSha -Token $Token -Get $Get
        @(foreach ($n in $nums) { [pscustomobject]@{ Number = $n; HeadSha = $HeadSha } })
    }
    if (-not $todo.Count) { Write-Host "rule-changes: no open pull request on main with head $HeadSha, no check"; return @() }
    return @(foreach ($t in $todo) { Invoke-RuleCheck -Repo $Repo -Number $t.Number -HeadSha $t.HeadSha -Token $Token -Post $Post })
}
