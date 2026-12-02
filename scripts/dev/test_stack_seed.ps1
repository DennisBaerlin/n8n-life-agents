#Requires -Version 7.6
# test_stack_seed.ps1 -- ein installierter Test-Verbund als Paket fuer einen anderen Rechner (free-gates.yml: der Job stack-seed
# installiert einmal, jedes Matrix-Stueck spielt den Stand ein statt ~4 Min selbst zu installieren). Paket = master-Abbild
# (docker save), die Schnappschuss-Volumes <p>snap_<vol> und die uebrigen Volumes des Projekts (vom Installer aus dem Abbild
# gefuellt: Gateway-Code, n8n-Korrekturen, ...) als Tar (Besitzer und Rechte bleiben), die Etiketten aller Volumes, die laufenden
# Compose-Dienste und die .env, aus der die Antwort-Datei entstand. Danach macht bootstrap_test_stack.ps1 -Reset den Rest: passt
# der Schnappschuss-Schluessel (Abbild, Antworten, compose.yml), spielt er ihn zurueck, startet den Verbund mit `stack up` und legt
# die Dienste der Installation (n8n, Gateway, ...) an, die `stack up` nicht anlegt (Liste <log-ordner>/seed-services.txt); passt er
# nicht, installiert er kalt (nie falsch, nur langsamer). Fremde Abbilder (n8n, postgres, ...) laedt Compose selbst aus dem Netz.
#
# Usage (Projekt, Ports wie bootstrap_test_stack.ps1: $env:N8NTEST_CONTAINER, $env:N8NTEST_PORT, $env:N8NTEST_STACK_PORTS):
#   .\scripts\dev\test_stack_seed.ps1 -Export <ordner>   # Verbund installiert, Schnappschuss vorhanden (Bootstrap ohne -NoSnapshot)
#   .\scripts\dev\test_stack_seed.ps1 -Import <ordner>   # frischer Rechner: kein Volume und kein Abbild dieses Projekts vorhanden
# -Import legt die .env des Pakets an, wenn das Repo keine hat; eine abweichende vorhandene .env ist ein Fehler (der Schluessel
# passte dann nicht). Die .env der CI besteht aus erfundenen Werten (scripts/dev/new_ci_env.ps1). Passt das geladene Abbild nicht zum
# Paket (anderer Speicher von Docker), legt -Import nichts an und warnt; der Bootstrap installiert dann kalt.
# Exit 0 = fertig (auch: nichts eingespielt, Warnung); jeder andere Fehler wirft.
param([string]$Export, [string]$Import)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot = ([string](git -C $PSScriptRoot rev-parse --show-toplevel)).Trim()
. "$PSScriptRoot\..\lib\test_stack.ps1"

