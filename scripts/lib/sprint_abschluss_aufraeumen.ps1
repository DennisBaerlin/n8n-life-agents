#Requires -Version 7.6
# sprint_abschluss_aufraeumen.ps1 -- urteilt je Arbeitsordner, ob er ohne Verlust weg kann, und stellt die Aufraeum-Karte zusammen.
# Loescht selbst nichts. Dot-sourcen; Einstiege scripts/dev/sprint_abschluss_ordner_weg.ps1 und sprint_abschluss_karte.ps1.
# Im Zweifel bleibt ein Ordner: Was nicht feststellbar ist, ist ein Grund.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
. (Join-Path $PSScriptRoot 'sprint_abschluss.ps1')
. (Join-Path $PSScriptRoot 'sprint_end_data.ps1')   # Sessions, Arbeitsordner und Zweige: ein Weg, sie zu lesen

# Ignorierte Dateien, deren Verlust niemand vermisst (Zustand einer Session, Freigabe-Marken, Kopie des Stands, Bau-Sperre).
$AbschlussWegwerf = '^\.claude/session-status/', '^\.claude/settings\.local\.json\z',
    '^\.claude/(app_grant|owner_grant|lead_session|sub_sessions|substrate_reservations)\.txt\z', '^\.claude/plans/leitung-stand\.md\z',
    '^docs/site/\.hugo_build\.lock\z'   # lint-ignore: von Hugo angelegte, ignorierte Datei, im Repo nie vorhanden
$AbschlussAuditIgnoriert = '^\d+ ignorierte Datei\(en\) ohne gleiche Kopie'

