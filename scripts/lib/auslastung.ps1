#Requires -Version 7.6
# auslastung.ps1 -- Rechnung und Text der Zeile "Auslastung" (scripts/dev/auslastung.ps1), getrennt von GitHub, Prozessen und
# Docker, damit scripts/dev/auslastung_test.ps1 sie an erfundenen Werten prueft. Dot-sourcen. GB heisst hier GiB (1024 MB),
# wie FreePhysicalMemory/1MB.

$script:AuslastungDe = [cultureinfo]::GetCultureInfo('de-DE')

function ConvertTo-AuslastungUtc($Value) {
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    return [datetime]::Parse("$Value", [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}

# $WaitingRuns: Laeufe mit Status queued/pending/requested (fuer das Alter; die Zahl kommt aus total_count); $Jobs: Jobs der
# laufenden Laeufe. Belegt = Jobs in_progress, Teil-Aufgaben warten = Jobs queued.
function Get-AuslastungGitHubSummary([int]$WaitingCount, [object[]]$WaitingRuns, [int]$RunningCount, [object[]]$Jobs, [datetime]$NowUtc, [int]$Slots = 40) {
    $oldest = $null
    foreach ($r in @($WaitingRuns | Where-Object { $_ -and $_.created_at })) {
        $t = ConvertTo-AuslastungUtc $r.created_at
        if ($null -eq $oldest -or $t -lt $oldest) { $oldest = $t }
    }
    $age = if ($null -ne $oldest) { [int][math]::Max(0, [math]::Floor(($NowUtc - $oldest).TotalMinutes)) } else { $null }
    return [pscustomobject]@{
        Waiting = $WaitingCount; OldestMin = $age; Running = $RunningCount; Slots = $Slots
        Busy = @($Jobs | Where-Object { "$($_.status)" -eq 'in_progress' }).Count
        QueuedJobs = @($Jobs | Where-Object { "$($_.status)" -eq 'queued' }).Count
    }
}

function Format-AuslastungGitHub($S) {
    $w = if ($S.Waiting -eq 1) { '1 Lauf wartet' } else { "$($S.Waiting) Läufe warten" }
    if ($S.Waiting -gt 0 -and $null -ne $S.OldestMin) { $w += " (ältester seit $($S.OldestMin) Min)" }
    $r = if ($S.Running -eq 1) { '1 läuft' } else { "$($S.Running) laufen" }
    $q = if ($S.QueuedJobs -eq 1) { '1 Teil-Aufgabe wartet auf Platz' } else { "$($S.QueuedJobs) Teil-Aufgaben warten auf Platz" }
    return "GitHub (dieses Repo): $w, $r, $($S.Busy) von $($S.Slots) Plätzen belegt, $q"
}

# Platz fuer Sessions: was ueber der Reserve frei ist, geteilt durch den Bedarf einer lesenden Session bzw. einer bauenden
# (Session plus Test-Verbund). Abgerundet, nie unter 0.
function Get-AuslastungLocal([double]$FreeGb, [double]$PerSessionMb, [double]$PerStackGb, [double]$ReserveGb) {
    # 0.0, nicht 0: mit einer ganzen Zahl vorn waehlt PowerShell Max(int,int) und rundet den Rest (7,5 -> 8; pwsh_traps_test.ps1 (7)).
    $spare = [math]::Max(0.0, $FreeGb - $ReserveGb)
    $sess = [math]::Max($PerSessionMb, 1) / 1024
    return [pscustomobject]@{
        Reading = [int][math]::Floor($spare / $sess)
        Building = [int][math]::Floor($spare / ($sess + [math]::Max($PerStackGb, 0)))
    }
}

function Format-AuslastungLocal($L, [double]$FreeGb, [double]$ReserveGb) {
    $t = 'lokal: {0} GB frei, Platz für etwa {1} lesende oder {2} bauende Sessions' -f $FreeGb.ToString('N1', $script:AuslastungDe), $L.Reading, $L.Building
    if ($FreeGb -lt $ReserveGb) {
        $t += " -- WARNUNG: unter $($ReserveGb.ToString('0.0##', $script:AuslastungDe)) GB. Kein neues lokales Substrat, keine weitere bauende Session; Prüfläufe auf GitHub."
    }
    return $t
}

# Schnitt des Arbeitsspeichers (Bytes) laufender Claude-Sessions in MB; ohne Session die Vorgabe.
function Get-AuslastungSessionMb([double[]]$WorkingSets, [double]$Fallback) {
    $ws = @($WorkingSets | Where-Object { $_ -gt 0 })
    if (-not $ws.Count) { return $Fallback }
    return ($ws | Measure-Object -Average).Average / 1MB
}

# "1.5GiB", "512MiB", "900kB", "12B" -> GB.
function ConvertFrom-DockerMem([string]$Text) {
    if ($Text.Trim() -notmatch '^([0-9.]+)\s*([KMGT]i?B|kB|B)$') { return 0 }
    $n = [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture)
    $f = switch -regex ($Matches[2]) { '^[Kk]' { 1 / 1024 / 1024 } '^M' { 1 / 1024 } '^G' { 1 } '^T' { 1024 } default { 1 / 1GB } }
    return $n * $f
}

# Speicher je laufendem Test-Verbund: Container mit dem Compose-Etikett io.lifeagents.install=<Projekt> (wie
# ConvertFrom-ComposeSubstrateRows), je Projekt summiert, ueber die Projekte gemittelt. $StatsLines: `Name;MemUsage`
# (docker stats --no-stream); $PsLines: `Name|Labels` (docker ps). Kein Verbund -> Vorgabe.
function Get-AuslastungStackGb([string[]]$StatsLines, [string[]]$PsLines, [double]$Fallback) {
    $proj = @{}
    foreach ($l in @($PsLines | Where-Object { $_ })) {
        $p = $l -split '\|', 2
        if ($p.Count -eq 2 -and $p[1] -match '(^|,)io\.lifeagents\.install=([^,]+)') { $proj[$p[0]] = $Matches[2] }
    }
    $sum = @{}
    foreach ($l in @($StatsLines | Where-Object { $_ })) {
        $p = $l -split ';', 2
        if ($p.Count -ne 2 -or -not $proj.ContainsKey($p[0])) { continue }
        $k = $proj[$p[0]]
        $sum[$k] = [double]$sum[$k] + (ConvertFrom-DockerMem (($p[1] -split '/')[0]))
    }
    if (-not $sum.Count) { return $Fallback }
    return ($sum.Values | Measure-Object -Average).Average
}