if ([bool]$Export -eq [bool]$Import) { throw 'Genau eines: -Export <ordner> oder -Import <ordner>.' }
if (-not $env:N8NTEST_CONTAINER) { throw 'N8NTEST_CONTAINER setzen (Projekt des Verbunds).' }
$Names = Get-TestStackNames $env:N8NTEST_CONTAINER
$Vols = Get-TestStackStateVolumes ([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\lib\runtime.sh'), $Utf8NoBom))
$envFile = Join-Path $RepoRoot '.env'

function Get-VolumeLabels([string]$Volume) {
    $r = Invoke-Native docker @('volume', 'inspect', '-f', '{{json .Labels}}', $Volume)
    if ($r.Code -ne 0) { throw "Volume $Volume fehlt." }
    $o = ($r.Output -join '') | ConvertFrom-Json
    $h = [ordered]@{}
    if ($o) { foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = "$($p.Value)" } }
    return $h
}
# Tar-Lauf aus dem eigenen Abbild, ohne Netz; die Schnappschuss-Volumes unter /v/<vol>, die uebrigen unter /d/<vol>, das Paket unter /p.
function Invoke-SnapshotTar([string]$Dir, [string]$Script, [string[]]$Derived, [switch]$ReadOnly) {
    # docker-lokal: das master-Abbild des Verbunds (Abbild des Bau-Schritts), liegt lokal; ohne Netz
    $a = @('run', '--rm', '--network', 'none', '--mount', "type=bind,src=$([System.IO.Path]::GetFullPath($Dir)),dst=/p")
    $ro = if ($ReadOnly) { ',readonly' } else { '' }
    foreach ($s in $Vols) { $a += @('--mount', "type=volume,src=$(& $Names.Snapshot $s),dst=/v/$s$ro") }
    foreach ($s in $Derived) { $a += @('--mount', "type=volume,src=$(& $Names.Volume $s),dst=/d/$s$ro") }
    $r = Invoke-Native docker ($a + @($Names.Image, 'sh', '-c', $Script))
    if ($r.Code -ne 0) { throw "Tar der Volumes fehlgeschlagen: $($r.Output -join "`n")" }
}

if ($Export) {
    New-Item -ItemType Directory -Force -Path $Export | Out-Null
    if (-not (Get-TestStackSnapshotKeyStored $Names $Vols)) { throw "Kein vollstaendiger Schnappschuss von $($Names.Project) (Bootstrap ohne -NoSnapshot fahren)." }
    $id = ((Invoke-Native docker @('image', 'inspect', '-f', '{{.Id}}', $Names.Image)).Output -join '').Trim()
    $volumes = @(foreach ($s in $Vols) {
            [ordered]@{ Name = $s; Data = (Get-VolumeLabels (& $Names.Volume $s)); Snapshot = (Get-VolumeLabels (& $Names.Snapshot $s)) }
        })
    $prefix = "$($Names.Project)_"
    $derived = @((Invoke-Native docker @('volume', 'ls', '--format', '{{.Name}}')).Output | Where-Object { $_.StartsWith($prefix, [StringComparison]::Ordinal) } |
            ForEach-Object { $_.Substring($prefix.Length) } | Where-Object { $_ -notin $Vols } | Sort-Object)
    $derivedLabels = @(foreach ($s in $derived) { [ordered]@{ Name = $s; Labels = (Get-VolumeLabels (& $Names.Volume $s)) } })
    $services = @((Invoke-Native docker @('ps', '--filter', "label=com.docker.compose.project=$($Names.Project)", '--format', '{{.Label "com.docker.compose.service"}}')).Output |
            Where-Object { $_ } | Sort-Object -Unique)
    $manifest = [ordered]@{ Project = $Names.Project; Image = $Names.Image; ImageId = $id; Volumes = $volumes; Derived = $derivedLabels; Services = $services }
    [System.IO.File]::WriteAllText((Join-Path $Export 'manifest.json'), ($manifest | ConvertTo-Json -Depth 6), $Utf8NoBom)
    $r = Invoke-Native docker @('save', '-o', (Join-Path $Export 'master.tar'), $Names.Image)
    if ($r.Code -ne 0) { throw "docker save $($Names.Image) fehlgeschlagen: $($r.Output -join "`n")" }
    Invoke-SnapshotTar $Export 'mkdir -p /d && tar --numeric-owner -C /v -cf /p/snapshots.tar . && tar --numeric-owner -C /d -cf /p/derived.tar .' -Derived $derived -ReadOnly
    Copy-Item $envFile (Join-Path $Export 'seed.env') -Force
    Write-Host "Paket $($Names.Project) in $Export (Abbild $($id.Substring(7, 12)))"
    exit 0
}

$manifest = [System.IO.File]::ReadAllText((Join-Path $Import 'manifest.json'), $Utf8NoBom) | ConvertFrom-Json
if ($manifest.Project -ne $Names.Project) { throw "Paket gehoert zu $($manifest.Project), nicht zu $($Names.Project) (Etiketten und Pfade waeren fremd)." }
$seedEnv = [System.IO.File]::ReadAllText((Join-Path $Import 'seed.env'), $Utf8NoBom)
if (Test-Path $envFile) {
    if ([System.IO.File]::ReadAllText($envFile, $Utf8NoBom) -cne $seedEnv) { throw ".env weicht vom Paket ab - der Schnappschuss-Schluessel passte nicht (Paket ohne .env-Kopie einspielen oder .env entfernen)." }
} else { [System.IO.File]::WriteAllText($envFile, $seedEnv, $Utf8NoBom) }
# Abbild zuerst: dasselbe Abbild hat je Speicher von Docker (overlay2 = Config-Digest, containerd = Manifest-Digest) eine andere
# ID. Passt sie nicht, gehoerte der Schnappschuss-Schluessel zu einem anderen Abbild: keine Volumes anlegen, der Bootstrap
# installiert dann kalt (langsamer, nie falsch).
$r = Invoke-Native docker @('load', '-i', (Join-Path $Import 'master.tar'))
if ($r.Code -ne 0) { throw "docker load fehlgeschlagen: $($r.Output -join "`n")" }
$id = ((Invoke-Native docker @('image', 'inspect', '-f', '{{.Id}}', $Names.Image)).Output -join '').Trim()
if ($id -ne $manifest.ImageId) {
    $msg = "Paket passt nicht zu diesem Docker (Abbild $id statt $($manifest.ImageId)): nichts eingespielt, der Bootstrap installiert kalt."
    if ($env:GITHUB_ACTIONS -eq 'true') { Write-Host "::warning title=Verbund-Paket::$msg" } else { Write-Warning $msg }
    exit 0
}
foreach ($v in $manifest.Volumes) {
    foreach ($pair in @(@{ N = (& $Names.Volume $v.Name); L = $v.Data }, @{ N = (& $Names.Snapshot $v.Name); L = $v.Snapshot })) {
        if ((Invoke-Native docker @('volume', 'inspect', $pair.N)).Code -eq 0) { throw "Volume $($pair.N) existiert schon - Import nur auf einem frischen Rechner." }
        $a = @('volume', 'create')
        foreach ($p in $pair.L.PSObject.Properties) { $a += @('--label', "$($p.Name)=$($p.Value)") }
        $r = Invoke-Native docker ($a + $pair.N)
        if ($r.Code -ne 0) { throw "Volume $($pair.N) liess sich nicht anlegen: $($r.Output -join "`n")" }
    }
}
$derived = @($manifest.Derived | ForEach-Object { $_.Name })
foreach ($v in @($manifest.Derived)) {
    $n = & $Names.Volume $v.Name
    if ((Invoke-Native docker @('volume', 'inspect', $n)).Code -eq 0) { throw "Volume $n existiert schon - Import nur auf einem frischen Rechner." }
    $a = @('volume', 'create')
    foreach ($p in $v.Labels.PSObject.Properties) { $a += @('--label', "$($p.Name)=$($p.Value)") }
    $r = Invoke-Native docker ($a + $n)
    if ($r.Code -ne 0) { throw "Volume $n liess sich nicht anlegen: $($r.Output -join "`n")" }
}
Invoke-SnapshotTar $Import 'mkdir -p /d && tar --numeric-owner -xpf /p/snapshots.tar -C /v && tar --numeric-owner -xpf /p/derived.tar -C /d' -Derived $derived
# Liste fuer bootstrap_test_stack.ps1 -Reset auf diesem frischen Rechner: diese Dienste legt er nach `stack up` an.
$logDir = Get-TestStackLogDir $Names.Project
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
[System.IO.File]::WriteAllText((Join-Path $logDir 'seed-services.txt'), ((@($manifest.Services) -join "`n") + "`n"), $Utf8NoBom)
Write-Host "Paket $($Names.Project) eingespielt (Abbild $($id.Substring(7, 12))); weiter mit bootstrap_test_stack.ps1 -Reset"
exit 0
