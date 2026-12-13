#Requires -Version 7.6
# sprint_end_measure.ps1 -- Schluessel sprint_end_measure der Ablauf-Datei (Schwellen der Sprint-Zahlen): eine Pruefung fuer
# scripts/dev/sprint_end_numbers.ps1 und scripts/dev/process_test.ps1. Es gibt keine Ersatzwerte. Bedeutung der Felder: _doc in
# config/process.json. Dot-sourcen.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.

$SprintCloseMeasureFields = '_doc', 'series_file', 'min_points', 'min_points_current', 'compare_max', 'version_errors_from_sprint', 'worse'
# Je Schwelle unter worse die Unterfelder; leer = eine Zahl. Owner-Zeiten stehen hier nie: Sie sind kein Fund.
$SprintCloseWorseShape = [ordered]@{
    run_time = @('percent', 'min_seconds', 'always_seconds'); run_queue = @('percent', 'min_seconds', 'always_seconds')
    package_time = @('percent', 'min_seconds'); slot_wait = @('percent', 'min_seconds')
    check_rounds = @(); fix_commits = @(); red_share_points = @(); idle_share_points = @(); version_errors = @(); correction_versions = @()
}

function Test-SprintCloseCount($Value, [int]$Min = 0) { return (($Value -is [int] -or $Value -is [long]) -and $Value -ge $Min) }

function Get-SprintCloseFieldProblems($Object, [string[]]$Fields, [string]$Where) {
    $names = @($Object.PSObject.Properties.Name)
    foreach ($n in $names) { if ($n -cnotin $Fields) { "$Where`: unbekanntes Feld $n" } }
    foreach ($n in $Fields) { if ($n -cnotin $names) { "$Where`: Feld $n fehlt" } }
}

# Alle Verstoesse als Texte; leer = der Schluessel ist in Ordnung.
function Get-SprintCloseMeasureProblems($Measure) {
    if (-not $Measure) { return 'sprint_end_measure: Schluessel fehlt' }
    Get-SprintCloseFieldProblems $Measure $SprintCloseMeasureFields 'sprint_end_measure'
    $file = "$($Measure.series_file)" -replace '\\', '/'
    if (-not $file.StartsWith('.local/', [StringComparison]::Ordinal) -or $file -match '(^|/)\.\.(/|$)') { 'sprint_end_measure: series_file muss unter .local/ liegen (die Reihe kommt nie ins Repo)' }
    # Ab 2: Ein einzelner Punkt ist nie ein Fund.
    foreach ($n in 'min_points', 'min_points_current') { if (-not (Test-SprintCloseCount $Measure.$n 2)) { "sprint_end_measure: $n muss eine ganze Zahl ab 2 sein" } }
    if (-not (Test-SprintCloseCount $Measure.compare_max) -or $Measure.compare_max -lt $Measure.min_points) { 'sprint_end_measure: compare_max muss mindestens min_points sein' }
    if ($null -ne $Measure.version_errors_from_sprint -and -not (Test-SprintCloseCount $Measure.version_errors_from_sprint 1)) { 'sprint_end_measure: version_errors_from_sprint ist null oder eine Sprint-Nummer ab 1' }
    if (-not $Measure.worse) { return }
    Get-SprintCloseFieldProblems $Measure.worse @($SprintCloseWorseShape.Keys) 'sprint_end_measure.worse'
    foreach ($key in $SprintCloseWorseShape.Keys) {
        if (-not $Measure.worse.PSObject.Properties[$key]) { continue }   # fehlt: oben schon gemeldet
        $value = $Measure.worse.$key
        $parts = $SprintCloseWorseShape[$key]
        if (-not $parts.Count) {
            if (-not (Test-SprintCloseCount $value)) { "sprint_end_measure.worse.$key`: ganze Zahl ab 0 erwartet" }
            continue
        }
        if ($null -eq $value) { "sprint_end_measure.worse.$key`: fehlt der Wert"; continue }
        Get-SprintCloseFieldProblems $value $parts "sprint_end_measure.worse.$key"
        foreach ($part in $parts) { if ($value.PSObject.Properties[$part] -and -not (Test-SprintCloseCount $value.$part)) { "sprint_end_measure.worse.$key.$part`: ganze Zahl ab 0 erwartet" } }
    }
}

function Get-SprintCloseMeasure($Def) {
    $problems = @(Get-SprintCloseMeasureProblems $Def.sprint_end_measure)
    if ($problems.Count) { throw "Ablauf-Datei: $($problems -join '; ')" }
    return $Def.sprint_end_measure
}