function ConvertTo-AbschlussPfad([string]$Path) {
    if (-not $Path) { return '' }
    return ([System.IO.Path]::GetFullPath($Path).Replace('\', '/').TrimEnd('/'))
}

# Urteil von scripts/worktree_audit.ps1 je Ordner: Pfad -> @{ Verdict; Reasons }. Eine unlesbare Ausgabe ergibt keine Eintraege.
function Get-AbschlussAudit([string]$Main) {
    $audit = Join-Path $PSScriptRoot '..\worktree_audit.ps1'
    $out = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $audit -Repo $Main)
    $map = @{}
    if ($LASTEXITCODE -ne 0) { return $map }
    $cur = $null
    foreach ($line in $out) {
        if ($line -match '^\[(?<v>sicher|nicht sicher|unklar)\] (?<dir>.+) \((?<b>\(ohne Branch\)|\S+)\)\z') {
            $cur = @{ Verdict = $Matches.v; Reasons = [System.Collections.Generic.List[string]]::new() }
            $map[(ConvertTo-AbschlussPfad $Matches.dir)] = $cur
        } elseif ($cur -and $line -match '^\s+- (?<r>.*)\z') { $cur.Reasons.Add($Matches.r) }
        else { $cur = $null }
    }
    return $map
}

# Warum ein Name (Zweig, Ordner oder Session-Id) laut Stand bleiben muss; '' = nichts. Ohne Stand sind die Sperren unbekannt: alles bleibt.
function Get-AbschlussBleibt([string]$StandText, [string]$Name) {
    if (-not $Name) { return '' }
    if (-not "$StandText".Trim()) { return 'der Stand fehlt oder ist leer' }
    foreach ($mark in 'bleibt:', 'Owner klärt:') { if (Test-SprintEndMark $StandText $Name $mark) { return "Zeile '$mark' im Stand" } }
    $inside = $false
    foreach ($l in ($StandText -split "\r?\n")) {
        if ($l -match '^## ') { $inside = $l -match '^## Sperren' }
        elseif ($inside -and $l.IndexOf($Name, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return 'genannt unter ## Sperren' }
    }
    return ''
}

# Ignorierte Dateien des Ordners, die es so nur dort gibt: Plaene (vor dem Entfernen ins Archiv) und Unbekanntes (haelt den Ordner).
function Get-AbschlussIgnoriert([string]$Main, [string]$Path) {
    $r = Invoke-AbschlussGit $Path @('ls-files', '--others', '--ignored', '--exclude-standard')
    if ($r.Code -ne 0) { return $null }
    $plans = @(); $unknown = @()
    foreach ($rel in @($r.Out | Where-Object { $_ })) {
        if (@($AbschlussWegwerf | Where-Object { $rel -cmatch $_ }).Count) { continue }
        if ($rel.EndsWith('/')) { $unknown += $rel; continue }   # eigenes git-Repo im Ordner: Inhalt nicht pruefbar
        $here = Join-Path $Path $rel; $there = Join-Path $Main $rel
        if ([System.IO.File]::Exists($there) -and [System.IO.File]::Exists($here) -and (Get-AbschlussHash $here) -ceq (Get-AbschlussHash $there)) { continue }
        if ($rel -cmatch '^\.claude/plans/') { $plans += $rel } else { $unknown += $rel }
    }
    return [pscustomobject]@{ Plans = $plans; Unknown = $unknown }
}

function Get-AbschlussHash([string]$File) { return (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash }

# Zweige eines Ordners, nicht ueber seinen Kopf allein: der seiner Session, feat/<Ordnername> und der ausgecheckte.
function Get-AbschlussOrdnerZweige([string]$Main, [string]$Path, [object[]]$Sessions, [string]$Head) {
    $p = ConvertTo-AbschlussPfad $Path
    $names = @($Sessions | Where-Object { $_.Worktree -and (ConvertTo-AbschlussPfad $_.Worktree) -ieq $p } | ForEach-Object { $_.Branch })
    $names += "feat/$(Split-Path $p -Leaf)", $Head
    @($names | Where-Object { $_ -and $_ -cne 'main' } | Select-Object -Unique |
            Where-Object { (Invoke-AbschlussGit $Main @('rev-parse', '--verify', '-q', "refs/heads/$_")).Code -eq 0 })
}

# -> Gruende (leer = entfernbar), Plaene (vorher ins Archiv), Zweige (danach mit branch -d). $Sessions $null = nicht lesbar.
function Get-AbschlussOrdnerUrteil {
    param([string]$Main, [string]$Path, $Sessions, [string]$StandText, [hashtable]$Audit, [string]$Eigener, [string]$AppRoot)
    $why = [System.Collections.Generic.List[string]]::new()
    $result = [pscustomobject]@{ Gruende = $why; Plaene = @(); Zweige = @() }
    $p = ConvertTo-AbschlussPfad $Path
    $all = @(Get-SprintEndAllWorktrees $Main)
    if (-not $all.Count) { $why.Add('Liste der Arbeitsordner nicht lesbar'); return $result }
    if ($p -ieq (ConvertTo-AbschlussPfad $all[0].Path)) { $why.Add('das ist der Haupt-Checkout'); return $result }
    $tree = @($all | Where-Object { (ConvertTo-AbschlussPfad $_.Path) -ieq $p })[0]
    if (-not $tree) { $why.Add('kein Arbeitsordner dieses Repos'); return $result }
    if ($Eigener -and $p -ieq (ConvertTo-AbschlussPfad $Eigener)) { $why.Add('das ist der eigene Arbeitsordner') }
    if ((Split-Path $p -Leaf) -ieq 'lead-push') { $why.Add('lead-push bleibt immer stehen (Ordner der Leitung zum Hochladen)') }

    if ($null -eq $Sessions) { $why.Add('Session-Liste nicht lesbar: ob eine Session ihn nutzt, ist nicht feststellbar') }
    else {
        # Eine Session kann in einem fremden Ordner arbeiten: mit dem Ordner als Wurzel gefragt, kommen die nach Arbeitsverzeichnis dazu.
        $here = @($Sessions | Where-Object { $_.Worktree -and (ConvertTo-AbschlussPfad $_.Worktree) -ieq $p }) + @(Get-SprintEndSessions $p $AppRoot)
        foreach ($s in @($here | Where-Object { $_ -and -not $_.Archived } | Sort-Object Id -Unique)) {
            $why.Add("offene Session $($s.Id) ($($s.Title))")
        }
    }

    $verdict = $Audit[$p]
    if (-not $verdict) { $why.Add('worktree_audit liefert kein Urteil') }
    elseif ($verdict.Verdict -ne 'sicher') {
        # Nur ignorierte Dateien beanstandet: die ordnet Get-AbschlussIgnoriert unten selbst ein.
        $other = @($verdict.Reasons | Where-Object { $_ -notmatch $AbschlussAuditIgnoriert })
        foreach ($x in $other) { $why.Add($x) }
        if (-not $other.Count -and ($verdict.Verdict -eq 'unklar' -or -not $verdict.Reasons.Count)) { $why.Add("worktree_audit: $($verdict.Verdict)") }
    }

    if ([System.IO.Directory]::Exists($p)) {
        $unreadable = $null
        $links = @(Get-ChildItem -LiteralPath $p -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue -ErrorVariable unreadable)
        if ($links.Count) { $why.Add("Verknüpfung im Ordner ($($links[0].Name)): git könnte beim Entfernen das Ziel leeren, von Hand prüfen") }
        if ($unreadable) { $why.Add('Ordner nicht vollständig lesbar') }
        $ignored = Get-AbschlussIgnoriert $Main $p
        if ($null -eq $ignored) { $why.Add('ignorierte Dateien nicht lesbar') }
        else {
            $result.Plaene = $ignored.Plans
            if ($ignored.Unknown.Count) { $why.Add("$($ignored.Unknown.Count) ignorierte Datei(en), die es nur hier gibt: $(@($ignored.Unknown | Select-Object -First 5) -join ', ')") }
        }
    }

    $result.Zweige = @(Get-AbschlussOrdnerZweige $Main $p $Sessions $tree.Branch)
    foreach ($b in $result.Zweige) {
        $n = Invoke-AbschlussGit $Main @('rev-list', '--count', "origin/main..refs/heads/$b")
        if ($n.Code -ne 0) { $why.Add("Zweig $b nicht mit origin/main vergleichbar") }
        elseif ([int]"$($n.Out[0])" -gt 0) { $why.Add("Zweig $b hat $($n.Out[0]) Commit(s), die nicht in origin/main sind") }
    }
    foreach ($name in @(Split-Path $p -Leaf) + $result.Zweige) {
        $mark = Get-AbschlussBleibt $StandText $name
        if ($mark) { $why.Add("$name bleibt: $mark") }
    }
    return $result
}

# Kopiert die Plan-Dateien ins Archiv und vergleicht sie. -> Gruende; leer = alle Kopien gleich. Ueberschreibt nie.
function Copy-AbschlussPlaene([string]$Path, [string[]]$Plans, [string]$Ziel) {
    foreach ($rel in $Plans) {
        $from = Join-Path $Path $rel
        $to = Join-Path $Ziel ($rel -replace '^\.claude/', '')
        try {
            if (-not [System.IO.File]::Exists($to)) {
                [System.IO.Directory]::CreateDirectory((Split-Path $to -Parent)) | Out-Null
                [System.IO.File]::Copy($from, $to)
            } elseif ((Get-AbschlussHash $from) -cne (Get-AbschlussHash $to)) { "Archiv hat $rel schon mit anderem Inhalt: $to"; continue }
            if ((Get-AbschlussHash $from) -cne (Get-AbschlussHash $to)) { "Kopie von $rel weicht ab: $to" }
        } catch { "Plan $rel nicht ins Archiv kopiert: $($_.Exception.Message)" }
    }
}

# Die Aufraeum-Karte als Zeilen. Zeigt nur an.
function Get-AbschlussKarte {
    param([string]$Main, $Sessions, [string]$StandText, [string]$LeitungId, [string]$Eigener, [bool]$Fetch, [string]$AppRoot)
    if (-not "$StandText".Trim()) { 'ACHTUNG: Der Stand fehlt oder ist leer. Sperren sind unbekannt, darum wird nichts zum Entfernen vorgeschlagen.'; '' }
    'Sessions (offen, ohne die Leitung):'
    if ($null -eq $Sessions) { '- nicht lesbar' }
    else {
        foreach ($s in @($Sessions | Where-Object { -not $_.Archived -and $_.Id -ne $LeitungId })) {
            $mark = Get-AbschlussBleibt $StandText $s.Id
            "- $($s.Title) ($($s.Id))$(if ($s.Branch) { ", Zweig $($s.Branch)" })$(if ($mark) { " -- bleibt: $mark" })"
        }
    }
    ''
    'Arbeitsordner (aus git, auch die archivierter Sessions):'
    $audit = Get-AbschlussAudit $Main
    $trees = @(Get-SprintEndAllWorktrees $Main | Select-Object -Skip 1)
    # Ein Zweig mit Ordner ist oft in Arbeit, auch wenn er noch keinen eigenen Commit traegt.
    $inTree = @($trees | ForEach-Object { $_.Branch; "feat/$(Split-Path $_.Path -Leaf)" })
    foreach ($t in $trees) {
        $u = Get-AbschlussOrdnerUrteil -Main $Main -Path $t.Path -Sessions $Sessions -StandText $StandText -Audit $audit -Eigener $Eigener -AppRoot $AppRoot
        $name = Split-Path $t.Path -Leaf
        $branch = if ($u.Zweige.Count) { " ($($u.Zweige -join ', '))" } else { ' (Zweig unbekannt)' }
        if ($u.Gruende.Count) { "- ${name}: bleibt$branch -- $($u.Gruende -join '; ')" }
        else { "- ${name}: entfernbar$branch$(if ($u.Plaene.Count) { ", vorher $($u.Plaene.Count) Plan-Datei(en) ins Archiv" }) -- $($t.Path)" }
    }
    foreach ($side in @(@{ Title = 'Zweige lokal:'; Remote = $false }, @{ Title = 'Zweige bei GitHub (löscht die Leitung nur nach deinem Ja):'; Remote = $true })) {
        ''
        $side.Title
        $branches = if ($side.Remote) { Get-SprintEndRemote $Main $Fetch } else { , @(Get-SprintEndBranches $Main $false) }
        if ($null -eq $branches) { '- nicht lesbar (Abruf von GitHub gescheitert)'; continue }
        foreach ($b in @($branches)) {
            $mark = Get-AbschlussBleibt $StandText $b.Name
            $state = if ($mark) { "bleibt -- $mark" }
            elseif ($b.Plus) { "$($b.Plus) Commit(s) nicht in main" }
            elseif ($side.Remote -and $b.Name.StartsWith('integ/', [StringComparison]::Ordinal)) { 'eingespielt (Sammel-Zweig: GitHub löscht ihn beim Zusammenführen selbst, sonst nach deinem Ja)' }
            else { 'eingespielt' }
            if (-not $side.Remote -and $inTree -ccontains $b.Name) { $state += ', hat noch einen Arbeitsordner' }
            "- $($b.Name): $state"
        }
    }
}
