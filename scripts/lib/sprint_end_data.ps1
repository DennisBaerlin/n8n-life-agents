#Requires -Version 7.6
# sprint_end_data.ps1 -- liest Quellen rund ums Sprint-Ende (Stand, Archiv, Tags, git, App-Session-Dateien, Memory-Ordner). Nur lesend;
# nur ein Lesefehler macht eine Quelle zu $null. Der Zweig-Abgleich holt GitHub mit "git fetch --prune origin".
# Nutzer: scripts/lib/sprint_end_cleanup.ps1 (Sessions, Arbeitsordner, Zweige), notes_check.ps1 (Memory-Ordner, Get-OwnerMainRoot),
# lage.ps1 und release_ready.ps1 (Meldung "Sprint-Ende faellig"). Test: scripts/dev/sprint_end_data_test.ps1.

. (Join-Path $PSScriptRoot 'sprint_end.ps1')
. (Join-Path $PSScriptRoot 'owner_vermerk.ps1')
. (Join-Path $PSScriptRoot 'session_role.ps1')   # Leitung und Anmeldezeit aus .claude/sprint/lead.json

function Read-SprintEndText([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    return [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false))
}

function Invoke-SprintEndGit([string]$Root, [string[]]$GitArgs) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = @(& git -C $Root -c core.quotepath=off @GitArgs 2>$null) } finally { $ErrorActionPreference = $prev }
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = @($out | ForEach-Object { "$_" }) }
}

# Stabile Release-Tags (vX.Y.Z ohne -rc) mit Erstelldatum, neuester zuerst.
function Get-SprintEndStableTags([string]$Root) {
    $r = Invoke-SprintEndGit $Root @('for-each-ref', '--sort=-creatordate', 'refs/tags', '--format=%(refname:short)|%(creatordate:iso-strict)')
    @(foreach ($l in $r.Out) {
            $n, $t = $l -split '\|', 2
            if ($n -match '^v\d+\.\d+\.\d+$' -and $t) { [pscustomobject]@{ Name = $n; Time = [DateTimeOffset]::Parse($t, [cultureinfo]::InvariantCulture).LocalDateTime } }
        })
}

