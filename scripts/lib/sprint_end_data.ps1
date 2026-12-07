#Requires -Version 7.6
# sprint_end_data.ps1 -- liest die Quellen der Sprint-Ende-Pruefung (Stand, Tagebuch, Archiv, git, App-Session-Dateien, Docker, Memory,
# installierte Live-Version per ssh ueber scripts/lib/live_read.ps1)
# und gibt sie als Daten an scripts/lib/sprint_end.ps1 (Invoke-SprintEnd). Nur lesend; nur ein Lesefehler macht eine Quelle zu $null
# (die Pruefung meldet sie dann als "nicht prüfbar", nie als OK). Der Zweig-Abgleich holt GitHub mit "git fetch --prune origin".
# Nutzer: scripts/dev/sprint_end_check.ps1, .claude/hooks/sprint_end_guard.ps1, scripts/dev/sprint_end_stop.ps1, lage.ps1, release_ready.ps1.

. (Join-Path $PSScriptRoot 'sprint_end.ps1')
. (Join-Path $PSScriptRoot 'docker_cleanup_select.ps1')
. (Join-Path $PSScriptRoot 'owner_vermerk.ps1')
. (Join-Path $PSScriptRoot 'version_pins.ps1')
. (Join-Path $PSScriptRoot 'live_read.ps1')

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

# Stand, Tagebuch, Archiv und Tags: alles, was Phase und Meldung brauchen, ohne Docker, Netz und App-Dateien.
function Get-SprintEndBase([string]$MainRoot, [string]$StandFile, [string]$JournalFile) {
    if (-not $StandFile) { $StandFile = Join-Path $MainRoot '.claude\plans\leitung-stand.md' }
    if (-not $JournalFile) { $JournalFile = Join-Path $MainRoot '.claude\plans\leitung-journal.md' }
    $standText = Read-SprintEndText $StandFile
    $stand = ConvertFrom-SprintEndStand $standText
    $archStand = ''; $archJournal = ''; $archTime = $null; $times = @()
    foreach ($rel in $stand.Vorgaenger) {
        $p = if ([System.IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $MainRoot $rel }
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        $times += (Get-Item -LiteralPath $p).LastWriteTime
        if ($rel -match 'journal') { $archJournal = Read-SprintEndText $p } else { $archStand = Read-SprintEndText $p }
    }
    if ($times.Count -eq $stand.Vorgaenger.Count -and $times.Count -gt 0) { $archTime = ($times | Measure-Object -Maximum).Maximum }
    $leadFile = Join-Path $MainRoot '.claude\lead_session.txt'
    [ordered]@{
        StandText = $standText; JournalText = (Read-SprintEndText $JournalFile)
        ArchStandText = $archStand; ArchJournalText = $archJournal; ArchiveTime = $archTime
        Tags = @(Get-SprintEndStableTags $MainRoot); Now = Get-Date
        LeadSince = $(if (Test-Path -LiteralPath $leadFile -PathType Leaf) { (Get-Item -LiteralPath $leadFile).LastWriteTime })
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

function Get-SprintEndDocker([string]$Root, [object[]]$AllWorktrees, [object[]]$Tags) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { return [pscustomobject]@{ Available = $false } }
        & docker info *> $null
        if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Available = $false } }
        $containers = @(@(& docker ps -a --format '{{.Names}}|{{.State}}|{{.Labels}}' 2>$null) | Where-Object { $_ } | ForEach-Object { ConvertFrom-ContainerLine "$_" })
        $used = @(& docker ps -a --format '{{.Image}}' 2>$null | Where-Object { $_ })
        $images = @(& docker images --format '{{.Repository}}:{{.Tag}}' 2>$null | Where-Object { $_ })
        $volumes = @(& docker volume ls -q -f dangling=true 2>$null | Where-Object { $_ })
    } finally { $ErrorActionPreference = $prev }
    $paths = @($AllWorktrees | ForEach-Object { ([string]$_.Path).TrimEnd('/') })
    $orphans = @(foreach ($c in $containers) {
            $lbl = @($c.Labels | Where-Object { $_ -like 'lifeagents.worktree=*' }) | Select-Object -First 1
            if (-not $lbl) { continue }
            $p = ($lbl -replace '^lifeagents\.worktree=', '').Replace('\', '/').TrimEnd('/')
            if (-not ($paths | Where-Object { $_ -ieq $p })) { $c.Name }
        })
    $pins = Get-RuntimePins $Root
    [pscustomobject]@{
        Available = $true
        StoppedOwn = @(Select-StoppedOwnContainers $containers | ForEach-Object { $_.Name })
        OrphanVolumes = @(Select-DanglingAnonymousVolumes $volumes).Count
        StaleImages = @(Select-StaleOwnImages $images $used @($Tags | ForEach-Object { $_.Name }) $pins.N8n (Get-OwnSessionPrefixes))
        WorktreeOrphans = $orphans
    }
}

