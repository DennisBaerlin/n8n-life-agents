#Requires -Version 7.6
# ci_required_run.ps1 -- Urteile fuer die Pflicht-Laeufe free-gates und genericity am Hauptstand, getrennt von GitHub, damit
# scripts/dev/ci_required_run_test.ps1 sie an erfundenen Eingaben prueft. Dot-sourcen; laedt main_push.ps1 (Pfad-Filter und
# Namens-Leser git_names.ps1, Get-GitChangedFiles).
# Die Laeufe starten bei jeder Anfrage ohne Pfad-Filter (sonst bliebe ein Pflicht-Check haengen); welche Anfrage den grossen Lauf braucht,
# entscheidet Get-CiRunGate mit demselben Filter, den der push-Ausloeser der Ablauf-Datei traegt (eine Stelle fuer die Pfad-Listen, die
# auch main_push_guard und push_branch lesen). Get-CiRequiredResult ist das Urteil der Sammel-Jobs free-gates-result/genericity-result,
# die als Pflicht-Checks im Ruleset stehen.
. (Join-Path $PSScriptRoot 'main_push.ps1')   # laedt git_names.ps1: Get-GitChangedFiles, derselbe Leser wie der Check rule-changes

# Braucht diese Anfrage den Pruef-Teil? Nur pull_request entscheidet hier: push auf main filtert der Ausloeser selbst, ein Handstart
# laeuft immer. $Files = geaenderte Dateien der Anfrage; $FilesOk = $false (Diff unlesbar) oder ein unlesbarer Filter heisst Pruef-Teil.
# -> @{ Run; Why }
function Get-CiRunGate([string]$EventName, [string[]]$Files, [bool]$FilesOk = $true, [string]$WorkflowYaml) {
    if ($EventName -ne 'pull_request') { return [pscustomobject]@{ Run = $true; Why = "Ereignis ${EventName}: Pruef-Teil laeuft" } }
    if (-not $FilesOk) { return [pscustomobject]@{ Run = $true; Why = 'geaenderte Dateien nicht lesbar: Pruef-Teil laeuft' } }
    # Namen woertlich: Der push-Ausloeser von GitHub kuerzt keine Leerzeichen und liest \ nicht als Ordner-Trenner.
    $list = @($Files | Where-Object { $_ })
    if (-not $list.Count) { return [pscustomobject]@{ Run = $true; Why = 'keine geaenderte Datei erkannt: Pruef-Teil laeuft' } }
    try { $filter = Get-WorkflowPushFilter $WorkflowYaml }
    catch { return [pscustomobject]@{ Run = $true; Why = "Pfad-Filter nicht lesbar ($($_.Exception.Message)): Pruef-Teil laeuft" } }
    if (Test-WorkflowTriggered $filter $list) { return [pscustomobject]@{ Run = $true; Why = "$($list.Count) Datei(en), der Pfad-Filter trifft: Pruef-Teil laeuft" } }
    return [pscustomobject]@{ Run = $false; Why = "$($list.Count) Datei(en), keine trifft den Pfad-Filter: Pruef-Teil bewusst uebersprungen" }
}

# Urteil eines Sammel-Jobs: gruen, wenn jeder Job in $Needs (toJSON(needs) des Laufs) success oder skipped ist. Ein uebersprungener
# Job ist entweder bewusst uebersprungen (Pfad-Filter, keine Suite betroffen) oder hinter einem roten Job, der dann selbst in $Needs
# steht. Ein Teil-Lauf erfuellt die Pflicht nie: dort heisst der Check in free-gates.yml free-gates-partial statt free-gates-result
# (rot statt umbenannt machte jeden Handstart mit Auswahl rot und den Pflicht-Check einer offenen Anfrage auf demselben Commit mit).
# -> @{ Ok; Lines }
function Get-CiRequiredResult($Needs) {
    $lines = @(); $ok = $true
    $jobs = @(if ($Needs -is [System.Collections.IDictionary]) { $Needs.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Name = $_.Key; Value = $_.Value } } }
        elseif ($Needs) { $Needs.PSObject.Properties | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Value = $_.Value } } })
    if (-not $jobs.Count) { $ok = $false; $lines += 'keine Jobs im Lauf gefunden' }
    foreach ($j in ($jobs | Sort-Object Name)) {
        $res = "$($j.Value.result)"
        $good = $res -in @('success', 'skipped')
        if (-not $good) { $ok = $false }
        $lines += "{0}: {1}{2}" -f $j.Name, $(if ($res) { $res } else { 'ohne Ergebnis' }), $(if ($good) { '' } else { '  <- rot' })
    }
    return [pscustomobject]@{ Ok = $ok; Lines = $lines }
}
