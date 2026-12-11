#Requires -Version 7.6
# live_update.ps1 -- Bausteine des Live-Updates nach einem Release (scripts/live_update.ps1, docs/reference/sessions.md
# *Release-Ablauf*): Tag pruefen, Update-Befehl im master, Anlauf am Protokoll pruefen, Warten auf `lifeagents version` = Tag
# mit eigener Uhr, doctor. Ohne Netz testbar (scripts/dev/live_update_test.ps1); Zugang und Ausfuehrung kommen aus
# scripts/lib/live_read.ps1.
# Warum `docker exec -d`: das Update wechselt das master-Abbild, ein wartender `docker exec` endete mit dem alten Container.
# Warum ein eigenes Protokoll: `-d` verwirft jede Ausgabe und meldet auch dann Erfolg, wenn im Container nichts anlaeuft; der
# direkte `lifeagents update` schreibt selbst keines. Der Erfolg zeigt sich allein an `lifeagents version`, nicht am Protokoll
# (nach der Uebergabe an den master-Wechsel endet der erste Prozess mit rc=0, das Update laeuft weiter).

. (Join-Path $PSScriptRoot 'live_read.ps1')
. (Join-Path $PSScriptRoot 'github_public.ps1')

$script:LiveUpdateMaxMinutes = 30
# Ordner der Update-Protokolle (provisioning/lib/update_runner.sh UPDATE_LOG_DIR): liegt auf einem Volume und ueberlebt den
# master-Wechsel; der Name passt zu update-*.log, damit der Runner alte Protokolle mit aufraeumt.
$script:LiveUpdateLogDir = '/var/lib/lifeagents/log'

# Release-Tag: vX.Y.Z, auch ein Vorab-Tag vX.Y.Z-rc.N. Nur dieses Format gelangt in einen Befehl auf dem Ziel.
# \z statt $: $ passt auch vor einem abschliessenden Zeilenumbruch, der dann im ssh-Befehl landete.
function Test-LiveUpdateTag([string]$Tag) { return ($Tag -cmatch '^v\d+\.\d+\.\d+(?:-rc\.\d+)?\z') }

# Ist das Release zu $Tag veroeffentlicht? Anonym (github_public.ps1): Ein Entwurf ist von aussen nicht sichtbar, 404 heisst darum "noch nicht
# veroeffentlicht" (Release-Lauf oder Signatur ausstehend), nie "gibt es nicht". Alles andere (Netz, 403/429 = anonyme Grenze, 5xx) ist
# "nicht lesbar" mit dem Status: dann wird nichts behauptet. -> @{ State = veroeffentlicht | nicht-veroeffentlicht | nicht-lesbar; Text }.
function Get-LiveReleaseState([string]$Tag, [string]$Slug, [scriptblock]$Rest) {
    if (-not (Test-LiveUpdateTag $Tag)) { throw "Tag '$Tag' hat nicht das Format vX.Y.Z." }
    $r = Invoke-GitHubPublic "releases/tags/$Tag" -Slug $Slug -Rest $Rest
    $draft = $r.Ok -and ($r.Data.PSObject.Properties['draft'] -and $r.Data.draft -eq $true)
    if ($r.Ok -and -not $draft) { return [pscustomobject]@{ State = 'veroeffentlicht'; Text = "Release $Tag ist veroeffentlicht." } }
    if ($draft -or $r.Status -eq 404) {
        return [pscustomobject]@{ State = 'nicht-veroeffentlicht'
            Text = "GitHub-Release $Tag ist noch nicht veroeffentlicht (ein Entwurf ist von aussen nicht sichtbar): erst Release-Lauf und Signatur abwarten (release.yml, Job sign, er laeuft ohne eigenen Klick)." }
    }
    $why = if ($r.Status) { "HTTP $($r.Status)$(if ($r.Status -in 403, 429) { ', anonyme Grenze erreicht?' })" } else { $r.Reason }
    return [pscustomobject]@{ State = 'nicht-lesbar'; Text = "Release-Stand von GitHub nicht lesbar ($why); in einigen Minuten erneut, bei Dauerfehler githubstatus.com ansehen." }
}

function Get-LiveUpdateLogPath([datetime]$Utc) {
    return "$script:LiveUpdateLogDir/update-$($Utc.ToString("yyyyMMdd'T'HHmmss'Z'", [cultureinfo]::InvariantCulture))-leitung.log"
}

function Assert-LiveUpdateLogPath([string]$Log) {
    if ($Log -cnotmatch "^$([regex]::Escape($script:LiveUpdateLogDir))/update-\d{8}T\d{6}Z-leitung\.log\z") { throw "Protokoll-Pfad '$Log' ungueltig." }
}

# Keine doppelten Anfuehrungszeichen: der Befehl geht durch die lokale Argument-Uebergabe und die Shell am Ziel.
function Get-LiveUpdateCommand([string]$Project, [string]$Tag, [string]$Log) {
    if (-not (Test-LiveUpdateTag $Tag)) { throw "Tag '$Tag' hat nicht das Format vX.Y.Z." }
    Assert-LiveUpdateLogPath $Log
    return "docker exec -d $Project-master bash -c 'umask 027; mkdir -p $script:LiveUpdateLogDir && { echo live_update: Start $Tag; lifeagents update --version $Tag; echo live_update: Ende rc=`$?; } >$Log 2>&1'"
}