# Installierte Live-Version (`lifeagents version`, lesend); $null = kein Zugang in der .env, Ziel nicht erreichbar oder Fehler.
function Get-SprintEndLiveVersion([string]$MainRoot) {
    try {
        $acc = Get-LiveAccess $MainRoot
        if (-not $acc) { return $null }
        $r = Invoke-LiveRemote (New-LiveTarget 'ssh' 'lifeagents' $acc) (Get-LiveVersionCommand 'lifeagents')
        if ($r.Rc -ne 0) { return $null }
        return (@($r.Lines | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) | Select-Object -First 1)
    } catch { return $null }
}

function Get-SprintEndMemoryDir([string]$MainRoot) {
    Join-Path $env:USERPROFILE (Join-Path '.claude\projects' (Join-Path ($MainRoot -replace '[^A-Za-z0-9-]', '-') 'memory'))
}

# Meldung "Sprint-Ende faellig/laeuft" fuer Lage und Prompt-Einblendung ('' = nichts); billig, ohne Docker, Netz und App-Dateien.
function Get-SprintEndNoticeLine([string]$MainRoot, [string]$StandFile) {
    $b = Get-SprintEndBase $MainRoot $StandFile $null
    $stand = ConvertFrom-SprintEndStand $b.StandText
    $arch = if ($b.ArchStandText) { ConvertFrom-SprintEndStand $b.ArchStandText } else { $null }
    Get-SprintEndNotice $stand $b.Tags $arch $b.ArchiveTime ("& '" + (Join-Path $MainRoot 'scripts\dev\sprint_end_check.ps1') + "'") $b.LeadSince
}

# Daten fuer Invoke-SprintEndCheap: Basis plus Memory-Ordner.
function Get-SprintEndCheapData([string]$MainRoot) {
    $d = Get-SprintEndBase $MainRoot $null $null
    $memDir = Get-SprintEndMemoryDir $MainRoot
    $d.MemoryFiles = @(Get-ChildItem -LiteralPath $memDir -Filter '*.md' -File -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Time = $_.LastWriteTime } })
    $d.MemoryIndex = Read-SprintEndText (Join-Path $memDir 'MEMORY.md')
    $d
}
# Vollstaendige Daten fuer Invoke-SprintEnd. -Fetch: GitHub-Zweige nach "git fetch --prune origin" lesen (sonst nur der letzte Stand).
function Get-SprintEndData([string]$MainRoot, [string]$LeadId, [string]$SelfId, [string]$StandFile, [string]$JournalFile, [bool]$Fetch = $true, [string]$AppRoot) {
    $d = Get-SprintEndBase $MainRoot $StandFile $JournalFile
    $d.LeadId = $LeadId; $d.SelfId = $SelfId
    $sessions = Get-SprintEndSessions $MainRoot $AppRoot
    $d.Sessions = $sessions
    $all = @(Get-SprintEndAllWorktrees $MainRoot)
    $d.Worktrees = @($all | Where-Object { $_.Path -like ($MainRoot.Replace('\', '/').TrimEnd('/') + '/.claude/worktrees/*') })
    $d.Local = @(Get-SprintEndBranches $MainRoot $false)
    $d.Remote = Get-SprintEndRemote $MainRoot $Fetch
    $d.Docker = Get-SprintEndDocker $MainRoot $all $d.Tags
    $befund = Read-SprintEndText (Join-Path $MainRoot '.local\befund-eingang.md')
    $d.BefundErledigt = @([regex]::Matches($befund, '(?m)\|\s*erledigt\b[^|]*\|\s*$')).Count
    $memDir = Get-SprintEndMemoryDir $MainRoot
    $d.MemoryFiles = @(Get-ChildItem -LiteralPath $memDir -Filter '*.md' -File -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Time = $_.LastWriteTime } })
    $d.MemoryIndex = Read-SprintEndText (Join-Path $memDir 'MEMORY.md')
    $finished = @()
    foreach ($s in @($sessions)) {
        if (-not $s.Cli) { continue }
        $note = Read-SprintEndText (Join-Path $MainRoot ".claude\session-status\$($s.Cli).json")
        if ($note -match '"state"\s*:\s*"(done|ended|idle)"') { $finished += $s.Id }
    }
    $d.FinishedIds = $finished
    $stand = ConvertFrom-SprintEndStand $d.StandText
    $proc = $null
    $pid1 = Get-SprintEndProcessId $d.JournalText $stand.Sprint
    if ($pid1 -and $sessions) { $proc = @($sessions | Where-Object { $_.Id -eq $pid1 }) | Select-Object -First 1 }
    $d.ProcessUnmerged = [bool]($proc -and $proc.Branch -and (@($d.Local | Where-Object { $_.Name -eq $proc.Branch -and $_.Plus -gt 0 }).Count))
    $d.LiveVersion = Get-SprintEndLiveVersion $MainRoot
    $d.Excused = @(foreach ($q in 'docker', 'app-dateien', 'github', 'live') { if (Test-OwnerVermerk $MainRoot 'sprintende' $q) { $q } })
    $d
}
