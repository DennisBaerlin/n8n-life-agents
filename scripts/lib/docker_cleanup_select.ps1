#Requires -Version 7.6
# Auswahl-Logik fuer scripts/dev/docker_cleanup.ps1 (rein, ohne Docker; Test: scripts/dev/docker_cleanup_test.ps1).
# "Eigen" heisst: Label lifeagents.substrate* / lifeagents.worktree (Etiketten-Vertrag, scripts/lib/test_stack.ps1) oder ein bekannter
# Test-Container-Name. io.lifeagents.install allein ist nie eigen: das Etikett tragen auch die Container einer echten Start-App-Installation.

$OwnLabelPattern = '^(lifeagents\.substrate|lifeagents\.worktree=)'
$OwnNamePattern  = '^(n8ntest|lifeagents-dbtest|ta-voltest|ta-[a-z0-9]+test)'
$OwnImageLabels  = @('lifeagents.substrate-base')

# Eine `docker ps -a --format '{{.Names}}|{{.State}}|{{.Labels}}'`-Zeile -> Objekt.
function ConvertFrom-ContainerLine([string]$Line) {
    $n, $state, $labels = $Line -split '\|', 3
    return [pscustomobject]@{ Name = $n; State = $state; Labels = @(("$labels") -split ',' | Where-Object { $_ }) }
}

function Test-OwnContainer($C) {
    if ($C.Name -match $OwnNamePattern) { return $true }
    return [bool]@($C.Labels | Where-Object { $_ -match $OwnLabelPattern }).Count
}

# Eigene, nicht laufende Container (laufende bleiben immer stehen).
function Select-StoppedOwnContainers($Containers) {
    return @($Containers | Where-Object { $_.State -in @('exited', 'created', 'dead') -and (Test-OwnContainer $_) })
}

# Anonyme Volumes: 64-Hex-Name, kein Container nutzt sie (dangling). Benannte Volumes sind nie Kandidat.
function Select-DanglingAnonymousVolumes([string[]]$DanglingVolumeNames) {
    return @($DanglingVolumeNames | Where-Object { $_ -cmatch '^[0-9a-f]{64}$' })
}

# Kuerzel der laufenden Session: ihre Container-Namen aus der Umgebung ohne die Endung -n8ntest/-dbtest/-wizardtest.
function Get-OwnSessionPrefixes {
    @(foreach ($n in 'N8NTEST_CONTAINER', 'DBTEST_CONTAINER', 'WIZARDTEST_CONTAINER') {
            $v = [Environment]::GetEnvironmentVariable($n)
            if ($v) { $v -replace '-(n8ntest|dbtest|wizardtest)$', '' }
        }) | Select-Object -Unique
}

# Alte getaggte Abbilder des Projekts (Zeilen "repo:tag"), nie ein Abbild, das ein Container nutzt, nie Fremdes:
#   <registry>/n8n-life-agents/master:vX.Y.Z[-rc.N]  aelter als die letzten zwei stabilen Tags, oder ein rc, dessen Version einen stabilen Tag hat
#   <kuerzel>-master:wt                              Abbild des Test-Verbunds einer anderen Session als $OwnPrefixes
#   <kuerzel>-wizardtest:<tag>                       dasselbe fuer den Wizard-Test (auch lifeagents-wizardtest)
#   lifeagents-substrate-base:n8n<v>-...             n8n-Version, die nicht mehr in provisioning/provision.sh gepinnt ist
function Select-StaleOwnImages([string[]]$Images, [string[]]$UsedImages, [string[]]$StableTags, [string]$PinnedN8n, [string[]]$OwnPrefixes = @()) {
    $stable = @($StableTags | Where-Object { $_ -match '^v\d+\.\d+\.\d+$' } | ForEach-Object { [version]$_.TrimStart('v') } | Sort-Object -Descending)
    $keep = if ($stable.Count -ge 2) { $stable[1] } else { $null }
    @(foreach ($i in $Images) {
            if (-not $i -or $UsedImages -contains $i) { continue }
            $at = $i.LastIndexOf(':')
            if ($at -lt 1) { continue }
            $repo = $i.Substring(0, $at); $tag = $i.Substring($at + 1)
            $stale = $false
            if ($repo -match '/n8n-life-agents/master$' -and $tag -match '^v(\d+\.\d+\.\d+)(-rc\.\d+)?$') {
                $ver = [version]$Matches[1]
                $stale = ($keep -and $ver -lt $keep) -or ($Matches[2] -and $stable -contains $ver)
            } elseif ($repo -match '^(.+)-master$' -and $tag -eq 'wt') {
                $stale = $OwnPrefixes -notcontains $Matches[1]
            } elseif ($repo -match '^(?:(.+)-)?wizardtest$') {
                $stale = $OwnPrefixes -notcontains $Matches[1]
            } elseif ($repo -eq 'lifeagents-substrate-base' -and $PinnedN8n -and $tag -match '^n8n(\d+\.\d+\.\d+)-') {
                $stale = $Matches[1] -ne $PinnedN8n
            }
            if ($stale) { $i }
        })
}
