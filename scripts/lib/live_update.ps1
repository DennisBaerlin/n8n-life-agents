#Requires -Version 7.6
# live_update.ps1 -- Bausteine des Live-Updates nach einem Release (scripts/live_update.ps1, docs/reference/sessions.md
# *Release-Ablauf*): Tag pruefen, Update-Befehl im master, Warten auf `lifeagents version` = Tag mit eigener Uhr, doctor.
# Rein und ohne Netz testbar (scripts/dev/live_update_test.ps1); Zugang und Ausfuehrung kommen aus scripts/lib/live_read.ps1.
# Warum `docker exec -d`: das Update wechselt das master-Abbild, ein wartender `docker exec` endete mit dem alten Container;
# das Ende zeigt allein die VERSION-Datei (`lifeagents version`), kein Log und kein pgrep (die Wache traefe sich selbst).

. (Join-Path $PSScriptRoot 'live_read.ps1')

$script:LiveUpdateMaxMinutes = 30

# Release-Tag: vX.Y.Z, auch ein Vorab-Tag vX.Y.Z-rc.N. Nur dieses Format gelangt in einen Befehl auf dem Ziel.
# \z statt $: $ passt auch vor einem abschliessenden Zeilenumbruch, der dann im ssh-Befehl landete.
function Test-LiveUpdateTag([string]$Tag) { return ($Tag -cmatch '^v\d+\.\d+\.\d+(?:-rc\.\d+)?\z') }

function Get-LiveUpdateCommand([string]$Project, [string]$Tag) {
    if (-not (Test-LiveUpdateTag $Tag)) { throw "Tag '$Tag' hat nicht das Format vX.Y.Z." }
    return "docker exec -d $Project-master lifeagents update --version $Tag"
}

function Get-LiveDoctorCommand([string]$Project) { "docker exec $Project-master lifeagents doctor" }

# Erste Zeile der Ausgabe von `lifeagents version`, wenn sie ein Tag ist; sonst $null (keine Version, Fehlertext, leer).
function ConvertFrom-LiveVersionOutput([string[]]$Lines) {
    $first = @($Lines | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) | Select-Object -First 1
    if ($first -and (Test-LiveUpdateTag $first)) { return $first }
    return $null
}

# Wartet, bis $Probe den Tag liefert, hoechstens $MaxSeconds nach eigener Uhr. $Probe: liefert die Version oder $null (Ziel waehrend
# des Abbild-Wechsels nicht erreichbar zaehlt nicht als Fehler). $Clock/$Sleep sind fuer den Test austauschbar. $OnChange bekommt
# jede neue Version (Fortschritt). Liefert @{ Reached; Last; Seconds }.
function Wait-LiveVersion {
    param(
        [Parameter(Mandatory)][string]$Tag,
        [Parameter(Mandatory)][scriptblock]$Probe,
        [int]$MaxSeconds = 1200,
        [int]$IntervalSeconds = 20,
        [scriptblock]$Clock = { [datetime]::UtcNow },
        [scriptblock]$Sleep = { param($s) Start-Sleep -Seconds $s },
        [scriptblock]$OnChange = { param($v) }
    )
    $start = & $Clock
    $last = $null; $first = $true
    while ($true) {
        $v = $null
        try { $v = & $Probe } catch { $v = $null }
        if ($first -or $v -ne $last) { & $OnChange $v; $first = $false }
        $last = $v
        $elapsed = [int]((& $Clock) - $start).TotalSeconds
        if ($v -eq $Tag) { return [pscustomobject]@{ Reached = $true; Last = $v; Seconds = $elapsed } }
        if ($elapsed + $IntervalSeconds -gt $MaxSeconds) { return [pscustomobject]@{ Reached = $false; Last = $v; Seconds = $elapsed } }
        & $Sleep $IntervalSeconds
    }
}
