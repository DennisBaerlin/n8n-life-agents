#Requires -Version 7.6
# =====================================================================================================
# agent_cases.ps1 — findet die Agent-Test-Case-Dateien aller Pakete (keine Datei-Liste je Paket)
#
# Quelle: tests/agent/<pkg|cross>/*_cases.json und ihre Teil-Dateien *_cases_<teil>.json (Layout erzwingt layout_lint L3).
# Eine Suite = <name>_cases.json + <name>_cases_<teil>.json (Teile halten jede Datei unter ihrer size_lint-Decke).
# Jede Datei ist ein JSON-Array
# von Cases (eine Objekt-Wurzel wird als EIN Case gelesen). Die Konsumenten filtern selbst nach der Case-Form:
#   - gen_help_catalog.ps1 Get-CaseUtterance: Routing-Cases (Schluessel expected_tool ODER expected_route vorhanden)
#     als Pool fuer den Example-Drift-Check;
#   - scripts/mock_lint.ps1: Mock-Tier-Cases (task, kein `kind`; Art route|tool aus dem Erwartungs-Schluessel);
#   - scripts/contract_lint.ps1: Golden-Case-Abdeckung der Write-Tools (Cases mit expected_tool).
# Abhaengigkeitsfrei (nur JSON rein, Objekte raus), damit Build und Lint sie dot-sourcen koennen.
# =====================================================================================================

function Get-AgentCaseFile {
    param([Parameter(Mandatory)][string]$RepoRoot)
    $u8   = New-Object System.Text.UTF8Encoding($false)
    $root = $RepoRoot.TrimEnd('\', '/')
    $out  = @()
    $files = @(Get-ChildItem (Join-Path $root 'tests\agent\*\*_cases.json')) + @(Get-ChildItem (Join-Path $root 'tests\agent\*\*_cases_*.json'))
    foreach ($f in ($files | Sort-Object FullName -Unique)) {
        $json = [System.IO.File]::ReadAllText($f.FullName, $u8) | ConvertFrom-Json
        $out += [pscustomobject]@{
            Path  = $f.FullName
            Rel   = ($f.FullName.Substring($root.Length + 1) -replace '\\', '/')
            Cases = @($json)
        }
    }
    if ($out.Count -eq 0) { throw 'agent_cases: keine tests/agent/*/*_cases.json gefunden (Layout kaputt?).' }
    return $out
}

# Hat der Case den Schluessel (auch mit null/[] — ein "kein Tool"-Case ist trotzdem ein Routing-Case)?
function Test-CaseHasKey([object]$Case, [string]$Key) {
    return ($null -ne $Case) -and ($Case.PSObject.Properties.Name -contains $Key)
}

# Get-SuiteCases -Path <...\x_cases.json> -> alle Faelle einer Suite (Objekte mit id): die Datei selbst plus ihre Teil-Dateien
# x_cases_<teil>.json im selben Ordner (Haupt-Datei zuerst, Teile nach Namen). Eine id in zwei Dateien wirft: die Treiber
# melden je id, das Judge-Bundle ueberschriebe sonst still einen Fall.
function Get-SuiteCases {
    param([Parameter(Mandatory)][string]$Path)
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    $parts = @(Get-ChildItem (Join-Path (Split-Path $Path -Parent) "$($stem)_*.json") -ErrorAction SilentlyContinue | Sort-Object Name)
    $seen = @{}
    $out = @()
    foreach ($f in (@(Get-Item $Path) + $parts)) {
        $json = [System.IO.File]::ReadAllText($f.FullName, $u8) | ConvertFrom-Json
        foreach ($c in @($json)) {
            if (-not ($c.PSObject.Properties.Name -contains 'id') -or -not $c.id) { continue }
            $id = [string]$c.id
            if ($seen.ContainsKey($id)) { throw "Fall-id '$id' doppelt: $($seen[$id]) und $($f.Name)." }
            $seen[$id] = $f.Name
            $out += $c
        }
    }
    return $out
}

# Get-SuiteMainName <Dateiname> -> der Name der Haupt-Datei der Suite: x_cases_<teil>.json wird x_cases.json, jeder andere Name bleibt.
# Gegenstueck zu Get-SuiteCases fuer Leser, die nur den Namen einer geaenderten Datei kennen (scripts/llm_suite_advice.ps1).
function Get-SuiteMainName([string]$Leaf) {
    if ($Leaf -match '^(.+?_cases)_[^/\\]+\.json$') { return "$($Matches[1]).json" }
    return $Leaf
}

# Select-SuiteCases -Cases <Get-SuiteCases> -Id <ids> -> genau die genannten Faelle in der Reihenfolge der Fall-Datei (nicht der -Id-Liste),
# ohne Id alle. Eine unbekannte Id wirft mit allen fehlenden Namen, damit ein bezahlter Lauf vor dem ersten Fall abbricht. Komma-Strings
# werden geteilt: pwsh -File (z. B. aus Bash) liefert "a,b" als ein Element.
function Select-SuiteCases {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Cases, [string[]]$Id)
    $want = @($Id | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    if ($want.Count -eq 0) { return @($Cases) }
    $have = @($Cases | ForEach-Object { [string]$_.id })
    $missing = @($want | Where-Object { $_ -notin $have })
    if ($missing.Count) { throw "Testfall nicht gefunden: $($missing -join ', ')." }
    return @($Cases | Where-Object { [string]$_.id -in $want })
}
