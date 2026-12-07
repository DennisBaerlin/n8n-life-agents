#Requires -Version 7.6
# Lese-Cache der Bau-Engine: eine JSON-Datei wird je Prozess einmal geparst, ein Verzeichnis einmal gelistet.
# Dot-gesourct von den libs, die Manifeste, das Modell-Register oder den Workflow-State lesen.
# Gueltigkeit haengt an Aenderungszeit und Groesse (Datei) bzw. Aenderungszeit (Verzeichnis), nicht am Prozess:
# Tests schreiben zwischen zwei Aufrufen Dateien in denselben Ordner und muessen den neuen Stand sehen.
# Vertrag: das gelieferte Objekt ist geteilt -> Aufrufer lesen nur, nie aendern.

if ($null -eq $script:JsonFileCache) { $script:JsonFileCache = @{} }
if ($null -eq $script:DirNameCache)  { $script:DirNameCache  = @{} }

# Geparstes JSON einer Datei (UTF-8). Fehlt die Datei -> throw.
function Read-JsonFileCached {
    param([Parameter(Mandatory)][string]$Path)
    $fi = [System.IO.FileInfo]::new($Path)
    if (-not $fi.Exists) { throw "Read-JsonFileCached: '$Path' fehlt." }
    $stamp = "$($fi.LastWriteTimeUtc.Ticks)|$($fi.Length)"
    $hit = $script:JsonFileCache[$fi.FullName]
    if ($null -ne $hit -and $hit.Stamp -eq $stamp) { return $hit.Json }
    $json = [System.IO.File]::ReadAllText($fi.FullName, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
    $script:JsonFileCache[$fi.FullName] = @{ Stamp = $stamp; Json = $json }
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
    $script:DirNameCache[$di.FullName] = @{ Stamp = $stamp; Names = $names }
    return $names
}