# Stand, Archiv und Tags: alles, was Phase und Meldung brauchen, ohne Netz und App-Dateien.
function Get-SprintEndBase([string]$MainRoot, [string]$StandFile) {
    if (-not $StandFile) { $StandFile = Join-Path $MainRoot '.claude\plans\leitung-stand.md' }
    $standText = Read-SprintEndText $StandFile
    $stand = ConvertFrom-SprintEndStand $standText
    $archStand = ''; $archTime = $null; $times = @()
    foreach ($rel in $stand.Vorgaenger) {
        $p = if ([System.IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $MainRoot $rel }
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        $times += (Get-Item -LiteralPath $p).LastWriteTime
        if ($rel -notmatch 'journal|tagebuch') { $archStand = Read-SprintEndText $p }
    }
    if ($times.Count -eq $stand.Vorgaenger.Count -and $times.Count -gt 0) { $archTime = ($times | Measure-Object -Maximum).Maximum }
    [ordered]@{
        StandText = $standText; ArchStandText = $archStand; ArchiveTime = $archTime
        Tags = @(Get-SprintEndStableTags $MainRoot); Now = Get-Date
        LeadSince = ConvertTo-SessionRoleLocalTime (Get-SessionRole -MainRoot $MainRoot -SessionId '').LeadSince
    }
}

function Test-SprintEndUnder([string]$Path, [string]$Root) {
    if (-not $Path) { return $false }
    $p = $Path.Replace('\', '/').TrimEnd('/'); $r = $Root.Replace('\', '/').TrimEnd('/')
    return ($p -ieq $r -or $p.StartsWith($r + '/', [StringComparison]::OrdinalIgnoreCase))
}

# Sessions aus den App-Dateien (internes Format ohne Zusage: nur diese Felder). $null = nichts lesbar.
function Get-SprintEndSessions([string]$MainRoot, [string]$AppRoot) {
    if (-not $AppRoot) { $AppRoot = Join-Path $env:LOCALAPPDATA 'Claude-Data\claude_*\claude-code-sessions' }
    $files = @(Get-ChildItem -Path (Join-Path $AppRoot '*\*\local_*.json') -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if (-not $files.Count) { return $null }
    $seen = @{}; $out = @()
    # System.Text.Json statt ConvertFrom-Json: Die Dateien sind gross (Prompt-Reste), das Parsen in PowerShell dauerte Sekunden.
    $str = { param($el, $name) $v = [System.Text.Json.JsonElement]::new(); if ($el.TryGetProperty($name, [ref]$v) -and $v.ValueKind -eq 'String') { $v.GetString() } else { '' } }
    foreach ($f in $files) {
        try { $doc = [System.Text.Json.JsonDocument]::Parse([System.ReadOnlyMemory[byte]]::new([System.IO.File]::ReadAllBytes($f.FullName)), [System.Text.Json.JsonDocumentOptions]::new()) } catch { continue }
        try {
            $r = $doc.RootElement
            $id = & $str $r 'sessionId'
            if (-not $id -or $seen.ContainsKey($id)) { continue }
            $seen[$id] = $true
            if (-not ((Test-SprintEndUnder (& $str $r 'cwd') $MainRoot) -or (Test-SprintEndUnder (& $str $r 'originCwd') $MainRoot))) { continue }
            $arch = $false; $v = [System.Text.Json.JsonElement]::new()
            if ($r.TryGetProperty('isArchived', [ref]$v) -and $v.ValueKind -eq 'True') { $arch = $true }
            $spawned = ''; $v = [System.Text.Json.JsonElement]::new()
            if ($r.TryGetProperty('spawnedFrom', [ref]$v) -and $v.ValueKind -eq 'Object') { $spawned = & $str $v 'sessionId' }
            $created = [datetime]::MinValue; $v = [System.Text.Json.JsonElement]::new()
            if ($r.TryGetProperty('createdAt', [ref]$v) -and $v.ValueKind -eq 'Number') { $created = [DateTimeOffset]::FromUnixTimeMilliseconds($v.GetInt64()).LocalDateTime }
            $out += [pscustomobject]@{
                Id = $id; Cli = (& $str $r 'cliSessionId'); Title = (& $str $r 'title'); Archived = $arch; SpawnedFrom = $spawned
                Worktree = (& $str $r 'worktreePath'); Branch = (& $str $r 'branch'); Created = $created
            }
        } finally { $doc.Dispose() }
    }
    return $out
}

# Alle Worktrees samt Haupt-Checkout: @{Path (mit /); Branch}.
function Get-SprintEndAllWorktrees([string]$Root) {
    $r = Invoke-SprintEndGit $Root @('worktree', 'list', '--porcelain')
    $cur = $null; $out = @()
    foreach ($l in $r.Out) {
        if ($l -match '^worktree (.+)$') { $cur = [pscustomobject]@{ Path = $Matches[1].Trim().Replace('\', '/'); Branch = '' }; $out += $cur }
        elseif ($cur -and $l -match '^branch refs/heads/(.+)$') { $cur.Branch = $Matches[1] }
    }
    $out
}

function Get-SprintEndBranches([string]$Root, [bool]$Remote) {
    $base = 'main'
    if ((Invoke-SprintEndGit $Root @('rev-parse', '--verify', '-q', 'refs/remotes/origin/main')).Code -eq 0) { $base = 'origin/main' }
    $pattern = if ($Remote) { 'refs/remotes/origin' } else { 'refs/heads' }
    $names = @((Invoke-SprintEndGit $Root @('for-each-ref', $pattern, '--format=%(refname:short)')).Out | Where-Object { $_ })
    @(foreach ($n in $names) {
            $short = if ($Remote) { $n -replace '^origin/', '' } else { $n }
            if ($short -in @('origin', 'HEAD', 'main')) { continue }
            $c = Invoke-SprintEndGit $Root @('cherry', $base, $n)
            [pscustomobject]@{ Name = $short; Plus = @($c.Out | Where-Object { $_ -like '+*' }).Count }
        })
}

# GitHub-Zweige; $null = Abruf gescheitert. Das Komma haelt eine leere Liste (GitHub nur mit main) als Liste, sonst wird sie zu $null.
function Get-SprintEndRemote([string]$Root, [bool]$Fetch) {
    if ($Fetch -and (Invoke-SprintEndGit $Root @('fetch', '--prune', '--quiet', 'origin')).Code -ne 0) { return $null }
    return , @(Get-SprintEndBranches $Root $true)
}

function Get-SprintEndMemoryDir([string]$MainRoot) {
    Join-Path $env:USERPROFILE (Join-Path '.claude\projects' (Join-Path ($MainRoot -replace '[^A-Za-z0-9-]', '-') 'memory'))
}

# Meldung "Sprint-Ende faellig/laeuft" fuer Lage und Prompt-Einblendung ('' = nichts); billig, ohne Docker, Netz und App-Dateien.
function Get-SprintEndNoticeLine([string]$MainRoot, [string]$StandFile) {
    $b = Get-SprintEndBase $MainRoot $StandFile
    $stand = ConvertFrom-SprintEndStand $b.StandText
    $arch = if ($b.ArchStandText) { ConvertFrom-SprintEndStand $b.ArchStandText } else { $null }
    Get-SprintEndNotice $stand $b.Tags $arch $b.ArchiveTime $b.LeadSince
}
