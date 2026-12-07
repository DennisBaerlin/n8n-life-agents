#Requires -Version 7.6
# Lese-Cache der Bau-Engine: eine JSON-Datei wird nur neu geparst, ein Verzeichnis nur neu gelistet, wenn sich der
# Stand geaendert hat. Dot-gesourct von den libs, die Manifeste oder das Modell-Register lesen oder die
# Workflow-Verzeichnisse listen.
# Gueltigkeit haengt an Aenderungszeit und Groesse (Datei) bzw. Aenderungszeit (Verzeichnis), nicht am Prozess:
# Tests schreiben zwischen zwei Aufrufen Dateien in denselben Ordner und muessen den neuen Stand sehen.
# Falle: die Aenderungszeit ist grob aufgeloest (Linux: Millisekunden). Zwei Aenderungen kurz nacheinander tragen
# denselben Stempel, deshalb wird ein Stand erst gecacht, wenn er aelter als $script:FileCacheSettleSeconds ist.
# Vertrag: das gelieferte Objekt ist geteilt -> Aufrufer lesen nur, nie aendern.

if ($null -eq $script:JsonFileCache) { $script:JsonFileCache = @{} }
if ($null -eq $script:DirNameCache)  { $script:DirNameCache  = @{} }
$script:FileCacheSettleSeconds = 2

function Test-FileCacheSettled([datetime]$LastWriteTimeUtc) {
    return ([datetime]::UtcNow - $LastWriteTimeUtc).TotalSeconds -ge $script:FileCacheSettleSeconds
}

# Geparstes JSON einer Datei (UTF-8). Fehlt die Datei -> throw.
function Read-JsonFileCached {
    param([Parameter(Mandatory)][string]$Path)
    $fi = [System.IO.FileInfo]::new($Path)
    if (-not $fi.Exists) { throw "Read-JsonFileCached: '$Path' fehlt." }
    $stamp = "$($fi.LastWriteTimeUtc.Ticks)|$($fi.Length)"
    $hit = $script:JsonFileCache[$fi.FullName]
    if ($null -ne $hit -and $hit.Stamp -eq $stamp) { return $hit.Json }
    $json = [System.IO.File]::ReadAllText($fi.FullName, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
    if (Test-FileCacheSettled $fi.LastWriteTimeUtc) { $script:JsonFileCache[$fi.FullName] = @{ Stamp = $stamp; Json = $json } }
    else { $script:JsonFileCache.Remove($fi.FullName) }
    return $json
}

# Dateinamen (*.json) eines Verzeichnisses; fehlt es -> leere Liste.
function Get-JsonFileNamesCached {
    param([Parameter(Mandatory)][string]$Dir)
    $di = [System.IO.DirectoryInfo]::new($Dir)
    if (-not $di.Exists) { return @() }
    $stamp = $di.LastWriteTimeUtc.Ticks
    $hit = $script:DirNameCache[$di.FullName]
    if ($null -ne $hit -and $hit.Stamp -eq $stamp) { return $hit.Names }
    $names = [string[]]@($di.EnumerateFiles('*.json') | ForEach-Object { $_.Name })
    if (Test-FileCacheSettled $di.LastWriteTimeUtc) { $script:DirNameCache[$di.FullName] = @{ Stamp = $stamp; Names = $names } }
    else { $script:DirNameCache.Remove($di.FullName) }
    return $names
}