function Get-LiveUpdateLogCommand([string]$Project, [string]$Log) {
    Assert-LiveUpdateLogPath $Log
    return "docker exec $Project-master bash -c 'if [ -s $Log ]; then tail -n 80 $Log; else echo __KEIN_PROTOKOLL__; fi'"
}

# Ergebnis des Lese-Befehls: State unlesbar | fehlt | laeuft | ende (rc=0) | fehler; Detail nur bei fehler: die letzte Zeile
# "[x] ..." ohne Farbcodes (wie _ur_last_error des Runners), sonst die letzte Ausgabe, hoechstens 300 Zeichen.
function ConvertFrom-LiveUpdateLog([int]$Rc, [string[]]$Lines) {
    $state = { param($s, $d = '') [pscustomobject]@{ State = $s; Detail = $d } }
    if ($Rc -ne 0) { return & $state 'unlesbar' }
    $clean = @($Lines | ForEach-Object { ("$_" -replace '\x1b\[[0-9;]*m', '').Trim() } | Where-Object { $_ })
    if (-not $clean.Count -or $clean[-1] -ceq '__KEIN_PROTOKOLL__') { return & $state 'fehlt' }
    if ($clean[-1] -cnotmatch '^live_update: Ende rc=(\d+)$') { return & $state 'laeuft' }
    $code = $Matches[1]
    if ($code -eq '0') { return & $state 'ende' }
    $out = @($clean | Where-Object { $_ -cnotmatch '^live_update: ' })
    $why = @($out | Where-Object { $_ -cmatch '^\[x\]' }) | Select-Object -Last 1
    if (-not $why) { $why = $out | Select-Object -Last 1 }
    $why = if ($why) { $why -creplace '^\[x\]\s*', '' } else { "Exit $code" }
    if ($why.Length -gt 300) { $why = $why.Substring(0, 300) }
    return & $state 'fehler' $why
}

# Prueft kurz nach dem Start, ob das Update angelaufen ist, hoechstens $MaxSeconds nach eigener Uhr. $Probe: liefert das Ergebnis
# von ConvertFrom-LiveUpdateLog. Liefert @{ Result = gestartet | fehlgeschlagen | ohne-protokoll | unklar (Ziel nicht lesbar);
# Detail; Seconds }.
function Wait-LiveUpdateStart {
    param(
        [Parameter(Mandatory)][scriptblock]$Probe,
        [int]$MaxSeconds = 90,
        [int]$IntervalSeconds = 10,
        [scriptblock]$Clock = { [datetime]::UtcNow },
        [scriptblock]$Sleep = { param($s) Start-Sleep -Seconds $s }
    )
    $start = & $Clock
    while ($true) {
        $s = $null
        try { $s = & $Probe } catch { $s = $null }
        $elapsed = [int]((& $Clock) - $start).TotalSeconds
        $result = switch ("$($s.State)") { 'laeuft' { 'gestartet' } 'ende' { 'gestartet' } 'fehler' { 'fehlgeschlagen' } default { $null } }
        if (-not $result -and $elapsed + $IntervalSeconds -gt $MaxSeconds) { $result = if ("$($s.State)" -eq 'fehlt') { 'ohne-protokoll' } else { 'unklar' } }
        if ($result) { return [pscustomobject]@{ Result = $result; Detail = "$($s.Detail)"; Seconds = $elapsed } }
        & $Sleep $IntervalSeconds
    }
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
# jede neue Version (Fortschritt). $Failure liefert den Grund, wenn das Update abgebrochen ist: dann endet das Warten sofort,
# ausser die Version ist inzwischen der Tag (ein Paket scheiterte nach dem Versionswechsel). Liefert @{ Reached; Last; Seconds; Failure }.
function Wait-LiveVersion {
    param(
        [Parameter(Mandatory)][string]$Tag,
        [Parameter(Mandatory)][scriptblock]$Probe,
        [int]$MaxSeconds = 1200,
        [int]$IntervalSeconds = 20,
        [scriptblock]$Clock = { [datetime]::UtcNow },
        [scriptblock]$Sleep = { param($s) Start-Sleep -Seconds $s },
        [scriptblock]$OnChange = { param($v) },
        [scriptblock]$Failure = { $null }
    )
    $start = & $Clock
    $last = $null; $first = $true
    while ($true) {
        $v = $null
        try { $v = & $Probe } catch { $v = $null }
        $why = $null
        if ($v -ne $Tag) {
            try { $why = & $Failure } catch { $why = $null }
            if ($why) { try { $v = & $Probe } catch { $v = $null } }
        }
        if ($first -or $v -ne $last) { & $OnChange $v; $first = $false }
        $last = $v
        $elapsed = [int]((& $Clock) - $start).TotalSeconds
        if ($v -eq $Tag) { return [pscustomobject]@{ Reached = $true; Last = $v; Seconds = $elapsed; Failure = $null } }
        if ($why -or $elapsed + $IntervalSeconds -gt $MaxSeconds) { return [pscustomobject]@{ Reached = $false; Last = $v; Seconds = $elapsed; Failure = $why } }
        & $Sleep $IntervalSeconds
    }
}
