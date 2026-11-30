#Requires -Version 5.1
# Wie viel der Rechner parallel pruefen darf: Plaetze fuer n8n-Test-Substrate (Wait-SubstrateSlot) und Worker von db_test.ps1.
# Reihenfolge je Wert: Umgebungsvariable (N8NTEST_MAX_PARALLEL / DBTEST_WORKERS, fuer einen einzelnen Lauf) > Einstellung in
# .local/test_capacity.json im Haupt-Checkout (gilt fuer alle Worktrees und Hooks; setzen mit scripts/dev/test_capacity.ps1) >
# abgeleitet aus dem, was Docker sieht (`docker info`: Kerne, Speicher der Docker-VM).
#
# Abgeleitet wird aus dem Gesamtspeicher der Docker-VM, nicht aus dem gerade freien: der freie schwankt mit jedem Lauf und liesse
# die Grenze zwischen zwei Sessions springen; wer gerade wie viel belegt, zaehlt Wait-SubstrateSlot. Nach mehr Arbeitsspeicher
# (WSL-Grenze in %UserProfile%\.wslconfig bzw. Docker-Desktop-Einstellung) steigen beide Werte ohne Code-Aenderung.
# Test: scripts/dev/test_capacity_test.ps1.

# Ein Substrat belegt gemessen 1,1-1,5 GB (klassisch; Verbund mehr) -> 2 GB je Platz; 2 GB bleiben fuer Docker selbst und die
# Test-DB. Hoechstens ein Platz je drei Kerne (n8n-Start und Suiten sind CPU-lastig). Nie unter 2: so lief es bisher mit 8 GB.
function Get-SubstrateSlotsFromDocker {
    param([int]$Cpu = 0, [long]$MemBytes = 0, [int]$PerSlotMb = 2048, [int]$ReserveMb = 2048, [int]$Floor = 2)
    if ($MemBytes -le 0) { return $Floor }
    $n = [math]::Floor((($MemBytes / 1MB) - $ReserveMb) / $PerSlotMb)
    if ($Cpu -gt 0) { $n = [math]::Min($n, [math]::Floor($Cpu / 3)) }
    return [int][math]::Max($Floor, $n)
}

function Get-TestCapacityFile {
    $common = git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir
    return (Join-Path (Split-Path $common -Parent) '.local\test_capacity.json')
}

# Gespeicherte Einstellung (Hashtable, leer wenn keine Datei oder unlesbar).
function Read-TestCapacitySettings([string]$File = (Get-TestCapacityFile)) {
    $h = @{}
    if (-not (Test-Path $File)) { return $h }
    try {
        $o = [System.IO.File]::ReadAllText($File, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
        foreach ($p in $o.PSObject.Properties) { if ([int]$p.Value -gt 0) { $h[$p.Name] = [int]$p.Value } }
    } catch { Write-Host "  ($File unlesbar - Werte aus Docker abgeleitet)" -ForegroundColor Yellow }
    return $h
}

# Kerne und Speicher der Docker-VM; Docker nicht erreichbar -> 0/0 (die Ableitungen fallen dann auf ihre Untergrenze).
function Get-DockerResources {
    $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & docker info --format '{{.NCPU}} {{.MemTotal}}' 2>$null } finally { $ErrorActionPreference = $eap }
    if ($LASTEXITCODE -eq 0 -and ("$out".Trim() -match '^(\d+) (\d+)$')) { return [pscustomobject]@{ Cpu = [int]$Matches[1]; MemBytes = [long]$Matches[2] } }
    return [pscustomobject]@{ Cpu = 0; MemBytes = 0 }
}

# Plaetze fuer n8n-Test-Substrate. -Env/-Settings/-Docker nur fuer den Test.
function Get-SubstrateMaxParallel {
    param([string]$EnvValue = $env:N8NTEST_MAX_PARALLEL, [hashtable]$Settings = $null, $Docker = $null)
    if ([int]$EnvValue -gt 0) { return [int]$EnvValue }
    if ($null -eq $Settings) { $Settings = Read-TestCapacitySettings }
    if ($Settings.ContainsKey('substrates')) { return $Settings['substrates'] }
    if ($null -eq $Docker) { $Docker = Get-DockerResources }
    return (Get-SubstrateSlotsFromDocker -Cpu $Docker.Cpu -MemBytes $Docker.MemBytes)
}

# Einstellung der db_test-Worker (0 = ableiten, das macht Get-DbTestWorkerCount aus den Docker-Werten).
function Get-DbTestWorkerSetting {
    param([string]$EnvValue = $env:DBTEST_WORKERS, [hashtable]$Settings = $null)
    if ([int]$EnvValue -gt 0) { return [int]$EnvValue }
    if ($null -eq $Settings) { $Settings = Read-TestCapacitySettings }
    if ($Settings.ContainsKey('db_workers')) { return $Settings['db_workers'] }
    return 0
}
